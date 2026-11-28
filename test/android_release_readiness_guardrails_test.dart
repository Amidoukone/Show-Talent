import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('android release builds stay optimized for staging and production', () {
    final gradle = File('android/app/build.gradle').readAsStringSync();
    final settingsGradle = File('android/settings.gradle').readAsStringSync();
    final wrapper = File(
      'android/gradle/wrapper/gradle-wrapper.properties',
    ).readAsStringSync();

    expect(settingsGradle, contains('com.android.application" version "9.3.'));
    expect(wrapper, contains('gradle-9.5.0-bin.zip'));
    expect(gradle, contains('compileSdk = 36'));
    expect(gradle, contains('targetSdk = 36'));
    expect(gradle, contains('ndkVersion = "29.0.13599879"'));
    expect(gradle, contains('minifyEnabled true'));
    expect(gradle, contains('shrinkResources true'));
    // Uncompressed on purpose: 16 KB compliance comes from NDK ELF alignment,
    // not from this flag, and compressing duplicated every .so on the device
    // (APK copy + copy extracted into /data at install).
    expect(gradle, contains('useLegacyPackaging false'));
    expect(
      gradle,
      contains('rootProject.file(keystoreProperties["storeFile"])'),
    );
    expect(gradle, isNot(contains('enableReleaseOptimization')));
    expect(gradle, isNot(contains('isStagingReleaseTask')));
  });

  test('android readiness gate enforces release optimization', () {
    final script = File(
      'scripts/check-android-release-readiness.ps1',
    ).readAsStringSync();

    expect(script, contains('minifyEnabled=true'));
    expect(script, contains('shrinkResources=true'));
    expect(script, contains('JDK 21'));
    // The gate must measure the JDK `flutter build` will really use, not
    // one of its own choosing. It used to prefer Android Studio's runtime
    // and so printed "Detected Java major: 25" while
    // `flutter config --jdk-dir` kept the build on JDK 17 -- where AGP
    // 9.3's lint worker dies on NoSuchMethodError
    // java.util.List.removeLast(), a Java 21 method. The gate passed; the
    // release build did not.
    expect(script, contains('function Get-FlutterConfiguredJdkDir'));
    expect(script, contains('flutter config --list'));
    expect(script, contains(r'jdk-dir:\s*(.+?)'));
    // jdk-dir ahead of JAVA_HOME, exactly the order Flutter resolves in.
    expect(
      script.indexOf('Get-FlutterConfiguredJdkDir\n'),
      lessThan(script.indexOf('GetEnvironmentVariable("JAVA_HOME", "User")')),
    );
    expect(script, contains('cmdline-tools/latest/bin/sdkmanager.bat'));
    expect(script, contains(r'$expectedAgpVersionLabel = "9.3.x"'));
    expect(script, contains(r'$expectedBuildToolsVersion = "36.0.0"'));
    expect(script, contains(r'$expectedNdkVersion = "29.0.13599879"'));
    expect(script, contains('16 KB page-size'));
    expect(script, contains('useLegacyPackaging=false'));
    expect(script, contains('release keystore SHA-256'));
    expect(script, contains('assetlinks.json fingerprint for org.adfoot.app'));
    expect(script, contains('storeFile relative to the android rootProject'));
    expect(script, contains('UTF-8 BOM'));
    expect(script, contains('RequirePlayIntegrityAppCheck'));
    expect(script, contains('App Check debug provider is configured'));
  });

  test('production release config keeps App Check enabled', () {
    final productionTemplate = File(
      'config/mobile/production.example.json',
    ).readAsStringSync();
    final productionNextTemplate = File(
      'config/mobile/production-next.example.json',
    ).readAsStringSync();
    final productionEnv = File(
      'functions/.env.production.example',
    ).readAsStringSync();
    final mobileConfigCheck = File(
      'scripts/check-mobile-firebase-config.ps1',
    ).readAsStringSync();
    final buildScript = File(
      'scripts/build-android-release.ps1',
    ).readAsStringSync();
    final runScript = File(
      'scripts/flutter-run-mobile-env.ps1',
    ).readAsStringSync();
    final appCheckService = File(
      'lib/services/app_check_service.dart',
    ).readAsStringSync();
    final appBootstrap = File(
      'lib/config/app_bootstrap.dart',
    ).readAsStringSync();
    final packageJson = File('package.json').readAsStringSync();
    final appCheckDebugScript = File(
      'scripts/configure-mobile-appcheck-debug.mjs',
    ).readAsStringSync();
    final mobileConfigReadme = File(
      'config/mobile/README.md',
    ).readAsStringSync();
    final gitignore = File('.gitignore').readAsStringSync();

    expect(productionTemplate, contains('"APP_CHECK_ENABLED": "true"'));
    expect(productionNextTemplate, contains('"APP_CHECK_ENABLED": "true"'));
    expect(productionEnv, contains('ENFORCE_APPCHECK=true'));
    expect(mobileConfigCheck, contains('APP_CHECK_ENABLED must be true'));
    expect(mobileConfigCheck, contains('RequirePlayIntegrityAppCheck'));
    expect(
      mobileConfigCheck,
      contains('App Check debug provider is configured'),
    );
    expect(buildScript, contains('Missing required mobile config file'));
    expect(buildScript, contains('Mobile config APP_ENV'));
    expect(buildScript, contains('APP_CHECK_ENABLED must be true'));
    expect(buildScript, contains('RequirePlayIntegrityAppCheck'));
    expect(
      buildScript,
      contains(r'$preflightArgs += "-RequirePlayIntegrityAppCheck"'),
    );
    expect(buildScript, contains('Test-MobileConfigUsesAppCheckDebugProvider'));
    expect(buildScript, contains(r'$dartDefines["APP_ENV"] = $Environment'));
    expect(runScript, contains('function Mask-PreviewArg'));
    expect(runScript, contains('KEY|SECRET|TOKEN|PASSWORD'));
    // A tester exercises the release variant, and asking for it must not
    // depend on PowerShell argument binding. A trailing `--release` is a
    // VALUE to PowerShell, not a parameter name, so it lands in the first
    // free positional slot (-Target, then -DeviceId) instead of
    // $AdditionalArgs, and the run fails without naming the cause.
    expect(runScript, contains(r'[switch]$Release'));
    expect(runScript, contains(r'if ($Release -and -not $alreadyAskedForRelease)'));
    expect(appCheckService, contains('APP_CHECK_ANDROID_PROVIDER'));
    expect(appCheckService, contains('AppEnvironmentConfig.isProduction'));
    expect(appCheckService, contains('_environmentRequiresAppCheck'));
    expect(appCheckService, contains('TargetPlatform.android'));
    expect(appCheckService, contains('AndroidDebugProvider'));
    expect(appCheckService, contains('AndroidPlayIntegrityProvider'));
    expect(appCheckService, contains('static Future<String?> getToken'));
    expect(appCheckService, contains('static Future<bool> ensureReady'));
    expect(appCheckService, contains('_activationFuture ??= _activate'));
    expect(appCheckService, contains('developer.log'));
    // App Check activation must never be awaited on the startup path: doing
    // so froze the splash for the whole Play Integrity timeout on every cold
    // start. Guard both halves of that contract.
    expect(appBootstrap, contains('unawaited(AppCheckService.initialize())'));
    expect(appBootstrap, isNot(contains('await AppCheckService.initialize()')));
    expect(appCheckService, contains('_scheduleActivationRetry'));
    expect(appCheckService, isNot(contains('AppLogger.error')));
    expect(packageJson, contains('mobile:appcheck:debug:production'));
    expect(packageJson, contains('release:config:validate:playstore'));
    expect(packageJson, contains('release:android:check:playstore'));
    expect(packageJson, contains('release:android:bundle:playstore'));
    expect(appCheckDebugScript, contains('firebaseappcheck.googleapis.com'));
    expect(appCheckDebugScript, contains('APP_CHECK_ANDROID_DEBUG_TOKEN'));
    expect(appCheckDebugScript, contains('--write-config'));
    expect(
      appCheckDebugScript,
      contains('Debug token: <written to ignored local config>'),
    );
    expect(appCheckDebugScript, isNot(contains('Debug token: \${token}')));
    expect(mobileConfigReadme, contains('Pre-Play-Store App Check validation'));
    expect(mobileConfigReadme, contains('Final Play Store guard'));
    expect(mobileConfigReadme, contains('release:android:bundle:playstore'));
    expect(gitignore, contains('/config/mobile/*.json'));
    expect(gitignore, contains('/artifacts/'));
    expect(gitignore, contains('/android/.kotlin/'));
  });

  test('production app links include public domain auth actions', () {
    final manifest = File(
      'android/app/src/main/AndroidManifest.xml',
    ).readAsStringSync();

    expect(manifest, contains(r'android:host="${adfootLinkHost}"'));
    final gradle = File('android/app/build.gradle').readAsStringSync();
    expect(gradle, matches(RegExp(r'production\s*\{[^}]*manifestPlaceholders\.adfootLinkHost = "adfoot\.org"')));
    expect(manifest, contains('android:pathPrefix="/__/auth/action"'));
    expect(manifest, contains('android:pathPrefix="/account/reset"'));
    expect(manifest, contains('android:pathPrefix="/account/verify"'));
    expect(manifest, contains('android:pathPrefix="/v/"'));
  });

  test('android signing setup command generates the upload keystore', () {
    final packageJson = File('package.json').readAsStringSync();
    final setupScript = File(
      'scripts/setup-android-signing.ps1',
    ).readAsStringSync();

    expect(
      packageJson,
      contains('setup-android-signing.ps1 -GenerateKeystore'),
    );
    expect(
      packageJson,
      contains(
        'build-android-release.ps1 -Environment production -ReleaseGate -Clean',
      ),
    );
    expect(
      packageJson,
      contains(
        'setup-android-signing.ps1 -GenerateKeystore -RegenerateKeystore -Force',
      ),
    );
    expect(setupScript, contains('New StorePassword'));
    expect(setupScript, contains('at least 12 characters'));
    expect(setupScript, contains('Get-RelativePathCompat'));
    expect(setupScript, contains('UTF8Encoding(\$false)'));
    expect(setupScript, contains('WriteAllLines'));
    expect(setupScript, contains('Keystore already exists, reusing it'));
    expect(
      setupScript,
      contains('android/key.properties already exists, refreshing it'),
    );
    expect(setupScript, contains('L=Bamako, ST=Bamako, C=ML'));
    expect(
      setupScript,
      contains('-RegenerateKeystore requires -GenerateKeystore'),
    );
    expect(setupScript, isNot(contains('[System.IO.Path]::GetRelativePath')));
  });

  test(
    'android release build accepts only validated Flutter debug-symbol false negatives',
    () {
      final buildScript = File(
        'scripts/build-android-release.ps1',
      ).readAsStringSync();

      expect(buildScript, contains('Test-AabContainsFlutterDebugSymbols'));
      expect(buildScript, contains('Clear-AndroidAppBundleOutput'));
      expect(buildScript, contains('Clear-GeneratedBuildDirectory'));
      expect(buildScript, contains('ConvertTo-LongPath'));
      expect(buildScript, isNot(contains(r'$fullPath.Length -ge 240')));
      expect(buildScript, contains(r'return "\\?\$fullPath"'));
      expect(buildScript, contains('Remove-DirectoryWithRetry'));
      expect(buildScript, contains('[System.IO.Directory]::Delete'));
      expect(buildScript, contains('Move-StaleBuildDirectory'));
      expect(buildScript, contains('[System.IO.Path]::GetTempPath()'));
      expect(buildScript, contains('adfoot-stale-build-cleanup'));
      expect(buildScript, contains('Skipping flutter clean'));
      expect(buildScript, contains('flutter pub get'));
      expect(buildScript, contains('New-AndroidReleaseBuildLock'));
      expect(buildScript, contains('Assert-NoConflictingAndroidBuildProcess'));
      expect(buildScript, contains('flutter_tester'));
      expect(
        buildScript,
        contains(
          'BUNDLE-METADATA/com\\.android\\.tools\\.build\\.debugsymbols',
        ),
      );
      expect(buildScript, contains('Get-AndroidAppBundleVariantDirectory'));
      expect(buildScript, contains('wasProducedByThisBuild'));
      expect(
        buildScript,
        contains('apkanalyzer/cmdline-tools debug-symbol check false negative'),
      );
    },
  );
}
