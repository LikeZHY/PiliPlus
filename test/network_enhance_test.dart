import 'dart:io';

import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/services/network_enhance/cdn_candidate_pool.dart';
import 'package:PiliPlus/services/network_enhance/cdn_health_manager.dart';
import 'package:PiliPlus/services/network_enhance/cdn_node_catalog.dart';
import 'package:PiliPlus/services/network_enhance/cdn_url_classifier.dart';
import 'package:PiliPlus/services/network_enhance/play_url_cache.dart';
import 'package:PiliPlus/services/network_enhance/playback_error_classifier.dart';
import 'package:PiliPlus/services/network_enhance/smart_cdn_prober.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('1. CdnUrlClassifier — Risky Detection, Port Stripping & Signature Safety', () {
    test('detects PCDN/MCDN/non-standard-port/IPv4/os=mcdn as risky', () {
      expect(
        CdnUrlClassifier.isRiskyUrl(
          'https://xy123x45x67x89xy.mcdn.bilivideo.cn:4480/upgcxcode/1/2/3.m4s?os=mcdn',
        ),
        isTrue,
      );
      expect(
        CdnUrlClassifier.isRiskyUrl(
          'https://112.13.45.67:8082/v1/resource/12345.m4s',
        ),
        isTrue,
      );
      expect(
        CdnUrlClassifier.isRiskyUrl(
          'https://cn-gd-cm.szbdyd.com/upgcxcode/1/2/3.m4s?xy_usource=upos-sz-mirrorcos.bilivideo.com',
        ),
        isTrue,
      );
      expect(
        CdnUrlClassifier.isRiskyUrl(
          'https://upos-sz-mirrorcoso1.bilivideo.com/upgcxcode/1/2/3.m4s?os=mcdn',
        ),
        isTrue,
      );
      expect(
        CdnUrlClassifier.isCleanRegularCdnUrl(
          'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/1/2/3.m4s?e=1999999999&os=upos',
        ),
        isTrue,
      );
    });

    test('rewriteHost strips non-443 port and preserves raw query/signatures byte-for-byte', () {
      const mcdnUrl =
          'http://xy123.mcdn.bilivideo.cn:4480/upgcxcode/01/02/30080.m4s'
          '?e=1999999999&uipk=5&nbs=1&deadline=1999999999&gen=playurlv2'
          '&os=mcdn&oi=123456&trid=abcd&sign=abc%2Bdef%2F123%3D#frag';

      final rewritten = CdnUrlClassifier.rewriteHost(
        mcdnUrl,
        'upos-sz-mirrorcos.bilivideo.com',
      );

      expect(rewritten, isNotNull);
      expect(rewritten, startsWith('https://upos-sz-mirrorcos.bilivideo.com/'));
      expect(rewritten, isNot(contains(':4480')));
      expect(
        rewritten,
        endsWith(
          '/upgcxcode/01/02/30080.m4s?e=1999999999&uipk=5&nbs=1'
          '&deadline=1999999999&gen=playurlv2&os=mcdn&oi=123456'
          '&trid=abcd&sign=abc%2Bdef%2F123%3D#frag',
        ),
      );
    });

    test('never rewrites Akamai URLs or rewrites to Akamai (preserves hdnts)', () {
      const akamaiUrl =
          'https://upos-hz-mirrorakam.akamaized.net/upgcxcode/1/2/3.m4s?hdnts=exp=1999999999~hmac=deadbeef';
      const normalUrl =
          'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/1/2/3.m4s?e=1999999999';

      expect(CdnUrlClassifier.isHostPortableUrl(akamaiUrl), isFalse);
      expect(
        CdnUrlClassifier.rewriteHost(
          akamaiUrl,
          'upos-sz-mirrorali.bilivideo.com',
        ),
        isNull,
      );
      expect(
        CdnUrlClassifier.rewriteHost(
          normalUrl,
          'upos-hz-mirrorakam.akamaized.net',
        ),
        isNull,
      );
    });

    test('extracts szbdyd upstream host, region, and deadline expiration', () {
      const szbdyd =
          'https://node1.szbdyd.com/upgcxcode/1/2/3.m4s?xy_usource=upos-sz-mirrorhw.bilivideo.com&deadline=1700000100';
      expect(
        CdnUrlClassifier.extractSzbdydUpstreamHost(szbdyd),
        'upos-sz-mirrorhw.bilivideo.com',
      );
      expect(
        CdnUrlClassifier.inferRegionFromUrls([
          'https://upos-sz-mirroraliov.bilivideo.com/upgcxcode/1.m4s',
        ]),
        CdnRegion.overseas,
      );
      expect(
        CdnUrlClassifier.isUrlExpired(
          szbdyd,
          now: DateTime.fromMillisecondsSinceEpoch(1700000080 * 1000),
        ),
        isTrue, // within 30s safety margin
      );
      expect(
        CdnUrlClassifier.isUrlExpired(
          szbdyd,
          now: DateTime.fromMillisecondsSinceEpoch(1700000000 * 1000),
        ),
        isFalse,
      );
    });
  });

  group('2. CdnHealthManager & Session Blame Attribution', () {
    test('quarantine has bounded TTL (never permanent) and excludes 412/429', () {
      var now = DateTime(2026, 12, 23, 12, 0, 0);
      final health = CdnHealthManager(clock: () => now);
      const url =
          'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/1/2/3.m4s?e=1';

      // 412/429 must NEVER quarantine the node
      health.recordFailure(
        url: url,
        kind: CdnFailureKind.http412Or429,
        httpStatus: 412,
        videoKey: 'BV1:1',
      );
      expect(
        health.isHostCooling('upos-sz-mirrorali.bilivideo.com'),
        isFalse,
      );
      expect(health.sessionBanList.isUrlBanned(url), isFalse);

      // Connection failure #1 -> 30s cooldown
      health.recordFailure(
        url: url,
        kind: CdnFailureKind.connectionError,
        videoKey: 'BV1:1',
      );
      expect(
        health.isHostCooling('upos-sz-mirrorali.bilivideo.com'),
        isTrue,
      );

      // After 31s, cooldown expires (never permanent!)
      now = now.add(const Duration(seconds: 31));
      expect(
        health.isHostCooling('upos-sz-mirrorali.bilivideo.com'),
        isFalse,
      );

      // Failure #2 -> 120s cooldown; Failure #3 -> capped at 300s
      health.recordFailure(
        url: url,
        kind: CdnFailureKind.http5xx,
        httpStatus: 503,
        videoKey: 'BV1:1',
      );
      expect(
        health.remainingCooldownMs('upos-sz-mirrorali.bilivideo.com'),
        120000,
      );
      health.recordFailure(
        url: url,
        kind: CdnFailureKind.timeout,
        videoKey: 'BV1:1',
      );
      expect(
        health.remainingCooldownMs('upos-sz-mirrorali.bilivideo.com'),
        300000,
      );
    });

    test('network switch isolates Wi-Fi vs Cellular metrics cleanly', () {
      final health = CdnHealthManager();
      const url =
          'https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/2/3.m4s?e=1';
      health.onNetworkChanged('wifi');
      health.recordFailure(
        url: url,
        kind: CdnFailureKind.connectionError,
        videoKey: 'BV1:1',
      );
      expect(health.isUrlQuarantined(url, videoKey: 'BV1:1'), isTrue);

      final prevGen = health.networkGeneration;
      health.onNetworkChanged('mobile');
      expect(health.networkGeneration, prevGen + 1);
      expect(health.isUrlQuarantined(url, videoKey: 'BV1:1'), isFalse);
    });

    test('composite score favors actual playback success and HTTP throughput over failures', () {
      var now = DateTime(2026, 12, 23, 12, 0, 0);
      const fastReliable = 'upos-sz-mirrorcos.bilivideo.com';
      const flakyLowLatency = 'upos-sz-mirrorali.bilivideo.com';
      final health = CdnHealthManager(clock: () => now)
        ..recordProbeSuccess(
          host: fastReliable,
          ttfbMs: 80,
          throughputKbps: 25000,
        )
        ..recordPlaybackReady('https://$fastReliable/upgcxcode/1.m4s')
        ..recordPlaybackReady('https://$fastReliable/upgcxcode/2.m4s')
        ..recordProbeSuccess(
          host: flakyLowLatency,
          ttfbMs: 15, // low latency but failing playback!
          throughputKbps: 5000,
        )
        ..recordFailure(
          url: 'https://$flakyLowLatency/upgcxcode/1.m4s',
          kind: CdnFailureKind.http403,
          httpStatus: 403,
        );

      expect(
        health.scoreHost(fastReliable),
        greaterThan(health.scoreHost(flakyLowLatency)),
      );

      // 30-minute half-life decay
      now = now.add(const Duration(minutes: 60));
      final stats = health.statsForHost(fastReliable)!;
      expect(stats.readyCount, 0); // 2 >> 2 == 0
    });
  });

  group('3. CdnCandidatePoolBuilder — Preservation, Alignment & Auto/Manual Modes', () {
    test('prioritizes regular CDN over MCDN, preserves originals, and aligns audio/video', () {
      final health = CdnHealthManager();
      const mcdnVideo =
          'https://xy1.mcdn.bilivideo.cn:4480/upgcxcode/v/1.m4s?deadline=1999999999&sign=v1';
      const cleanVideo =
          'https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v/1.m4s?deadline=1999999999&sign=v1';
      const mcdnAudio =
          'https://xy2.mcdn.bilivideo.cn:4483/upgcxcode/a/1.m4s?deadline=1999999999&sign=a1';
      const cleanAudio =
          'https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/a/1.m4s?deadline=1999999999&sign=a1';

      final plan = CdnCandidatePoolBuilder.buildPlan(
        rawVideoUrls: [mcdnVideo, cleanVideo],
        rawAudioUrls: [mcdnAudio, cleanAudio],
        preference: CDNService.auto,
        disableAudioCdn: false,
        videoKey: 'BV100:1',
        healthManager: health,
      );

      // Regular CDN chosen first over MCDN
      expect(plan.primary.videoUrl, cleanVideo);
      // Audio aligned to same clean host when portable
      expect(
        CdnUrlClassifier.extractHost(plan.primary.audioUrl),
        'upos-sz-mirrorcos.bilivideo.com',
      );
      // All original URLs retained in track candidates
      expect(plan.videoTrackCandidates, containsAll([mcdnVideo, cleanVideo]));
      expect(plan.audioTrackCandidates, containsAll([mcdnAudio, cleanAudio]));
      // No leaked ports in any rewritten candidate
      for (final u in plan.videoTrackCandidates) {
        if (u != mcdnVideo) {
          expect(u, isNot(contains(':4480')));
        }
      }
    });

    test('respects disableAudioCdn without forcing ali host', () {
      final health = CdnHealthManager();
      const v1 =
          'https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v/1.m4s?sign=v1';
      const a1 =
          'https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/a/1.m4s?sign=a1';

      final plan = CdnCandidatePoolBuilder.buildPlan(
        rawVideoUrls: [v1],
        rawAudioUrls: [a1],
        preference: CDNService.ali,
        disableAudioCdn: true,
        videoKey: 'BV101:1',
        healthManager: health,
      );

      expect(
        CdnUrlClassifier.extractHost(plan.primary.videoUrl),
        'upos-sz-mirrorali.bilivideo.com',
      );
      expect(plan.primary.audioUrl, a1);
    });
  });

  group('4. SmartCdnProber — Real Local HTTP Range Probing & Fallback Race', () {
    late HttpServer server;

    setUp(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
        ..listen((HttpRequest req) async {
        switch (req.uri.path) {
          case '/fast-ok':
            req.response.statusCode = HttpStatus.partialContent;
            req.response.add(List<int>.filled(65536, 42));
            await req.response.close();
          case '/slow-ok':
            await Future<void>.delayed(const Duration(milliseconds: 350));
            req.response.statusCode = HttpStatus.partialContent;
            req.response.add(List<int>.filled(65536, 42));
            await req.response.close();
          case '/err-403':
            req.response.statusCode = HttpStatus.forbidden;
            await req.response.close();
          case '/err-412':
            req.response.statusCode = HttpStatus.preconditionFailed;
            await req.response.close();
          case '/err-503':
            req.response.statusCode = HttpStatus.serviceUnavailable;
            await req.response.close();
          default:
            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
        }
      });
    });

    tearDown(() async {
      await server.close(force: true);
    });

    test('measures real 64KB Range throughput & classifies 403/412/503 accurately', () async {
      final health = CdnHealthManager();
      final prober = SmartCdnProber(healthManager: health);
      final base = 'http://127.0.0.1:${server.port}';

      final okRes = await prober.probeUrl('$base/fast-ok');
      expect(okRes.success, isTrue);
      expect(okRes.httpStatus, 206);
      expect(okRes.bytesRead, 65536);
      expect(okRes.throughputKbps, greaterThan(0));

      final res403 = await prober.probeUrl('$base/err-403');
      expect(res403.success, isFalse);
      expect(res403.httpStatus, 403);
      expect(res403.failureKind, CdnFailureKind.http403);

      final res412 = await prober.probeUrl('$base/err-412');
      expect(res412.success, isFalse);
      expect(res412.httpStatus, 412);
      expect(res412.failureKind, CdnFailureKind.http412Or429);

      final res503 = await prober.probeUrl('$base/err-503');
      expect(res503.success, isFalse);
      expect(res503.httpStatus, 503);
      expect(res503.failureKind, CdnFailureKind.http5xx);
    });

    test('raceFallbackCandidates picks fast healthy server over 503/slow servers', () async {
      final health = CdnHealthManager();
      final prober = SmartCdnProber(healthManager: health);
      final base = 'http://127.0.0.1:${server.port}';

      final winner = await prober.raceFallbackCandidates([
        '$base/err-503',
        '$base/fast-ok',
      ]);
      expect(winner, isNotNull);
      expect(winner!.url, '$base/fast-ok');

      final winnerSpeed = await prober.raceFallbackCandidates([
        '$base/slow-ok',
        '$base/fast-ok',
      ]);
      expect(winnerSpeed, isNotNull);
      expect(winnerSpeed!.url, '$base/fast-ok');
    });
  });

  group('5. PlayUrlCacheManager — Deadline Expiry & Risk Cooldown', () {
    test('respects deadline - 30s, invalidates on 403, and enforces 412 cooldown', () {
      var now = DateTime.fromMillisecondsSinceEpoch(1700000000 * 1000);
      final cache = PlayUrlCacheManager(clock: () => now);
      final model = PlayUrlModel.fromJson({
        'dash': {
          'video': [
            {
              'id': 80,
              'baseUrl':
                  'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/v.m4s?deadline=1700000120',
            },
          ],
          'audio': [
            {
              'id': 30280,
              'baseUrl':
                  'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/a.m4s?deadline=1700000120',
            },
          ],
        },
      });

      final key = PlayUrlCacheManager.buildKey(
        bvid: 'BV1test',
        cid: 1001,
        videoTypeName: 'ugc',
      );
      cache.put(key, model, networkGeneration: 1);
      expect(cache.get(key, expectedNetworkGeneration: 1), isNotNull);
      // Network change invalidates cached entry
      expect(cache.get(key, expectedNetworkGeneration: 2), isNull);

      cache.put(key, model, networkGeneration: 2);
      // At deadline - 30s (t + 90s), must expire
      now = DateTime.fromMillisecondsSinceEpoch(1700000090 * 1000);
      expect(cache.get(key, expectedNetworkGeneration: 2), isNull);

      // Risk control detection & cooldown
      expect(
        PlayUrlCacheManager.isRiskControlResponse(httpStatus: 412),
        isTrue,
      );
      expect(
        PlayUrlCacheManager.isRiskControlResponse(apiCode: -352),
        isTrue,
      );
      expect(
        PlayUrlCacheManager.isRiskControlResponse(hasVoucher: true),
        isTrue,
      );
      cache.recordRiskControlHit();
      expect(cache.isInRiskCooldown, isTrue);
      now = now.add(const Duration(seconds: 121));
      expect(cache.isInRiskCooldown, isFalse);
    });
  });

  group('6. PlaybackErrorClassifier & Recovery State Machine (A–F Differentiation & 30+ Video Endurance)', () {
    test('strictly distinguishes Categories A, B, C, D, E, F', () {
      final now = DateTime.fromMillisecondsSinceEpoch(1700000200 * 1000);
      const vUrl =
          'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/v.m4s?deadline=1700005000';
      const aUrlDiffCdn =
          'https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/a.m4s?deadline=1700005000';
      const expiredUrl =
          'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/v.m4s?deadline=1700000100';

      // A. CDN connection failure
      final errA = PlaybackErrorClassifier.classifyMpvEvent(
        message: 'Failed to open edl://!no_chapters;%70%$vUrl',
        activeVideoUrl: vUrl,
        activeAudioUrl: vUrl,
        now: now,
      );
      expect(errA?.category, PlaybackErrorCategory.cdnConnectionFailure);

      // B. HTTP 403 / 503
      final errB403 = PlaybackErrorClassifier.classifyMpvEvent(
        prefix: 'ffmpeg/http',
        message: 'HTTP error 403 Forbidden',
        activeVideoUrl: vUrl,
        activeAudioUrl: vUrl,
        now: now,
      );
      expect(errB403?.category, PlaybackErrorCategory.httpStatusError);
      expect(errB403?.httpStatusCode, 403);

      // C. Expired PlayURL on 403
      final errC = PlaybackErrorClassifier.classifyMpvEvent(
        prefix: 'ffmpeg/http',
        message: 'HTTP error 403 Forbidden',
        activeVideoUrl: expiredUrl,
        activeAudioUrl: expiredUrl,
        now: now,
      );
      expect(errC?.category, PlaybackErrorCategory.playUrlExpired);

      // D. Decoding failure (MUST NOT be misclassified as CDN)
      final errD = PlaybackErrorClassifier.classifyMpvEvent(
        message: 'Could not open codec av1 (mediacodec)',
        activeVideoUrl: vUrl,
        activeAudioUrl: aUrlDiffCdn,
        now: now,
      );
      expect(errD?.category, PlaybackErrorCategory.decodeFailure);

      // E. Audio/video tracks on different CDNs -> audio fails independently
      final errE = PlaybackErrorClassifier.classifyMpvEvent(
        prefix: 'ffmpeg/http',
        message: 'HTTP error 404 Not Found $aUrlDiffCdn',
        activeVideoUrl: vUrl,
        activeAudioUrl: aUrlDiffCdn,
        now: now,
      );
      expect(errE?.category, PlaybackErrorCategory.trackCdnMismatch);
      expect(errE?.track, PlaybackTrackKind.audio);

      // F. Surface/rendering anomaly (audio/position advancing, width == 0)
      final errF = PlaybackErrorClassifier.classifyWatchdogAnomaly(
        isPlaying: true,
        isBuffering: false,
        videoWidth: 0,
        videoHeight: 0,
        positionMs: 3200,
        bufferedSec: 8,
        hasSurfaceRect: false,
        isAudioOnly: false,
        activeVideoUrl: vUrl,
        activeAudioUrl: vUrl,
        now: now,
      );
      expect(errF.category, PlaybackErrorCategory.surfaceRenderFailure);
    });

    test('recovery ladder enforces bounded retries, 403 PlayURL refresh, and single-track swap', () {
      final health = CdnHealthManager();
      final plan = CdnCandidatePoolBuilder.buildPlan(
        rawVideoUrls: const [
          'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/v.m4s?deadline=1999999999',
          'https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v.m4s?deadline=1999999999',
        ],
        rawAudioUrls: const [
          'https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/a.m4s?deadline=1999999999',
          'https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/a.m4s?deadline=1999999999',
        ],
        preference: CDNService.auto,
        disableAudioCdn: true,
        videoKey: 'BV_LADDER:1',
        healthManager: health,
      );

      final session = PlaybackRecoverySession(
        generation: 1,
        videoKey: 'BV_LADDER:1',
      )..markAttempted(plan.primary.videoUrl, plan.primary.audioUrl);

      // Step 1: Audio single-track failure -> swaps ONLY audio track
      final action1 = session.decide(
        error: ClassifiedPlaybackError(
          category: PlaybackErrorCategory.trackCdnMismatch,
          track: PlaybackTrackKind.audio,
          httpStatusCode: 404,
          failingUrl: plan.primary.audioUrl,
          failingHost: plan.primary.audioHost,
          rawMessage: 'audio 404',
        ),
        plan: plan,
        health: health,
        isAutoMode: true,
      );
      expect(action1, isA<SwitchSingleTrackAction>());
      expect(
        (action1 as SwitchSingleTrackAction).track,
        PlaybackTrackKind.audio,
      );

      // Step 2: Exhaust paired CDN swaps -> triggers PlayURL refresh ONCE -> then GiveUp (no infinite loop!)
      var sawRefresh = false;
      var sawGiveUp = false;
      for (var i = 0; i < 12; i++) {
        final act = session.decide(
          error: ClassifiedPlaybackError(
            category: PlaybackErrorCategory.httpStatusError,
            track: PlaybackTrackKind.both,
            httpStatusCode: 403,
            failingUrl: plan.primary.videoUrl,
            failingHost: plan.primary.videoHost,
            rawMessage: 'HTTP error 403 Forbidden',
          ),
          plan: plan,
          health: health,
          isAutoMode: true,
        );
        if (act is SwitchPairedCdnAction) {
          session.markAttempted(act.candidate.videoUrl, act.candidate.audioUrl);
        } else if (act is RefreshPlayUrlAction) {
          sawRefresh = true;
        } else if (act is GiveUpAction) {
          sawGiveUp = true;
          break;
        }
      }
      expect(sawRefresh, isTrue);
      expect(sawGiveUp, isTrue);
      expect(session.playUrlRefreshes, 1);
    });

    test('Decode (D) and Surface (F) failures NEVER switch CDN or ban hosts', () {
      final health = CdnHealthManager();
      final plan = CdnCandidatePoolBuilder.buildPlan(
        rawVideoUrls: const [
          'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/v.m4s?deadline=1999999999',
        ],
        preference: CDNService.auto,
        videoKey: 'BV_DF:1',
        healthManager: health,
      );

      final sDecode = PlaybackRecoverySession(generation: 1, videoKey: 'BV_DF:1');
      final a1 = sDecode.decide(
        error: const ClassifiedPlaybackError(
          category: PlaybackErrorCategory.decodeFailure,
          track: PlaybackTrackKind.video,
          rawMessage: 'Could not open codec av1',
        ),
        plan: plan,
        health: health,
        isAutoMode: true,
        canSwitchToAvc: true,
      );
      expect(a1, isA<FallbackDecodeAction>());
      expect((a1 as FallbackDecodeAction).useSoftwareDecode, isTrue);

      final a2 = sDecode.decide(
        error: const ClassifiedPlaybackError(
          category: PlaybackErrorCategory.decodeFailure,
          track: PlaybackTrackKind.video,
          rawMessage: 'Could not open codec av1',
        ),
        plan: plan,
        health: health,
        isAutoMode: true,
        canSwitchToAvc: true,
      );
      expect(a2, isA<FallbackDecodeAction>());
      expect((a2 as FallbackDecodeAction).switchToAvc, isTrue);
      expect(health.isHostCooling('upos-sz-mirrorali.bilivideo.com'), isFalse);

      final sSurface = PlaybackRecoverySession(generation: 2, videoKey: 'BV_DF:2');
      final f1 = sSurface.decide(
        error: const ClassifiedPlaybackError(
          category: PlaybackErrorCategory.surfaceRenderFailure,
          track: PlaybackTrackKind.video,
          rawMessage: 'watchdog: width=0',
        ),
        plan: plan,
        health: health,
        isAutoMode: true,
      );
      expect(f1, isA<ResetSurfaceRendererAction>());
      expect(health.isHostCooling('upos-sz-mirrorali.bilivideo.com'), isFalse);
    });

    test('35-video sequential endurance simulation (mixed CDNs, 403/404/503, expired URLs, network switches)', () {
      var now = DateTime(2026, 12, 23, 12, 0, 0);
      final health = CdnHealthManager(clock: () => now)
        ..onNetworkChanged('wifi');

      var totalPlayed = 0;
      var recoveredCount = 0;

      // Simulate faulty ali host for videos 0..14, then network switch to mobile at video 15
      for (var i = 0; i < 35; i++) {
        if (i == 15) {
          health.onNetworkChanged('mobile');
        }
        now = now.add(const Duration(seconds: 10));
        final videoKey = 'BV_UP_${i % 10}:$i';
        health.beginVideoSession(videoKey);

        final plan = CdnCandidatePoolBuilder.buildPlan(
          rawVideoUrls: [
            'https://xy$i.mcdn.bilivideo.cn:4480/upgcxcode/v/$i.m4s?deadline=1999999999',
            'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/v/$i.m4s?deadline=1999999999',
            'https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v/$i.m4s?deadline=1999999999',
          ],
          rawAudioUrls: [
            'https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/a/$i.m4s?deadline=1999999999',
            'https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/a/$i.m4s?deadline=1999999999',
          ],
          preference: CDNService.auto,
          videoKey: videoKey,
          healthManager: health,
        );

        final session = PlaybackRecoverySession(
          generation: i + 1,
          videoKey: videoKey,
        );
        var activeVideo = plan.primary.videoUrl;
        var activeAudio = plan.primary.audioUrl;
        session.markAttempted(activeVideo, activeAudio);

        var played = false;
        for (var attempt = 0; attempt < 6; attempt++) {
          final vHost = CdnUrlClassifier.extractHost(activeVideo);
          // Inject real-world failure on ali during first 15 videos
          final aliBroken = i < 15 && vHost == 'upos-sz-mirrorali.bilivideo.com';
          if (!aliBroken) {
            health.recordPlaybackReady(activeVideo);
            if (activeAudio != null) health.recordPlaybackReady(activeAudio);
            session.markHealthyPlayback();
            played = true;
            break;
          }

          health.recordFailure(
            url: activeVideo,
            kind: i.isEven ? CdnFailureKind.http403 : CdnFailureKind.http5xx,
            videoKey: videoKey,
            httpStatus: i.isEven ? 403 : 503,
          );
          final act = session.decide(
            error: ClassifiedPlaybackError(
              category: PlaybackErrorCategory.httpStatusError,
              track: PlaybackTrackKind.both,
              httpStatusCode: i.isEven ? 403 : 503,
              failingUrl: activeVideo,
              failingHost: vHost,
              rawMessage: 'injected host failure',
            ),
            plan: plan,
            health: health,
            isAutoMode: true,
          );
          if (act is SwitchPairedCdnAction) {
            activeVideo = act.candidate.videoUrl;
            activeAudio = act.candidate.audioUrl;
            session.markAttempted(activeVideo, activeAudio);
            recoveredCount++;
          } else {
            break;
          }
        }
        expect(played, isTrue, reason: 'Video #$i should succeed');
        totalPlayed++;
      }

      expect(totalPlayed, 35);
      // After learning ali is broken on Wi-Fi, subsequent Wi-Fi videos should
      // immediately pick healthy cos WITHOUT needing fallback!
      expect(recoveredCount, lessThanOrEqualTo(3));
    });
  });
}
