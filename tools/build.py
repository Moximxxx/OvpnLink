#!/usr/bin/env python3
"""Build and independently sign Debug HAP, Release HAP and Release APP."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def read_credentials(directory, mode):
    """Environment overrides INFO.txt; never print credential values."""
    values = {}
    info = directory / 'INFO.txt'
    if info.exists():
        for line in info.read_text(encoding='utf-8-sig').splitlines():
            line = line.strip()
            if not line:
                continue
            if line.startswith('密码都是'):
                values['password'] = line[len('密码都是'):].lstrip(' :=：')
                continue
            fields = re.split(r'\s*[:=：]\s*|\s+', line, maxsplit=1)
            if len(fields) == 2:
                values[fields[0]] = fields[1]
    prefix = 'OVPN_' + mode.upper() + '_'
    alias = os.environ.get(prefix + 'ALIAS', values.get('keyAlias', ''))
    shared = values.get('password', '')
    store = os.environ.get(prefix + 'STORE_PWD', values.get('storePassword', shared))
    key = os.environ.get(prefix + 'KEY_PWD', values.get('keyPassword', shared))
    require(alias and store and key, 'Missing alias/password for ' + mode)
    files = {}
    for kind, suffix in [('STORE', 'p12'), ('CERT', 'cer'), ('PROFILE', 'p7b')]:
        path = Path(os.environ.get(prefix + kind, str(directory / (mode + '.' + suffix)))).resolve()
        require(path.is_file(), 'Missing signing file: ' + str(path))
        files[kind] = path
    return dict(files, alias=alias, store=store, key=key,
                algorithm=os.environ.get(prefix + 'SIGN_ALG', 'SHA256withECDSA'))


def unsigned_config(config):
    """Keep product/SDK/module options, remove only signing bindings."""
    config = json.loads(json.dumps(config))
    config['app']['signingConfigs'] = []
    for product in config['app']['products']:
        product.pop('signingConfig', None)
    return config


def embed_release_hap(source, hap, target):
    with zipfile.ZipFile(source) as src, zipfile.ZipFile(target, 'w') as dst:
        names = src.namelist()
        require(len(names) == len(set(names)), 'Duplicate APP entries')
        require([n for n in names if n.endswith('.hap')] == ['entry-default.hap'],
                'Expected exactly one entry-default.hap in APP')
        require('pack.info' in names and 'pac.json' in names, 'Missing official APP metadata')
        for item in src.infolist():
            dst.writestr(item, hap.read_bytes() if item.filename == 'entry-default.hap'
                         else src.read(item.filename))


def audit_hap(path, mode, identity=None):
    with zipfile.ZipFile(path) as archive:
        app = json.loads(archive.read('module.json'))['app']
        require(app['buildMode'] == mode and app['debug'] == (mode == 'debug'),
                'Incorrect build mode/debug flag: ' + path.name)
        require('libs/arm64-v8a/libentry.so' in archive.namelist(), 'Missing ARM64 libentry.so')
    actual = {key: app[key] for key in ('bundleName', 'versionName', 'versionCode')}
    if identity is not None:
        require(actual == identity, 'Package identity differs from AppScope/app.json5')
    return actual


def build():
    os.chdir(ROOT)
    clt = Path(os.environ['CLT_DIR']).resolve()
    sdk = Path(os.environ.get('DEVECO_SDK_HOME', str(clt / 'sdk'))).resolve()
    windows = os.name == 'nt'
    node = clt / ('tool/node/node.exe' if windows else 'tool/node/bin/node')
    java_home = Path(os.environ.get('JAVA_HOME', str(clt / 'tool/jre')))
    java = java_home / ('bin/java.exe' if windows else 'bin/java')
    hvigor = clt / ('bin/hvigorw.bat' if windows else 'bin/hvigorw')
    ohpm = clt / ('bin/ohpm.bat' if windows else 'bin/ohpm')
    jar = sdk / 'default/openharmony/toolchains/lib/hap-sign-tool.jar'
    for tool in (node, java, hvigor, ohpm, jar):
        require(tool.is_file(), 'Missing tool: ' + str(tool))
    signing_root = Path(os.environ.get('OVPN_SIGN_ROOT', str(ROOT / 'sign'))).resolve()
    credentials = {mode: read_credentials(signing_root / mode, mode)
                   for mode in ('debug', 'release')}
    secrets = [value for c in credentials.values() for value in (c['key'], c['store'])]
    env = dict(os.environ, DEVECO_SDK_HOME=str(sdk), JAVA_HOME=str(java_home),
               DEVECO_NODE_HOME=str(node.parent))
    env['PATH'] = str(node.parent) + os.pathsep + str(java.parent) + os.pathsep + env.get('PATH', '')
    output = ROOT / 'build/delivery'
    logs = ROOT / 'build/dual-sign-logs'
    # Keep prior successful deliveries isolated, never mistake them for this run.
    # Validate all credentials before removing the old delivery directory.
    if output.exists():
        require(output.resolve() == ROOT / 'build/delivery' and not output.is_symlink(),
                'Unexpected delivery path')
        shutil.rmtree(output)
    with tempfile.TemporaryDirectory(prefix='ovpn-build-') as temp:
        stage = Path(temp)
        logs_tmp = stage / 'logs'
        logs_tmp.mkdir()

        def run(args, label):
            command = [str(arg) for arg in args]
            if windows and command[0].endswith('.bat'):
                command = ['cmd', '/c'] + command
            result = subprocess.run(command, env=env, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, encoding='utf-8', errors='replace')
            text = result.stdout
            for secret in secrets:
                text = text.replace(secret, '[REDACTED]')
            (logs_tmp / (label + '.log')).write_text(text, encoding='utf-8')
            require(result.returncode == 0, label + ' failed; see build/dual-sign-logs/' + label + '.log')
            print(label + ': OK', flush=True)
            return result.stdout

        def read_json5(path):
            parser = clt / 'hvigor/hvigor-ohos-plugin/node_modules/json5'
            code = 'const fs=require("fs"),j=require(process.argv[1]);process.stdout.write(JSON.stringify(j.parse(fs.readFileSync(process.argv[2],"utf8"))));'
            return json.loads(run([node, '-e', code, parser, path], 'read-' + path.stem))

        def sign(source, target, mode):
            c = credentials[mode]
            run([java, '-jar', jar, 'sign-app', '-mode', 'localSign',
                 '-keyAlias', c['alias'], '-keyPwd', c['key'], '-keystorePwd', c['store'],
                 '-keystoreFile', c['STORE'], '-appCertFile', c['CERT'],
                 '-profileFile', c['PROFILE'], '-signAlg', c['algorithm'],
                 '-inFile', source, '-outFile', target, '-compatibleVersion', '24'],
                target.stem + '-sign')

        def verify(package, mode):
            extracted = stage / (package.stem + '.p7b')
            text = run([java, '-jar', jar, 'verify-app', '-inFile', package,
                        '-outCertChain', stage / (package.stem + '.cer'),
                        '-outProfile', extracted], package.stem + '-verify')
            require('verify-app success' in text, 'Missing official verification success')
            require(extracted.read_bytes() == credentials[mode]['PROFILE'].read_bytes(),
                    'Embedded Profile differs from selected material')

        profile = ROOT / 'build-profile.json5'
        original = profile.read_bytes()
        try:
            app = read_json5(ROOT / 'AppScope/app.json5')['app']
            require('debug' not in app, 'Remove explicit app.debug; buildMode must control it')
            identity = {k: app[k] for k in ('bundleName', 'versionName', 'versionCode')}
            profile.write_text(json.dumps(unsigned_config(read_json5(profile)), indent=2), encoding='utf-8')
            run([ohpm, 'install'], 'dependencies')
            # Build caches live inside the project. Stage deliveries outside it before clean.
            for mode in ('debug', 'release'):
                c = credentials[mode]
                report = stage / (mode + '-profile.json')
                run([java, '-jar', jar, 'verify-profile', '-inFile', c['PROFILE'],
                     '-outFile', report], mode + '-profile')
                profile_data = report.read_text(encoding='utf-8')
                require(identity['bundleName'] in profile_data, 'Profile bundle name mismatch')
                require(re.search(r'"type"\s*:\s*"' + mode + '"', profile_data), 'Profile type mismatch')
                run([hvigor, '--mode', 'project', '-p', 'product=default', 'clean', '--no-daemon'], mode + '-clean')
                run([hvigor, '--mode', 'module', '-p', 'product=default', '-p', 'module=entry@default',
                     '-p', 'buildMode=' + mode, 'assembleHap', '--no-daemon', '--no-incremental'], mode + '-hap-build')
                directory = stage / mode
                directory.mkdir()
                hap = directory / ('ovpnlink-' + mode + '-signed.hap')
                sign(ROOT / 'entry/build/default/outputs/default/entry-default-unsigned.hap', hap, mode)
                verify(hap, mode)
                audit_hap(hap, mode, identity)
                if mode == 'release':
                    run([hvigor, '--mode', 'project', '-p', 'product=default', '-p', 'buildMode=release',
                         'assembleApp', '--no-daemon', '--no-incremental'], 'release-app-build')
                    apps = list((ROOT / 'build/outputs').rglob('*-unsigned.app'))
                    require(len(apps) == 1, 'Expected exactly one fresh unsigned APP')
                    prepared = stage / 'prepared.app'
                    embed_release_hap(apps[0], hap, prepared)
                    target = directory / 'ovpnlink-release-signed.app'
                    sign(prepared, target, mode)
                    verify(target, mode)
                    with zipfile.ZipFile(target) as archive:
                        embedded = stage / 'embedded-release.hap'
                        embedded.write_bytes(archive.read('entry-default.hap'))
                        require(embedded.read_bytes() == hap.read_bytes(), 'APP contains wrong HAP')
                    verify(embedded, mode)
                    audit_hap(embedded, mode, identity)
            output.mkdir(parents=True)
            for mode in ('debug', 'release'):
                shutil.copytree(stage / mode, output / mode)
            packages = sorted(output.glob('*/*-signed.*'))
            require(len(packages) == 3, 'Expected three deliveries')
            (output / 'SHA256SUMS').write_text(''.join(
                hashlib.sha256(p.read_bytes()).hexdigest() + '  ' + p.relative_to(output).as_posix() + '\n'
                for p in packages), encoding='utf-8')
            commit = subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
            (output / 'BUILD-INFO.json').write_text(json.dumps(dict(identity, commit=commit,
                workingTreeDirty=bool(subprocess.check_output(['git', 'status', '--porcelain'])),
                sdk=str(sdk)), indent=2), encoding='utf-8')
            print('BUILD_DONE: 3 signed packages in build/delivery', flush=True)
        finally:
            profile.write_bytes(original)
            logs.mkdir(parents=True, exist_ok=True)
            shutil.copytree(logs_tmp, logs, dirs_exist_ok=True)


if __name__ == '__main__':
    try:
        build()
    except (RuntimeError, KeyError, OSError, ValueError) as error:
        print('BUILD_FAILED: ' + str(error), file=sys.stderr)
        sys.exit(1)
