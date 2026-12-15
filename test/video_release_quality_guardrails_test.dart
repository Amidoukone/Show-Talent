import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Video release quality guardrails', () {
    test(
      'smoke script enforces upload to review to playback to delete flow',
      () {
        final script = File('scripts/smoke-upload-flow.ps1').readAsStringSync();

        expect(script, contains('createUploadSession'));
        expect(script, contains(r'fileSizeBytes = $videoSize'));
        expect(script, contains('requestThumbnailUploadUrl'));
        expect(script, contains('finalizeUpload'));
        expect(script, contains('Wait-VideoUnderReview'));
        expect(script, contains('status=under_review'));
        expect(script, contains('moderationStatus=pending'));
        expect(script, contains('visibility=private'));
        expect(script, contains('Get-PlayableUrls'));
        expect(script, contains('Probe-PlaybackUrl'));
        expect(script, contains('deleteVideo'));
        expect(script, contains('Get-FirestoreVideoDoc'));
        expect(script, contains('adfoot-production'));
        expect(script, contains('FIREBASE_APP_CHECK_TOKEN'));
        expect(script, contains('X-Firebase-AppCheck'));
        expect(script, contains('FIREBASE_SMOKE_EMAIL'));
        expect(script, contains('signInWithPassword'));
        expect(script, contains('not-owned'));
        expect(
          script,
          contains('Video document still exists after deleteVideo.'),
        );
      },
    );

    test('upload controller keeps strict ready+optimized gate', () {
      final content = File(
        'lib/controller/upload_video_controller.dart',
      ).readAsStringSync();
      final errorMapper = File(
        'lib/services/videos/upload_video_error_mapper.dart',
      ).readAsStringSync();
      final uploadClient = File(
        'lib/services/videos/data/upload_client.dart',
      ).readAsStringSync();
      final uploadRepository = File(
        'lib/services/videos/upload_video_repository.dart',
      ).readAsStringSync();

      expect(content, contains("status == 'ready' && optimized"));
      expect(
        content,
        contains("const failureStatuses = {'error', 'failed', 'failure'};"),
      );
      expect(
        content,
        contains('await _waitForVideoStatusReady(session.sessionId);'),
      );
      expect(content, contains("optimized && status == 'under_review'"));
      expect(content, contains('VideoUiStrings.uploadSubmittedForReview'));
      expect(content, isNot(contains("'videoId': videoId")));
      expect(content, isNot(contains("'autoplay': true")));
      // Through the service, not the Firebase SDK: controllers must keep
      // Firebase access behind services (see architecture_guardrails_test).
      expect(content, contains('_authSessionService.currentUid'));
      expect(content, isNot(contains('FirebaseAuth.instance')));
      expect(content, contains('Get.isRegistered<UserController>()'));
      expect(content, contains('_resolveCurrentUploadUser'));
      expect(content, contains('ensureCurrentUserHydrated(force: true)'));
      expect(content, contains('VideoUiStrings.uploadStageLoadProfile'));
      expect(content, contains('UploadVideoErrorMapper.toUserMessage(error)'));
      expect(errorMapper, contains("if (error.code == 'unauthenticated')"));
      expect(
        errorMapper.indexOf("if (error.code == 'unauthenticated')"),
        lessThan(errorMapper.indexOf("final message = (error.message ?? '')")),
      );
      expect(errorMapper, contains('_isTransientCallableCode'));
      expect(uploadClient, contains("'resource-exhausted',"));
      expect(uploadRepository, contains('processingReadTimeout'));
      expect(uploadRepository, contains('processingWatchTimeout'));
      expect(uploadRepository, contains('.timeout(processingReadTimeout)'));
    });

    test('upload callables use production-safe runtime options', () {
      final runtime = File(
        'functions/src/function_runtime.ts',
      ).readAsStringSync();
      final uploadSession = File(
        'functions/src/upload_session.ts',
      ).readAsStringSync();

      expect(runtime, contains('UPLOAD_CALLABLE_OPTIONS'));
      expect(runtime, contains('UPLOAD_CALLABLE_MIN_INSTANCES'));
      expect(runtime, contains('UPLOAD_CALLABLE_TIMEOUT_SECONDS'));
      // The warm instance must not be tied to the App Check posture: the
      // upload callables sit on the critical path of the app's core feature
      // whether or not attestation is enforced. Coupling them meant relaxing
      // App Check silently reintroduced cold starts.
      expect(runtime, isNot(contains('ENFORCE_APP_CHECK ? 1 : 0')));
      expect(runtime, contains('APP_CHECK_MODE'));
      expect(runtime, contains('logAppCheckState'));
      expect(uploadSession, contains('UPLOAD_CALLABLE_OPTIONS'));
      expect(uploadSession, contains('createUploadSession = onCall('));
      expect(uploadSession, contains('requestThumbnailUploadUrl = onCall('));
      expect(uploadSession, contains('finalizeUpload = onCall('));
      expect(uploadSession, isNot(contains('LOW_CPU_CALLABLE_OPTIONS')));
    });

    test('finalizeUpload is idempotent for the owner', () {
      final uploadSession = File(
        'functions/src/upload_session.ts',
      ).readAsStringSync();
      final uploadClient = File(
        'lib/services/videos/data/upload_client.dart',
      ).readAsStringSync();

      // A retried finalize whose first attempt already succeeded must report
      // success, not failed-precondition: production logs showed a user told
      // their upload had failed while the video was already ready, optimized
      // and public. The protection is "perform no write", not "throw".
      expect(uploadSession, contains('alreadyFinalized: true'));

      final finalizeIndex = uploadSession.indexOf('finalizeUpload = onCall(');
      expect(finalizeIndex, isNonNegative);

      // Comments are stripped first: the explanation above the guard quotes
      // the old error message on purpose, and matching it there would make
      // this assertion pass or fail on prose rather than on code.
      final finalizeCode = uploadSession
          .substring(finalizeIndex)
          .split('\n')
          .where((line) {
            final trimmed = line.trimLeft();
            return !trimmed.startsWith('//') && !trimmed.startsWith('*');
          })
          .join('\n');
      expect(finalizeCode, isNot(contains('Session upload deja finalisee')));

      // Client-side net for the window where an older app build still talks
      // to a backend that predates the server fix.
      expect(uploadClient, contains('_isAlreadyFinalizedError'));
      expect(uploadClient, contains('_alreadyFinalizedPattern'));
    });

    test('video optimization is not serialized to a single instance', () {
      final index = File('functions/src/index.ts').readAsStringSync();
      final productionEnv = File(
        'functions/.env.production.example',
      ).readAsStringSync();

      // maxInstances: 1 was a throughput ceiling, not a cost control: with no
      // minInstances an idle optimizer costs nothing at any cap, so pinning it
      // at 1 only queued every upload behind the previous one.
      expect(index, contains('OPTIMIZE_MAX_INSTANCES'));
      expect(index, contains('maxInstances: OPTIMIZE_MAX_INSTANCES'));
      expect(index, isNot(contains('maxInstances: 1,')));
      expect(productionEnv, contains('OPTIMIZE_MAX_INSTANCES='));
    });

    test('push notification copy is normalized before FCM send', () {
      final actions = File('functions/src/actions.ts').readAsStringSync();
      final fanout =
          File('functions/src/fanout_campaigns.ts').readAsStringSync();
      final adminActions = File(
        'functions/src/admin_content_actions.ts',
      ).readAsStringSync();
      final notificationText = File(
        'functions/src/notification_text.ts',
      ).readAsStringSync();

      expect(notificationText, contains('function normalizeNotificationText'));
      expect(notificationText, contains(r'\u00c3\u00a9'));
      expect(notificationText, contains(r'\u2019'));
      expect(
        actions,
        contains(
          'import {normalizeNotificationText} from "./notification_text";',
        ),
      );
      expect(
        adminActions,
        contains(
          'import {normalizeNotificationText} from "./notification_text";',
        ),
      );
      expect(
        fanout,
        contains('title: normalizeNotificationText(params.title, 120)'),
      );
      expect(
        fanout,
        contains('body: normalizeNotificationText(params.body, 300)'),
      );
      expect(
        actions,
        contains(
          'const title = normalizeNotificationText(getString(request.data, "title"), 120);',
        ),
      );
      expect(
        actions,
        contains(
          'const body = normalizeNotificationText(getString(request.data, "body"), 300);',
        ),
      );
      expect(
        adminActions,
        contains('title: normalizeNotificationText(params.title, 120)'),
      );
      expect(
        adminActions,
        contains('body: normalizeNotificationText(params.body, 300)'),
      );
      expect(actions, contains('"Une nouvelle offre a ete publiee."'));
      expect(actions, contains('"Nouvel evenement"'));
      expect(actions, contains('"Un nouvel evenement est disponible."'));
    });

    test('video controller delete flow preserves runtime consistency', () {
      final content = File(
        'lib/controller/video_controller.dart',
      ).readAsStringSync();

      expect(content, contains('await videoManager.pauseAll(contextKey);'));
      expect(
        content,
        contains('await videoManager.disposeUrls(contextKey, [removedUrl]);'),
      );
      expect(content, contains('currentIndex.value = -1;'));
      expect(content, contains('clamp(0, videoList.length - 1)'));
      expect(content, contains('_prefetchThumbnailsAround(clampedIndex);'));
    });

    // Repointé depuis `video_feed_screen.dart`, supprimé. L'invariant reste
    // le même et compte davantage depuis que le registre compte ses
    // références : un feed scopé doit appareiller son `ensure` avec un
    // `release`, sans quoi le contexte — son abonnement Firestore et tous les
    // lecteurs natifs que VideoManager tient pour lui — survit à l'écran.
    test('a scoped video feed releases the controller it claimed', () {
      final content = File(
        'lib/screens/profil_video_scrollview.dart',
      ).readAsStringSync();

      expect(
        content,
        contains('FeatureControllerRegistry.ensureVideoController('),
      );
      expect(
        content,
        contains(
          'FeatureControllerRegistry.releaseVideoController(widget.contextKey);',
        ),
      );
    });

    test('video share flow only records a completed share attempt', () {
      final player = File(
        'lib/widgets/smart_video_player.dart',
      ).readAsStringSync();
      final controller = File(
        'lib/controller/video_controller.dart',
      ).readAsStringSync();
      final repository = File(
        'lib/services/videos/video_repository.dart',
      ).readAsStringSync();
      final rules = File('firestore.rules').readAsStringSync();
      final hosting = File('firebase.json').readAsStringSync();
      final functionsIndex = File('functions/src/index.ts').readAsStringSync();
      final sharePage = File(
        'functions/src/video_share_page.ts',
      ).readAsStringSync();
      final publicIndex = File('site_pub/index.html').readAsStringSync();
      final androidDownloadPage = File(
        'site_pub/download/android/index.html',
      ).readAsStringSync();
      final linkHandler = File(
        'lib/services/email_link_handler.dart',
      ).readAsStringSync();
      final loginScreen = File(
        'lib/screens/login_screen.dart',
      ).readAsStringSync();

      expect(player, contains('ShareResultStatus.dismissed'));
      final runner = File(
        'lib/videos/domain/video_action_runner.dart',
      ).readAsStringSync();

      expect(player, contains('ShareResultStatus.unavailable'));
      expect(
        player,
        contains('VideoShareLinks.buildVideoUrl(widget.video.id)'),
      );
      expect(player, contains('_buildShareText(shareUrl)'));
      expect(player, contains('sharePositionOrigin: _sharePositionOrigin()'));
      // La vidéo, plus son seul identifiant : une vidéo affichée n'est pas
      // toujours dans `videoList` (recherche, profil), et le contrôleur ne
      // pouvait alors pas retrouver quoi mettre à jour.
      expect(runner, contains('videoController.partagerVideo(video)'));
      expect(player, isNot(contains('widget.video.effectiveUrl.trim()')));
      expect(
        player,
        isNot(contains('ShareParams(text: \'Regarde cette vidéo :')),
      );
      expect(player, isNot(contains('(widget.video.shareCount + 1)')));

      expect(controller, contains("'shareVideo'"));
      expect(controller, contains('_shareVideoWithFirestoreFallback'));
      expect(repository, contains('shareVideoWithFirestoreFallback'));
      expect(repository, contains('FieldValue.increment(1)'));
      expect(controller, contains("response.code == 'resource-exhausted'"));
      expect(controller, contains('response.copyWith(toast: ToastLevel.info)'));
      expect(rules, contains('function canIncrementVideoShareCount()'));
      expect(rules, contains('changesOnly(["shareCount"])'));
      expect(
        rules,
        contains('allow update: if canIncrementVideoShareCount();'),
      );
      expect(hosting, contains('"source": "/v/**"'));
      expect(hosting, contains('"functionId": "videoSharePage"'));
      expect(hosting, contains('"source": "/download/android"'));
      expect(functionsIndex, contains('videoSharePage'));
      expect(sharePage, contains('intent://'));
      expect(sharePage, contains('ANDROID_APP_DOWNLOAD_URL'));
      expect(sharePage, contains('Ouvrir dans l’application Adfoot'));
      expect(sharePage, contains('Vidéo de talent'));
      expect(sharePage, contains('Installer sur Android'));
      expect(sharePage, contains('Installer sur iPhone'));
      expect(sharePage, isNot(contains('Regarde cette video')));
      expect(sharePage, isNot(contains('Video de talent')));
      expect(publicIndex, contains('href="/styles.css"'));
      // The hero must still carry a visual, but not one particular file: the
      // 2026-10-14 redesign replaced hero.jpg with photographs of the players
      // Adfoot actually supports, and pinning a filename made a correct page
      // fail. The sibling test below checks that every image the page
      // references really exists, which is the part that must not regress.
      expect(publicIndex, contains('class="hero-visual"'));
      expect(
        RegExp(
          r'class="hero-visual"[\s\S]{0,400}?src="/images/[^"]+"',
        ).hasMatch(publicIndex),
        isTrue,
        reason: 'the homepage hero must still show an image',
      );
      for (final page in [publicIndex, androidDownloadPage]) {
        expect(page, contains('href="https://play.google.com/store/apps/details?id=org.adfoot.app"'));
        expect(page, contains('href="https://apps.apple.com/app/adfoot/id6811051563"'));
      }
      expect(linkHandler, contains('VideoShareLinks.extractVideoId(link)'));
      expect(linkHandler, contains('PendingVideoLink.arm(videoId)'));
      expect(loginScreen, contains('_postLoginRouteArguments'));
    });

    // Un lien ouvert depuis WhatsApp, Facebook ou Instagram est charge dans
    // la WebView de ces applications, qui ne rend jamais la main au systeme :
    // la verification du domaine n'y est pas consultee, et sur iOS un
    // Universal Link vers le domaine deja servi est ignore par construction.
    // La page est donc le dernier endroit capable d'atteindre l'application,
    // et elle le fait par schema -- resolu par nom et non par domaine.
    //
    // Les trois cotes doivent rester d'accord sur ce schema : le manifeste
    // Android l'enregistre, l'Info.plist iOS l'enregistre, la page l'emet et
    // l'application le lit.
    test('the share page can hand a link back to the installed app', () {
      final sharePage = File(
        'functions/src/video_share_page.ts',
      ).readAsStringSync();
      final manifest = File(
        'android/app/src/main/AndroidManifest.xml',
      ).readAsStringSync();
      final gradle = File('android/app/build.gradle').readAsStringSync();
      final infoPlist = File('ios/Runner/Info.plist').readAsStringSync();
      final releaseConfig = File(
        'ios/Flutter/Release.xcconfig',
      ).readAsStringSync();
      final environment = File(
        'lib/config/app_environment.dart',
      ).readAsStringSync();
      final shareLinks = File(
        'lib/utils/video_share_links.dart',
      ).readAsStringSync();

      // La page tente l'ouverture, une seule fois, et seulement sur mobile.
      expect(sharePage, contains('sessionStorage.setItem(key'));
      expect(sharePage, contains('resolveAppLinkScheme()'));
      expect(sharePage, contains('STAY_ON_WEB_PARAM'));
      // Jamais pour un robot : une recuperation d'apercu doit rendre des
      // balises meta, pas executer une redirection.
      expect(sharePage, contains('navigator.maxTouchPoints'));

      // Le schema est enregistre des deux cotes, et porte le suffixe
      // d'environnement pour que deux builds installees cote a cote ne
      // declenchent pas un selecteur d'application.
      expect(manifest, contains(r'android:scheme="${adfootLinkScheme}"'));
      expect(gradle, contains('manifestPlaceholders.adfootLinkScheme = "adfoot"'));
      expect(
        gradle,
        contains('manifestPlaceholders.adfootLinkScheme = "adfoot-staging"'),
      );
      expect(infoPlist, contains('CFBundleURLSchemes'));
      expect(infoPlist, contains(r'$(ADFOOT_LINK_SCHEME)'));
      expect(releaseConfig, contains('ADFOOT_LINK_SCHEME=adfoot'));

      // Et l'application lit ce que la page emet.
      expect(environment, contains('static String get appLinkScheme'));
      expect(shareLinks, contains('AppEnvironmentConfig.appLinkScheme'));
      expect(shareLinks, contains('appLinkVideoHost'));
    });

    // L'apercu d'un lien partage est rendu pour cet usage, pas recupere de
    // l'upload : la miniature produite par le telephone fait 512 px de cote
    // le plus long, sous le seuil de 600x315 en dessous duquel le robot de
    // Facebook -- celui que WhatsApp, Messenger et Instagram partagent --
    // n'affiche plus la grande carte.
    test('the shared link carries a purpose-built preview image', () {
      final sharePage = File(
        'functions/src/video_share_page.ts',
      ).readAsStringSync();
      final socialCard = File(
        'functions/src/social_card.ts',
      ).readAsStringSync();
      final hosting = File('firebase.json').readAsStringSync();
      final functionsIndex = File('functions/src/index.ts').readAsStringSync();
      final ownedAssets = File('functions/src/actions.ts').readAsStringSync();
      final storagePaths = File(
        'functions/src/storage_download_url.ts',
      ).readAsStringSync();

      expect(socialCard, contains('export const SOCIAL_CARD_WIDTH = 1200'));
      expect(socialCard, contains('export const SOCIAL_CARD_HEIGHT = 630'));
      expect(
        File('functions/assets/adfoot-badge.png').existsSync(),
        isTrue,
        reason: 'la marque superposee a la carte doit etre livree avec la '
            'fonction qui la dessine',
      );

      // Les dimensions sont declarees, pour qu'un robot puisse composer sa
      // carte avant d'avoir fini de telecharger l'image.
      expect(sharePage, contains('og:image:width'));
      expect(sharePage, contains('og:image:height'));
      expect(sharePage, contains('og:image:secure_url'));
      expect(sharePage, contains('summary_large_image'));

      expect(hosting, contains('"source": "/v/*/card.jpg"'));
      expect(hosting, contains('"functionId": "videoShareCard"'));
      expect(functionsIndex, contains('videoShareCard'));

      // Une carte porte une image de la video : elle doit disparaitre avec
      // elle, et sa revocation doit suivre celle des autres objets.
      expect(ownedAssets, contains('socialCardObjectPath(videoId)'));
      expect(storagePaths, contains('socialCardObjectPath(id)'));
    });

    test('public site image references exist in hosting assets', () {
      final publicIndex = File('site_pub/index.html').readAsStringSync();
      final imageRefs = RegExp(
        r'src="/(images/[^"]+)"',
      ).allMatches(publicIndex).map((match) => match.group(1)!).toSet();

      expect(imageRefs, isNotEmpty);
      for (final imageRef in imageRefs) {
        expect(
          File('site_pub/$imageRef').existsSync(),
          isTrue,
          reason: 'Missing public hosting image asset: $imageRef',
        );
      }
    });

    // firebase.json serves /images/** as `max-age=31536000, immutable`, so a
    // filename reused for different bytes keeps showing the old picture to
    // anyone who has already visited, for a year, with no way to push a fix.
    // That is not hypothetical: on 2026-10-14 `player-05.jpg` held the number
    // 12 player, then the number 5 player after a rename, and the browser went
    // on showing number 12 in a section that had been corrected. A content
    // hash in the filename makes a changed image a changed URL, which is the
    // only thing that makes `immutable` an honest promise.
    test('every public image URL is content-addressed', () {
      final publicIndex = File('site_pub/index.html').readAsStringSync();
      final imageRefs = RegExp(
        r'src="/images/([^"]+)"',
      ).allMatches(publicIndex).map((match) => match.group(1)!).toSet();

      expect(imageRefs, isNotEmpty);
      final naming = RegExp(r'^(.+)\.([0-9a-f]{8})\.(jpg|jpeg|png|webp)$');

      for (final name in imageRefs) {
        final parsed = naming.firstMatch(name);
        expect(
          parsed,
          isNotNull,
          reason:
              '$name carries no content hash, so a later edit to it would stay '
              'invisible behind the immutable cache header',
        );

        final bytes = File('site_pub/images/$name').readAsBytesSync();
        expect(
          sha256.convert(bytes).toString().substring(0, 8),
          parsed!.group(2),
          reason: '$name no longer matches its own content hash',
        );
      }
    });

    test('video action rail keeps modern guarded interactions', () {
      final player = File(
        'lib/widgets/smart_video_player.dart',
      ).readAsStringSync();
      final actionRail = File(
        'lib/widgets/video_action_rail.dart',
      ).readAsStringSync();

      // Les sept booléens `_isXActionLoading` et la file du like vivaient
      // ici, chacun tenu à la main dans sa propre paire de `setState`. Ils
      // sont maintenant dans VideoActionRunner, qui détient les six
      // préoccupations transverses une seule fois — c'est là qu'il faut les
      // épingler.
      final runner = File(
        'lib/videos/domain/video_action_runner.dart',
      ).readAsStringSync();

      expect(runner, contains('class VideoActionRunner'));
      expect(runner, contains('_queuedLikeTarget'));
      expect(runner, contains('Future<T?> _guard<T>('));
      expect(runner, contains('if (_inFlight.contains(action)) return null;'));

      expect(player, contains('late final VideoActionRunner _actions;'));
      // Le like reste optimiste et sans spinner : le cœur a déjà changé.
      expect(player, contains('isLikeLoading: false'));
      expect(
        player,
        contains('isShareLoading: _actions.isRunning(VideoAction.share)'),
      );
      expect(
        player,
        contains('isReportLoading: _actions.isRunning(VideoAction.report)'),
      );
      expect(
        player,
        contains('isDeleteLoading: _actions.isRunning(VideoAction.delete)'),
      );
      expect(
        player,
        contains('isFollowLoading: _actions.isRunning(VideoAction.follow)'),
      );
      expect(player, contains('VideoActionRail('));
      expect(actionRail, contains('class VideoActionRail'));
      expect(actionRail, contains('VideoUiStrings.delete'));
      expect(actionRail, contains('VideoUiStrings.moreVideoActions'));
      expect(actionRail, contains('VideoUiStrings.reportVideoSemantic'));
      expect(actionRail, contains('VideoUiStrings.profile'));
      expect(actionRail, contains('_buildMoreAction'));
      expect(actionRail, contains('_VideoMoreActionTile'));
      expect(actionRail, contains('formatActionCount(video.likes.length)'));
      expect(actionRail, contains('formatActionCount(video.shareCount)'));
      expect(player, contains('_confirmReport'));
      expect(player, contains('_openAddVideo(videoController)'));
      expect(actionRail, contains('Semantics('));
      expect(actionRail, isNot(contains("label: '\${video.reportCount}'")));
    });

    test('video sensitive confirmations use a modern bottom sheet', () {
      final player = File(
        'lib/widgets/smart_video_player.dart',
      ).readAsStringSync();
      final playerSheets = File(
        'lib/widgets/smart_video_player_sheets.dart',
      ).readAsStringSync();
      final playerSurface = '$player\n$playerSheets';
      final videoStrings = File(
        'lib/utils/video_ui_strings.dart',
      ).readAsStringSync();

      expect(player, contains('showModalBottomSheet<void>'));
      expect(playerSurface, contains('_VideoActionConfirmationSheet'));
      // La feuille de légende reste glissable — un long texte gagne à l'être.
      // La feuille de confirmation, non : elle s'ouvrait à 43 % de la hauteur
      // d'écran avec ses boutons en derniers enfants d'une zone défilante, et
      // sur un téléphone le bouton secondaire tombait hors champ. Un
      // utilisateur a signalé « Conserver » comme ne fonctionnant pas ; il
      // était simplement inatteignable. Elle se dimensionne maintenant sur son
      // contenu, et n'a plus qu'une seule action — annuler, c'est toucher
      // hors de la feuille ou la faire glisser.
      expect(playerSurface, contains('DraggableScrollableSheet'));
      expect(playerSurface, contains('SafeArea('));
      expect(playerSurface, contains('FilledButton.icon'));
      expect(
        playerSurface,
        isNot(contains('OutlinedButton')),
        reason: 'une action de confirmation hors champ est pire qu\'aucune',
      );
      expect(playerSurface, isNot(contains('secondaryLabel')));
      expect(player, contains('VideoUiStrings.deleteVideoSheetMessage'));
      expect(player, contains('VideoUiStrings.reportVideoSheetMessage'));
      expect(playerSurface, isNot(contains('AlertDialog(')));
      expect(playerSurface, isNot(contains('Get.dialog(')));
      expect(videoStrings, contains('deleteVideoPrimaryAction'));
      expect(videoStrings, contains('reportVideoPrimaryAction'));
      expect(videoStrings, contains('sensitiveActionWarning'));
    });

    test('video user-facing strings stay centralized', () {
      final controller = File(
        'lib/controller/video_controller.dart',
      ).readAsStringSync();
      final repository = File(
        'lib/services/videos/video_repository.dart',
      ).readAsStringSync();
      final profileFeed = File(
        'lib/screens/profil_video_scrollview.dart',
      ).readAsStringSync();
      final tiktokPlayer = File(
        'lib/widgets/tiktok_video_player.dart',
      ).readAsStringSync();
      final videoStrings = File(
        'lib/utils/video_ui_strings.dart',
      ).readAsStringSync();

      expect(
        profileFeed,
        contains('VideoUiStrings.emptyProfileVideoFeedTitle'),
      );
      expect(
        profileFeed,
        contains('VideoUiStrings.emptyProfileVideoFeedMessage'),
      );
      expect(profileFeed, contains('VideoUiStrings.back'));
      expect(controller, contains('VideoUiStrings.likeOffline'));
      expect(controller, contains('VideoUiStrings.reportOffline'));
      expect(controller, contains('VideoUiStrings.deleteOffline'));
      expect(controller, contains('VideoUiStrings.shareOffline'));
      expect(repository, contains('VideoUiStrings.videoNotFound'));
      expect(repository, contains('VideoUiStrings.reportUnavailable'));
      expect(
        tiktokPlayer,
        contains('VideoUiStrings.forwardTenSecondsFeedback'),
      );
      expect(tiktokPlayer, contains('VideoUiStrings.rewindTenSecondsFeedback'));
      expect(videoStrings, contains('emptyProfileVideoFeedTitle'));
      expect(videoStrings, contains('emptyHomeVideoFeedTitle'));
      expect(videoStrings, contains('noInternetMessage'));
      expect(videoStrings, contains('videoSearchUnavailable'));
      expect(videoStrings, contains('reportUnavailable'));
    });

    test('video feedback uses the branded professional surface', () {
      final feedback = File('lib/widgets/ad_feedback.dart').readAsStringSync();
      final toastWrappers = File(
        'lib/screens/success_toast.dart',
      ).readAsStringSync();
      final actionResponse = File(
        'lib/models/action_response.dart',
      ).readAsStringSync();

      expect(feedback, contains('OverlayEntry'));
      expect(feedback, contains('AdSystemNotice('));
      expect(feedback, contains('AdSystemNoticeData('));
      expect(feedback, contains('AdSystemNoticeTone.success'));
      expect(feedback, contains('AdSystemNoticeTone.info'));
      expect(feedback, contains('AdSystemNoticeTone.warning'));
      expect(feedback, contains('AdSystemNoticeTone.error'));
      expect(feedback, contains('Semantics('));
      expect(feedback, contains('liveRegion: true'));
      expect(feedback, isNot(contains('Get.showSnackbar')));
      expect(feedback, isNot(contains('GetSnackBar')));
      expect(feedback, isNot(contains('SnackStyle.FLOATING')));
      expect(feedback, isNot(contains('Get.snackbar(')));
      // The literal wording moved into video_ui_translations.dart's GetX
      // catalog as part of the English-localization pass; these wrappers now
      // only reference the translation keys.
      expect(toastWrappers, contains("'actionConfirmedTitle'.tr"));
      expect(toastWrappers, contains("'actionImpossibleTitle'.tr"));
      expect(toastWrappers, contains("'noteTitle'.tr"));
      final translations = File(
        'lib/l10n/video_ui_translations.dart',
      ).readAsStringSync();
      expect(
        translations,
        contains("'actionConfirmedTitle': 'Action confirmée'"),
      );
      expect(
        translations,
        contains("'actionImpossibleTitle': 'Action impossible'"),
      );
      expect(translations, contains("'noteTitle': 'À noter'"));
      expect(actionResponse, contains("'actionResponseDefaultSuccessMessage'"));
      expect(actionResponse, contains("'actionResponseOfflineMessage'"));
      expect(
        translations,
        contains("'actionResponseDefaultSuccessMessage': 'Action réalisée.'"),
      );
      expect(
        translations,
        contains('Connexion indisponible. Réessaie quand tu es en ligne.'),
      );
      expect(actionResponse, isNot(contains('Ã')));
    });

    test('video like flow falls back to narrow Firestore toggle', () {
      final controller = File(
        'lib/controller/video_controller.dart',
      ).readAsStringSync();
      final repository = File(
        'lib/services/videos/video_repository.dart',
      ).readAsStringSync();
      final rules = File('firestore.rules').readAsStringSync();

      expect(controller, contains("'likeVideo'"));
      expect(controller, contains('_likeVideoWithFirestoreFallback'));
      expect(controller, contains("response.code == 'unauthenticated'"));
      expect(repository, contains('FieldValue.arrayUnion([userId])'));
      expect(repository, contains('FieldValue.arrayRemove([userId])'));
      expect(rules, contains('function canToggleVideoLike()'));
      expect(rules, contains('function canAddVideoLike()'));
      expect(rules, contains('function canRemoveVideoLike()'));
      expect(rules, contains('changesOnly(["likes"])'));
      expect(rules, contains('allow update: if canToggleVideoLike();'));
    });

    test('video report flow keeps auth failures controlled', () {
      final controller = File(
        'lib/controller/video_controller.dart',
      ).readAsStringSync();
      final actionService = File(
        'lib/services/videos/video_action_service.dart',
      ).readAsStringSync();
      final rules = File('firestore.rules').readAsStringSync();

      expect(controller, contains("'reportVideo'"));
      expect(actionService, contains('callDataWithHttpFallback'));
      expect(controller, contains('_reportVideoWithFirestoreFallback'));
      expect(actionService, contains('isAuthAccessFailure'));
      expect(actionService, contains('authRequiredResponse'));
      expect(actionService, contains("code: 'unauthenticated'"));
      expect(controller, contains("response.code == 'unauthenticated'"));
      expect(
        controller,
        contains('response.success ? ToastLevel.success : response.toast'),
      );
      expect(
        controller,
        isNot(
          contains('response.success ? ToastLevel.success : ToastLevel.error'),
        ),
      );
      expect(rules, contains('function canReportVideo()'));
      expect(rules, contains('changesOnly(["reports", "reportCount"])'));
      expect(
        rules,
        contains('request.auth.uid in request.resource.data.reports'),
      );
      expect(rules, contains('allow update: if canReportVideo();'));
    });

    test(
      'video captions stay separated from the action rail on small screens',
      () {
        final player = File(
          'lib/widgets/smart_video_player.dart',
        ).readAsStringSync();
        final playerSheets = File(
          'lib/widgets/smart_video_player_sheets.dart',
        ).readAsStringSync();
        // La colonne de métadonnées est sortie du lecteur : c'est de la
        // présentation pure, elle ne lit aucun état de lecture. Les
        // invariants — la légende ne passe jamais sous le rail d'actions ni
        // sous la barre de progression, « Voir plus » n'apparaît que si le
        // texte déborde vraiment — n'ont pas changé de nature, seulement de
        // fichier.
        final overlay = File(
          'lib/widgets/video_metadata_overlay.dart',
        ).readAsStringSync();
        final playerSurface = '$player\n$playerSheets\n$overlay';
        final tiktokPlayer = File(
          'lib/widgets/tiktok_video_player.dart',
        ).readAsStringSync();
        final playbackControls = File(
          'lib/widgets/video_playback_controls.dart',
        ).readAsStringSync();
        final home = File('lib/screens/home_screen.dart').readAsStringSync();
        final profileFeed = File(
          'lib/screens/profil_video_scrollview.dart',
        ).readAsStringSync();

        expect(player, contains('const VideoReadabilityScrim()'));
        expect(overlay, isNot(contains('heightFactor: 0.46')));
        expect(overlay, isNot(contains('alpha: 0.74')));
        expect(player, contains('_buildVideoMetadataOverlay(context)'));
        expect(overlay, isNot(contains('_buildPublisherAvatar')));
        expect(overlay, isNot(contains('_publisherInitials')));
        expect(overlay, isNot(contains('_videoPublisherAvatarSize')));
        // La légende s'arrête là où le rail commence, et remonte au-dessus de
        // la barre de progression quand celle-ci est affichée.
        expect(overlay, contains('VideoActionRail.reservedWidth'));
        expect(overlay, contains('media.viewPadding.bottom'));
        expect(overlay, contains('maxLines: captionCollapsedMaxLines'));
        expect(player, contains('_showCaptionSheet'));
        expect(playerSurface, contains('_VideoCaptionSheet'));
        expect(
          playerSurface,
          contains('VideoUiStrings.videoCaptionSheetTitle'),
        );
        expect(overlay, contains('VideoUiStrings.seeMore'));
        expect(playerSurface, contains('SingleChildScrollView'));
        expect(
          overlay,
          contains('VideoUiStrings.videoPublisherProfileSemantic'),
        );
        expect(
          File('lib/widgets/video_action_rail.dart').readAsStringSync(),
          contains('static const double buttonExtent = 48'),
        );
        expect(
          tiktokPlayer,
          contains('bottom: _progressBottomOffset(context)'),
        );
        expect(playbackControls, contains('AdColors.brand'));
        expect(tiktokPlayer, contains('viewPadding.bottom'));

        expect(home, isNot(contains('FadeTransition')));
        expect(home, contains('_buildVideoSearchLauncher'));
        expect(home, contains('_VideoSearchSheet'));
        expect(home, contains('_openVideoSearchSheet'));
        expect(home, contains('VideoUiStrings.videoSearchTitle'));
        expect(profileFeed, isNot(contains('bottom: 100')));
      },
    );

    test('video runtime keeps MP4 as the only playback path', () {
      final player = File(
        'lib/widgets/smart_video_player.dart',
      ).readAsStringSync();
      final manager = File('lib/videos/video_manager.dart').readAsStringSync();
      final orchestrator = File(
        'lib/videos/domain/video_focus_orchestrator.dart',
      ).readAsStringSync();
      final home = File('lib/screens/home_screen.dart').readAsStringSync();
      final profileScroll = File(
        'lib/screens/profil_video_scrollview.dart',
      ).readAsStringSync();

      expect(manager, contains('bool adaptiveSourcesEnabled = false;'));
      expect(manager, isNot(contains('VideoFormat.')));
      expect(orchestrator, isNot(contains('alternatePlaybackForVideo')));
      expect(player, isNot(contains('alternatePlaybackRequested')));
      expect(player, isNot(contains('_forceMp4Fallback')));
      expect(home, isNot(contains('alternatePlaybackForVideo')));
      expect(profileScroll, isNot(contains('alternatePlaybackForVideo')));
    });

    test(
      'video preload keeps active playback first and staggers cache work',
      () {
        final manager = File(
          'lib/videos/video_manager.dart',
        ).readAsStringSync();
        final orchestrator = File(
          'lib/videos/domain/video_focus_orchestrator.dart',
        ).readAsStringSync();

        // L'ordonnancement des préchargements vit désormais dans
        // VideoPreloadScheduler. Le manager garde ce qui est vraiment à lui :
        // les rayons par palier réseau, et le fait que le préchargement ne
        // démarre qu'après la vidéo visible.
        final scheduler = File(
          'lib/videos/domain/video_preload_scheduler.dart',
        ).readAsStringSync();

        expect(orchestrator, contains('await videoManager.pauseAllExcept'));
        expect(orchestrator, contains('videoManager.preloadSurrounding'));
        expect(scheduler, contains('class VideoPreloadScheduler'));
        expect(scheduler, contains('_requestTokensByContext'));
        expect(scheduler, contains('_secondaryPreloadDelay'));
        expect(scheduler, contains('_preloadAfterDelay'));
        expect(manager, contains('preloadPositionDelayForTests'));

        // Les rayons par palier réseau ont suivi le palier lui-même dans
        // VideoNetworkTuningController : c'est la conséquence du débit
        // mesuré, pas une propriété du cache de contrôleurs.
        final tuning = File(
          'lib/videos/domain/video_network_tuning.dart',
        ).readAsStringSync();
        expect(tuning, contains('preloadRadius: 2'));
        expect(tuning, contains('preloadRadius: 3'));
        expect(
          tuning,
          contains('preloadRadius: 0'),
          reason: 'un lien lent ne précharge rien',
        );
        // Le manager lit le réglage, il n'en garde pas de copie : une copie
        // périmée continuerait de réclamer la rendition la plus lourde après
        // une re-mesure à la baisse.
        expect(manager, contains('int get _preloadRadius => _network.tuning'));
      },
    );

    test(
      'video production observability covers playback actions and upload',
      () {
        final smartPlayer = File(
          'lib/widgets/smart_video_player.dart',
        ).readAsStringSync();
        final videoController = File(
          'lib/controller/video_controller.dart',
        ).readAsStringSync();
        final uploadController = File(
          'lib/controller/upload_video_controller.dart',
        ).readAsStringSync();
        final observability = File(
          'lib/services/video_observability_service.dart',
        ).readAsStringSync();

        expect(observability, contains('class VideoObservabilityService'));
        expect(observability, contains('logPlaybackError'));
        expect(observability, contains('logPlaybackRetry'));
        expect(observability, contains('logActionFailure'));
        expect(observability, contains('logUploadFailure'));
        expect(observability, contains("'play_error'"));
        expect(observability, contains("'retry'"));
        expect(observability, contains("'like_failed'"));
        expect(observability, contains("'share_failed'"));
        expect(observability, contains("'upload_failed'"));
        expect(smartPlayer, contains('_observability.logPlaybackError'));
        expect(smartPlayer, contains('_observability.logPlaybackRetry'));
        expect(videoController, contains('_observability.logActionFailure'));
        expect(uploadController, contains('_observability.logUploadFailure'));
        expect(uploadController, contains('_uploadDiagnostics'));
      },
    );

    // Une lecture qui ne demarre pas est l'echec de lecture le plus visible :
    // la vignette reste inerte, et l'utilisateur n'a rien a signaler d'autre
    // que « la video ne marche pas ». `initializeController` etait le seul
    // echec du lecteur a ne rien laisser derriere lui -- `AppLogger.debug`
    // s'arrete a `developer.log` en release --, alors que `play()` juste en
    // dessous etait deja signale.
    test('an initialisation that fails is reported like a play error', () {
      final smartPlayer = File(
        'lib/widgets/smart_video_player.dart',
      ).readAsStringSync();

      final init = smartPlayer.indexOf('_videoManager.initializeController(');
      expect(init, isNonNegative, reason: 'the initialisation site moved');

      // Le signalement doit se trouver dans le `catch` de cette initialisation,
      // pas ailleurs dans le fichier : c'est ce que le site `play_error`
      // demontrait deja possible, et ce qui manquait ici.
      final nextReport = smartPlayer.indexOf(
        '_observability.logPlaybackError(',
        init,
      );
      expect(nextReport, isNonNegative);
      expect(
        smartPlayer.substring(init, nextReport),
        contains('catch ('),
        reason: 'the report must sit in the initialisation catch',
      );
      expect(
        smartPlayer.substring(init, nextReport + 400),
        contains("reason: 'init_error'"),
      );
      expect(
        smartPlayer.substring(init, nextReport + 400),
        contains('stackTrace:'),
        reason: 'without the stack trace the report cannot be acted on',
      );
    });

    test('video playback failures keep a clear retry state', () {
      final smartPlayer = File(
        'lib/widgets/smart_video_player.dart',
      ).readAsStringSync();
      final tiktokPlayer = File(
        'lib/widgets/tiktok_video_player.dart',
      ).readAsStringSync();
      final stateOverlay = File(
        'lib/widgets/video_state_overlay.dart',
      ).readAsStringSync();
      final playbackControls = File(
        'lib/widgets/video_playback_controls.dart',
      ).readAsStringSync();
      final videoStrings = File(
        'lib/utils/video_ui_strings.dart',
      ).readAsStringSync();
      // The literal wording moved into the GetX catalog (video_ui_strings.dart
      // now just references '...'.tr; the copy itself lives in
      // video_ui_translations.dart).
      final videoTranslations = File(
        'lib/l10n/video_ui_translations.dart',
      ).readAsStringSync();

      expect(smartPlayer, contains("reason: 'runtime_value_error'"));
      expect(smartPlayer, contains('VideoUiStrings.playbackInterruptedRetry'));
      expect(tiktokPlayer, contains('Widget _buildSafeState'));
      expect(tiktokPlayer, contains('_buildPosterReadabilityScrim'));
      expect(tiktokPlayer, contains('VideoStateOverlay.loading'));
      expect(tiktokPlayer, contains('VideoStateOverlay.error'));
      expect(stateOverlay, contains('VideoUiStrings.loadingMessage'));
      expect(stateOverlay, contains('VideoUiStrings.slowLoadingDetail'));
      expect(stateOverlay, contains('_publicErrorMessage'));
      expect(videoStrings, contains("'loadingMessage'.tr"));
      expect(
        videoTranslations,
        contains("'loadingMessage': 'Chargement de la vidéo...'"),
      );
      expect(tiktokPlayer, contains('_slowLoadingDelay'));
      expect(tiktokPlayer, contains('_syncSlowLoadingState'));
      expect(videoStrings, contains("'slowLoadingMessage'.tr"));
      expect(
        videoTranslations,
        contains("'slowLoadingMessage': 'Connexion lente...'"),
      );
      expect(stateOverlay, contains('borderRadius: BorderRadius.circular(16)'));
      expect(tiktokPlayer, contains('class _VideoGestureFeedback'));
      expect(tiktokPlayer, contains('_buildCenterPlaybackIndicator'));
      expect(tiktokPlayer, contains('hidePlayPauseIcon'));
      expect(tiktokPlayer, contains('VideoUiStrings.pause'));
      expect(tiktokPlayer, contains('VideoUiStrings.play'));
      expect(tiktokPlayer, contains('VideoPlaybackControls'));
      expect(tiktokPlayer, contains('VideoProgressBar'));
      expect(tiktokPlayer, isNot(contains('Widget _iconButton')));
      expect(playbackControls, contains('class VideoPlaybackControls'));
      expect(playbackControls, contains('class VideoProgressBar'));
      expect(playbackControls, contains('class VideoPlaybackSpeedSheet'));
      expect(playbackControls, contains('Semantics('));
      expect(playbackControls, contains('Tooltip('));
      expect(playbackControls, contains('SingleChildScrollView'));
      expect(playbackControls, contains('selected: selected'));
      expect(videoStrings, contains('progressBarSemantic'));
      expect(videoStrings, contains('playbackProgressValue'));
      expect(videoStrings, contains('formatPlaybackSpeed'));
      expect(tiktokPlayer, contains('_playbackSpeed'));
      expect(tiktokPlayer, contains('_applyPlaybackSpeed'));
      expect(tiktokPlayer, contains('VideoPlaybackSpeedSheet'));
      expect(tiktokPlayer, isNot(contains('children: [0.75, 1.0, 1.5, 2.0]')));
      expect(tiktokPlayer, contains('Alignment.centerLeft'));
      expect(tiktokPlayer, contains('Alignment.centerRight'));
      expect(tiktokPlayer, contains('Icons.forward_10_rounded'));
      expect(tiktokPlayer, contains('Icons.replay_10_rounded'));
      expect(stateOverlay, contains('TextButton.icon'));
      expect(stateOverlay, contains('FilledButton.icon'));
      expect(stateOverlay, contains('retryLabel'));
    });
    test(
      'visible video binds a newly ready managed controller without scroll',
      () {
        final smartPlayer = File(
          'lib/widgets/smart_video_player.dart',
        ).readAsStringSync();

        expect(smartPlayer, contains('shouldBindManagedPlayer'));
        expect(
          smartPlayer,
          contains(
            'managedPlayer != null && !identical(managedPlayer, _player)',
          ),
        );
        expect(smartPlayer, contains('_bindPlayer(managedPlayer);'));
        expect(smartPlayer, contains('_scheduleMaybePlay();'));
      },
    );

    test('home video search stays separate from the live feed state', () {
      final home = File('lib/screens/home_screen.dart').readAsStringSync();
      final repository = File(
        'lib/services/home/home_feed_repository.dart',
      ).readAsStringSync();

      expect(
        home,
        contains('List<Video> get _currentVideos => _isSearchActive'),
      );
      expect(home, contains('_searchResults.toList(growable: false)'));
      expect(
        home,
        contains('videoController.videoList.toList(growable: false)'),
      );
      expect(home, contains('if (_isSearchActive) {'));
      expect(home, contains('return;'));
      expect(home, contains('_feedIndexBeforeSearch'));
      expect(home, contains('_jumpToPageSilently(restoreIndex)'));
      expect(home, contains('fetchReadyVideosForAuthors'));
      expect(repository, contains('whereIn: ids'));
      expect(home, contains('_isSearchSheetOpen'));
    });

    test('home pending live videos use a clear non-overlapping chip', () {
      final home = File('lib/screens/home_screen.dart').readAsStringSync();
      final videoStrings = File(
        'lib/utils/video_ui_strings.dart',
      ).readAsStringSync();

      expect(home, contains('_buildPendingLiveVideosChip'));
      expect(home, contains('VideoUiStrings.pendingVideosLabel(pending)'));
      expect(home, contains('VideoUiStrings.pendingVideosSemantic(pending)'));
      // The offset is computed rather than assumed. `extendBodyBehindAppBar`
      // puts the body at y = 0, so clearing the bar means clearing the status
      // bar *and* the toolbar -- a `SafeArea` wrapping a `kToolbarHeight`
      // constant said that in two places, and only stayed true while the chip
      // lived in the floatingActionButton slot.
      expect(
        home,
        contains('MediaQuery.paddingOf(context).top + kToolbarHeight + 10'),
      );
      expect(home, contains('_isSearchSheetOpen'));
      expect(home, contains('HapticFeedback.lightImpact'));
      expect(home, isNot(contains("pending > 1 ? '\$pending nouvelles")));
      expect(videoStrings, contains('pendingVideosLabel'));
      expect(videoStrings, contains('pendingVideosSemantic'));
      expect(videoStrings, contains('pendingVideosAction'));
    });

    test('home route refresh focuses uploaded video before autoplay', () {
      final home = File('lib/screens/home_screen.dart').readAsStringSync();
      final repository = File(
        'lib/services/home/home_feed_repository.dart',
      ).readAsStringSync();

      expect(home, contains('_captureRoutePlaybackRequest'));
      expect(home, contains("_routeFocusVideoId = rawVideoId.trim();"));
      expect(home, contains('_ensureFocusedVideoVisible'));
      expect(home, contains('focusVideoId: _routeFocusVideoId'));
      expect(home, contains('fetchReadyVideoById('));
      expect(home, contains('targetId'));
      expect(repository, contains('Video.fromDoc(doc)'));
      expect(home, contains('_activateHomeIndex(targetIndex'));
    });

    test('home activates a live-ready video after an empty feed', () {
      final controller = File(
        'lib/controller/video_controller.dart',
      ).readAsStringSync();
      final home = File('lib/screens/home_screen.dart').readAsStringSync();

      expect(controller, contains('currentIndex.value < 0'));
      expect(controller, contains('currentIndex.value = 0;'));
      expect(home, contains('_wasHomeFeedEmpty'));
      expect(home, contains('_scheduleHomeFeedActivationAfterEmptyFeed'));
      expect(home, contains('unawaited(_onPageChanged(safeIndex));'));
    });

    test('the profile action left the feed for the navigation bar', () {
      final home = File('lib/screens/home_screen.dart').readAsStringSync();
      final main = File('lib/screens/main_screen.dart').readAsStringSync();
      final profile = File(
        'lib/screens/profile_screen.dart',
      ).readAsStringSync();

      // The avatar was the only way to your own profile, and it was on the
      // *home* app bar — so from Offres, Events or Chat there was no way
      // there at all without going back to the feed first. It is a
      // destination now, reachable from every tab.
      expect(home, isNot(contains('_buildHomeProfileAvatar')));
      expect(home, contains('actions: const [],'));
      expect(main, contains('label: l10n.mainNavProfileLabel,'));
      expect(main, contains('ProfileScreen(uid: user.uid, isReadOnly: false)'));

      // What the avatar guarded still holds where the avatar now lives: no
      // shipped placeholder photo, initials generated from the name.
      expect(profile, isNot(contains('assets/default_avatar.jpg')));
      expect(profile, contains('String _profileInitials(AppUser user)'));
      expect(profile, contains('errorBuilder'));
    });
  });
}
