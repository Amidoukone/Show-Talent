// ignore_for_file: use_build_context_synchronously

import 'dart:async';
import 'package:adfoot/widgets/ad_dialogs.dart';

import 'package:cached_video_player_plus/cached_video_player_plus.dart';
import 'package:flutter/foundation.dart' show ValueListenable, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:get/get.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:video_player/video_player.dart';
import 'package:share_plus/share_plus.dart';

import 'package:adfoot/controller/favorite_controller.dart';
import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/widgets/ad_feedback.dart';
import 'package:adfoot/controller/follow_controller.dart';
import 'package:adfoot/utils/football_vocabulary_labels.dart';
import 'package:adfoot/screens/add_video.dart';
import 'package:adfoot/screens/profile_screen.dart';
import 'package:adfoot/screens/success_toast.dart';
import 'package:adfoot/services/feed_playback_metrics_service.dart';
import 'package:adfoot/services/video_observability_service.dart';
import 'package:adfoot/theme/ad_colors.dart';
import 'package:adfoot/theme/ad_tokens.dart';
import 'package:adfoot/utils/video_cache_manager.dart' as custom_cache;
import 'package:adfoot/utils/video_share_links.dart';
import 'package:adfoot/utils/publisher_headline.dart';
import 'package:adfoot/utils/video_ui_strings.dart';
import 'package:adfoot/videos/domain/video_action_runner.dart';
import 'package:adfoot/widgets/tiktok_video_player.dart';
import 'package:adfoot/models/video.dart';
import 'package:adfoot/controller/video_controller.dart';
import 'package:adfoot/controller/user_controller.dart';
import 'package:adfoot/widgets/favorite_player_sheet.dart';
import 'package:adfoot/widgets/video_action_rail.dart';
import 'package:adfoot/widgets/video_metadata_overlay.dart';
import 'package:adfoot/widgets/video_share_sheet.dart';
import 'package:adfoot/services/app_logger.dart';
import 'package:adfoot/videos/data/watched_video_store.dart';
import 'package:adfoot/videos/domain/video_init_cancelled.dart';
import 'package:adfoot/videos/video_manager.dart';

part 'smart_video_player_sheets.dart';

class SmartVideoPlayer extends StatefulWidget {
  final CachedVideoPlayerPlus? player;
  final Video video;
  final VideoController videoController;
  final UserController userController;
  final FollowController followController;
  final String contextKey;
  final String videoUrl;
  final int currentIndex;
  final bool enableTapToPlay;
  final bool autoPlay;
  final bool showControls;
  final bool showProgressBar;
  final bool showDeleteAction;
  final bool showProfileAction;
  final Future<bool> Function()? onRefreshRequested;

  const SmartVideoPlayer({
    super.key,
    required this.player,
    required this.video,
    required this.videoController,
    required this.userController,
    required this.followController,
    required this.contextKey,
    required this.videoUrl,
    required this.currentIndex,
    required this.enableTapToPlay,
    required this.autoPlay,
    required this.showControls,
    this.showProgressBar = false,
    this.showDeleteAction = true,
    this.showProfileAction = true,
    this.onRefreshRequested,
  });

  @override
  State<SmartVideoPlayer> createState() => _SmartVideoPlayerState();
}

class _SmartVideoPlayerState extends State<SmartVideoPlayer>
    with WidgetsBindingObserver {
  late final VideoManager _videoManager;
  late final ValueNotifier<bool> _showPlayIcon;
  late ValueListenable<int> _videoUiSignal;

  CachedVideoPlayerPlus? _player;
  VideoPlayerController? get _ctrl => _player?.controller;

  bool _hasFirstFrame = false;
  int _attachToken = 0;

  late VideoController _vc;
  Worker? _indexWorker;

  AppLifecycleState _appState = AppLifecycleState.resumed;
  bool _isTryingToPlay = false;
  bool _wakelockOn = false;
  bool _isDisposed = false;

  /// Every video action, and the six cross-cutting concerns they all share.
  ///
  /// This replaced seven booleans and a queue field, each maintained by hand
  /// in its own `setState` pair.
  late final VideoActionRunner _actions;

  Timer? _playDebounceTimer;
  static const Duration _playDebounce = Duration(milliseconds: 120);

  /// How close to the start still counts as "has not played yet".
  ///
  /// A freshly initialized controller does not always report exactly zero --
  /// it reports the first decoded sample. Testing for `Duration.zero` would
  /// make the restore fire or not depending on where the first keyframe sits.
  static const Duration _resumeSeekEpsilon = Duration(milliseconds: 500);

  Timer? _stallTimer;
  Timer? _firstFrameTimer;
  Duration _lastKnownPos = Duration.zero;
  int _stallStrikes = 0;
  int _bufferingStrikes = 0;
  static const Duration _stallCheckInterval = Duration(milliseconds: 700);
  static const int _stallMaxStrikesBeforeReload = 4;

  /// How long a picture may take, and how long it may keep buffering before
  /// one — both read from the measured connection, never from a constant.
  ///
  /// These two were the last fixed budgets in the playback path: 6 s to the
  /// first frame and ~5.6 s of buffering, on every tier, while the init
  /// deadline beside them already stretched from 12 s to 15 s for a slow
  /// link. A weak connection therefore finished a legitimate init, began
  /// filling its buffer, and was torn down mid-download by a watchdog that
  /// had never been told the link was slow — three times, since that is the
  /// automatic recovery budget, each attempt discarding the bytes the last
  /// one had fetched. The slower the connection, the more certain the
  /// failure, and the user was shown a playback error for a video that was
  /// arriving perfectly well.
  ///
  /// Read at the moment each watchdog is armed, so a tier re-measured
  /// mid-session (a Wi-Fi handover, a train tunnel) applies to the very next
  /// video rather than the next launch. See [VideoNetworkTuning].
  Duration get _firstFrameTimeout =>
      _videoManager.playbackTuning.firstFrameTimeout;

  int get _bufferingMaxStrikesBeforeReload =>
      _videoManager.playbackTuning.bufferingStrikesBeforeReload;

  /// Consecutive watchdog ticks where playback advanced without buffering.
  ///
  /// VideoManager holds this context's preloads — full file downloads — back
  /// while the visible video is still streaming, so that the clip on screen
  /// gets the connection to itself. Something has to tell it when the stream
  /// is healthy enough to share, and the stall watchdog is already sampling
  /// exactly that, every 700ms.
  ///
  /// Three clean ticks is ~2.1s of real playback. It was five (~3.5s), chosen
  /// when the tier detection reported every device as `high` and the deferral
  /// was the only thing standing between a stream and its neighbours' full
  /// downloads. Now that a slow link is actually classified as one — and gets
  /// `preloadRadius: 0`, so it defers nothing because it preloads nothing —
  /// the window only has to outlast the opening seconds of a stream, not
  /// stand in for the bandwidth measurement. Shortening it is what lets a
  /// second swipe land on a cached neighbour instead of another cold stream,
  /// which is the whole difference between this feed and a fast one.
  int _smoothPlaybackTicks = 0;
  bool _reportedPlaybackStable = false;
  static const int _smoothTicksBeforeStable = 3;

  /// Whether this tile has already told the manager it rendered.
  ///
  /// One report per attached player: the first frame happens once, and the
  /// release it triggers must not be re-asked for on every tick after it.
  bool _reportedFirstFrame = false;

  bool _isRecovering = false;

  /// How many times playback may be rebuilt automatically before the player
  /// stops trying and hands the decision back to the user.
  ///
  /// Every automatic recovery path — the first-frame watchdog (6s), the stall
  /// watchdog (~3s), the buffering watchdog, a runtime value error — ends in
  /// [_purgeAndReloadController], which re-arms the very watchdog that fired
  /// it. Nothing counted the attempts, so a source that can never render a
  /// first frame (a Storage object deleted behind a still-listed document, a
  /// codec the device cannot decode, a captive-portal network) looped
  /// forever: dispose the controller, re-download the whole file, log a
  /// `logPlaybackRetry` callable, wait 6s, repeat — for as long as the video
  /// stayed on screen. The user watched a spinner that could not end while
  /// the phone burned battery, mobile data and Cloud Functions quota.
  ///
  /// Three attempts covers the failures that are genuinely transient (a
  /// stalled stream, a half-written cache file). Past that, the honest answer
  /// is the error overlay, whose "Réessayer" resets this budget — a retry the
  /// user asked for is not a retry loop.
  static const int _maxAutomaticRecoveries = 3;
  int _automaticRecoveryAttempts = 0;
  bool _automaticRecoveryExhausted = false;
  late final FeedPlaybackMetricsLogger _playbackMetricsLogger;
  late final VideoObservabilityService _observability;
  FeedPlaybackSessionTracker? _playbackSession;


  // ---------------------------------------------------------------------------
  // LIFECYCLE
  // ---------------------------------------------------------------------------

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    _videoManager = VideoManager();
    _playbackMetricsLogger = FeedPlaybackMetricsLogger();
    _observability = VideoObservabilityService.instance;
    _showPlayIcon = ValueNotifier<bool>(true);
    _videoUiSignal = _videoManager.watchVideoUi(
      widget.contextKey,
      widget.videoUrl,
    );

    _vc = widget.videoController;
    _actions = VideoActionRunner(
      videoController: _vc,
      followController: widget.followController,
    )..addListener(_onActionsChanged);
    _bindIndexWorker();

    final isOpeningTile = _vc.currentIndex.value == widget.currentIndex;
    if (isOpeningTile) {
      // The clock for time-to-first-frame starts here, for this tile only.
      //
      // `_scheduleMaybePlay` starts it everywhere else, and `ever(currentIndex)`
      // is what calls it — but the tile a feed *opens* on never sees that
      // worker fire, because the value is already the one it is waiting for.
      // Its session was therefore created at the end of `_attachOrInitialize`,
      // by which time the picture was on screen and the tracker recorded the
      // first frame on the spot.
      //
      // adfoot-production, every session logged up to 2026-08-23 01:43:27:
      // `timeToFirstFrameMs: 0`, `hadFirstFrame: true` — including the ones
      // sitting next to `loadState: "errorTimeout"` and eighteen taps on
      // "Réessayer". A cold start is precisely the case the number is asked
      // about, and it was the one case it could not see.
      _ensurePlaybackSession();
    }

    if (widget.player != null) {
      _bindPlayer(widget.player);
    } else if (isOpeningTile) {
      unawaited(_attachOrInitialize());
    }
  }

  @override
  void dispose() {
    _finishPlaybackSession(endReason: 'dispose');
    _isDisposed = true;
    WidgetsBinding.instance.removeObserver(this);

    try {
      _indexWorker?.dispose();
    } catch (_) {}

    _videoManager.unwatchVideoUi(widget.contextKey, widget.videoUrl);
    _actions
      ..removeListener(_onActionsChanged)
      ..dispose();
    _detachListener(_ctrl);
    _showPlayIcon.dispose();
    _playDebounceTimer?.cancel();
    _stopFirstFrameWatchdog();
    _stopStallWatchdog();
    unawaited(_setWakelock(false));

    super.dispose();
  }

  @override
  void deactivate() {
    _finishPlaybackSession(endReason: 'deactivate');
    _becomePassive();
    unawaited(_setWakelock(false));
    super.deactivate();
  }

  @override
  void didUpdateWidget(covariant SmartVideoPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (!identical(oldWidget.videoController, widget.videoController)) {
      _vc = widget.videoController;
      _indexWorker?.dispose();
      _bindIndexWorker();
    }

    if (oldWidget.contextKey != widget.contextKey ||
        oldWidget.videoUrl != widget.videoUrl) {
      _videoManager.unwatchVideoUi(oldWidget.contextKey, oldWidget.videoUrl);
      _videoUiSignal = _videoManager.watchVideoUi(
        widget.contextKey,
        widget.videoUrl,
      );
    }

    final videoChanged =
        oldWidget.videoUrl != widget.videoUrl ||
        oldWidget.video.id != widget.video.id;
    final incomingPlayerChanged = !identical(oldWidget.player, widget.player);

    if (videoChanged) {
      _finishPlaybackSession(endReason: 'video_changed');
      _detachListener(_ctrl);
      _player = null;
      _hasFirstFrame = false;
      // A recycled tile must not inherit the previous video's failures.
      _resetAutomaticRecoveryBudget();
      _stopFirstFrameWatchdog();
      _stopStallWatchdog();

      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _isDisposed) return;
        if (widget.player != null) {
          _bindPlayer(widget.player);
          return;
        }
        if (_vc.currentIndex.value == widget.currentIndex) {
          unawaited(_attachOrInitialize());
        }
      });
      return;
    }

    if (incomingPlayerChanged &&
        widget.player != null &&
        !identical(widget.player, _player)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _isDisposed) return;
        _bindPlayer(widget.player);
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appState = state;
    if (!mounted || _isDisposed) return;

    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      _becomePassive();
    } else if (state == AppLifecycleState.resumed) {
      if (_isActuallyVisible() &&
          (_vc.currentIndex.value == widget.currentIndex)) {
        _scheduleMaybePlay();
      }
    }
  }

  // ---------------------------------------------------------------------------
  // PLAYER ATTACH / INIT
  // ---------------------------------------------------------------------------

  Future<void> _attachOrInitialize({
    CachedVideoPlayerPlus? reuse,
    bool preferDownloadedFile = false,
    String? recoveryReason,
    bool preferSmallestSource = false,
  }) async {
    final localToken = ++_attachToken;
    final resolvedUrl = _videoManager.getResolvedUrl(
      widget.contextKey,
      widget.videoUrl,
    );
    final canReuseExisting = _videoManager.shouldReuseControllerForRequest(
      originalUrl: widget.videoUrl,
      resolvedUrl: resolvedUrl,
      sources: widget.video.sources,
      isPreload: false,
    );

    CachedVideoPlayerPlus? p;
    if (canReuseExisting) {
      p =
          reuse ??
          _videoManager.getController(widget.contextKey, widget.videoUrl);
    } else {
      AppLogger.debug(
        '[SmartVideoPlayer] skipping reused controller to refresh active source '
        'for ${widget.video.id} (resolved=${resolvedUrl ?? widget.videoUrl})',
      );
    }

    if (p == null) {
      try {
        p = await _videoManager.initializeController(
          widget.contextKey,
          widget.videoUrl,
          sources: widget.video.sources,
          preferDownloadedFile: preferDownloadedFile,
          autoPlay: false,
          activeUrl: widget.videoUrl,
          recoveryReason: recoveryReason,
          preferSmallestSource: preferSmallestSource,
        );
      } on VideoInitCancelled catch (e) {
        // Un defilement, pas une panne.
        //
        // `VideoManager` leve ceci quand plus personne n'attend le resultat :
        // la tuile a ete detruite, le contexte liberee. C'est le deroulement
        // nominal d'un fil que l'on parcourt, et il etait rapporte comme un
        // `play_error` en niveau erreur -- « Video init cancelled:
        // context_disposed » arrivait dans `client_logs` a chaque balayage.
        //
        // Un canal de diagnostic qui compte le comportement normal comme une
        // panne finit par cacher les vraies : sur les 200 dernieres entrees du
        // 13 octobre, celles-ci et la boucle de fermeture d'evenements
        // occupaient 42 % du relevé.
        AppLogger.debug('[SmartVideoPlayer] init cancelled: $e');
      } catch (e, st) {
        // Meme signalement que `play_error` plus bas, et pour une raison plus
        // forte : quand `play()` echoue, un controleur existe deja et la
        // reprise peut s'appuyer dessus. Ici `p` reste nul, `_bindPlayer(null)`
        // suit, et la vignette ne demarre jamais. C'est l'echec de lecture le
        // plus visible pour l'utilisateur, et c'etait le seul du fichier a ne
        // rien laisser derriere lui : `AppLogger.debug` s'arrete a
        // `developer.log` en release.
        AppLogger.debug('[SmartVideoPlayer] init error: $e');
        unawaited(
          _observability.logPlaybackError(
            videoId: widget.video.id,
            videoUrl: widget.videoUrl,
            contextKey: widget.contextKey,
            reason: 'init_error',
            error: e,
            stackTrace: st,
            metadata: _playbackDiagnostics(),
          ),
        );
      }
    }

    if (!mounted || _isDisposed || localToken != _attachToken) return;

    _bindPlayer(p);

    if (widget.autoPlay &&
        (_vc.currentIndex.value == widget.currentIndex) &&
        _isActuallyVisible()) {
      _scheduleMaybePlay();
    }
  }

  void _bindManagedPlayerIfAvailable() {
    final managedPlayer = _videoManager.getController(
      widget.contextKey,
      widget.videoUrl,
    );
    if (managedPlayer == null || identical(managedPlayer, _player)) {
      return;
    }
    _bindPlayer(managedPlayer);
  }

  void _bindIndexWorker() {
    _indexWorker = ever<int>(_vc.currentIndex, (i) {
      if (!mounted || _isDisposed) return;
      if (i == widget.currentIndex) {
        _bindManagedPlayerIfAvailable();
        _scheduleMaybePlay();
      } else {
        _becomePassive();
      }
    });
  }

  void _bindPlayer(CachedVideoPlayerPlus? p) {
    _detachListener(_ctrl);
    _player = p;
    _hasFirstFrame = false;
    _smoothPlaybackTicks = 0;
    _reportedPlaybackStable = false;
    _reportedFirstFrame = false;

    // VideoManager owns the resolved URL; this used to copy it back onto the
    // Video model as well, which made a document object carry playback state
    // and gave two answers to one question.
    _updatePlaybackSessionSource();

    final ctrl = _ctrl;
    if (_isControllerValid(ctrl)) {
      final value = ctrl!.value;
      ctrl.addListener(_onTick);
      _showPlayIcon.value = !value.isPlaying;
      if (_didRenderFirstFrame(value)) {
        _hasFirstFrame = true;
        _resetAutomaticRecoveryBudget();
        _playbackSession?.markFirstFrameRendered();
        _stopFirstFrameWatchdog();
        _reportFirstFrameRendered();
      } else {
        _startFirstFrameWatchdog();
      }
    } else {
      _showPlayIcon.value = true;
      _stopFirstFrameWatchdog();
    }

    if (mounted && !_isDisposed) setState(() {});
    _updateWakelock();
  }

  /// The video as its controller currently holds it.
  ///
  /// `widget.video` is the document as the host handed it over. Its social
  /// counters move — and they move in `VideoController`, which is the only
  /// writer now. Reading them from here means a like applied while the search
  /// results are on screen shows up immediately, even though that list is not
  /// the controller's own and would never have been rebuilt by
  /// `videoList.refresh()`.
  Video get _video => _vc.hydrate(widget.video);

  /// Repaints the rail when an action starts, settles, or moves the counters.
  void _onActionsChanged() {
    if (mounted && !_isDisposed) setState(() {});
  }

  /// Whether [ctrl] can still be called into.
  ///
  /// The manager's answer is part of this, and it has to be: `dispose()`
  /// leaves `isInitialized` true, so this used to return `true` for a player
  /// whose native id no longer existed. This widget holds `_player` for its
  /// whole life while `VideoManager` releases controllers from six places --
  /// the per-context budget, the app-wide budget, `disposeUrls`,
  /// `releaseControllersExcept`, `disposeAllForContext`, and the failure paths
  /// of `attempt()` -- and none of them tells the widget. `_attachToken` only
  /// guards against *this* widget re-attaching.
  ///
  /// Every play, pause, seek, tick and wakelock decision in this file goes
  /// through here, so asking once here is what makes the rule uniform rather
  /// than something each call site has to remember.
  bool _isControllerValid(VideoPlayerController? ctrl) {
    try {
      if (_isDisposed || ctrl == null) return false;
      if (!_videoManager.isPlayerLive(_player)) return false;
      return ctrl.value.isInitialized;
    } catch (_) {
      return false;
    }
  }

  void _detachListener(VideoPlayerController? ctrl) {
    try {
      ctrl?.removeListener(_onTick);
    } catch (_) {}
  }

  VideoPlayerValue? _safeValue(VideoPlayerController? ctrl) {
    try {
      return ctrl?.value;
    } catch (_) {
      return null;
    }
  }

  bool _didRenderFirstFrame(VideoPlayerValue v) {
    final hasPosition = v.position > Duration.zero;
    final hasVideoSize = v.size.width > 0 && v.size.height > 0;
    return hasPosition || (v.isPlaying && hasVideoSize);
  }

  VideoSource? _currentPlaybackSource() {
    final resolvedUrl =
        _videoManager.getResolvedUrl(widget.contextKey, widget.videoUrl) ??
        widget.video.videoUrl;

    for (final source in widget.video.sources) {
      if (source.url == resolvedUrl) {
        return source;
      }
    }

    final fallbackSource = widget.video.playback?.fallbackSource;
    if (fallbackSource?.url == resolvedUrl) {
      return fallbackSource;
    }

    final sourceAsset = widget.video.playback?.sourceAsset;
    if (sourceAsset?.url == resolvedUrl) {
      return sourceAsset;
    }

    if (resolvedUrl.isEmpty) {
      return null;
    }

    return VideoSource(url: resolvedUrl);
  }

  void _ensurePlaybackSession() {
    final resolvedUrl =
        _videoManager.getResolvedUrl(widget.contextKey, widget.videoUrl) ??
        widget.video.videoUrl;
    final source = _currentPlaybackSource();

    final currentSession = _playbackSession;
    if (currentSession != null) {
      currentSession.updateSource(resolvedUrl: resolvedUrl, source: source);
      return;
    }

    _playbackSession = FeedPlaybackSessionTracker(
      videoId: widget.video.id,
      entryContext: widget.contextKey,
      now: DateTime.now,
      playbackMode: widget.video.playback?.mode,
      hasMultipleMp4Sources:
          widget.video.hasMultipleMp4Sources &&
          _videoManager.adaptiveSourcesEnabled,
      networkTier: _videoManager.currentProfile?.tier.name,
      resolvedUrl: resolvedUrl,
      source: source,
    );
    if (_hasFirstFrame) {
      _playbackSession?.markFirstFrameRendered();
    }
  }

  void _updatePlaybackSessionSource() {
    final currentSession = _playbackSession;
    if (currentSession == null) {
      return;
    }
    currentSession.updateSource(
      resolvedUrl:
          _videoManager.getResolvedUrl(widget.contextKey, widget.videoUrl) ??
          widget.video.videoUrl,
      source: _currentPlaybackSource(),
    );
  }

  void _finishPlaybackSession({required String endReason}) {
    final currentSession = _playbackSession;
    if (currentSession == null) {
      return;
    }

    _playbackSession = null;
    final summary = currentSession.finish(endReason: endReason);
    unawaited(_playbackMetricsLogger.logSession(summary));
    _recordWatchIfSeen(summary);
  }

  /// Remembers that this video was actually watched, so the feed stops
  /// opening on it.
  ///
  /// The session summary already carries the two numbers the decision needs —
  /// they were computed for the metrics and then thrown away. See
  /// [WatchedVideoPolicy] for where the thresholds come from.
  void _recordWatchIfSeen(FeedPlaybackSessionSummary summary) {
    final watched = WatchedVideoPolicy.countsAsWatched(
      hadFirstFrame: summary.hadFirstFrame,
      maxPosition: summary.maxPosition,
      completionRate: summary.completionRate,
    );
    if (!watched) return;

    unawaited(WatchedVideoStore.instance.markWatched(summary.videoId));
  }

  // ---------------------------------------------------------------------------
  // TICK / PLAYBACK
  // ---------------------------------------------------------------------------

  void _onTick() {
    if (_isDisposed) return;

    final c = _ctrl;
    VideoPlayerValue? v;
    try {
      if (!_isControllerValid(c)) return;
      v = c!.value;
    } catch (_) {
      _bindPlayer(null);
      return;
    }
    if (v.hasError) {
      _stopFirstFrameWatchdog();
      _stopStallWatchdog();
      if (mounted && !_isDisposed) setState(() {});
      if (_isActuallyVisible()) {
        unawaited(_recoverPlayback(reason: 'runtime_value_error'));
      } else {
        _becomePassive();
      }
      return;
    }

    if (!_hasFirstFrame && _didRenderFirstFrame(v)) {
      _hasFirstFrame = true;
      _bufferingStrikes = 0;
      // Playback works: whatever it took to get here is spent, not owed.
      _resetAutomaticRecoveryBudget();
      _playbackSession?.markFirstFrameRendered();
      _stopFirstFrameWatchdog();
      if (mounted && !_isDisposed) setState(() {});
    }

    // Not inside the block above: a tile promoted from a preload rendered
    // while it was still a neighbour, so it arrives here with `_hasFirstFrame`
    // already true and that block never runs again. That is precisely the
    // video whose neighbour most needs preparing, and it is the one case the
    // release would have been skipped in. Both guards inside make this a
    // boolean test on every other tick.
    if (_hasFirstFrame) _reportFirstFrameRendered();

    // Where to pick up if this tile is rebuilt. The tick is the only place
    // that sees the position while the controller is still alive: leaving
    // Accueil disposes the whole context, and by the time anything downstream
    // notices, there is nothing left to read it from.
    _videoManager.rememberResumePosition(
      widget.contextKey,
      widget.videoUrl,
      position: v.position,
      duration: v.duration,
    );

    _playbackSession?.recordPlaybackSample(
      position: v.position,
      duration: v.duration,
      isBuffering: v.isBuffering,
    );

    _showPlayIcon.value = !v.isPlaying;

    final shouldBePlaying =
        (_vc.currentIndex.value == widget.currentIndex) && _isActuallyVisible();

    if (!shouldBePlaying && v.isPlaying) {
      try {
        c.pause();
      } catch (_) {}
    }

    _updateWakelock();
    _kickStallWatchdog();
  }

  void _updateWakelock() {
    final ctrl = _ctrl;
    if (!_isControllerValid(ctrl)) {
      unawaited(_setWakelock(false));
      return;
    }
    final value = _safeValue(ctrl);
    if (value == null) {
      unawaited(_setWakelock(false));
      return;
    }

    final shouldKeepAwake =
        value.isPlaying && (_vc.currentIndex.value == widget.currentIndex);

    unawaited(_setWakelock(shouldKeepAwake));
  }

  bool _isActuallyVisible() {
    if (!mounted || _isDisposed) return false;
    if (_appState != AppLifecycleState.resumed) return false;

    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return false;

    return _vc.currentIndex.value == widget.currentIndex;
  }

  void _scheduleMaybePlay() {
    // Start the clock here, not in _maybePlay.
    //
    // timeToFirstFrame is supposed to answer "how long after this video
    // became the one on screen did the user see a picture" — the single
    // number that says whether the feed feels fast. It was measured from the
    // creation of the session tracker, and the tracker was created inside
    // _maybePlay, one line before play(). By then VideoFocusOrchestrator has
    // already initialised *and* started the controller, so the first frame
    // was usually already rendered and the tracker recorded it on the spot.
    // adfoot-production shows the consequence exactly: `timeToFirstFrameMs: 0`
    // on all 63 playback sessions logged in the fourteen days to 2026-08-22,
    // including the ones that rebuffered for twenty seconds.
    //
    // This is the moment the tile becomes the active video, which is the
    // moment the question is about. The tracker is idempotent, so _maybePlay
    // keeps its call — it is what refreshes the resolved source.
    if (_isActuallyVisible()) {
      _ensurePlaybackSession();
    }
    _playDebounceTimer?.cancel();
    _playDebounceTimer = Timer(_playDebounce, _maybePlay);
  }

  /// Puts a rebuilt player back where the viewer left it.
  ///
  /// Only ever applies to a controller sitting at the start. A tile promoted
  /// from a preload, or one the user paused and resumed by hand, is already
  /// somewhere on purpose, and seeking it would undo a deliberate act -- the
  /// one case where restoring a position is worse than not having it.
  ///
  /// A failed seek is not an error worth surfacing: the clip simply plays from
  /// the beginning, which is what it did before any of this existed.
  Future<void> _restoreResumePositionIfNeeded(
    VideoPlayerController controller,
    VideoPlayerValue value,
    int token,
  ) async {
    if (value.position > _resumeSeekEpsilon) return;

    final target = _videoManager.resumePositionFor(
      widget.contextKey,
      widget.videoUrl,
    );
    if (target == null || target <= _resumeSeekEpsilon) return;

    // A position recorded against a longer rendition cannot be trusted on a
    // shorter one; the duration is only known once this controller is ready.
    final duration = value.duration;
    if (duration > Duration.zero && target >= duration) {
      _videoManager.forgetResumePosition(widget.contextKey, widget.videoUrl);
      return;
    }

    try {
      await controller.seekTo(target);
    } catch (e) {
      AppLogger.debug('[SmartVideoPlayer] resume seek failed: $e');
      return;
    }

    if (_isDisposed || token != _attachToken) return;
    AppLogger.debug(
      '[SmartVideoPlayer] resumed ${widget.video.id} at '
      '${target.inMilliseconds}ms',
    );
  }

  Future<void> _maybePlay() async {
    if (_isTryingToPlay || _isDisposed) return;
    _isTryingToPlay = true;

    try {
      var c = _ctrl;
      if (!_isControllerValid(c)) {
        _bindManagedPlayerIfAvailable();
        c = _ctrl;
      }
      if (!_isControllerValid(c) || !_isActuallyVisible()) return;
      final token = _attachToken;
      final resolvedUrl =
          _videoManager.getResolvedUrl(widget.contextKey, widget.videoUrl);
      final shouldReuseCurrent = _videoManager.shouldReuseControllerForRequest(
        originalUrl: widget.videoUrl,
        resolvedUrl: resolvedUrl,
        sources: widget.video.sources,
        isPreload: false,
      );

      if (!shouldReuseCurrent) {
        await _purgeAndReloadController(
          recoveryReason: 'adaptive_quality_upgrade',
        );
        return;
      }

      await _videoManager.pauseAllExcept(widget.contextKey, widget.videoUrl);
      if (_isDisposed || token != _attachToken || !_isActuallyVisible()) return;
      c = _ctrl;
      if (!_isControllerValid(c)) return;
      final value = _safeValue(c);
      if (value == null) return;

      _ensurePlaybackSession();

      await _restoreResumePositionIfNeeded(c!, value, token);
      if (_isDisposed || token != _attachToken || !_isActuallyVisible()) return;

      if (!value.isPlaying) {
        try {
          await c.play();
        } catch (e, st) {
          AppLogger.debug('[SmartVideoPlayer] play error: $e');
          unawaited(
            _observability.logPlaybackError(
              videoId: widget.video.id,
              videoUrl: widget.videoUrl,
              contextKey: widget.contextKey,
              reason: 'play_error',
              error: e,
              stackTrace: st,
              metadata: _playbackDiagnostics(),
            ),
          );
          if (mounted && !_isDisposed) {
            await _recoverPlayback(reason: 'play_error');
          }
          return;
        }
      }

      _updateWakelock();
      _startFirstFrameWatchdog();
      _kickStallWatchdog(forceRestart: true);
    } finally {
      _isTryingToPlay = false;
    }
  }

  void _becomePassive() {
    _finishPlaybackSession(endReason: 'passive');
    final c = _ctrl;
    final value = _safeValue(c);
    if (_isControllerValid(c) && (value?.isPlaying ?? false)) {
      try {
        c?.pause();
      } catch (_) {}
    }
    unawaited(_setWakelock(false));
    _stopFirstFrameWatchdog();
    _stopStallWatchdog();
  }

  // ---------------------------------------------------------------------------
  // STALL WATCHDOG
  // ---------------------------------------------------------------------------

  void _kickStallWatchdog({bool forceRestart = false}) {
    final c = _ctrl;
    final token = _attachToken;
    if (!_isControllerValid(c)) return;
    final currentValue = _safeValue(c);
    if (currentValue == null || !currentValue.isPlaying) return;
    if (_stallTimer != null && !forceRestart) return;

    _stallTimer?.cancel();
    _lastKnownPos = currentValue.position;
    _stallStrikes = 0;
    _bufferingStrikes = 0;
    // _smoothPlaybackTicks is deliberately NOT reset here. This method is
    // re-armed with forceRestart from _maybePlay, which runs again on any
    // rebuild that reschedules a play -- even when the controller is already
    // playing and nothing happened. Clearing the count there meant one extra
    // rebuild path could keep it below its threshold forever, and the only
    // symptom would be a cache that silently never fills. The count belongs
    // to the attached player (_bindPlayer) and to actual playback trouble
    // (buffering, no progress), not to the timer's lifecycle.

    _stallTimer = Timer.periodic(_stallCheckInterval, (_) async {
      if (_isDisposed || token != _attachToken) {
        _stopStallWatchdog();
        return;
      }
      final liveCtrl = _ctrl;
      if (liveCtrl == null || liveCtrl != c) {
        _stopStallWatchdog();
        return;
      }

      final v = _safeValue(liveCtrl);
      if (v == null || !v.isInitialized || v.hasError || !v.isPlaying) {
        _stopStallWatchdog();
        return;
      }

      if (v.isBuffering) {
        _smoothPlaybackTicks = 0;
        if (!_hasFirstFrame) {
          _bufferingStrikes++;
          if (_bufferingStrikes >= _bufferingMaxStrikesBeforeReload) {
            _bufferingStrikes = 0;
            await _recoverPlayback(reason: 'buffering_watchdog');
            return;
          }
        }
        _lastKnownPos = v.position;
        return;
      }
      _bufferingStrikes = 0;

      if (v.position <= _lastKnownPos) {
        // Every controller here is looping, so a clip rewinds to zero once
        // per cycle and lands in this branch with a position *below* the last
        // one. That is healthy playback, not a stall. Counting it against the
        // smooth-playback run meant a clip shorter than the stability window
        // reset on every loop and could never reach the threshold — its
        // neighbours would have stayed deferred for as long as the user
        // watched it, silently, with nothing ever reaching the cache.
        //
        // The stall strike itself is left exactly as it was: a loop has
        // always cost one, and the next tick clears it.
        if (v.position < _lastKnownPos) {
          _reportPlaybackStableIfSmooth();
        } else {
          _smoothPlaybackTicks = 0;
        }
        _stallStrikes++;
        if (_stallStrikes >= _stallMaxStrikesBeforeReload) {
          _stallStrikes = 0;
          await _recoverPlayback(reason: 'stall_watchdog');
        }
      } else {
        _stallStrikes = 0;
        _reportPlaybackStableIfSmooth();
      }

      _lastKnownPos = v.position;
    });
  }

  void _stopStallWatchdog() {
    _stallTimer?.cancel();
    _stallTimer = null;
    _stallStrikes = 0;
    _bufferingStrikes = 0;
    _smoothPlaybackTicks = 0;
    _lastKnownPos = Duration.zero;
  }

  /// Releases the *next* player once this one has rendered.
  ///
  /// Only the tile the user is actually on speaks for the context: an
  /// off-screen tile reaching its first frame says nothing about the
  /// connection the visible video is using.
  ///
  /// The whole-file warms stay held until [_reportPlaybackStableIfSmooth];
  /// this is the earlier, cheaper half of the same release, and it is what
  /// keeps a fast scroll from paying a cold start on every swipe.
  void _reportFirstFrameRendered() {
    if (_reportedFirstFrame) return;
    if (_vc.currentIndex.value != widget.currentIndex) return;

    _reportedFirstFrame = true;
    _videoManager.markActivePlaybackStarted(
      widget.contextKey,
      widget.videoUrl,
    );
  }

  /// Releases this context's deferred preloads once the stream has proven it
  /// can keep up. Fires once per attached player: re-arming the watchdog must
  /// not re-open the question after the answer is in.
  ///
  /// Also the moment the active video's own bytes are finally written to
  /// disk. The player initializes with `skipCache: true` (a finished file
  /// download racing a live stream of the same bytes loses the race to
  /// `cached_video_player_plus`), and the preload scheduler explicitly skips
  /// the active URL when warming neighbours -- so until this point, nothing
  /// ever caches the video the user is actually watching. Leaving a feed and
  /// coming back -- a different tab, the app backgrounded and resumed --
  /// used to redownload it from the start even though "it was already
  /// loaded" from the user's point of view
  /// (`docs/audit-lecture-video-2026-10-17.md`). Three smooth 700ms ticks is
  /// the same threshold already trusted to resume background downloads
  /// without starving the stream in front of the user, so warming here adds
  /// no new risk to the fragile startup window -- only a short overlap
  /// between the still-finishing stream and the disk write.
  void _reportPlaybackStableIfSmooth() {
    if (_reportedPlaybackStable || !_hasFirstFrame) return;

    _smoothPlaybackTicks++;
    if (_smoothPlaybackTicks < _smoothTicksBeforeStable) return;

    _reportedPlaybackStable = true;
    _videoManager.markActivePlaybackStable(
      widget.contextKey,
      widget.videoUrl,
      widget.video,
    );
  }

  void _startFirstFrameWatchdog() {
    _stopFirstFrameWatchdog();
    final c = _ctrl;
    final token = _attachToken;
    if (!_isControllerValid(c) || _hasFirstFrame) return;

    _firstFrameTimer = Timer(_firstFrameTimeout, () async {
      if (_isDisposed || _hasFirstFrame || !_isActuallyVisible()) return;
      if (token != _attachToken || c != _ctrl) return;
      await _recoverPlayback(reason: 'first_frame_timeout');
    });
  }

  void _stopFirstFrameWatchdog() {
    _firstFrameTimer?.cancel();
    _firstFrameTimer = null;
  }

  /// Gives playback a clean slate: the source changed, or it finally worked.
  void _resetAutomaticRecoveryBudget() {
    _automaticRecoveryAttempts = 0;
    _automaticRecoveryExhausted = false;
  }

  Future<void> _recoverPlayback({required String reason}) async {
    if (_isDisposed || _isRecovering || _automaticRecoveryExhausted) return;

    if (_automaticRecoveryAttempts >= _maxAutomaticRecoveries) {
      // Stop rebuilding and say so. Leaving the watchdogs armed would restart
      // the loop on the next tick; the overlay's retry is the way back in.
      _automaticRecoveryExhausted = true;
      _stopFirstFrameWatchdog();
      _stopStallWatchdog();
      _finishPlaybackSession(endReason: 'recovery_exhausted');
      unawaited(
        _observability.logPlaybackError(
          videoId: widget.video.id,
          videoUrl: widget.videoUrl,
          contextKey: widget.contextKey,
          reason: 'recovery_exhausted',
          error:
              'Automatic playback recovery gave up after '
              '$_maxAutomaticRecoveries attempts (last reason: $reason).',
          metadata: _playbackDiagnostics(),
        ),
      );
      if (mounted && !_isDisposed) setState(() {});
      return;
    }

    // Escalate. The first three automatic attempts used to be the *same*
    // attempt three times, which is worth exactly one: VideoManager opens a
    // cached file whenever one exists and only consults `preferDownloadedFile`
    // when the cache misses, so every retry re-opened the identical bytes.
    //
    // That is not hypothetical. A first-frame timeout is not an init failure —
    // `initialize()` succeeds on a truncated file, it simply never renders —
    // so VideoManager's own fresh-download fallback, which only triggers when
    // init *throws*, never ran either. Reported from production: a video
    // showed "Lecture interrompue" after an upload, and the manual retry
    // played it instantly. The manual path purges the cached file and streams;
    // the automatic path did neither. The budget was being spent proving the
    // same thing three times.
    //
    // So: attempt one reuses what is there, because a genuinely transient
    // stall needs nothing more and re-fetching a good file is wasteful. Every
    // attempt after that does what the manual retry demonstrably does —
    // discard the cached file and stream — and additionally steps down to
    // the smallest rendition the video has: the network tier has not
    // changed since the first attempt, so the normal tier-based pick would
    // just hand back the exact source that already failed to play.
    final isFirstAttempt = _automaticRecoveryAttempts == 0;
    _automaticRecoveryAttempts++;
    _isRecovering = true;
    try {
      _playbackSession?.recordRecoveryAttempt(reason);
      final resolvedUrl =
          _videoManager.getResolvedUrl(widget.contextKey, widget.videoUrl) ??
          widget.video.effectiveUrl;

      await _purgeAndReloadController(
        purgeCachedFile: !isFirstAttempt,
        preferDownloadedFile: isFirstAttempt && resolvedUrl.isNotEmpty,
        recoveryReason: reason,
        preferSmallestSource: !isFirstAttempt,
      );
    } finally {
      _isRecovering = false;
    }
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final videoController = _vc;
    final userController = widget.userController;

    return ValueListenableBuilder<int>(
      valueListenable: _videoUiSignal,
      builder: (_, _, _) {
        final ctrl = _ctrl;
        final managedPlayer = _videoManager.getController(
          widget.contextKey,
          widget.videoUrl,
        );
        final managedCtrl = managedPlayer?.controller;
        final shouldBindManagedPlayer =
            managedPlayer != null && !identical(managedPlayer, _player);
        final shouldDetachStaleCtrl =
            ctrl != null &&
            (managedCtrl == null || !identical(ctrl, managedCtrl));
        if (shouldBindManagedPlayer || shouldDetachStaleCtrl) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || _isDisposed) return;
            if (!shouldBindManagedPlayer && !identical(_ctrl, ctrl)) return;
            _bindPlayer(managedPlayer);
            if (managedPlayer != null &&
                widget.autoPlay &&
                _isActuallyVisible()) {
              _scheduleMaybePlay();
            }
          });
        }

        final effectiveCtrl = (shouldBindManagedPlayer || shouldDetachStaleCtrl)
            ? managedCtrl
            : ctrl;
        final value = _safeValue(effectiveCtrl);
        final loadState = _videoManager.getLoadState(
          widget.contextKey,
          widget.videoUrl,
        );
        final errorMessage = _automaticRecoveryExhausted
            ? VideoUiStrings.playbackInterruptedRetry
            : (_getErrorMessage(loadState) ??
                  (value?.hasError == true
                      ? VideoUiStrings.playbackInterruptedRetry
                      : null));

        return Stack(
          fit: StackFit.expand,
          children: [
            ValueListenableBuilder<bool>(
              valueListenable: _showPlayIcon,
              builder: (_, showIcon, _) {
                return TiktokVideoPlayer(
                  controller: effectiveCtrl,
                  isPlaying: value?.isPlaying ?? false,
                  hidePlayPauseIcon: !showIcon,
                  showControls: widget.showControls,
                  showProgressBar: widget.showProgressBar,
                  isBuffering: value?.isBuffering ?? false,
                  isLoading: loadState == VideoLoadState.loading,
                  errorMessage: errorMessage,
                  thumbnailUrl: widget.video.thumbnailUrl,
                  hasFirstFrame: _hasFirstFrame,
                  onTogglePlayPause: () {
                    if (!widget.enableTapToPlay) return;
                    if (_isControllerValid(effectiveCtrl)) {
                      (effectiveCtrl?.value.isPlaying ?? false)
                          ? _becomePassive()
                          : _scheduleMaybePlay();
                    }
                  },
                  onRetry: () {
                    // The user asked for this one, so it re-opens the
                    // automatic budget rather than spending from it.
                    _resetAutomaticRecoveryBudget();
                    unawaited(
                      _purgeAndReloadController(
                        purgeCachedFile: true,
                        recoveryReason: 'manual_retry',
                        // Visible only once every automatic attempt already
                        // failed at the smallest rendition too (see
                        // `_recoverPlayback`); asking for anything heavier
                        // here would retry exactly what just gave up.
                        preferSmallestSource: true,
                      ),
                    );
                  },
                );
              },
            ),
            if (widget.showControls) const VideoReadabilityScrim(),
            if (widget.showControls) _buildVideoMetadataOverlay(context),
            if (widget.showControls)
              _buildActions(context, videoController, userController),
          ],
        );
      },
    );
  }

  String? _getErrorMessage(VideoLoadState? state) {
    switch (state) {
      case VideoLoadState.errorTimeout:
        return VideoUiStrings.loadingTooLong;
      case VideoLoadState.errorSource:
        return VideoUiStrings.playbackError;
      default:
        return null;
    }
  }

  Map<String, dynamic> _playbackDiagnostics() {
    final value = _safeValue(_ctrl);
    final resolvedUrl =
        _videoManager.getResolvedUrl(widget.contextKey, widget.videoUrl);
    final loadState = _videoManager.getLoadState(
      widget.contextKey,
      widget.videoUrl,
    );

    return {
      'videoId': widget.video.id,
      'contextKey': widget.contextKey,
      'index': widget.currentIndex,
      'isVisible': _isActuallyVisible(),
      'hasFirstFrame': _hasFirstFrame,
      'loadState': loadState?.name,
      'resolvedUrl': resolvedUrl,
      'positionMs': value?.position.inMilliseconds,
      'durationMs': value?.duration.inMilliseconds,
      'isPlaying': value?.isPlaying,
      'isBuffering': value?.isBuffering,
      'hasError': value?.hasError,
      'errorDescription': value?.errorDescription,
    };
  }

  double _videoOverlayBottomOffset(MediaQueryData media) =>
      VideoOverlayMetrics.bottomOffset(
        media,
        showProgressBar: widget.showProgressBar,
      );

  Widget _buildVideoMetadataOverlay(BuildContext context) {
    return Obx(() {
      final subjectUid = _video.subjectUid;
      final publisher =
          widget.userController.usersCache[subjectUid] ??
          widget.userController.getUserById(subjectUid);

      return VideoMetadataOverlay(
        description: widget.video.description,
        caption: widget.video.caption,
        publisherName: publisher?.nom ?? '',
        // A player's poste, not the word "joueur": the surrounding context
        // already says it is a player, and a recruiter needs the position.
        publisherRole: PublisherHeadline.badge(
          role: publisher?.role,
          // Le poste principal, celui que le joueur a coche en premier : sous
          // une video, la place tient un mot, pas une liste.
          position: publisher == null
              ? null
              : (publisher.football.positions.isEmpty
                    ? (publisher.isCoach ? publisher.position : null)
                    : publisher.football.positions.first.labelForCurrentLocale),
        ),
        publisherDetails: PublisherHeadline.details(
          club:
              publisher?.football.currentClubName ??
              publisher?.team ??
              publisher?.clubActuel,
          team: null,
          city: publisher?.city,
        ),
        showProgressBar: widget.showProgressBar,
        onOpenPublisher: () => unawaited(
          _openPublisherProfile(widget.userController.user?.uid),
        ),
        onOpenCaption: _showCaptionSheet,
      );
    });
  }

  void _showCaptionSheet({
    required String publisherName,
    required String description,
    required String caption,
  }) {
    if (!mounted || _isDisposed) return;

    unawaited(
      showModalBottomSheet<void>(
        context: context,
        useRootNavigator: true,
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
        barrierColor: Colors.black.withValues(alpha: 0.58),
        builder: (_) => _VideoCaptionSheet(
          publisherName: publisherName,
          description: description,
          caption: caption,
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // ACTIONS
  // ---------------------------------------------------------------------------

  Widget _buildActions(
    BuildContext context,
    VideoController videoController,
    UserController userController,
  ) {
    final currentUser = userController.user;
    if (currentUser == null) return const SizedBox();

    final media = MediaQuery.of(context);

    // Le rail entier est reconstruit a chaque changement de usersCache ou de
    // favoritesByPlayerUid (toutes deux des RxMap GetX) : getUserById()
    // declenche une hydratation en arriere-plan quand le sujet n'est pas
    // encore en cache, et ce widget se repeint de lui-meme quand elle
    // aboutit, plutot que de deviner l'eligibilite d'un profil non resolu.
    Widget buildRail() {
      final publisher = userController.usersCache[widget.video.uid];
      final subjectPlayerUid = _video.playerUid?.trim().isNotEmpty == true
          ? _video.playerUid!.trim()
          : _video.uid.trim();
      final subjectPlayer = subjectPlayerUid == widget.video.uid
          ? (publisher ?? userController.getUserById(subjectPlayerUid))
          : userController.getUserById(subjectPlayerUid);
      final favoriteController = Get.isRegistered<FavoriteController>()
          ? Get.find<FavoriteController>()
          : null;
      // Meme condition, mot pour mot, que sur l'ecran profil et la recherche
      // de talents : jamais d'affordance speculative sur un sujet pas encore
      // resolu, pour ne pas ouvrir une feuille qu'une ecriture refusera.
      final canBookmarkSubject = favoriteController != null &&
          favoriteController.canUseFavorites && subjectPlayerUid.isNotEmpty &&
          subjectPlayerUid != currentUser.uid && !favoriteController.isBlockedPlayer(subjectPlayerUid) &&
          (subjectPlayer == null || favoriteController.canFavoriteTarget(subjectPlayer));
      final isFavorited = canBookmarkSubject
          ? favoriteController.isFavorite(subjectPlayerUid)
          : false;

      return VideoActionRail(
        video: _video,
        currentUser: currentUser,
        publisher: subjectPlayer ?? publisher,
        bottomOffset: _videoOverlayBottomOffset(media),
        safeRightInset: media.viewPadding.right,
        actionSpacing: VideoOverlayMetrics.actionSpacing(media),
        sectionSpacing: VideoOverlayMetrics.sectionSpacing(media),
        showDeleteAction: widget.showDeleteAction,
        showProfileAction: widget.showProfileAction,
        // The like stays deliberately un-spinnered: it is optimistic, so the
        // heart has already changed and a spinner over it would only contradict
        // what the user can see.
        isLikeLoading: false,
        isShareLoading: _actions.isRunning(VideoAction.share),
        isReportLoading: _actions.isRunning(VideoAction.report),
        isDeleteLoading: _actions.isRunning(VideoAction.delete),
        isAddVideoLoading: _actions.isRunning(VideoAction.addVideo),
        isFollowLoading: _actions.isRunning(VideoAction.follow),
        showFavoriteAction: canBookmarkSubject,
        isFavorited: isFavorited,
        onToggleFavorite: canBookmarkSubject
            ? () async {
                if (subjectPlayer == null) {
                  await userController.ensurePublicUsers([subjectPlayerUid]);
                  if (!mounted || _isDisposed) return;
                }
                final resolvedPlayer = subjectPlayer ?? userController.usersCache[subjectPlayerUid];
                if (resolvedPlayer == null || !favoriteController.canFavoriteTarget(resolvedPlayer)) {
                  final l10n = AppLocalizations.of(context)!;
                  AdFeedback.info(l10n.favoritesUnavailablePlayerTitle, l10n.favoritesUnavailablePlayerMessage);
                  return;
                }
                await _videoManager.pauseAll(widget.contextKey);
                if (!mounted || _isDisposed) return;
                await showFavoritePlayerSheet(
                  context,
                  playerUid: subjectPlayerUid,
                  player: resolvedPlayer,
                  controller: favoriteController,
                );
                if (mounted && !_isDisposed) {
                  _scheduleMaybePlay();
                }
              }
            : null,
        onDelete: () async => _confirmDelete(context),
        onLike: () => _actions.toggleLike(
          video: widget.video,
          userId: currentUser.uid,
        ),
        onShare: () => _openShareOptions(context),
        onReport: () async => _confirmReport(context, currentUser.uid),
        onAddVideo: () => _openAddVideo(videoController),
        onOpenProfile: () => _openPublisherProfile(currentUser.uid),
        onFollowPublisher: () => _actions.followPublisher(
          video: widget.video,
          currentUserId: currentUser.uid,
          isAlreadyFollowing: currentUser.followingsList.contains(
            subjectPlayerUid,
          ),
        ),
      );
    }

    return Obx(buildRail);
  }

  // ---------------------------------------------------------------------------
  // LIKE / DELETE / SHARE / RELOAD / WAKELOCK
  // ---------------------------------------------------------------------------

  /// Opens the publisher's profile.
  ///
  /// [currentUserId] only decides whether the profile opens editable, so an
  /// unknown identity is not a reason to refuse: it falls back to read-only,
  /// which is both the safe default and what a viewer wants anyway.
  Future<void> _openPublisherProfile(String? currentUserId) async {
    final subjectUid = _video.subjectUid;
    final isOwner =
        currentUserId != null &&
        currentUserId.isNotEmpty &&
        subjectUid == currentUserId;

    await _videoManager.pauseAll(widget.contextKey);
    // A profile opens its own video context on top of this one, and the two
    // budgets add up on a device that has a single pool of decoders. Hand
    // this feed's back before the second surface asks for any, keeping only
    // the video the user will return to.
    await _videoManager.releaseControllersExcept(
      widget.contextKey,
      widget.videoUrl,
    );
    await _setWakelock(false);
    await Get.to(
      () => ProfileScreen(uid: subjectUid, isReadOnly: !isOwner),
    );
    if (mounted && !_isDisposed) {
      _scheduleMaybePlay();
    }
  }

  Future<void> _confirmDelete(BuildContext context) async {
    if (_actions.isRunning(VideoAction.delete)) return;

    await _showVideoActionSheet(
      context: context,
      icon: Icons.delete_forever_rounded,
      title: VideoUiStrings.deleteVideoTitle,
      message: VideoUiStrings.deleteVideoSheetMessage,
      badgeLabel: VideoUiStrings.sensitiveActionWarning,
      primaryLabel: VideoUiStrings.deleteVideoPrimaryAction,
      toneColor: AdColors.error,
      primaryForegroundColor: AdColors.white,
      onConfirm: () => _actions.delete(video: widget.video),
    );
  }

  Future<void> _showVideoActionSheet({
    required BuildContext context,
    required IconData icon,
    required String title,
    required String message,
    required String badgeLabel,
    required String primaryLabel,
    required Color toneColor,
    required Color primaryForegroundColor,
    required Future<void> Function() onConfirm,
  }) {
    if (!mounted || _isDisposed) return Future<void>.value();

    return showModalBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      barrierColor: Colors.black.withValues(alpha: 0.58),
      builder: (sheetContext) => _VideoActionConfirmationSheet(
        icon: icon,
        title: title,
        message: message,
        badgeLabel: badgeLabel,
        primaryLabel: primaryLabel,
        toneColor: toneColor,
        primaryForegroundColor: primaryForegroundColor,
        onConfirm: onConfirm,
      ),
    );
  }

  Future<void> _confirmReport(BuildContext context, String userId) async {
    if (_actions.isRunning(VideoAction.report)) return;

    await _showVideoActionSheet(
      context: context,
      icon: Icons.flag_rounded,
      title: VideoUiStrings.reportVideoTitle,
      message: VideoUiStrings.reportVideoSheetMessage,
      badgeLabel: VideoUiStrings.moderationReviewLabel,
      primaryLabel: VideoUiStrings.reportVideoPrimaryAction,
      toneColor: AdColors.warning,
      primaryForegroundColor: AdColors.brandOn,
      onConfirm: () => _actions.report(video: widget.video, userId: userId),
    );
  }

  /// Navigation and refresh stay here — they need a route and this widget's
  /// playback — while the in-flight flag the rail reads lives with every
  /// other action.
  Future<void> _openAddVideo(VideoController controller) async {
    await _actions.runAddVideo(() async {
      await _videoManager.pauseAll(widget.contextKey);
      // The upload flow opens a preview player of its own and then runs an
      // ffmpeg pass; both want the resources this feed is only holding on to
      // in case the user comes straight back.
      await _videoManager.releaseControllersExcept(
        widget.contextKey,
        widget.videoUrl,
      );
      await _setWakelock(false);
      final result = await Get.to(() => const AddVideo());
      if (result == true) {
        final refreshed = widget.onRefreshRequested != null
            ? await widget.onRefreshRequested!()
            : await controller.refreshVideos();
        if (!refreshed) {
          _scheduleMaybePlay();
        }
      } else {
        _scheduleMaybePlay();
      }
    });
  }

  /// Opens the destination picker (WhatsApp, Telegram, Facebook, copy link,
  /// or the platform sheet for everything else), then records the share once
  /// one of them actually happened.
  ///
  /// The sheet needs a `BuildContext` and an anchor rect, so it stays here;
  /// the counter, the toast and the in-flight flag are the runner's.
  Future<void> _openShareOptions(BuildContext context) {
    // A link to a video the server has kept out of the public audience opens
    // "Vidéo indisponible" for everyone it is sent to, including the person
    // who sent it. `videoSharePage` applies exactly this condition before it
    // renders anything, and the app used to offer the share anyway.
    //
    // It is not a hypothetical state: a `ready` video leaves the public
    // audience the moment the player it shows sets their profile private, is
    // a minor, or is a managed player not published yet — and the owner goes
    // on seeing it in their own profile, share button and all.
    if (!_video.publicFeedVisible) {
      AdFeedback.info(
        VideoUiStrings.shareNotPublicTitle,
        VideoUiStrings.shareNotPublicMessage,
      );
      return Future<void>.value();
    }

    return showVideoShareOptions(
      context,
      onSystemShare: () => _dispatchShare(_shareViaSystemSheet),
      onWhatsApp: () => _dispatchShare(_shareViaWhatsApp),
      onTelegram: () => _dispatchShare(_shareViaTelegram),
      onFacebook: () => _dispatchShare(_shareViaFacebook),
      onCopyLink: () => _dispatchShare(_shareViaCopyLink),
    );
  }

  bool _sharing = false;

  // Opening a destination is not evidence that a message was sent.
  Future<void> _dispatchShare(
    Future<bool> Function(String shareUrl) send,
  ) async {
    if (_sharing || _actions.isRunning(VideoAction.share)) return;

    final shareUrl = VideoShareLinks.buildVideoUrl(widget.video.id);
    if (shareUrl == null || shareUrl.isEmpty) {
      unawaited(
        _observability.logActionFailure(
          action: 'shareVideo',
          videoId: widget.video.id,
          code: 'missing-share-url',
          message: VideoUiStrings.missingShareUrlLog,
          metadata: {
            'contextKey': widget.contextKey,
            'index': widget.currentIndex,
          },
        ),
      );
      showInfoToast(VideoUiStrings.missingShareUrl);
      return;
    }

    final video = widget.video;
    _sharing = true;
    try {
      final opened = await send(shareUrl);
      if (!opened || !mounted || _isDisposed || video.id != widget.video.id) return;
      final confirmed = await AdDialogs.confirm(
        context: context,
        title: VideoUiStrings.shareConfirmationTitle,
        message: VideoUiStrings.shareConfirmationMessage,
        confirmLabel: VideoUiStrings.shareSent,
        cancelLabel: MaterialLocalizations.of(context).cancelButtonLabel,
      );
      if (!confirmed || !mounted || _isDisposed || video.id != widget.video.id) return;
      await _actions.recordShare(video: video);
    } catch (error, stackTrace) {
      unawaited(
        _observability.logActionFailure(
          action: 'shareVideo',
          videoId: widget.video.id,
          code: 'client-share-exception',
          message: error.toString(),
          metadata: {
            'contextKey': widget.contextKey,
            'index': widget.currentIndex,
            'stackTrace': stackTrace.toString(),
          },
        ),
      );
      showErrorToast(VideoUiStrings.shareUnavailable);
    } finally {
      _sharing = false;
    }
  }

  Future<bool> _shareViaSystemSheet(String shareUrl) async {
    final thumbnailFiles = await _shareThumbnailFiles();
    final result = await SharePlus.instance.share(
      ShareParams(
        text: _buildShareText(shareUrl),
        title: VideoUiStrings.shareTitle,
        subject: VideoUiStrings.shareSubject,
        sharePositionOrigin: _sharePositionOrigin(),
        files: thumbnailFiles.isEmpty ? null : thumbnailFiles,
      ),
    );

    switch (result.status) {
      case ShareResultStatus.dismissed:
        // A share the user backed out of is not a share.
        return false;
      case ShareResultStatus.success:
      case ShareResultStatus.unavailable:
        return true;
    }
  }

  Future<bool> _shareViaWhatsApp(String shareUrl) {
    return _launchExternalShareLink(
      Uri.https('wa.me', '/', {'text': _buildShareText(shareUrl)}),
    );
  }

  /// Telegram's share widget attaches its own preview from `url`, so `text`
  /// carries only the caption — passing the link in both would show it
  /// twice in the composed message.
  Future<bool> _shareViaTelegram(String shareUrl) {
    return _launchExternalShareLink(
      Uri.https('t.me', '/share/url', {
        'url': shareUrl,
        'text': VideoUiStrings.buildShareText(
          shareUrl: '',
          caption: widget.video.caption,
          playerLine: _publisherShareLine(),
        ),
      }),
    );
  }

  /// Facebook's public share endpoint only ever takes a URL — it refuses to
  /// carry free text into the post — and pulls its preview from the `og:*`
  /// tags `videoSharePage` already serves for that same link.
  Future<bool> _shareViaFacebook(String shareUrl) {
    return _launchExternalShareLink(
      Uri.https('www.facebook.com', '/sharer/sharer.php', {'u': shareUrl}),
    );
  }

  /// `wa.me`, `t.me` and `facebook.com` are ordinary web links: `launchUrl`
  /// opens each inside its own app when installed and falls back to the
  /// browser otherwise — the same pattern already proven by the agency's
  /// WhatsApp contact link (`AdfootSupport.openWhatsApp`). Neither path
  /// reports back whether the user actually went through with the share
  /// once the app opened. Ask the sender before recording the share.
  ///
  /// A refusal used to be swallowed whole: `launchUrl` returning false, or
  /// throwing because the handset has no activity able to open the link at
  /// all, both came back here as a bare `false` with no log and no message.
  /// The user tapped WhatsApp, the sheet closed, and nothing whatsoever
  /// happened — on our side just as invisibly as on theirs. Both now say so.
  Future<bool> _launchExternalShareLink(Uri uri) async {
    try {
      final opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!opened) {
        _reportShareDestinationFailure(uri, 'share-destination-refused', null);
      }
      return opened;
    } catch (error) {
      _reportShareDestinationFailure(
        uri,
        'share-destination-exception',
        error,
      );
      return false;
    }
  }

  void _reportShareDestinationFailure(Uri uri, String code, Object? error) {
    unawaited(
      _observability.logActionFailure(
        action: 'shareVideo',
        videoId: widget.video.id,
        code: code,
        message: error?.toString() ?? 'launchUrl returned false',
        metadata: {
          // The host, never the query: `wa.me`'s carries the whole message
          // the user composed, caption included.
          'destination': uri.host,
          'contextKey': widget.contextKey,
          'index': widget.currentIndex,
        },
      ),
    );
    if (mounted && !_isDisposed) {
      showErrorToast(VideoUiStrings.shareDestinationFailed);
    }
  }

  Future<bool> _shareViaCopyLink(String shareUrl) async {
    await Clipboard.setData(ClipboardData(text: shareUrl));
    if (mounted && !_isDisposed) {
      showSuccessToast(VideoUiStrings.shareLinkCopied);
    }
    return false;
  }

  String _buildShareText(String shareUrl) {
    return VideoUiStrings.buildShareText(
      shareUrl: shareUrl,
      caption: widget.video.caption,
      playerLine: _publisherShareLine(),
    );
  }

  /// The publisher's name plus whatever of poste/club is on file, so a
  /// recruiter forwarding the link already carries the one fact that answers
  /// "who is this" — the same facts [_buildVideoMetadataOverlay] shows under
  /// the player's name on the video itself, formatted the same way.
  String? _publisherShareLine() {
    final publisher = widget.userController.usersCache[_video.subjectUid];
    final name = publisher?.nom.trim() ?? '';
    if (publisher == null || name.isEmpty) return null;

    final badge = PublisherHeadline.badge(
      role: publisher.role,
      position: publisher.football.positions.isEmpty
          ? (publisher.isCoach ? publisher.position : null)
          : publisher.football.positions.first.labelForCurrentLocale,
    );
    final details = PublisherHeadline.details(
      club:
          publisher.football.currentClubName ??
          publisher.team ??
          publisher.clubActuel,
      team: null,
      city: publisher.city,
    );

    return [
      name,
      badge,
      details,
    ].where((part) => part.trim().isNotEmpty).join(PublisherHeadline.separator);
  }

  /// Attaches the video's thumbnail to the native share sheet when it can be
  /// pulled quickly from the same cache the player already shows it from.
  ///
  /// Best-effort only: a text-only share sheet is a plain message on targets
  /// that expect an image (Instagram, SMS, ...), and a slow or failing fetch
  /// must never hold up the share the user already asked for — it gives up
  /// fast and falls back to the text-only share this already was.
  Future<List<XFile>> _shareThumbnailFiles() async {
    final thumbnailUrl = widget.video.thumbnailUrl.trim();
    if (thumbnailUrl.isEmpty) return const [];

    try {
      final file = await DefaultCacheManager()
          .getSingleFile(thumbnailUrl)
          .timeout(const Duration(seconds: 4));
      return [XFile(file.path)];
    } catch (_) {
      return const [];
    }
  }

  Rect? _sharePositionOrigin() {
    final renderObject = context.findRenderObject();
    if (renderObject is RenderBox && renderObject.hasSize) {
      return renderObject.localToGlobal(Offset.zero) & renderObject.size;
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // RELOAD
  // ---------------------------------------------------------------------------

  Future<void> _purgeAndReloadController({
    bool purgeCachedFile = false,
    bool preferDownloadedFile = false,
    String? recoveryReason,
    bool preferSmallestSource = false,
  }) async {
    if (_isDisposed) return;

    if (recoveryReason != null) {
      unawaited(
        _observability.logPlaybackRetry(
          videoId: widget.video.id,
          videoUrl: widget.videoUrl,
          contextKey: widget.contextKey,
          reason: recoveryReason,
          purgeCachedFile: purgeCachedFile,
          preferDownloadedFile: preferDownloadedFile,
          metadata: _playbackDiagnostics(),
        ),
      );
    }

    // Detach from UI before manager-level dispose to avoid rendering
    // a controller whose native player ID no longer exists.
    _bindPlayer(null);

    final resolvedUrl =
        _videoManager.getResolvedUrl(widget.contextKey, widget.videoUrl);
    await _videoManager.disposeUrls(widget.contextKey, [widget.videoUrl]);
    if (!kIsWeb && purgeCachedFile) {
      try {
        final cacheUrl = resolvedUrl ?? widget.videoUrl;
        // removeFile as well as deleting the bytes: deleting only the file
        // leaves the cache repository still holding a CacheObject that points
        // at nothing, so the entry lingers and counts against the store
        // forever. `getFileIfCached` tolerates that — it checks `exists()` —
        // but the phantom never expires on its own.
        await custom_cache.VideoCacheManager.removeCachedFile(cacheUrl);
        final file = await custom_cache.VideoCacheManager.getFileIfCached(
          cacheUrl,
        );
        if (file != null && await file.exists()) {
          await file.delete();
        }
      } catch (_) {}
    }
    _hasFirstFrame = false;
    _stopFirstFrameWatchdog();
    _stopStallWatchdog();
    if (mounted && !_isDisposed) setState(() {});
    unawaited(
      _attachOrInitialize(
        reuse: null,
        preferDownloadedFile: preferDownloadedFile,
        recoveryReason: recoveryReason,
        preferSmallestSource: preferSmallestSource,
      ),
    );
  }

  Future<void> _setWakelock(bool enable) async {
    if (_wakelockOn == enable) return;
    _wakelockOn = enable;
    try {
      enable ? await WakelockPlus.enable() : await WakelockPlus.disable();
    } catch (_) {}
  }
}
