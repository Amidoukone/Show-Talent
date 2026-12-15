import 'package:cloud_firestore/cloud_firestore.dart';

import 'package:adfoot/models/football_vocabulary.dart';
import 'package:adfoot/models/user.dart';

class Offre {
  String id;
  String titre;
  String description;
  DateTime dateDebut;
  DateTime dateFin;
  AppUser recruteur;
  List<AppUser> candidats;
  String statut;
  DateTime dateCreation;

  // Optional enriched fields
  String? localisation;
  String? remuneration;
  /// Les postes recherchés, dans le vocabulaire des joueurs.
  ///
  /// C'est le champ qui rend le rapprochement possible. Tant qu'il était du
  /// texte libre (« Ex: Attaquant, milieu relayeur »), un club qui cherchait un
  /// défenseur central ne tombait jamais sur les fiches marquées `CB` : les
  /// deux côtés du marché ne parlaient pas la même langue, et coder le joueur
  /// seul n'aurait servi à rien.
  ///
  /// Jusqu'à [FootballPosition.maxPerQuery], parce qu'un club cherche souvent
  /// « un CB ou un LB » et que c'est la borne d'`array-contains-any`.
  List<FootballPosition> positionCodes;

  /// Les catégories visées.
  ///
  /// Remplace la moitié de l'ancien champ `niveau`, dont l'exemple disait tout
  /// de la confusion : « Ex: U19, Sénior, Pro » mélangeait une catégorie d'âge
  /// et un niveau de compétition dans une seule ligne de texte.
  List<AgeCategory> ageCategories;

  /// Le niveau de la structure, l'autre moitié de l'ancien `niveau`.
  ClubLevel? clubLevel;
  String? pieceJointeUrl;
  int? vues;
  List<String>? viewedBy;
  DateTime? archivedAt;
  DateTime? lastUpdated;

  // Local read state only. Never serialize to the public document.
  bool participationUnavailable = false;
  // Le total privé inclut aussi les autres joueurs, absents de la liste locale.
  int? privateParticipantCount;
  int get participantCount => privateParticipantCount ?? candidats.length;

  Offre({
    this.privateParticipantCount,
    required this.id,
    required this.titre,
    required this.description,
    required this.dateDebut,
    required this.dateFin,
    required this.recruteur,
    required this.candidats,
    required this.statut,
    required this.dateCreation,
    this.localisation,
    this.remuneration,
    this.positionCodes = const <FootballPosition>[],
    this.ageCategories = const <AgeCategory>[],
    this.clubLevel,
    this.pieceJointeUrl,
    this.vues,
    this.viewedBy,
    this.archivedAt,
    this.lastUpdated,
  });

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'titre': titre,
      'description': description,
      'dateDebut': dateDebut,
      'dateFin': dateFin,
      'recruteur': recruteur.toEmbeddedMap(),
      'candidats': candidats.map((joueur) => joueur.toEmbeddedMap()).toList(),
      'statut': normalizeStatus(statut),
      'dateCreation': dateCreation,
      'localisation': localisation,
      'remuneration': remuneration,
      'positionCodes': positionCodes.map((p) => p.code).toList(),
      'ageCategories': ageCategories.map((c) => c.code).toList(),
      'clubLevel': clubLevel?.code,
      'pieceJointeUrl': pieceJointeUrl,
      'vues': vues,
      'viewedBy': viewedBy,
      'archivedAt': archivedAt,
      'lastUpdated': lastUpdated,
    };
  }

  static DateTime _parseDate(
    dynamic value, {
    DateTime? fallback,
  }) {
    if (value is Timestamp) return value.toDate();
    if (value is DateTime) return value;
    if (value is int) return DateTime.fromMillisecondsSinceEpoch(value);
    if (value is String) {
      final parsed = DateTime.tryParse(value);
      if (parsed != null) return parsed;
    }
    return fallback ?? DateTime.now();
  }

  static DateTime? _parseNullableDate(dynamic value) {
    if (value == null) return null;
    if (value is Timestamp) return value.toDate();
    if (value is DateTime) return value;
    if (value is int) return DateTime.fromMillisecondsSinceEpoch(value);
    if (value is String) return DateTime.tryParse(value);
    return null;
  }

  static List<Map<String, dynamic>> candidateRows(Map<String, dynamic> map) {
    if (map['privateParticipation'] == true) return [];
    final rows = _readFirst(map, ['candidats', 'participants', 'applications']);
    if (rows is! List) return [];
    return rows.whereType<Map>().map((row) => Map<String, dynamic>.from(row)).toList();
  }

  static dynamic _readFirst(Map<String, dynamic> map, List<String> keys) {
    for (final key in keys) {
      if (map.containsKey(key) && map[key] != null) {
        return map[key];
      }
    }
    return null;
  }

  static int? _toNullableInt(dynamic value) {
    if (value == null) return null;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value);
    return null;
  }

  static String normalizeStatus(String rawStatus) {
    final value = rawStatus.trim().toLowerCase();
    switch (value) {
      case 'ouverte':
      case 'open':
        return 'ouverte';
      case 'fermee':
      case 'fermée':
      case 'closed':
        return 'fermee';
      case 'archivee':
      case 'archivée':
      case 'archive':
      case 'archived':
        return 'archivee';
      case 'brouillon':
      case 'draft':
        return 'brouillon';
      default:
        return value;
    }
  }

  factory Offre.fromMap(
    Map<String, dynamic> map, {
    String? fallbackId,
  }) {
    final rawId = map['id']?.toString().trim() ?? '';
    final resolvedId = rawId.isNotEmpty ? rawId : (fallbackId ?? '');
    final rawRecruteur =
        _readFirst(map, ['recruteur', 'owner', 'author', 'club']);
    final recruteurMap = rawRecruteur is Map
        ? Map<String, dynamic>.from(rawRecruteur)
        : <String, dynamic>{
            'uid': _readFirst(
              map,
              ['recruteurUid', 'ownerUid', 'authorUid', 'clubUid', 'userId'],
            ),
            'nom': _readFirst(
              map,
              ['recruteurNom', 'ownerName', 'authorName', 'clubNom'],
            ),
            'email': _readFirst(
              map,
              ['recruteurEmail', 'ownerEmail', 'authorEmail'],
            ),
            'role': _readFirst(
              map,
              ['recruteurRole', 'ownerRole', 'authorRole', 'clubRole', 'role'],
            ),
            'photoProfil': _readFirst(
              map,
              ['recruteurPhoto', 'ownerPhoto', 'authorPhoto', 'photoProfil'],
            ),
          };

    return Offre(
      privateParticipantCount: map['privateParticipation'] == true
          ? (map['participantCount'] as num?)?.toInt() ?? 0 : null,
      id: resolvedId,
      titre: _readFirst(map, ['titre', 'title', 'intitule', 'poste'])
              ?.toString() ??
          '',
      description:
          _readFirst(map, ['description', 'details', 'contenu', 'body'])
                  ?.toString() ??
              '',
      dateDebut: _parseDate(
        _readFirst(
            map, ['dateDebut', 'startDate', 'createdAt', 'dateCreation']),
      ),
      dateFin: _parseDate(
        _readFirst(map, ['dateFin', 'endDate', 'expirationDate', 'expiresAt']),
      ),
      recruteur: AppUser.fromEmbeddedMap(recruteurMap),
      candidats: List<AppUser>.from(candidateRows(map).map(AppUser.fromEmbeddedMap)),
      statut: normalizeStatus(
        _readFirst(map, ['statut', 'status'])?.toString() ?? 'ouverte',
      ),
      dateCreation: _parseDate(
        _readFirst(map, ['dateCreation', 'createdAt', 'publishedAt']),
      ),
      localisation:
          _readFirst(map, ['localisation', 'location', 'lieu'])?.toString(),
      remuneration:
          _readFirst(map, ['remuneration', 'salary', 'salaire'])?.toString(),
      positionCodes: FootballVocabulary.positions(
        map['positionCodes'],
        max: FootballPosition.maxPerQuery,
      ),
      ageCategories: FootballVocabulary.ageCategories(map['ageCategories']),
      clubLevel: FootballVocabulary.clubLevel(map['clubLevel']),
      pieceJointeUrl: _readFirst(
        map,
        ['pieceJointeUrl', 'attachmentUrl', 'documentUrl'],
      )?.toString(),
      vues: _toNullableInt(map['vues']),
      viewedBy: map['viewedBy'] is List
          ? (map['viewedBy'] as List).map((id) => id.toString()).toList()
          : null,
      archivedAt: _parseNullableDate(map['archivedAt']),
      lastUpdated: _parseNullableDate(map['lastUpdated']),
    );
  }

  factory Offre.fromDoc(DocumentSnapshot<Map<String, dynamic>> doc) {
    final data = doc.data() ?? <String, dynamic>{};
    return Offre.fromMap(data, fallbackId: doc.id);
  }
}
