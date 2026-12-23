import 'dart:collection';
import 'dart:math' as math;

import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/services/network_enhance/cdn_url_classifier.dart';

class CachedPlayUrlEntry {
  final PlayUrlModel model;
  final int cachedAtMs;
  final int expiresAtMs;
  final int networkGeneration;

  const CachedPlayUrlEntry({
    required this.model,
    required this.cachedAtMs,
    required this.expiresAtMs,
    required this.networkGeneration,
  });

  bool isExpired(int nowMs) => nowMs >= expiresAtMs;
}

/// Ported from BiliPai `PlayUrlCache` + `PlayUrlCachePolicy` +
/// `PlaybackCooldownManager`.
/// - Respects Bilibili URL `deadline` query params (`min(10min, deadline - 30s)`).
/// - Invalidates cleanly on HTTP 403 or manual refresh.
/// - Tracks risk-control (412 / -351 / -352 / v_voucher) cooldowns to prevent
///   hammering Bilibili APIs into deeper throttling.
class PlayUrlCacheManager {
  static final PlayUrlCacheManager instance = PlayUrlCacheManager();

  static const int maxEntries = 120;
  static const int defaultTtlMs = 10 * 60 * 1000; // 10 min
  static const int deadlineSafetyMarginMs = 30 * 1000; // 30s
  static const int riskControlCooldownMs = 120 * 1000; // 120s
  static const int perVideoCooldownMs = 60 * 1000; // 60s
  static const int perVideoFailureThreshold = 3;

  final DateTime Function() _clock;
  final LinkedHashMap<String, CachedPlayUrlEntry> _cache = LinkedHashMap();

  int _riskCooldownUntilMs = 0;
  final Map<String, int> _videoApiFailures = {};
  final Map<String, int> _videoCooldownUntilMs = {};

  PlayUrlCacheManager({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  int get _nowMs => _clock().millisecondsSinceEpoch;

  static String buildKey({
    required String bvid,
    required int cid,
    required String videoTypeName,
    String? language,
    String accountScope = 'default',
  }) => '$accountScope:$bvid:$cid:$videoTypeName:${language ?? ''}';

  /// Computes exact cache expiry scanning all `dash.video`, `dash.audio`,
  /// and `durl` URLs' `deadline` params (`min(now + 10m, minDeadline - 30s)`).
  static int resolveExpiresAtMs(
    PlayUrlModel model, {
    required int nowMs,
  }) {
    var expiresAt = nowMs + defaultTtlMs;
    final urls = <String>[];
    final dash = model.dash;
    if (dash != null) {
      if (dash.video != null) {
        for (final v in dash.video!) {
          urls.addAll(v.playUrls);
        }
      }
      if (dash.audio != null) {
        for (final a in dash.audio!) {
          urls.addAll(a.playUrls);
        }
      }
    }
    if (model.durl != null) {
      for (final d in model.durl!) {
        urls.addAll(d.playUrls);
      }
    }
    for (final u in urls) {
      final d = CdnUrlClassifier.extractDeadlineMs(u);
      if (d != null) {
        expiresAt = math.min(expiresAt, d - deadlineSafetyMarginMs);
      }
    }
    return expiresAt;
  }

  /// Returns whether an API response code or HTTP status represents Bilibili
  /// risk control (412 / -351 / -352 / v_voucher).
  static bool isRiskControlResponse({
    int? httpStatus,
    int? apiCode,
    bool hasVoucher = false,
  }) {
    if (hasVoucher) return true;
    if (httpStatus == 412 || httpStatus == 429) return true;
    return apiCode == -351 || apiCode == -352 || apiCode == -412;
  }

  PlayUrlModel? get(
    String key, {
    int? expectedNetworkGeneration,
  }) {
    final entry = _cache[key];
    if (entry == null) return null;
    final now = _nowMs;
    if (entry.isExpired(now) ||
        (expectedNetworkGeneration != null &&
            entry.networkGeneration != expectedNetworkGeneration)) {
      _cache.remove(key);
      return null;
    }
    // LRU touch
    _cache.remove(key);
    _cache[key] = entry;
    return entry.model;
  }

  void put(
    String key,
    PlayUrlModel model, {
    int networkGeneration = 0,
  }) {
    final now = _nowMs;
    final expiresAt = resolveExpiresAtMs(model, nowMs: now);
    if (expiresAt <= now) return;

    _cache.remove(key);
    _cache[key] = CachedPlayUrlEntry(
      model: model,
      cachedAtMs: now,
      expiresAtMs: expiresAt,
      networkGeneration: networkGeneration,
    );
    while (_cache.length > maxEntries) {
      _cache.remove(_cache.keys.first);
    }
  }

  void invalidateVideo(String bvid, int cid) {
    final token = ':$bvid:$cid:';
    _cache.removeWhere((key, _) => key.contains(token));
  }

  void clearCache() => _cache.clear();

  void recordRiskControlHit() {
    _riskCooldownUntilMs = _nowMs + riskControlCooldownMs;
  }

  bool get isInRiskCooldown => _nowMs < _riskCooldownUntilMs;

  int get remainingRiskCooldownMs =>
      math.max(0, _riskCooldownUntilMs - _nowMs);

  void recordVideoApiFailure(String videoKey) {
    final count = (_videoApiFailures[videoKey] ?? 0) + 1;
    _videoApiFailures[videoKey] = count;
    if (count >= perVideoFailureThreshold) {
      _videoCooldownUntilMs[videoKey] = _nowMs + perVideoCooldownMs;
    }
  }

  void recordVideoApiSuccess(String videoKey) {
    _videoApiFailures.remove(videoKey);
    _videoCooldownUntilMs.remove(videoKey);
    _riskCooldownUntilMs = 0;
  }

  void clearVideoCooldown(String videoKey) {
    _videoApiFailures.remove(videoKey);
    _videoCooldownUntilMs.remove(videoKey);
  }

  bool isVideoInCooldown(String videoKey) {
    final until = _videoCooldownUntilMs[videoKey];
    if (until == null) return false;
    if (_nowMs >= until) {
      _videoCooldownUntilMs.remove(videoKey);
      _videoApiFailures.remove(videoKey);
      return false;
    }
    return true;
  }

  void clearAll() {
    _cache.clear();
    _riskCooldownUntilMs = 0;
    _videoApiFailures.clear();
    _videoCooldownUntilMs.clear();
  }
}
