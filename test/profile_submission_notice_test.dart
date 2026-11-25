import 'dart:io';

import 'package:adfoot/l10n/generated/app_localizations.dart';
import 'package:adfoot/models/user.dart';

import 'package:adfoot/widgets/profile_submission_notice.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

String _read(String path) => File(path).readAsStringSync();

AppUser _user({
  DateTime? submittedAt,
  bool verified = false,
  String status = 'unverified',
  bool minor = false,
  String role = 'joueur',
  Map<String, dynamic> advancedFacts = const <String, dynamic>{},
}) {
  return AppUser.fromMap(<String, dynamic>{
    'uid': 'u1',
    'nom': 'Moussa Diarra',
    'email': 'moussa@example.com',
    'role': role,
    'profileVerified': verified,
    'profileVerificationStatus': status,
    'isMinorProfile': minor,
    if (submittedAt != null) 'profileSubmittedAt': submittedAt,
    ...advancedFacts,
  });
}

/// Un fait professionnel reel, selon le role -- juste assez pour que
/// [AppUser.hasAdvancedProfile] passe a vrai.
const Map<String, dynamic> _playerAdvancedFact = {'positionCodes': ['ST']};
const Map<String, dynamic> _clubAdvancedFact = {'clubLevel': 'amateur'};

/// Compte les appels, sans Firebase : le widget ne demande qu un geste.
class _RecordingSubmit {
  int calls = 0;
  String? lastUid;

  Future<void> call({required String uid}) async {
    calls += 1;
    lastUid = uid;
  }
}

Widget _host(Widget child) {
  return MaterialApp(
    locale: const Locale('fr'),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(body: child),
  );
}

void main() {
  group('la decision de publication est atteignable', () {
    test('un dossier jamais soumis, avec un vrai fait, la reclame', () {
      // Le trou que ce widget ferme : `submitProfileForReview` existait dans
      // le depot et personne ne l appelait, donc un compte que nul club n
      // avait declare restait hors annuaire, inconsultable et injoignable,
      // sans aucun geste pour en sortir.
      expect(
        ProfileSubmissionNotice.isPendingSubmission(
          _user(advancedFacts: _playerAdvancedFact),
        ),
        isTrue,
      );
      // Pour tous les roles, pas seulement pour un joueur declare.
      expect(
        ProfileSubmissionNotice.isPendingSubmission(
          _user(role: 'club', advancedFacts: _clubAdvancedFact),
        ),
        isTrue,
      );
    });

    // Recette staging, 2026-11-25 : un joueur (et un club) pouvait soumettre
    // et publier un dossier ne portant que ce que l'inscription pose seule --
    // le nom, la date de naissance -- et le bouton restait disponible quel
    // que soit le role. Rien de lisible par un recruteur n'a jamais ete
    // exige avant publication.
    test(
      'un dossier sans aucun fait professionnel ne peut pas etre soumis',
      () {
        expect(ProfileSubmissionNotice.isPendingSubmission(_user()), isFalse);
        expect(
          ProfileSubmissionNotice.isPendingSubmission(_user(role: 'club')),
          isFalse,
        );
        expect(
          ProfileSubmissionNotice.isPendingSubmission(
            _user(role: 'recruteur'),
          ),
          isFalse,
        );
      },
    );

    test('un compte fan garde l ancien comportement', () {
      // `shouldShowAdvancedSection` est faux pour ce role : la notion de
      // "fait professionnel" ne s'y applique pas, donc l'exigence ne doit
      // pas non plus s'y appliquer.
      expect(
        ProfileSubmissionNotice.isPendingSubmission(_user(role: 'fan')),
        isTrue,
      );
    });

    test('un dossier deja soumis, verifie ou en examen ne la reclame pas', () {
      expect(
        ProfileSubmissionNotice.isPendingSubmission(
          _user(submittedAt: DateTime.utc(2026, 11, 18)),
        ),
        isFalse,
      );
      expect(
        ProfileSubmissionNotice.isPendingSubmission(
          _user(verified: true, status: 'verified'),
        ),
        isFalse,
      );
      // « pending » est l etat d un profil verifie que son proprietaire vient
      // de modifier : la projection le tolere, donc rien a reclamer.
      expect(
        ProfileSubmissionNotice.isPendingSubmission(_user(status: 'pending')),
        isFalse,
      );
    });

    test('une fiche de mineur ne se soumet pas elle-meme', () {
      // Sa publication releve de `minorProfileApproved`, une decision
      // d administration, et la branche mineur de la projection n exige
      // aucune soumission.
      expect(
        ProfileSubmissionNotice.isPendingSubmission(_user(minor: true)),
        isFalse,
      );
    });
  });

  testWidgets('le bouton soumet le dossier de son titulaire', (tester) async {
    final submit = _RecordingSubmit();
    var refreshed = 0;

    await tester.pumpWidget(
      _host(
        ProfileSubmissionNotice(
          user: _user(advancedFacts: _playerAdvancedFact),
          submit: submit.call,
          onSubmitted: () async => refreshed += 1,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Soumettre mon dossier'), findsOneWidget);
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();

    expect(submit.calls, 1);
    expect(submit.lastUid, 'u1');
    expect(refreshed, 1);
    // La banniere disparait une fois le geste fait, sans attendre un
    // rechargement du profil.
    expect(find.text('Soumettre mon dossier'), findsNothing);
  });

  testWidgets('rien ne s affiche quand il n y a rien a demander', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(
        ProfileSubmissionNotice(
          user: _user(submittedAt: DateTime.utc(2026, 11, 18)),
          submit: _RecordingSubmit().call,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(FilledButton), findsNothing);
  });

  testWidgets(
    'un dossier sans fait professionnel ne montre pas le bouton',
    (tester) async {
      await tester.pumpWidget(
        _host(
          ProfileSubmissionNotice(
            user: _user(),
            submit: _RecordingSubmit().call,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(FilledButton), findsNothing);
      expect(find.text('Soumettre mon dossier'), findsNothing);
    },
  );

  group('le rattrapage protege les comptes deja en ligne', () {
    test('l ecran de profil monte la banniere', () {
      final screen = _read('lib/screens/profile_screen.dart');
      expect(screen, contains('ProfileSubmissionNotice('));
      // Pour tous les roles : la condition ne doit pas etre limitee au joueur.
      final start = screen.indexOf('ProfileSubmissionNotice(');
      final before = screen.substring(start - 400, start);
      expect(before, contains('if (isOwnProfile)'));
      expect(before, isNot(contains('isOwnProfile && user.isPlayer')));
    });

    test('le rattrapage serveur existe et porte son marqueur d audit', () {
      final cleanup = _read('functions/src/cleanup.ts');
      expect(
        cleanup,
        contains('export const backfillGrandfatheredProfileSubmissions'),
      );
      expect(cleanup, contains('profile_submission_grandfather_v1'));
      expect(cleanup, contains('profileSubmissionGrandfathered: true'));
      expect(cleanup, contains('shouldGrandfatherSubmission(data, startedAt)'));
      expect(
        _read('functions/src/index.ts'),
        contains('backfillGrandfatheredProfileSubmissions'),
      );
    });

    test('le champ reste en lecture seule cote client', () {
      // `canSubmitOwnProfileForReview()` n autorise que cette ecriture isolee :
      // faire voyager la date dans la map du document la mettrait sur le
      // chemin de l invariant d invalidation du badge verifie.
      final model = _read('lib/models/user.dart');
      final start = model.indexOf('Map<String, dynamic> toMap()');
      final end = model.indexOf('\n  }', start);
      expect(
        model.substring(start, end),
        isNot(contains('profileSubmittedAt')),
      );

      final embedded = model.indexOf('Map<String, dynamic> toEmbeddedMap()');
      final embeddedEnd = model.indexOf('\n  }', embedded);
      expect(
        model.substring(embedded, embeddedEnd),
        isNot(contains('profileSubmittedAt')),
      );
    });
  });
}
