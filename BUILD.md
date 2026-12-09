
# SDK 命令行构建与双签名打包

使用 HarmonyOS SDK、OHPM、Hvigor 和官方签名工具构建，无需安装或启动 DevEco Studio。统一入口为 [tools/build.py](tools/build.py)，一次生成 Debug HAP、Release HAP、Release APP。文档与流水线使用相同入口，不再复制临时脚本。

## 1. 最低环境要求

| 项目 | 要求 |
| --- | --- |
| HarmonyOS SDK | 最低 HarmonyOS 6.1.1（API 24），含配套 Native / BiSheng 工具链 |
| 工程模型 | 6.1.1，使用与其兼容的 Command Line Tools / Hvigor |
| 主机 | Windows x64，或 Linux x64（建议 Ubuntu 22.04 / WSL2） |
| Python / Java | Python 3.9 及以上；配套 Java 或 JDK 17 |
| 其他工具 | Git，以及 Command Line Tools 配套的 Node.js、OHPM、Hvigor |
| 产品 / 模块 / 目标 | default / entry / default |
| 目标 ABI | arm64-v8a |

安装适合主机系统的 HarmonyOS Command Line Tools 及 SDK。Native 编译使用 SDK 的 CMake、Ninja 和 BiSheng，不需要主机 GCC。首次构建需要访问 OHPM / Hvigor 依赖源；离线流水线须准备缓存。不要跨 Windows / Linux 共用 oh_modules 和构建缓存。

OpenVPN 源码、OpenSSL 头文件和 ARM64 静态库已在 entry/src/main/cpp 中，无需构建 Windows OpenVPN，也没有 HNP 打包步骤。

## 2. 获取源码与设置环境

~~~bash
git clone --branch dev git@gitee.com:pcsanqi/ovpnlink.git
cd ovpnlink
~~~

正式流水线应检出指定提交或标签。设置 Command Line Tools 根目录后执行统一入口。

Linux / WSL2：

~~~bash
export CLT_DIR="$HOME/develop/command-line-tools"
export OVPN_SIGN_ROOT="/secure/ovpn-sign"
# 可选：SDK 或 Java 不在配套默认位置时设置。
# export DEVECO_SDK_HOME="$CLT_DIR/sdk"
# export JAVA_HOME=/usr/lib/jvm/java-17-openjdk-amd64
python3 tools/build.py
~~~

Windows PowerShell：

~~~powershell
$env:CLT_DIR = Join-Path $env:USERPROFILE 'develop/command-line-tools'
$env:OVPN_SIGN_ROOT = Join-Path $env:USERPROFILE 'ovpn-sign'
python tools/build.py
~~~

脚本定位配套工具，无需通过 IDE 或 devecocli。默认 SDK 为 CLT_DIR/sdk，Java 为 CLT_DIR/tool/jre；DEVECO_SDK_HOME 和 JAVA_HOME 可以覆盖。DEVECO_SDK_HOME 只是 SDK 环境变量名，不要求 IDE。Python 和 Git 需在 PATH 中。

## 3. 两套签名材料

OVPN_SIGN_ROOT 指向以下目录，缺省为仓库的 sign/。推荐通过 CI 文件凭据挂载到仓库之外，不要提交私钥、密码或 Profile。

~~~text
ovpn-sign/
├── debug/
│   ├── debug.p12
│   ├── debug.cer
│   ├── debug.p7b
│   └── INFO.txt
└── release/
    ├── release.p12
    ├── release.cer
    ├── release.p7b
    └── INFO.txt
~~~

两套密钥库、证书、Profile 必须分别匹配。Profile 包名为 com.practical.opensource.OvpnLink，类型分别为 debug / release；Debug Profile 应包含目标设备。受限权限 ohos.permission.PREPARE_APP_TERMINATE 应获得相应授权。

INFO.txt 使用以下键名（示例仅为占位文字）：

~~~text
keyAlias=YOUR_KEY_ALIAS
storePassword=YOUR_STORE_PASSWORD
keyPassword=YOUR_KEY_PASSWORD
~~~

也支持 password=... 表示密钥库和私钥密码相同，以及现有材料中的“密码都是...”格式。填写原始签名密码，不是 IDE / Hvigor 加密后的密码字符串。

CI 可不提供 INFO.txt，改为注入环境变量；环境变量优先：

| 环境变量 | 含义 |
| --- | --- |
| OVPN_DEBUG_ALIAS / OVPN_RELEASE_ALIAS | 密钥别名 |
| OVPN_DEBUG_STORE_PWD / OVPN_RELEASE_STORE_PWD | 密钥库原始密码 |
| OVPN_DEBUG_KEY_PWD / OVPN_RELEASE_KEY_PWD | 私钥原始密码 |
| OVPN_DEBUG_STORE / OVPN_RELEASE_STORE | 可选，覆盖 P12 路径 |
| OVPN_DEBUG_CERT / OVPN_RELEASE_CERT | 可选，覆盖证书路径 |
| OVPN_DEBUG_PROFILE / OVPN_RELEASE_PROFILE | 可选，覆盖 P7B 路径 |
| OVPN_DEBUG_SIGN_ALG / OVPN_RELEASE_SIGN_ALG | 可选，默认 SHA256withECDSA，须匹配密钥算法 |

不要开启命令追踪或打印密码变量。脚本不打印带密码的签名命令，工具输出写日志前会替换密码；调用期间密码仍作为进程参数传入，应在受控、隔离的构建账户中执行。

## 4. 实际构建顺序

一次执行 tools/build.py 完成以下步骤，任一步失败返回非零退出码：

1. 检查工具与两套材料，安装 OHPM 依赖，验证 Profile 包名和类型。
2. 备份 build-profile.json5，临时移除签名绑定，保留原有 SDK、产品和模块配置。不修改 AppScope/app.json5；debug 字段缺省，由 buildMode 决定。
3. 清理并构建 Debug 未签名 HAP，调用官方 hap-sign-tool 独立签名并验签。
4. 清理并构建 Release 未签名 HAP，独立签名并验签。Debug 产物暂存于工程外，避免 clean 删除。
5. 执行项目级 assembleApp，生成 Release 未签名 APP；保留官方 pack.info、pac.json 等条目，将其中唯一的 entry-default.hap 替换为已签名 Release HAP。
6. 对 APP 外层独立签名并验签；解出内嵌 HAP，确认与独立 Release HAP 字节一致，再单独验签。
7. 核对包名、版本、buildMode、debug 标志及 ARM64 libentry.so，归档三个包和校验和，输出 BUILD_DONE。

正常结束或失败时均恢复 build-profile.json5。请使用独立工作副本，不要并发构建或修改配置；进程被强制结束或断电时可能无法执行恢复，CI 建议使用一次性工作区。

## 5. 产物与验收

| 产物 | 相对仓库根目录路径 |
| --- | --- |
| Debug 签名 HAP | build/delivery/debug/ovpnlink-debug-signed.hap |
| Release 签名 HAP | build/delivery/release/ovpnlink-release-signed.hap |
| Release 签名 APP | build/delivery/release/ovpnlink-release-signed.app |
| SHA256 | build/delivery/SHA256SUMS |
| 构建来源 | build/delivery/BUILD-INFO.json |
| 脱敏日志 | build/dual-sign-logs/ |

只在退出码为 0 且输出 BUILD_DONE 后归档。构建前清除旧交付目录，防止旧包被误认为本轮产物。BUILD-INFO.json 记录源码提交、工作区是否有修改和 SDK 路径；版本读取当前 AppScope/app.json5，不自动升版。

验签同时覆盖两个独立 HAP、APP 外层与内嵌 HAP，并核对实际 Profile 和指定签名材料一致。正式发布仍需有效签名材料与符合发布要求的工具链；设备安装成功不能代替市场审核。

入口不安装设备、不上传、不提交代码。Windows 已进行真实双签名验证；Linux 使用同一流程，仍需在对应环境完成验收。

## 6. 常见问题

- SDK / BiSheng 缺失：检查 CLT_DIR、DEVECO_SDK_HOME 和组件完整性，最低 SDK 为 API 24。
- 密钥库密码错误：INFO.txt 或变量需提供原始密码，确认没有误用加密字符串。
- Profile 不匹配：检查包名、类型、有效期、证书和 ACL。
- APP 内 HAP 未签名：不要直接归档 assembleApp 输出，必须执行内嵌 HAP 替换和内外层验签。
- 构建失败：查看 build/dual-sign-logs/ 中对应步骤日志，解决原因后重跑，不复用旧包。
