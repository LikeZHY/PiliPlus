import 'package:PiliPlus/services/network_enhance/cdn_node_catalog.dart';

/// Ported from BiliPai `:network-core` `CdnUrlClassifier`.
/// Classifies Bilibili media URLs, detects risky PCDN/MCDN/non-standard-port
/// endpoints, extracts deadlines, and performs signature-preserving host
/// rewriting without ever corrupting raw paths, queries, or Akamai tokens.
abstract final class CdnUrlClassifier {
  static const List<String> trustedMediaSuffixes = [
    'bilivideo.com',
    'bilivideo.cn',
    'bilivideo.net',
    'akamaized.net',
  ];

  static const List<String> _riskyDomainSuffixes = [
    'szbdyd.com',
    'mountaintoys.cn',
    'qrstuvwxyzab.com',
    'zhenidc.cn',
  ];

  static final RegExp _ipv4Regex = RegExp(r'^(?:\d{1,3}\.){3}\d{1,3}$');

  static final RegExp _mcdnTfResourceRegex = RegExp(
    r'^https?://(?:(?:\d{1,3}\.){3}\d{1,3}|[^/:]+\.mcdn\.bilivideo\.(?:com|cn|net))(?::\d{1,5})?/v\d+/resource',
    caseSensitive: false,
  );

  /// Matches the scheme + authority portion (`https://[user@]host[:port]`)
  /// so we can replace the host while leaving the raw path, raw query
  /// (including exact percent-encoding & auth signatures), and fragment
  /// 100% byte-for-byte intact.
  static final RegExp _authorityRegex = RegExp(
    r'^(https?)://([^/@\s]+@)?(\[[^\]]+\]|[^/:?#\s]+)(:\d+)?(.*)$',
    caseSensitive: false,
  );

  static String? extractHost(String? url) {
    if (url == null || url.isEmpty) return null;
    final uri = Uri.tryParse(url);
    final host = uri?.host.toLowerCase();
    if (host == null || host.isEmpty) return null;
    return host;
  }

  /// Extracts path + query as an address key for session blame attribution
  /// (matches BiliPai `CdnSessionBanList` address semantics).
  static String extractAddressKey(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return url;
    final query = uri.hasQuery ? '?${uri.query}' : '';
    return '${uri.path}$query';
  }

  static bool isAkamaiHost(String? host) {
    if (host == null || host.isEmpty) return false;
    final h = host.toLowerCase();
    return h == 'akamaized.net' || h.endsWith('.akamaized.net');
  }

  static bool isAkamaiUrl(String? url) => isAkamaiHost(extractHost(url));

  static bool isTrustedMediaHost(String? host) {
    if (host == null || host.isEmpty) return false;
    final h = host.toLowerCase();
    for (final suffix in trustedMediaSuffixes) {
      if (h == suffix || h.endsWith('.$suffix')) return true;
    }
    return false;
  }

  static bool isTrustedMediaUrl(String? url) =>
      isTrustedMediaHost(extractHost(url));

  static bool isIpv4Host(String? host) {
    if (host == null || host.isEmpty) return false;
    return _ipv4Regex.hasMatch(host);
  }

  static bool isRiskyHost(String? host) {
    if (host == null || host.isEmpty) return true;
    final h = host.toLowerCase();
    if (h.contains('mcdn') || h.contains('pcdn') || h.contains('gotcha')) {
      return true;
    }
    if (isIpv4Host(h)) return true;
    for (final suffix in _riskyDomainSuffixes) {
      if (h == suffix || h.endsWith('.$suffix')) return true;
    }
    return false;
  }

  /// Detects risky PCDN/MCDN/non-standard-port/os=mcdn URLs.
  /// Mirrors BiliPai `CdnUrlClassifier.isRiskyUrl`.
  static bool isRiskyUrl(String? url) {
    if (url == null || url.isEmpty) return true;
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return true;
    if (isRiskyHost(uri.host)) return true;
    if (uri.hasPort && uri.port != 80 && uri.port != 443) return true;
    if (uri.queryParameters['os']?.toLowerCase() == 'mcdn') return true;
    if (uri.host.toLowerCase() == CdnNodeCatalog.proxyTfHost) return true;
    return false;
  }

  /// True when the URL is a clean, trusted, non-risky regular CDN URL
  /// (e.g., standard UPOS mirror, bcache without non-standard port, or native Akamai).
  static bool isCleanRegularCdnUrl(String? url) {
    if (url == null || url.isEmpty) return false;
    return isTrustedMediaUrl(url) && !isRiskyUrl(url);
  }

  static bool isMcdnTfResourceUrl(String? url) {
    if (url == null || url.isEmpty) return false;
    return _mcdnTfResourceRegex.hasMatch(url);
  }

  /// Only `/upgcxcode/` URLs whose source host is NOT Akamai and NOT an
  /// MCDN `/v\d/resource` path can safely have their host swapped to another
  /// UPOS mirror.
  static bool isHostPortableUrl(String? url) {
    if (url == null || url.isEmpty) return false;
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return false;
    if (isAkamaiHost(uri.host)) return false;
    if (isMcdnTfResourceUrl(url)) return false;
    if (uri.host.toLowerCase() == CdnNodeCatalog.proxyTfHost) return false;
    return uri.path.contains('/upgcxcode/');
  }

  /// Returns whether [targetHost] is allowed as a host-rewrite destination.
  static bool isAllowedRewriteTargetHost(String? targetHost) {
    if (targetHost == null || targetHost.isEmpty) return false;
    final h = targetHost.trim().toLowerCase();
    if (h.isEmpty || isAkamaiHost(h) || isRiskyHost(h)) return false;
    return isTrustedMediaHost(h);
  }

  /// Extracts upstream UPOS host from `szbdyd.com` query parameter `xy_usource`.
  static String? extractSzbdydUpstreamHost(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    final h = uri.host.toLowerCase();
    if (h != 'szbdyd.com' && !h.endsWith('.szbdyd.com')) return null;
    final upstream = uri.queryParameters['xy_usource']?.trim();
    if (upstream == null || upstream.isEmpty) return null;
    // Validate extracted host is clean & trusted
    if (!isAllowedRewriteTargetHost(upstream)) return null;
    return upstream;
  }

  /// Safely replaces the host of [url] with [targetHost]:
  /// 1. Refuses to rewrite Akamai URLs or non-portable URLs (returns null).
  /// 2. Refuses invalid/risky/Akamai target hosts (returns null).
  /// 3. Explicitly strips any non-standard port (fixing PiliPlus `:4480` bug!).
  /// 4. Preserves raw path, raw query string, percent-encoding, and signatures
  ///    byte-for-byte.
  /// 5. Upgrades scheme to `https` by default ([forceHttps] = true).
  static String? rewriteHost(
    String url,
    String targetHost, {
    bool forceHttps = true,
  }) {
    if (!isHostPortableUrl(url)) return null;
    final cleanTarget = targetHost.trim();
    if (!isAllowedRewriteTargetHost(cleanTarget)) return null;

    final match = _authorityRegex.firstMatch(url);
    if (match == null) return null;

    final origScheme = match.group(1)!.toLowerCase();
    final userInfo = match.group(2) ?? '';
    final rest = match.group(5) ?? '';
    final scheme = forceHttps ? 'https' : origScheme;
    return '$scheme://$userInfo$cleanTarget$rest';
  }

  /// Wraps an MCDN `/v\d/resource` URL in Bilibili's TF proxy only as a last
  /// resort when no clean or portable URL exists.
  static String wrapMcdnTfProxy(String mcdnUrl) {
    return Uri(
      scheme: 'https',
      host: CdnNodeCatalog.proxyTfHost,
      queryParameters: {'url': mcdnUrl},
    ).toString();
  }

  /// Zero-cost passive geo inference from server-returned playurl hosts.
  /// Mirrors BiliPai `CdnUrlClassifier.inferGeoFromUrls`.
  static CdnRegion inferRegionFromUrls(Iterable<String> urls) {
    for (final url in urls) {
      final host = extractHost(url);
      if (host == null) continue;
      if (isAkamaiHost(host) ||
          host.contains('mirroraliov') ||
          host.contains('mirrorcosov') ||
          host.contains('mirrorhwov') ||
          host.contains('cf1ov') ||
          host.startsWith('cn-hk-')) {
        return CdnRegion.overseas;
      }
    }
    return CdnRegion.mainland;
  }

  /// Extracts `deadline` Unix epoch milliseconds from a Bilibili media URL.
  /// Returns null if the URL does not carry a valid numeric `deadline` param.
  static int? extractDeadlineMs(String? url) {
    if (url == null || url.isEmpty) return null;
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    final raw = uri.queryParameters['deadline'] ?? uri.queryParameters['e'];
    if (raw == null || raw.isEmpty) return null;
    final sec = int.tryParse(raw);
    if (sec == null || sec <= 0) return null;
    // Handle seconds vs milliseconds defensively
    return sec > 1000000000000 ? sec : sec * 1000;
  }

  /// Returns true if [url] has a `deadline` parameter that will expire within
  /// [safetyMargin].
  static bool isUrlExpired(
    String? url, {
    Duration safetyMargin = const Duration(seconds: 30),
    DateTime? now,
  }) {
    final deadlineMs = extractDeadlineMs(url);
    if (deadlineMs == null) return false;
    final nowMs = (now ?? DateTime.now()).millisecondsSinceEpoch;
    return nowMs >= deadlineMs - safetyMargin.inMilliseconds;
  }
}
