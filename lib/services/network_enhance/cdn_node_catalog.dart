import 'package:PiliPlus/models/common/video/cdn_type.dart';

enum CdnRegion {
  mainland,
  overseas,
}

class CdnNodeDescriptor {
  final String key;
  final String host;
  final String label;
  final CdnRegion region;
  final bool supportsHostRewrite;
  final CDNService? cdnService;

  const CdnNodeDescriptor({
    required this.key,
    required this.host,
    required this.label,
    required this.region,
    this.supportsHostRewrite = true,
    this.cdnService,
  });
}

/// Ported from BiliPai `:network-core` `CdnNodeCatalog`.
/// Single source of truth for trusted Bilibili CDN nodes and regional pools.
abstract final class CdnNodeCatalog {
  static const String proxyTfHost = 'proxy-tf-all-ws.bilivideo.com';
  static const String akamaiHost = 'upos-hz-mirrorakam.akamaized.net';
  static const String mainlandFallbackHost = 'upos-sz-mirrorali.bilivideo.com';
  static const String overseasFallbackHost =
      'upos-sz-mirroraliov.bilivideo.com';

  static const List<CdnNodeDescriptor> nodes = [
    // Mainland UPOS mirrors
    CdnNodeDescriptor(
      key: 'ali',
      host: 'upos-sz-mirrorali.bilivideo.com',
      label: 'ali（阿里云）',
      region: CdnRegion.mainland,
      cdnService: CDNService.ali,
    ),
    CdnNodeDescriptor(
      key: 'alib',
      host: 'upos-sz-mirroralib.bilivideo.com',
      label: 'alib（阿里云）',
      region: CdnRegion.mainland,
      cdnService: CDNService.alib,
    ),
    CdnNodeDescriptor(
      key: 'alio1',
      host: 'upos-sz-mirroralio1.bilivideo.com',
      label: 'alio1（阿里云）',
      region: CdnRegion.mainland,
      cdnService: CDNService.alio1,
    ),
    CdnNodeDescriptor(
      key: 'cos',
      host: 'upos-sz-mirrorcos.bilivideo.com',
      label: 'cos（腾讯云）',
      region: CdnRegion.mainland,
      cdnService: CDNService.cos,
    ),
    CdnNodeDescriptor(
      key: 'cosb',
      host: 'upos-sz-mirrorcosb.bilivideo.com',
      label: 'cosb（腾讯云）',
      region: CdnRegion.mainland,
      cdnService: CDNService.cosb,
    ),
    CdnNodeDescriptor(
      key: 'coso1',
      host: 'upos-sz-mirrorcoso1.bilivideo.com',
      label: 'coso1（腾讯云）',
      region: CdnRegion.mainland,
      cdnService: CDNService.coso1,
    ),
    CdnNodeDescriptor(
      key: 'hw',
      host: 'upos-sz-mirrorhw.bilivideo.com',
      label: 'hw（华为云）',
      region: CdnRegion.mainland,
      cdnService: CDNService.hw,
    ),
    CdnNodeDescriptor(
      key: 'hwb',
      host: 'upos-sz-mirrorhwb.bilivideo.com',
      label: 'hwb（华为云）',
      region: CdnRegion.mainland,
      cdnService: CDNService.hwb,
    ),
    CdnNodeDescriptor(
      key: 'hwo1',
      host: 'upos-sz-mirrorhwo1.bilivideo.com',
      label: 'hwo1（华为云）',
      region: CdnRegion.mainland,
      cdnService: CDNService.hwo1,
    ),
    CdnNodeDescriptor(
      key: 'hw_08c',
      host: 'upos-sz-mirror08c.bilivideo.com',
      label: '08c（华为云）',
      region: CdnRegion.mainland,
      cdnService: CDNService.hw_08c,
    ),
    CdnNodeDescriptor(
      key: 'hw_08h',
      host: 'upos-sz-mirror08h.bilivideo.com',
      label: '08h（华为云）',
      region: CdnRegion.mainland,
      cdnService: CDNService.hw_08h,
    ),
    CdnNodeDescriptor(
      key: 'hw_08ct',
      host: 'upos-sz-mirror08ct.bilivideo.com',
      label: '08ct（华为云）',
      region: CdnRegion.mainland,
      cdnService: CDNService.hw_08ct,
    ),
    CdnNodeDescriptor(
      key: 'tf_hw',
      host: 'upos-tf-all-hw.bilivideo.com',
      label: 'tf_hw（华为云）',
      region: CdnRegion.mainland,
      cdnService: CDNService.tf_hw,
    ),
    CdnNodeDescriptor(
      key: 'tf_tx',
      host: 'upos-tf-all-tx.bilivideo.com',
      label: 'tf_tx（腾讯云）',
      region: CdnRegion.mainland,
      cdnService: CDNService.tf_tx,
    ),

    // Overseas / HK mirrors
    CdnNodeDescriptor(
      key: 'akamai',
      host: akamaiHost,
      label: 'akamai（Akamai海外）',
      region: CdnRegion.overseas,
      supportsHostRewrite: false,
      cdnService: CDNService.akamai,
    ),
    CdnNodeDescriptor(
      key: 'aliov',
      host: 'upos-sz-mirroraliov.bilivideo.com',
      label: 'aliov（阿里云海外）',
      region: CdnRegion.overseas,
      cdnService: CDNService.aliov,
    ),
    CdnNodeDescriptor(
      key: 'cosov',
      host: 'upos-sz-mirrorcosov.bilivideo.com',
      label: 'cosov（腾讯云海外）',
      region: CdnRegion.overseas,
      cdnService: CDNService.cosov,
    ),
    CdnNodeDescriptor(
      key: 'hwov',
      host: 'upos-sz-mirrorhwov.bilivideo.com',
      label: 'hwov（华为云海外）',
      region: CdnRegion.overseas,
      cdnService: CDNService.hwov,
    ),
    CdnNodeDescriptor(
      key: 'hk_bcache',
      host: 'cn-hk-eq-bcache-01.bilivideo.com',
      label: 'hk_bcache（Bilibili海外）',
      region: CdnRegion.overseas,
      cdnService: CDNService.hk_bcache,
    ),
  ];

  /// Ordered mainland UPOS hosts for auto probing and fallback.
  static const List<String> mainlandPoolHosts = [
    'upos-sz-mirrorali.bilivideo.com',
    'upos-sz-mirrorcos.bilivideo.com',
    'upos-sz-mirrorhw.bilivideo.com',
    'upos-sz-mirroralib.bilivideo.com',
    'upos-sz-mirrorcosb.bilivideo.com',
    'upos-sz-mirrorhwb.bilivideo.com',
    'upos-sz-mirror08c.bilivideo.com',
    'upos-sz-mirror08h.bilivideo.com',
    'upos-sz-mirror08ct.bilivideo.com',
  ];

  /// Ordered overseas UPOS hosts (excluding Akamai, which cannot be host-rewritten).
  static const List<String> overseasPoolHosts = [
    'upos-sz-mirroraliov.bilivideo.com',
    'upos-sz-mirrorcosov.bilivideo.com',
    'upos-sz-mirrorhwov.bilivideo.com',
    'cn-hk-eq-bcache-01.bilivideo.com',
    'upos-sz-mirrorali.bilivideo.com',
    'upos-sz-mirrorcos.bilivideo.com',
    'upos-sz-mirrorhw.bilivideo.com',
  ];

  static final Map<String, CdnNodeDescriptor> _byHost = {
    for (final node in nodes) node.host.toLowerCase(): node,
  };

  static CdnNodeDescriptor? findByHost(String? host) {
    if (host == null || host.isEmpty) return null;
    return _byHost[host.toLowerCase()];
  }

  static List<String> poolHostsForRegion(CdnRegion region) =>
      region == CdnRegion.overseas ? overseasPoolHosts : mainlandPoolHosts;

  static String fallbackHostForRegion(CdnRegion region) =>
      region == CdnRegion.overseas ? overseasFallbackHost : mainlandFallbackHost;
}
