import 'dart:io';

import 'package:adfoot/controller/follow_controller.dart';
import 'package:adfoot/controller/video_controller.dart';
import 'package:adfoot/models/action_response.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/models/video.dart';
import 'package:adfoot/services/videos/video_action_service.dart';
import 'package:adfoot/videos/domain/video_action_runner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _StubShareActionService implements VideoActionService {
  @override
  Future<ActionResponse> callAction(
    String functionName,
    Map<String, dynamic> payload, {
    String? offlineMessage,
  }) async {
    return ActionResponse(
      success: true,
      code: 'shared',
      message: 'ok',
      data: const <String, dynamic>{},
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RecordingFollowController extends FollowController {
  final List<(String, String)> followed = <(String, String)>[];

  @override
  // ignore: must_call_super
  void onInit() {}

  @override
  Future<bool> followUser(String currentUserId, String targetUserId) async {
    followed.add((currentUserId, targetUserId));
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Pass 3 regressions', () {
    test('isMvpProfileComplete accepts currentClubName for modern players', () {
      final modernPlayer = AppUser.fromMap(<String, dynamic>{
        'uid': 'p-modern',
        'nom': 'Bakary',
        'role': 'joueur',
        'currentClubName': 'Stade Malien',
      });
      final emptyClubPlayer = AppUser.fromMap(<String, dynamic>{
        'uid': 'p-empty',
        'nom': 'Bakary',
        'role': 'joueur',
      });

      expect(modernPlayer.isMvpProfileComplete, isTrue);
      expect(emptyClubPlayer.isMvpProfileComplete, isFalse);
    });

    test('Video.subjectUid credits tagged player over uploading club', () {
      final clubVideo = Video(
        id: 'v-club',
        videoUrl: 'https://example.invalid/v.mp4',
        thumbnailUrl: '',
        description: 'Match',
        caption: 'But',
        profilePhoto: '',
        uid: 'club-1',
        playerUid: 'player-42',
      );
      final selfVideo = Video(
        id: 'v-self',
        videoUrl: 'https://example.invalid/v.mp4',
        thumbnailUrl: '',
        description: 'Match',
        caption: 'But',
        profilePhoto: '',
        uid: 'player-42',
      );

      expect(clubVideo.subjectUid, 'player-42');
      expect(selfVideo.subjectUid, 'player-42');
    });

    test('VideoActionRunner.followPublisher targets video.subjectUid', () async {
      SharedPreferences.setMockInitialValues({});
      final vc = VideoController(
        contextKey: 'pass3-follow-test',
        enableLiveStream: false,
        enableFeedFetch: false,
        videoActionService: _StubShareActionService(),
      );
      final follow = _RecordingFollowController();
      final runner = VideoActionRunner(
        videoController: vc,
        followController: follow,
      );
      addTearDown(runner.dispose);

      final clubVideo = Video(
        id: 'v-club-1',
        videoUrl: 'https://example.invalid/v.mp4',
        thumbnailUrl: '',
        description: 'Match',
        caption: 'Action',
        profilePhoto: '',
        uid: 'club-1',
        playerUid: 'player-99',
      );

      final ok = await runner.followPublisher(
        video: clubVideo,
        currentUserId: 'scout-1',
        isAlreadyFollowing: false,
      );
      expect(ok, isTrue);
      expect(follow.followed, [('scout-1', 'player-99')]);
    });

    test('share count does not double-increment when server omits shareCount', () async {
      SharedPreferences.setMockInitialValues({});
      final vc = VideoController(
        contextKey: 'pass3-share-test',
        enableLiveStream: false,
        enableFeedFetch: false,
        videoActionService: _StubShareActionService(),
      );
      final runner = VideoActionRunner(
        videoController: vc,
        followController: _RecordingFollowController(),
      );
      addTearDown(runner.dispose);

      final video = Video(
        id: 'v-share-1',
        videoUrl: 'https://example.invalid/v.mp4',
        thumbnailUrl: '',
        description: 'Match',
        caption: 'Action',
        profilePhoto: '',
        uid: 'player-1',
        shareCount: 3,
      );
      vc.replaceVideos([video]);

      final response = await runner.recordShare(video: video);
      expect(response?.success, isTrue);
      expect(vc.hydrate(video).shareCount, 4);
    });

    test('Pass 3 source guardrails remain wired', () {
      final userController =
          File('lib/controller/user_controller.dart').readAsStringSync();
      final offreScreen =
          File('lib/screens/offre_screen.dart').readAsStringSync();
      final eventScreen =
          File('lib/screens/event_list_screen.dart').readAsStringSync();
      final profileScreen =
          File('lib/screens/profile_screen.dart').readAsStringSync();
      final videoManager =
          File('lib/videos/video_manager.dart').readAsStringSync();
      final mainScreen =
          File('lib/screens/main_screen.dart').readAsStringSync();

      expect(userController, contains('NotificationService.clearCurrentUserToken()'));
      expect(userController, contains('preserveScheduledArguments'));
      expect(offreScreen, contains('offreController.positionFilter'));
      expect(eventScreen, contains('eventController.positionFilter'));
      expect(profileScreen, contains('user.minorMediaConsentApproved'));
      expect(videoManager, contains('if (!canFallbackToDownloaded) {\n              await safeDispose(player);'));
      expect(mainScreen, contains('_deferredNotificationRoute'));
      expect(mainScreen, contains('_termsConfigLoaded'));
    });
  });
}
