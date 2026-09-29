/**
 * 主窗口之外的界面：
 * 设置用子窗口打开；编辑配置用系统文本方式打开文件。
 */

import { display, window } from '@kit.ArkUI';
import { common, Want, wantConstant } from '@kit.AbilityKit';
import { fileUri } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'AppWindows';
const SETTINGS_NAME: string = 'ovpnSettings';
const IMPORT_NAME: string = 'ovpnImport';
/** 设置窗口点确定后通知主界面重新读取设置。 */
export const SETTINGS_SAVED_EVENT: number = 0x10002;
/** 从 Access Server 或 URL 导入成功后通知主界面重新扫描。 */
export const PROFILE_IMPORTED_EVENT: number = 0x10003;
/** 窗口关闭或托盘退出被 onPrepareToTerminate 拦住后，通知主界面弹出确认框。 */
export const EXIT_CONFIRM_EVENT: number = 0x10004;

export class AppWindows {
  private static stage: window.WindowStage | null = null;
  private static settingsChain: Promise<void> = Promise.resolve();
  private static importChain: Promise<void> = Promise.resolve();

  public static bind(stage: window.WindowStage): void {
    AppWindows.stage = stage;
  }

  /** 主窗口。设置子窗口打开后，getLastWindow 可能拿到的是设置窗口。 */
  public static mainWindow(): window.Window | null {
    if (AppWindows.stage === null) {
      return null;
    }
    try {
      return AppWindows.stage.getMainWindowSync();
    } catch (e) {
      return null;
    }
  }

  /** 在独立窗口中显示设置页。已打开时只把该窗口带到前台。 */
  public static showSettings(): Promise<void> {
    const run: Promise<void> = AppWindows.settingsChain.then(() => {
      return AppWindows.openSettings();
    });
    AppWindows.settingsChain = run.catch(() => {
    });
    return run;
  }

  private static async openSettings(): Promise<void> {
    const stage: window.WindowStage | null = AppWindows.stage;
    if (stage === null) {
      hilog.error(DOMAIN, TAG, 'window stage missing');
      return;
    }
    let sub: window.Window | null = AppWindows.find(SETTINGS_NAME);
    if (sub === null) {
      sub = await stage.createSubWindow(SETTINGS_NAME);
      const size: window.Size = AppWindows.settingsSize();
      await sub.resize(size.width, size.height);
      try {
        await sub.setWindowTitle('OvpnLink - 设置');
      } catch (titleErr) {
        hilog.warn(DOMAIN, TAG, 'setWindowTitle: %{public}s', JSON.stringify(titleErr));
      }
      await sub.setUIContent('pages/Settings');
      await sub.showWindow();
      await AppWindows.centerSettings(size.width, size.height);
    } else {
      await sub.showWindow();
    }
    hilog.info(DOMAIN, TAG, 'settings window shown');
  }

  /** Access Server 与 URL 导入共用。按屏幕放大，避免表单挤在一小块里。 */
  private static importSize(): window.Size {
    const screen = display.getDefaultDisplaySync();
    let width: number = Math.round(screen.width * 0.52);
    let height: number = Math.round(screen.height * 0.62);
    const maxW: number = Math.max(screen.width - 48, 1);
    const maxH: number = Math.max(screen.height - 48, 1);
    if (width < 960) {
      width = 960;
    }
    if (height < 680) {
      height = 680;
    }
    if (width > maxW) {
      width = maxW;
    }
    if (height > maxH) {
      height = maxH;
    }
    const size: window.Size = { width: width, height: height };
    return size;
  }

  /** 按屏幕大小给出设置窗口尺寸，避免默认子窗口缩在角落。 */
  private static settingsSize(): window.Size {
    const screen = display.getDefaultDisplaySync();
    let width: number = Math.round(screen.width * 0.72);
    let height: number = Math.round(screen.height * 0.78);
    const maxW: number = Math.max(screen.width - 48, 1);
    const maxH: number = Math.max(screen.height - 48, 1);
    if (width < 960) {
      width = 960;
    }
    if (height < 680) {
      height = 680;
    }
    if (width > maxW) {
      width = maxW;
    }
    if (height > maxH) {
      height = maxH;
    }
    const size: window.Size = { width: width, height: height };
    return size;
  }

  /** 第一次打开时放到当前屏幕正中。之后再打开保留用户拖过的位置。 */
  private static async centerSettings(width: number, height: number): Promise<void> {
    await AppWindows.moveToCenter(SETTINGS_NAME, width, height);
  }

  private static async moveToCenter(name: string, width: number, height: number): Promise<void> {
    const sub: window.Window | null = AppWindows.find(name);
    if (sub === null) {
      return;
    }
    const screen = display.getDefaultDisplaySync();
    const x: number = Math.round(Math.max(0, (screen.width - width) / 2));
    const y: number = Math.round(Math.max(0, (screen.height - height) / 2));
    try {
      await sub.moveWindowToGlobal(x, y);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'moveWindowToGlobal: %{public}s', JSON.stringify(err));
      await sub.moveWindowTo(x, y);
    }
  }

  /** 在标题栏按下时交给系统跟着鼠标移动。必须在按下回调里同步调用。 */
  public static startMoveSettings(): void {
    AppWindows.startMove(SETTINGS_NAME);
  }

  public static startMoveImport(): void {
    AppWindows.startMove(IMPORT_NAME);
  }

  private static startMove(name: string): void {
    const sub: window.Window | null = AppWindows.find(name);
    if (sub === null) {
      return;
    }
    sub.startMoving().catch((err: Object) => {
      hilog.warn(DOMAIN, TAG, 'startMoving: %{public}s', JSON.stringify(err));
    });
  }

  /**
   * 打开导入窗口。kind 为 as（Access Server）或 url。
   * 每次新建，避免上次填写的地址还留在表单里。
   */
  public static showImport(kind: string): Promise<void> {
    AppStorage.setOrCreate('importKind', kind);
    const run: Promise<void> = AppWindows.importChain.then(() => {
      return AppWindows.openImport();
    });
    AppWindows.importChain = run.catch(() => {
    });
    return run;
  }

  public static closeImport(): void {
    const sub: window.Window | null = AppWindows.find(IMPORT_NAME);
    if (sub === null) {
      return;
    }
    sub.destroyWindow().catch((err: Object) => {
      hilog.warn(DOMAIN, TAG, 'close import: %{public}s', JSON.stringify(err));
    });
  }

  private static async openImport(): Promise<void> {
    const stage: window.WindowStage | null = AppWindows.stage;
    if (stage === null) {
      hilog.error(DOMAIN, TAG, 'window stage missing');
      return;
    }
    const old: window.Window | null = AppWindows.find(IMPORT_NAME);
    if (old !== null) {
      await old.destroyWindow();
    }
    const sub: window.Window = await stage.createSubWindow(IMPORT_NAME);
    const size: window.Size = AppWindows.importSize();
    const width: number = size.width;
    const height: number = size.height;
    await sub.resize(width, height);
    try {
      await sub.setWindowTitle('导入配置');
    } catch (titleErr) {
      hilog.warn(DOMAIN, TAG, 'setWindowTitle: %{public}s', JSON.stringify(titleErr));
    }
    await sub.setUIContent('pages/ImportProfile');
    await sub.showWindow();
    await AppWindows.moveToCenter(IMPORT_NAME, width, height);
  }

  public static closeSettings(): void {
    const sub: window.Window | null = AppWindows.find(SETTINGS_NAME);
    if (sub === null) {
      return;
    }
    sub.destroyWindow().catch((err: Object) => {
      hilog.warn(DOMAIN, TAG, 'close settings: %{public}s', JSON.stringify(err));
    });
  }

  /** 用文本类型拉起系统应用打开配置文件，可读取也可写回。 */
  public static async openConfigAsText(context: common.UIAbilityContext, path: string): Promise<void> {
    const uri: string = fileUri.getUriFromPath(path);
    const want: Want = {
      action: 'ohos.want.action.viewData',
      uri: uri,
      type: 'general.text',
      flags: wantConstant.Flags.FLAG_AUTH_READ_URI_PERMISSION | wantConstant.Flags.FLAG_AUTH_WRITE_URI_PERMISSION
    };
    await context.startAbility(want);
    hilog.info(DOMAIN, TAG, 'opened config as text');
  }

  private static find(name: string): window.Window | null {
    try {
      return window.findWindow(name);
    } catch (e) {
      return null;
    }
  }
}
