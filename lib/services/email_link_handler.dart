import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:adfoot/controller/user_controller.dart';
import 'package:adfoot/services/auth/auth_session_service.dart';
import 'package:adfoot/services/auth/password_reset_flow.dart';
import 'package:adfoot/utils/auth_error_mapper.dart';
import 'package:adfoot/widgets/ad_feedback.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';

import '../config/app_routes.dart';
import '../config/app_environment.dart';
import '../utils/email_action_link_parser.dart';
import '../utils/video_share_links.dart';
import 'pending_video_link.dart';

import 'package:adfoot/services/app_logger.dart';

/// Handles Firebase email verification links and password reset links.
/// Mobile listens to incoming app links. Web is handled elsewhere.
class EmailLinkHandler {
  static final AuthSessionService _authSessionService = AuthSessionService();
  static AppLinks? _appLinks;
  static StreamSubscription<Uri?>? _sub;
  static bool _initialized = false;
  static bool _isInitializing = false;
  static final Set<String> _handledOobCodes = <String>{};
  static String? _lastVideoLinkKey;
  static DateTime? _lastVideoLinkAt;

  static StreamController<void>? _verifiedCtrl;
  static Stream<void> get onEmailVerified {
    _verifiedCtrl ??= StreamController<void>.broadcast();
    return _verifiedCtrl!.stream;
  }

  static void _emitVerified() {
    try {
      _verifiedCtrl?.add(null);
    } catch (_) {}
  }

  static Set<String> get _allowedHosts =>
      AppEnvironmentConfig.emailLinkAllowedHosts;

  static void _logDebug(String message) {
    if (kDebugMode) {
      AppLogger.debug(message);
    }
  }

  /// Records a failure that a user is standing in front of.
  ///
  /// [_logDebug] is gated twice — by `kDebugMode` here and again by
  /// `AppLogger._shouldSendToRemote`, which drops `debug` unconditionally. In
  /// a release build it therefore writes nowhere at all, which is why a reset
  /// link that stopped working left no trace anywhere: not on the screen, not
  /// in Crashlytics, not in the client log. `error` reaches the remote logger
  /// without warning sampling, so a broken link flow can be seen rather than
  /// guessed at.
  static void _logIssue(
    String message, {
    Object? error,
    StackTrace? stackTrace,
  }) {
    AppLogger.error(
      message,
      source: 'email_link_handler',
      error: error,
      stackTrace: stackTrace,
    );
  }

  static Future<void> init() async {
    if (kIsWeb || Get.testMode || _initialized || _isInitializing) {
      return;
    }
    _isInitializing = true;

    try {
      _appLinks ??= AppLinks();

      try {
        // getInitialLink() reads an already-delivered platform Intent/
        // UserActivity -- no network, no disk -- so it resolves in
        // milliseconds on every device actually tested. The 5s ceiling this
        // used to carry (unchanged since the handler was first written, never
        // calibrated to a measured round-trip) meant that on the rare device
        // where the native side stalls, `AppBootstrap.initialize()` -- which
        // runs after the lightweight startup shell is rendered -- delayed the
        // real application for up to 5 real seconds on every single launch
        // without a pending
        // link, which is nearly all of them. 1.5s is still generous slack for
        // the call this actually is, while capping the worst case the user
        // sees as "the loader spins for a while".
        final initialUri = await _appLinks!.getInitialLink().timeout(
          const Duration(milliseconds: 1500),
          onTimeout: () => null,
        );
        if (initialUri != null) {
          // Claim the action now, but let bootstrap mount the navigator while
          // Firebase validates the code.
          unawaited(_dispatch(initialUri));
        }
      } on PlatformException catch (e) {
        _logIssue(
          'EmailLinkHandler.getInitialLink PlatformException: $e',
          error: e,
        );
      } catch (e, stack) {
        _logIssue(
          'EmailLinkHandler.getInitialLink unexpected: $e',
          error: e,
          stackTrace: stack,
        );
      }

      await _sub?.cancel();
      _sub = _appLinks!.uriLinkStream.listen(
        (Uri? uri) {
          if (uri != null) {
            unawaited(_dispatch(uri));
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          _logIssue(
            'EmailLinkHandler stream error: $error',
            error: error,
            stackTrace: stackTrace,
          );
        },
        cancelOnError: false,
      );
      _initialized = true;
    } catch (e, stack) {
      _logIssue(
        'EmailLinkHandler.init failed: $e',
        error: e,
        stackTrace: stack,
      );
      _initialized = false;
    } finally {
      _isInitializing = false;
    }
  }

  static Future<void> _dispatch(Uri link) async {
    try {
      await _handle(link);
    } catch (error, stack) {
      _logIssue(
        'Unable to handle incoming app link',
        error: error,
        stackTrace: stack,
      );
    }
  }

  static Future<bool> _handle(Uri link) async {
    final videoId = VideoShareLinks.extractVideoId(link);
    if (videoId != null) {
      return _handleVideoShareLink(videoId);
    }

    if (link.scheme != 'https' || !_allowedHosts.contains(link.host)) {
      _logDebug('EmailLinkHandler ignored an unsupported link.');
      return false;
    }

    final params = EmailActionLinkParser.extract(link);
    final mode = params['mode'];
    final oob = params['oobCode'];

    if (mode == 'resetPassword' && oob != null && oob.isNotEmpty) {
      return _handlePasswordResetLink(oob);
    }

    if (mode != 'verifyEmail' || oob == null || oob.isEmpty) {
      _logDebug('EmailLinkHandler ignored an unrelated link.');
      return false;
    }

    if (_handledOobCodes.contains(oob)) {
      _logDebug('EmailLinkHandler ignored duplicate verifyEmail oobCode.');
      return false;
    }
    _handledOobCodes.add(oob);

    try {
      await _authSessionService.applyEmailVerificationCode(oob);

      final user = _authSessionService.currentUser;
      if (user != null && user.emailVerified) {
        final snapshot = await _authSessionService
            .finalizeCurrentVerifiedSession(
              updateLastLogin: true,
              signOutOnInvalid: true,
            );
        if (Get.isRegistered<UserController>()) {
          await Get.find<UserController>().applyResolvedSessionSnapshot(
            snapshot,
          );
        } else {
          await _navigateWhenReady(
            () => Get.offAllNamed(snapshot.destination.routeName),
          );
        }
      } else if (user == null) {
        await _openLoginWithNotice(
          titleKey: 'verifyEmailVerifiedNoticeTitle',
          messageKey: 'verifyEmailVerifiedNoticeMessage',
          kind: 'success',
        );
      } else {
        await _navigateWhenReady(() {
          AdFeedback.info(
            'verifyEmailVerifiedNoticeTitle'.tr,
            'verifyEmailVerifiedNoticeMessage'.tr,
          );
        });
      }

      _emitVerified();
      _logDebug('EmailLinkHandler applied verifyEmail action successfully.');
      return true;
    } on FirebaseAuthException catch (e) {
      // The reset path already reasons this way and this one did not: the
      // code is claimed *before* the call, so a refusal that came from the
      // network rather than from the code itself burned the link for the
      // rest of the process — the second tap was dropped as a duplicate,
      // in silence. Re-tapping a genuinely expired link only shows the same
      // error again, which is the far cheaper failure of the two.
      _handledOobCodes.remove(oob);
      _logIssue('verifyEmail link refused (${e.code})', error: e);
      await _showLinkNoticeOrLogin(
        titleKey: 'verifyEmailLinkRefusedTitle',
        message: AuthErrorMapper.toMessage(e),
      );
      return false;
    } catch (e) {
      _handledOobCodes.remove(oob);
      _logIssue('verifyEmail link failed unexpectedly', error: e);
      await _showLinkNoticeOrLogin(
        titleKey: 'verifyEmailLinkRefusedTitle',
        messageKey: 'authUnexpectedErrorMessage',
      );
      return false;
    }
  }

  /// Opens the in-app reset screen for a link the user just tapped.
  ///
  /// Three things changed here, all of them things the user could see:
  ///
  /// 1. The flow is claimed *before* `verifyPasswordResetCode` — that call
  ///    reaches the network, and on a cold start `SplashScreen` and
  ///    `UserController` are resolving the session in parallel and about to
  ///    replace the whole stack. See [PasswordResetFlow].
  /// 2. The screen is installed with `offAllNamed`, not pushed. A push landed
  ///    on top of the splash route, so the first `offAllNamed` from either of
  ///    those two owners took it away again, and back from the reset screen
  ///    led to a splash that immediately re-resolved the session.
  /// 3. A refused code no longer fails in silence. An expired or already-used
  ///    link used to return `false` here and nothing else: the app simply
  ///    opened on the login screen with no hint that the link was the reason.
  ///    It now lands on login *with* the explanation, through the notice
  ///    arguments that screen already reads.
  static Future<bool> _handlePasswordResetLink(String oob) async {
    _logDebug('EmailLinkHandler detected resetPassword link.');

    if (_handledOobCodes.contains(oob)) {
      _logDebug('EmailLinkHandler ignored duplicate resetPassword oobCode.');
      return false;
    }
    _handledOobCodes.add(oob);

    PasswordResetFlow.begin();
    try {
      // The address the code belongs to, so the screen can name the account
      // being changed instead of asking for a password in the abstract.
      // Bounded because Firebase Auth calls do not time out on stalled mobile
      // sockets, which would otherwise strand the cold-start splash screen.
      final email = await FirebaseAuth.instance
          .verifyPasswordResetCode(oob)
          .timeout(const Duration(seconds: 20));

      final opened = await _navigateWhenReady(
        () => Get.offAllNamed(
          AppRoutes.resetPassword,
          arguments: <String, dynamic>{
            'oobCode': oob,
            if (email.trim().isNotEmpty) 'email': email.trim(),
          },
        ),
      );

      if (!opened) {
        // No screen was installed, so nothing will ever release the flow —
        // and an armed flow mutes session routing. Releasing it here is what
        // keeps a failed hand-off from stranding the app on the splash
        // screen, which would be a worse bug than the one being fixed.
        PasswordResetFlow.end();
        _handledOobCodes.remove(oob);
        return false;
      }

      return true;
    } on FirebaseAuthException catch (e) {
      PasswordResetFlow.end();
      // A refusal that came from the network rather than from the code itself
      // must not burn the link for a second tap.
      _handledOobCodes.remove(oob);
      _logIssue('resetPassword link refused (${e.code})', error: e);
      await _showLinkNoticeOrLogin(
        titleKey: 'emailLinkResetRefusedTitle',
        message: AuthErrorMapper.toMessage(e),
      );
      return false;
    } catch (e) {
      PasswordResetFlow.end();
      _handledOobCodes.remove(oob);
      _logIssue('resetPassword link failed unexpectedly', error: e);
      await _showLinkNoticeOrLogin(
        titleKey: 'emailLinkResetRefusedTitle',
        messageKey: 'emailLinkResetOpenFailedMessage',
      );
      return false;
    }
  }

  /// Shows link feedback in place when a signed-in user already has an active
  /// session so a refused link never strands them on LoginScreen without
  /// signing out; otherwise routes to LoginScreen with the notice attached.
  static Future<bool> _showLinkNoticeOrLogin({
    required String titleKey,
    String? message,
    String? messageKey,
    String kind = 'error',
  }) {
    if (_authSessionService.currentUser != null) {
      return _navigateWhenReady(() {
        final resolvedTitle = titleKey.tr;
        final resolvedMessage = message ?? (messageKey?.tr ?? '');
        if (kind == 'success') {
          AdFeedback.success(resolvedTitle, resolvedMessage);
        } else if (kind == 'info') {
          AdFeedback.info(resolvedTitle, resolvedMessage);
        } else {
          AdFeedback.error(resolvedTitle, resolvedMessage);
        }
      });
    }

    return _openLoginWithNotice(
      titleKey: titleKey,
      message: message,
      messageKey: messageKey,
      kind: kind,
    );
  }

  static Future<bool> _openLoginWithNotice({
    required String titleKey,
    String? message,
    String? messageKey,
    String kind = 'error',
  }) {
    // Evaluate `.tr` inside `_navigateWhenReady` so `GetMaterialApp` has
    // already registered `VideoUiTranslations` on cold starts.
    return _navigateWhenReady(
      () => Get.offAllNamed(
        AppRoutes.login,
        arguments: <String, dynamic>{
          'sessionNoticeTitle': titleKey.tr,
          'sessionNoticeMessage': message ?? (messageKey?.tr ?? ''),
          'sessionNoticeKind': kind,
        },
      ),
    );
  }

  /// Runs [navigate] as soon as there is a navigator to run it on.
  ///
  /// [init] can run while the startup shell is still mounting, so on a cold
  /// start there may briefly be no `Get.key.currentState` yet. The previous
  /// code guessed 300 ms and navigated blind; on a cold device that was
  /// regularly too early, and the call was simply lost. Poll instead,
  /// briefly, and give up rather than navigate into nothing.
  static Future<bool> _navigateWhenReady(void Function() navigate) async {
    for (var attempt = 0; attempt < 100; attempt++) {
      if (Get.key.currentState != null) {
        navigate();
        return true;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }

    _logIssue('gave up waiting for a navigator; link was dropped');
    return false;
  }

  static Future<bool> _handleVideoShareLink(String videoId) async {
    final now = DateTime.now();
    final lastAt = _lastVideoLinkAt;
    if (_lastVideoLinkKey == videoId &&
        lastAt != null &&
        now.difference(lastAt) < const Duration(seconds: 2)) {
      _logDebug('EmailLinkHandler ignored a duplicate video share link.');
      return false;
    }

    _lastVideoLinkKey = videoId;
    _lastVideoLinkAt = now;

    final routeArguments = PendingVideoLink.buildRouteArguments(videoId);

    // Armed before the session is resolved, not after it succeeds.
    //
    // `resolveSessionSafely` can answer `login` (the recipient of a shared
    // link is usually signed out) or `verifyEmail`, and neither of those
    // routes reads `videoId`. Holding it here is what lets the request be
    // replayed on the far side of the sign-in instead of being dropped on
    // the way through. The direct path below still passes the arguments as
    // before, and consuming them there is what stops the video from being
    // opened twice.
    PendingVideoLink.arm(videoId);

    try {
      final snapshot = await _authSessionService.resolveSessionSafely(
        _authSessionService.currentUser,
        waitForVerifiedUserDocument: true,
        syncVerifiedUserRecord: false,
        signOutOnInvalid: true,
      );

      if (Get.isRegistered<UserController>()) {
        await Get.find<UserController>().applyResolvedSessionSnapshot(
          snapshot,
          routeArguments: routeArguments,
        );
      } else {
        return await _navigateWhenReady(
          () => Get.offAllNamed(
            snapshot.destination.routeName,
            arguments: routeArguments,
          ),
        );
      }

      return true;
    } catch (e, stack) {
      _logIssue(
        'EmailLinkHandler video share route failed: $e',
        error: e,
        stackTrace: stack,
      );
      // Let the normal session gate choose a destination after a failure.
      await _navigateWhenReady(() {
        if (!PasswordResetFlow.isInProgress &&
            Get.currentRoute != AppRoutes.splash) {
          Get.offAllNamed(AppRoutes.splash);
        }
      });
      return false;
    }
  }

  /// Forgets what this session handled, without going deaf.
  ///
  /// Sign-out used to call [dispose], which cancels the app-link
  /// subscription — and nothing ever called [init] again, so for the rest of
  /// the process the app received no links at all. That is the exact state a
  /// user is in when they need a reset most: they signed out, asked for the
  /// link from the login screen, and tapped it while the app was still alive
  /// in the background. The link reached `MainActivity` (launchMode is
  /// singleTop, so it arrives as a new intent, not a fresh start) and was
  /// dropped with no listener to receive it — the app just came to the
  /// foreground on the login screen, which is precisely "l'application
  /// s'ouvre directement".
  ///
  /// Only the per-session state is cleared here. [dispose] stays for real
  /// teardown, which in practice means tests.
  static void resetForNewSession() {
    _handledOobCodes.clear();
    _lastVideoLinkKey = null;
    _lastVideoLinkAt = null;
    // Signing out, or being evicted, ends the intent that a pending link
    // belonged to. Replaying it into whatever session comes next would open
    // a video nobody on this side of the sign-out asked for.
    PendingVideoLink.clear();
    PasswordResetFlow.end();
  }

  static Future<void> dispose() async {
    await _sub?.cancel();
    _sub = null;
    _appLinks = null;
    _initialized = false;
    _isInitializing = false;
    _handledOobCodes.clear();
    _lastVideoLinkKey = null;
    _lastVideoLinkAt = null;
    PendingVideoLink.clear();
    await _verifiedCtrl?.close();
    _verifiedCtrl = null;
  }
}
