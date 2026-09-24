/**
 * Index.ets - OpenVPN GUI 主界面
 *
 * 完全参考 Windows OpenVPN GUI 的实现逻辑
 */

import { hilog } from '@kit.PerformanceAnalysisKit';
import { vpnExtension } from '@kit.NetworkKit';
import { common, Want } from '@kit.AbilityKit';
import { window, router, promptAction } from '@kit.ArkUI';
import { emitter, commonEventManager } from '@kit.BasicServicesKit';
import { notificationManager } from '@kit.NotificationKit';
import fs from '@ohos.file.fs';
import { fileIo as fileFs } from '@kit.CoreFileKit';
import { picker } from '@kit.CoreFileKit';
import { VpnServiceManager } from '../common/VpnServiceManager';
import { VpnIpc, VpnUiMessage } from '../common/VpnIpc';
import { VpnNotification, NotifyState } from '../notification/VpnNotification';
import { VpnTray, TrayCommand } from '../tray/VpnTray';
import {
  SettingsStore,
  VpnSettings,
  SavedCredentials,
  defaultSettings,
  ShowNotifyMode,
  PersistentConn
} from '../common/SettingsStore';

const DOMAIN = 0x0001;
const TAG = 'OpenVpnGui';
/* CLI 命令事件 ID（与 EntryAbility 一致）：应用已运行时 onNewWant 通知本页执行 */
const CLI_COMMAND_EVENT: number = 0x10001;
const APP_LOG_PATH: string = '/data/storage/el2/base/cache/vpnext.log';

/** 文件日志（hilog 抓不到时用，便于 hdc 定位） */
function appFileLog(msg: string): void {
  try {
    const file = fileFs.openSync(APP_LOG_PATH, fileFs.OpenMode.READ_WRITE | fileFs.OpenMode.CREATE | fileFs.OpenMode.APPEND);
    fileFs.writeSync(file.fd, `${new Date().toISOString()} [Index] ${msg}\n`);
    fileFs.closeSync(file);
  } catch (e) {
    // 忽略
  }
}

interface LogLine {
  text: string;
  level: number;  // 0=普通 1=错误 2=警告
}

@Entry
@Component
struct Index {
  // 配置相关
  @State hasConfig: boolean = false;
  @State configName: string = '';
  @State configFilePath: string = '';
  @State allConfigs: string[] = [];       // 所有配置文件（原版托盘菜单等效）
  @State selectedConfigIndex: number = 0; // 当前选中的配置

  // 连接状态
  @State statusText: string = '连接中';
  @State logLines: LogLine[] = [];
  @State bytesIn: number = 0;
  @State bytesOut: number = 0;
  @State isConnected: boolean = false;
  @State isConnecting: boolean = false;

  // 对话框
  @State showNoConfigDialog: boolean = false;
  @State showAuthDialog: boolean = false;
  @State authUsername: string = '';
  @State authPassword: string = '';
  @State savePassword: boolean = false;

  /* C 层 OpenVPN 是否在运行（定时查询，用于按钮权威状态） */
  @State coreRunning: boolean = false;
  /* 配置选择列表展开状态 */
  @State showConfigPicker: boolean = false;
  /* 会话内缓存凭据（与原版 GUI 行为一致：自动重试时静默重新提交） */
  private cachedUsername: string = '';
  private cachedPassword: string = '';

  private readonly versionText: string = 'OvpnLink 1.0.0/2.7.6';
  private configDir: string = '';

  /* 应用设置（连接前从 SettingsStore 加载；注意：成员变量不会触发 UI 重渲染，
   * 仅用于连接参数，符合"设置 → 下一次连接生效"的原版行为） */
  private appSettings: VpnSettings = defaultSettings();

  /* 服务端分配的真实 tun IP（ASSIGN_IP/CONNECTED 状态解析，如 10.96.0.17），
   * 用于 setupTun 动态配置 VpnConfig 地址（对齐原版 do_ifconfig 行为） */
  private assignedIp: string = '';

  /* CLI 凭据文件路径（aa start --ps authfile，透传给 C 层 --auth-user-pass） */
  private cliAuthfile: string = '';
  /* CLI 直接传凭据（aa start --ps username xxx --ps password yyy：
   * 非空时优先于 authfile/弹窗，对齐原版 openvpn --auth-user-pass 控制台输入习惯） */
  private cliUsername: string = '';
  private cliPassword: string = '';

  /* 重复通知静音状态（对齐原版 popup_mute_interval：N 小时内同一状态不重复通知） */
  private lastNotifyTime: number = 0;
  private lastNotifyState: number = -1;

  /* 扩展进程 → UI 的状态订阅 */
  private uiSubscriber: commonEventManager.CommonEventSubscriber | null = null;
  private lastUiSeq: number = 0;
  private uiPollTimer: number = -1;

  aboutToAppear(): void {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.configDir = `${context.filesDir}/config`;

      hilog.info(DOMAIN, TAG, `Config directory: ${this.configDir}`);
      VpnTray.setHandler((cmd: TrayCommand) => {
        this.onTrayCommand(cmd);
      });

      // 读取调试日志（如果存在）
      this.readDebugLog();

      // 请求通知授权（真机默认关闭，1600004；GUI 启动时弹窗请求一次，CLI 无头场景跳过）
      this.ensureNotificationEnabled();

      // 先订阅扩展进程事件，再扫描配置（避免自动连接时丢掉状态推送）
      this.setupCallbacks().then(() => {
        this.initSettingsAndScan();
      }).catch((err: Error) => {
        hilog.error(DOMAIN, TAG, `setupCallbacks error: ${JSON.stringify(err)}`);
        this.initSettingsAndScan();
      });

      /* CLI 命令热更新监听：应用已在运行时，EntryAbility.onNewWant 收到
       * aa start 命令 → emitter 通知本页执行（原版 WM_COPYDATA 等价） */
      emitter.on({ eventId: CLI_COMMAND_EVENT }, () => {
        hilog.info(DOMAIN, TAG, 'CLI command event received');
        this.processCliCommand();
      });
    } catch (err) {
      hilog.error(DOMAIN, TAG, `aboutToAppear error: ${JSON.stringify(err)}`);
      this.showNoConfigDialog = true;
    }
  }

  aboutToDisappear(): void {
    this.stopUiPoll();
    VpnIpc.unsubscribe(this.uiSubscriber);
    this.uiSubscriber = null;
  }

  /**
   * 请求通知授权（错误码 1600004 = 应用通知开关关闭）。
   * 真机默认关闭，必须 requestEnableNotification 弹窗授权一次；
   * CLI 无头启动（aa start --ps action=...）时跳过，避免打断无头流程。
   */
  private ensureNotificationEnabled(): void {
    try {
      /* CLI 命令场景跳过授权请求（无头模式不应弹窗） */
      const cliAction: string = AppStorage.get<string>('cliAction') ?? '';
      if (cliAction.length > 0) {
        return;
      }
      notificationManager.isNotificationEnabled().then((enabled: boolean) => {
        if (!enabled) {
          hilog.info(DOMAIN, TAG, 'notification disabled, requesting enable...');
          const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
          notificationManager.requestEnableNotification(context).then(() => {
            hilog.info(DOMAIN, TAG, 'notification enabled by user');
          }).catch((e: Error) => {
            hilog.warn(DOMAIN, TAG, 'notification enable rejected: %{public}s', JSON.stringify(e));
          });
        }
      }).catch((e: Error) => {
        hilog.warn(DOMAIN, TAG, 'isNotificationEnabled error: %{public}s', JSON.stringify(e));
      });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'ensureNotificationEnabled error: %{public}s', JSON.stringify(e));
    }
  }

  /**
   * 加载设置后扫描配置目录；若开启"自动重启"则自动连接上次活动的配置
   * （对齐原版 enable_auto_restart：启动时恢复活动连接）
   */
  private async initSettingsAndScan(): Promise<void> {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      await SettingsStore.getInstance().init(context);
      this.appSettings = await SettingsStore.getInstance().get();
      if (this.appSettings.configDir.length > 0) {
        this.configDir = this.appSettings.configDir;
      }
      hilog.info(DOMAIN, TAG, `settings loaded, configDir=${this.configDir} ext=${this.appSettings.configExt}`);

      // 扫描配置目录
      this.scanConfigDirectory();

      /* 自动重启：启动时自动连接上次活动的配置（对齐原版 enable_auto_restart）。
       * 注意 scanConfigDirectory 在单配置时会自动连接，这里处理多配置场景 */
      if (this.appSettings.autoRestart && this.appSettings.lastConfigName !== '') {
        const idx: number = this.allConfigs.indexOf(this.appSettings.lastConfigName);
        if (idx >= 0 && !this.isConnecting && !this.isConnected) {
          hilog.info(DOMAIN, TAG, `auto-restart: connecting to ${this.appSettings.lastConfigName}`);
          this.selectConfig(idx);
          this.startConnection();
        }
      }

      /* CLI 命令（aa start --ps action=...）：在设置/扫描完成后执行。
       * 优先级高于自动重启（CLI 显式命令优先） */
      this.processCliCommand();
    } catch (err) {
      hilog.error(DOMAIN, TAG, `initSettingsAndScan error: ${JSON.stringify(err)}`);
    }
  }

  /**
   * 执行 CLI 命令（对齐原版 openvpn-gui --command 系列）。
   * 命令由 EntryAbility.onCreate/onNewWant 解析 aa start 的 --ps 参数存入 AppStorage。
   */
  private async processCliCommand(): Promise<void> {
    try {
      const action: string = AppStorage.get<string>('cliAction') ?? '';
      if (action.length === 0) {
        return;
      }
      /* 读取后立即清空，避免同进程后续启动重复执行 */
      AppStorage.setOrCreate('cliAction', '');
      const profile: string = AppStorage.get<string>('cliProfile') ?? '';
      const authfile: string = AppStorage.get<string>('cliAuthfile') ?? '';
      const headless: string = AppStorage.get<string>('cliHeadless') ?? '';
      const username: string = AppStorage.get<string>('cliUsername') ?? '';
      const password: string = AppStorage.get<string>('cliPassword') ?? '';
      AppStorage.setOrCreate('cliProfile', '');
      AppStorage.setOrCreate('cliAuthfile', '');
      AppStorage.setOrCreate('cliHeadless', '');
      AppStorage.setOrCreate('cliUsername', '');
      AppStorage.setOrCreate('cliPassword', '');
      this.cliAuthfile = authfile;
      this.cliUsername = username;
      this.cliPassword = password;
      hilog.info(DOMAIN, TAG, `CLI command: action=${action} profile=${profile} authfile=${authfile} headless=${headless}`);
      appFileLog(`CLI command: action=${action} profile=${profile} authfile=${authfile} headless=${headless}`);

      if (action === 'version') {
        /* FR-4.18-12 版本与帮助：对齐原版 openvpn --version */
        const ver: string = 'OpenVPN 2.7.6 [git:v2.7.6/327a33de2aa21883] (OpenSSL 3.x, LZO, LZ4, AEAD, DCO)';
        const info: string = `${this.versionText}\n${ver}`;
        hilog.info(DOMAIN, TAG, `version: ${ver}`);
        appFileLog(`version: ${ver}`);
        this.appendLog(info);
        return;
      }

      if (action === 'help') {
        /* FR-4.18-12 帮助：对齐原版 openvpn --help（独立命令） */
        const help: string = `${this.versionText}\n` +
          'OvpnLink\n' +
          '用法：aa start -b com.example.openvpnnext -a EntryAbility --ps action <命令>\n' +
          '命令列表：\n' +
          '  connect <profile>   连接指定配置（可加 --ps username/password 或 --ps authfile <路径>）\n' +
          '  disconnect          断开当前连接\n' +
          '  rescan              重新扫描配置目录\n' +
          '  version             显示版本信息\n' +
          '  help                显示本帮助\n' +
          '  smoke               双隧道冒烟测试';
        hilog.info(DOMAIN, TAG, `help: ${help}`);
        appFileLog(`help: ${help}`);
        this.appendLog(help);
        return;
      }

      if (action === 'connect' || action === 'reconnect') {
        /* CLI 直接传凭据 → 存入会话缓存，onAuthRequest 自动认证（优先于 authfile/弹窗） */
        if (this.cliUsername.length > 0) {
          this.cachedUsername = this.cliUsername;
          this.cachedPassword = this.cliPassword;
          this.authUsername = this.cliUsername;
          this.authPassword = this.cliPassword;
          appFileLog(`CLI credentials provided for ${profile}: user=${this.cliUsername}`);
        }
        if (profile.length > 0) {
          const idx: number = this.allConfigs.indexOf(profile);
          if (idx >= 0) {
            /* 已连接/连接中先断开（对齐原版 reconnect 语义） */
            if (this.isConnected || this.isConnecting || this.coreRunning) {
              await this.stopVpnSession();
              this.isConnected = false;
              this.isConnecting = false;
              this.statusText = '已断开';
            }
            this.selectConfig(idx);
            this.startConnection();
          } else {
            hilog.error(DOMAIN, TAG, `CLI: config not found: ${profile}`);
            appFileLog(`CLI: config not found: ${profile}`);
          }
        } else {
          /* 无 profile：连接当前选中配置（原版 --connect 不带参数的等价） */
          this.startConnection();
        }
      } else if (action === 'disconnect' || action === 'disconnect_all') {
        try {
          await this.stopVpnSession();
          this.isConnected = false;
          this.isConnecting = false;
          this.statusText = '已断开';
          hilog.info(DOMAIN, TAG, 'CLI: disconnected');
          appFileLog('CLI: disconnected');
        } catch (e) {
          hilog.error(DOMAIN, TAG, `CLI disconnect error: ${JSON.stringify(e)}`);
        }
      } else if (action === 'rescan') {
        this.scanConfigDirectory();
        hilog.info(DOMAIN, TAG, 'CLI: rescan done');
      } else if (action === 'smoke') {
        /* 双隧道冒烟验证（多连接前置闸门）：验证系统是否支持并发多 VPN */
        appFileLog('CLI: smoke test start');
        const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
        const result: string = await VpnServiceManager.getInstance().smokeTestDualTunnel(context as object);
        appFileLog(`CLI: smoke test result -> ${result}`);
        hilog.info(DOMAIN, TAG, `CLI: smoke test result -> ${result}`);
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, `processCliCommand error: ${JSON.stringify(err)}`);
      appFileLog(`processCliCommand CATCH: ${JSON.stringify(err)}`);
    }
  }

  /**
   * 读取 C++ 层的调试日志
   */
  private readDebugLog(): void {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;

      interface LogFile {
        name: string;
        label: string;
      }

      const logFiles: LogFile[] = [
        { name: 'openvpn_debug.log', label: 'C++' },
        { name: 'openvpn_exit.log', label: '退出' },
        { name: 'openvpn_signal.log', label: '信号' },
        { name: 'parse_argv.log', label: 'parse_argv' },
      ];

      for (const logFile of logFiles) {
        const logPath = `${context.cacheDir}/${logFile.name}`;
        try {
          const stat = fs.statSync(logPath);
          if (stat.size > 0) {
            const file = fs.openSync(logPath, fs.OpenMode.READ_ONLY);
            const buf = new ArrayBuffer(stat.size);
            fs.readSync(file.fd, buf);
            fs.closeSync(file);

            const content = String.fromCharCode(...new Uint8Array(buf));
            /* 仅输出到 hilog 调试，不显示在界面（与 Windows 原版一致） */
            hilog.info(DOMAIN, TAG, `=== ${logFile.label} Log ===\n${content}`);
          }
        } catch (err) {
          // 文件不存在或读取失败，忽略
        }
      }
    } catch (err) {
      // 整体读取失败，忽略
    }
  }

  /**
   * 扫描配置目录 - 参考 Windows 的 BuildFileList 逻辑
   */
  private scanConfigDirectory(): void {
    try {
      // 检查目录是否存在
      const stat = fs.statSync(this.configDir);
      if (!stat.isDirectory()) {
        hilog.warn(DOMAIN, TAG, 'Config path is not a directory');
        this.allConfigs = [];
        this.showNoConfigDialog = true;
        this.refreshTray();
        return;
      }

      // 列出目录中的文件
      const files = fs.listFileSync(this.configDir);
      hilog.info(DOMAIN, TAG, `Found ${files.length} items in config directory`);

      // 扩展名（对齐原版 Advanced 页 ext_string：默认 ovpn，可自定义）
      const ext: string = (this.appSettings.configExt && this.appSettings.configExt.length > 0)
        ? this.appSettings.configExt.toLowerCase() : 'ovpn';
      const suffix: string = ext.startsWith('.') ? ext : `.${ext}`;

      /* 配置菜单视图（鸿蒙化语义，对齐原版 config_menu_view）：
       * - 扁平化：只扫描根目录（平铺）
       * - 自动/嵌套化：递归子目录，配置名显示为 "子目录/文件名" */
      const nested: boolean = (this.appSettings.menuView !== 1);  // 0=auto, 2=nested
      const ovpnFiles: string[] = [];
      this.collectConfigs(this.configDir, suffix, nested, '', ovpnFiles);

      if (ovpnFiles.length === 0) {
        hilog.info(DOMAIN, TAG, 'No .ovpn files found');
        this.allConfigs = [];
        this.hasConfig = false;
        this.showNoConfigDialog = true;
        this.refreshTray();
        return;
      }

      // 保存所有配置（原版托盘菜单列出全部配置供选择）
      this.allConfigs = ovpnFiles.map((f: string) => {
        if (f.toLowerCase().endsWith(suffix)) {
          return f.substring(0, f.length - suffix.length);
        }
        return f;
      });
      this.hasConfig = true;
      this.showNoConfigDialog = false;

      // 默认选中第一个配置文件
      this.selectedConfigIndex = 0;
      this.selectConfig(0);

      hilog.info(DOMAIN, TAG, `Loaded config: ${this.configName}`);

      // 参考 Windows 原版：如果只有一个配置，自动启动连接
      if (ovpnFiles.length === 1) {
        this.startConnection();
      }
      this.refreshTray();
    } catch (err) {
      const error = err as Error;
      hilog.error(DOMAIN, TAG, `scanConfigDirectory error: ${error.message}`);
      this.hasConfig = false;
      this.showNoConfigDialog = true;
      this.refreshTray();
    }
  }

  /**
   * 递归收集配置文件（菜单视图分组，对齐原版 config_menu_view）
   * @param dir    当前目录
   * @param suffix 配置扩展名（含点）
   * @param nested 是否递归子目录（flat 时 false）
   * @param prefix 目录前缀（如 "sub/"），用于分组显示
   * @param out    收集结果（相对 configDir 的路径，如 "sub/name.ovpn"）
   */
  private collectConfigs(dir: string, suffix: string, nested: boolean, prefix: string, out: string[]): void {
    try {
      const items = fs.listFileSync(dir);
      for (const item of items) {
        const full = `${dir}/${item}`;
        try {
          const st = fs.statSync(full);
          if (st.isDirectory()) {
            if (nested) {
              this.collectConfigs(full, suffix, nested, `${prefix}${item}/`, out);
            }
          } else if (item.toLowerCase().endsWith(suffix)) {
            out.push(`${prefix}${item}`);
          }
        } catch (e) {
          hilog.warn(DOMAIN, TAG, `collectConfigs stat failed: ${item}`);
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `collectConfigs list failed: ${dir}`);
    }
  }

  /* 选中一个配置文件（等效原版托盘菜单点击配置项）。
   * 切换配置时若正在连接/已连接，必须先停掉旧连接（原版 GUI 切换配置 = 断开+换配置），
   * 否则 C 层 g_config_path 与旧连接状态不一致，导致后续连接失效。 */
  private selectConfig(index: number): void {
    if (index < 0 || index >= this.allConfigs.length) {
      return;
    }
    if (this.selectedConfigIndex === index && (this.isConnected || this.isConnecting)) {
      /* 点击的是当前配置且正在连接，只收起选择列表，不打断连接 */
      this.showConfigPicker = false;
      return;
    }
    /* 切换前停止旧连接 */
    if (this.isConnected || this.isConnecting || this.coreRunning) {
      hilog.info(DOMAIN, TAG, 'selectConfig: stopping previous connection');
      this.stopVpnSession();
      this.isConnected = false;
      this.isConnecting = false;
      this.statusText = '已断开';
      this.cachedUsername = '';
      this.cachedPassword = '';
    }
    this.selectedConfigIndex = index;
    this.configName = this.allConfigs[index];
    const ext: string = (this.appSettings.configExt && this.appSettings.configExt.length > 0)
      ? this.appSettings.configExt.toLowerCase() : 'ovpn';
    const suffix: string = ext.startsWith('.') ? ext : `.${ext}`;
    this.configFilePath = `${this.configDir}/${this.allConfigs[index]}${suffix}`;
    this.showConfigPicker = false;
    hilog.info(DOMAIN, TAG, `Selected config: ${this.configName}`);
  }

  /**
   * 启动 OpenVPN 连接：先拉起 VpnExtAbility，在扩展进程内创建 tun 并运行核心。
   */
  private startConnection(): void {
    this.startConnectionAsync();
  }

  private async startConnectionAsync(): Promise<void> {
    try {
      hilog.info(DOMAIN, TAG, `Starting OpenVPN for config: ${this.configName}`);
      hilog.info(DOMAIN, TAG, `Config file path: ${this.configFilePath}`);

      this.isConnecting = true;
      this.isConnected = false;
      this.statusText = '连接中';
      this.coreRunning = true;
      this.assignedIp = '';

      try {
        const stat = fs.statSync(this.configFilePath);
        hilog.info(DOMAIN, TAG, `Config file size: ${stat.size} bytes`);
      } catch (fileErr) {
        const error = fileErr as Error;
        hilog.error(DOMAIN, TAG, `Config file not accessible: ${error.message}`);
        this.appendLog(`配置文件不可读: ${error.message}`);
        this.isConnecting = false;
        this.coreRunning = false;
        this.statusText = '配置文件错误';
        return;
      }

      const startJson: string = JSON.stringify({
        name: this.configName,
        configFile: this.configFilePath,
        proxyMode: this.appSettings.proxyMode,
        proxySubType: this.appSettings.proxySubType,
        proxyServer: this.appSettings.proxyServer,
        proxyPort: this.appSettings.proxyPort,
        proxyUsername: this.appSettings.proxyUsername,
        proxyPassword: this.appSettings.proxyPassword,
        silent: this.appSettings.silentConn,
        appendLog: this.appSettings.appendLog,
        mgmtPortOffset: this.appSettings.mgmtPortOffset,
        authFile: this.cliAuthfile
      });

      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const bundleName: string = context.abilityInfo.bundleName;
      VpnIpc.writePending(context.filesDir, startJson);
      const want: Want = VpnIpc.buildExtWant(bundleName, startJson);

      hilog.info(DOMAIN, TAG, 'Calling startVpnExtensionAbility');
      appFileLog('startVpnExtensionAbility + connect command');
      try {
        await vpnExtension.startVpnExtensionAbility(want);
        appFileLog('startVpnExtensionAbility resolved');
      } catch (extErr) {
        /* 扩展已在运行时再次 start 可能报错，仍然下发 connect 命令 */
        appFileLog(`startVpnExtensionAbility: ${JSON.stringify(extErr)}`);
        hilog.warn(DOMAIN, TAG, `startVpnExtensionAbility: ${JSON.stringify(extErr)}`);
      }
      VpnIpc.publishToExt('connect', startJson);

      this.appSettings.lastConfigName = this.configName;
      SettingsStore.getInstance().save(this.appSettings);
    } catch (err) {
      const error = err as Error;
      hilog.error(DOMAIN, TAG, `startConnection error: ${error.message}`);
      this.appendLog(`启动失败: ${error.message}`);
      this.isConnecting = false;
      this.coreRunning = false;
      this.statusText = '启动失败';
    }
  }

  private async stopVpnSession(): Promise<void> {
    VpnIpc.publishToExt('stop');
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const want: Want = {
        bundleName: context.abilityInfo.bundleName,
        abilityName: 'VpnExtAbility',
        moduleName: 'entry'
      };
      /* 给扩展一点时间 stop 核心并 destroy tun，再停扩展进程 */
      await this.sleep(500);
      await vpnExtension.stopVpnExtensionAbility(want);
      appFileLog('stopVpnExtensionAbility resolved');
    } catch (err) {
      appFileLog(`stopVpnExtensionAbility: ${JSON.stringify(err)}`);
    }
    this.coreRunning = false;
  }

  private sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(() => {
        resolve();
      }, ms);
    });
  }

  /**
   * 创建配置目录
   */
  private createConfigDirectory(): void {
    try {
      fs.mkdirSync(this.configDir);
      hilog.info(DOMAIN, TAG, `Config directory created: ${this.configDir}`);

      this.getUIContext().showAlertDialog({
        message: `配置目录已创建：\n${this.configDir}\n\n请将 .ovpn 配置文件放入该目录，然后重启应用。`,
        confirm: {
          value: '确定',
          action: () => {}
        }
      });
    } catch (err) {
      const error = err as Error;
      if (error.message.includes('File exists')) {
        this.getUIContext().showAlertDialog({
          message: `配置目录已存在：\n${this.configDir}\n\n请将 .ovpn 配置文件放入该目录，然后重启应用。`,
          confirm: {
            value: '确定',
            action: () => {}
          }
        });
      } else {
        hilog.error(DOMAIN, TAG, `Create directory error: ${error.message}`);
        this.getUIContext().showAlertDialog({
          message: `创建目录失败：${error.message}`,
          confirm: {
            value: '确定',
            action: () => {}
          }
        });
      }
    }
  }

  private async setupCallbacks(): Promise<void> {
    try {
      this.uiSubscriber = await VpnIpc.subscribeUi((msg: VpnUiMessage) => {
        this.onVpnUiMessage(msg);
      });
      appFileLog('UI vpn event subscriber ready');
      this.startUiPoll();
    } catch (err) {
      hilog.error(DOMAIN, TAG, `setupCallbacks error: ${JSON.stringify(err)}`);
      this.startUiPoll();
    }
  }

  private startUiPoll(): void {
    if (this.uiPollTimer >= 0) {
      return;
    }
    this.uiPollTimer = setInterval(() => {
      this.drainUiFile();
    }, 250);
  }

  private stopUiPoll(): void {
    if (this.uiPollTimer >= 0) {
      clearInterval(this.uiPollTimer);
      this.uiPollTimer = -1;
    }
  }

  private drainUiFile(): void {
    const msg: VpnUiMessage | null = VpnIpc.readLastUiEvent();
    if (msg !== null && msg.seq > this.lastUiSeq) {
      this.onVpnUiMessage(msg);
    }
  }

  private onVpnUiMessage(msg: VpnUiMessage): void {
    if (msg.seq > 0 && msg.seq <= this.lastUiSeq) {
      return;
    }
    if (msg.seq > this.lastUiSeq) {
      this.lastUiSeq = msg.seq;
    }
    if (msg.type === 'status') {
      this.onExtStatus(msg.payload);
    } else if (msg.type === 'log') {
      this.onExtLog(msg.payload);
    } else if (msg.type === 'state') {
      this.onExtState(msg.payload);
    } else if (msg.type === 'bytecount') {
      const parts = msg.payload.split(',');
      if (parts.length === 2) {
        this.bytesIn = parseInt(parts[0]);
        this.bytesOut = parseInt(parts[1]);
      }
    } else if (msg.type === 'auth') {
      this.onExtAuth(msg.payload);
    } else if (msg.type === 'error') {
      hilog.error(DOMAIN, TAG, `ext error: ${msg.payload}`);
      this.appendLog(msg.payload);
      if (msg.payload.indexOf('虚拟网卡') >= 0 || msg.payload.indexOf('启动失败') >= 0) {
        this.isConnecting = false;
        this.isConnected = false;
        this.coreRunning = false;
        this.statusText = '连接失败';
      }
    } else if (msg.type === 'started') {
      hilog.info(DOMAIN, TAG, 'OpenVPN started in VpnExtAbility');
      appFileLog('OpenVPN started in VpnExtAbility');
    }
  }

  private onExtStatus(msg: string): void {
    hilog.info(DOMAIN, TAG, `Status: ${msg}`);
    if (msg.includes('EXITED')) {
      this.isConnected = false;
      this.isConnecting = false;
      this.coreRunning = false;
      this.statusText = '已断开';
      if (this.appSettings.persistentConn === PersistentConn.MANUAL
        || this.appSettings.persistentConn === PersistentConn.DISABLED) {
        this.configName = '';
        this.selectedConfigIndex = -1;
        hilog.info(DOMAIN, TAG, 'persistent-conn disabled: cleared config selection');
      }
    }
  }

  private onExtLog(line: string): void {
    const sep = line.indexOf('|');
    if (sep > 0 && sep < 3) {
      const level = parseInt(line.substring(0, sep));
      const text = line.substring(sep + 1);
      this.appendLogLevel(text, level);
    } else {
      this.appendLog(line);
    }
  }

  private onExtAuth(_info: string): void {
    hilog.info(DOMAIN, TAG, 'Auth request received');
    if (this.cachedUsername !== '') {
      hilog.info(DOMAIN, TAG, 'Using cached credentials');
      VpnIpc.publishToExt('sendAuth', '', this.cachedUsername, this.cachedPassword);
      this.authUsername = this.cachedUsername;
      this.authPassword = this.cachedPassword;
    } else {
      const store = SettingsStore.getInstance();
      store.getCredentials(this.configName).then((cred: SavedCredentials) => {
        if (cred.username !== '' && cred.password !== '') {
          hilog.info(DOMAIN, TAG, 'Using saved credentials (auto auth)');
          appFileLog(`auto auth with saved credentials for ${this.configName}`);
          VpnIpc.publishToExt('sendAuth', '', cred.username, cred.password);
          this.cachedUsername = cred.username;
          this.cachedPassword = cred.password;
          this.authUsername = cred.username;
          this.authPassword = cred.password;
          this.showAuthDialog = false;
        } else {
          this.showAuthDialog = true;
        }
      }).catch((e: Error) => {
        hilog.error(DOMAIN, TAG, `getCredentials error: ${JSON.stringify(e)}`);
        this.showAuthDialog = true;
      });
    }
  }

  private onExtState(data: string): void {
    const sep = data.indexOf('|');
    const state = sep >= 0 ? data.substring(0, sep) : data;
    const detail = sep >= 0 ? data.substring(sep + 1) : '';

    if (state === 'ASSIGN_IP' || state === 'CONNECTED' || state === 'RECONNECTING') {
      const ipSep = detail.lastIndexOf('|');
      if (ipSep >= 0 && ipSep + 1 < detail.length) {
        this.assignedIp = detail.substring(ipSep + 1);
        appFileLog(`assignedIp updated (${state}): ${this.assignedIp}`);
      }
    }
    hilog.info(DOMAIN, TAG, `State: ${state} (${detail})`);

    let notifyState: NotifyState = NotifyState.DISCONNECTED;
    if (state === 'CONNECTED') {
      this.isConnected = true;
      this.isConnecting = false;
      this.coreRunning = true;
      this.statusText = '已连接';
      notifyState = NotifyState.CONNECTED;
      if (this.showAuthDialog) {
        this.showAuthDialog = false;
        hilog.info(DOMAIN, TAG, 'auth dialog closed on CONNECTED');
      }
    } else if (state === 'CONNECTING' || state === 'WAIT' || state === 'AUTH' || state === 'GET_CONFIG' || state === 'ASSIGN_IP') {
      this.isConnecting = true;
      this.isConnected = false;
      this.statusText = '连接中...';
      notifyState = NotifyState.CONNECTING;
    } else if (state === 'RECONNECTING') {
      this.isConnecting = true;
      this.isConnected = false;
      this.statusText = '重新连接中...';
      notifyState = NotifyState.CONNECTING;
    } else if (state === 'EXITING') {
      this.isConnected = false;
      this.isConnecting = false;
      this.coreRunning = false;
      this.statusText = '已断开';
      notifyState = NotifyState.DISCONNECTING;
    }

    let shouldNotify: boolean = true;
    const showNotif: ShowNotifyMode = this.appSettings.showNotification;
    if (this.appSettings.silentConn || showNotif === ShowNotifyMode.NEVER
      || this.appSettings.messageDisplay === 1) {
      shouldNotify = false;
    } else if (showNotif === ShowNotifyMode.ON_CONNECT) {
      shouldNotify = (state === 'CONNECTED' || state === 'EXITING');
    }

    const muteMs: number = this.appSettings.repeatMsgMuteHours * 3600 * 1000;
    const nowMs: number = Date.now();
    if (shouldNotify && muteMs > 0 && notifyState === this.lastNotifyState
      && nowMs - this.lastNotifyTime < muteMs) {
      shouldNotify = false;
    }

    if (shouldNotify) {
      try {
        const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
        let detail: string = '';
        if (state === 'CONNECTED' && this.assignedIp.length > 0) {
          detail = `IP ${this.assignedIp}`;
        }
        VpnNotification.getInstance().publish(ctx, notifyState, this.configName, detail);
        this.lastNotifyState = notifyState;
        this.lastNotifyTime = nowMs;
        appFileLog(`notify publish state=${state} config=${this.configName} detail=${detail}`);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'notify update skipped: %{public}s', JSON.stringify(e));
        appFileLog(`notify publish skipped: ${JSON.stringify(e)}`);
      }
    }
    this.refreshTray();
  }

  private appendLog(line: string): void {
    this.appendLogLevel(line, 0);
  }

  private appendLogLevel(line: string, level: number): void {
    try {
      /* 日志行已由 C 层带上 OpenVPN 时间戳（Windows 同款格式），直接显示 */
      this.logLines.push({ text: line, level: level });

      if (this.logLines.length > 500) {
        this.logLines.splice(0, 100);
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, `appendLog error`);
    }
  }

  /* 日志颜色（参考 Windows OpenVPN GUI） */
  private logColor(level: number): string {
    if (level === 1) {
      return '#d1242f';  // 错误：红色
    }
    if (level === 2) {
      return '#c67b00';  // 警告：橙色
    }
    return '#000000';    // 普通：黑色
  }

  /** 托盘图标：未连接 / 连接中 / 已连接。 */
  private trayIconName(): string {
    if (this.isConnected) {
      return 'connected';
    }
    if (this.isConnecting) {
      return 'connecting';
    }
    return 'disconnected';
  }

  private refreshTray(): void {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const tip: string = this.configName.length > 0 ? `${this.statusText} ${this.configName}` : this.statusText;
      VpnTray.sync(context, this.allConfigs, tip, this.trayIconName());
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'refreshTray skipped: %{public}s', JSON.stringify(e));
    }
  }

  private pathOf(name: string): string {
    const ext: string = (this.appSettings.configExt && this.appSettings.configExt.length > 0)
      ? this.appSettings.configExt.toLowerCase() : 'ovpn';
    const suffix: string = ext.startsWith('.') ? ext : `.${ext}`;
    return `${this.configDir}/${name}${suffix}`;
  }

  /** 从最小化恢复主窗口。托盘左键、显示状态、显示日志都走这里。 */
  private async showMainWindow(): Promise<void> {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const win: window.Window = await window.getLastWindow(context);
      await win.showWindow();
      await win.recover();
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'showMainWindow: %{public}s', JSON.stringify(e));
    }
  }

  private onTrayCommand(cmd: TrayCommand): void {
    hilog.info(DOMAIN, TAG, 'tray command: %{public}s %{public}s', cmd.action, cmd.configName);
    if (cmd.action === 'show' || cmd.action === 'status' || cmd.action === 'log') {
      this.showMainWindow();
      return;
    }
    if (cmd.action === 'import') {
      this.showMainWindow().then(() => {
        this.importConfig();
      });
      return;
    }
    if (cmd.action === 'settings') {
      this.showMainWindow().then(() => {
        this.getUIContext().getRouter().pushUrl({ url: 'pages/Settings' });
      });
      return;
    }
    if (cmd.action === 'exit') {
      this.stopVpnSession().then(() => {
        const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
        context.terminateSelf();
      });
      return;
    }
    if (cmd.action === 'edit') {
      this.showMainWindow().then(() => {
        router.pushUrl({
          url: 'pages/Editor',
          params: { path: this.pathOf(cmd.configName), name: cmd.configName }
        });
      });
      return;
    }
    if (cmd.action === 'clearpass') {
      SettingsStore.getInstance().clearCredentials(cmd.configName).then(() => {
        if (this.configName === cmd.configName) {
          this.cachedUsername = '';
          this.cachedPassword = '';
        }
        promptAction.showToast({ message: `已清除 ${cmd.configName} 的已保存密码`, duration: 2000 });
      });
      return;
    }
    const idx: number = this.allConfigs.indexOf(cmd.configName);
    if (idx < 0) {
      return;
    }
    if (cmd.action === 'disconnect') {
      if (this.configName === cmd.configName && (this.isConnected || this.isConnecting || this.coreRunning)) {
        this.onDisconnect();
      }
      return;
    }
    if (cmd.action === 'connect') {
      this.showMainWindow();
      if (this.selectedConfigIndex !== idx) {
        this.selectConfig(idx);
      }
      if (!this.isConnected && !this.isConnecting) {
        this.startConnection();
      }
      return;
    }
    if (cmd.action === 'reconnect') {
      this.showMainWindow();
      if (this.selectedConfigIndex !== idx) {
        this.selectConfig(idx);
      }
      this.onReconnect();
    }
  }

  /* 隐藏窗口到后台（等效原版 OpenVPN GUI 的 Hide：最小化窗口，进程常驻，
   * 点击任务栏/桌面图标恢复）。VPN 连接不受影响，继续后台运行。 */
  private async hideWindow(): Promise<void> {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const win: window.Window = await window.getLastWindow(context);
      await win.minimize();
      hilog.info(DOMAIN, TAG, 'window minimized (hidden to background)');
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'hide window failed: %{public}s', JSON.stringify(e));
    }
  }

  /* 取消认证：与原版 Windows OpenVPN GUI 一致——用户取消认证即拒绝连接。 */
  private cancelAuth(): void {
    try {
      hilog.info(DOMAIN, TAG, 'Auth cancelled, stopping connection');
      this.showAuthDialog = false;
      this.cachedUsername = '';
      this.cachedPassword = '';
      this.stopVpnSession();
      this.isConnecting = false;
      this.isConnected = false;
      this.statusText = '已断开';
    } catch (err) {
      hilog.error(DOMAIN, TAG, `cancelAuth error: ${JSON.stringify(err)}`);
    }
  }

  private onDisconnect(): void {
    try {
      hilog.info(DOMAIN, TAG, 'Disconnect requested');
      this.stopVpnSession();
      this.isConnecting = false;
      this.statusText = '断开中...';
    } catch (err) {
      hilog.error(DOMAIN, TAG, `Disconnect error`);
    }
  }

  private onReconnect(): void {
    try {
      if (this.isConnected || this.isConnecting) {
        hilog.info(DOMAIN, TAG, 'Reconnect: SIGHUP via extension');
        VpnIpc.publishToExt('reconnect');
        this.isConnecting = true;
        this.isConnected = false;
        this.statusText = '重新连接中...';
      } else {
        hilog.info(DOMAIN, TAG, 'Reconnect: start new connection');
        this.startConnection();
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, `Reconnect error`);
    }
  }

  /* 导入配置（对齐原版 --import）：文件选择器选 .ovpn → 复制到 config 目录 → 重新扫描 */
  private async importConfig(): Promise<void> {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const documentPicker = new picker.DocumentViewPicker(context);
      const uris: Array<string> = await documentPicker.select({ maxSelectNumber: 1 });
      if (uris.length === 0) {
        return;  // 用户取消选择
      }
      const srcUri: string = uris[0];
      /* 从 uri 提取文件名（picker uri 形如 file://media/.../xxx.ovpn 或 datashare:///...） */
      const segs: string[] = srcUri.split('/');
      let fileName: string = segs[segs.length - 1] ?? 'imported.ovpn';
      if (!fileName.toLowerCase().endsWith('.ovpn')) {
        fileName = `${fileName}.ovpn`;
      }
      const destPath: string = `${this.configDir}/${fileName}`;
      hilog.info(DOMAIN, TAG, `import: ${srcUri} -> ${destPath}`);

      /* 读源文件 → 写目标（pick uri 不能直接 fs.copy，需 open + read/write） */
      const srcFile = fs.openSync(srcUri, fs.OpenMode.READ_ONLY);
      const stat = fs.statSync(srcFile.fd);
      const buf = new ArrayBuffer(stat.size);
      fs.readSync(srcFile.fd, buf);
      fs.closeSync(srcFile);

      const destFile = fs.openSync(destPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.writeSync(destFile.fd, buf);
      fs.closeSync(destFile);

      hilog.info(DOMAIN, TAG, `imported: ${fileName}`);
      appFileLog(`config imported: ${fileName}`);
      /* 重新扫描，新配置出现在列表 */
      this.scanConfigDirectory();
      /* 自动选中新导入的配置 */
      const idx: number = this.allConfigs.indexOf(fileName.replace('.ovpn', ''));
      if (idx >= 0) {
        this.selectConfig(idx);
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, `importConfig error: ${JSON.stringify(err)}`);
      appFileLog(`importConfig CATCH: ${JSON.stringify(err)}`);
    }
  }

  private formatBytes(bytes: number): string {
    if (bytes === 0) return '0 B';
    if (bytes < 1024) return `${bytes} B`;
    return `${(bytes / 1024).toFixed(1)} KB`;
  }

  // ========== 无配置提示对话框 ==========
  @Builder
  NoConfigDialog() {
    Column() {
      Row() {
        Text('OvpnLink')
          .fontSize(13)
          .fontColor('#000000')
          .fontWeight(FontWeight.Bold)
          .padding({ left: 10 })
      }
      .width('100%')
      .height(32)
      .backgroundColor('#ffffff')
      .border({ width: { bottom: 1 }, color: '#d0d7de' })

      Column({ space: 12 }) {
        Text('没有找到可读取的连接配置文件。')
          .fontSize(13)
          .fontColor('#000000')
          .width('100%')

        Text(`请使用「导入配置文件...」菜单，或将配置文件复制到「${this.configDir}」。`)
          .fontSize(13)
          .fontColor('#000000')
          .width('100%')
          .lineHeight(20)
      }
      .width('100%')
      .padding(20)
      .alignItems(HorizontalAlign.Start)

      Row({ space: 10 }) {
        Button('创建配置目录')
          .width(120)
          .height(28)
          .fontSize(12)
          .fontColor('#ffffff')
          .backgroundColor('#0969da')
          .onClick(() => {
            this.createConfigDirectory();
          })

        Blank()

        Button('确定')
          .width(80)
          .height(28)
          .fontSize(12)
          .fontColor('#000000')
          .backgroundColor('#e0e0e0')
          .onClick(() => {
            this.showNoConfigDialog = false;
          })
      }
      .width('100%')
      .padding({ left: 20, right: 20, bottom: 16 })
    }
    .width(500)
    .backgroundColor('#f0f0f0')
    .border({ width: 1, color: '#808080' })
  }

  // ========== 认证对话框 ==========
  @Builder
  AuthDialog() {
    Column() {
      // 标题栏（Windows 风格）
      Row() {
        Image($r('app.media.openvpn'))
          .width(16)
          .height(16)
          .margin({ right: 8 })

        Text(this.configName)
          .fontSize(12)
          .fontColor('#000000')
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        Text('×')
          .width(28)
          .height(28)
          .fontSize(18)
          .fontColor('#000000')
          .textAlign(TextAlign.Center)
          .onClick(() => {
            this.cancelAuth();
          })
      }
      .width('100%')
      .height(36)
      .padding({ left: 12, right: 4 })
      .backgroundColor('#f0f0f0')
      .border({ width: { bottom: 1 }, color: '#d0d0d0' })

      // 表单内容
      Column({ space: 14 }) {
        Row() {
          Text('用户名:')
            .width(80)
            .fontSize(13)
            .fontColor('#000000')

          TextInput({ text: this.authUsername, placeholder: '请输入用户名' })
            .layoutWeight(1)
            .height(32)
            .fontSize(13)
            .backgroundColor('#ffffff')
            .border({ width: 1, color: '#7f9db9' })
            .onChange((value: string) => {
              this.authUsername = value;
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        Row() {
          Text('密码:')
            .width(80)
            .fontSize(13)
            .fontColor('#000000')

          TextInput({ text: this.authPassword, placeholder: '请输入密码' })
            .layoutWeight(1)
            .height(32)
            .fontSize(13)
            .type(InputType.Password)
            .backgroundColor('#ffffff')
            .border({ width: 1, color: '#7f9db9' })
            .onChange((value: string) => {
              this.authPassword = value;
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        /* OTP 结合提示（对齐原版 auth_pass_concat_otp：密码框输入 "密码+OTP"） */
        if (this.appSettings.otpCombine) {
          Text('OTP 已启用：请在密码后直接输入动态口令（密码+OTP）')
            .fontSize(11)
            .fontColor('#57606a')
            .width('100%')
            .padding({ left: 80 })
        }

        Row() {
          Checkbox({ name: 'save' })
            .select(this.savePassword)
            .width(16)
            .height(16)
            .margin({ right: 6 })
            .onChange((value: boolean) => {
              this.savePassword = value;
            })

          Text('保存密码')
            .fontSize(12)
            .fontColor('#000000')
        }
        .width('100%')
        .padding({ left: 80 })

        Row({ space: 12 }) {
          Button('确定')
            .width(90)
            .height(30)
            .fontSize(13)
            .backgroundColor('#e1e1e1')
            .fontColor('#000000')
            .onClick(() => {
              try {
      VpnIpc.publishToExt('sendAuth', '', this.authUsername, this.authPassword);
      hilog.info(DOMAIN, TAG, 'sendAuth posted to VpnExtAbility');
                this.showAuthDialog = false;
                /* 会话内缓存（OpenVPN 重试时不重复弹窗） */
                this.cachedUsername = this.authUsername;
                this.cachedPassword = this.authPassword;
                /* 勾选"保存密码"→ 持久化（下次连接自动认证，对齐原版 allow_password） */
                if (this.savePassword && this.authUsername !== '' && this.authPassword !== '') {
                  SettingsStore.getInstance().saveCredentials(
                    this.configName, this.authUsername, this.authPassword);
                  appFileLog(`credentials saved for ${this.configName}`);
                }
              } catch (err) {
                hilog.error(DOMAIN, TAG, `Auth error: ${JSON.stringify(err)}`);
              }
            })

          Button('取消')
            .width(90)
            .height(30)
            .fontSize(13)
            .backgroundColor('#e1e1e1')
            .fontColor('#000000')
            .onClick(() => {
              this.cancelAuth();
            })
        }
        .width('100%')
        .justifyContent(FlexAlign.End)
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 18, bottom: 18 })
      .backgroundColor('#f5f5f5')
    }
    .width(420)
    .backgroundColor('#ffffff')
    .border({ width: 1, color: '#808080' })
    .borderRadius(4)
    .shadow({ radius: 8, color: '#40000000', offsetX: 0, offsetY: 4 })
  }

  // ========== 连接窗口 ==========
  /** 顶栏小按键（compact：自适应宽度、小字号，保证文字完整显示不被截断） */
  @Builder
  TopButton(label: string, action: () => void) {
    Button(label)
      .height(24)
      .fontSize(11)
      .fontColor('#000000')
      .backgroundColor('#e0e0e0')
      .padding({ left: 8, right: 8 })
      .margin({ left: 4 })
      .onClick(() => {
        action();
      })
  }

  @Builder
  ConnectionWindow() {
    Column() {
      // 配置选择行（原版托盘菜单列出全部配置供选择）
      // 布局：配置名占满剩余宽度 + 右侧一排小按键（compact，不截断文字）
      Row() {
        Text('配置文件:')
          .fontSize(12)
          .fontColor('#000000')
          .margin({ right: 6 })

        Text(this.configName)
          .fontSize(12)
          .fontColor('#000000')
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        if (this.allConfigs.length > 1) {
          this.TopButton('切换', () => {
            this.showConfigPicker = !this.showConfigPicker;
          })
        }

        if (this.configName !== '') {
          this.TopButton('编辑', () => {
            router.pushUrl({
              url: 'pages/Editor',
              params: { path: this.configFilePath, name: this.configName }
            });
          })
        }

        this.TopButton('导入', () => {
          this.importConfig();
        })

        this.TopButton('设置', () => {
          this.getUIContext().getRouter().pushUrl({ url: 'pages/Settings' });
        })
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 8, bottom: 8 })
      .backgroundColor('#ffffff')
      .border({ width: { bottom: 1 }, color: '#d0d7de' })

      // 配置选择下拉列表（等效原版托盘菜单；Scroll 保证配置多时可滚动，避免显示不全）
      if (this.showConfigPicker) {
        Scroll() {
          Column() {
            ForEach(this.allConfigs, (name: string, index: number) => {
              Row() {
                Text(name)
                  .fontSize(12)
                  .fontColor(index === this.selectedConfigIndex ? '#ffffff' : '#000000')
                  .layoutWeight(1)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })

                if (index === this.selectedConfigIndex) {
                  Text('✓')
                    .fontSize(12)
                    .fontColor('#ffffff')
                }
              }
              .width('100%')
              .padding({ left: 12, right: 12, top: 8, bottom: 8 })
              .backgroundColor(index === this.selectedConfigIndex ? '#0969da' : '#ffffff')
              .onClick(() => {
                this.selectConfig(index);
                this.showConfigPicker = false;
              })
            }, (name: string, index: number) => `${index}-${name}`)
          }
          .width('100%')
        }
        .width('100%')
        .height(Math.min(this.allConfigs.length * 34 + 6, 280))
        .scrollBar(BarState.Auto)
        .backgroundColor('#ffffff')
        .border({ width: { bottom: 1 }, color: '#d0d7de' })
      }

      Text(`当前状态: ${this.statusText}`)
        .width('100%')
        .fontSize(12)
        .fontColor('#000000')
        .padding({ left: 10, top: 6, bottom: 6 })
        .backgroundColor('#f0f0f0')
        .border({ width: { bottom: 1 }, color: '#d0d7de' })

      Scroll() {
        Column() {
          ForEach(this.logLines, (line: LogLine) => {
            Text(line.text)
              .fontSize(11)
              .fontFamily('Courier New')
              .fontColor(this.logColor(line.level))
              .width('100%')
              .padding({ left: 4, right: 4, top: 1, bottom: 1 })
          }, (line: LogLine, index: number) => `${index}`)
        }
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .layoutWeight(1)
      .backgroundColor('#ffffff')
      .scrollBar(BarState.On)
      .align(Alignment.TopStart)

      Column() {
        Row() {
          Text(`接收字节: ${this.formatBytes(this.bytesIn)} 发送字节: ${this.formatBytes(this.bytesOut)}`)
            .fontSize(11)
            .fontColor('#000000')
            .layoutWeight(1)

          Text(this.versionText)
            .fontSize(11)
            .fontColor('#000000')
        }
        .width('100%')
        .padding({ left: 10, right: 10, top: 6, bottom: 6 })

        Row() {
          Button('断开连接')
            .width(100)
            .height(26)
            .fontSize(12)
            .fontColor(this.isConnected || this.isConnecting ? '#000000' : '#808080')
            .backgroundColor('#e0e0e0')
            .enabled(this.isConnected || this.isConnecting)
            .onClick(() => this.onDisconnect())

          Button(this.isConnected || this.isConnecting ? '重新连接' : '连接')
            .width(100)
            .height(26)
            .fontSize(12)
            .fontColor('#000000')
            .backgroundColor('#e0e0e0')
            .margin({ left: 10 })
            .onClick(() => this.onReconnect())

          Blank()

          Button('隐藏')
            .width(80)
            .height(26)
            .fontSize(12)
            .fontColor('#000000')
            .backgroundColor('#e0e0e0')
            .onClick(() => {
              this.hideWindow();
            })
        }
        .width('100%')
        .padding({ left: 10, right: 10, bottom: 8 })
      }
      .width('100%')
      .backgroundColor('#f0f0f0')
      .border({ width: { top: 1 }, color: '#d0d7de' })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#ffffff')
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.hasConfig && !this.showNoConfigDialog) {
        this.ConnectionWindow()
      }

      if (this.showNoConfigDialog) {
        this.NoConfigDialog()
      }

      if (this.showAuthDialog) {
        Column() {
          this.AuthDialog()
        }
        .width('100%')
        .height('100%')
        .backgroundColor('#00000060')
        .justifyContent(FlexAlign.Center)
      }
    }
    .width('100%')
    .height('100%')
  }
}
