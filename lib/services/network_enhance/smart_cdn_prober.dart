import 'dart:async';
import 'dart:typed_data';

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/services/network_enhance/cdn_health_manager.dart';
import 'package:PiliPlus/services/network_enhance/cdn_node_catalog.dart';
import 'package:PiliPlus/services/network_enhance/cdn_url_classifier.dart';
import 'package:dio/dio.dart';

class CdnProbeResult {
  final String url;
  final String host;
  final bool success;
  final int? httpStatus;
  final int ttfbMs;
  final int bytesRead;
  final double throughputKbps;
  final CdnFailureKind? failureKind;
  final String? errorMessage;

  const CdnProbeResult({
    required this.url,
    required this.host,
    required this.success,
    this.httpStatus,
    this.ttfbMs = 0,
    this.bytesRead = 0,
    this.throughputKbps = 0,
    this.failureKind,
    this.errorMessage,
  });
}

typedef CdnRangeProbeExecutor = Future<CdnProbeResult> Function(
  String url, {
  required int probeBytes,
  required Duration timeout,
  CancelToken? cancelToken,
});

/// Active HTTP Range (64 KB) CDN prober and 2-way fallback racer.
/// Ported from BiliPai `CdnFallbackRace` + `CdnHeadProbePolicy` + `CdnSpeedTest`.
/// Strictly evaluates real HTTP 200/206 reachability, TTFB latency, and actual
/// payload throughput (NEVER relies on ICMP Ping).
class SmartCdnProber {
  static final SmartCdnProber instance = SmartCdnProber();

  static const int defaultProbeBytes = 64 * 1024; // 64 KB (matches BiliPai)
  static const Duration defaultTimeout = Duration(milliseconds: 2800);
  static const Duration backgroundProbeCooldown = Duration(minutes: 5);

  final CdnHealthManager _health;
  final CdnRangeProbeExecutor? _customExecutor;
  final DateTime Function() _clock;

  Dio? _dio;
  int _lastBackgroundProbeGen = -1;
  int _lastBackgroundProbeAtMs = 0;
  bool _backgroundProbeRunning = false;

  /// Resets the 5-minute background probe throttle (e.g., when the user
  /// clears CDN health cache & cooldowns in Settings).
  void resetThrottle() {
    _lastBackgroundProbeGen = -1;
    _lastBackgroundProbeAtMs = 0;
  }

  SmartCdnProber({
    CdnHealthManager? healthManager,
    CdnRangeProbeExecutor? executor,
    DateTime Function()? clock,
  }) : _health = healthManager ?? CdnHealthManager.instance,
       _customExecutor = executor,
       _clock = clock ?? DateTime.now;

  Dio _ensureDio() {
    return _dio ??= Dio(
      BaseOptions(
        connectTimeout: const Duration(milliseconds: 2500),
        receiveTimeout: const Duration(milliseconds: 3500),
        followRedirects: true,
        maxRedirects: 3,
        validateStatus: (_) => true,
        headers: const {
          'user-agent': BrowserUa.pc,
          'referer': HttpString.baseUrl,
        },
      ),
    );
  }

  /// Probes a single media URL with a bounded HTTP Range GET (`0..probeBytes-1`)
  /// and records the result into [CdnHealthManager].
  Future<CdnProbeResult> probeUrl(
    String url, {
    int probeBytes = defaultProbeBytes,
    Duration timeout = defaultTimeout,
    CancelToken? cancelToken,
    String? videoKey,
    bool recordToHealth = true,
  }) async {
    final host = CdnUrlClassifier.extractHost(url) ?? '';
    if (host.isEmpty) {
      return CdnProbeResult(
        url: url,
        host: '',
        success: false,
        failureKind: CdnFailureKind.other,
        errorMessage: 'invalid url',
      );
    }

    final result = _customExecutor != null
        ? await _customExecutor(
            url,
            probeBytes: probeBytes,
            timeout: timeout,
            cancelToken: cancelToken,
          )
        : await _defaultRangeProbe(
            url,
            host: host,
            probeBytes: probeBytes,
            timeout: timeout,
            cancelToken: cancelToken,
          );

    if (recordToHealth && !(cancelToken?.isCancelled ?? false)) {
      if (result.success) {
        _health.recordProbeSuccess(
          host: host,
          ttfbMs: result.ttfbMs,
          throughputKbps: result.throughputKbps,
        );
      } else if (result.failureKind != null) {
        _health.recordFailure(
          url: url,
          kind: result.failureKind!,
          videoKey: videoKey,
          httpStatus: result.httpStatus,
          receivedAnyBytes: result.bytesRead > 0,
        );
      }
    }
    return result;
  }

  Future<CdnProbeResult> _defaultRangeProbe(
    String url, {
    required String host,
    required int probeBytes,
    required Duration timeout,
    CancelToken? cancelToken,
  }) async {
    final dio = _ensureDio();
    final sw = Stopwatch()..start();
    int ttfbMs = 0;
    int bytesRead = 0;

    try {
      final resp = await dio
          .get<ResponseBody>(
            url,
            cancelToken: cancelToken,
            options: Options(
              responseType: ResponseType.stream,
              receiveTimeout: timeout,
              sendTimeout: timeout,
              headers: {
                'range': 'bytes=0-${probeBytes - 1}',
                'user-agent': BrowserUa.pc,
                'referer': HttpString.baseUrl,
              },
            ),
          )
          .timeout(timeout);

      final status = resp.statusCode ?? 0;
      ttfbMs = sw.elapsedMilliseconds.clamp(1, 30000);

      if (status != 200 && status != 206) {
        // Drain/close response stream promptly without reading full body.
        await resp.data?.stream.drain<void>().catchError((_) {});
        return CdnProbeResult(
          url: url,
          host: host,
          success: false,
          httpStatus: status,
          ttfbMs: ttfbMs,
          failureKind: _classifyHttpStatus(status),
          errorMessage: 'HTTP $status',
        );
      }

      final stream = resp.data?.stream;
      if (stream != null) {
        final completer = Completer<void>();
        late final StreamSubscription<Uint8List> sub;
        sub = stream.listen(
          (chunk) {
            bytesRead += chunk.length;
            if (bytesRead >= probeBytes && !completer.isCompleted) {
              sub.cancel();
              completer.complete();
            }
          },
          onError: (Object e) {
            if (!completer.isCompleted) completer.completeError(e);
          },
          onDone: () {
            if (!completer.isCompleted) completer.complete();
          },
          cancelOnError: true,
        );
        try {
          await completer.future.timeout(timeout);
        } on TimeoutException {
          await sub.cancel();
          if (bytesRead <= 0) rethrow;
        }
      }

      sw.stop();
      if (bytesRead <= 0) {
        return CdnProbeResult(
          url: url,
          host: host,
          success: false,
          httpStatus: status,
          ttfbMs: ttfbMs,
          failureKind: CdnFailureKind.connectionError,
          errorMessage: 'empty payload',
        );
      }

      final elapsedMs = sw.elapsedMilliseconds.clamp(1, 60000);
      // Kbps = (bytes * 8) / elapsedMs  (since bits / ms == kbits / s)
      final throughputKbps = (bytesRead * 8.0) / elapsedMs;

      return CdnProbeResult(
        url: url,
        host: host,
        success: true,
        httpStatus: status,
        ttfbMs: ttfbMs,
        bytesRead: bytesRead,
        throughputKbps: throughputKbps,
      );
    } on TimeoutException catch (e) {
      return CdnProbeResult(
        url: url,
        host: host,
        success: false,
        ttfbMs: sw.elapsedMilliseconds,
        bytesRead: bytesRead,
        failureKind: CdnFailureKind.timeout,
        errorMessage: e.toString(),
      );
    } on DioException catch (e) {
      if (CancelToken.isCancel(e)) {
        return CdnProbeResult(
          url: url,
          host: host,
          success: false,
          ttfbMs: sw.elapsedMilliseconds,
          bytesRead: bytesRead,
          errorMessage: 'cancelled',
        );
      }
      final status = e.response?.statusCode;
      return CdnProbeResult(
        url: url,
        host: host,
        success: false,
        httpStatus: status,
        ttfbMs: sw.elapsedMilliseconds,
        bytesRead: bytesRead,
        failureKind: status != null
            ? _classifyHttpStatus(status)
            : (e.type == DioExceptionType.connectionTimeout ||
                      e.type == DioExceptionType.receiveTimeout ||
                      e.type == DioExceptionType.sendTimeout
                  ? CdnFailureKind.timeout
                  : CdnFailureKind.connectionError),
        errorMessage: e.message ?? e.type.name,
      );
    } catch (e) {
      return CdnProbeResult(
        url: url,
        host: host,
        success: false,
        ttfbMs: sw.elapsedMilliseconds,
        bytesRead: bytesRead,
        failureKind: CdnFailureKind.connectionError,
        errorMessage: e.toString(),
      );
    }
  }

  /// Races up to [maxConcurrent] backup URLs concurrently with a 64 KB Range
  /// GET and returns the first verified winner, cancelling the slower racers.
  /// Mirrors BiliPai `CdnFallbackRace`.
  Future<CdnProbeResult?> raceFallbackCandidates(
    List<String> urls, {
    int maxConcurrent = 2,
    int probeBytes = defaultProbeBytes,
    Duration timeout = defaultTimeout,
    String? videoKey,
  }) async {
    final candidates = urls.take(maxConcurrent).toList();
    if (candidates.isEmpty) return null;
    if (candidates.length == 1) {
      final single = await probeUrl(
        candidates.first,
        probeBytes: probeBytes,
        timeout: timeout,
        videoKey: videoKey,
      );
      return single.success ? single : null;
    }

    final tokens = List.generate(candidates.length, (_) => CancelToken());
    final winner = Completer<CdnProbeResult?>();
    var remaining = candidates.length;

    for (var i = 0; i < candidates.length; i++) {
      final index = i;
      unawaited(
        probeUrl(
          candidates[index],
          probeBytes: probeBytes,
          timeout: timeout,
          cancelToken: tokens[index],
          videoKey: videoKey,
        ).then((res) {
          if (res.success && !winner.isCompleted) {
            winner.complete(res);
            for (var j = 0; j < tokens.length; j++) {
              if (j != index && !tokens[j].isCancelled) {
                tokens[j].cancel('lost fallback race');
              }
            }
          } else {
            remaining--;
            if (remaining <= 0 && !winner.isCompleted) {
              winner.complete(null);
            }
          }
        }).catchError((_) {
          remaining--;
          if (remaining <= 0 && !winner.isCompleted) {
            winner.complete(null);
          }
        }),
      );
    }

    return winner.future;
  }

  /// Throttled background probe of top UPOS candidate nodes (at most once per
  /// 5 minutes per network generation) so Auto mode continuously maintains
  /// accurate throughput + TTFB + HTTP success rankings.
  Future<List<CdnProbeResult>> maybeProbePoolInBackground({
    required String sampleUrl,
    CdnRegion? region,
    int maxHosts = 4,
    bool force = false,
  }) async {
    if (!CdnUrlClassifier.isHostPortableUrl(sampleUrl)) return const [];
    final nowMs = _clock().millisecondsSinceEpoch;
    final gen = _health.networkGeneration;
    if (!force) {
      if (_backgroundProbeRunning) return const [];
      if (_lastBackgroundProbeGen == gen &&
          nowMs - _lastBackgroundProbeAtMs <
              backgroundProbeCooldown.inMilliseconds) {
        return const [];
      }
    }

    _backgroundProbeRunning = true;
    _lastBackgroundProbeGen = gen;
    _lastBackgroundProbeAtMs = nowMs;

    try {
      final effectiveRegion =
          region ?? CdnUrlClassifier.inferRegionFromUrls([sampleUrl]);
      final hosts = CdnNodeCatalog.poolHostsForRegion(
        effectiveRegion,
      ).take(maxHosts);
      final futures = <Future<CdnProbeResult>>[];
      for (final host in hosts) {
        final rewritten = CdnUrlClassifier.rewriteHost(sampleUrl, host);
        if (rewritten == null) continue;
        futures.add(
          probeUrl(
            rewritten,
            probeBytes: defaultProbeBytes,
            timeout: defaultTimeout,
          ),
        );
      }
      return await Future.wait(futures);
    } finally {
      _backgroundProbeRunning = false;
    }
  }

  static CdnFailureKind _classifyHttpStatus(int status) {
    if (status == 403) return CdnFailureKind.http403;
    if (status == 404) return CdnFailureKind.http404;
    if (status == 412 || status == 429) return CdnFailureKind.http412Or429;
    if (status >= 500) return CdnFailureKind.http5xx;
    return CdnFailureKind.other;
  }
}
