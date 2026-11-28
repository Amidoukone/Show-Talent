import 'dart:io';

import 'package:adfoot/models/contract_status_proof.dart';
import 'package:adfoot/models/football_vocabulary.dart';
import 'package:adfoot/models/user.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';

String _read(String path) => File(path).readAsStringSync();

void main() {
  group('la piece de statut se lit comme cote serveur', () {
    test('un document sans piece ne dit rien', () {
      const proof = ContractStatusProof.absent;
      expect(proof.submitted, isFalse);
      expect(proof.approved, isFalse);
      expect(proof.covers(ContractStatus.free, null), isFalse);
    });

    test('une piece approuvee couvre le statut examine, et lui seul', () {
      final proof = ContractStatusProof.fromMap(<String, dynamic>{
        'status': 'approved',
        'fileUrl': 'gs://bucket/identityDocuments/u/contractProofs/c_1.pdf',
        'approvedContractStatus': 'free',
        'reviewedAt': Timestamp.fromDate(DateTime.utc(2026, 11, 18)),
      });

      expect(proof.approved, isTrue);
      expect(proof.covers(ContractStatus.free, null), isTrue);
      expect(proof.covers(ContractStatus.amateur, null), isFalse);
      expect(proof.covers(null, null), isFalse);
    });

    test('la date de fin entre dans ce que l examen couvre', () {
      final end = DateTime.utc(2027, 6, 30);
      final proof = ContractStatusProof.fromMap(<String, dynamic>{
        'status': 'approved',
        'approvedContractStatus': 'under_contract',
        'approvedContractEndDate': Timestamp.fromDate(end),
      });

      expect(proof.covers(ContractStatus.underContract, end), isTrue);
      expect(
        proof.covers(ContractStatus.underContract, DateTime.utc(2029, 6, 30)),
        isFalse,
        reason: 'une fin repoussee change ce qu un club lit',
      );
      expect(proof.covers(ContractStatus.underContract, null), isFalse);
    });

    test('une piece en attente ou ecartee ne couvre rien', () {
      for (final status in const <String>['pending', 'rejected']) {
        final proof = ContractStatusProof.fromMap(<String, dynamic>{
          'status': status,
          'approvedContractStatus': 'free',
        });
        expect(
          proof.covers(ContractStatus.free, null),
          isFalse,
          reason: status,
        );
      }
    });

    test('le profil lit la piece sans la rendre ecrivable', () {
      final user = AppUser.fromMap(<String, dynamic>{
        'uid': 'joueur-1',
        'nom': 'Moussa Diarra',
        'role': 'joueur',
        'email': 'joueur@example.com',
        'contractStatus': 'free',
        'contractStatusProof': <String, dynamic>{
          'status': 'approved',
          'approvedContractStatus': 'free',
        },
      });

      expect(user.contractStatusProof.approved, isTrue);
      // La map embarquee est recopiee telle quelle dans les candidatures et
      // les inscriptions, et les regles comparent ces lignes par valeur.
      expect(user.toEmbeddedMap().containsKey('contractStatusProof'), isFalse);
      // Et la map du document utilisateur ne la porte pas : la regle refuserait
      // toute l ecriture, pas seulement ce champ.
      expect(user.toMap().containsKey('contractStatusProof'), isFalse);
    });
  });

  group('le verdict reste au serveur', () {
    final rules = _read('firestore.rules');
    final repository = _read('lib/services/users/profile_repository.dart');

    test('le champ est absent de la liste blanche du proprietaire', () {
      // Le cas que ce controle existe pour fermer : un joueur qui ecrirait
      // lui-meme « approved » rendrait l examen decoratif, et c est l examen
      // qui fait toute la valeur du statut publie.
      final start = rules.indexOf('function canUpdateOwnProfile()');
      expect(start, greaterThan(-1));
      final end = rules.indexOf(']', start);
      final whitelist = rules.substring(start, end);

      expect(whitelist, isNot(contains('"contractStatusProof"')));
      // Le statut lui-meme reste ecrivable : c est sa declaration, et c est sa
      // publication que la piece commande.
      expect(whitelist, contains('"contractStatus"'));
    });

    test('la liste de confiance du client ne le reclame pas', () {
      // `_trustSensitiveProfileKeys` decide si le client joint la remise a
      // zero du badge verifie. Un champ que le client n ecrit jamais n y a
      // rien a faire, et l y mettre ferait joindre cette remise a zero a une
      // ecriture qui n existe pas.
      expect(repository, isNot(contains("'contractStatusProof'")));
    });

    test('la file de destruction est fermee aux deux sens', () {
      final start = rules.indexOf('match /contract_proof_purges/{docId}');
      expect(start, greaterThan(-1), reason: 'la collection doit etre epelee');
      // La fin du bloc, et non le premier `}` rencontre : celui-la ferme
      // `{docId}` sur la ligne du match.
      final end = rules.indexOf('\n    }', start);
      expect(end, greaterThan(start));
      expect(
        rules.substring(start, end),
        contains('allow read, write: if false'),
      );
    });

    test('le chemin de stockage est le meme des deux cotes', () {
      final storage = _read('storage.rules');
      final serverModule = _read('functions/src/contract_status_proof.ts');

      expect(
        storage,
        contains('match /identityDocuments/{uid}/contractProofs/{fileName}'),
      );
      expect(
        serverModule,
        contains('CONTRACT_PROOF_STORAGE_SEGMENT = "contractProofs"'),
      );
      // Le nom de fichier aussi : le callable refuse une reference que
      // storage.rules n aurait pas laisse ecrire.
      expect(
        storage,
        contains(
          "fileName.matches('^contract_[0-9]+\\\\.(pdf|jpg|jpeg|png)\$')",
        ),
      );
      expect(serverModule, contains(r'/^contract_\d+\.(pdf|jpg|jpeg|png)$/'));
    });

    test('un recruteur verifie ne lit pas la piece', () {
      final storage = _read('storage.rules');
      final start = storage.indexOf('function canReadContractProof(uid)');
      expect(start, greaterThan(-1));
      final end = storage.indexOf('\n    }', start);
      final body = storage.substring(start, end);

      // La difference avec canReadPassportPhoto, qui partage le meme dossier.
      expect(body, isNot(contains('isVerifiedRecruiter()')));
      expect(body, contains('isAdminOperator()'));
    });
  });

  group('la conservation des pieces est decidee dans le code', () {
    final module = _read('functions/src/contract_status_proof.ts');

    test('les deux termes sont nommes et commentes', () {
      // Fixes avant le premier depot, et non apres : une purge retroactive
      // coute toujours plus qu une regle posee d avance.
      expect(
        module,
        contains('APPROVED_PROOF_RETENTION_MS = 730 * 24 * 60 * 60 * 1000'),
      );
      expect(
        module,
        contains('REJECTED_PROOF_RETENTION_MS = 90 * 24 * 60 * 60 * 1000'),
      );
    });

    test('la purge programmee consomme la file', () {
      final actions = _read('functions/src/contract_proof_actions.ts');
      expect(actions, contains('export const purgeExpiredContractProofs'));
      expect(actions, contains('CONTRACT_PROOF_PURGE_COLLECTION'));
      expect(actions, contains('.where("purgeAfter", "<=", now)'));
    });

    test('les fiches deja publiees sont reprojetees', () {
      // Un declencheur ne voit que les ecritures. Sans ce rattrapage, une
      // fiche publiee il y a trois mois garderait indefiniment le statut que
      // son titulaire avait declare sans piece, c'est-a-dire exactement ce
      // que ce lot retire, et sur la population la plus visible.
      final cleanup = _read('functions/src/cleanup.ts');
      expect(
        cleanup,
        contains('export const backfillContractStatusVisibility'),
      );
      expect(cleanup, contains('public_profiles_contract_status_v1'));
      expect(
        _read('functions/src/index.ts'),
        contains('backfillContractStatusVisibility'),
      );
    });

    test('les trois callables sont exportes', () {
      final index = _read('functions/src/index.ts');
      for (final callable in const <String>[
        'submitContractStatusProof',
        'reviewContractStatusProof',
        'purgeExpiredContractProofs',
      ]) {
        expect(index, contains(callable), reason: callable);
      }
    });
  });
}
