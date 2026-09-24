/**
 * VpnTray.ets
 * 鸿蒙 PC（2in1）右下角状态栏托盘。
 *
 * 使用 @kit.DeskTopExtensionKit 的 statusBarManager：
 * 图标常驻状态栏，右键弹出菜单，点击通过 rightMenuClick 的 menuCode 回到主界面。
 * 一级菜单总数不能超过 20。系统会自带「退出」，这里不再加一项。配置项最多放 18 个，其余是导入、选项。
 */

import { statusBarManager } from '@kit.DeskTopExtensionKit';
import { common } from '@kit.AbilityKit';
import { image } from '@kit.ImageKit';
import { emitter } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0001;
const TAG = 'OpenVpnTray';
const MENU_SEP: string = '\u0001';
/** 一级菜单上限 20：配置最多 18 个，再加导入、选项。退出由系统菜单提供。 */
const MAX_CONFIG_ITEMS: number = 18;

export type TrayAction = 'connect' | 'disconnect' | 'reconnect' | 'status' | 'log' | 'edit' |
  'clearpass' | 'import' | 'settings' | 'exit' | 'show';

export interface TrayCommand {
  action: TrayAction;
  configName: string;
}

export class VpnTray {
  private static pending: Promise<void> = Promise.resolve();
  private static listening: boolean = false;
  private static added: boolean = false;
  private static menuKey: string = '';
  private static iconName: string = '';
  private static hover: string = '';
  private static held: image.PixelMap[] = [];
  private static handler: ((cmd: TrayCommand) => void) | null = null;

  public static setHandler(handler: (cmd: TrayCommand) => void): void {
    VpnTray.handler = handler;
  }

  /** 按当前配置列表、提示文字和图标名刷新托盘。重复调用会排队，避免接口调用过频。 */
  public static sync(context: common.UIAbilityContext, configs: string[], hoverTips: string,
    iconName: string): void {
    VpnTray.pending = VpnTray.pending.then((): Promise<void> => {
      return VpnTray.apply(context, configs, hoverTips, iconName);
    }).catch((e: Object): void => {
      hilog.error(DOMAIN, TAG, 'tray sync failed: %{public}s', JSON.stringify(e));
    });
  }

  private static onIconClick(_event: emitter.EventData): void {
    VpnTray.emit('show', '');
  }

  private static menuCodeOf(event: emitter.EventData): string {
    if (event.data === undefined) {
      return '';
    }
    const raw: Object = event.data['menuCode'] as Object;
    if (typeof raw !== 'string' || raw.length === 0) {
      return '';
    }
    return raw;
  }

  private static onMenuClick(event: emitter.EventData): void {
    const code: string = VpnTray.menuCodeOf(event);
    if (code.length === 0) {
      return;
    }
    if (code === 'import-file') {
      VpnTray.emit('import', '');
      return;
    }
    if (code === 'settings') {
      VpnTray.emit('settings', '');
      return;
    }
    if (code === 'exit') {
      VpnTray.emit('exit', '');
      return;
    }
    const sep: number = code.indexOf(MENU_SEP);
    if (sep <= 0) {
      return;
    }
    const action: string = code.substring(0, sep);
    const name: string = code.substring(sep + MENU_SEP.length);
    if (action === 'connect' || action === 'disconnect' || action === 'reconnect' ||
      action === 'status' || action === 'log' || action === 'edit' || action === 'clearpass') {
      VpnTray.emit(action as TrayAction, name);
    }
  }

  private static emit(action: TrayAction, configName: string): void {
    if (VpnTray.handler === null) {
      hilog.warn(DOMAIN, TAG, 'tray click ignored, handler missing: %{public}s', action);
      return;
    }
    const cmd: TrayCommand = { action: action, configName: configName };
    VpnTray.handler(cmd);
  }

  private static ensureListening(): void {
    if (VpnTray.listening) {
      return;
    }
    statusBarManager.on('statusBarIconClick', VpnTray.onIconClick);
    statusBarManager.on('rightMenuClick', VpnTray.onMenuClick);
    VpnTray.listening = true;
  }

  private static actionOf(): statusBarManager.StatusBarMenuAction {
    const action: statusBarManager.StatusBarMenuAction = {
      abilityName: 'EntryAbility',
      notifyOnly: true
    };
    return action;
  }

  private static code(action: string, name: string): string {
    return `${action}${MENU_SEP}${name}`;
  }

  private static subItem(title: string, code: string): statusBarManager.StatusBarSubMenuItem {
    const item: statusBarManager.StatusBarSubMenuItem = {
      subTitle: title,
      menuCode: code,
      menuAction: VpnTray.actionOf()
    };
    return item;
  }

  private static leaf(title: string, code: string): statusBarManager.StatusBarMenuItem {
    const item: statusBarManager.StatusBarMenuItem = {
      title: title,
      menuCode: code,
      menuAction: VpnTray.actionOf()
    };
    return item;
  }

  private static configItem(name: string): statusBarManager.StatusBarMenuItem {
    const subs: statusBarManager.StatusBarSubMenuItem[] = [
      VpnTray.subItem('连接', VpnTray.code('connect', name)),
      VpnTray.subItem('断开连接', VpnTray.code('disconnect', name)),
      VpnTray.subItem('重新连接', VpnTray.code('reconnect', name)),
      VpnTray.subItem('显示状态', VpnTray.code('status', name)),
      VpnTray.subItem('显示日志', VpnTray.code('log', name)),
      VpnTray.subItem('编辑配置文件', VpnTray.code('edit', name)),
      VpnTray.subItem('清除已保存的密码', VpnTray.code('clearpass', name))
    ];
    const item: statusBarManager.StatusBarMenuItem = {
      title: name,
      menuCode: VpnTray.code('profile', name),
      subMenu: subs
    };
    return item;
  }

  private static buildGroups(configs: string[]): statusBarManager.StatusBarGroupMenu[] {
    const shown: string[] = configs.length > MAX_CONFIG_ITEMS ? configs.slice(0, MAX_CONFIG_ITEMS) : configs;
    const profiles: statusBarManager.StatusBarMenuItem[] = [];
    for (const name of shown) {
      profiles.push(VpnTray.configItem(name));
    }
    const importItem: statusBarManager.StatusBarMenuItem = {
      title: '导入',
      menuCode: 'import-menu',
      subMenu: [VpnTray.subItem('导入配置文件...', 'import-file')]
    };
    const tail: statusBarManager.StatusBarMenuItem[] = [
      importItem,
      VpnTray.leaf('选项...', 'settings')
    ];
    const groups: statusBarManager.StatusBarGroupMenu[] = [];
    if (profiles.length > 0) {
      groups.push(profiles);
    }
    groups.push(tail);
    return groups;
  }

  private static menuSignature(configs: string[]): string {
    const shown: string[] = configs.length > MAX_CONFIG_ITEMS ? configs.slice(0, MAX_CONFIG_ITEMS) : configs;
    return shown.join('\n');
  }

  private static clipTip(tip: string): string {
    const text: string = tip.length > 0 ? tip : 'OvpnLink';
    return text.length > 128 ? text.substring(0, 128) : text;
  }

  private static async loadIcon(context: common.UIAbilityContext, mediaName: string): Promise<image.PixelMap> {
    const bytes: Uint8Array = await context.resourceManager.getMediaByName(mediaName);
    const buffer: ArrayBuffer = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
    const source: image.ImageSource = image.createImageSource(buffer);
    const pixel: image.PixelMap = await source.createPixelMap({ desiredSize: { width: 48, height: 48 } });
    await source.release();
    return pixel;
  }

  private static async loadPair(context: common.UIAbilityContext,
    mediaName: string): Promise<statusBarManager.StatusBarIcon> {
    const white: image.PixelMap = await VpnTray.loadIcon(context, mediaName);
    const black: image.PixelMap = await VpnTray.loadIcon(context, mediaName);
    const icon: statusBarManager.StatusBarIcon = { white: white, black: black };
    return icon;
  }

  /** 新图标交给系统后再释放上一套，避免托盘图标被提前回收。 */
  private static keepIcons(icon: statusBarManager.StatusBarIcon): void {
    const previous: image.PixelMap[] = VpnTray.held;
    VpnTray.held = [icon.white, icon.black];
    for (const old of previous) {
      try {
        old.release();
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'release icon skipped');
      }
    }
  }

  private static async apply(context: common.UIAbilityContext, configs: string[], hoverTips: string,
    iconName: string): Promise<void> {
    VpnTray.ensureListening();
    const tip: string = VpnTray.clipTip(hoverTips);
    const menuKey: string = VpnTray.menuSignature(configs);
    const groups: statusBarManager.StatusBarGroupMenu[] = VpnTray.buildGroups(configs);
    if (!VpnTray.added) {
      const icons: statusBarManager.StatusBarIcon = await VpnTray.loadPair(context, iconName);
      const item: statusBarManager.StatusBarItem = {
        icons: icons,
        quickOperation: {
          title: 'OvpnLink',
          height: 1,
          abilityName: ''
        },
        statusBarGroupMenu: groups,
        hoverTips: tip
      };
      statusBarManager.addToStatusBar(context, item);
      VpnTray.keepIcons(icons);
      VpnTray.added = true;
      VpnTray.menuKey = menuKey;
      VpnTray.iconName = iconName;
      VpnTray.hover = tip;
      hilog.info(DOMAIN, TAG, 'tray added, configs=%{public}d', configs.length);
      return;
    }
    if (VpnTray.menuKey !== menuKey) {
      statusBarManager.updateStatusBarMenu(context, groups);
      VpnTray.menuKey = menuKey;
      hilog.info(DOMAIN, TAG, 'tray menu updated, configs=%{public}d', configs.length);
    }
    if (VpnTray.iconName !== iconName) {
      const icons: statusBarManager.StatusBarIcon = await VpnTray.loadPair(context, iconName);
      statusBarManager.updateStatusBarIcon(context, icons);
      VpnTray.keepIcons(icons);
      VpnTray.iconName = iconName;
    }
    if (VpnTray.hover !== tip) {
      await statusBarManager.updateStatusBarHoverTips(context, tip);
      VpnTray.hover = tip;
    }
  }
}
