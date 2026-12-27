import 'dart:io';
import 'package:hive/hive.dart';

const String kOptionForceZjuDirect = 'force_zju_direct';
const String kOptionGlobalDirect = 'global_direct';

/// 判断域名或主机是否属于浙大校内系统或关联高校服务
bool isZjuHost(String host) {
  final h = host.toLowerCase().trim();
  return h.endsWith('.zju.edu.cn') ||
      h == 'zju.edu.cn' ||
      h.endsWith('.cc98.org') ||
      h == 'cc98.org' ||
      h.endsWith('.nexushd.org') ||
      h == 'nexushd.org' ||
      h.startsWith('10.') ||
      h.startsWith('172.16.') ||
      h.startsWith('172.17.') ||
      h.startsWith('172.18.') ||
      h.startsWith('172.19.') ||
      h.startsWith('172.2') ||
      h.startsWith('172.3') ||
      h.startsWith('210.32.');
}

/// 是否启用了校内服务强制直连（默认开启）
bool isForceZjuDirectEnabled() {
  try {
    if (Hive.isBoxOpen('dbOptions')) {
      final box = Hive.box('dbOptions');
      return box.get(kOptionForceZjuDirect, defaultValue: true) as bool;
    }
  } catch (_) {}
  return true;
}

/// 设置是否启用校内服务强制直连
Future<void> setForceZjuDirectEnabled(bool enabled) async {
  try {
    if (Hive.isBoxOpen('dbOptions')) {
      final box = Hive.box('dbOptions');
      await box.put(kOptionForceZjuDirect, enabled);
    }
  } catch (_) {}
}

/// 是否启用了 App 全局直连模式（默认关闭）
bool isGlobalDirectEnabled() {
  try {
    if (Hive.isBoxOpen('dbOptions')) {
      final box = Hive.box('dbOptions');
      return box.get(kOptionGlobalDirect, defaultValue: false) as bool;
    }
  } catch (_) {}
  return false;
}

/// 设置是否启用 App 全局直连模式
Future<void> setGlobalDirectEnabled(bool enabled) async {
  try {
    if (Hive.isBoxOpen('dbOptions')) {
      final box = Hive.box('dbOptions');
      await box.put(kOptionGlobalDirect, enabled);
    }
  } catch (_) {}
}

/// 判断主机是否允许在自签名网关/校园内网证书告警时回退放行。
///
/// 仅限浙大校内系统、关联高校服务与私网地址，绝不对 GitHub 等公网更新/第三方域名关闭 TLS 校验。
bool shouldAllowSelfSignedCert(String host) => isZjuHost(host);

/// 为 HttpClient 注入针对浙大校内服务的网络层健壮性防御策略。
///
/// 解决核心网络痛点：
/// 1. 非校园网 WiFi / 双栈环境超时：默认将建连超时放宽至 12 秒，确保在 IPv6 路由
///    遇到丢包或路由黑洞时，系统 TCP 栈有充足时间完成 SYN 重传与 IPv4 回退，
///    杜绝激进超时（如 5 秒）导致非校园网 WiFi 频繁报错。
/// 2. 代理劫持与 WAF 拦截：强制校内服务走 DIRECT 直连，绕过系统 HTTP 代理 / Fake-IP，
///    防止请求被代理节点转发至境外导致校内 WAF 拦截与 SSL 握手中断。
/// 3. 公共 WiFi / Portal 证书兼容：仅对浙大校内域名与内网网段忽略自签名证书告警，
///    外部公网域名（如 GitHub API/Release 下载）保持严格 TLS 校验。
///
/// 【原则】：绝对不禁用 IPv6、不硬编码静态 IPv4 地址，保障纯 IPv6 流量 APN 与双栈 WiFi 的原生自适应。
void applyZjuNetworkDefense(
  HttpClient client, {
  Duration connectionTimeout = const Duration(seconds: 12),
  bool allowZjuSelfSigned = true,
}) {
  // 1. 放宽底层建连超时，给双栈回退留出充裕窗口
  client.connectionTimeout = connectionTimeout;

  // 2. 空闲超时设为 15 秒，避免陈旧连接被路由器 NAT 悄默掐断后引发复用 RST
  client.idleTimeout = const Duration(seconds: 15);

  // 3. 仅对校内/内网主机容错自签名证书，公网主机保持严格 TLS 校验证书链
  client.badCertificateCallback = allowZjuSelfSigned
      ? (cert, host, port) => shouldAllowSelfSignedCert(host)
      : null;

  // 4. 校内域名根据配置走 DIRECT 直连，绕过系统代理与海外路由
  client.findProxy = (uri) {
    if (isGlobalDirectEnabled()) {
      return 'DIRECT';
    }
    if (isForceZjuDirectEnabled() && isZjuHost(uri.host)) {
      return 'DIRECT';
    }
    return HttpClient.findProxyFromEnvironment(uri);
  };
}

/// 创建已应用浙大网络防御策略的 [HttpClient] 实例。
HttpClient createZjuHttpClient({
  Duration connectionTimeout = const Duration(seconds: 12),
  String? userAgent,
  bool allowZjuSelfSigned = true,
}) {
  final client = HttpClient();
  if (userAgent != null && userAgent.isNotEmpty) {
    client.userAgent = userAgent;
  }
  applyZjuNetworkDefense(
    client,
    connectionTimeout: connectionTimeout,
    allowZjuSelfSigned: allowZjuSelfSigned,
  );
  return client;
}

/// 在受控生命周期内借用已配置网络防御策略的 [HttpClient]，结束后确保强制关闭释放句柄。
Future<T> withZjuHttpClient<T>(
  Future<T> Function(HttpClient client) action, {
  Duration connectionTimeout = const Duration(seconds: 12),
  String? userAgent,
  bool allowZjuSelfSigned = true,
}) async {
  final client = createZjuHttpClient(
    connectionTimeout: connectionTimeout,
    userAgent: userAgent,
    allowZjuSelfSigned: allowZjuSelfSigned,
  );
  try {
    return await action(client);
  } finally {
    client.close(force: true);
  }
}

/// 全局 [HttpOverrides]，确保 Flutter 内置 `Image.network`（如智云 PPT 切片）及所有
/// 默认 `HttpClient` 请求统一遵守校内强制直连 / 全局直连与自签名证书容错策略。
class ZjuHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    applyZjuNetworkDefense(client);
    return client;
  }
}
