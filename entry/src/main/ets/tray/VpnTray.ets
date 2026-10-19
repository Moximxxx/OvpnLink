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
import { TrayKeepAlive } from './TrayKeepAlive';

const DOMAIN = 0x0001;
const TAG = 'OpenVpnTray';
const MENU_SEP: string = '\u0001';
/** 一级菜单上限 20：配置最多 18 个，再加导入、选项。退出由系统菜单提供。 */
const MAX_CONFIG_ITEMS: number = 18;

export type TrayAction = 'connect' | 'disconnect' | 'reconnect' | 'status' | 'log' | 'edit' |
  'clearpass' | 'import' | 'import-as' | 'import-url' | 'settings' | 'exit' | 'show';

/** 某一份配置在托盘一级菜单上的标记。同一时间只有当前会话那一份不是 idle。 */
export type TrayLinkState = 'connected' | 'connecting' | 'idle';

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
  private static activeName: string = '';
  private static linkState: TrayLinkState = 'idle';
  /** 0 自动（超过 25 个按子目录分组），1 扁平，2 始终按子目录分组。 */
  private static menuView: number = 0;
  private static menuIcons: Map<string, statusBarManager.StatusBarItemIcon> = new Map();
  private static menuHeld: image.PixelMap[] = [];

  public static setHandler(handler: (cmd: TrayCommand) => void): void {
    VpnTray.handler = handler;
  }

  /** 按当前配置列表、提示文字、图标和连接标记刷新托盘。重复调用会排队，避免接口调用过频。 */
  public static sync(context: common.UIAbilityContext, configs: string[], hoverTips: string,
    iconName: string, activeName: string, linkState: TrayLinkState, menuView: number = 0): void {
    VpnTray.pending = VpnTray.pending.then((): Promise<void> => {
      return VpnTray.apply(context, configs, hoverTips, iconName, activeName, linkState, menuView);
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
    if (code === 'import-as') {
      VpnTray.emit('import-as', '');
      return;
    }
    if (code === 'import-url') {
      VpnTray.emit('import-url', '');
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
      const cmd: TrayAction = action as TrayAction;
      if (!VpnTray.allow(cmd, name)) {
        hilog.info(DOMAIN, TAG, 'tray item disabled: %{public}s %{public}s', action, name);
        return;
      }
      VpnTray.emit(cmd, name);
    }
  }

  /** 二级菜单里当前状态下不可点的项。界面上仍保留，点击不执行。 */
  private static allow(action: TrayAction, name: string): boolean {
    const state: TrayLinkState = name === VpnTray.activeName ? VpnTray.linkState : 'idle';
    if (state === 'connected') {
      return action !== 'connect';
    }
    if (state === 'connecting') {
      return action !== 'connect' && action !== 'clearpass';
    }
    return action !== 'disconnect' && action !== 'reconnect' && action !== 'status';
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

  private static subItem(title: string, code: string, iconName: string): statusBarManager.StatusBarSubMenuItem {
    const item: statusBarManager.StatusBarSubMenuItem = {
      subTitle: title,
      menuCode: code,
      menuAction: VpnTray.actionOf()
    };
    const icon: statusBarManager.StatusBarItemIcon | null = VpnTray.menuIcon(iconName);
    if (icon !== null) {
      const options: statusBarManager.StatusBarMenuItemOptions = { icon: icon };
      item.options = options;
    }
    return item;
  }

  private static leaf(title: string, code: string, iconName: string): statusBarManager.StatusBarMenuItem {
    const item: statusBarManager.StatusBarMenuItem = {
      title: title,
      menuCode: code,
      menuAction: VpnTray.actionOf()
    };
    VpnTray.applyIcon(item, iconName);
    return item;
  }

  private static menuIcon(name: string): statusBarManager.StatusBarItemIcon | null {
    const icon: statusBarManager.StatusBarItemIcon | undefined = VpnTray.menuIcons.get(name);
    if (icon === undefined) {
      return null;
    }
    return icon;
  }

  private static applyIcon(item: statusBarManager.StatusBarMenuItem, iconName: string): void {
    const icon: statusBarManager.StatusBarItemIcon | null = VpnTray.menuIcon(iconName);
    if (icon === null) {
      return;
    }
    const options: statusBarManager.StatusBarMenuItemOptions = { icon: icon };
    item.options = options;
  }

  private static stateOf(name: string): TrayLinkState {
    if (name === VpnTray.activeName && VpnTray.linkState !== 'idle') {
      return VpnTray.linkState;
    }
    return 'idle';
  }

  /** 当前会话那一份用蓝色链接，其余用灰色链接。 */
  private static profileIcon(name: string): string {
    return VpnTray.stateOf(name) === 'idle' ? 'NO_Link' : 'Link';
  }

  private static configItem(name: string): statusBarManager.StatusBarMenuItem {
    const subs: statusBarManager.StatusBarSubMenuItem[] = [
      VpnTray.subItem('连接', VpnTray.code('connect', name), 'Link'),
      VpnTray.subItem('断开连接', VpnTray.code('disconnect', name), 'Link_Down'),
      VpnTray.subItem('重新连接', VpnTray.code('reconnect', name), 'Reconnect'),
      VpnTray.subItem('显示状态', VpnTray.code('status', name), 'Show_Main'),
      VpnTray.subItem('显示日志', VpnTray.code('log', name), 'Show_Log'),
      VpnTray.subItem('编辑配置文件', VpnTray.code('edit', name), 'Edit_Ovpn'),
      VpnTray.subItem('清除已保存的密码', VpnTray.code('clearpass', name), 'Delete_Password')
    ];
    const item: statusBarManager.StatusBarMenuItem = {
      title: name,
      menuCode: VpnTray.code('profile', name),
      subMenu: subs
    };
    VpnTray.applyIcon(item, VpnTray.profileIcon(name));
    return item;
  }

  private static folderOf(name: string): string {
    const slash: number = name.indexOf('/');
    return slash > 0 ? name.substring(0, slash) : '';
  }

  private static buildGroups(configs: string[]): statusBarManager.StatusBarGroupMenu[] {
    const shown: string[] = configs.length > MAX_CONFIG_ITEMS ? configs.slice(0, MAX_CONFIG_ITEMS) : configs;
    const grouped: boolean = VpnTray.menuView === 2 || (VpnTray.menuView === 0 && shown.length > 25);
    const profiles: statusBarManager.StatusBarMenuItem[] = [];
    const folderGroups: statusBarManager.StatusBarGroupMenu[] = [];
    if (!grouped) {
      for (const name of shown) {
        profiles.push(VpnTray.configItem(name));
      }
    } else {
      const folders: string[] = [];
      const buckets: string[][] = [];
      for (const name of shown) {
        const folder: string = VpnTray.folderOf(name);
        let idx: number = folders.indexOf(folder);
        if (idx < 0) {
          const row: string[] = [];
          folders.push(folder);
          buckets.push(row);
          idx = folders.length - 1;
        }
        buckets[idx].push(name);
      }
      for (const bucket of buckets) {
        const items: statusBarManager.StatusBarMenuItem[] = [];
        for (const name of bucket) {
          items.push(VpnTray.configItem(name));
        }
        folderGroups.push(items);
      }
    }
    const importItem: statusBarManager.StatusBarMenuItem = {
      title: '导入',
      menuCode: 'import-menu',
      subMenu: [
        VpnTray.subItem('导入配置文件...', 'import-file', 'Import_Doc'),
        VpnTray.subItem('从Access Server导入...', 'import-as', 'Import_Acc'),
        VpnTray.subItem('从URL导入...', 'import-url', 'Import_Url')
      ]
    };
    VpnTray.applyIcon(importItem, 'import');
    const tail: statusBarManager.StatusBarMenuItem[] = [
      importItem,
      VpnTray.leaf('选项...', 'settings', 'Setting')
    ];
    const groups: statusBarManager.StatusBarGroupMenu[] = [];
    if (folderGroups.length > 0) {
      for (const folder of folderGroups) {
        groups.push(folder);
      }
    } else if (profiles.length > 0) {
      groups.push(profiles);
    }
    groups.push(tail);
    return groups;
  }

  private static menuSignature(configs: string[]): string {
    const shown: string[] = configs.length > MAX_CONFIG_ITEMS ? configs.slice(0, MAX_CONFIG_ITEMS) : configs;
    return `v8\n${VpnTray.menuView}\n${VpnTray.linkState}\n${VpnTray.activeName}\n${shown.join('\n')}`;
  }

  private static clipTip(tip: string): string {
    const text: string = tip.length > 0 ? tip : 'OvpnLink';
    return text.length > 128 ? text.substring(0, 128) : text;
  }

  private static async loadIcon(context: common.UIAbilityContext, mediaName: string,
    side: number = 48): Promise<image.PixelMap> {
    const bytes: Uint8Array = await context.resourceManager.getMediaByName(mediaName);
    const buffer: ArrayBuffer = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
    const source: image.ImageSource = image.createImageSource(buffer);
    const pixel: image.PixelMap = await source.createPixelMap({ desiredSize: { width: side, height: side } });
    await source.release();
    return pixel;
  }

  /** 深色壁纸用浅色图标。未连接那张资源名沿用文件名 Diaconnected_Dark。 */
  private static darkMediaName(mediaName: string): string {
    if (mediaName === 'connected') {
      return 'Connected_Dark';
    }
    if (mediaName === 'connecting') {
      return 'Connecting_Dark';
    }
    if (mediaName === 'disconnected') {
      return 'Diaconnected_Dark';
    }
    return mediaName;
  }

  /** white 画在深色壁纸上，black 画在浅色壁纸上。 */
  private static async loadPair(context: common.UIAbilityContext,
    mediaName: string): Promise<statusBarManager.StatusBarIcon> {
    const white: image.PixelMap = await VpnTray.loadIcon(context, VpnTray.darkMediaName(mediaName));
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

  /** 深色壁纸用的菜单图标。已连接的 Link 是蓝色，没有单独的深色图。 */
  private static menuDarkName(name: string): string {
    if (name === 'import') {
      return 'Import_Dark';
    }
    if (name === 'Link') {
      return 'Link';
    }
    return `${name}_Dark`;
  }

  /** 菜单图标只加载一次。浅色、深色各一份，避免和状态栏图标一起被释放。 */
  private static async ensureMenuIcons(context: common.UIAbilityContext): Promise<void> {
    const names: string[] = [
      'Link', 'NO_Link', 'Link_Down', 'import', 'Setting',
      'Import_Doc', 'Import_Acc', 'Import_Url',
      'Reconnect', 'Show_Main', 'Show_Log', 'Edit_Ovpn', 'Delete_Password'
    ];
    for (let i = 0; i < names.length; i++) {
      const name: string = names[i];
      if (VpnTray.menuIcons.has(name)) {
        continue;
      }
      const white: image.PixelMap = await VpnTray.loadIcon(context, VpnTray.menuDarkName(name), 24);
      const black: image.PixelMap = await VpnTray.loadIcon(context, name, 24);
      const icon: statusBarManager.StatusBarItemIcon = { white: white, black: black };
      VpnTray.menuIcons.set(name, icon);
      VpnTray.menuHeld.push(white);
      VpnTray.menuHeld.push(black);
    }
  }

  private static async apply(context: common.UIAbilityContext, configs: string[], hoverTips: string,
    iconName: string, activeName: string, linkState: TrayLinkState, menuView: number): Promise<void> {
    VpnTray.ensureListening();
    VpnTray.activeName = activeName;
    VpnTray.linkState = linkState;
    VpnTray.menuView = menuView;
    try {
      await VpnTray.ensureMenuIcons(context);
    } catch (markErr) {
      hilog.warn(DOMAIN, TAG, 'menu mark skipped: %{public}s', JSON.stringify(markErr));
    }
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
      TrayKeepAlive.hold(context);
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

