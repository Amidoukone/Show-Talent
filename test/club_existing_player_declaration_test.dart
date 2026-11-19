import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _read(String path) => File(path).readAsStringSync();

/// Les deux entrées prévues pour déclarer un joueur, et la seconde manquait.
///
/// `enrollClubPlayer` refuse une adresse déjà connue, et c'est délibéré :
/// `provisionAccountCore` met à jour un compte existant quand il en trouve un,
/// donc un club pourrait renommer le compte d'un joueur déjà inscrit et lui
/// déclencher un e-mail de réinitialisation. Le serveur renvoie vers
/// `proposeClubLink`, qui ne touche pas au compte.
///
/// Ce second chemin n'avait ni méthode de dépôt ni écran. Or en production
/// tous les comptes ont été créés par l'administration : un club qui déclare
/// son effectif tombe surtout sur des joueurs déjà inscrits, c'est-à-dire
/// exactement le cas sans issue.
void main() {
  final repository = _read('lib/services/clubs/club_link_repository.dart');
  final screen = _read('lib/screens/club_player_declaration_screen.dart');
  final picker = _read('lib/widgets/club_player_picker_sheet.dart');
  final server = _read('functions/src/club_links.ts');

  group('le joueur deja inscrit a son chemin', () {
    test('le depot appelle le callable prevu, et lui seul', () {
      expect(repository, contains('Future<ActionResponse> proposePlayer('));
      expect(repository, contains("_call('proposeClubLink'"));
      // La charge utile ne porte que l'identifiant et les faits declares :
      // ni nom ni date de naissance, qui ecraseraient le compte du joueur.
      final start = repository.indexOf('Future<ActionResponse> proposePlayer(');
      // Une fenetre fixe plutot qu'une recherche d'accolade fermante : la
      // signature en porte une, et le corps s'arretait avant la charge utile.
      final body = repository.substring(start, start + 500);
      expect(body, contains("'playerUid'"));
      expect(body, contains("'declaredFacts'"));
      expect(body, isNot(contains("'email'")));
      expect(body, isNot(contains("'birthDate'")));
      expect(body, isNot(contains("'nom'")));
    });

    test('le callable existe cote serveur et prend un playerUid', () {
      expect(server, contains('export const proposeClubLink'));
      expect(server, contains('getString(request.data, "playerUid")'));
    });

    test('l ecran de declaration offre les deux modes', () {
      expect(screen, contains('_existingAccount'));
      expect(screen, contains('SegmentedButton<bool>'));
      expect(screen, contains('clubDeclareModeExistingAccount'));
      expect(screen, contains('_repository.proposePlayer('));
      // Le formulaire d identite ne s affiche pas pour un compte existant.
      expect(screen, contains('if (!_existingAccount) ...['));
    });

    test('la declaration sans joueur choisi est refusee avant l appel', () {
      final start = screen.indexOf('if (_existingAccount) {');
      expect(start, greaterThan(-1));
      final body = screen.substring(start, start + 700);
      expect(body, contains('clubDeclarePlayerRequired'));
      expect(
        body.indexOf('clubDeclarePlayerRequired'),
        lessThan(body.indexOf('proposePlayer(')),
        reason: 'rien ne doit partir sans joueur',
      );
    });
  });

  group('le choix du joueur ne dit pas qui est inscrit', () {
    test('la recherche se fait par le nom, dans l annuaire public', () {
      // Chercher une adresse dirait a qui la saisit si elle correspond a un
      // compte, ce que le refus de `enrollClubPlayer` existe pour empecher.
      expect(picker, contains('fetchPublicDirectoryPage('));
      expect(picker, isNot(contains('email')));
    });

    test('seuls des joueurs sont proposes', () {
      expect(picker, contains('.where((user) => user.isPlayer)'));
    });
  });
}
