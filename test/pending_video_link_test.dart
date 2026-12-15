import 'package:adfoot/services/pending_video_link.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUp(PendingVideoLink.clear);
  tearDown(PendingVideoLink.clear);

  group('PendingVideoLink', () {
    test('holds nothing until a link arrives', () {
      expect(PendingVideoLink.isArmed, isFalse);
      expect(PendingVideoLink.consumeRouteArguments(), isNull);
    });

    test('replays the focused-video arguments exactly once', () {
      PendingVideoLink.arm('abc_123-def');
      expect(PendingVideoLink.isArmed, isTrue);

      final arguments = PendingVideoLink.consumeRouteArguments();
      expect(arguments, isNotNull);
      expect(arguments!['videoId'], 'abc_123-def');
      expect(arguments['tab'], 0);
      expect(arguments['refresh'], isTrue);
      expect(arguments['autoplay'], isTrue);
      expect(arguments['source'], 'video_share_link');

      // The second navigation to `main` -- a token refresh, a tab change --
      // must not reopen the video the user has already been shown.
      expect(PendingVideoLink.consumeRouteArguments(), isNull);
      expect(PendingVideoLink.isArmed, isFalse);
    });

    test('ignores an empty id', () {
      PendingVideoLink.arm('   ');
      expect(PendingVideoLink.isArmed, isFalse);
    });

    test('is dropped by a sign-out', () {
      PendingVideoLink.arm('abc_123-def');
      PendingVideoLink.clear();
      expect(PendingVideoLink.consumeRouteArguments(), isNull);
    });

    test('builds the same arguments the direct path uses', () {
      expect(
        PendingVideoLink.buildRouteArguments('abc_123-def'),
        <String, dynamic>{
          'tab': 0,
          'refresh': true,
          'videoId': 'abc_123-def',
          'autoplay': true,
          'source': 'video_share_link',
        },
      );
    });
  });
}
