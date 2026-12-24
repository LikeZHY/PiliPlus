import 'package:PiliPlus/common/constants.dart';
import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/models/common/video/video_decode_type.dart';
import 'package:PiliPlus/models/video/play/url.dart'
    show AudioItem, VideoItem, FormatItem;
import 'package:PiliPlus/models_new/live/live_room_play_info/codec.dart';
import 'package:PiliPlus/services/network_enhance/cdn_candidate_pool.dart';
import 'package:PiliPlus/services/network_enhance/cdn_health_manager.dart';
import 'package:PiliPlus/utils/extension/iterable_ext.dart';
import 'package:PiliPlus/utils/storage_pref.dart';

(String userAgent, String? referer) playerHeaders(bool grpc) {
  if (grpc) return const (Constants.userAgentApp, null);
  return const (BrowserUa.pc, HttpString.baseUrl);
}

abstract final class VideoUtils {
  static CDNService cdnService = Pref.defaultCDNService;
  static String? liveCdnUrl = Pref.liveCdnUrl;
  static bool disableAudioCDN = false;
  static bool enableAutoRecovery = Pref.enableAutoRecovery;
  static bool showAutoRecoveryToast = Pref.showAutoRecoveryToast;
  static bool enableSmartCdnProbe = Pref.enableSmartCdnProbe;

  /// Builds a full multi-CDN playback plan preserving all original URLs,
  /// aligning audio & video CDNs when portable, and ranking by live health.
  static PlaybackCdnPlan buildPlaybackPlan({
    required Iterable<String> rawVideoUrls,
    Iterable<String> rawAudioUrls = const [],
    CDNService? defaultCDNService,
    bool? disableAudioCdn,
    String videoKey = '',
    CdnHealthManager? healthManager,
  }) {
    return CdnCandidatePoolBuilder.buildPlan(
      rawVideoUrls: rawVideoUrls,
      rawAudioUrls: rawAudioUrls,
      preference: defaultCDNService ?? cdnService,
      disableAudioCdn: disableAudioCdn ?? disableAudioCDN,
      videoKey: videoKey,
      healthManager: healthManager,
    );
  }

  /// Selects the top candidate URL safely without leaking non-standard ports,
  /// breaking Akamai signatures, or silently discarding regular CDNs.
  static String getCdnUrl(
    Iterable<String> urls, {
    CDNService? defaultCDNService,
    bool isAudio = false,
    String videoKey = '',
  }) {
    final candidates = CdnCandidatePoolBuilder.buildTrackCandidates(
      urls,
      preference: defaultCDNService ?? cdnService,
      isAudio: isAudio,
      disableAudioCdn: disableAudioCDN,
      videoKey: videoKey,
    );
    if (candidates.isNotEmpty) {
      return candidates.first;
    }
    return urls.firstOrNull ?? '';
  }

  static String getLiveCdnUrl(CodecItem e, {int index = 0}) {
    final urlInfo = e.urlInfo.getOrFirst(index);
    return (liveCdnUrl ?? urlInfo.host) + e.baseUrl + urlInfo.extra;
  }

  static VideoDecodeFormatType selectCodec(
    Iterable<String> codecs,
    List<VideoDecodeFormatType> preferCodecs,
  ) {
    if (preferCodecs.isNotEmpty) {
      int bestIndex = preferCodecs.length;
      for (final e in codecs) {
        for (int i = 0; i < bestIndex; i++) {
          if (preferCodecs[i].codes.any(e.startsWith)) {
            bestIndex = i;
            if (bestIndex == 0) {
              return preferCodecs[0];
            }
            break;
          }
        }
      }
      if (bestIndex < preferCodecs.length) {
        return preferCodecs[bestIndex];
      }
    }
    return VideoDecodeFormatType.fromString(codecs.first);
  }

  static int _findAvailableVideoQuality(
    List<VideoItem> videoList,
    List<int>? acceptQuality,
    int preferQuality,
  ) {
    final highestVideoQa = videoList.first.id;
    if (preferQuality >= highestVideoQa) {
      return highestVideoQa;
    }

    if (acceptQuality != null && acceptQuality.isNotEmpty) {
      return acceptQuality.findTargetMedia((e) => e, preferQuality);
    }

    return videoList.findTargetMedia((e) => e.id, preferQuality).quality.code;
  }

  static (
    int targetQuality,
    FormatItem targetFormat,
    VideoDecodeFormatType targetDecode,
    VideoItem targetVideo,
  )
  findTargetVideo(
    List<VideoItem> videoList,
    int preferQuality,
    List<int>? acceptQuality,
    List<FormatItem> supportFormats,
    List<VideoDecodeFormatType> preferCodecs,
  ) {
    assert(videoList.isNotEmpty);

    final targetQuality = _findAvailableVideoQuality(
      videoList,
      acceptQuality,
      preferQuality,
    );

    final targetFormat = supportFormats.firstWhere(
      (e) => e.quality == targetQuality,
      orElse: () => supportFormats.first,
    );

    final targetDecode = VideoUtils.selectCodec(
      targetFormat.codecs!,
      preferCodecs,
    );

    final targetQaVideoList = videoList
        .where((e) => e.id == targetQuality)
        .toList();

    final targetVideo = targetQaVideoList.firstWhere(
      (e) => targetDecode.codes.any(e.codecs!.startsWith),
      orElse: () => targetQaVideoList.first,
    );

    return (targetVideo.id, targetFormat, targetDecode, targetVideo);
  }

  static AudioItem findTargetAudio(
    List<AudioItem> audioList,
    int preferQuality,
  ) {
    assert(audioList.isNotEmpty);

    final preferredRank = AudioQuality.fromCode(preferQuality).rank;
    return audioList.findTargetMedia(
      (audio) => AudioQuality.fromCode(audio.id).rank,
      preferredRank,
    );
  }
}
