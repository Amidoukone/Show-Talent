import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:adfoot/models/managed_player_declaration.dart';

void main() {
  group('ManagedPlayerDeclaration.fromMap', () {
    test('parses a pending declaration with football facts', () {
      final declaration = ManagedPlayerDeclaration.fromMap({
        'id': 'decl-1',
        'managedPlayerUid': 'player-1',
        'clubUid': 'club-1',
        'managedPlayerNom': 'Jeune Talent',
        'status': 'pending_review',
        'declaredFacts': {
          'positionCodes': ['ST', 'AM'],
          'nationalities': ['ML'],
          'strongFoot': 'right',
          'heightCm': 178,
          'weightKg': 70,
        },
        'declaredAt': Timestamp.fromDate(DateTime.utc(2026, 1, 1)),
      });

      expect(declaration.id, 'decl-1');
      expect(declaration.managedPlayerUid, 'player-1');
      expect(declaration.clubUid, 'club-1');
      expect(declaration.managedPlayerNom, 'Jeune Talent');
      expect(declaration.status, ManagedPlayerDeclarationStatus.pendingReview);
      expect(declaration.declaredFacts.positionCodes.map((p) => p.code), ['ST', 'AM']);
      expect(declaration.declaredFacts.nationalities, ['ML']);
      expect(declaration.declaredAt?.toUtc(), DateTime.utc(2026, 1, 1));
    });

    test('falls back to the document id and tolerates a missing name', () {
      final declaration = ManagedPlayerDeclaration.fromMap(
        {
          'managedPlayerUid': 'player-2',
          'clubUid': 'club-2',
          'status': 'rejected',
          'rejectionReason': 'Dossier incomplet',
        },
        fallbackId: 'decl-2',
      );

      expect(declaration.id, 'decl-2');
      expect(declaration.managedPlayerNom, isNull);
      expect(declaration.status, ManagedPlayerDeclarationStatus.rejected);
      expect(declaration.rejectionReason, 'Dossier incomplet');
      expect(declaration.declaredFacts.isEmpty, isTrue);
    });

    test('a declaration withdrawn before review parses as withdrawn', () {
      final declaration = ManagedPlayerDeclaration.fromMap({
        'managedPlayerUid': 'player-4',
        'clubUid': 'club-4',
        'status': 'withdrawn',
        'managedPlayerArchived': true,
      });

      expect(declaration.status, ManagedPlayerDeclarationStatus.withdrawn);
      expect(declaration.archived, isTrue);
    });

    test('an unrecognized status parses as unknown rather than guessing', () {
      final declaration = ManagedPlayerDeclaration.fromMap({
        'managedPlayerUid': 'player-3',
        'clubUid': 'club-3',
        'status': 'some_future_status',
      });

      expect(declaration.status, ManagedPlayerDeclarationStatus.unknown);
    });
  });
}
