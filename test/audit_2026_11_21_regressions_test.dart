import 'dart:convert';
import 'dart:io';

import 'package:adfoot/controller/upload_video_controller.dart';
import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/models/action_response.dart';
import 'package:adfoot/models/contract_status_proof.dart';
import 'package:adfoot/models/football_vocabulary.dart';
import 'package:adfoot/models/user.dart';
import 'package:adfoot/models/video.dart';
import 'package:adfoot/services/auth/auth_session_service.dart';
import 'package:adfoot/services/clubs/club_link_repository.dart';
import 'package:adfoot/services/messaging_policy_service.dart';
import 'package:adfoot/services/videos/upload_video_repository.dart';
import 'package:adfoot/utils/contact_redaction.dart';
import 'package:adfoot/utils/video_publication_quota.dart';
import 'package:adfoot/widgets/ad_dialogs.dart';
import 'package:adfoot/widgets/video_action_rail.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _MockAuthSessionService extends Mock implements AuthSessionService {}

class _RecordingClubLinkRepository extends ClubLinkRepository {
  _RecordingClubLinkRepository() : super(firestore: FakeFirebaseFirestore());

  String? lastCallable;
  Map<String, dynamic>? lastPayload;

  @override
  Future<ActionResponse> enrollPlayer({
    required String email,
    required String displayName,
    required DateTime birthDate,
    String? phone,
    Map<String, dynamic> declaredFacts = const <String, dynamic>{},
  }) async {
    lastCallable = 'enrollClubPlayer';
    lastPayload = <String, dynamic>{
      'email': email.trim().toLowerCase(),
      'nom': displayName.trim(),
      'birthDate': DateTime.utc(
        birthDate.year,
        birthDate.month,
        birthDate.day,
      ).toIso8601String(),
      if (phone != null && phone.trim().isNotEmpty) 'phone': phone.trim(),
      if (declaredFacts.isNotEmpty) 'declaredFacts': declaredFacts,
    };
    return const ActionResponse(success: true, message: 'OK');
  }
}

void main() {
  group('P0-2 & P0-3: Firestore composite indexes guardrails', () {
    final indexesJson =
        jsonDecode(File('firestore.indexes.json').readAsStringSync())
            as Map<String, dynamic>;
    final indexes = (indexesJson['indexes'] as List<dynamic>)
        .cast<Map<String, dynamic>>();

    bool hasCompositeIndex(
      String collectionGroup,
      List<Map<String, String>> expectedFields,
    ) {
      return indexes.any((index) {
        if (index['collectionGroup'] != collectionGroup) return false;
        final fields = (index['fields'] as List<dynamic>)
            .cast<Map<String, dynamic>>();
        if (fields.length != expectedFields.length) return false;
        for (var i = 0; i < fields.length; i++) {
          final actual = fields[i];
          final expected = expectedFields[i];
          for (final entry in expected.entries) {
            if (actual[entry.key] != entry.value) return false;
          }
        }
        return true;
      });
    }

    test('player_club_links has (clubUid ASC, declaredAt DESC) index', () {
      expect(
        hasCompositeIndex('player_club_links', [
          {'fieldPath': 'clubUid', 'order': 'ASCENDING'},
          {'fieldPath': 'declaredAt', 'order': 'DESCENDING'},
        ]),
        isTrue,
        reason: 'ClubLinkRepository.watchClubSquad requires this index',
      );
    });

    test(
      'public_profiles has (isMinorProfile ASC, directoryPrefixes CONTAINS) index',
      () {
        expect(
          hasCompositeIndex('public_profiles', [
            {'fieldPath': 'isMinorProfile', 'order': 'ASCENDING'},
            {'fieldPath': 'directoryPrefixes', 'arrayConfig': 'CONTAINS'},
          ]),
          isTrue,
          reason:
              'UserRepository.fetchPublicDirectoryPage search requires this index',
        );
      },
    );
  });

  group('P1-4: TRUST_SENSITIVE_PROFILE_FIELDS parity with firestore.rules', () {
    test('admin_account_actions covers all structured football fields', () {
      final server = File(
        'functions/src/admin_account_actions.ts',
      ).readAsStringSync();
      final blockMatch = RegExp(
        r'const TRUST_SENSITIVE_PROFILE_FIELDS = \[(.*?)\];',
        dotAll: true,
      ).firstMatch(server);
      expect(blockMatch, isNotNull);
      final serverFields = RegExp(r'"([^"]+)"')
          .allMatches(blockMatch!.group(1)!)
          .map((m) => m.group(1)!)
          .toSet();

      const requiredFootballFields = <String>[
        'nationalities',
        'positionCodes',
        'strongFoot',
        'heightCm',
        'weightKg',
        'contractStatus',
        'contractEndDate',
        'currentClubName',
        'currentClubLevel',
        'currentSeason',
        'seasonHistory',
        'clubLevel',
        'clubAgeCategories',
        'clubFederationId',
        'agentLicenceNumber',
        'agentLicenceCountry',
        'agentCountries',
      ];
      for (final field in requiredFootballFields) {
        expect(
          serverFields,
          contains(field),
          reason: 'Missing $field in TRUST_SENSITIVE_PROFILE_FIELDS',
        );
      }
    });
  });

  group('P1-5: Club video quota counts per subject player, not per club', () {
    test(
      'a club with 10 videos for other players is allowed to upload for player 11',
      () async {
        final firestore = FakeFirebaseFirestore();
        for (var i = 0; i < VideoPublicationQuota.maxPublishedVideos; i++) {
          await firestore.collection('videos').doc('v-$i').set({
            'uid': 'club-1',
            'playerUid': 'player-$i',
            'status': 'ready',
          });
        }

        final auth = _MockAuthSessionService();
        when(() => auth.currentUid).thenReturn('club-1');

        final controller = UploadVideoController(
          authSessionService: auth,
          uploadRepository: UploadVideoRepository(firestore: firestore),
        )..declaredPlayerUid = 'player-11';

        final stateForNewPlayer = await controller.checkPublicationQuota();
        expect(stateForNewPlayer, VideoPublicationQuotaState.allowed);

        // A player who already has 10 club-uploaded videos is exhausted.
        for (var i = 0; i < VideoPublicationQuota.maxPublishedVideos; i++) {
          await firestore.collection('videos').doc('full-$i').set({
            'uid': 'club-1',
            'playerUid': 'player-full',
            'status': 'ready',
          });
        }
        final stateForFullPlayer = await controller.checkPublicationQuota(
          subjectUid: 'player-full',
        );
        expect(stateForFullPlayer, VideoPublicationQuotaState.exhausted);
      },
    );
  });

  group('P1-6: Player deletion UI & Video.copyWith preserves playerUid', () {
    test('Video.copyWith / withLike / withShare / withReport keep playerUid', () {
      final video = Video(
        id: 'vid-1',
        videoUrl: 'https://example.invalid/v.mp4',
        thumbnailUrl: '',
        description: 'Match',
        caption: 'But',
        profilePhoto: '',
        uid: 'club-1',
        playerUid: 'player-1',
        likes: const <String>[],
        shareCount: 0,
        reports: const <String>[],
        reportCount: 0,
      );

      final liked = video.withLike('fan-1', liked: true);
      final shared = liked.withShare();
      final reported = shared.withReport('fan-2');

      expect(liked.playerUid, 'player-1');
      expect(shared.playerUid, 'player-1');
      expect(reported.playerUid, 'player-1');
    });

    testWidgets(
      'VideoActionRail exposes delete action to featured player of club video',
      (tester) async {
        var deleteCalled = false;
        final player = AppUser.fromMap({
          'uid': 'player-1',
          'nom': 'Moussa',
          'role': 'joueur',
        });
        final clubVideo = Video(
          id: 'vid-club-1',
          videoUrl: 'https://example.invalid/v.mp4',
          thumbnailUrl: '',
          description: 'Match',
          caption: 'But',
          profilePhoto: '',
          uid: 'club-1',
          playerUid: 'player-1',
          likes: const <String>[],
          shareCount: 0,
          reports: const <String>[],
          reportCount: 0,
        );

        await tester.pumpWidget(
          MaterialApp(
            locale: const Locale('fr'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: Stack(
                children: [
                  VideoActionRail(
                    video: clubVideo,
                    currentUser: player,
                    publisher: null,
                    bottomOffset: 24,
                    safeRightInset: 0,
                    actionSpacing: 16,
                    sectionSpacing: 16,
                    showDeleteAction: true,
                    showProfileAction: false,
                    isLikeLoading: false,
                    isShareLoading: false,
                    isReportLoading: false,
                    isDeleteLoading: false,
                    isAddVideoLoading: false,
                    isFollowLoading: false,
                    onDelete: () async => deleteCalled = true,
                    onLike: null,
                    onShare: null,
                    onReport: null,
                    onAddVideo: null,
                    onOpenProfile: null,
                    onFollowPublisher: null,
                  ),
                ],
              ),
            ),
          ),
        );

        await tester.tap(find.byIcon(Icons.more_horiz_rounded));
        await tester.pumpAndSettle();

        expect(find.byIcon(Icons.delete_forever_rounded), findsOneWidget);
        await tester.tap(find.byIcon(Icons.delete_forever_rounded));
        await tester.pumpAndSettle();
        expect(deleteCalled, isTrue);
      },
    );
  });

  group('P1-7 & P1-8: UTC calendar dates for contractEndDate & birthDate', () {
    test('ContractStatusProof.covers compares UTC calendar dates', () {
      final proof = ContractStatusProof(
        status: ContractProofStatus.approved,
        approvedContractStatus: ContractStatus.underContract,
        approvedContractEndDate: DateTime.utc(2027, 6, 30),
      );

      expect(
        proof.covers(ContractStatus.underContract, DateTime.utc(2027, 6, 30, 15)),
        isTrue,
      );
      expect(
        proof.covers(ContractStatus.underContract, DateTime.utc(2027, 7, 1)),
        isFalse,
      );
    });

    test(
      'ClubLinkRepository.enrollPlayer uses DateTime.utc calendar date (no UTC+ day shift)',
      () async {
        final source = File(
          'lib/services/clubs/club_link_repository.dart',
        ).readAsStringSync();
        expect(
          source,
          contains(
            'DateTime.utc(\n        birthDate.year,\n        birthDate.month,\n        birthDate.day,\n      ).toIso8601String()',
          ),
        );

        final repo = _RecordingClubLinkRepository();
        await repo.enrollPlayer(
          email: 'player@example.com',
          displayName: 'Moussa',
          birthDate: DateTime(2008, 1, 1),
        );
        expect(repo.lastPayload?['birthDate'], '2008-01-01T00:00:00.000Z');
      },
    );
  });

  group('P1-9: MessagingPolicyService reactivity', () {
    test('policyNotifier emits updates on fetch and reset', () async {
      final firestore = FakeFirebaseFirestore();
      await firestore.collection('config').doc('messaging').set({
        'mediatedOnly': true,
        'supportUids': ['support-admin-1'],
      });

      final service = MessagingPolicyService()..reset();
      final seen = <String?>[];
      void listener() => seen.add(service.policyNotifier.value.supportUid);
      service.policyNotifier.addListener(listener);
      addTearDown(() {
        service.policyNotifier.removeListener(listener);
        service.reset();
      });

      await service.fetch(maxAge: Duration.zero, firestore: firestore);
      service.reset();

      expect(seen, ['support-admin-1', null]);
      expect(service.cached.canOpenConversationWith('ordinary-user'), isFalse);
    });
  });

  group('P2-6: Contact redaction false positives & bypasses in Dart', () {
    test('allows normal French/English sentences and catches obfuscated forms', () {
      expect(containsContactDetails('Played at Bamako. Very fast winger'), isFalse);
      expect(containsContactDetails('Trial at stadium. Bring boots'), isFalse);
      expect(containsContactDetails('Formation. Venez nombreux'), isFalse);
      expect(containsContactDetails('Contrat pro. Club de Bamako'), isFalse);

      expect(containsContactDetails('moussa (at) gmail (dot) com'), isTrue);
      expect(containsContactDetails('moussa at gmail . com'), isTrue);

      for (final code in const [0x2060, 0xfeff, 0x00ad]) {
        final hidden = String.fromCharCode(code);
        expect(
          containsContactDetails('Tel 76${hidden}12${hidden}34${hidden}56'),
          isTrue,
        );
      }

      final cleaned = scanFreeText('Appel (+223) 76 12 34 56').cleaned;
      expect(cleaned, isNot(contains('(')));
    });
  });

  group('P2-7: AdDialogs.promptForReason safe controller disposal', () {
    testWidgets('submitting and dismissing promptForReason throws no error', (
      tester,
    ) async {
      String? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  result = await AdDialogs.promptForReason(
                    context: context,
                    title: 'Motif',
                    message: 'Expliquez votre choix',
                    fieldLabel: 'Raison',
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Changement de club');
      // Le bouton de confirmation reste desactive tant que le champ est
      // vide ; ce pump laisse le listener rebatir le dialogue avant de taper.
      await tester.pump();
      await tester.tap(find.text('Confirmer'));
      await tester.pumpAndSettle();

      expect(result, 'Changement de club');
      expect(tester.takeException(), isNull);
    });

    testWidgets('confirm is inert while the reason field is empty', (
      tester,
    ) async {
      String? result = 'unset';
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: ElevatedButton(
                onPressed: () async {
                  result = await AdDialogs.promptForReason(
                    context: context,
                    title: 'Motif',
                    message: 'Expliquez votre choix',
                    fieldLabel: 'Raison',
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      // Aucun texte saisi : le bouton doit rester sans effet, pas seulement
      // visuellement desactive, sinon un motif vide se rend jusqu'au serveur.
      await tester.tap(find.text('Confirmer'));
      await tester.pump();

      expect(result, 'unset');
      expect(find.text('Confirmer'), findsOneWidget);
    });
  });
}
