/**
 * VpnNotification.ets
 * 通知栏常驻通知 - 替代原版 OpenVPN GUI 的系统托盘图标
 *
 * 原版托盘图标（main.c TrayIcon）：右键菜单显示状态 + 点击切换连接状态。
 * 鸿蒙实现：常驻通知显示连接状态 + 操作按钮（断开/重新连接/打开）。
 *
 * 说明：普通应用发通知无需声明特殊权限（方案中的 NOTIFICATION_CONTROLLER
 * 是系统权限，不可申请），发布通知是应用默认能力。
 */

import { notificationManager } from '@kit.NotificationKit';
import { wantAgent, WantAgent, common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0001;
const TAG = 'OpenVpnNotify';

/** 连接状态（用于通知内容映射，对齐原版托盘图标颜色） */
export enum NotifyState {
  DISCONNECTED = 0,   // 灰色
  CONNECTING = 1,     // 黄色
  CONNECTED = 2,      // 绿色
  DISCONNECTING = 3   // 黄色
}

/**
 * 通知管理单例
 */
export class VpnNotification {
  private static instance: VpnNotification | null = null;
  private context: common.UIAbilityContext | null = null;
  private readonly notificationId: number = 20260813;

  private constructor() {
  }

  public static getInstance(): VpnNotification {
    if (!VpnNotification.instance) {
      VpnNotification.instance = new VpnNotification();
    }
    return VpnNotification.instance;
  }

  /** 状态 → 通知标题 */
  private titleFor(state: NotifyState, configName: string): string {
    switch (state) {
      case NotifyState.CONNECTED:
        return `已连接 ${configName}`;
      case NotifyState.CONNECTING:
        return `正在连接 ${configName}...`;
      case NotifyState.DISCONNECTING:
        return '正在断开...';
      default:
        return 'OvpnLink 未连接';
    }
  }

  /** 创建拉起主界面的 WantAgent（对齐原版托盘左键打开窗口） */
  private async makeOpenAgent(): Promise<WantAgent | null> {
    if (!this.context) {
      return null;
    }
    try {
      const info: wantAgent.WantAgentInfo = {
        wants: [
          {
            bundleName: this.context.abilityInfo.bundleName,
            abilityName: this.context.abilityInfo.name
          }
        ],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      return await wantAgent.getWantAgent(info);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'makeOpenAgent failed: %{public}s', JSON.stringify(e));
      return null;
    }
  }

  /** 创建带 CLI 命令参数的 WantAgent（通知按钮 → 复用 CLI 路由执行） */
  private async makeActionAgent(action: string): Promise<WantAgent | null> {
    if (!this.context) {
      return null;
    }
    try {
      const info: wantAgent.WantAgentInfo = {
        wants: [
          {
            bundleName: this.context.abilityInfo.bundleName,
            abilityName: this.context.abilityInfo.name,
            parameters: { action: action, headless: '1' }
          }
        ],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: action === 'disconnect' ? 1 : 2,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      return await wantAgent.getWantAgent(info);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'makeActionAgent failed: %{public}s', JSON.stringify(e));
      return null;
    }
  }

  /** 发布/更新常驻通知 */
  public async publish(context: common.UIAbilityContext, state: NotifyState, configName: string): Promise<void> {
    this.context = context;
    try {
      const openAgent: WantAgent | null = await this.makeOpenAgent();
      const buttons: notificationManager.NotificationActionButton[] = [];
      if (openAgent) {
        buttons.push({ title: '打开', wantAgent: openAgent });
      }
      /* 状态操作按钮（对齐原版托盘 Connect/Disconnect）：
       * 连接中/已连接 → "断开"；断开/连接中 → "连接"（单按钮切换） */
      if (state === NotifyState.CONNECTED || state === NotifyState.DISCONNECTING) {
        const agent: WantAgent | null = await this.makeActionAgent('disconnect');
        if (agent) {
          buttons.push({ title: '断开', wantAgent: agent });
        }
      } else {
        const agent: WantAgent | null = await this.makeActionAgent('connect');
        if (agent) {
          buttons.push({ title: '连接', wantAgent: agent });
        }
      }
      const request: notificationManager.NotificationRequest = {
        id: this.notificationId,
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
          normal: {
            title: this.titleFor(state, configName),
            text: '点击打开 OpenVPN 管理界面'
          }
        },
        tapDismissed: false,          // 常驻通知（对齐托盘常驻，点击后不自动清除）
        deliveryTime: new Date().getTime(),
        actionButtons: buttons
      };
      await notificationManager.publish(request);
      hilog.info(DOMAIN, TAG, 'notification published: state=%{public}d buttons=%{public}d', state, buttons.length);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'publish failed: %{public}s', JSON.stringify(e));
    }
  }

  /** 取消常驻通知 */
  public async cancel(): Promise<void> {
    try {
      await notificationManager.cancel(this.notificationId);
      hilog.info(DOMAIN, TAG, 'notification cancelled');
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'cancel failed: %{public}s', JSON.stringify(e));
    }
  }
}
