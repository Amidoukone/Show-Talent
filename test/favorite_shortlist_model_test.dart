import 'package:adfoot/models/favorite_shortlist.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('FavoriteList', () {
    test('normalizes name and description within strict bounds', () {
      final longName = 'A' * (FavoriteList.maxNameLength + 25);
      final longDesc = 'B' * (FavoriteList.maxDescriptionLength + 40);

      final list = FavoriteList.fromMap(' list_1 ', {
        'name': '  $longName  ',
        'description': '  $longDesc  ',
        'createdAt': Timestamp.fromDate(DateTime.utc(2026, 11, 20)),
        'updatedAt': Timestamp.fromDate(DateTime.utc(2026, 11, 21)),
      });

      expect(list.id, 'list_1');
      expect(list.name.length, FavoriteList.maxNameLength);
      expect(list.description.length, FavoriteList.maxDescriptionLength);
      expect(list.createdAt?.toUtc(), DateTime.utc(2026, 11, 20));
      expect(list.updatedAt?.toUtc(), DateTime.utc(2026, 11, 21));
    });

    test('copyWith updates only requested fields', () {
      const original = FavoriteList(
        id: 'l1',
        name: 'Mercato',
        description: 'Ailiers',
      );
      final updated = original.copyWith(name: 'Mercato hiver');
      expect(updated.id, 'l1');
      expect(updated.name, 'Mercato hiver');
      expect(updated.description, 'Ailiers');
    });
  });

  group('FavoritePlayerEntry', () {
    test('deduplicates, trims and caps listIds and note', () {
      final rawIds = List<String>.generate(
        FavoritePlayerEntry.maxListsPerPlayer + 5,
        (i) => ' list_$i ',
      );
      rawIds.insert(0, 'list_0');
      rawIds.insert(0, '   ');

      final entry = FavoritePlayerEntry.fromMap('player_1', {
        'playerUid': 'player_1',
        'listIds': rawIds,
        'note': '  ${'X' * (FavoritePlayerEntry.maxNoteLength + 50)}  ',
      });

      expect(entry.playerUid, 'player_1');
      expect(entry.listIds.length, FavoritePlayerEntry.maxListsPerPlayer);
      expect(entry.listIds.toSet().length, entry.listIds.length);
      expect(entry.note.length, FavoritePlayerEntry.maxNoteLength);
      expect(entry.hasNote, isTrue);
      expect(entry.isInList('list_0'), isTrue);
      expect(entry.isInList('unknown'), isFalse);
    });

    test('falls back to docId when playerUid field is absent', () {
      final entry = FavoritePlayerEntry.fromMap('player_fallback', const {});
      expect(entry.playerUid, 'player_fallback');
      expect(entry.listIds, isEmpty);
      expect(entry.hasNote, isFalse);
    });
  });
}
