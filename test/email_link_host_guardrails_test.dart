import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
      'android app links support Firebase auth domains for active environments',
      () {
    final content =
        File('android/app/src/main/AndroidManifest.xml').readAsStringSync();

    expect(content, contains(r'android:host="${adfootLinkHost}"'));
    expect(content, isNot(contains('adfoot-production.firebaseapp.com')));
    final gradle = File('android/app/build.gradle').readAsStringSync();
    expect(gradle, matches(RegExp(r'staging\s*\{[^}]*manifestPlaceholders\.adfootLinkHost = "adfoot-staging\.firebaseapp\.com"')));
    final production = File('android/app/src/production/AndroidManifest.xml').readAsStringSync();
    expect(production, contains('android:host="adfoot-production.firebaseapp.com"'));
    expect(production, contains('android:pathPrefix="/__/auth/action"'));
    expect(content, contains('android:pathPrefix="/__/auth/action"'));
  });

  test('ios associated domains match each build environment', () {
    for (final entitlementsPath in const <String>[
      'ios/Runner/Runner.entitlements',
      'ios/Runner/Runner-Distribution.entitlements',
    ]) {
      expect(
        File(entitlementsPath).readAsStringSync(),
        contains(r'applinks:$(ADFOOT_LINK_HOST)'),
      );
    }

    for (final prodConfig in const <String>[
      'ios/Flutter/Debug.xcconfig',
      'ios/Flutter/Release.xcconfig',
    ]) {
      expect(
        File(prodConfig).readAsStringSync(),
        contains('ADFOOT_LINK_HOST=adfoot.org'),
      );
    }

    for (final nonProdConfig in const <String>[
      'ios/Flutter/Debug-staging.xcconfig',
      'ios/Flutter/Profile-staging.xcconfig',
      'ios/Flutter/Release-staging.xcconfig',
      'ios/Flutter/Debug-local.xcconfig',
      'ios/Flutter/Profile-local.xcconfig',
      'ios/Flutter/Release-local.xcconfig',
    ]) {
      expect(
        File(nonProdConfig).readAsStringSync(),
        contains('ADFOOT_LINK_HOST=adfoot-staging.firebaseapp.com'),
      );
    }
  });
}
