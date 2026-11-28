import 'package:cloud_firestore/cloud_firestore.dart';

/// Liste de favoris (shortlist) privee creee par un recruteur, un agent ou un
/// club pour organiser ses joueurs suivis (ex. « Mercato ete », « Ailiers U20 »).
class FavoriteList {
  const FavoriteList({
    required this.id,
    required this.name,
    this.description = '',
    this.createdAt,
    this.updatedAt,
  });

  static const int maxNameLength = 60;
  static const int maxDescriptionLength = 200;
  static const int maxListsPerUser = 30;

  final String id;
  final String name;
  final String description;
  final DateTime? createdAt;
  final DateTime? updatedAt;

  factory FavoriteList.fromMap(String id, Map<String, dynamic> map) {
    return FavoriteList(
      id: id.trim(),
      name: normalizeName(map['name']?.toString() ?? ''),
      description: normalizeDescription(map['description']?.toString() ?? ''),
      createdAt: _parseNullableDate(map['createdAt']),
      updatedAt: _parseNullableDate(map['updatedAt']),
    );
  }

  static String normalizeName(String raw) {
    final trimmed = raw.trim();
    if (trimmed.length <= maxNameLength) {
      return trimmed;
    }
    return trimmed.substring(0, maxNameLength).trim();
  }

  static String normalizeDescription(String raw) {
    final trimmed = raw.trim();
    if (trimmed.length <= maxDescriptionLength) {
      return trimmed;
    }
    return trimmed.substring(0, maxDescriptionLength).trim();
  }

  FavoriteList copyWith({
    String? id,
    String? name,
    String? description,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) {
    return FavoriteList(
      id: id ?? this.id,
      name: name ?? this.name,
      description: description ?? this.description,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is FavoriteList &&
        other.id == id &&
        other.name == name &&
        other.description == description &&
        other.createdAt == createdAt &&
        other.updatedAt == updatedAt;
  }

  @override
  int get hashCode => Object.hash(id, name, description, createdAt, updatedAt);
}

/// Joueur enregistre dans les favoris d'un recruteur, agent ou club.
///
/// Un seul document par joueur favori (`users/{uid}/favorites/{playerUid}`)
/// porte son appartenance a zero, une ou plusieurs listes ([listIds]) ainsi
/// qu'une note de scouting strictement privee ([note]).
class FavoritePlayerEntry {
  const FavoritePlayerEntry({
    required this.playerUid,
    this.listIds = const <String>[],
    this.note = '',
    this.createdAt,
    this.updatedAt,
  });

  static const int maxNoteLength = 300;
  static const int maxListsPerPlayer = 20;

  final String playerUid;
  final List<String> listIds;
  final String note;
  final DateTime? createdAt;
  final DateTime? updatedAt;

  bool get hasNote => note.trim().isNotEmpty;

  bool isInList(String listId) => listIds.contains(listId);

  factory FavoritePlayerEntry.fromMap(
    String docId,
    Map<String, dynamic> map,
  ) {
    final rawPlayerUid = map['playerUid']?.toString().trim() ?? '';
    return FavoritePlayerEntry(
      playerUid: rawPlayerUid.isNotEmpty ? rawPlayerUid : docId.trim(),
      listIds: normalizeListIds(
        map['listIds'] is Iterable
            ? (map['listIds'] as Iterable).map((item) => item.toString())
            : const <String>[],
      ),
      note: normalizeNote(map['note']?.toString() ?? ''),
      createdAt: _parseNullableDate(map['createdAt']),
      updatedAt: _parseNullableDate(map['updatedAt']),
    );
  }

  static List<String> normalizeListIds(Iterable<String> rawIds) {
    final seen = <String>{};
    final result = <String>[];
    for (final raw in rawIds) {
      final normalized = raw.trim();
      if (normalized.isEmpty || !seen.add(normalized)) {
        continue;
      }
      result.add(normalized);
      if (result.length >= maxListsPerPlayer) {
        break;
      }
    }
    return List<String>.unmodifiable(result);
  }

  static String normalizeNote(String raw) {
    final trimmed = raw.trim();
    if (trimmed.length <= maxNoteLength) {
      return trimmed;
    }
    return trimmed.substring(0, maxNoteLength).trim();
  }

  FavoritePlayerEntry copyWith({
    String? playerUid,
    List<String>? listIds,
    String? note,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) {
    return FavoritePlayerEntry(
      playerUid: playerUid ?? this.playerUid,
      listIds: listIds != null
          ? normalizeListIds(listIds)
          : this.listIds,
      note: note != null ? normalizeNote(note) : this.note,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

DateTime? _parseNullableDate(dynamic value) {
  if (value == null) return null;
  if (value is Timestamp) return value.toDate();
  if (value is DateTime) return value;
  if (value is int) return DateTime.fromMillisecondsSinceEpoch(value);
  if (value is String) return DateTime.tryParse(value);
  return null;
}
