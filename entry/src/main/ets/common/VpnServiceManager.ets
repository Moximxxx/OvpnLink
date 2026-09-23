/**
 * VpnServiceManager.ets
 * VPN 虚拟网卡管理器（单例）
 *
 * 必须在 VpnExtAbility 进程内、用 VpnExtensionContext 初始化。
 * UIAbility 不得调用 createVpnConnection / create（第三方应用会返回 202）。
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { vpnExtension } from '@kit.NetworkKit';
import { connection } from '@kit.NetworkKit';
import { fileIo as fs } from '@kit.CoreFileKit';

const TAG = 'VpnServiceManager';
const DOMAIN = 0x0001;
const LOG_PATH: string = '/data/storage/el2/base/cache/vpnext.log';

function fileLog(msg: string): void {
  try {
    const file = fs.openSync(LOG_PATH, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.APPEND);
    fs.writeSync(file.fd, `${new Date().toISOString()} [VpnServiceManager] ${msg}\n`);
    fs.closeSync(file);
  } catch (e) {
    // 忽略
  }
}

export class VpnServiceManager {
  private static instance: VpnServiceManager | null = null;
  private vpnConnection: vpnExtension.VpnConnection | null = null;
  private currentFd: number = -1;
  /* 服务端 DNS 推送（FR-4.18-10）：core ovpn_emit_dns → onStatus "DNS:..." → setDnsAddresses
   * 缓存，setupTun 时写入 VpnConfig.dnsAddresses（DNS 推送早于 OPENTUN，时序正确） */
  private dnsAddresses: string[] = [];

  /** 设置服务端推送的 DNS 地址列表（连接建立过程中由 onStatus 调用） */
  public setDnsAddresses(addrs: string[]): void {
    this.dnsAddresses = addrs;
    fileLog(`dnsAddresses set: ${addrs.join(',')}`);
  }
  /* PROTECTFD 早于 OPENTUN 到达（OpenVPN socket 创建在 TLS 前），此时 vpnConnection
   * 尚未创建。先缓存 fd，VpnConnection 创建成功后（setupTun）再统一 protect */
  private pendingProtectFds: number[] = [];

  public static getInstance(): VpnServiceManager {
    if (VpnServiceManager.instance === null) {
      VpnServiceManager.instance = new VpnServiceManager();
    }
    return VpnServiceManager.instance;
  }

  /**
   * 由 VpnExtAbility.onCreate 调用，初始化 VpnConnection
   */
  public init(context: vpnExtension.VpnExtensionContext): void {
    hilog.info(DOMAIN, TAG, 'init called');
    fileLog(`init called, contextType=${typeof context}`);
    try {
      this.vpnConnection = vpnExtension.createVpnConnection(context);
      hilog.info(DOMAIN, TAG, 'createVpnConnection ok');
      fileLog('createVpnConnection ok');
    } catch (err) {
      hilog.error(DOMAIN, TAG, `createVpnConnection error: ${JSON.stringify(err)}`);
      fileLog(`createVpnConnection error: ${JSON.stringify(err)}`);
    }
  }

  public isInitialized(): boolean {
    return this.vpnConnection !== null;
  }

  /**
   * 创建虚拟网卡并返回 tun fd（对应 OpenVPN 的 OPENTUN 请求）
   * @param ip 服务端分配的真实 IP（ASSIGN_IP/CONNECTED 状态解析，如 10.96.0.17）；
   *           未传时回退占位地址（本地联调场景 10.8.0.2）
   *
   * 路由设计（对齐 OpenVPN redirect-gateway 语义）：
   *   - 默认路由 0.0.0.0/0 → tun（全局代理；本地服务端未 push redirect 时也兼容）
   *   - 隧道对端 socket 排除由 protect(fd) 完成（OpenVPN PROTECTFD → VpnConnection.protect），
   *     避免 UDP/TCP 隧道包被默认路由引回 tun 自环
   */
  public async setupTun(ip?: string): Promise<number> {
    /* 复用已创建的 tun fd：VpnConnection.create 只能成功一次（第二次报 2203002），
     * OpenVPN 重连/多次 OPENTUN 时直接返回已有 fd */
    fileLog(`setupTun called, currentFd=${this.currentFd}, ip=${ip ?? ''}`);
    if (this.currentFd >= 0) {
      hilog.info(DOMAIN, TAG, `setupTun: reuse existing fd=${this.currentFd}`);
      fileLog(`setupTun: reuse existing fd=${this.currentFd}`);
      return this.currentFd;
    }

    const conn = this.vpnConnection;
    if (conn === null) {
      hilog.error(DOMAIN, TAG, 'vpnConnection is null');
      fileLog('setupTun: vpnConnection is null');
      return -1;
    }

    /* 动态地址：优先服务端分配的真实 IP，回退占位地址（本地联调 10.8.0.2）。
     * prefixLength 取 24：OpenVPN 分配网段通常为 /24（ProtonVPN 10.96.0.0/24、本地 10.8.0.0/24）。
     * ArkTS 严格模式：嵌套对象字面量须有显式目标类型（先声明再引用，避免 untyped obj literal）。 */
    const tunIp: string = (ip !== undefined && ip.length > 0) ? ip : '10.8.0.2';
    const vpnAddr: connection.LinkAddress = {
      address: { address: tunIp, family: 1 },
      prefixLength: 24,
    };
    const defaultRoute: connection.RouteInfo = {
      interface: 'vpn-tun',
      destination: {
        address: { address: '0.0.0.0', family: 1 },
        prefixLength: 0
      },
      gateway: { address: tunIp, family: 1 },
      hasGateway: false,
      isDefaultRoute: true,
    };
    const config: vpnExtension.VpnConfig = {
      addresses: [vpnAddr],
      routes: [defaultRoute],
      mtu: 1500,
      /* 服务端 DNS 推送（FR-4.18-10）：core 收到 push dhcp-option DNS →
       * ovpn_emit_dns → onStatus "DNS:..." → setDnsAddresses 缓存，
       * setupTun 时写入 VpnConfig，系统 VPN 框架按推送 DNS 生效 */
      dnsAddresses: this.dnsAddresses.length > 0 ? this.dnsAddresses : []
    };

    try {
      const fd = await conn.create(config);
      this.currentFd = fd;
      hilog.info(DOMAIN, TAG, `setupTun ok, fd=${fd}`);
      fileLog(`setupTun ok, fd=${fd}`);
      /* VpnConnection 已就绪，补 protect 之前缓存的 fd（PROTECTFD 早于 OPENTUN） */
      this.flushPendingProtects();
      return fd;
    } catch (err) {
      hilog.error(DOMAIN, TAG, `setupTun error: ${JSON.stringify(err)}`);
      fileLog(`setupTun error: ${JSON.stringify(err)}`);
      return -1;
    }
  }

  /**
   * 保护 socket fd（OpenVPN PROTECTFD 请求）。使该 socket 流量绕过 VPN 隧道
   * （走物理网卡），防止默认路由下隧道包自环。
   * vpnConnection 未就绪时先缓存，setupTun 成功后补执行。
   */
  public async protectFd(fd: number): Promise<void> {
    const conn = this.vpnConnection;
    if (conn === null) {
      fileLog(`protectFd: vpnConnection not ready, cache fd=${fd}`);
      if (!this.pendingProtectFds.includes(fd)) {
        this.pendingProtectFds.push(fd);
      }
      return;
    }
    try {
      await conn.protect(fd);
      fileLog(`protectFd ok: fd=${fd}`);
    } catch (err) {
      fileLog(`protectFd error fd=${fd}: ${JSON.stringify(err)}`);
    }
  }

  private flushPendingProtects(): void {
    const pending: number[] = this.pendingProtectFds;
    this.pendingProtectFds = [];
    for (const fd of pending) {
      this.protectFd(fd);
    }
  }

  /**
   * 双隧道冒烟验证（多连接前置闸门）：
   * 创建两个独立 VpnConnection，各 generateVpnId() + create（不同 vpnId），
   * 观察系统是否允许两条隧道同时 active。
   * - 都成功 → 系统支持多 VPN → 值得投入连接池重构
   * - 第二个报 2203002（VPN exist already）→ 商用版未开 SUPPORT_SYSVPN → 放弃多连
   * 不触碰 this.vpnConnection（现有单连接不受影响），结果写 vpnext.log。
   */
  public async smokeTestDualTunnel(context: object): Promise<string> {
    try {
      fileLog('smoke: dual tunnel test START');
      /* 创建两个独立 VpnConnection 实例（同进程，各自 vpnId） */
      const connA: vpnExtension.VpnConnection =
        vpnExtension.createVpnConnection(context as vpnExtension.VpnExtensionContext);
      const connB: vpnExtension.VpnConnection =
        vpnExtension.createVpnConnection(context as vpnExtension.VpnExtensionContext);

      const vpnIdA: string = await connA.generateVpnId();
      const vpnIdB: string = await connB.generateVpnId();
      fileLog(`smoke: vpnIdA=${vpnIdA} vpnIdB=${vpnIdB}`);

      /* 隧道 A：10.99.0.0/24 */
      const addrA: connection.LinkAddress = {
        address: { address: '10.99.0.2', family: 1 }, prefixLength: 24
      };
      const routeA: connection.RouteInfo = {
        interface: 'vpn-tun',
        destination: { address: { address: '10.99.0.0', family: 1 }, prefixLength: 24 },
        gateway: { address: '10.99.0.2', family: 1 },
        hasGateway: false, isDefaultRoute: false
      };
      const cfgA: vpnExtension.VpnConfig = { addresses: [addrA], routes: [routeA], mtu: 1500, vpnId: vpnIdA };
      const fdA: number = await connA.create(cfgA);
      fileLog(`smoke: tunnel A created fd=${fdA}`);

      /* 隧道 B：10.98.0.0/24（关键：B 是否也被允许 active） */
      const addrB: connection.LinkAddress = {
        address: { address: '10.98.0.2', family: 1 }, prefixLength: 24
      };
      const routeB: connection.RouteInfo = {
        interface: 'vpn-tun',
        destination: { address: { address: '10.98.0.0', family: 1 }, prefixLength: 24 },
        gateway: { address: '10.98.0.2', family: 1 },
        hasGateway: false, isDefaultRoute: false
      };
      const cfgB: vpnExtension.VpnConfig = { addresses: [addrB], routes: [routeB], mtu: 1500, vpnId: vpnIdB };
      const fdB: number = await connB.create(cfgB);
      fileLog(`smoke: tunnel B created fd=${fdB}`);

      /* 双隧道同时 active 成功 → 清理（按 vpnId 精确销毁） */
      await connA.destroy(vpnIdA);
      await connB.destroy(vpnIdB);
      fileLog('smoke: DUAL TUNNEL SUPPORTED (both active, then destroyed)');
      return 'SUPPORTED';
    } catch (err) {
      fileLog(`smoke: FAILED -> ${JSON.stringify(err)}`);
      return `FAILED: ${JSON.stringify(err)}`;
    }
  }

  /**
   * 销毁虚拟网卡。可重复调用。
   */
  public async destroy(): Promise<void> {
    const conn = this.vpnConnection;
    this.vpnConnection = null;
    this.currentFd = -1;
    this.dnsAddresses = [];
    this.pendingProtectFds = [];
    if (conn === null) {
      return;
    }
    try {
      await conn.destroy();
      hilog.info(DOMAIN, TAG, 'vpn destroyed');
      fileLog('vpn destroyed');
    } catch (err) {
      hilog.error(DOMAIN, TAG, `destroy error: ${JSON.stringify(err)}`);
      fileLog(`destroy error: ${JSON.stringify(err)}`);
    }
  }
}
