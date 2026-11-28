import 'package:adfoot/controller/user_controller.dart';
import 'dart:async';

import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/screens/signup_screen.dart';
import 'package:adfoot/services/auth/auth_diagnostics.dart';
import 'package:adfoot/services/auth/auth_session_service.dart';
import 'package:adfoot/theme/ad_colors.dart';
import 'package:adfoot/theme/ad_tokens.dart';
import 'package:adfoot/utils/auth_error_mapper.dart';
import 'package:adfoot/widgets/ad_button.dart';
import 'package:adfoot/widgets/ad_feedback.dart';
import 'package:adfoot/widgets/ad_surface_card.dart';
import 'package:adfoot/widgets/ad_text_field.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final AuthSessionService _authSessionService = AuthSessionService();

  final _emailController = TextEditingController();
  final _passwordController = TextEditingController();

  final _formKey = GlobalKey<FormState>();
  bool _isLoading = false;
  bool _isResettingPassword = false;
  String? _sessionNoticeTitle;
  String? _sessionNoticeMessage;
  String _sessionNoticeKind = 'error';
  Map<String, dynamic>? _postLoginRouteArguments;

  bool get _isBusy => _isLoading || _isResettingPassword;

  /// Above AuthSessionService's own 45s handshake ceiling, so its specific
  /// messages win in the ordinary case and this only catches what it missed.
  static const Duration _signInTimeout = Duration(seconds: 60);

  bool _sessionNoticeCaptured = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Not in initState: _captureSessionNotice reads AppLocalizations.of
    // (context) unconditionally, and Flutter forbids depending on an
    // inherited widget -- Localizations included -- until after initState
    // returns. didChangeDependencies is the framework's prescribed place
    // for exactly this; doing it in initState throws
    // "dependOnInheritedWidgetOfExactType... called before initState()
    // completed" the moment this screen mounts.
    if (!_sessionNoticeCaptured) {
      _sessionNoticeCaptured = true;
      _captureSessionNotice();
    }
  }

  @override
  void dispose() {
    _emailController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  Future<void> _login() async {
    if (_isBusy) {
      return;
    }

    FocusScope.of(context).unfocus();

    if (!_formKey.currentState!.validate()) {
      return;
    }

    final l10n = AppLocalizations.of(context)!;
    setState(() => _isLoading = true);

    try {
      // Belt and braces over AuthSessionService's own deadlines. This screen
      // owns the spinner, so it is the only place that can promise the spinner
      // always stops: whatever the service does — including a future change
      // that reintroduces an unbounded await — the user gets an error they can
      // act on instead of a loader turning forever with the app never opening.
      final snapshot = await _authSessionService
          .signInWithEmailAndPassword(
            email: _emailController.text.trim(),
            password: _passwordController.text,
          )
          .timeout(
            _signInTimeout,
            onTimeout: () => throw AuthFlowException(l10n.loginTimeoutMessage),
          );

      if (snapshot.destination == AuthSessionDestination.login) {
        _showErrorSnackbar(
          snapshot.failureMessage ??
              snapshot.failure?.loginMessage ??
              l10n.loginFailureDefaultMessage,
          title: snapshot.failureTitle ?? l10n.loginFailureTitle,
        );
        return;
      }

      final userController = Get.find<UserController>();
      await userController
          .applyResolvedSessionSnapshot(
            snapshot,
            routeArguments: _postLoginRouteArguments,
          )
          .timeout(
            const Duration(seconds: 12),
            onTimeout: () => userController.kickstart(),
          );
    } on FirebaseAuthException catch (error, stackTrace) {
      _reportInfrastructureAuthFailure(error, stackTrace, stage: 'login');
      _showErrorSnackbar(AuthErrorMapper.toMessage(error));
    } on AuthFlowException catch (error) {
      _showErrorSnackbar(error.message);
    } catch (_) {
      _showErrorSnackbar(l10n.loginUnexpectedError);
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  Future<void> _resetPassword() async {
    if (_isBusy) {
      return;
    }

    final l10n = AppLocalizations.of(context)!;
    final email = _emailController.text.trim();
    final emailError = _validateEmailValue(email);
    if (emailError != null) {
      _showErrorSnackbar(emailError, title: l10n.resetPasswordFailureTitle);
      return;
    }

    if (mounted) {
      setState(() => _isResettingPassword = true);
    }

    try {
      await _authSessionService.sendPasswordResetEmail(email: email);

      // The spam folder is named on purpose. The link is sent by Firebase
      // Auth's own mailer from noreply@<projet>.firebaseapp.com, a domain
      // that carries none of Adfoot's DNS reputation, and testers reported
      // finding it filtered. Until the sender moves to an authenticated
      // adfoot.org address, telling the user where to look is the difference
      // between a reset that works and one they believe never arrived.
      AdFeedback.success(
        l10n.resetPasswordEmailSentTitle,
        l10n.resetPasswordEmailSentMessage(email),
        duration: const Duration(seconds: 6),
      );
    } on FirebaseAuthException catch (error, stackTrace) {
      _reportInfrastructureAuthFailure(
        error,
        stackTrace,
        stage: 'password_reset',
      );
      _showErrorSnackbar(
        AuthErrorMapper.toMessage(error),
        title: l10n.resetPasswordFailureTitle,
      );
    } on AuthFlowException catch (error) {
      _showErrorSnackbar(error.message, title: l10n.resetPasswordFailureTitle);
    } catch (_) {
      _showErrorSnackbar(
        l10n.resetPasswordGenericFailureMessage,
        title: l10n.resetPasswordFailureTitle,
      );
    } finally {
      if (mounted) {
        setState(() => _isResettingPassword = false);
      }
    }
  }

  void _reportInfrastructureAuthFailure(
    FirebaseAuthException error,
    StackTrace stackTrace, {
    required String stage,
  }) {
    // A release login can fail before there is an authenticated session.
    // Crashlytics records the Firebase code and underlying error without
    // logging the email or password entered into the form.
    if (error.code == 'internal-error' ||
        error.code == 'invalid-api-key' ||
        error.code == 'app-not-authorized' ||
        error.code == 'operation-not-allowed') {
      AuthDiagnostics.failure(
        'Firebase Auth request failed (${error.code})',
        stage: stage,
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  String? _validateEmailValue(String value) {
    final l10n = AppLocalizations.of(context)!;
    final normalized = value.trim();
    if (normalized.isEmpty) {
      return l10n.loginEmailRequired;
    }
    final ok = RegExp(
      r'^[\w\.\-+]+@([\w\-]+\.)+[\w\-]{2,}$',
    ).hasMatch(normalized);
    if (!ok) {
      return l10n.loginEmailInvalid;
    }
    return null;
  }

  void _captureSessionNotice() {
    final l10n = AppLocalizations.of(context)!;
    Map<String, String>? notice;

    final args = Get.arguments;
    if (args is Map) {
      _postLoginRouteArguments = _extractPostLoginRouteArguments(args);

      final prefillEmail = args['prefillEmail']?.toString().trim();
      if (prefillEmail != null && prefillEmail.isNotEmpty) {
        _emailController.text = prefillEmail;
      }

      final title = args['sessionNoticeTitle']?.toString().trim();
      final message = args['sessionNoticeMessage']?.toString().trim();
      final kind = args['sessionNoticeKind']?.toString().trim().toLowerCase();
      if (message != null && message.isNotEmpty) {
        notice = <String, String>{
          'sessionNoticeTitle': (title == null || title.isEmpty)
              ? l10n.loginDefaultSessionNoticeTitle
              : title,
          'sessionNoticeMessage': message,
          'sessionNoticeKind': (kind == null || kind.isEmpty) ? 'error' : kind,
        };
      }
    }

    notice ??= Get.find<UserController>().consumePendingSessionNotice();
    if (notice == null) {
      return;
    }

    final title = notice['sessionNoticeTitle']?.trim();
    final message = notice['sessionNoticeMessage']?.trim();
    if (message == null || message.isEmpty) {
      return;
    }

    _sessionNoticeTitle = (title == null || title.isEmpty)
        ? l10n.loginDefaultSessionNoticeTitle
        : title;
    _sessionNoticeMessage = message;
    _sessionNoticeKind =
        notice['sessionNoticeKind']?.trim().toLowerCase() ?? 'error';
  }

  Map<String, dynamic>? _extractPostLoginRouteArguments(
    Map<dynamic, dynamic> args,
  ) {
    final videoId = args['videoId']?.toString().trim();
    final focusVideoId = args['focusVideoId']?.toString().trim();
    final hasVideoTarget =
        (videoId != null && videoId.isNotEmpty) ||
        (focusVideoId != null && focusVideoId.isNotEmpty);

    if (!hasVideoTarget) {
      return null;
    }

    return <String, dynamic>{
      'tab': args['tab'] is int ? args['tab'] : 0,
      'refresh': args['refresh'] == true,
      if (videoId != null && videoId.isNotEmpty) 'videoId': videoId,
      if (focusVideoId != null && focusVideoId.isNotEmpty)
        'focusVideoId': focusVideoId,
      'autoplay': args['autoplay'] != false,
      if (args['source'] != null) 'source': args['source'].toString(),
    };
  }

  void _showErrorSnackbar(String message, {String? title}) {
    AdFeedback.error(
      title ?? AppLocalizations.of(context)!.loginSnackbarDefaultTitle,
      message,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    final isSuccessNotice = _sessionNoticeKind == 'success';
    final noticeBackground = isSuccessNotice
        ? cs.primaryContainer.withValues(alpha: 0.95)
        : AdColors.error.withValues(alpha: 0.95);
    final noticeBorder = isSuccessNotice
        ? cs.primary.withValues(alpha: 0.18)
        : cs.error.withValues(alpha: 0.18);
    final noticeForeground = isSuccessNotice
        ? cs.onPrimaryContainer
        : AdColors.white;
    final noticeIcon = isSuccessNotice
        ? Icons.verified_outlined
        : Icons.gpp_bad_outlined;

    return Scaffold(
      backgroundColor: cs.surface,
      body: DecoratedBox(
        decoration: BoxDecoration(
          gradient: RadialGradient(
            center: const Alignment(0, -0.85),
            radius: 1.15,
            colors: <Color>[
              AdColors.brand.withValues(alpha: 0.12),
              AdColors.surface,
            ],
          ),
        ),
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(
              horizontal: AdSpacing.lg,
              vertical: AdSpacing.xl,
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: AdSurfaceCard(
                showTouchlineAccent: true,
                child: Form(
                key: _formKey,
                autovalidateMode: AutovalidateMode.disabled,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_sessionNoticeMessage != null) ...[
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: noticeBackground,
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(color: noticeBorder),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(noticeIcon, color: noticeForeground),
                            const SizedBox(width: AdSpacing.sm),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    _sessionNoticeTitle ??
                                        l10n.loginDefaultSessionNoticeTitle,
                                    style: Theme.of(context)
                                        .textTheme
                                        .titleSmall
                                        ?.copyWith(
                                          color: noticeForeground,
                                          fontWeight: FontWeight.w800,
                                        ),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    _sessionNoticeMessage!,
                                    style: Theme.of(context)
                                        .textTheme
                                        .bodyMedium
                                        ?.copyWith(
                                          color: noticeForeground.withValues(
                                            alpha: .92,
                                          ),
                                          height: 1.35,
                                        ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: AdSpacing.lg),
                    ],
                    Align(
                      alignment: Alignment.center,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(16),
                        child: Image.asset(
                          'assets/logo.png',
                          height: 80,
                          fit: BoxFit.contain,
                        ),
                      ),
                    ),
                    const SizedBox(height: AdSpacing.md),
                    Text(
                      l10n.loginScreenTitle,
                      style: Theme.of(context).textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.w800,
                        color: cs.onSurface,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: AdSpacing.xs),
                    Text(
                      l10n.loginScreenSubtitle,
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: cs.onSurface.withValues(alpha: .7),
                        fontWeight: FontWeight.w600,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: AdSpacing.xl),
                    AdTextField(
                      controller: _emailController,
                      label: l10n.loginEmailLabel,
                      keyboardType: TextInputType.emailAddress,
                      prefixIcon: const Icon(Icons.email_outlined),
                      validator: (v) => _validateEmailValue(v ?? ''),
                    ),
                    const SizedBox(height: AdSpacing.md),
                    AdTextField(
                      controller: _passwordController,
                      label: l10n.loginPasswordLabel,
                      isPassword: true,
                      prefixIcon: const Icon(Icons.lock_outline),
                      validator: (v) => (v == null || v.isEmpty)
                          ? l10n.loginPasswordRequired
                          : null,
                      onSubmitted: _login,
                    ),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton(
                        onPressed: _isBusy ? null : _resetPassword,
                        child: Text(l10n.loginForgotPassword),
                      ),
                    ),
                    const SizedBox(height: AdSpacing.xs),
                    AdButton(
                      label: l10n.loginSubmit,
                      onPressed: _isBusy ? null : _login,
                      loading: _isLoading,
                      leading: Icons.login_rounded,
                      kind: AdButtonKind.primary,
                    ),
                    const SizedBox(height: AdSpacing.sm),
                    Text(
                      l10n.loginAdminManagedNotice,
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: cs.onSurface.withValues(alpha: .7),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: AdSpacing.xs),
                    Wrap(
                      alignment: WrapAlignment.center,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          l10n.loginNewHere,
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(
                                color: cs.onSurface.withValues(alpha: .8),
                                fontWeight: FontWeight.w600,
                              ),
                        ),
                        TextButton(
                          onPressed: _isBusy
                              ? null
                              : () => Get.to(() => const SignUpScreen()),
                          child: Text(l10n.loginGetAccess),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
      ),
    );
  }
}
