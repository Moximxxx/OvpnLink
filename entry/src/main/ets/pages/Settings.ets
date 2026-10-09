/**
 * Settings.ets
 * 设置页面 - 对齐原版 OpenVPN GUI 设置对话框（settings.c）
 *
 * 严格按 Windows 原版四张图复刻：
 *   - Tab1 常规（General）  ：用户界面 / 启动 / 偏好设置 / 显示通知 / 持久连接 / 自动重启 / OTP
 *   - Tab2 代理（Proxy）    ：3 个顶层单选 + 手动设置内 HTTP/SOCKS/地址/端口
 *   - Tab3 高级（Advanced） ：配置文件 / 日志文件 / 脚本超时 / 管理界面 / 配置菜单视图 / 消息展示
 *   - Tab4 关于（About）    ：OpenVPN GUI 介绍 + OpenVPN 介绍 + 链接
 *
 * 风格：贴近 Win32 原版的浅灰卡片 + 分组标题 + 蓝边按钮
 *
 * ArkTS 严格模式约束（v2 已规避）：
 *   - @Builder 方法不接受 () => void 的 UI builder 参数（报 "does not meet
 *     UI component syntax"），因此每个分组写成独立、不带 builder 参数的
 *     @Builder 方法，GroupBox 边框内联在每个分组方法内部。
 *   - Select 组件参数必须是 SelectOption[]，不能直接传 string[]。
 */

import { hilog } from '@kit.PerformanceAnalysisKit';
import { common, Want } from '@kit.AbilityKit';
import { emitter } from '@kit.BasicServicesKit';
import {
  SettingsStore,
  ProxyMode,
  ProxySubType,
  ShowNotifyMode,
  PersistentConn,
  MenuView,
  MsgDisplay,
  VpnSettings,
  defaultSettings
} from '../common/SettingsStore';
import { AppWindows, SETTINGS_SAVED_EVENT } from '../common/AppWindows';

const DOMAIN = 0x0001;
const TAG = 'OpenVpnSettings';
/** 关于页蓝字统一打开的网页 */
const ABOUT_PAGE_URL: string = 'https://developer.huawei.com/consumer/cn/';

/** 单选组选项 */
interface RadioOption {
  value: number;
  label: string;
}

@Entry
@Component
struct Settings {
  @State settings: VpnSettings = defaultSettings();
  @State currentTab: number = 0;
  @State loaded: boolean = false;

  async aboutToAppear(): Promise<void> {
    try {
      const context: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      await SettingsStore.getInstance().init(context);
      this.settings = await SettingsStore.getInstance().get();
      this.loaded = true;
      hilog.info(DOMAIN, TAG, 'settings loaded');
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'load error: %{public}s', JSON.stringify(e));
    }
  }

  /** 把当前输入框写回 HTTP 或 SOCKS 那一套，再让 proxyServer 指向正在用的那套。 */
  private flushProxyFields(): void {
    if (this.settings.proxySubType === ProxySubType.SOCKS) {
      this.settings.proxySocksServer = this.settings.proxyServer;
      this.settings.proxySocksPort = this.settings.proxyPort;
    } else {
      this.settings.proxyHttpServer = this.settings.proxyServer;
      this.settings.proxyHttpPort = this.settings.proxyPort;
    }
  }

  /** 切换 HTTP / SOCKS 时换出各自保存的地址和端口。 */
  private selectProxySub(next: number): void {
    this.flushProxyFields();
    this.settings.proxySubType = next;
    if (next === ProxySubType.SOCKS) {
      this.settings.proxyServer = this.settings.proxySocksServer;
      this.settings.proxyPort = this.settings.proxySocksPort > 0 ? this.settings.proxySocksPort : 1080;
    } else {
      this.settings.proxyServer = this.settings.proxyHttpServer;
      this.settings.proxyPort = this.settings.proxyHttpPort > 0 ? this.settings.proxyHttpPort : 8080;
    }
  }

  /** 保存并返回（对齐原版设置对话框 OK 行为） */
  private async saveSettings(): Promise<void> {
    try {
      this.flushProxyFields();
      await SettingsStore.getInstance().save(this.settings);
      hilog.info(DOMAIN, TAG, 'settings saved by user');
      emitter.emit({ eventId: SETTINGS_SAVED_EVENT });
      AppWindows.closeSettings();
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'save error: %{public}s', JSON.stringify(e));
    }
  }

  private closePage(): void {
    AppWindows.closeSettings();
  }

  /** 关于页蓝字：用系统浏览器打开固定网页 */
  private openAboutInBrowser(): void {
    const hostCtx = this.getUIContext().getHostContext();
    if (hostCtx === undefined || hostCtx === null) {
      return;
    }
    const context: common.UIAbilityContext = hostCtx as common.UIAbilityContext;
    const want: Want = {
      action: 'ohos.want.action.viewData',
      entities: ['entity.system.browsable'],
      uri: ABOUT_PAGE_URL
    };
    context.startAbility(want).catch((e: Error) => {
      hilog.error(DOMAIN, TAG, 'openAboutInBrowser failed: %{public}s', JSON.stringify(e));
    });
  }

  /** 清除全部已保存凭据（确认后执行，防止误操作） */
  private clearSavedCredentials(): void {
    this.getUIContext().showAlertDialog({
      title: '清除保存的凭据',
      message: '将删除所有已保存的用户名/密码，下次连接需重新输入。确定继续？',
      primaryButton: {
        value: '取消',
        action: () => {
        }
      },
      secondaryButton: {
        value: '确定清除',
        fontColor: '#e74c3c',
        action: () => {
          this.doClearCredentials();
        }
      }
    });
  }

  private async doClearCredentials(): Promise<void> {
    try {
      const count: number = await SettingsStore.getInstance().clearAllCredentials();
      this.getUIContext().showAlertDialog({
        title: '清除完成',
        message: count > 0 ? `已清除 ${count} 条已保存凭据。` : '没有找到已保存的凭据。',
        confirm: {
          value: '好的',
          action: () => {
          }
        }
      });
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'clear credentials error: %{public}s', JSON.stringify(e));
    }
  }

  build() {
    Column() {
      // ============================================================
      // 顶部标题栏（仿照原版 "OpenVPN - 设置" 标题）
      // ============================================================
      Row() {
        Row() {
          Image($r('app.media.openvpn'))
            .width(20)
            .height(20)
            .margin({ right: 6 })
            .objectFit(ImageFit.Contain)

          Text('OvpnLink - 设置')
            .fontSize(14)
            .fontColor('#202020')
            .layoutWeight(1)
        }
        .layoutWeight(1)
        .height(40)
        .alignItems(VerticalAlign.Center)
        .onMouse((event: MouseEvent) => {
          if (event.button === MouseButton.Left && event.action === MouseAction.Press) {
            AppWindows.startMoveSettings();
          }
        })
        .onTouch((event: TouchEvent) => {
          if (event.type === TouchType.Down) {
            AppWindows.startMoveSettings();
          }
        })

        Text('×')
          .fontSize(22)
          .fontColor('#606060')
          .width(36)
          .height(36)
          .textAlign(TextAlign.Center)
          .onClick(() => {
            this.closePage();
          })
      }
      .width('100%')
      .padding({ left: 12, right: 4 })
      .backgroundColor('#fafafa')
      .border({ width: { bottom: 1 }, color: '#dcdcdc' })

      // ============================================================
      // 4 标签页（对齐原版 TabControl）
      // ============================================================
      Tabs({ barPosition: BarPosition.Start, index: this.currentTab }) {
        TabContent() { this.GeneralTab() }
          .tabBar(this.TabBarBuilder('常规', 0))

        TabContent() { this.ProxyTab() }
          .tabBar(this.TabBarBuilder('代理', 1))

        TabContent() { this.AdvancedTab() }
          .tabBar(this.TabBarBuilder('高级', 2))

        TabContent() { this.AboutTab() }
          .tabBar(this.TabBarBuilder('关于', 3))
      }
      .width('100%')
      .layoutWeight(1)
      .barMode(BarMode.Fixed)
      .barBackgroundColor('#fafafa')
      .onChange((index: number) => {
        this.currentTab = index;
      })

      // ============================================================
      // 底部按钮（对齐原版 确定 / 取消）
      // ============================================================
      Row({ space: 12 }) {
        Button('取消')
          .layoutWeight(1)
          .height(36)
          .fontSize(13)
          .fontColor('#202020')
          .backgroundColor('#fff')
          .border({ width: 1, color: '#c0c0c0' })
          .onClick(() => {
            this.closePage();
          })

        Button('确定')
          .layoutWeight(1)
          .height(36)
          .fontSize(13)
          .fontColor('#fff')
          .backgroundColor('#0078d4')
          .onClick(() => {
            this.saveSettings();
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 10, bottom: 12 })
      .backgroundColor('#fafafa')
      .border({ width: { top: 1 }, color: '#dcdcdc' })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#f3f3f3')
  }

  // ============================================================
  // Tab1：常规（对齐图片 #1）
  // ============================================================
  @Builder
  GeneralTab() {
    Scroll() {
      Column({ space: 12 }) {
        this.GBPreferences()
        this.GBShowNotif()
        this.GBPersistentConn()
        Column({ space: 6 }) {
          this.CheckRow('启用活动连接的自动重新启动', this.settings.autoRestart, (v: boolean) => {
            this.settings.autoRestart = v;
          })
          this.CheckRow('提示输入 OTP 并与密码结合', this.settings.otpCombine, (v: boolean) => {
            this.settings.otpCombine = v;
          })
          Text('「自动重新启动」：应用启动时自动连接上次活动的配置；「OTP」：认证时密码框输入密码+动态口令。')
            .fontSize(11)
            .fontColor('#8b949e')
            .width('100%')
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .padding(12)
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Auto)
  }

  /** 分组框：偏好设置 */
  @Builder
  GBPreferences() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column() {
        this.CheckRow('追加日志文件', this.settings.appendLog, (v: boolean) => {
          this.settings.appendLog = v;
        })
        this.CheckRow('静默连接', this.settings.silentConn, (v: boolean) => {
          this.settings.silentConn = v;
        })
        Text('「追加日志文件」：连接日志追加到文件（关闭则每次连接覆盖）；「静默连接」：连接时不发通知。')
          .fontSize(11)
          .fontColor('#8b949e')
          .width('100%')
          .padding({ left: 24 })
        Row({ space: 10 }) {
          Button('清除保存的凭据')
            .fontSize(12)
            .height(28)
            .backgroundColor('#e74c3c')
            .onClick(() => {
              this.clearSavedCredentials();
            })
        }
        .width('100%')
        .padding({ left: 24, top: 6 })
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 18, bottom: 10 })
      .backgroundColor('#fff')
      .border({ width: 1, color: '#d0d0d0' })
      .borderRadius(4)

      Text('偏好设置')
        .fontSize(12)
        .fontColor('#404040')
        .backgroundColor('#f3f3f3')
        .padding({ left: 6, right: 6 })
        .height(18)
        .position({ x: 14, y: -9 })
    }
    .width('100%')
  }

  /** 分组框：显示通知（行内单选） */
  @Builder
  GBShowNotif() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column() {
        this.RadioLine('showNotif', this.settings.showNotification, [
          { value: ShowNotifyMode.ON_CONNECT, label: '连接时' },
          { value: ShowNotifyMode.ON_CONNECT_RECONNECT, label: '连接时、重新连接时' },
          { value: ShowNotifyMode.NEVER, label: '从不' }
        ], (v: number) => { this.settings.showNotification = v; })
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 18, bottom: 10 })
      .backgroundColor('#fff')
      .border({ width: 1, color: '#d0d0d0' })
      .borderRadius(4)

      Text('显示通知')
        .fontSize(12)
        .fontColor('#404040')
        .backgroundColor('#f3f3f3')
        .padding({ left: 6, right: 6 })
        .height(18)
        .position({ x: 14, y: -9 })
    }
    .width('100%')
  }

  /** 分组框：持久连接（行内单选）
   * 自动 = 隧道自己断开后重连当前配置；手动 = 保留选择不重连；禁用 = 断开后清空选择。 */
  @Builder
  GBPersistentConn() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column() {
        this.RadioLine('persist', this.settings.persistentConn, [
          { value: PersistentConn.AUTO, label: '自动' },
          { value: PersistentConn.MANUAL, label: '手动' },
          { value: PersistentConn.DISABLED, label: '禁用' }
        ], (v: number) => { this.settings.persistentConn = v; })
        Text('自动：隧道自己断开后重连当前配置。手动：断开后保留选择，不自动重连。禁用：断开后清空选择。')
          .fontSize(11)
          .fontColor('#8b949e')
          .width('100%')
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 18, bottom: 10 })
      .backgroundColor('#fff')
      .border({ width: 1, color: '#d0d0d0' })
      .borderRadius(4)

      Text('持久连接')
        .fontSize(12)
        .fontColor('#404040')
        .backgroundColor('#f3f3f3')
        .padding({ left: 6, right: 6 })
        .height(18)
        .position({ x: 14, y: -9 })
    }
    .width('100%')
  }

  // ============================================================
  // Tab2：代理（对齐图片 #2）
  // ============================================================
  @Builder
  ProxyTab() {
    Scroll() {
      Column({ space: 12 }) {
        Column({ space: 10 }) {
          this.RadioRow('proxyMode', 'proxyMode_cfg', ProxyMode.FROM_CONFIG, this.settings.proxyMode, '使用配置文件中的设置', (v: number) => {
            this.settings.proxyMode = v;
          })
          this.RadioRow('proxyMode', 'proxyMode_sys', ProxyMode.SYSTEM, this.settings.proxyMode, '使用系统代理设置', (v: number) => {
            this.settings.proxyMode = v;
          })
          this.RadioRow('proxyMode', 'proxyMode_man', ProxyMode.MANUAL, this.settings.proxyMode, '手动设置', (v: number) => {
            this.settings.proxyMode = v;
          })

          Column({ space: 8 }) {
            if (this.settings.proxyMode === ProxyMode.MANUAL) {
              Row() {
                Row() {
                  this.RadioRow('proxySub', 'proxySub_http', ProxySubType.HTTP, this.settings.proxySubType, 'HTTP 代理', (v: number) => {
                    this.selectProxySub(v);
                  })
                }.width('50%')

                Row() {
                  this.RadioRow('proxySub', 'proxySub_socks', ProxySubType.SOCKS, this.settings.proxySubType, 'SOCKS 代理', (v: number) => {
                    this.selectProxySub(v);
                  })
                }.width('50%')
              }
              .width('100%')
              .key('proxySubOn')
            } else {
              Row() {
                Row() {
                  this.RadioRow('proxySubOff', 'proxySubOff_http', ProxySubType.HTTP, this.settings.proxySubType, 'HTTP 代理', (v: number) => {
                  }, false)
                }.width('50%')

                Row() {
                  this.RadioRow('proxySubOff', 'proxySubOff_socks', ProxySubType.SOCKS, this.settings.proxySubType, 'SOCKS 代理', (v: number) => {
                  }, false)
                }.width('50%')
              }
              .width('100%')
              .hitTestBehavior(HitTestMode.None)
              .key('proxySubOff')
            }

            Row({ space: 10 }) {
              Text('地址：').fontSize(13).fontColor('#404040').width(48)
              TextInput({ text: this.settings.proxyServer })
                .layoutWeight(1)
                .height(30)
                .fontSize(13)
                .enabled(this.settings.proxyMode === ProxyMode.MANUAL)
                .backgroundColor('#fff')
                .border({ width: 1, color: '#b0b0b0' })
                .onChange((v: string) => {
                  this.settings.proxyServer = v;
                })
              Text('端口：').fontSize(13).fontColor('#404040').width(48)
              TextInput({ text: this.settings.proxyPort.toString() })
                .width(72)
                .height(30)
                .fontSize(13)
                .type(InputType.Number)
                .enabled(this.settings.proxyMode === ProxyMode.MANUAL)
                .backgroundColor('#fff')
                .border({ width: 1, color: '#b0b0b0' })
                .onChange((v: string) => {
                  const n: number = parseInt(v, 10);
                  if (!Number.isNaN(n)) {
                    this.settings.proxyPort = n;
                  }
                })
            }
            .width('100%')

            Row({ space: 10 }) {
              Text('用户名：').fontSize(13).fontColor('#404040').width(48)
              TextInput({ text: this.settings.proxyUsername })
                .layoutWeight(1)
                .height(30)
                .fontSize(13)
                .enabled(this.settings.proxyMode === ProxyMode.MANUAL)
                .backgroundColor('#fff')
                .border({ width: 1, color: '#b0b0b0' })
                .onChange((v: string) => {
                  this.settings.proxyUsername = v;
                })
              Text('密码：').fontSize(13).fontColor('#404040').width(48)
              TextInput({ text: this.settings.proxyPassword })
                .layoutWeight(1)
                .height(30)
                .fontSize(13)
                .type(InputType.Password)
                .enabled(this.settings.proxyMode === ProxyMode.MANUAL)
                .backgroundColor('#fff')
                .border({ width: 1, color: '#b0b0b0' })
                .onChange((v: string) => {
                  this.settings.proxyPassword = v;
                })
            }
            .width('100%')

            Text('HTTP 只用于 TCP。SOCKS 用于 TCP 和 UDP。用户名为空则不发送代理认证。')
              .fontSize(11)
              .fontColor('#8b949e')
              .width('100%')
          }
          .width('100%')
          .padding({ left: 24 })
          .alignItems(HorizontalAlign.Start)
          .opacity(this.settings.proxyMode === ProxyMode.MANUAL ? 1 : 0.45)
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .padding(12)
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Auto)
  }

  // ============================================================
  // Tab3：高级（对齐图片 #3）
  // ============================================================
  @Builder
  AdvancedTab() {
    Scroll() {
      Column({ space: 12 }) {
        this.GBConfigDir()
        this.GBMgmtPort()
        this.GBMenuView()
        this.GBMsgDisplay()
      }
      .width('100%')
      .padding(12)
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Auto)
  }

  /** 分组框：配置文件 */
  @Builder
  GBConfigDir() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column({ space: 8 }) {
        this.FolderLine('文件夹：', this.settings.configDir)
        Row({ space: 10 }) {
          Text('扩展名：').fontSize(13).fontColor('#404040').width(80)
          TextInput({ text: this.settings.configExt })
            .layoutWeight(1)
            .height(30)
            .fontSize(13)
            .backgroundColor('#fff')
            .border({ width: 1, color: '#b0b0b0' })
            .onChange((v: string) => {
              this.settings.configExt = v;
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        Text('扩展名影响配置扫描（默认 ovpn），保存后立即重新扫描。文件夹是应用沙箱路径，不能改。')
          .fontSize(11)
          .fontColor('#8b949e')
          .width('100%')
      }
      .width('100%')
      .padding({ left: 8, right: 8, top: 16, bottom: 10 })
      .backgroundColor('#fff')
      .border({ width: 1, color: '#d0d0d0' })
      .borderRadius(4)

      Text('配置文件')
        .fontSize(12)
        .fontColor('#404040')
        .backgroundColor('#f3f3f3')
        .padding({ left: 6, right: 6 })
        .height(18)
        .position({ x: 14, y: -9 })
    }
    .width('100%')
  }

  /** 分组框：管理界面 */
  @Builder
  GBMgmtPort() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column() {
        Row({ space: 10 }) {
          Text('端口偏移').fontSize(13).fontColor('#404040').width(80)
          TextInput({ text: this.settings.mgmtPortOffset.toString() })
            .width(120)
            .height(30)
            .fontSize(13)
            .type(InputType.Number)
            .backgroundColor('#fff')
            .border({ width: 1, color: '#b0b0b0' })
            .onChange((v: string) => {
              const n: number = parseInt(v, 10);
              if (!Number.isNaN(n)) {
                this.settings.mgmtPortOffset = n;
              }
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        Text('Management 接口端口偏移（unix socket 文件按偏移命名区分），保存后下次连接生效。')
          .fontSize(11)
          .fontColor('#8b949e')
          .width('100%')
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 18, bottom: 10 })
      .backgroundColor('#fff')
      .border({ width: 1, color: '#d0d0d0' })
      .borderRadius(4)

      Text('管理界面')
        .fontSize(12)
        .fontColor('#404040')
        .backgroundColor('#f3f3f3')
        .padding({ left: 6, right: 6 })
        .height(18)
        .position({ x: 14, y: -9 })
    }
    .width('100%')
  }

  /** 分组框：配置菜单视图
   * 扁平化只扫根目录。嵌套化按子目录分成托盘分组。自动在超过 25 个配置时分组。 */
  @Builder
  GBMenuView() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column() {
        this.RadioLine('menuView', this.settings.menuView, [
          { value: MenuView.AUTO, label: '自动' },
          { value: MenuView.FLAT, label: '扁平化' },
          { value: MenuView.NESTED, label: '嵌套化' }
        ], (v: number) => { this.settings.menuView = v; })
        Text('扁平化只列出根目录。嵌套化按子目录分成托盘分组。自动在配置超过 25 个时按子目录分组。保存后立即重新扫描。')
          .fontSize(11)
          .fontColor('#8b949e')
          .width('100%')
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 18, bottom: 10 })
      .backgroundColor('#fff')
      .border({ width: 1, color: '#d0d0d0' })
      .borderRadius(4)

      Text('配置菜单视图')
        .fontSize(12)
        .fontColor('#404040')
        .backgroundColor('#f3f3f3')
        .padding({ left: 6, right: 6 })
        .height(18)
        .position({ x: 14, y: -9 })
    }
    .width('100%')
  }

  /** 分组框：消息展示
   * 自动弹出 echo，并按「显示通知」发状态通知。永不两者都不发。静音小时抑制重复。 */
  @Builder
  GBMsgDisplay() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column({ space: 8 }) {
        this.RadioLine('msgDisplay', this.settings.messageDisplay, [
          { value: MsgDisplay.AUTO, label: '自动' },
          { value: MsgDisplay.NEVER, label: '永不' }
        ], (v: number) => { this.settings.messageDisplay = v; })

        Row({ space: 10 }) {
          Text('重复的消息会被静音：').fontSize(13).fontColor('#404040').layoutWeight(1)
          TextInput({ text: this.settings.repeatMsgMuteHours.toString() })
            .width(80)
            .height(30)
            .fontSize(13)
            .type(InputType.Number)
            .backgroundColor('#fff')
            .border({ width: 1, color: '#b0b0b0' })
            .onChange((v: string) => {
              const n: number = parseInt(v, 10);
              if (!Number.isNaN(n)) {
                this.settings.repeatMsgMuteHours = n;
              }
            })
          Text('小时').fontSize(13).fontColor('#404040')
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
        Text('自动：弹出配置里的 echo 消息，并按上面的规则发状态通知。永不：不弹 echo，也不发状态通知。静音小时内同一条 echo、同一种状态只出现一次。')
          .fontSize(11)
          .fontColor('#8b949e')
          .width('100%')
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 18, bottom: 10 })
      .backgroundColor('#fff')
      .border({ width: 1, color: '#d0d0d0' })
      .borderRadius(4)

      Text('消息展示')
        .fontSize(12)
        .fontColor('#404040')
        .backgroundColor('#f3f3f3')
        .padding({ left: 6, right: 6 })
        .height(18)
        .position({ x: 14, y: -9 })
    }
    .width('100%')
  }

  // ============================================================
  // Tab4：关于（对齐图片 #4）
  // ============================================================
  @Builder
  AboutTab() {
    Scroll() {
      Column({ space: 14 }) {
        Row({ space: 14 }) {
          Image($r('app.media.openvpn'))
            .width(48)
            .height(48)
            .objectFit(ImageFit.Contain)
            .margin({ top: 4 })

          Column({ space: 6 }) {
            Text('OvpnLink — 基于 OpenVPN 的鸿蒙客户端')
              .fontSize(13)
              .fontColor('#202020')
              .width('100%')
            Text('版权所有 (C) 2004-2005 Mathias Sundman <info@openvpn.se>')
              .fontSize(12)
              .fontColor('#505050')
              .width('100%')
            Text('版权所有 (C) 2008-2014 Heiko Hund <heikoh@users.sf.net>')
              .fontSize(12)
              .fontColor('#505050')
              .width('100%')
            Text('版权所有 (C) 2012-2026 OpenVPN GUI 贡献者')
              .fontSize(12)
              .fontColor('#505050')
              .width('100%')
            Text('https://github.com/OpenVPN/openvpn-gui/')
              .fontSize(12)
              .fontColor('#0078d4')
              .width('100%')
              .margin({ top: 4 })
              .onClick(() => {
                this.openAboutInBrowser();
              })
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .padding(14)
        .backgroundColor('#fff')
        .border({ width: 1, color: '#d0d0d0' })
        .borderRadius(4)
        .alignItems(VerticalAlign.Top)

        Column({ space: 8 }) {
          Text('OpenVPN v2.7.6 是一套可以安全地通过单一 TCP/UDP 端口在 IP 网络建立隧道的应用程序。它支持 SSL/TLS 为基础的连接验证与密钥交换、封包加密、封包验证、以及封包压缩。')
            .fontSize(13)
            .fontColor('#202020')
            .width('100%')

          Text('版权所有 (C) 2002-2026 OpenVPN Technologies, Inc <info@openvpn.net>')
            .fontSize(12)
            .fontColor('#505050')
            .width('100%')
            .margin({ top: 6 })

          Text('https://openvpn.net/')
            .fontSize(12)
            .fontColor('#0078d4')
            .width('100%')
            .onClick(() => {
              this.openAboutInBrowser();
            })
        }
        .width('100%')
        .padding(14)
        .backgroundColor('#fff')
        .border({ width: 1, color: '#d0d0d0' })
        .borderRadius(4)
        .alignItems(HorizontalAlign.Start)

        Column({ space: 6 }) {
          Text('OpenVPN for HarmonyOS')
            .fontSize(13)
            .fontColor('#202020')
            .fontWeight(FontWeight.Medium)
          Text('鸿蒙 PC (arm64-v8a) 客户端')
            .fontSize(12)
            .fontColor('#505050')
          Text('核心：OpenVPN 2.7.6 / OpenSSL 3.5.1')
            .fontSize(12)
            .fontColor('#505050')
        }
        .width('100%')
        .padding(14)
        .backgroundColor('#fff')
        .border({ width: 1, color: '#d0d0d0' })
        .borderRadius(4)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .padding(12)
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Auto)
  }

  // ============================================================
  // 复用构件
  // ============================================================

  /** 自定义 tabBar（贴近 Windows 原版灰底、无下划线） */
  @Builder
  TabBarBuilder(title: string, index: number) {
    Column() {
      Text(title)
        .fontSize(13)
        .fontColor(this.currentTab === index ? '#202020' : '#606060')
        .fontWeight(this.currentTab === index ? FontWeight.Medium : FontWeight.Normal)
        .height(32)
        .padding({ left: 16, right: 16 })
        .backgroundColor(this.currentTab === index ? '#fff' : 'transparent')
        .border({
          width: { left: 1, right: 1, top: 1 },
          color: this.currentTab === index ? '#dcdcdc' : 'transparent'
        })
        .borderRadius({ topLeft: 4, topRight: 4 })
    }
    .height(33)
  }

  /** 复选框 + 文字（每个独立 group，互不影响）
   *  enabled=false 时灰显禁用（用于鸿蒙无法实现的 Windows 专属选项） */
  @Builder
  CheckRow(title: string, checked: boolean, onChange: (v: boolean) => void, enabled?: boolean) {
    Row() {
      Checkbox({ name: title, group: title })
        .select(checked)
        .enabled(enabled !== false)
        .onChange((value: boolean) => {
          onChange(value);
        })
      Text(title)
        .fontSize(13)
        .fontColor(enabled !== false ? '#202020' : '#b0b0b0')
        .margin({ left: 8 })
        .layoutWeight(1)
    }
    .width('100%')
    .height(28)
    .opacity(enabled !== false ? 1 : 0.7)
  }

  /** 行内单选组（多个 Radio 并排） */
  @Builder
  RadioLine(groupHint: string, selected: number, items: RadioOption[], onChange: (v: number) => void) {
    Row({ space: 18 }) {
      ForEach(items, (item: RadioOption) => {
        Row() {
          Radio({ value: `${groupHint}_${item.value}`, group: groupHint })
            .checked(selected === item.value)
            .onChange((checked: boolean) => {
              if (checked) {
                onChange(item.value);
              }
            })
          Text(item.label)
            .fontSize(13)
            .fontColor('#202020')
            .margin({ left: 6 })
        }
      }, (item: RadioOption) => `${groupHint}_${item.value}`)
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  /** 单行单选（独占一行的 Radio + 文字） */
  @Builder
  RadioRow(groupHint: string, value: string, myValue: number, selected: number, label: string,
    onChange: (v: number) => void, enabled?: boolean) {
    Row() {
      Radio({ value: value, group: groupHint })
        .checked(selected === myValue)
        .enabled(enabled !== false)
        .onChange((checked: boolean) => {
          if (checked && enabled !== false) {
            onChange(myValue);
          }
        })
      Text(label)
        .fontSize(13)
        .fontColor(enabled !== false ? '#202020' : '#b0b0b0')
        .margin({ left: 8 })
        .layoutWeight(1)
    }
    .width('100%')
    .onClick(() => {
      if (enabled !== false) {
        onChange(myValue);
      }
    })
  }

  /** 只读路径行。配置目录由沙箱固定，不提供浏览按钮。
   * 用 Text 而非 TextInput：TextInput 内容过长时直接截断；Text 多行自动换行，
   * maxLines=3 + 小字号，确保长路径完整可见。 */
  @Builder
  FolderLine(label: string, value: string) {
    Row({ space: 10 }) {
      Text(label).fontSize(12).fontColor('#404040').width(72)
      Text(value)
        .layoutWeight(1)
        .fontSize(12)
        .fontColor('#404040')
        .padding({ left: 6, right: 6, top: 6, bottom: 6 })
        .backgroundColor('#fff')
        .border({ width: 1, color: '#b0b0b0' })
        .borderRadius(2)
        .maxLines(5)
        .textAlign(TextAlign.Start)
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)
  }
}
