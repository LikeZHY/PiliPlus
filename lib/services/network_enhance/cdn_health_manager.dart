import 'dart:math' as math;

import 'package:PiliPlus/services/network_enhance/cdn_url_classifier.dart';

enum CdnFailureKind {
  connectionError,
  timeout,
  http403,
  http404,
  http412Or429,
  http5xx,
  firstFrameTimeout,
  bufferingStall,
  other,
}

class CdnNodeStats {
  int readyCount = 0;
  int errorCount = 0;
  int firstFrameTimeoutCount = 0;
  int stallCount = 0;

  /// Active HTTP Range probe metrics (NOT ICMP ping).
  int? probeTtfbMs;
  double? probeThroughputKbps;
  int probeUpdatedAtMs = 0;

  /// Live/EWMA throughput in Kbps.
  double? ewmaThroughputKbps;
  int ewmaUpdatedAtMs = 0;

  /// Consecutive hard failures used for bounded exponential cooldown.
  int consecutiveHardFailures = 0;
  int cooldownUntilMs = 0;

  int lastDecayedAtMs;

  CdnNodeStats({required this.lastDecayedAtMs});

  double get recentSuccessRate {
    final total = readyCount + errorCount + firstFrameTimeoutCount;
    if (total == 0) return 0.5;
    return readyCount / total;
  }
}

/// Per-video session blame attribution ported from BiliPai `CdnSessionBanList`.
/// Distinguishes bad host (Node) vs bad signed URL (Address) vs bad combination
/// (Pair), and explicitly excludes HTTP 412/429 rate-limit responses from bans.
class CdnSessionBanList {
  static const int strikeLimit = 2;

  String _sessionKey = '';
  final Set<String> _goodNodes = {};
  final Set<String> _goodAddresses = {};

  final Map<String, int> _nodeStrikes = {};
  final Map<String, int> _addressStrikes = {};
  final Map<String, int> _pairStrikes = {};

  String get sessionKey => _sessionKey;

  void resetForSession(String sessionKey) {
    if (_sessionKey == sessionKey) return;
    _sessionKey = sessionKey;
    clear();
  }

  void clear() {
    _goodNodes.clear();
    _goodAddresses.clear();
    _nodeStrikes.clear();
    _addressStrikes.clear();
    _pairStrikes.clear();
  }

  void recordSuccess(String url) {
    final host = CdnUrlClassifier.extractHost(url);
    final addr = CdnUrlClassifier.extractAddressKey(url);
    if (host != null) {
      _goodNodes.add(host);
      _nodeStrikes.remove(host);
      _pairStrikes.remove('$host|$addr');
    }
    _goodAddresses.add(addr);
    _addressStrikes.remove(addr);
  }

  void recordFailure({
    required String url,
    required CdnFailureKind kind,
    int? httpStatus,
    bool receivedAnyBytes = false,
  }) {
    // Never ban a node for rate limits (412/429).
    if (kind == CdnFailureKind.http412Or429 ||
        httpStatus == 412 ||
        httpStatus == 429) {
      return;
    }

    final host = CdnUrlClassifier.extractHost(url);
    if (host == null) return;
    final addr = CdnUrlClassifier.extractAddressKey(url);
    final pairKey = '$host|$addr';

    final is4xx =
        kind == CdnFailureKind.http403 ||
        kind == CdnFailureKind.http404 ||
        (httpStatus != null && httpStatus >= 400 && httpStatus < 500);

    if (!is4xx) {
      // Connection / timeout / 5xx -> blame the host node.
      final inc = receivedAnyBytes ? 1 : strikeLimit;
      _nodeStrikes[host] = (_nodeStrikes[host] ?? 0) + inc;
      return;
    }

    // 4xx blame attribution (matching BiliPai CdnSessionBanList).
    final nodeProvenGood = _goodNodes.contains(host);
    final addrProvenGood = _goodAddresses.contains(addr);
    if (nodeProvenGood && addrProvenGood) {
      _pairStrikes[pairKey] = (_pairStrikes[pairKey] ?? 0) + 1;
    } else if (nodeProvenGood) {
      _addressStrikes[addr] = (_addressStrikes[addr] ?? 0) + 1;
    } else if (addrProvenGood) {
      _nodeStrikes[host] = (_nodeStrikes[host] ?? 0) + 1;
    } else {
      // Unknown blame: isolate this specific (host, address) immediately for
      // this video so we do not retry the broken pair, and add 1 strike to node.
      _pairStrikes[pairKey] = (_pairStrikes[pairKey] ?? 0) + strikeLimit;
      _nodeStrikes[host] = (_nodeStrikes[host] ?? 0) + 1;
    }
  }

  bool isUrlBanned(String url) {
    final host = CdnUrlClassifier.extractHost(url);
    if (host == null) return false;
    final addr = CdnUrlClassifier.extractAddressKey(url);
    final pairKey = '$host|$addr';
    return (_nodeStrikes[host] ?? 0) >= strikeLimit ||
        (_addressStrikes[addr] ?? 0) >= strikeLimit ||
        (_pairStrikes[pairKey] ?? 0) >= strikeLimit;
  }

  bool isHostBanned(String host) =>
      (_nodeStrikes[host.toLowerCase()] ?? 0) >= strikeLimit;

  bool isAddressBanned(String url) =>
      (_addressStrikes[CdnUrlClassifier.extractAddressKey(url)] ?? 0) >=
      strikeLimit;
}

/// Manages multi-layer CDN health, temporary failure quarantine (never permanent),
/// half-life decay, composite throughput/latency/success scoring, and network
/// generation isolation. Ported from BiliPai `CdnRegionPlugin`,
/// `CdnTransferRuntime`, and `CdnHostSpeedMemory`.
class CdnHealthManager {
  static final CdnHealthManager instance = CdnHealthManager();

  static const int maxTrackedHosts = 64;
  static const int halfLifeMs = 30 * 60 * 1000; // 30 minutes
  static const int probeFreshTtlMs = 2 * 60 * 1000; // 2 minutes
  static const int ewmaFreshTtlMs = 3 * 60 * 60 * 1000; // 3 hours
  static const int baseCooldownMs = 30 * 1000; // 30s
  static const int secondCooldownMs = 120 * 1000; // 120s
  static const int maxCooldownMs = 300 * 1000; // 300s (never permanent!)
  static const int scopedPairCooldownMs = 60 * 1000; // 60s

  final DateTime Function() _clock;
  int _networkGeneration = 0;
  int _clearGeneration = 0;
  String _networkSignature = 'unknown';

  final Map<String, CdnNodeStats> _stats = {};
  final Map<String, int> _videoHostCooldowns = {};
  final CdnSessionBanList sessionBanList = CdnSessionBanList();

  CdnHealthManager({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  int get networkGeneration => _networkGeneration;
  int get clearGeneration => _clearGeneration;
  String get networkSignature => _networkSignature;

  int get _nowMs => _clock().millisecondsSinceEpoch;

  /// Called when Wi-Fi <-> Cellular or network interface changes.
  /// Clears volatile cooldowns & session bans so failures on one network
  /// never poison another network.
  void onNetworkChanged(String newSignature) {
    if (newSignature == _networkSignature && _networkGeneration > 0) return;
    _networkGeneration++;
    _networkSignature = newSignature;
    _stats.clear();
    _videoHostCooldowns.clear();
    sessionBanList.clear();
  }

  void beginVideoSession(String videoKey) {
    sessionBanList.resetForSession(videoKey);
    _pruneExpiredPairCooldowns();
  }

  CdnNodeStats _getOrCreate(String host) {
    final h = host.toLowerCase();
    final now = _nowMs;
    var entry = _stats[h];
    if (entry != null) {
      _applyDecay(entry, now);
      return entry;
    }
    if (_stats.length >= maxTrackedHosts) {
      _stats.remove(_stats.keys.first);
    }
    entry = CdnNodeStats(lastDecayedAtMs: now);
    _stats[h] = entry;
    return entry;
  }

  void _applyDecay(CdnNodeStats stats, int now) {
    final elapsed = now - stats.lastDecayedAtMs;
    if (elapsed < halfLifeMs) return;
    final periods = elapsed ~/ halfLifeMs;
    if (periods >= 16) {
      stats
        ..readyCount = 0
        ..errorCount = 0
        ..firstFrameTimeoutCount = 0
        ..stallCount = 0
        ..consecutiveHardFailures = 0;
    } else {
      stats
        ..readyCount >>= periods
        ..errorCount >>= periods
        ..firstFrameTimeoutCount >>= periods
        ..stallCount >>= periods
        ..consecutiveHardFailures >>= periods;
    }
    stats.lastDecayedAtMs = now;
  }

  void _pruneExpiredPairCooldowns() {
    final now = _nowMs;
    _videoHostCooldowns.removeWhere((_, until) => until <= now);
  }

  void recordPlaybackReady(String url, {int? startupLatencyMs}) {
    final host = CdnUrlClassifier.extractHost(url);
    if (host == null) return;
    final now = _nowMs;
    final stats = _getOrCreate(host);
    final nextReady = math.min(stats.readyCount + 1, 100);
    stats
      ..readyCount = nextReady
      ..consecutiveHardFailures = 0
      ..cooldownUntilMs = 0;
    if (startupLatencyMs != null &&
        startupLatencyMs > 0 &&
        (stats.probeTtfbMs == null ||
            now - stats.probeUpdatedAtMs > probeFreshTtlMs)) {
      stats
        ..probeTtfbMs = startupLatencyMs.clamp(1, 30000)
        ..probeUpdatedAtMs = now;
    }
    sessionBanList.recordSuccess(url);
  }

  void recordProbeSuccess({
    required String host,
    required int ttfbMs,
    required double throughputKbps,
  }) {
    final now = _nowMs;
    final stats = _getOrCreate(host)
      ..probeTtfbMs = ttfbMs.clamp(1, 30000)
      ..probeThroughputKbps = throughputKbps.clamp(0.0, 1000000.0)
      ..probeUpdatedAtMs = now;
    if (stats.ewmaThroughputKbps == null ||
        now - stats.ewmaUpdatedAtMs > ewmaFreshTtlMs) {
      stats.ewmaThroughputKbps = stats.probeThroughputKbps;
    } else {
      // BiliPai EWMA formula: 0.65 * prev + 0.35 * sample
      stats.ewmaThroughputKbps =
          0.65 * stats.ewmaThroughputKbps! + 0.35 * stats.probeThroughputKbps!;
    }
    stats
      ..ewmaUpdatedAtMs = now
      // Successful probe clears stale cooldown on this host.
      ..consecutiveHardFailures = 0
      ..cooldownUntilMs = 0;
  }

  void recordFailure({
    required String url,
    required CdnFailureKind kind,
    String? videoKey,
    int? httpStatus,
    bool receivedAnyBytes = false,
  }) {
    final host = CdnUrlClassifier.extractHost(url);
    if (host == null) return;
    final now = _nowMs;

    sessionBanList.recordFailure(
      url: url,
      kind: kind,
      httpStatus: httpStatus,
      receivedAnyBytes: receivedAnyBytes,
    );

    // Rate-limit responses (412/429) must not quarantine the node.
    if (kind == CdnFailureKind.http412Or429 ||
        httpStatus == 412 ||
        httpStatus == 429) {
      return;
    }

    final stats = _getOrCreate(host);
    switch (kind) {
      case CdnFailureKind.connectionError:
      case CdnFailureKind.timeout:
      case CdnFailureKind.http5xx:
        stats.errorCount++;
        stats.consecutiveHardFailures++;
        stats.cooldownUntilMs =
            now + _cooldownDurationMs(stats.consecutiveHardFailures);
      case CdnFailureKind.http403:
      case CdnFailureKind.http404:
        // Scoped quarantine for (video, host) first; softer penalty on host
        // unless it fails repeatedly across videos.
        if (videoKey != null && videoKey.isNotEmpty) {
          _videoHostCooldowns['$videoKey|$host'] = now + scopedPairCooldownMs;
        }
        stats.errorCount++;
        stats.consecutiveHardFailures++;
        final durationMs = stats.consecutiveHardFailures >= 2
            ? secondCooldownMs
            : baseCooldownMs;
        stats.cooldownUntilMs = math.max(
          stats.cooldownUntilMs,
          now + durationMs,
        );
      case CdnFailureKind.firstFrameTimeout:
        stats.firstFrameTimeoutCount++;
        stats.consecutiveHardFailures++;
        stats.cooldownUntilMs = math.max(
          stats.cooldownUntilMs,
          now + baseCooldownMs,
        );
      case CdnFailureKind.bufferingStall:
        stats.stallCount++;
        stats.cooldownUntilMs = math.max(
          stats.cooldownUntilMs,
          now + baseCooldownMs,
        );
      case CdnFailureKind.other:
        stats.errorCount++;
        stats.cooldownUntilMs = math.max(
          stats.cooldownUntilMs,
          now + baseCooldownMs,
        );
      case CdnFailureKind.http412Or429:
        break;
    }
  }

  int _cooldownDurationMs(int consecutiveFailures) {
    if (consecutiveFailures <= 1) return baseCooldownMs;
    if (consecutiveFailures == 2) return secondCooldownMs;
    return maxCooldownMs;
  }

  bool isHostCooling(String host, {String? videoKey}) {
    final h = host.toLowerCase();
    final now = _nowMs;
    if (videoKey != null && videoKey.isNotEmpty) {
      final pairUntil = _videoHostCooldowns['$videoKey|$h'];
      if (pairUntil != null && pairUntil > now) return true;
    }
    final stats = _stats[h];
    if (stats == null) return false;
    return stats.cooldownUntilMs > now;
  }

  bool isUrlQuarantined(String url, {String? videoKey}) {
    if (sessionBanList.isUrlBanned(url)) return true;
    final host = CdnUrlClassifier.extractHost(url);
    if (host == null) return false;
    return isHostCooling(host, videoKey: videoKey);
  }

  int remainingCooldownMs(String host, {String? videoKey}) {
    final h = host.toLowerCase();
    final now = _nowMs;
    int maxRem = 0;
    if (videoKey != null && videoKey.isNotEmpty) {
      final pairUntil = _videoHostCooldowns['$videoKey|$h'];
      if (pairUntil != null && pairUntil > now) {
        maxRem = math.max(maxRem, pairUntil - now);
      }
    }
    final stats = _stats[h];
    if (stats != null && stats.cooldownUntilMs > now) {
      maxRem = math.max(maxRem, stats.cooldownUntilMs - now);
    }
    return maxRem;
  }

  CdnNodeStats? statsForHost(String host) {
    final entry = _stats[host.toLowerCase()];
    if (entry != null) {
      _applyDecay(entry, _nowMs);
    }
    return entry;
  }

  /// Composite CDN quality score ported from BiliPai `scoreCdnCandidate`.
  /// Combines actual HTTP throughput, TTFB latency, real playback success rate,
  /// and failure penalties (NEVER uses ICMP ping).
  double scoreHost(String host, {bool isRisky = false, String? videoKey}) {
    final h = host.toLowerCase();
    final now = _nowMs;
    double score = 1000.0;

    if (isRisky) {
      score -= 1000.0;
    }

    final stats = _stats[h];
    if (stats != null) {
      _applyDecay(stats, now);

      // Throughput bonus (fresh active probe or EWMA memory)
      double? throughputKbps;
      if (stats.probeThroughputKbps != null &&
          now - stats.probeUpdatedAtMs <= probeFreshTtlMs) {
        throughputKbps = stats.probeThroughputKbps;
      } else if (stats.ewmaThroughputKbps != null &&
          now - stats.ewmaUpdatedAtMs <= ewmaFreshTtlMs) {
        throughputKbps = stats.ewmaThroughputKbps;
      }
      if (throughputKbps != null) {
        score += math.min(throughputKbps / 128.0, 500.0);
      }

      // TTFB latency penalty (active HTTP probe only)
      if (stats.probeTtfbMs != null &&
          now - stats.probeUpdatedAtMs <= probeFreshTtlMs) {
        score -= math.min(stats.probeTtfbMs! / 20.0, 250.0);
      }

      // Actual playback success bonus (prioritize reliable playback nodes)
      score += math.min(stats.readyCount, 10) * 30.0;
      final totalEvents =
          stats.readyCount + stats.errorCount + stats.firstFrameTimeoutCount;
      if (totalEvents > 0) {
        score += (stats.recentSuccessRate - 0.5) * 300.0;
      }

      // Failure penalties
      score -= stats.errorCount * 240.0;
      score -= stats.firstFrameTimeoutCount * 180.0;
      score -= stats.stallCount * 60.0;
    }

    if (isHostCooling(h, videoKey: videoKey)) {
      score -= 600.0;
    }
    if (sessionBanList.isHostBanned(h)) {
      score -= 800.0;
    }
    return score;
  }

  /// Picks the highest-scoring known non-cooling host from [hosts], or null
  /// if no host has been positively observed (probe or playback success).
  String? bestObservedHost(Iterable<String> hosts, {String? videoKey}) {
    String? bestHost;
    double bestScore = double.negativeInfinity;
    for (final host in hosts) {
      final stats = statsForHost(host);
      if (stats == null) continue;
      final hasPositiveSignal =
          stats.readyCount > 0 || stats.ewmaThroughputKbps != null;
      if (!hasPositiveSignal) continue;
      if (isHostCooling(host, videoKey: videoKey) ||
          sessionBanList.isHostBanned(host)) {
        continue;
      }
      final s = scoreHost(host, videoKey: videoKey);
      if (s > bestScore) {
        bestScore = s;
        bestHost = host;
      }
    }
    return bestHost;
  }

  /// Clears all health state (primarily for tests or user reset).
  void clearAll() {
    _clearGeneration++;
    _stats.clear();
    _videoHostCooldowns.clear();
    sessionBanList.clear();
  }

  int get trackedCount => _stats.length;

  int get coolingCount {
    final now = _nowMs;
    var count = 0;
    for (final s in _stats.values) {
      if (s.cooldownUntilMs > now) count++;
    }
    return count;
  }

  /// Returns sorted read-only snapshots of all tracked CDN nodes for
  /// Settings UI diagnostics.
  List<CdnNodeSnapshot> getSnapshots() {
    final now = _nowMs;
    final list = <CdnNodeSnapshot>[];
    for (final entry in _stats.entries) {
      final host = entry.key;
      final stats = entry.value;
      _applyDecay(stats, now);
      final remMs = stats.cooldownUntilMs > now ? stats.cooldownUntilMs - now : 0;
      double? throughputKbps;
      if (stats.probeThroughputKbps != null &&
          now - stats.probeUpdatedAtMs <= probeFreshTtlMs) {
        throughputKbps = stats.probeThroughputKbps;
      } else if (stats.ewmaThroughputKbps != null &&
          now - stats.ewmaUpdatedAtMs <= ewmaFreshTtlMs) {
        throughputKbps = stats.ewmaThroughputKbps;
      }
      final ttfbMs =
          stats.probeTtfbMs != null &&
              now - stats.probeUpdatedAtMs <= probeFreshTtlMs
          ? stats.probeTtfbMs
          : null;
      list.add(
        CdnNodeSnapshot(
          host: host,
          score: scoreHost(host),
          readyCount: stats.readyCount,
          errorCount: stats.errorCount,
          firstFrameTimeoutCount: stats.firstFrameTimeoutCount,
          stallCount: stats.stallCount,
          recentSuccessRate: stats.recentSuccessRate,
          ttfbMs: ttfbMs,
          throughputKbps: throughputKbps,
          remainingCooldownSec: (remMs / 1000).ceil(),
        ),
      );
    }
    list.sort((a, b) => b.score.compareTo(a.score));
    return list;
  }

  String summaryText() {
    final total = trackedCount;
    if (total == 0) {
      return '暂无节点记录，播放视频后自动采集，点击可查看或清空缓存';
    }
    final cooling = coolingCount;
    final snapshots = getSnapshots();
    final top = snapshots.isNotEmpty && !snapshots.first.isCooling
        ? ' · 优选 ${snapshots.first.host}'
        : '';
    return '已追踪 $total 个节点，隔离冷却 $cooling 个$top（点击查看/重置）';
  }
}

class CdnNodeSnapshot {
  final String host;
  final double score;
  final int readyCount;
  final int errorCount;
  final int firstFrameTimeoutCount;
  final int stallCount;
  final double recentSuccessRate;
  final int? ttfbMs;
  final double? throughputKbps;
  final int remainingCooldownSec;

  const CdnNodeSnapshot({
    required this.host,
    required this.score,
    required this.readyCount,
    required this.errorCount,
    required this.firstFrameTimeoutCount,
    required this.stallCount,
    required this.recentSuccessRate,
    required this.ttfbMs,
    required this.throughputKbps,
    required this.remainingCooldownSec,
  });

  bool get isCooling => remainingCooldownSec > 0;
}
