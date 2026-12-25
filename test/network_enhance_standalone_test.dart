import 'dart:io';

import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/services/network_enhance/cdn_candidate_pool.dart';
import 'package:PiliPlus/services/network_enhance/cdn_health_manager.dart';
import 'package:PiliPlus/services/network_enhance/cdn_node_catalog.dart';
import 'package:PiliPlus/services/network_enhance/cdn_url_classifier.dart';
import 'package:PiliPlus/services/network_enhance/playback_error_classifier.dart';
import 'package:PiliPlus/services/network_enhance/smart_cdn_prober.dart';

int _passed = 0;
int _failed = 0;

Future<void> runCase(String name, Future<void> Function() body) async {
  try {
    await body();
    _passed++;
    stdout.writeln('[PASS] $name');
  } catch (e, st) {
    _failed++;
    stderr.writeln('[FAIL] $name -> $e\n$st');
  }
}

void expectEq(Object? actual, Object? expected, [String? msg]) {
  if (actual != expected) {
    throw StateError(
      '${msg ?? "expectEq failed"}: actual=$actual expected=$expected',
    );
  }
}

void expectTrue(bool cond, [String? msg]) {
  if (!cond) throw StateError(msg ?? 'expectTrue failed');
}

void expectFalse(bool cond, [String? msg]) {
  if (cond) throw StateError(msg ?? 'expectFalse failed');
}

Future<void> main() async {
  // 1. CdnUrlClassifier tests
  await runCase('1.1 Risky URL detection (PCDN/MCDN/non-443 port/IPv4/os=mcdn)', () async {
    expectTrue(
      CdnUrlClassifier.isRiskyUrl(
        'https://xy123x45x67x89xy.mcdn.bilivideo.cn:4480/upgcxcode/1/2/3.m4s?os=mcdn',
      ),
    );
    expectTrue(
      CdnUrlClassifier.isRiskyUrl('https://112.13.45.67:8082/v1/resource/1.m4s'),
    );
    expectTrue(
      CdnUrlClassifier.isRiskyUrl(
        'https://cn-gd-cm.szbdyd.com/upgcxcode/1.m4s?xy_usource=upos-sz-mirrorcos.bilivideo.com',
      ),
    );
    expectTrue(
      CdnUrlClassifier.isCleanRegularCdnUrl(
        'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/1/2/3.m4s?e=1999999999&os=upos',
      ),
    );
  });

  await runCase('1.2 rewriteHost strips :4480 port & preserves raw query/signatures byte-for-byte', () async {
    const mcdnUrl =
        'http://xy123.mcdn.bilivideo.cn:4480/upgcxcode/01/02/30080.m4s'
        '?e=1999999999&uipk=5&nbs=1&deadline=1999999999&gen=playurlv2'
        '&os=mcdn&oi=123456&trid=abcd&sign=abc%2Bdef%2F123%3D#frag';
    final rewritten = CdnUrlClassifier.rewriteHost(
      mcdnUrl,
      'upos-sz-mirrorcos.bilivideo.com',
    );
    expectTrue(rewritten != null);
    expectTrue(rewritten!.startsWith('https://upos-sz-mirrorcos.bilivideo.com/'));
    expectFalse(rewritten.contains(':4480'));
    expectTrue(
      rewritten.endsWith(
        '/upgcxcode/01/02/30080.m4s?e=1999999999&uipk=5&nbs=1'
        '&deadline=1999999999&gen=playurlv2&os=mcdn&oi=123456'
        '&trid=abcd&sign=abc%2Bdef%2F123%3D#frag',
      ),
    );
  });

  await runCase('1.3 Akamai signature guard (never rewrites from or to Akamai)', () async {
    const akamaiUrl =
        'https://upos-hz-mirrorakam.akamaized.net/upgcxcode/1.m4s?hdnts=exp=1999999999~hmac=deadbeef';
    const normalUrl =
        'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/1.m4s?e=1999999999';
    expectEq(
      CdnUrlClassifier.rewriteHost(akamaiUrl, 'upos-sz-mirrorali.bilivideo.com'),
      null,
    );
    expectEq(
      CdnUrlClassifier.rewriteHost(normalUrl, 'upos-hz-mirrorakam.akamaized.net'),
      null,
    );
  });

  await runCase('1.4 szbdyd xy_usource extraction, region inference & deadline expiry', () async {
    const szbdyd =
        'https://node1.szbdyd.com/upgcxcode/1.m4s?xy_usource=upos-sz-mirrorhw.bilivideo.com&deadline=1700000100';
    expectEq(
      CdnUrlClassifier.extractSzbdydUpstreamHost(szbdyd),
      'upos-sz-mirrorhw.bilivideo.com',
    );
    expectEq(
      CdnUrlClassifier.inferRegionFromUrls([
        'https://upos-sz-mirroraliov.bilivideo.com/upgcxcode/1.m4s',
      ]),
      CdnRegion.overseas,
    );
    expectTrue(
      CdnUrlClassifier.isUrlExpired(
        szbdyd,
        now: DateTime.fromMillisecondsSinceEpoch(1700000080 * 1000),
      ),
    );
    expectFalse(
      CdnUrlClassifier.isUrlExpired(
        szbdyd,
        now: DateTime.fromMillisecondsSinceEpoch(1700000000 * 1000),
      ),
    );
  });

  // 2. CdnHealthManager tests
  await runCase('2.1 Bounded quarantine TTL (30s->120s->300s), never permanent, excludes 412/429', () async {
    var now = DateTime(2026, 12, 23, 12, 0, 0);
    final health = CdnHealthManager(clock: () => now);
    const url = 'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/1.m4s?e=1';

    health.recordFailure(
      url: url,
      kind: CdnFailureKind.http412Or429,
      httpStatus: 412,
      videoKey: 'BV1:1',
    );
    expectFalse(health.isHostCooling('upos-sz-mirrorali.bilivideo.com'));
    expectFalse(health.sessionBanList.isUrlBanned(url));

    health.recordFailure(
      url: url,
      kind: CdnFailureKind.connectionError,
      videoKey: 'BV1:1',
    );
    expectTrue(health.isHostCooling('upos-sz-mirrorali.bilivideo.com'));
    now = now.add(const Duration(seconds: 31));
    expectFalse(health.isHostCooling('upos-sz-mirrorali.bilivideo.com'));

    health.recordFailure(
      url: url,
      kind: CdnFailureKind.http5xx,
      httpStatus: 503,
      videoKey: 'BV1:1',
    );
    expectEq(health.remainingCooldownMs('upos-sz-mirrorali.bilivideo.com'), 120000);
    health.recordFailure(
      url: url,
      kind: CdnFailureKind.timeout,
      videoKey: 'BV1:1',
    );
    expectEq(health.remainingCooldownMs('upos-sz-mirrorali.bilivideo.com'), 300000);
  });

  await runCase('2.2 Network switch (Wi-Fi <-> Mobile) resets volatile quarantine & increments generation', () async {
    final health = CdnHealthManager()..onNetworkChanged('wifi');
    const url = 'https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1.m4s?e=1';
    health.recordFailure(
      url: url,
      kind: CdnFailureKind.connectionError,
      videoKey: 'BV1:1',
    );
    expectTrue(health.isUrlQuarantined(url, videoKey: 'BV1:1'));

    final genBefore = health.networkGeneration;
    health.onNetworkChanged('mobile');
    expectEq(health.networkGeneration, genBefore + 1);
    expectFalse(health.isUrlQuarantined(url, videoKey: 'BV1:1'));
  });

  await runCase('2.3 Composite score prioritizes actual playback success & throughput over raw low latency', () async {
    var now = DateTime(2026, 12, 23, 12, 0, 0);
    final health = CdnHealthManager(clock: () => now);
    const fastReliable = 'upos-sz-mirrorcos.bilivideo.com';
    const flakyLowLatency = 'upos-sz-mirrorali.bilivideo.com';

    health
      ..recordProbeSuccess(host: fastReliable, ttfbMs: 80, throughputKbps: 25000)
      ..recordPlaybackReady('https://$fastReliable/upgcxcode/1.m4s')
      ..recordPlaybackReady('https://$fastReliable/upgcxcode/2.m4s')
      ..recordProbeSuccess(host: flakyLowLatency, ttfbMs: 15, throughputKbps: 5000)
      ..recordFailure(
        url: 'https://$flakyLowLatency/upgcxcode/1.m4s',
        kind: CdnFailureKind.http403,
        httpStatus: 403,
      );

    expectTrue(health.scoreHost(fastReliable) > health.scoreHost(flakyLowLatency));

    // Half-life decay after 60m (2 periods)
    now = now.add(const Duration(minutes: 60));
    expectEq(health.statsForHost(fastReliable)!.readyCount, 0);
  });

  // 3. CdnCandidatePoolBuilder tests
  await runCase('3.1 Candidate pool prioritizes clean CDN, preserves all originals, aligns video & audio', () async {
    final health = CdnHealthManager();
    const mcdnV = 'https://xy1.mcdn.bilivideo.cn:4480/upgcxcode/v/1.m4s?deadline=1999999999&sign=v1';
    const cleanV = 'https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v/1.m4s?deadline=1999999999&sign=v1';
    const mcdnA = 'https://xy2.mcdn.bilivideo.cn:4483/upgcxcode/a/1.m4s?deadline=1999999999&sign=a1';
    const cleanA = 'https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/a/1.m4s?deadline=1999999999&sign=a1';

    final plan = CdnCandidatePoolBuilder.buildPlan(
      rawVideoUrls: [mcdnV, cleanV],
      rawAudioUrls: [mcdnA, cleanA],
      preference: CDNService.auto,
      disableAudioCdn: false,
      videoKey: 'BV100:1',
      healthManager: health,
    );

    expectEq(plan.primary.videoUrl, cleanV);
    expectEq(
      CdnUrlClassifier.extractHost(plan.primary.audioUrl),
      'upos-sz-mirrorcos.bilivideo.com',
    );
    expectTrue(plan.videoTrackCandidates.contains(mcdnV));
    expectTrue(plan.videoTrackCandidates.contains(cleanV));
    expectTrue(plan.audioTrackCandidates.contains(mcdnA));
    expectTrue(plan.audioTrackCandidates.contains(cleanA));
    for (final u in plan.videoTrackCandidates) {
      if (u != mcdnV) expectFalse(u.contains(':4480'));
    }
  });

  await runCase('3.2 Respects disableAudioCdn without forcing ali host', () async {
    final health = CdnHealthManager();
    const v1 = 'https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/v/1.m4s?sign=v1';
    const a1 = 'https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/a/1.m4s?sign=a1';

    final plan = CdnCandidatePoolBuilder.buildPlan(
      rawVideoUrls: [v1],
      rawAudioUrls: [a1],
      preference: CDNService.ali,
      disableAudioCdn: true,
      videoKey: 'BV101:1',
      healthManager: health,
    );
    expectEq(
      CdnUrlClassifier.extractHost(plan.primary.videoUrl),
      'upos-sz-mirrorali.bilivideo.com',
    );
    expectEq(plan.primary.audioUrl, a1);
  });

  // 4. Real local HTTP server Range probing & 2-way fallback race
  await runCase('4.1 Real HTTP Range 64KB probing & 403/404/412/503 + fallback race', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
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

    try {
      final health = CdnHealthManager();
      final prober = SmartCdnProber(healthManager: health);
      final base = 'http://127.0.0.1:${server.port}';

      final okRes = await prober.probeUrl('$base/fast-ok');
      expectTrue(okRes.success);
      expectEq(okRes.httpStatus, 206);
      expectEq(okRes.bytesRead, 65536);
      expectTrue(okRes.throughputKbps > 0);

      final r403 = await prober.probeUrl('$base/err-403');
      expectFalse(r403.success);
      expectEq(r403.failureKind, CdnFailureKind.http403);

      final r412 = await prober.probeUrl('$base/err-412');
      expectFalse(r412.success);
      expectEq(r412.failureKind, CdnFailureKind.http412Or429);

      final r503 = await prober.probeUrl('$base/err-503');
      expectFalse(r503.success);
      expectEq(r503.failureKind, CdnFailureKind.http5xx);

      final winnerErr = await prober.raceFallbackCandidates([
        '$base/err-503',
        '$base/fast-ok',
      ]);
      expectEq(winnerErr?.url, '$base/fast-ok');

      final winnerFast = await prober.raceFallbackCandidates([
        '$base/slow-ok',
        '$base/fast-ok',
      ]);
      expectEq(winnerFast?.url, '$base/fast-ok');
    } finally {
      await server.close(force: true);
    }
  });

  // 5. Strict A-F Classification & Recovery State Machine
  await runCase('5.1 Strict A-F failure classification', () async {
    final now = DateTime.fromMillisecondsSinceEpoch(1700000200 * 1000);
    const vUrl = 'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/v.m4s?deadline=1700005000';
    const aUrlDiff = 'https://upos-sz-mirrorhw.bilivideo.com/upgcxcode/a.m4s?deadline=1700005000';
    const expiredUrl = 'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/v.m4s?deadline=1700000100';

    expectEq(
      PlaybackErrorClassifier.classifyMpvEvent(
        prefix: 'ffmpeg',
        message: 'End of file',
        activeVideoUrl: vUrl,
        activeAudioUrl: vUrl,
        now: now,
      ),
      null,
      'Normal ffmpeg EOF must not trigger CDN recovery',
    );
    expectEq(
      PlaybackErrorClassifier.classifyMpvEvent(
        message: 'Failed to open edl://!no_chapters;%70%$vUrl',
        activeVideoUrl: vUrl,
        activeAudioUrl: vUrl,
        now: now,
      )?.category,
      PlaybackErrorCategory.cdnConnectionFailure,
    );
    expectEq(
      PlaybackErrorClassifier.classifyMpvEvent(
        prefix: 'ffmpeg/http',
        message: 'HTTP error 403 Forbidden',
        activeVideoUrl: vUrl,
        activeAudioUrl: vUrl,
        now: now,
      )?.category,
      PlaybackErrorCategory.httpStatusError,
    );
    expectEq(
      PlaybackErrorClassifier.classifyMpvEvent(
        prefix: 'ffmpeg/http',
        message: 'HTTP error 403 Forbidden',
        activeVideoUrl: expiredUrl,
        activeAudioUrl: expiredUrl,
        now: now,
      )?.category,
      PlaybackErrorCategory.playUrlExpired,
    );
    expectEq(
      PlaybackErrorClassifier.classifyMpvEvent(
        message: 'Could not open codec av1 (mediacodec)',
        activeVideoUrl: vUrl,
        activeAudioUrl: aUrlDiff,
        now: now,
      )?.category,
      PlaybackErrorCategory.decodeFailure,
    );
    final errE = PlaybackErrorClassifier.classifyMpvEvent(
      prefix: 'ffmpeg/http',
      message: 'HTTP error 404 Not Found $aUrlDiff',
      activeVideoUrl: vUrl,
      activeAudioUrl: aUrlDiff,
      now: now,
    );
    expectEq(errE?.category, PlaybackErrorCategory.trackCdnMismatch);
    expectEq(errE?.track, PlaybackTrackKind.audio);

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
    expectEq(errF.category, PlaybackErrorCategory.surfaceRenderFailure);
  });

  await runCase('5.2 Bounded recovery ladder: single-track -> paired CDN -> 403 PlayURL refresh(max 1) -> GiveUp', () async {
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

    final session = PlaybackRecoverySession(generation: 1, videoKey: 'BV_LADDER:1')
      ..markAttempted(plan.primary.videoUrl, plan.primary.audioUrl);

    final a1 = session.decide(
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
    expectTrue(a1 is SwitchSingleTrackAction && a1.track == PlaybackTrackKind.audio);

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
    expectTrue(sawRefresh, 'expected PlayURL refresh on 403');
    expectTrue(sawGiveUp, 'expected bounded termination');
    expectEq(session.playUrlRefreshes, 1);
  });

  await runCase('5.3 Decode(D) & Surface(F) never blame CDN; fall back cleanly', () async {
    final health = CdnHealthManager();
    final plan = CdnCandidatePoolBuilder.buildPlan(
      rawVideoUrls: const ['https://upos-sz-mirrorali.bilivideo.com/upgcxcode/v.m4s?deadline=1999999999'],
      preference: CDNService.auto,
      videoKey: 'BV_DF:1',
      healthManager: health,
    );

    final sD = PlaybackRecoverySession(generation: 1, videoKey: 'BV_DF:1');
    final d1 = sD.decide(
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
    expectTrue(d1 is FallbackDecodeAction && d1.useSoftwareDecode);
    final d2 = sD.decide(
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
    expectTrue(d2 is FallbackDecodeAction && d2.switchToAvc);
    expectFalse(health.isHostCooling('upos-sz-mirrorali.bilivideo.com'));

    final sF = PlaybackRecoverySession(generation: 2, videoKey: 'BV_DF:2');
    final f1 = sF.decide(
      error: const ClassifiedPlaybackError(
        category: PlaybackErrorCategory.surfaceRenderFailure,
        track: PlaybackTrackKind.video,
        rawMessage: 'watchdog: width=0',
      ),
      plan: plan,
      health: health,
      isAutoMode: true,
    );
    expectTrue(f1 is ResetSurfaceRendererAction);
    expectFalse(health.isHostCooling('upos-sz-mirrorali.bilivideo.com'));
  });

  await runCase('5.4 35-video sequential endurance simulation (different UPs, 403/503, network switch)', () async {
    var now = DateTime(2026, 12, 23, 12, 0, 0);
    final health = CdnHealthManager(clock: () => now)..onNetworkChanged('wifi');
    var totalPlayed = 0;
    var recoveredCount = 0;

    for (var i = 0; i < 35; i++) {
      if (i == 15) health.onNetworkChanged('mobile');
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

      final session = PlaybackRecoverySession(generation: i + 1, videoKey: videoKey);
      var activeVideo = plan.primary.videoUrl;
      var activeAudio = plan.primary.audioUrl;
      session.markAttempted(activeVideo, activeAudio);

      var played = false;
      for (var attempt = 0; attempt < 6; attempt++) {
        final vHost = CdnUrlClassifier.extractHost(activeVideo);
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
      expectTrue(played, 'Video #$i failed');
      totalPlayed++;
    }

    expectEq(totalPlayed, 35);
    expectTrue(
      recoveredCount <= 3,
      'Expected Auto mode to remember broken ali and avoid retries, got $recoveredCount',
    );
  });

  stdout.writeln('\n=== SUMMARY: $_passed passed, $_failed failed ===');
  if (_failed > 0) exit(1);
}
