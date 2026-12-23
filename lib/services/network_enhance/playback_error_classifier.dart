import 'package:PiliPlus/services/network_enhance/cdn_candidate_pool.dart';
import 'package:PiliPlus/services/network_enhance/cdn_health_manager.dart';
import 'package:PiliPlus/services/network_enhance/cdn_url_classifier.dart';

/// Strict A–F failure classification matching project specification:
/// A. CDN connection failure
/// B. HTTP 403 / 404 / 412 / 5xx
/// C. PlayURL / auth parameter expired
/// D. Stream downloadable but decoding failed
/// E. Audio/video tracks on different CDNs causing single-track failure
/// F. Player Surface / video rendering output anomaly
enum PlaybackErrorCategory {
  cdnConnectionFailure, // A
  httpStatusError, // B
  playUrlExpired, // C
  decodeFailure, // D
  trackCdnMismatch, // E
  surfaceRenderFailure, // F
  unknown,
}

enum PlaybackTrackKind {
  video,
  audio,
  both,
  unknown,
}

class ClassifiedPlaybackError {
  final PlaybackErrorCategory category;
  final PlaybackTrackKind track;
  final int? httpStatusCode;
  final String? failingUrl;
  final String? failingHost;
  final String rawMessage;
  final bool isRateLimited;

  const ClassifiedPlaybackError({
    required this.category,
    this.track = PlaybackTrackKind.unknown,
    this.httpStatusCode,
    this.failingUrl,
    this.failingHost,
    required this.rawMessage,
    this.isRateLimited = false,
  });

  CdnFailureKind toCdnFailureKind() {
    if (httpStatusCode == 403) return CdnFailureKind.http403;
    if (httpStatusCode == 404) return CdnFailureKind.http404;
    if (httpStatusCode == 412 || httpStatusCode == 429) {
      return CdnFailureKind.http412Or429;
    }
    if (httpStatusCode != null && httpStatusCode! >= 500) {
      return CdnFailureKind.http5xx;
    }
    if (rawMessage.toLowerCase().contains('timed out') ||
        rawMessage.toLowerCase().contains('timeout')) {
      return CdnFailureKind.timeout;
    }
    return CdnFailureKind.connectionError;
  }

  String get shortLabel => switch (category) {
    PlaybackErrorCategory.cdnConnectionFailure => 'CDN连接失败(A)',
    PlaybackErrorCategory.httpStatusError =>
      'HTTP ${httpStatusCode ?? "异常"}(B)',
    PlaybackErrorCategory.playUrlExpired => '播放地址已过期(C)',
    PlaybackErrorCategory.decodeFailure => '视频/音频解码失败(D)',
    PlaybackErrorCategory.trackCdnMismatch => '音视频单轨CDN异常(E)',
    PlaybackErrorCategory.surfaceRenderFailure => '画面渲染/Surface异常(F)',
    PlaybackErrorCategory.unknown => '播放器异常',
  };
}

/// Parses `libmpv` `stream.log` and `stream.error` messages together with active
/// playback state to classify failures into exact A–F categories.
abstract final class PlaybackErrorClassifier {
  static final RegExp _httpStatusRegex = RegExp(
    r'HTTP error\s+(\d{3})|status\s*code[:=\s]+(\d{3})|\b(403|404|412|429|500|502|503|504)\b',
    caseSensitive: false,
  );

  static final RegExp _urlInLogRegex = RegExp(r'https?://[^\s"<>]+');

  static ClassifiedPlaybackError? classifyMpvEvent({
    required String message,
    String? prefix,
    String? activeVideoUrl,
    String? activeAudioUrl,
    bool isAudioOnly = false,
    DateTime? now,
  }) {
    final trimmed = message.trim();
    if (trimmed.isEmpty) return null;
    final lower = trimmed.toLowerCase();
    final lowerPrefix = (prefix ?? '').toLowerCase();

    // 1. Decode errors (Category D) — MUST NOT be misclassified as CDN!
    if (_isDecodeError(lower, lowerPrefix)) {
      final isAudioDecode =
          lowerPrefix.contains('ad') ||
          lowerPrefix.contains('ao') ||
          lower.contains('audio') ||
          lower.contains('audiotrack') ||
          lower.contains('opensles') ||
          lower.contains('aaudio') ||
          lower.contains('flac') ||
          lower.contains('eac3');
      return ClassifiedPlaybackError(
        category: PlaybackErrorCategory.decodeFailure,
        track: isAudioDecode
            ? PlaybackTrackKind.audio
            : PlaybackTrackKind.video,
        rawMessage: trimmed,
      );
    }

    // 2. Surface / VO rendering errors (Category F)
    if (_isSurfaceRenderError(lower, lowerPrefix)) {
      return ClassifiedPlaybackError(
        category: PlaybackErrorCategory.surfaceRenderFailure,
        track: PlaybackTrackKind.video,
        rawMessage: trimmed,
      );
    }

    // Extract any URL mentioned in the log line to determine failing track.
    final extractedUrl = _urlInLogRegex.firstMatch(trimmed)?.group(0);
    final track = _detectTrack(
      extractedUrl: extractedUrl,
      message: trimmed,
      activeVideoUrl: activeVideoUrl,
      activeAudioUrl: activeAudioUrl,
      isAudioOnly: isAudioOnly,
    );

    final failingUrl = _resolveFailingUrl(
      extractedUrl: extractedUrl,
      track: track,
      activeVideoUrl: activeVideoUrl,
      activeAudioUrl: activeAudioUrl,
    );
    final failingHost = CdnUrlClassifier.extractHost(failingUrl);

    final videoHost = CdnUrlClassifier.extractHost(activeVideoUrl);
    final audioHost = CdnUrlClassifier.extractHost(activeAudioUrl);
    final hasDistinctTrackCdns =
        videoHost != null &&
        audioHost != null &&
        audioHost.isNotEmpty &&
        videoHost != audioHost;

    // 3. HTTP status errors (Category B / C / E)
    final httpMatch = _httpStatusRegex.firstMatch(trimmed);
    if (httpMatch != null &&
        (lowerPrefix.contains('ffmpeg') ||
            lowerPrefix.contains('http') ||
            lower.contains('http error') ||
            lower.contains('forbidden') ||
            lower.contains('not found') ||
            lower.contains('precondition failed') ||
            lower.contains('bad gateway') ||
            lower.contains('service unavailable'))) {
      final codeStr =
          httpMatch.group(1) ?? httpMatch.group(2) ?? httpMatch.group(3);
      final status = int.tryParse(codeStr ?? '');
      if (status != null) {
        // 403 on an expired deadline -> Category C (playUrlExpired)
        if (status == 403 &&
            (CdnUrlClassifier.isUrlExpired(failingUrl, now: now) ||
                CdnUrlClassifier.isUrlExpired(activeVideoUrl, now: now) ||
                CdnUrlClassifier.isUrlExpired(activeAudioUrl, now: now))) {
          return ClassifiedPlaybackError(
            category: PlaybackErrorCategory.playUrlExpired,
            track: track,
            httpStatusCode: status,
            failingUrl: failingUrl,
            failingHost: failingHost,
            rawMessage: trimmed,
          );
        }

        // Single-track failure when video and audio use distinct CDNs -> Category E
        if (hasDistinctTrackCdns &&
            (track == PlaybackTrackKind.video ||
                track == PlaybackTrackKind.audio) &&
            status != 412 &&
            status != 429) {
          return ClassifiedPlaybackError(
            category: PlaybackErrorCategory.trackCdnMismatch,
            track: track,
            httpStatusCode: status,
            failingUrl: failingUrl,
            failingHost: failingHost,
            rawMessage: trimmed,
          );
        }

        return ClassifiedPlaybackError(
          category: PlaybackErrorCategory.httpStatusError,
          track: track,
          httpStatusCode: status,
          failingUrl: failingUrl,
          failingHost: failingHost,
          rawMessage: trimmed,
          isRateLimited: status == 412 || status == 429,
        );
      }
    }

    // 4. CDN connection / open / TLS / DNS / timeout errors (Category A / C / E)
    if (_isNetworkOpenOrIoError(lower, lowerPrefix)) {
      if (CdnUrlClassifier.isUrlExpired(failingUrl, now: now) ||
          CdnUrlClassifier.isUrlExpired(activeVideoUrl, now: now)) {
        return ClassifiedPlaybackError(
          category: PlaybackErrorCategory.playUrlExpired,
          track: track,
          failingUrl: failingUrl,
          failingHost: failingHost,
          rawMessage: trimmed,
        );
      }
      if (hasDistinctTrackCdns &&
          (track == PlaybackTrackKind.video ||
              track == PlaybackTrackKind.audio)) {
        return ClassifiedPlaybackError(
          category: PlaybackErrorCategory.trackCdnMismatch,
          track: track,
          failingUrl: failingUrl,
          failingHost: failingHost,
          rawMessage: trimmed,
        );
      }
      return ClassifiedPlaybackError(
        category: PlaybackErrorCategory.cdnConnectionFailure,
        track: track,
        failingUrl: failingUrl,
        failingHost: failingHost,
        rawMessage: trimmed,
      );
    }

    return null;
  }

  /// Classifies watchdog-detected black-screen / stall anomalies.
  static ClassifiedPlaybackError classifyWatchdogAnomaly({
    required bool isPlaying,
    required bool isBuffering,
    required int videoWidth,
    required int videoHeight,
    required int positionMs,
    required int bufferedSec,
    required bool hasSurfaceRect,
    required bool isAudioOnly,
    String? activeVideoUrl,
    String? activeAudioUrl,
    DateTime? now,
  }) {
    // If stream is actively playing and advancing (audio/demuxer working),
    // but video dimensions or Surface rect are still missing -> Category F
    // (or Category E if video track failed inside edl:// while audio plays!).
    if (!isAudioOnly &&
        (videoWidth <= 0 || videoHeight <= 0 || !hasSurfaceRect) &&
        (positionMs > 1200 || (isPlaying && !isBuffering && bufferedSec > 0))) {
      final vHost = CdnUrlClassifier.extractHost(activeVideoUrl);
      final aHost = CdnUrlClassifier.extractHost(activeAudioUrl);
      if (videoWidth <= 0 &&
          videoHeight <= 0 &&
          vHost != null &&
          aHost != null &&
          vHost != aHost) {
        return ClassifiedPlaybackError(
          category: PlaybackErrorCategory.trackCdnMismatch,
          track: PlaybackTrackKind.video,
          failingUrl: activeVideoUrl,
          failingHost: vHost,
          rawMessage: 'watchdog: audio advancing without video dimensions',
        );
      }
      return ClassifiedPlaybackError(
        category: PlaybackErrorCategory.surfaceRenderFailure,
        track: PlaybackTrackKind.video,
        failingUrl: activeVideoUrl,
        failingHost: vHost,
        rawMessage:
            'watchdog: playback advancing with width=$videoWidth height=$videoHeight rect=$hasSurfaceRect',
      );
    }

    if (CdnUrlClassifier.isUrlExpired(activeVideoUrl, now: now) ||
        CdnUrlClassifier.isUrlExpired(activeAudioUrl, now: now)) {
      return ClassifiedPlaybackError(
        category: PlaybackErrorCategory.playUrlExpired,
        track: PlaybackTrackKind.both,
        failingUrl: activeVideoUrl,
        failingHost: CdnUrlClassifier.extractHost(activeVideoUrl),
        rawMessage: 'watchdog: stalled on expired playurl',
      );
    }

    return ClassifiedPlaybackError(
      category: PlaybackErrorCategory.cdnConnectionFailure,
      track: PlaybackTrackKind.both,
      failingUrl: activeVideoUrl,
      failingHost: CdnUrlClassifier.extractHost(activeVideoUrl),
      rawMessage: 'watchdog: startup/buffering timeout',
    );
  }

  static bool _isDecodeError(String lower, String lowerPrefix) {
    return lower.contains('could not open codec') ||
        lower.contains('failed to initialize decoder') ||
        lower.contains('mediacodec') &&
            (lower.contains('error') ||
                lower.contains('failed') ||
                lower.contains('fallback')) ||
        lower.contains('error while decoding') ||
        lower.contains('unsupported codec') ||
        lower.contains('hwdec') && lower.contains('failed') ||
        lowerPrefix == 'vd' && lower.contains('failed') ||
        lowerPrefix == 'ad' && lower.contains('failed') ||
        lower.contains('audiotrack') && lower.contains('failed');
  }

  static bool _isSurfaceRenderError(String lower, String lowerPrefix) {
    return (lowerPrefix.startsWith('vo') &&
            (lower.contains('error') || lower.contains('failed'))) ||
        lower.contains('egl') && lower.contains('failed') ||
        lower.contains('surface') &&
            (lower.contains('detach') ||
                lower.contains('lost') ||
                lower.contains('failed') ||
                lower.contains('timed out')) ||
        lower.contains('anativewindow');
  }

  static bool _isNetworkOpenOrIoError(String lower, String lowerPrefix) {
    return lower.startsWith('failed to open edl://') ||
        lower.startsWith('failed to open https://') ||
        lower.startsWith('failed to open http://') ||
        lower.startsWith('can not open external file') ||
        lower.startsWith('cannot open ') ||
        lower.contains('tcp: ffurl_read returned') ||
        lower.contains('connection refused') ||
        lower.contains('connection timed out') ||
        lower.contains('connection reset by peer') ||
        lower.contains('broken pipe') ||
        lower.contains('name or service not known') ||
        lower.contains('temporary failure in name resolution') ||
        lower.contains('nodename nor servname') ||
        lower.contains('no route to host') ||
        lower.contains('network is unreachable') ||
        lower.contains('tls:') &&
            (lower.contains('error') ||
                lower.contains('failed') ||
                lower.contains('handshake')) ||
        (lowerPrefix.contains('ffmpeg') &&
            (lower.contains('i/o error') ||
                lower.contains('input/output error') ||
                lower.contains('end of file') ||
                lower.contains('server returned 4') ||
                lower.contains('server returned 5')));
  }

  static PlaybackTrackKind _detectTrack({
    required String? extractedUrl,
    required String message,
    required String? activeVideoUrl,
    required String? activeAudioUrl,
    required bool isAudioOnly,
  }) {
    if (isAudioOnly) return PlaybackTrackKind.audio;
    if (extractedUrl != null) {
      if (activeAudioUrl != null &&
          activeAudioUrl.isNotEmpty &&
          (extractedUrl == activeAudioUrl ||
              activeAudioUrl.startsWith(extractedUrl) ||
              extractedUrl.startsWith(activeAudioUrl))) {
        return PlaybackTrackKind.audio;
      }
      if (activeVideoUrl != null &&
          activeVideoUrl.isNotEmpty &&
          (extractedUrl == activeVideoUrl ||
              activeVideoUrl.startsWith(extractedUrl) ||
              extractedUrl.startsWith(activeVideoUrl))) {
        return PlaybackTrackKind.video;
      }
      // Match by host if tracks are on different hosts
      final h = CdnUrlClassifier.extractHost(extractedUrl);
      final vh = CdnUrlClassifier.extractHost(activeVideoUrl);
      final ah = CdnUrlClassifier.extractHost(activeAudioUrl);
      if (h != null && vh != ah) {
        if (h == ah) return PlaybackTrackKind.audio;
        if (h == vh) return PlaybackTrackKind.video;
      }
    }
    if (message.contains('edl://')) {
      return PlaybackTrackKind.both;
    }
    return PlaybackTrackKind.unknown;
  }

  static String? _resolveFailingUrl({
    required String? extractedUrl,
    required PlaybackTrackKind track,
    required String? activeVideoUrl,
    required String? activeAudioUrl,
  }) {
    if (track == PlaybackTrackKind.audio &&
        activeAudioUrl != null &&
        activeAudioUrl.isNotEmpty) {
      return activeAudioUrl;
    }
    if (track == PlaybackTrackKind.video &&
        activeVideoUrl != null &&
        activeVideoUrl.isNotEmpty) {
      return activeVideoUrl;
    }
    if (extractedUrl != null && !extractedUrl.startsWith('edl://')) {
      return extractedUrl;
    }
    return activeVideoUrl ?? activeAudioUrl;
  }
}

sealed class RecoveryAction {
  final String reason;
  const RecoveryAction(this.reason);
}

class SwitchSingleTrackAction extends RecoveryAction {
  final PlaybackTrackKind track;
  final String nextUrl;
  const SwitchSingleTrackAction({
    required this.track,
    required this.nextUrl,
    required String reason,
  }) : super(reason);
}

class SwitchPairedCdnAction extends RecoveryAction {
  final PlaybackCdnCandidate candidate;
  final bool allowProbeRace;
  const SwitchPairedCdnAction({
    required this.candidate,
    required this.allowProbeRace,
    required String reason,
  }) : super(reason);
}

class RefreshPlayUrlAction extends RecoveryAction {
  const RefreshPlayUrlAction(super.reason);
}

class FallbackDecodeAction extends RecoveryAction {
  final bool useSoftwareDecode;
  final bool switchToAvc;
  final bool switchToStandardAudio;
  const FallbackDecodeAction({
    this.useSoftwareDecode = false,
    this.switchToAvc = false,
    this.switchToStandardAudio = false,
    required String reason,
  }) : super(reason);
}

class ResetSurfaceRendererAction extends RecoveryAction {
  const ResetSurfaceRendererAction(super.reason);
}

class BackoffRetryAction extends RecoveryAction {
  final Duration delay;
  const BackoffRetryAction({
    required this.delay,
    required String reason,
  }) : super(reason);
}

class GiveUpAction extends RecoveryAction {
  final PlaybackErrorCategory category;
  final String userMessage;
  const GiveUpAction({
    required this.category,
    required this.userMessage,
    required String reason,
  }) : super(reason);
}

/// Bounded, deterministic playback recovery state machine per video session.
/// Ported from BiliPai `PlayerErrorRecoveryPolicy` + `VideoPlaybackViewModel`
/// recovery ladder. Strictly prevents infinite retries and isolates CDN vs
/// PlayURL vs Decode vs Surface failures.
class PlaybackRecoverySession {
  static const int maxSingleTrackSwaps = 2;
  static const int maxPairedCdnSwaps = 5;
  static const int maxPlayUrlRefreshes = 1;
  static const int maxDecodeFallbacks = 2;
  static const int maxSurfaceResets = 1;
  static const int maxRateLimitRetries = 2;

  final int generation;
  final String videoKey;

  int singleTrackSwaps = 0;
  int pairedCdnSwaps = 0;
  int playUrlRefreshes = 0;
  int decodeFallbacks = 0;
  int surfaceResets = 0;
  int rateLimitRetries = 0;

  bool softwareDecodeActive = false;
  bool avcFallbackActive = false;
  bool standardAudioFallbackActive = false;
  bool hasReachedHealthyPlayback = false;

  final Set<String> attemptedVideoUrls = {};
  final Set<String> attemptedAudioUrls = {};
  final Set<String> attemptedPairs = {};

  PlaybackRecoverySession({
    required this.generation,
    required this.videoKey,
  });

  void markAttempted(String videoUrl, String? audioUrl) {
    attemptedVideoUrls.add(videoUrl);
    if (audioUrl != null && audioUrl.isNotEmpty) {
      attemptedAudioUrls.add(audioUrl);
    }
    attemptedPairs.add('$videoUrl|${audioUrl ?? ''}');
  }

  /// Called when playback reaches healthy state (`playing && width>0 && height>0`).
  void markHealthyPlayback() {
    hasReachedHealthyPlayback = true;
    rateLimitRetries = 0;
  }

  RecoveryAction decide({
    required ClassifiedPlaybackError error,
    required PlaybackCdnPlan? plan,
    required CdnHealthManager health,
    required bool isAutoMode,
    bool hasNonStandardAudio = false,
    bool canSwitchToAvc = false,
  }) {
    // --- Category D: Decoding failure (NEVER blame CDN!) ---
    if (error.category == PlaybackErrorCategory.decodeFailure) {
      if (error.track == PlaybackTrackKind.audio &&
          hasNonStandardAudio &&
          !standardAudioFallbackActive &&
          decodeFallbacks < maxDecodeFallbacks) {
        decodeFallbacks++;
        standardAudioFallbackActive = true;
        return const FallbackDecodeAction(
          switchToStandardAudio: true,
          reason: '高规格音轨解码失败，自动回退标准音轨',
        );
      }
      if (!softwareDecodeActive && decodeFallbacks < maxDecodeFallbacks) {
        decodeFallbacks++;
        softwareDecodeActive = true;
        return const FallbackDecodeAction(
          useSoftwareDecode: true,
          reason: '硬解初始化失败，自动切换软件解码',
        );
      }
      if (canSwitchToAvc &&
          !avcFallbackActive &&
          decodeFallbacks < maxDecodeFallbacks) {
        decodeFallbacks++;
        avcFallbackActive = true;
        return const FallbackDecodeAction(
          switchToAvc: true,
          reason: '当前编码解码失败，自动切换 AVC 编码',
        );
      }
      return GiveUpAction(
        category: error.category,
        userMessage: '视频解码失败，请尝试切换编码格式或关闭硬解',
        reason: 'decode fallback budget exhausted',
      );
    }

    // --- Category F: Surface / Render anomaly (NEVER blame CDN!) ---
    if (error.category == PlaybackErrorCategory.surfaceRenderFailure) {
      if (surfaceResets < maxSurfaceResets) {
        surfaceResets++;
        return const ResetSurfaceRendererAction('检测到有声无画/渲染异常，正在重置视频渲染器');
      }
      if (!softwareDecodeActive && decodeFallbacks < maxDecodeFallbacks) {
        decodeFallbacks++;
        softwareDecodeActive = true;
        return const FallbackDecodeAction(
          useSoftwareDecode: true,
          reason: '渲染器重置后仍无画面，切换软件解码恢复',
        );
      }
      return GiveUpAction(
        category: error.category,
        userMessage: '视频渲染异常，请尝试关闭硬解或重新打开视频',
        reason: 'surface reset budget exhausted',
      );
    }

    // --- Rate-limit (HTTP 412 / 429): bounded backoff, NO node ban ---
    if (error.isRateLimited) {
      if (rateLimitRetries < maxRateLimitRetries) {
        rateLimitRetries++;
        final delaySec = 1 << rateLimitRetries; // 2s, 4s
        return BackoffRetryAction(
          delay: Duration(seconds: delaySec),
          reason: '触发限流(${error.httpStatusCode})，$delaySec秒后重试',
        );
      }
      if (playUrlRefreshes < maxPlayUrlRefreshes) {
        playUrlRefreshes++;
        return const RefreshPlayUrlAction('限流重试未恢复，重新获取播放地址');
      }
      return GiveUpAction(
        category: error.category,
        userMessage: '请求过于频繁(${error.httpStatusCode})，请稍后重试',
        reason: 'rate-limit retry budget exhausted',
      );
    }

    // --- Category C: PlayURL expired -> immediately refresh PlayURL once ---
    if (error.category == PlaybackErrorCategory.playUrlExpired) {
      if (playUrlRefreshes < maxPlayUrlRefreshes) {
        playUrlRefreshes++;
        return const RefreshPlayUrlAction('播放地址已过期，正在重新获取');
      }
      return GiveUpAction(
        category: error.category,
        userMessage: '播放地址已失效且刷新失败，请点击重试',
        reason: 'playurl refresh budget exhausted',
      );
    }

    // --- Category E / single-track failure: swap ONLY the failed track ---
    // Only use single-track swap when error is genuinely Category E (distinct
    // audio/video CDNs) or explicitly an isolated audio track error. When both
    // tracks share the same failing host, switch them together as a pair!
    if (plan != null &&
        (error.category == PlaybackErrorCategory.trackCdnMismatch ||
            error.track == PlaybackTrackKind.audio) &&
        singleTrackSwaps < maxSingleTrackSwaps) {
      final isAudio = error.track == PlaybackTrackKind.audio;
      final excluded = isAudio ? attemptedAudioUrls : attemptedVideoUrls;
      final nextTrackUrl = plan.nextFallbackTrackUrl(
        isAudio: isAudio,
        excluded: excluded,
        health: health,
      );
      if (nextTrackUrl != null) {
        singleTrackSwaps++;
        return SwitchSingleTrackAction(
          track: isAudio ? PlaybackTrackKind.audio : PlaybackTrackKind.video,
          nextUrl: nextTrackUrl,
          reason: isAudio ? '音频轨CDN异常，自动切换音频备用线路' : '视频轨CDN异常，自动切换视频备用线路',
        );
      }
    }

    // --- Category A / B: Paired CDN candidate fallback ---
    if (plan != null && pairedCdnSwaps < maxPairedCdnSwaps) {
      final nextPair = _pickNextPairedCandidate(plan, health);
      if (nextPair != null) {
        pairedCdnSwaps++;
        final allowRace =
            isAutoMode &&
            plan
                    .probeableFallbackVideoUrls(
                      excluded: attemptedVideoUrls,
                      health: health,
                    )
                    .length >=
                2;
        return SwitchPairedCdnAction(
          candidate: nextPair,
          allowProbeRace: allowRace,
          reason: '${error.shortLabel}，自动切换备用CDN',
        );
      }
    }

    // --- After exhausting CDN candidates (or on HTTP 403): refresh PlayURL once ---
    if (playUrlRefreshes < maxPlayUrlRefreshes) {
      playUrlRefreshes++;
      return RefreshPlayUrlAction(
        error.httpStatusCode == 403
            ? '收到 HTTP 403，正在重新获取播放地址'
            : '当前可用CDN均异常，正在刷新播放地址',
      );
    }

    return GiveUpAction(
      category: error.category,
      userMessage: '播放失败（${error.shortLabel}），请检查网络或手动重试',
      reason: 'all recovery stages exhausted',
    );
  }

  PlaybackCdnCandidate? _pickNextPairedCandidate(
    PlaybackCdnPlan plan,
    CdnHealthManager health,
  ) {
    // Pass 1: clean, non-quarantined, untried video URL
    for (final c in plan.pairedCandidates) {
      final key = '${c.videoUrl}|${c.audioUrl ?? ''}';
      if (attemptedPairs.contains(key)) continue;
      if (CdnUrlClassifier.isCleanRegularCdnUrl(c.videoUrl) &&
          !health.isUrlQuarantined(c.videoUrl, videoKey: videoKey)) {
        return c;
      }
    }
    // Pass 2: any non-quarantined untried pair
    for (final c in plan.pairedCandidates) {
      final key = '${c.videoUrl}|${c.audioUrl ?? ''}';
      if (attemptedPairs.contains(key)) continue;
      if (!health.isUrlQuarantined(c.videoUrl, videoKey: videoKey)) {
        return c;
      }
    }
    // Pass 3: any remaining untried pair (graceful fallback when all cooling)
    for (final c in plan.pairedCandidates) {
      final key = '${c.videoUrl}|${c.audioUrl ?? ''}';
      if (!attemptedPairs.contains(key)) {
        return c;
      }
    }
    return null;
  }
}
