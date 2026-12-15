import 'package:adfoot/config/app_environment.dart';
import 'package:adfoot/utils/video_share_links.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const productionHost = 'adfoot.org';
  const stagingHost = 'adfoot-staging.firebaseapp.com';
  const environment = String.fromEnvironment(
    'APP_ENV',
    defaultValue: 'production',
  );
  const host = environment == 'production' ? productionHost : stagingHost;
  group('VideoShareLinks', () {
    test('builds stable public video URLs', () {
      expect(
        VideoShareLinks.buildVideoUrl('abc_123-def'),
        'https://$host/v/abc_123-def',
      );
    });

    test('rejects invalid video IDs before sharing', () {
      expect(VideoShareLinks.buildVideoUrl(''), isNull);
      expect(VideoShareLinks.buildVideoUrl('../secret'), isNull);
      expect(VideoShareLinks.buildVideoUrl('abc'), isNull);
    });

    test('extracts video IDs from public share links', () {
      expect(
        VideoShareLinks.extractVideoId(
          Uri.parse('https://$host/v/abc_123-def?utm=share'),
        ),
        'abc_123-def',
      );
    });

    test('ignores unsupported hosts and paths', () {
      const otherHost = environment == 'production'
          ? stagingHost
          : productionHost;
      expect(
        VideoShareLinks.extractVideoId(Uri.https(otherHost, '/v/abc_123-def')),
        isNull,
      );
      expect(
        VideoShareLinks.extractVideoId(
          Uri.parse('https://firebasestorage.googleapis.com/v/abc_123-def'),
        ),
        isNull,
      );
      expect(
        VideoShareLinks.extractVideoId(
          Uri.parse('https://$host/videos/abc_123-def'),
        ),
        isNull,
      );
    });
  });

  // The scheme is the only route out of an in-app browser: WhatsApp and
  // Facebook keep an https link inside their own webview, and iOS ignores a
  // Universal Link pointing back at the domain it is already serving. The
  // share page emits `<scheme>://v/<id>` for exactly that case, so the app
  // has to answer it as readily as it answers the https form.
  group('VideoShareLinks app scheme', () {
    final scheme = AppEnvironmentConfig.appLinkScheme;

    test('mirrors the environment', () {
      const expected = environment == 'production'
          ? 'adfoot'
          : environment == 'staging'
          ? 'adfoot-staging'
          : 'adfoot-local';
      expect(scheme, expected);
    });

    test('builds a scheme URI for a valid id', () {
      expect(
        VideoShareLinks.buildAppVideoUri('abc_123-def').toString(),
        '$scheme://v/abc_123-def',
      );
      expect(VideoShareLinks.buildAppVideoUri('abc'), isNull);
    });

    test('extracts video IDs from the scheme form', () {
      expect(
        VideoShareLinks.extractVideoId(Uri.parse('$scheme://v/abc_123-def')),
        'abc_123-def',
      );
    });

    test('tolerates the single-slash spelling', () {
      expect(
        VideoShareLinks.extractVideoId(Uri.parse('$scheme:/v/abc_123-def')),
        'abc_123-def',
      );
    });

    test('ignores another build\'s scheme and unknown hosts', () {
      const foreignScheme = environment == 'production'
          ? 'adfoot-staging'
          : 'adfoot';
      expect(
        VideoShareLinks.extractVideoId(
          Uri.parse('$foreignScheme://v/abc_123-def'),
        ),
        isNull,
      );
      expect(
        VideoShareLinks.extractVideoId(Uri.parse('$scheme://profile/abc_123')),
        isNull,
      );
    });

    // What keeps a crafted scheme link harmless is the character filter, not
    // the shape of the path: `Uri` resolves `..` away before this code ever
    // sees it, so the id that arrives is always a single plain segment, and
    // anything outside [A-Za-z0-9_-] is refused before it can be used as a
    // document id or pasted back into a URL.
    test('refuses an id outside the allowed character set', () {
      expect(
        VideoShareLinks.extractVideoId(Uri.parse('$scheme://v/abc!def')),
        isNull,
      );
      expect(
        VideoShareLinks.extractVideoId(Uri.parse('$scheme://v/short')),
        isNull,
      );
      expect(VideoShareLinks.extractVideoId(Uri.parse('$scheme://v/')), isNull);
    });
  });
}
