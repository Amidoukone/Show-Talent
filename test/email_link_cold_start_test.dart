import 'dart:async';

import 'package:adfoot/config/app_environment.dart';
import 'package:adfoot/config/app_routes.dart';
import 'package:adfoot/main.dart';
import 'package:adfoot/services/auth/password_reset_flow.dart';
import 'package:adfoot/services/email_link_handler.dart';
import 'package:firebase_auth_platform_interface/firebase_auth_platform_interface.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_core_platform_interface/test.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

class _ResetAuth extends FirebaseAuthPlatform {
  final email = Completer<String>();

  @override
  FirebaseAuthPlatform delegateFor({required FirebaseApp app}) => this;

  @override
  FirebaseAuthPlatform setInitialValues({
    Object? currentUser,
    String? languageCode,
  }) => this;

  @override
  Future<String> verifyPasswordResetCode(String code) {
    expect(code, 'test-reset-code');
    return email.future;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    setupFirebaseCoreMocks();
    await Firebase.initializeApp();
  });

  testWidgets('cold reset link releases startup before Firebase answers', (
    tester,
  ) async {
    final auth = _ResetAuth();
    final original = FirebaseAuthPlatform.instance;
    FirebaseAuthPlatform.instance = auth;
    final messenger = tester.binding.defaultBinaryMessenger;
    const messages = MethodChannel('com.llfbandit.app_links/messages');
    const events = MethodChannel('com.llfbandit.app_links/events');
    messenger.setMockMethodCallHandler(
      messages,
      (_) async => Uri.https(
        AppEnvironmentConfig.emailLinkHost,
        '/__/auth/action',
        {'mode': 'resetPassword', 'oobCode': 'test-reset-code'},
      ).toString(),
    );
    messenger.setMockMethodCallHandler(events, (_) async => null);
    addTearDown(() async {
      await EmailLinkHandler.dispose();
      PasswordResetFlow.end();
      messenger.setMockMethodCallHandler(messages, null);
      messenger.setMockMethodCallHandler(events, null);
      FirebaseAuthPlatform.instance = original;
      Get.reset();
    });

    await tester.pumpWidget(
      AppStartupGate(
        bootstrap: EmailLinkHandler.init,
        readyBuilder: () => GetMaterialApp(
          home: const Text('navigator ready'),
          getPages: [
            GetPage(
              name: AppRoutes.resetPassword,
              page: () => Text(Get.arguments['email'] as String),
            ),
          ],
        ),
      ),
    );
    await tester.pump();
    expect(find.text('navigator ready'), findsOneWidget);
    expect(PasswordResetFlow.isInProgress, isTrue);
    auth.email.complete('player@example.invalid');
    await tester.pumpAndSettle();
    expect(Get.currentRoute, AppRoutes.resetPassword);
    expect(find.text('player@example.invalid'), findsOneWidget);
  });
}
