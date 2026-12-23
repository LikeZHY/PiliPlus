import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/services/network_enhance/cdn_health_manager.dart';
import 'package:PiliPlus/services/network_enhance/cdn_node_catalog.dart';
import 'package:PiliPlus/services/network_enhance/cdn_url_classifier.dart';

class PlaybackCdnCandidate {
  final String videoUrl;
  final String? audioUrl;
  final String source;
  final bool isRewritten;

  const PlaybackCdnCandidate({
    required this.videoUrl,
    required this.audioUrl,
    required this.source,
    this.isRewritten = false,
  });

  String? get videoHost => CdnUrlClassifier.extractHost(videoUrl);
  String? get audioHost => CdnUrlClassifier.extractHost(audioUrl);

  PlaybackCdnCandidate copyWith({
    String? videoUrl,
    String? audioUrl,
    String? source,
    bool? isRewritten,
  }) => PlaybackCdnCandidate(
    videoUrl: videoUrl ?? this.videoUrl,
    audioUrl: audioUrl ?? this.audioUrl,
    source: source ?? this.source,
    isRewritten: isRewritten ?? this.isRewritten,
  );
}

class PlaybackCdnPlan {
  final String videoKey;
  final CDNService preference;
  final CdnRegion region;
  final bool disableAudioCdn;

  /// Untouched original URLs returned by Bilibili playurl API.
  final List<String> rawVideoUrls;
  final List<String> rawAudioUrls;

  /// Ordered, deduplicated per-track candidates for single-track recovery.
  final List<String> videoTrackCandidates;
  final List<String> audioTrackCandidates;

  /// Ordered paired (video, audio) candidates for coordinated playback/fallback.
  final List<PlaybackCdnCandidate> pairedCandidates;

  /// Earliest `deadline` epoch ms across all raw URLs, if present.
  final int? earliestDeadlineMs;

  const PlaybackCdnPlan({
    required this.videoKey,
    required this.preference,
    required this.region,
    required this.disableAudioCdn,
    required this.rawVideoUrls,
    required this.rawAudioUrls,
    required this.videoTrackCandidates,
    required this.audioTrackCandidates,
    required this.pairedCandidates,
    required this.earliestDeadlineMs,
  });

  PlaybackCdnCandidate get primary => pairedCandidates.first;

  bool isExpired({
    Duration safetyMargin = const Duration(seconds: 30),
    DateTime? now,
  }) {
    if (earliestDeadlineMs == null) return false;
    final nowMs = (now ?? DateTime.now()).millisecondsSinceEpoch;
    return nowMs >= earliestDeadlineMs! - safetyMargin.inMilliseconds;
  }

  /// Picks the first clean, non-quarantined track URL not in [excluded].
  String? nextFallbackTrackUrl({
    required bool isAudio,
    required Set<String> excluded,
    required CdnHealthManager health,
  }) {
    final pool = isAudio ? audioTrackCandidates : videoTrackCandidates;
    // Pass 1: clean, non-quarantined
    for (final url in pool) {
      if (excluded.contains(url)) continue;
      if (CdnUrlClassifier.isCleanRegularCdnUrl(url) &&
          !health.isUrlQuarantined(url, videoKey: videoKey)) {
        return url;
      }
    }
    // Pass 2: any non-quarantined
    for (final url in pool) {
      if (excluded.contains(url)) continue;
      if (!health.isUrlQuarantined(url, videoKey: videoKey)) {
        return url;
      }
    }
    // Pass 3: any remaining untried URL (never dead-end when all cooling)
    for (final url in pool) {
      if (!excluded.contains(url)) {
        return url;
      }
    }
    return null;
  }

  /// Picks untried clean video URLs for reactive 64 KB Range probe racing.
  List<String> probeableFallbackVideoUrls({
    required Set<String> excluded,
    required CdnHealthManager health,
    int maxCount = 2,
  }) {
    final result = <String>[];
    final seenHosts = <String>{};
    for (final candidate in pairedCandidates) {
      final url = candidate.videoUrl;
      if (excluded.contains(url)) continue;
      if (!CdnUrlClassifier.isCleanRegularCdnUrl(url)) continue;
      final host = CdnUrlClassifier.extractHost(url);
      if (host == null || !seenHosts.add(host)) continue;
      if (health.isUrlQuarantined(url, videoKey: videoKey)) continue;
      result.add(url);
      if (result.length >= maxCount) break;
    }
    return result;
  }
}

/// Builds coordinated multi-CDN candidate pools ported from BiliPai
/// `CdnRegionPolicy` + `CdnUrlClassifier`.
/// Guarantees:
/// - Original URLs are ALWAYS preserved.
/// - Clean regular CDNs are prioritized over PCDN/MCDN/non-standard ports.
/// - Host rewriting never corrupts query signatures or leaks non-443 ports.
/// - Akamai URLs are never rewritten to non-Akamai hosts or vice versa.
/// - Video & audio tracks are aligned when portable, unless `disableAudioCdn`.
abstract final class CdnCandidatePoolBuilder {
  static PlaybackCdnPlan buildPlan({
    required Iterable<String> rawVideoUrls,
    Iterable<String> rawAudioUrls = const [],
    required CDNService preference,
    bool disableAudioCdn = false,
    String videoKey = '',
    CdnHealthManager? healthManager,
  }) {
    final health = healthManager ?? CdnHealthManager.instance;
    final cleanRawVideo = _dedupNonEmpty(rawVideoUrls);
    final cleanRawAudio = _dedupNonEmpty(rawAudioUrls);

    if (cleanRawVideo.isEmpty) {
      throw ArgumentError('rawVideoUrls must not be empty');
    }

    final region = CdnUrlClassifier.inferRegionFromUrls([
      ...cleanRawVideo,
      ...cleanRawAudio,
    ]);

    final videoCandidates = buildTrackCandidates(
      cleanRawVideo,
      preference: preference,
      region: region,
      isAudio: false,
      disableAudioCdn: disableAudioCdn,
      videoKey: videoKey,
      healthManager: health,
    );

    final primaryVideoHost = CdnUrlClassifier.extractHost(
      videoCandidates.first,
    );
    final audioCandidates = cleanRawAudio.isEmpty
        ? const <String>[]
        : buildTrackCandidates(
            cleanRawAudio,
            preference: preference,
            region: region,
            isAudio: true,
            disableAudioCdn: disableAudioCdn,
            videoKey: videoKey,
            healthManager: health,
            preferredAlignHost: disableAudioCdn ? null : primaryVideoHost,
          );

    final paired = _buildPairedCandidates(
      videoCandidates: videoCandidates,
      audioCandidates: audioCandidates,
      rawVideoSet: cleanRawVideo.toSet(),
      disableAudioCdn: disableAudioCdn,
      preference: preference,
    );

    int? earliestDeadline;
    for (final url in [...cleanRawVideo, ...cleanRawAudio]) {
      final d = CdnUrlClassifier.extractDeadlineMs(url);
      if (d != null && (earliestDeadline == null || d < earliestDeadline)) {
        earliestDeadline = d;
      }
    }

    return PlaybackCdnPlan(
      videoKey: videoKey,
      preference: preference,
      region: region,
      disableAudioCdn: disableAudioCdn,
      rawVideoUrls: cleanRawVideo,
      rawAudioUrls: cleanRawAudio,
      videoTrackCandidates: videoCandidates,
      audioTrackCandidates: audioCandidates,
      pairedCandidates: paired,
      earliestDeadlineMs: earliestDeadline,
    );
  }

  /// Builds an ordered, deduplicated candidate URL list for a single track
  /// (video or audio), always retaining clean original URLs and safe fallbacks.
  static List<String> buildTrackCandidates(
    Iterable<String> rawUrls, {
    required CDNService preference,
    CdnRegion? region,
    bool isAudio = false,
    bool disableAudioCdn = false,
    String videoKey = '',
    CdnHealthManager? healthManager,
    String? preferredAlignHost,
  }) {
    final health = healthManager ?? CdnHealthManager.instance;
    final originals = _dedupNonEmpty(rawUrls);
    if (originals.isEmpty) return const [];

    final effectiveRegion =
        region ?? CdnUrlClassifier.inferRegionFromUrls(originals);
    final effectivePref = (isAudio && disableAudioCdn)
        ? CDNService.auto
        : preference;

    final cleanOriginals = <String>[];
    final riskyOriginals = <String>[];
    String? firstPortableUrl;
    String? firstMcdnTfUrl;

    for (final url in originals) {
      if (CdnUrlClassifier.isCleanRegularCdnUrl(url)) {
        cleanOriginals.add(url);
      } else {
        riskyOriginals.add(url);
      }
      if (firstPortableUrl == null && CdnUrlClassifier.isHostPortableUrl(url)) {
        firstPortableUrl = url;
      }
      if (firstMcdnTfUrl == null && CdnUrlClassifier.isMcdnTfResourceUrl(url)) {
        firstMcdnTfUrl = url;
      }
    }

    // Recover clean upstream hosts from szbdyd.com xy_usource if present.
    final recoveredSzbdyd = <String>[];
    for (final url in riskyOriginals) {
      final upstream = CdnUrlClassifier.extractSzbdydUpstreamHost(url);
      if (upstream != null) {
        final rewritten = CdnUrlClassifier.rewriteHost(url, upstream);
        if (rewritten != null) recoveredSzbdyd.add(rewritten);
      }
    }

    final result = <String>[];
    final seen = <String>{};
    void addUnique(String? url) {
      if (url == null || url.isEmpty) return;
      if (seen.add(url)) result.add(url);
    }

    final poolHosts = CdnNodeCatalog.poolHostsForRegion(effectiveRegion);

    switch (effectivePref) {
      case CDNService.baseUrl:
        // Respect user's explicit baseUrl choice first, then clean backups & pool.
        addUnique(originals.first);
        for (final u in _rankUrls(cleanOriginals, health, videoKey)) {
          addUnique(u);
        }
        for (final u in recoveredSzbdyd) {
          addUnique(u);
        }
        _appendPoolRewrites(
          addUnique,
          firstPortableUrl,
          poolHosts,
          health,
          videoKey,
        );

      case CDNService.backupUrl:
        // Regular clean CDNs in server order first, then healthy UPOS pool.
        for (final u in cleanOriginals) {
          addUnique(u);
        }
        for (final u in recoveredSzbdyd) {
          addUnique(u);
        }
        if (firstPortableUrl != null) {
          _appendPoolRewrites(
            addUnique,
            firstPortableUrl,
            poolHosts,
            health,
            videoKey,
          );
        }

      case CDNService.akamai:
        // Never rewrite non-Akamai URLs to Akamai (preserves hdnts signature).
        final nativeAkamai = originals.where(CdnUrlClassifier.isAkamaiUrl);
        for (final u in nativeAkamai) {
          addUnique(u);
        }
        for (final u in _rankUrls(cleanOriginals, health, videoKey)) {
          addUnique(u);
        }
        for (final u in recoveredSzbdyd) {
          addUnique(u);
        }
        _appendPoolRewrites(
          addUnique,
          firstPortableUrl,
          poolHosts,
          health,
          videoKey,
        );

      case CDNService.auto:
        // 1. If audio alignment host is requested and healthy, prefer native
        //    clean URL on that host or safe rewrite if all originals are risky.
        if (preferredAlignHost != null &&
            CdnUrlClassifier.isAllowedRewriteTargetHost(preferredAlignHost) &&
            !health.isHostCooling(preferredAlignHost, videoKey: videoKey)) {
          final nativeMatch = cleanOriginals.where(
            (u) => CdnUrlClassifier.extractHost(u) == preferredAlignHost,
          );
          for (final u in nativeMatch) {
            addUnique(u);
          }
        }

        // 2. Clean regular server-signed URLs ranked by health + throughput.
        final rankedClean = _rankUrls(cleanOriginals, health, videoKey);

        // 3. Check if we have a positively-observed healthy UPOS host that
        //    beats the clean originals (e.g. when original server host is cooling
        //    or previously failed, or when Smart Auto probed a much faster node).
        final bestObserved = health.bestObservedHost(
          poolHosts,
          videoKey: videoKey,
        );
        if (firstPortableUrl != null && bestObserved != null) {
          final topCleanCooling =
              rankedClean.isEmpty ||
              health.isUrlQuarantined(rankedClean.first, videoKey: videoKey);
          final topCleanHost = rankedClean.isEmpty
              ? null
              : CdnUrlClassifier.extractHost(rankedClean.first);
          final topCleanScore = topCleanHost == null
              ? double.negativeInfinity
              : health.scoreHost(topCleanHost, videoKey: videoKey);
          final observedScore = health.scoreHost(
            bestObserved,
            videoKey: videoKey,
          );

          // Promote best observed host when originals are risky/cooling or
          // observed host has meaningfully higher proven score (+120 margin).
          if (topCleanCooling || observedScore >= topCleanScore + 120.0) {
            addUnique(
              CdnUrlClassifier.rewriteHost(firstPortableUrl, bestObserved),
            );
          }
        }

        for (final u in rankedClean) {
          addUnique(u);
        }
        for (final u in recoveredSzbdyd) {
          addUnique(u);
        }

        // 4. Handle cases where all server-returned URLs are edge/PCDN/MCDN.
        if (rankedClean.isEmpty && recoveredSzbdyd.isEmpty) {
          final standardPortOriginals = originals.where((u) {
            final uri = Uri.tryParse(u);
            if (uri == null || uri.host.isEmpty) return false;
            final hasBadPort = uri.hasPort && uri.port != 80 && uri.port != 443;
            return !hasBadPort &&
                !CdnUrlClassifier.isIpv4Host(uri.host) &&
                !CdnUrlClassifier.isMcdnTfResourceUrl(u);
          }).toList();
          if (standardPortOriginals.isNotEmpty) {
            // Prefer untouched server-signed edge URLs (e.g. edge.mountaintoys.cn
            // with bound signatures) FIRST so we never hit 403s on speculative
            // UPOS rewrites or poison healthy UPOS nodes; keep UPOS rewrites right
            // behind as automatic fallbacks.
            for (final u in standardPortOriginals) {
              addUnique(u);
            }
            _appendPoolRewrites(
              addUnique,
              firstPortableUrl,
              poolHosts,
              health,
              videoKey,
              maxAdded: 3,
            );
          } else {
            // Broken non-443 port (e.g. :4480) or IPv4: try 1 port-stripped UPOS
            // rewrite first, then originals immediately at index #1, then 2 more UPOS.
            _appendPoolRewrites(
              addUnique,
              firstPortableUrl,
              poolHosts,
              health,
              videoKey,
              maxAdded: 1,
            );
            for (final u in originals) {
              addUnique(u);
            }
            _appendPoolRewrites(
              addUnique,
              firstPortableUrl,
              poolHosts,
              health,
              videoKey,
              maxAdded: 3,
            );
          }
        } else {
          // Regular clean CDNs exist: add up to 3 top UPOS rewrites as fallbacks.
          _appendPoolRewrites(
            addUnique,
            firstPortableUrl,
            poolHosts,
            health,
            videoKey,
            maxAdded: 3,
          );
        }

      default:
        // Manual named UPOS CDN host (ali, cos, hw, ...).
        final targetHost = effectivePref.host;
        if (targetHost != null &&
            CdnUrlClassifier.isAllowedRewriteTargetHost(targetHost)) {
          // Prefer a native clean URL already on targetHost if available.
          for (final u in cleanOriginals) {
            if (CdnUrlClassifier.extractHost(u) == targetHost) {
              addUnique(u);
            }
          }
          // Otherwise safely rewrite the first portable URL (stripping bad ports!).
          if (firstPortableUrl != null) {
            addUnique(
              CdnUrlClassifier.rewriteHost(firstPortableUrl, targetHost),
            );
          }
        }
        // Keep all clean originals & other UPOS pool hosts as automatic fallbacks!
        for (final u in _rankUrls(cleanOriginals, health, videoKey)) {
          addUnique(u);
        }
        for (final u in recoveredSzbdyd) {
          addUnique(u);
        }
        _appendPoolRewrites(
          addUnique,
          firstPortableUrl,
          poolHosts,
          health,
          videoKey,
        );
    }

    // Last resort for pure MCDN /v1/resource streams with no portable URL.
    if (result.isEmpty && firstMcdnTfUrl != null) {
      addUnique(CdnUrlClassifier.wrapMcdnTfProxy(firstMcdnTfUrl));
    }

    // Always retain original URLs at the end so original links are never lost.
    for (final u in originals) {
      addUnique(u);
    }

    // Append proxy-tf fallback at the very tail if MCDN /v1/resource existed
    // and wasn't added yet.
    if (firstMcdnTfUrl != null) {
      addUnique(CdnUrlClassifier.wrapMcdnTfProxy(firstMcdnTfUrl));
    }

    return result;
  }

  static void _appendPoolRewrites(
    void Function(String?) addUnique,
    String? portableUrl,
    List<String> poolHosts,
    CdnHealthManager health,
    String videoKey, {
    int maxAdded = 4,
  }) {
    if (portableUrl == null) return;
    final rankedHosts = List<String>.from(poolHosts)
      ..sort((a, b) {
        final sa = health.scoreHost(a, videoKey: videoKey);
        final sb = health.scoreHost(b, videoKey: videoKey);
        return sb.compareTo(sa);
      });
    var added = 0;
    for (final host in rankedHosts) {
      final rewritten = CdnUrlClassifier.rewriteHost(portableUrl, host);
      if (rewritten != null) {
        addUnique(rewritten);
        added++;
        if (added >= maxAdded) break;
      }
    }
  }

  static List<String> _rankUrls(
    List<String> urls,
    CdnHealthManager health,
    String videoKey,
  ) {
    if (urls.length <= 1) return List<String>.from(urls);
    final indexed = urls.asMap().entries.toList()
      ..sort((a, b) {
        final qa = health.isUrlQuarantined(a.value, videoKey: videoKey);
        final qb = health.isUrlQuarantined(b.value, videoKey: videoKey);
        if (qa != qb) return qa ? 1 : -1;

        final ha = CdnUrlClassifier.extractHost(a.value);
        final hb = CdnUrlClassifier.extractHost(b.value);
        final sa = ha == null
            ? 0.0
            : health.scoreHost(
                ha,
                isRisky: CdnUrlClassifier.isRiskyUrl(a.value),
                videoKey: videoKey,
              );
        final sb = hb == null
            ? 0.0
            : health.scoreHost(
                hb,
                isRisky: CdnUrlClassifier.isRiskyUrl(b.value),
                videoKey: videoKey,
              );
        final diff = sb.compareTo(sa);
        if (diff != 0) return diff;
        // Preserve server order on tie.
        return a.key.compareTo(b.key);
      });
    return indexed.map((e) => e.value).toList();
  }

  static List<PlaybackCdnCandidate> _buildPairedCandidates({
    required List<String> videoCandidates,
    required List<String> audioCandidates,
    required Set<String> rawVideoSet,
    required bool disableAudioCdn,
    required CDNService preference,
  }) {
    final pairs = <PlaybackCdnCandidate>[];
    final hasAudio = audioCandidates.isNotEmpty;

    for (var i = 0; i < videoCandidates.length; i++) {
      final vUrl = videoCandidates[i];
      final vHost = CdnUrlClassifier.extractHost(vUrl);
      String? aUrl;

      if (hasAudio) {
        if (disableAudioCdn) {
          aUrl = audioCandidates[i < audioCandidates.length ? i : 0];
        } else {
          // Prefer an audio candidate sharing the exact same CDN host to
          // eliminate Category E (audio/video CDN mismatch) where possible.
          String? sameHostAudio;
          if (vHost != null) {
            for (final candidateAudio in audioCandidates) {
              if (CdnUrlClassifier.extractHost(candidateAudio) == vHost) {
                sameHostAudio = candidateAudio;
                break;
              }
            }
          }
          if (sameHostAudio != null) {
            aUrl = sameHostAudio;
          } else if (vHost != null &&
              CdnUrlClassifier.isAllowedRewriteTargetHost(vHost) &&
              CdnUrlClassifier.isHostPortableUrl(audioCandidates.first)) {
            aUrl =
                CdnUrlClassifier.rewriteHost(audioCandidates.first, vHost) ??
                audioCandidates[i < audioCandidates.length ? i : 0];
          } else {
            aUrl = audioCandidates[i < audioCandidates.length ? i : 0];
          }
        }
      }

      final isRewritten = !rawVideoSet.contains(vUrl);
      pairs.add(
        PlaybackCdnCandidate(
          videoUrl: vUrl,
          audioUrl: aUrl,
          source: isRewritten ? 'rewrite:${vHost ?? preference.name}' : 'origin',
          isRewritten: isRewritten,
        ),
      );
    }
    return pairs;
  }

  static List<String> _dedupNonEmpty(Iterable<String> urls) {
    final out = <String>[];
    final seen = <String>{};
    for (final raw in urls) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      if (seen.add(trimmed)) out.add(trimmed);
    }
    return out;
  }
}
