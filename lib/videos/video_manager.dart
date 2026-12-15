// ignore_for_file: body_might_complete_normally_catch_error

import 'dart:async';
import 'dart:collection';
import 'dart:io' show File;

import 'package:adfoot/models/video.dart';
import 'package:adfoot/services/video_observability_service.dart';
import 'package:adfoot/utils/video_cache_manager.dart' as custom_cache;
import 'package:adfoot/utils/video_source_selector.dart';
import 'package:adfoot/videos/data/video_download_service.dart';
import 'package:adfoot/videos/domain/network_profile.dart';
import 'package:adfoot/videos/domain/playback_bandwidth_arbiter.dart';
import 'package:adfoot/videos/domain/playback_gate.dart';
import 'package:adfoot/videos/domain/resume_position_store.dart';
import 'package:adfoot/videos/domain/active_init_registry.dart';
import 'package:adfoot/videos/domain/player_lifetime_registry.dart';
import 'package:adfoot/videos/domain/video_init_cancelled.dart';
import 'package:adfoot/videos/domain/video_network_tuning.dart';
import 'package:adfoot/videos/domain/video_playback_metrics.dart';
import 'package:adfoot/videos/domain/video_preload_scheduler.dart';
import 'package:adfoot/videos/domain/video_ui_signals.dart';

// VideoLoadState moved to video_ui_signals.dart with the rest of the state
// the UI reads. Re-exported so the twenty call sites that ask VideoManager
// for it keep working.
export 'package:adfoot/videos/domain/video_playback_metrics.dart'
    show VideoMetricEvent, VideoMetricType;
export 'package:adfoot/videos/domain/video_ui_signals.dart' show VideoLoadState;
import 'package:cached_video_player_plus/cached_video_player_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:adfoot/services/app_logger.dart';

class VideoManager {
  static final VideoManager _instance = VideoManager._internal();
  factory VideoManager() => _instance;
  VideoManager._internal();

  /// How long an init may wait for a concurrency slot before going anyway.
  ///
  /// [_maxConcurrentInits] is a tuning knob (1 on a low-tier network), not a
  /// correctness constraint, but the wait for it was an unbounded loop. A slot
  /// is held for as long as `loadVideo()` runs, and that path can include a
  /// `downloadFile` through `flutter_cache_manager`'s `HttpFileService`, which
  /// sets no socket deadline. One connection stalling without closing pinned
  /// the only slot and every later init waited behind it forever: a feed
  /// showing a spinner with no error until the app was killed. Briefly running
  /// one init over the limit costs far less, so the wait expires.
  static const Duration _initSlotWaitTimeout = Duration(seconds: 20);
  static const Duration _initSlotPollInterval = Duration(milliseconds: 80);

  /// Getting bytes onto disk, and keeping the disk cache in budget. A URL
  /// goes in and a file comes out; nothing here knows about players or
  /// contexts, which is why it was the first thing to come out of this class.
  final VideoDownloadService _downloads = VideoDownloadService();

  // ---------------------------------------------------------------------------
  // Core state
  // ---------------------------------------------------------------------------

  final Map<String, LinkedHashMap<String, CachedVideoPlayerPlus>>
  _lruByContext = {};
  final Map<String, Map<String, Future<CachedVideoPlayerPlus>>>
  _initFuturesByContext = {};

  /// Who gets the connection: the video on screen, or its neighbours.
  final PlaybackBandwidthArbiter _bandwidth = PlaybackBandwidthArbiter();

  /// Which native players have been released. See [PlayerLifetimeRegistry].
  final PlayerLifetimeRegistry _lifetimes = PlayerLifetimeRegistry();

  /// Whether [player] is still ours to call into.
  ///
  /// The only way to tell: `dispose()` leaves `isInitialized` true.
  bool isPlayerLive(CachedVideoPlayerPlus? player) => _lifetimes.isLive(player);

  /// Which neighbours to prepare, in what order, and how far apart.
  late final VideoPreloadScheduler _preloads = VideoPreloadScheduler(
    preload: (contextKey, video, {activeUrl, required warmFileOnly}) {
      if (warmFileOnly) {
        return warmVideoFile(video);
      }
      return initializeController(
        contextKey,
        video.videoUrl,
        sources: video.sources,
        isPreload: true,
        activeUrl: activeUrl,
      );
    },
  );

  /// Puts a neighbour's bytes on disk without opening a player for it.
  ///
  /// The manager picks *which* file — the rendition this tier would play; the
  /// throttle lives with the transfers ([VideoDownloadService.warmFile]).
  Future<void> warmVideoFile(Video video) {
    if (kIsWeb) return Future<void>.value();

    final source = VideoSourceSelector.preferredSource(
      fallbackUrl: video.videoUrl,
      sources: video.sources,
      adaptiveEnabled: _usesAdaptiveSelection,
      highBandwidth: _usesHighBandwidthSelection,
      lowBandwidthMaxHeight: _lowBandwidthMaxHeight,
    );

    return _downloads.warmFile(source?.url ?? video.videoUrl);
  }

  // ---------------------------------------------------------------------------
  // Network profile
  // ---------------------------------------------------------------------------

  /// Detecting the connection's tier, and what that tier costs.
  final VideoNetworkTuningController _network = VideoNetworkTuningController();

  ValueNotifier<NetworkProfile?> get profileNotifier =>
      _network.profileNotifier;

  /// Load states, resolved renditions, and the notifiers widgets rebuild on.
  final VideoUiSignals _ui = VideoUiSignals();

  ValueNotifier<int> get uiRevision => _ui.revision;

  /// App-wide ceiling on initialised native players.
  ///
  /// An initialised `CachedVideoPlayerPlus` holds a MediaCodec instance for as
  /// long as it lives, and mid-range Android devices run out of them well
  /// before a Dart list would notice. adfoot-production logged
  /// `MediaCodecVideoRenderer error ... format_supported=YES` on 1080p twice:
  /// 2026-08-22 09:19 in a `profile:<uid>` opened over a `home` still holding
  /// its own, and 2026-08-23 01:43 on a *preload* with a budget of eight and
  /// only the home feed open. The device could decode the format both times;
  /// it had no instance left to decode it with.
  ///
  /// Eight matched the largest per-context budget; the ceiling has to sit
  /// where the hardware sits. A preload past the nearest neighbour warms the
  /// file without opening a player, so a feed needs two -- the video being
  /// watched and the next one -- and four leaves room for a second context
  /// and nothing more. Eviction is therefore the normal case, not the rare
  /// one, which is what made [PlayerLifetimeRegistry] necessary.
  static const int _globalMaxActive = 4;

  int _activeInits = 0;

  /// Which URLs the video on screen owns, so a preload queued for one stops
  /// waiting the moment the user swipes onto it.
  final ActiveInitRegistry _activeInitClaims = ActiveInitRegistry();

  NetworkProfile? get currentProfile => _network.profile;

  /// The playback budgets the measured tier allows, for the widgets that
  /// enforce them.
  ///
  /// `SmartVideoPlayer` owns two watchdogs that tear a player down and
  /// rebuild it -- the first-frame deadline and the pre-first-frame buffering
  /// strikes. Both are budgets for how long the *network* may take, so they
  /// belong to the same table as `activeTimeout`, not to a constant in the
  /// widget. Exposed rather than duplicated: a tier re-measured mid-session
  /// has to reach them, which a copy taken at construction would not.
  VideoNetworkTuning get playbackTuning => _network.tuning;

  bool get _isHighBandwidth => _network.isHighBandwidth;

  /// 540 for `medium` (this selector's long-standing default); 360 for `low`,
  /// which until this shared `medium`'s cap unlike every other tier knob.
  int get _lowBandwidthMaxHeight =>
      _network.profile?.tier == NetworkProfileTier.low ? 360 : 540;

  // The tuning table is the tier's consequence, so it is read from the tier,
  // never cached here: a stale copy would keep asking for the heaviest
  // rendition after the connection had been re-measured as slow.
  int get _maxActive => _network.tuning.maxActive;
  int get _maxConcurrentInits => _network.tuning.maxConcurrentInits;
  int get _preloadRadius => _network.tuning.preloadRadius;
  Duration get _preloadTimeout => _network.tuning.preloadTimeout;
  Duration get _activeTimeout => _network.tuning.activeTimeout;

  void _setLoadState(String contextKey, String url, VideoLoadState state) =>
      _ui.setLoadState(contextKey, url, state);

  void _setResolvedUrl(
    String contextKey,
    String originalUrl,
    String resolvedUrl,
  ) => _ui.setResolvedUrl(contextKey, originalUrl, resolvedUrl);

  void _removeUiTracking(String contextKey, String url) =>
      _ui.forget(contextKey, url);

  bool _isContextActive(
    String contextKey,
    LinkedHashMap<String, CachedVideoPlayerPlus> lru,
    Map<String, Future<CachedVideoPlayerPlus>> futures,
  ) {
    return identical(_lruByContext[contextKey], lru) &&
        identical(_initFuturesByContext[contextKey], futures);
  }

  // ---------------------------------------------------------------------------
  // Streaming bandwidth arbitration
  // ---------------------------------------------------------------------------

  void _markStreaming(
    String contextKey,
    String resolvedUrl, {
    required bool isStreaming,
  }) {
    _bandwidth.markStreaming(contextKey, resolvedUrl, isStreaming: isStreaming);
  }

  bool _isStreamingUrl(String contextKey, String? resolvedUrl) =>
      _bandwidth.isStreamingUrl(contextKey, resolvedUrl);

  /// Reports that the visible video has been playing smoothly long enough for
  /// background downloads to be safe again.
  ///
  /// The stream keeps the connection to itself until this arrives, so the
  /// clip the user is actually watching gets the bandwidth first. Called by
  /// SmartVideoPlayer's stall watchdog once playback has advanced over
  /// several consecutive ticks without buffering.
  /// Reports that the visible video has rendered its first frame.
  ///
  /// The point at which preparing the *next* player stops being a risk to it.
  /// Only that neighbour is released here; the whole-file warms behind it wait
  /// for [markActivePlaybackStable], because those are what starved a live
  /// stream in production. Releasing both at stability — three smooth 700 ms
  /// ticks, longer than a scrolled feed ever spends on one video — is what
  /// made every swipe pay a cold start.
  void markActivePlaybackStarted(String contextKey, String url) {
    _bandwidth.markRendered(contextKey, _resolveKey(contextKey, url));
    _releaseDeferredPlayers(contextKey);
  }

  /// Starts the neighbour that earns a player; the warms stay deferred.
  void _releaseDeferredPlayers(String contextKey) {
    final pending = _bandwidth.takeDeferredPlayers(contextKey);
    if (pending == null) return;

    _preloads.scheduleAround(
      contextKey: contextKey,
      videos: pending.videos,
      index: pending.index,
      radius: _preloadRadius,
      activeUrl: pending.activeUrl,
      preferForward: pending.preferForward,
      allowFileWarms: false,
    );
  }

  /// [video] is warmed to disk here too -- see the call site's doc comment
  /// in smart_video_player.dart for why the active URL was never cached
  /// before this point.
  void markActivePlaybackStable(String contextKey, String url, Video video) {
    final resolved = _resolveKey(contextKey, url);
    _markStreaming(contextKey, resolved, isStreaming: false);
    _flushDeferredPreload(contextKey);
    // warmFile has no internal catch (its other caller, the preload
    // scheduler, handles its own future) -- caught here so a download
    // failure never surfaces as an unhandled error on a background best
    // effort nobody is waiting on.
    unawaited(warmVideoFile(video).catchError((_) {}));
  }

  void _flushDeferredPreload(String contextKey) {
    final pending = _bandwidth.takeDeferred(contextKey);
    if (pending == null) return;

    unawaited(
      preloadSurrounding(
        contextKey,
        pending.videos,
        pending.index,
        activeUrl: pending.activeUrl,
        preferForward: pending.preferForward,
      ),
    );
  }

  @visibleForTesting
  bool isStreamingUrlForTests(String contextKey, String resolvedUrl) =>
      _isStreamingUrl(contextKey, resolvedUrl);

  @visibleForTesting
  void markStreamingForTests(
    String contextKey,
    String resolvedUrl, {
    required bool isStreaming,
  }) {
    _markStreaming(contextKey, resolvedUrl, isStreaming: isStreaming);
  }

  @visibleForTesting
  bool hasDeferredPreloadForTests(String contextKey) =>
      _bandwidth.hasDeferred(contextKey);

  Future<void> warmNetworkProfile() => _network.warm();

  @visibleForTesting
  void resetNetworkProfileStateForTests({
    NetworkProfileService? networkProfileService,
    NetworkProfile profile = VideoNetworkTuningController.bootstrapProfile,
  }) {
    adaptiveSourcesEnabled = false;
    _adaptiveFlagResolved = false;
    _ui.resetCounters();
    _network.resetForTests(service: networkProfileService, profile: profile);
  }

  @visibleForTesting
  void resetCacheSizeThrottleForTests({
    Future<int> Function()? cacheSizeProvider,
    DateTime Function()? nowProvider,
  }) {
    _downloads.configureCacheSizeProbe(
      cacheSizeProvider: cacheSizeProvider,
      nowProvider: nowProvider,
    );
  }

  @visibleForTesting
  Future<void> checkCacheSizeForTests({bool force = false}) {
    return _downloads.checkCacheSizeThrottled(force: force);
  }

  @visibleForTesting
  Future<void> enforceLimitForTests(String contextKey, {String? activeUrl}) {
    return _enforceLimit(contextKey, activeUrl: activeUrl);
  }

  // ---------------------------------------------------------------------------
  // Adaptive sources
  // ---------------------------------------------------------------------------
  bool adaptiveSourcesEnabled = false;
  /// Unknown remote flags use adaptive-medium to prioritise the first frame.
  bool _adaptiveFlagResolved = false;
  bool get _usesAdaptiveSelection => adaptiveSourcesEnabled || !_adaptiveFlagResolved;
  bool get _usesHighBandwidthSelection =>
      _adaptiveFlagResolved && adaptiveSourcesEnabled && _isHighBandwidth;
  void resetAdaptiveFlagForBootstrap() {
    adaptiveSourcesEnabled = false;
    _adaptiveFlagResolved = false;
  }
  void updateAdaptiveFlag(bool enabled) {
    adaptiveSourcesEnabled = enabled;
    _adaptiveFlagResolved = true;
  }
  // ---------------------------------------------------------------------------
  // Metrics (debug / observabilité – sans impact runtime)
  // ---------------------------------------------------------------------------

  final VideoPlaybackMetricsRecorder _metrics = VideoPlaybackMetricsRecorder();

  /// Installed by `VideoMetricsObserver`.
  set onMetrics(void Function(VideoMetricEvent event)? listener) =>
      _metrics.onMetrics = listener;

  void Function(VideoMetricEvent event)? get onMetrics => _metrics.onMetrics;

  void _registerMetric(VideoMetricEvent event) => _metrics.record(event);

  // ---------------------------------------------------------------------------
  // URL helpers
  // ---------------------------------------------------------------------------

  String _resolveKey(String contextKey, String originalUrl) =>
      _ui.resolveKey(contextKey, originalUrl);

  String? getResolvedUrl(String contextKey, String originalUrl) =>
      _ui.resolvedUrl(contextKey, originalUrl);

  List<String> _originalUrlsForResolved(String contextKey, String resolved) =>
      _ui.originalUrlsFor(contextKey, resolved);

  @visibleForTesting
  void seedResolvedUrlForTests(
    String contextKey,
    String originalUrl,
    String resolvedUrl,
  ) {
    _setResolvedUrl(contextKey, originalUrl, resolvedUrl);
  }

  @visibleForTesting
  void purgeResolvedUiTrackingForTests(String contextKey, String resolvedUrl) {
    for (final original in _originalUrlsForResolved(contextKey, resolvedUrl)) {
      _removeUiTracking(contextKey, original);
    }
  }

  bool _shouldPromotePreferredSource({
    required VideoSource currentSource,
    required VideoSource preferredSource,
  }) {
    final currentHeight = currentSource.height ?? 0;
    final preferredHeight = preferredSource.height ?? 0;
    if (currentHeight > 0 && preferredHeight > 0) {
      return preferredHeight > currentHeight;
    }

    final currentBitrate = currentSource.bitrate ?? 0;
    final preferredBitrate = preferredSource.bitrate ?? 0;
    if (currentBitrate > 0 && preferredBitrate > 0) {
      return preferredBitrate > currentBitrate;
    }

    return false;
  }

  bool shouldReuseControllerForRequest({
    required String originalUrl,
    String? resolvedUrl,
    List<VideoSource> sources = const [],
    required bool isPreload,
  }) {
    if (isPreload || !adaptiveSourcesEnabled || sources.isEmpty) {
      return true;
    }

    final effectiveResolvedUrl = resolvedUrl?.trim();
    if (effectiveResolvedUrl == null || effectiveResolvedUrl.isEmpty) {
      return true;
    }

    final preferredSource = VideoSourceSelector.preferredSource(
      fallbackUrl: originalUrl,
      sources: sources,
      adaptiveEnabled: _usesAdaptiveSelection,
      highBandwidth: _usesHighBandwidthSelection,
      lowBandwidthMaxHeight: _lowBandwidthMaxHeight,
    );
    if (preferredSource == null || preferredSource.url.isEmpty) {
      return true;
    }

    if (preferredSource.url == effectiveResolvedUrl) {
      return true;
    }

    final currentSource = VideoSourceSelector.sourceForUrl(
      url: effectiveResolvedUrl,
      sources: sources,
    );
    if (currentSource == null) {
      AppLogger.debug(
        '[VideoManager] Refreshing active controller for $originalUrl '
        'because $effectiveResolvedUrl is outside the current playback contract '
        '(preferred=${preferredSource.url})',
      );
      return false;
    }

    // Never swapped mid-playback: rebuilding restarts the player, which reads
    // as a stall. Logged only, so the unapplied rendition stays visible.
    if (_shouldPromotePreferredSource(
      currentSource: currentSource,
      preferredSource: preferredSource,
    )) {
      AppLogger.debug(
        '[VideoManager] Keeping active controller for $originalUrl at '
        '${currentSource.quality ?? currentSource.height ?? 'current'}; '
        'the preferred ${preferredSource.quality ?? preferredSource.height ?? 'source'} '
        'will apply to the next video.',
      );
    }

    return true;
  }

  String _playbackBranch({
    required bool usedCache,
    required bool usedStreaming,
    required bool usedStreamFallback,
  }) {
    if (usedStreamFallback) {
      return 'mp4_stream_fallback';
    }
    if (usedCache) {
      return 'mp4_cache';
    }
    if (usedStreaming) {
      return 'mp4_stream';
    }
    return 'mp4_download';
  }

  bool _shouldForceFreshDownloadAfterPrimaryInitFailure({
    required bool usedStreaming,
    required bool isPreload,
    required String url,
  }) {
    return !usedStreaming &&
        !isPreload &&
        VideoDownloadService.isFirebaseStorageUrl(url);
  }

  /// Always false: a stream gets the connection to itself.
  ///
  /// Reported from production: a freshly published video -- the only one in
  /// no cache at all -- paused and resumed for its whole duration while every
  /// already-cached video played normally. Nothing failed and nothing was
  /// logged; the player was starved by concurrent downloads of the file it
  /// was streaming, one of them its own. `skipCache: true` removed that one,
  /// and warming the cache here would put it straight back under another
  /// name. The active video reaches the cache as somebody's neighbour,
  /// through the preload path, once the stream is healthy (see
  /// [markActivePlaybackStable]).
  ///
  /// Kept as a method rather than deleted so the decision stays visible at the
  /// call site, and so the guardrail can pin it.
  bool _shouldWarmCacheAfterStreamInit({
    required bool isPreload,
    required bool usedStreaming,
    required bool usedStreamFallback,
  }) {
    return false;
  }

  @visibleForTesting
  bool shouldForceFreshDownloadAfterPrimaryInitFailureForTests({
    required bool usedStreaming,
    required bool isPreload,
    required String url,
  }) {
    return _shouldForceFreshDownloadAfterPrimaryInitFailure(
      usedStreaming: usedStreaming,
      isPreload: isPreload,
      url: url,
    );
  }

  @visibleForTesting
  bool shouldWarmCacheAfterStreamInitForTests({
    required bool isPreload,
    required bool usedStreaming,
    required bool usedStreamFallback,
  }) => _shouldWarmCacheAfterStreamInit(
    isPreload: isPreload,
    usedStreaming: usedStreaming,
    usedStreamFallback: usedStreamFallback,
  );

  // ---------------------------------------------------------------------------
  // Controller initialization (CRITICAL PATH)
  // ---------------------------------------------------------------------------

  Future<CachedVideoPlayerPlus> initializeController(
    String contextKey,
    String url, {
    List<VideoSource> sources = const [],
    bool preferDownloadedFile = false,
    bool isPreload = false,
    bool autoPlay = false,
    String? activeUrl,
    String? recoveryFallbackFromSourceType,
    String? recoveryReason,
    bool preferSmallestSource = false,
  }) async {
    // Measurement runs in the background regardless (see `ensureWarm` right
    // above) and is never awaited here: on the first video of a session,
    // waiting for it used to hold up that one video's first frame by up to
    // 450ms for a result that, on anything but a fast reachability check,
    // rarely landed before the budget ran out anyway — the bootstrap tier
    // (`medium`, deliberately conservative) was the common outcome either
    // way. Picking immediately on that same safe default, and reconciling
    // once the real measurement lands for every video after the first, costs
    // nothing a real connection would have noticed and saves that wait on
    // every single cold start.
    _network.ensureWarm();

    final candidates = preferSmallestSource
        ? VideoSourceSelector.smallestFirstCandidates(
            fallbackUrl: url,
            sources: sources,
          )
        : VideoSourceSelector.prioritizedSources(
            fallbackUrl: url,
            sources: sources,
            adaptiveEnabled: _usesAdaptiveSelection,
            highBandwidth: _usesHighBandwidthSelection,
            lowBandwidthMaxHeight: _lowBandwidthMaxHeight,
          );

    if (candidates.isEmpty) {
      _setLoadState(contextKey, url, VideoLoadState.errorSource);
      return Future.error(Exception("Aucune source vidéo disponible"));
    }

    _setLoadState(contextKey, url, VideoLoadState.loading);
    _lruByContext.putIfAbsent(contextKey, () => LinkedHashMap());
    _initFuturesByContext.putIfAbsent(contextKey, () => {});
    _ui.ensureContext(contextKey);

    final lru = _lruByContext[contextKey]!;
    final futures = _initFuturesByContext[contextKey]!;

    String sourceTypeFor(VideoSource source) {
      final type = source.type?.toLowerCase().trim();
      return type == null || type.isEmpty ? 'mp4' : type;
    }

    Future<CachedVideoPlayerPlus> attempt(
      VideoSource candidate, {
      String? fallbackFromSourceType,
    }) async {
      final effectiveUrl = candidate.url;
      final sourceType = sourceTypeFor(candidate);
      final cacheKey = effectiveUrl;

      // 1) LRU hit
      if (lru.containsKey(cacheKey)) {
        final existing = lru.remove(cacheKey)!;
        final v = existing.controller.value;
        if (v.isInitialized && !v.hasError) {
          // disposeAllForContext removes the contextKey's map entries but
          // doesn't invalidate a map object a concurrent attempt() already
          // captured -- without this check, a context torn down mid-flight
          // could hand back an already-disposed controller here (dispose()
          // doesn't flip isInitialized/hasError). Same guard as the slow
          // path below.
          if (!_isContextActive(contextKey, lru, futures)) {
            throw const VideoInitCancelled('context_disposed_lru_hit');
          }
          lru[cacheKey] = existing;
          await _enforceLimit(contextKey, activeUrl: activeUrl);
          _setLoadState(contextKey, url, VideoLoadState.ready);
          if (autoPlay && !v.isPlaying && canStartPlayback(contextKey, url)) {
            await VideoObservabilityService.tryAutoplay(existing.controller.play);
          }
          return existing;
        }
        await safeDispose(existing);
        lru.remove(cacheKey);
      }

      // 2) Future en cours
      if (futures.containsKey(cacheKey)) {
        try {
          final player = await futures[cacheKey]!;
          final v = player.controller.value;
          if (v.isInitialized && !v.hasError) {
            if (!_isContextActive(contextKey, lru, futures)) {
              throw const VideoInitCancelled('context_disposed_future_hit');
            }
            lru[cacheKey] = player;
            await _enforceLimit(contextKey, activeUrl: activeUrl);
            _setLoadState(contextKey, url, VideoLoadState.ready);
            if (autoPlay && !v.isPlaying && canStartPlayback(contextKey, url)) {
              await VideoObservabilityService.tryAutoplay(player.controller.play);
            }
            return player;
          }
        } catch (error) {
          if (error is VideoInitCancelled) rethrow;
        }
        futures.remove(cacheKey);
        lru.remove(cacheKey);
      }

      Future<CachedVideoPlayerPlus> loadVideo() async {
        final stopwatch = Stopwatch()..start();
        bool usedCache = false;
        bool usedStreaming = false;
        bool usedStreamFallback = false;
        bool fallbackCacheHit = false;
        bool reusedInFlightDownload = false;
        File? file;
        Duration? primaryInitDuration;
        Duration? fallbackDownloadDuration;
        Duration? fallbackInitDuration;

        try {
          final timeout = isPreload ? _preloadTimeout : _activeTimeout;
          CachedVideoPlayerPlus player;

          if (kIsWeb) {
            player = CachedVideoPlayerPlus.networkUrl(Uri.parse(effectiveUrl));
          } else {
            file = await custom_cache.VideoCacheManager.getFileIfCached(
              effectiveUrl,
            );
            usedCache = file != null && await file.exists();

            if (usedCache && await file.exists()) {
              player = CachedVideoPlayerPlus.file(file);
            } else if (!isPreload) {
              if (preferDownloadedFile) {
                // On recovery after a stalled MP4 stream, prefer a local file
                // so we do not restart the same fragile network path again.
                final downloadResult = await _downloads.download(effectiveUrl);
                file = downloadResult.file;
                if (!await file.exists()) {
                  throw Exception("Fichier introuvable : $effectiveUrl");
                }
                player = CachedVideoPlayerPlus.file(file);
              } else {
                // Active playback: start immediately on the network stream.
                //
                // `skipCache: true` is the whole point. Left at its default,
                // CachedVideoPlayerPlus fires an unawaited downloadFile of the
                // *same* URL into its own private cache the moment it finds no
                // entry there, then streams that URL for playback. Two
                // transfers of identical bytes, and the one the user is
                // watching loses the race -- which is exactly the "pause /
                // reprise" loop reported on every freshly published video.
                //
                // That private cache is also invisible to VideoCacheManager,
                // so it was never purged and quietly held a second copy of
                // every video ever streamed. This app owns its cache: the
                // preload path fills it, VideoCacheManager purges it.
                usedStreaming = true;
                player = CachedVideoPlayerPlus.networkUrl(
                  Uri.parse(effectiveUrl),
                  skipCache: true,
                );
              }
            } else {
              // A preload prepares the *next* player the same way the active
              // one is prepared: it opens the stream and stops at "ready to
              // render".
              //
              // Downloading the whole file first bets that the transfer beats
              // the swipe, and adfoot-production's catalogue does not let
              // that bet be won — its heaviest ready video is 71 MB at
              // 10.6 Mb/s with no lighter rendition, against a preload
              // timeout of 8-12 s. The download could not finish, so the
              // preload failed, so the swipe landed on a cold start: 18
              // sessions for that video on 2026-08-24, 7 with
              // `timeToFirstFrameMs: null`. A stream init costs the header
              // and enough samples to render, whatever the file weighs.
              usedStreaming = true;
              player = CachedVideoPlayerPlus.networkUrl(
                Uri.parse(effectiveUrl),
                skipCache: true,
              );
            }
          }

          Future<void> initializePlayer(
            CachedVideoPlayerPlus target, {
            required String stage,
          }) async {
            await target.initialize().timeout(
              timeout,
              onTimeout: () {
                _setLoadState(contextKey, url, VideoLoadState.errorTimeout);
                throw TimeoutException("Init timeout ($stage) : $effectiveUrl");
              },
            );

            final v = target.controller.value;
            if (!v.isInitialized || v.hasError) {
              throw Exception("Init error ($stage) : $effectiveUrl");
            }
          }

          try {
            final primaryInitStopwatch = Stopwatch()..start();
            try {
              await initializePlayer(
                player,
                stage: usedStreaming ? "stream" : "initial",
              );
            } finally {
              primaryInitStopwatch.stop();
              primaryInitDuration = primaryInitStopwatch.elapsed;
            }
          } catch (streamError) {
            final canFallbackToDownloaded =
                !kIsWeb &&
                !isPreload &&
                VideoDownloadService.isFirebaseStorageUrl(effectiveUrl);
            if (!canFallbackToDownloaded) {
              await safeDispose(player);
              rethrow;
            }
            AppLogger.debug(
              "[VideoManager] Primary init failed, trying local fallback -> "
              "$effectiveUrl ($streamError)",
            );
            await safeDispose(player);
            final shouldForceFreshDownload =
                _shouldForceFreshDownloadAfterPrimaryInitFailure(
                  usedStreaming: usedStreaming,
                  isPreload: isPreload,
                  url: effectiveUrl,
                );
            if (shouldForceFreshDownload) {
              if (file != null) await VideoDownloadService.safeDeleteFile(file);
              await custom_cache.VideoCacheManager.removeCachedFile(effectiveUrl);
              file = null;
              fallbackCacheHit = false;
            } else {
              file = await custom_cache.VideoCacheManager.getFileIfCached(effectiveUrl);
              fallbackCacheHit = file != null && await file.exists();
            }
            if (!fallbackCacheHit) {
              final downloadResult = await _downloads.download(
                effectiveUrl,
                force: shouldForceFreshDownload,
              );
              file = downloadResult.file;
              fallbackDownloadDuration = downloadResult.duration;
              reusedInFlightDownload = downloadResult.reusedInFlight;
            } else {
              fallbackDownloadDuration = Duration.zero;
            }
            final fallbackFile = file;
            if (fallbackFile == null || !await fallbackFile.exists()) {
              throw Exception("Fallback file introuvable : $effectiveUrl");
            }
            player = CachedVideoPlayerPlus.file(fallbackFile);
            usedStreaming = false;
            usedCache = true;
            usedStreamFallback = true;
            final fallbackInitStopwatch = Stopwatch()..start();
            try {
              await initializePlayer(player, stage: "stream-fallback");
            } catch (_) {
              await safeDispose(player);
              rethrow;
            } finally {
              fallbackInitStopwatch.stop();
              fallbackInitDuration = fallbackInitStopwatch.elapsed;
            }
          }

          player.controller.setLooping(true);

          if (!_isContextActive(contextKey, lru, futures)) {
            await safeDispose(player);
            throw const VideoInitCancelled('context_disposed_before_attach');
          }

          lru[cacheKey] = player;
          await _enforceLimit(contextKey, activeUrl: activeUrl);

          if (!_isContextActive(contextKey, lru, futures)) {
            lru.remove(cacheKey);
            await safeDispose(player);
            throw const VideoInitCancelled('context_disposed_after_attach');
          }

          _setLoadState(contextKey, url, VideoLoadState.ready);

          // Which players are pulling bytes off the network, active or not.
          // A preloaded stream carries the flag with it: the moment the user
          // swipes onto it, it *is* the active stream, and the arbiter must
          // know that before releasing the whole-file warms behind it.
          _markStreaming(contextKey, cacheKey, isStreaming: usedStreaming);
          if (!isPreload && !usedStreaming) {
            _flushDeferredPreload(contextKey);
          }

          // The longest await of the three, and the one users reported: a
          // cold load finishing after they scrolled on, or left the app.
          if (autoPlay &&
              !player.controller.value.isPlaying &&
              canStartPlayback(contextKey, url)) {
            await VideoObservabilityService.tryAutoplay(player.controller.play);
          }

          stopwatch.stop();

          AppLogger.debug(
            "[VideoManager] Init ${isPreload ? 'preload' : 'active'} "
            "${kIsWeb ? 'web' : _playbackBranch(usedCache: usedCache, usedStreaming: usedStreaming, usedStreamFallback: usedStreamFallback)} "
            "in ${stopwatch.elapsedMilliseconds}ms -> $effectiveUrl "
            "(recovery=$recoveryReason primary=${primaryInitDuration?.inMilliseconds} "
            "fallbackDownload=${fallbackDownloadDuration?.inMilliseconds} "
            "fallbackInit=${fallbackInitDuration?.inMilliseconds} "
            "fallbackCacheHit=$fallbackCacheHit reuseDownload=$reusedInFlightDownload)",
          );

          _registerMetric(
            VideoMetricEvent(
              type: VideoMetricType.initSuccess,
              url: effectiveUrl,
              isPreload: isPreload,
              contextKey: contextKey,
              duration: stopwatch.elapsed,
              usedCache: usedCache,
              sourceType: sourceType,
              sourceQuality: candidate.quality,
              sourceHeight: candidate.height,
              sourceBitrate: candidate.bitrate,
              playbackBranch: _playbackBranch(
                usedCache: usedCache,
                usedStreaming: usedStreaming,
                usedStreamFallback: usedStreamFallback,
              ),
              usedStreaming: usedStreaming,
              usedStreamFallback: usedStreamFallback,
              fallbackFromSourceType: fallbackFromSourceType,
              recoveryReason: recoveryReason,
              primaryInitDuration: primaryInitDuration,
              fallbackDownloadDuration: fallbackDownloadDuration,
              fallbackInitDuration: fallbackInitDuration,
              fallbackCacheHit: usedStreamFallback ? fallbackCacheHit : null,
              reusedInFlightDownload: usedStreamFallback
                  ? reusedInFlightDownload
                  : null,
            ),
          );

          if (_shouldWarmCacheAfterStreamInit(
            isPreload: isPreload,
            usedStreaming: usedStreaming,
            usedStreamFallback: usedStreamFallback,
          )) {
            unawaited(
              _downloads.warmCacheAfterPlaybackStabilizes(effectiveUrl),
            );
          }

          unawaited(_downloads.checkCacheSizeThrottled());
          return player;
        } catch (e, st) {
          // Whatever happens next, nothing is streaming this URL any more:
          // leaving the mark set would suppress this context's preloads for
          // good.
          _markStreaming(contextKey, cacheKey, isStreaming: false);

          if (e is VideoInitCancelled) {
            lru.remove(cacheKey);
            return Future.error(e);
          }
          AppLogger.debug("❌ Video init error $effectiveUrl: $e\n$st");

          if (!kIsWeb && file != null) {
            unawaited(VideoDownloadService.safeDeleteFile(file));
          }

          _setLoadState(contextKey, url, VideoLoadState.errorSource);
          lru.remove(cacheKey);

          _registerMetric(
            VideoMetricEvent(
              type: VideoMetricType.initError,
              url: effectiveUrl,
              isPreload: isPreload,
              contextKey: contextKey,
              error: e,
              sourceType: sourceType,
              sourceQuality: candidate.quality,
              sourceHeight: candidate.height,
              sourceBitrate: candidate.bitrate,
              playbackBranch: _playbackBranch(
                usedCache: usedCache,
                usedStreaming: usedStreaming,
                usedStreamFallback: usedStreamFallback,
              ),
              recoveryReason: recoveryReason,
              primaryInitDuration: primaryInitDuration,
              fallbackDownloadDuration: fallbackDownloadDuration,
              fallbackInitDuration: fallbackInitDuration,
              fallbackCacheHit: usedStreamFallback ? fallbackCacheHit : null,
              reusedInFlightDownload: usedStreamFallback
                  ? reusedInFlightDownload
                  : null,
            ),
          );

          return Future.error(e);
        }
      }

      // 3) Concurrency limit — bounded, and abandoned if the context goes
      // away while we are queued (nobody is left to watch the result).
      Future<CachedVideoPlayerPlus> queueThenLoad() async {
        // The video on screen never queues; only a preload does.
        //
        // [_maxConcurrentInits] keeps *background* work off the connection,
        // and the video the user is looking at is not background work. Both
        // used this queue: adfoot-production, 2026-08-23 17:21, a 1080p video
        // reported `loadState: "loading"` for 25 s with no init error,
        // because nothing had failed -- it had not started. The wait allows
        // 20 s and spent them, and the 12 s activeTimeout only begins after.
        //
        // An active init still *takes* a slot, so preloads keep backing off
        // for it. It simply never waits for one -- and a preload the user
        // swipes onto stops waiting too, the moment it is claimed.
        if (isPreload) {
          final slotDeadline = DateTime.now().add(_initSlotWaitTimeout);
          while (_activeInits >= _maxConcurrentInits) {
            if (!_isContextActive(contextKey, lru, futures)) {
              throw const VideoInitCancelled(
                'context_disposed_waiting_for_slot',
              );
            }
            // The user swiped onto this one while it waited: no longer
            // background work, which is all this queue holds back.
            if (_activeInitClaims.isClaimed(contextKey, cacheKey)) {
              AppLogger.debug(
                '[VideoManager] Preload claimed by the active request; '
                'skipping the slot wait -> $effectiveUrl',
              );
              break;
            }
            if (!DateTime.now().isBefore(slotDeadline)) {
              AppLogger.debug(
                '[VideoManager] Init slot wait expired after '
                '${_initSlotWaitTimeout.inSeconds}s (active=$_activeInits, '
                'max=$_maxConcurrentInits); proceeding anyway -> $effectiveUrl',
              );
              break;
            }
            await Future.delayed(_initSlotPollInterval);
          }
        }

        _activeInits++;
        try {
          return await loadVideo();
        } finally {
          _activeInits--;
        }
      }

      // The URL is claimed *before* the queue, not after it.
      //
      // Two callers ask for the active video at the same moment — the
      // orchestrator, from `onIndexChanged`, and the tile itself, from
      // `_attachOrInitialize`. The wait for a slot used to sit between the
      // check at (2) and this registration, with an `await` in it: both
      // callers found nothing registered, both blocked, and both started a
      // player when a slot freed. The second one's `lru[cacheKey] = player`
      // overwrote the first, leaving a native player reachable from no map at
      // all — never disposed, holding a MediaCodec instance for the rest of
      // the session. Putting the wait inside `queueThenLoad` makes the call
      // return its future synchronously, so nothing can interleave here.
      final future = queueThenLoad();
      futures[cacheKey] = future;

      try {
        final result = await future;
        futures.remove(cacheKey);
        return result;
      } catch (e) {
        futures.remove(cacheKey);
        lru.remove(cacheKey);
        rethrow;
      }
    }

    VideoLoadState? lastErrorState;
    Object? lastError;
    String? fallbackFromSourceType = recoveryFallbackFromSourceType;

    for (final candidate in candidates) {
      final effectiveUrl = candidate.url;
      _setResolvedUrl(contextKey, url, effectiveUrl);

      // Claimed here, before `attempt` can await anything, and released
      // whichever way this candidate ends. See [ActiveInitRegistry].
      if (!isPreload) {
        _activeInitClaims.claim(contextKey, effectiveUrl);
      }

      try {
        final player = await attempt(
          candidate,
          fallbackFromSourceType: fallbackFromSourceType,
        );
        _setLoadState(contextKey, url, VideoLoadState.ready);
        return player;
      } on VideoInitCancelled {
        return Future.error(const VideoInitCancelled('context_disposed'));
      } on TimeoutException catch (e) {
        lastErrorState = VideoLoadState.errorTimeout;
        lastError = e;
        fallbackFromSourceType ??= sourceTypeFor(candidate);
        _setLoadState(contextKey, url, VideoLoadState.loading);
      } catch (e) {
        lastErrorState = VideoLoadState.errorSource;
        lastError = e;
        fallbackFromSourceType ??= sourceTypeFor(candidate);
        _setLoadState(contextKey, url, VideoLoadState.loading);
      } finally {
        if (!isPreload) {
          _activeInitClaims.release(contextKey, effectiveUrl);
        }
      }
    }

    _setLoadState(
      contextKey,
      url,
      lastErrorState ?? VideoLoadState.errorSource,
    );

    return Future.error(
      lastError ?? Exception("Aucune source vidéo disponible"),
    );
  }

  // ---------------------------------------------------------------------------
  // LRU enforce
  // ---------------------------------------------------------------------------

  Future<void> _enforceLimit(String contextKey, {String? activeUrl}) async {
    final lru = _lruByContext[contextKey];
    if (lru == null) return;
    final resolvedActive = activeUrl != null
        ? _resolveKey(contextKey, activeUrl)
        : null;

    while (lru.length > _maxActive) {
      final oldestKey = lru.keys.firstWhere(
        (k) => k != resolvedActive,
        orElse: () => '',
      );
      if (oldestKey.isEmpty) break;
      if (!await _releaseController(contextKey, oldestKey)) break;
    }

    await _enforceGlobalLimit(contextKey, resolvedActive);
  }

  /// Total initialised native players, across every context.
  int get _totalActiveControllers =>
      _lruByContext.values.fold(0, (sum, lru) => sum + lru.length);

  /// Brings the whole app back under [_globalMaxActive].
  ///
  /// [_maxActive] is a *per-context* budget, and contexts are not exclusive:
  /// pushing a publisher's profile over the feed leaves `home` holding all of
  /// its controllers while `profile:<uid>` starts building its own. Two
  /// budgets, one pool of hardware decoders -- and that pool is neither per
  /// context nor per app.
  ///
  /// A context nobody is looking at gives its decoders back first, oldest use
  /// first, because it is only holding them on the chance the user comes back
  /// to it. Coming back costs a local file open: the neighbours are already on
  /// disk, put there by the preload path.
  Future<void> _enforceGlobalLimit(
    String focusedContextKey,
    String? keepResolvedUrl,
  ) async {
    if (_totalActiveControllers <= _globalMaxActive) return;

    final orderedContexts = <String>[
      ..._lruByContext.keys.where((key) => key != focusedContextKey),
      focusedContextKey,
    ];

    for (final contextKey in orderedContexts) {
      final lru = _lruByContext[contextKey];
      if (lru == null || lru.isEmpty) continue;

      while (_totalActiveControllers > _globalMaxActive && lru.isNotEmpty) {
        final isFocused = contextKey == focusedContextKey;
        final oldestKey = lru.keys.firstWhere(
          (key) => !(isFocused && key == keepResolvedUrl),
          orElse: () => '',
        );
        if (oldestKey.isEmpty) break;
        if (!await _releaseController(contextKey, oldestKey)) break;

        AppLogger.debug(
          '[VideoManager] Released $oldestKey from $contextKey for the '
          'app-wide decoder budget (focused=$focusedContextKey)',
        );
      }
    }
  }

  /// Disposes one controller and forgets everything that pointed at it.
  ///
  /// Returns false when there was nothing to release, so the callers' loops
  /// cannot spin.
  Future<bool> _releaseController(String contextKey, String resolvedKey) async {
    final player = _lruByContext[contextKey]?.remove(resolvedKey);
    if (player == null) return false;

    await safePause(player);
    await safeDispose(player);

    _initFuturesByContext[contextKey]?.remove(resolvedKey);
    _markStreaming(contextKey, resolvedKey, isStreaming: false);

    for (final original in _originalUrlsForResolved(contextKey, resolvedKey)) {
      _removeUiTracking(contextKey, original);
    }

    AppLogger.debug("[VideoManager] Disposed LRU controller: $resolvedKey");
    return true;
  }

  // ---------------------------------------------------------------------------
  // Public helpers
  // ---------------------------------------------------------------------------

  Future<void> preloadSurrounding(
    String contextKey,
    List<Video> videos,
    int index, {
    String? activeUrl,
    bool preferForward = true,
  }) async {
    _network.ensureWarm();
    final radius = _preloadRadius;
    if (radius <= 0) return;

    // While the visible video is still pulling its own bytes off the network,
    // the request is held in two stages. Nothing starts until it renders --
    // firing whole-file warms alongside a live stream is what turned a freshly
    // published video into a pause/resume loop for its entire duration -- then
    // the next player is released alone, and the warms go on waiting for a
    // healthy stream (markActivePlaybackStable).
    //
    // The first frame and this call race: a video promoted from a preload has
    // already rendered by the time this runs. Reading the recorded answer
    // rather than waiting to be told is what makes the order irrelevant, and
    // what keeps the chain going at scroll speed.
    final resolvedActive = activeUrl == null || activeUrl.trim().isEmpty
        ? null
        : _resolveKey(contextKey, activeUrl);
    if (_isStreamingUrl(contextKey, resolvedActive)) {
      _bandwidth.defer(
        contextKey,
        DeferredPreloadRequest(
          videos: videos,
          index: index,
          preferForward: preferForward,
          activeUrl: activeUrl,
        ),
      );

      if (_bandwidth.hasRendered(contextKey, resolvedActive)) {
        _releaseDeferredPlayers(contextKey);
      }
      return;
    }
    _bandwidth.clearDeferred(contextKey);

    _preloads.scheduleAround(
      contextKey: contextKey,
      videos: videos,
      index: index,
      radius: radius,
      activeUrl: activeUrl,
      preferForward: preferForward,
    );
  }

  @visibleForTesting
  Duration preloadPositionDelayForTests(int preloadPosition) =>
      _preloads.delayForPosition(preloadPosition);

  @visibleForTesting
  List<int> preloadOrderForTests({
    required int totalVideos,
    required int index,
    required int radius,
    bool preferForward = true,
  }) {
    return _preloads.orderAround(
      totalVideos: totalVideos,
      index: index,
      radius: radius,
      preferForward: preferForward,
    );
  }

  CachedVideoPlayerPlus? getController(String contextKey, String url) {
    final resolved = _resolveKey(contextKey, url);
    final player = _lruByContext[contextKey]?[resolved];
    if (player == null) return null;
    try {
      final v = player.controller.value;
      if (!v.isInitialized || v.hasError) return null;
      return player;
    } catch (_) {
      return null;
    }
  }

  VideoLoadState? getLoadState(String contextKey, String url) =>
      _ui.loadState(contextKey, url);

  ValueListenable<int> watchVideoUi(String contextKey, String url) =>
      _ui.watch(contextKey, url);

  void unwatchVideoUi(String contextKey, String url) =>
      _ui.unwatch(contextKey, url);

  List<String> activeOriginalUrlsForContext(String contextKey) {
    final lru = _lruByContext[contextKey];
    if (lru == null || lru.isEmpty) return const [];
    return _ui.originalUrlsAmong(contextKey, lru.keys.toSet());
  }

  /// Où chaque vidéo en était, pour qu'un lecteur reconstruit reprenne là
  /// plutôt qu'à 0:00. Les règles sont dans [ResumePositionStore].
  final ResumePositionStore _resume = ResumePositionStore();

  void rememberResumePosition(
    String contextKey,
    String url, {
    required Duration position,
    required Duration duration,
  }) => _resume.remember(
    contextKey,
    url,
    position: position,
    duration: duration,
  );

  Duration? resumePositionFor(String contextKey, String url) =>
      _resume.positionFor(contextKey, url);

  void forgetResumePosition(String contextKey, String url) =>
      _resume.forget(contextKey, url);

  /// Le manager est un singleton : sans cela, un test hériterait des
  /// positions du précédent.
  @visibleForTesting
  void clearResumePositionsForTests() => _resume.clear();

  /// Who may *start* a video, and when. See [PlaybackGate] for the reasoning.
  final PlaybackGate _gate = PlaybackGate();

  bool get isAppResumed => _gate.isAppResumed;

  /// Backgrounding pauses everything held here, not only the video on screen:
  /// a preloaded or recovering controller has no widget watching it. Nothing
  /// is resumed on the way back -- the widget restarts what is visible.
  Future<void> setAppResumed(bool resumed) async {
    if (!_gate.setAppResumed(resumed)) return;
    if (!resumed) await pauseEverything();
  }

  Future<void> pauseEverything() async {
    final contexts = _lruByContext.keys.toList(growable: false);
    if (contexts.isEmpty) return;
    await Future.wait(contexts.map(pauseAll));
  }

  bool canStartPlayback(String contextKey, String url) =>
      _gate.canStart(contextKey, url);

  @visibleForTesting
  void resetPlaybackGateForTests() => _gate.reset();

  Future<void> pauseAllExcept(String contextKey, String? keepUrl) async {
    // The callers of this method are exactly the two places that decide which
    // video owns the screen, so this is where focus is known.
    _gate.setFocus(contextKey, keepUrl);

    final lru = _lruByContext[contextKey] ?? {};
    final resolvedKeep = keepUrl != null
        ? _resolveKey(contextKey, keepUrl)
        : null;

    final pauses = <Future<void>>[];
    for (final entry in lru.entries.toList()) {
      if (entry.key == resolvedKeep) continue;
      // Pausing a controller ends whatever it was pulling off the network, so
      // it no longer competes with anything. Leaving the mark set kept a video
      // the user had already scrolled past counted as an active stream, and
      // this runs on every index change -- the exact moment the previous
      // video stops being one.
      _markStreaming(contextKey, entry.key, isStreaming: false);
      bool isInitialized = false;
      try {
        isInitialized = entry.value.controller.value.isInitialized;
      } catch (_) {
        isInitialized = false;
      }
      if (isInitialized) {
        // Collected rather than awaited in place: every page change waits on
        // this before the next video may start, and the pauses are
        // independent of one another.
        pauses.add(safePause(entry.value));
      }
    }

    if (pauses.isNotEmpty) {
      await Future.wait(pauses);
    }
  }

  /// Pauses every controller this context currently holds.
  ///
  /// The snapshot is not a nicety. Iterating `lru.values` directly means
  /// holding a live view of the map across an `await`, and this map is
  /// written from four other places while that await is suspended:
  /// `attempt()` inserts on success and removes on failure, `_enforceLimit`
  /// evicts, `disposeUrls` removes. adfoot-production logged the collision
  /// twice on 2026-08-22 alone —
  /// `Concurrent modification during iteration: _Map len:4` at
  /// `VideoManager.pauseAll` — and because the throw escapes an unawaited
  /// call it lands in `runZonedGuarded`, which books it in Crashlytics as a
  /// **fatal** crash of an app that had merely paused a video.
  ///
  /// The pauses also run together rather than one after another: this sits on
  /// the critical path of every page change, and eight sequential round trips
  /// to the platform channel are eight frames the next video does not get.
  Future<void> pauseAll(String contextKey) async {
    final players = _lruByContext[contextKey]?.values.toList(growable: false);
    if (players == null || players.isEmpty) return;
    await Future.wait(players.map(safePause));
  }

  /// Frees every native player this context holds except the one on screen.
  ///
  /// Pausing a controller does not give its MediaCodec instance back; only
  /// disposing does. Contexts are independent and a context is *not* torn
  /// down when a route is pushed over it, so opening a publisher's profile
  /// from the feed stacks a second [_maxActive] budget on the first. See
  /// [_globalMaxActive] for what production made of that.
  ///
  /// The controller left alive is the one being watched, so coming back to
  /// this feed resumes instantly. Its neighbours return through the preload
  /// path from the disk cache they already filled, which is a local file
  /// open, not a download.
  Future<void> releaseControllersExcept(
    String contextKey,
    String? keepUrl,
  ) async {
    final lru = _lruByContext[contextKey];
    if (lru == null || lru.isEmpty) return;

    final trimmedKeep = keepUrl?.trim();
    final resolvedKeep = trimmedKeep == null || trimmedKeep.isEmpty
        ? null
        : _resolveKey(contextKey, trimmedKeep);

    final doomed = lru.keys
        .where((key) => key != resolvedKeep)
        .toList(growable: false);
    if (doomed.isEmpty) return;

    await Future.wait(
      doomed.map((key) async {
        final player = lru.remove(key);
        if (player == null) return;
        await safePause(player);
        await safeDispose(player);
      }),
    );

    for (final key in doomed) {
      _initFuturesByContext[contextKey]?.remove(key);
      _markStreaming(contextKey, key, isStreaming: false);
      for (final original in _originalUrlsForResolved(contextKey, key)) {
        _removeUiTracking(contextKey, original);
      }
    }

    AppLogger.debug(
      '[VideoManager] Released ${doomed.length} controller(s) in $contextKey, '
      'kept ${resolvedKeep ?? 'none'}',
    );
  }

  Future<void> disposeAllForContext(String contextKey) async {
    final lru = _lruByContext.remove(contextKey);
    if (lru != null) {
      // Detaching the map from _lruByContext stops new controllers being
      // added (attempt() re-checks _isContextActive before it inserts), but
      // an in-flight attempt that already captured this same map still
      // *removes* from it on failure. Iterating it live across the awaits
      // below is the same concurrent-modification hazard pauseAll was
      // crashing on, so take the snapshot here too, and tear the controllers
      // down together instead of one round trip at a time.
      final players = lru.values.toList(growable: false);
      lru.clear();
      await Future.wait(
        players.map((player) async {
          await safePause(player);
          await safeDispose(player);
        }),
      );
    }
    _initFuturesByContext.remove(contextKey);
    _activeInitClaims.forgetContext(contextKey);
    _ui.forgetContext(contextKey);
    _preloads.forgetContext(contextKey);
    _bandwidth.forgetContext(contextKey);
  }

  Future<void> disposeUrls(String contextKey, List<String> urls) async {
    final lru = _lruByContext[contextKey];
    if (lru == null) return;

    for (final url in urls) {
      final resolved = _resolveKey(contextKey, url);
      final player = lru.remove(resolved);

      if (player != null) {
        await safePause(player);
        await safeDispose(player);
      }

      _initFuturesByContext[contextKey]?.remove(resolved);
      _markStreaming(contextKey, resolved, isStreaming: false);
      _removeUiTracking(contextKey, url);
    }

    _flushDeferredPreload(contextKey);
  }

  Future<void> safePause(CachedVideoPlayerPlus player) async {
    try {
      final c = player.controller;
      if (c.value.isInitialized && c.value.isPlaying) {
        await c.pause();
      }
    } catch (_) {}
  }

  Future<void> safeDispose(CachedVideoPlayerPlus player) async {
    // Marked *before* the await: a holder that checks while dispose() is in
    // flight must be told no, not yes.
    _lifetimes.markReleased(player);
    try {
      await player.dispose();
    } catch (_) {}
  }
}
