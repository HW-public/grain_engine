/// 能力权限求交（v1 决策 E，见 docs/abi.md「权限」节）。
///
/// 与规则引擎的 `permissions.net` 语义一致但**独立实现**（那是规则层，
/// 这是 WASM 插件层）：
/// - 三元组 `scheme://host:port` 精确匹配，port 缺省按 scheme 推导；
/// - `*` 只允许在 host 最左一段且锚定整段（`*.a.com` 不匹配 `a.com`，
///   也不匹配 `evila.com` / `a.com.evil.net`）；
/// - 私有网段默认拒绝，除非规则里显式写了该 host；
/// - 禁止 `startsWith` 字符串匹配，一律 `Uri.parse` + 结构化比较。
library;

import 'dart:io';

/// 一条网络权限规则（已解析的三元组）。
class NetRule {
  NetRule._({
    required this.scheme,
    required this.hostPattern,
    required this.port,
  });

  /// 允许的 scheme（小写）。
  final String scheme;

  /// host 模式：普通 host 或 `*.domain` 通配。
  final String hostPattern;

  /// 允许的 port（已按 scheme 默认值推导）。
  final int port;

  /// 是否为通配规则。
  bool get isWildcard => hostPattern.startsWith('*.');

  /// 解析一条 `scheme://host:port` 规则。
  ///
  /// port 缺省按 scheme 默认端口推导；非法规则抛 [PolicyFormatException]。
  factory NetRule.parse(String rule) {
    final uri = Uri.tryParse(rule);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw PolicyFormatException(
        'net rule must be "scheme://host[:port]", got "$rule"',
      );
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      throw PolicyFormatException(
        'net rule scheme must be http or https, got "$scheme"',
      );
    }
    final host = uri.host.toLowerCase();
    if (host.contains('*') && !host.startsWith('*.')) {
      throw PolicyFormatException(
        'wildcard must be the leftmost label ("*.example.com"), got "$host"',
      );
    }
    final port = uri.hasPort ? uri.port : (scheme == 'https' ? 443 : 80);
    return NetRule._(scheme: scheme, hostPattern: host, port: port);
  }

  /// 该规则是否放行 `target`（结构化比较）。
  bool allows(Uri target) {
    if (target.scheme.toLowerCase() != scheme) return false;
    final targetPort = target.hasPort
        ? target.port
        : (scheme == 'https' ? 443 : 80);
    if (targetPort != port) return false;

    final host = target.host.toLowerCase();
    if (!isWildcard) return host == hostPattern;

    // 通配：标签边界锚定，支持任意层级子域，不匹配 apex。
    final suffix = hostPattern.substring(2); // 去掉 "*."
    if (host == suffix) return false; // apex 不放行
    return host.endsWith('.$suffix');
  }

  @override
  String toString() => '$scheme://$hostPattern:$port';
}

/// 权限策略：插件 metadata.permissions 与宿主侧策略的求交结果。
class GrainHostPolicy {
  GrainHostPolicy._({
    required this.netRules,
    required this.allowLog,
    required this.allowedCrypto,
    required this.allowPrivateNetwork,
  });

  final List<NetRule> netRules;
  final bool allowLog;
  final Set<String> allowedCrypto;
  final bool allowPrivateNetwork;

  /// 从 metadata `permissions` 对象构造。
  ///
  /// 形状见 docs/abi.md：
  /// ```json
  /// {"net": ["https://a.com:443", "https://*.b.com:443"],
  ///  "log": true, "crypto": ["md5","base64"]}
  /// ```
  factory GrainHostPolicy.fromPermissions(
    Map<String, dynamic> permissions, {
    bool allowPrivateNetwork = false,
  }) {
    final rawNet = permissions['net'];
    final rules = <NetRule>[];
    if (rawNet != null) {
      if (rawNet is! List) {
        throw PolicyFormatException('permissions.net must be an array');
      }
      for (final entry in rawNet) {
        if (entry is! String) {
          throw PolicyFormatException(
            'permissions.net entries must be strings',
          );
        }
        rules.add(NetRule.parse(entry));
      }
    }

    final rawLog = permissions['log'];
    if (rawLog != null && rawLog is! bool) {
      throw PolicyFormatException('permissions.log must be a bool');
    }

    final rawCrypto = permissions['crypto'];
    final crypto = <String>{};
    if (rawCrypto != null) {
      if (rawCrypto is! List) {
        throw PolicyFormatException('permissions.crypto must be an array');
      }
      for (final entry in rawCrypto) {
        if (entry is! String || entry.isEmpty) {
          throw PolicyFormatException(
            'permissions.crypto entries must be non-empty strings',
          );
        }
        crypto.add(entry);
      }
    }

    return GrainHostPolicy._(
      netRules: List.unmodifiable(rules),
      allowLog: rawLog == true,
      allowedCrypto: Set.unmodifiable(crypto),
      allowPrivateNetwork: allowPrivateNetwork,
    );
  }

  /// 默认拒绝策略（无任何权限）。
  factory GrainHostPolicy.denyAll() => GrainHostPolicy._(
    netRules: const [],
    allowLog: false,
    allowedCrypto: const {},
    allowPrivateNetwork: false,
  );

  /// 是否放行该 URL。
  ///
  /// 私有网段默认拒绝，且**只有**在显式开启 [allowPrivateNetwork] 时才允许
  /// 被精确规则放行（通配规则永远不放行私有地址）。插件只是在 metadata 里
  /// 声明了私有 host 并不构成放行——装载期会直接拒绝，运行期这里也必须
  /// 一致，否则 [allowPrivateNetwork] 就只是个无效开关。
  bool allowsUrl(Uri uri) {
    final host = uri.host.toLowerCase();
    final isPrivate = isPrivateHost(host);

    if (isPrivate) {
      if (!allowPrivateNetwork) return false;
      // 显式开启后仍需精确规则匹配；通配规则不放行私有地址。
      for (final rule in netRules) {
        if (!rule.isWildcard && rule.allows(uri)) return true;
      }
      return false;
    }

    for (final rule in netRules) {
      if (rule.allows(uri)) return true;
    }
    return false;
  }

  /// 日志能力是否放行。
  bool allowsLog() => allowLog;

  /// 是否允许某个加密算法（md5 / base64）。
  bool allowsCrypto(String algorithm) => allowedCrypto.contains(algorithm);

  /// 是否为私有/保留地址。
  static bool isPrivateHost(String host) {
    if (host == 'localhost') return true;

    // IPv6 回环 / 唯一本地地址。
    if (host.contains(':')) {
      final normalized = host.replaceAll('[', '').replaceAll(']', '');
      if (normalized == '::1') return true;
      if (normalized.startsWith('fc') || normalized.startsWith('fd')) {
        return true; // fc00::/7
      }
      if (normalized.startsWith('fe80')) return true; // link-local
      return false;
    }

    final address = InternetAddress.tryParse(host);
    if (address == null) return false;
    if (address.type != InternetAddressType.IPv4) return false;

    final parts = host.split('.').map(int.tryParse).toList();
    if (parts.length != 4 || parts.any((p) => p == null)) return false;
    final [a, b, _, _] = parts.cast<int>();

    if (a == 10) return true; // 10/8
    if (a == 127) return true; // 127/8
    if (a == 169 && b == 254) return true; // 169.254/16
    if (a == 172 && b >= 16 && b <= 31) return true; // 172.16/12
    if (a == 192 && b == 168) return true; // 192.168/16
    if (a == 0) return true; // 0.0.0.0/8
    return false;
  }
}

/// 权限规则形状违例（装载期拒绝，映射 `AbiError`）。
class PolicyFormatException implements Exception {
  PolicyFormatException(this.message);

  final String message;

  @override
  String toString() => 'PolicyFormatException: $message';
}
