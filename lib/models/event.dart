import 'package:adfoot/models/football_vocabulary.dart';
import 'package:adfoot/models/user.dart';
import 'package:cloud_firestore/cloud_firestore.dart';

class Event {
  final String id;
  final String titre;
  final String description;
  final DateTime dateDebut;
  final DateTime dateFin;
  final AppUser organisateur;
  final List<AppUser> participants;

  // Canonical statuses: brouillon / ouvert / ferme / archive.
  String statut;

  final String lieu;

  /// Comment l'organisateur recrute ses participants — **pas** qui voit
  /// l'evenement.
  ///
  /// Le nom dit le contraire, et c'est ce qui a rendu le defaut invisible :
  /// l'ecran affichait « Visibilité : Privé » sur un document que
  /// `allow read: if signedInAndActive()` rend lisible par tout compte actif,
  /// sans jamais consulter ce champ. Le filtre « Privé » de la liste ne
  /// masquait l'evenement qu'a celui qui cochait le filtre inverse.
  ///
  /// Ce n'est pas reparable par une regle seule, pour la raison deja ecrite
  /// dans `firestore.rules` a propos de `profilePublic` : un `list` echoue en
  /// entier des qu'un seul document du resultat est refuse, donc filtrer la
  /// lecture viderait la liste au lieu de la restreindre. Le vrai
  /// cloisonnement demande de decouper le document.
  ///
  /// En attendant, les libelles disent ce que le champ fait reellement —
  /// « Inscription ouverte à tous » / « Sur sélection » — plutot qu'une
  /// confidentialite qui n'existe pas. Le nom du champ, lui, ne bouge pas :
  /// il est ecrit en base et lu par le portail admin.
  final bool estPublic;

  final DateTime createdAt;

  /// Les postes que cet evenement vient chercher, dans le vocabulaire des
  /// joueurs.
  ///
  /// L'offre porte le meme champ depuis 72f1b03, et c'est ce qui la rend
  /// trouvable. L'evenement, lui, n'avait que [tags] : du texte libre, c'est-a-
  /// dire exactement ce que `football_vocabulary.dart` existe pour supprimer.
  /// Un lateral gauche U19 trouvait donc l'offre qui le cherchait, mais pas la
  /// detection ou il aurait du se presenter -- alors que les deux onglets
  /// vivent sous « Opportunites » en promettant la meme chose.
  ///
  /// Jusqu'a [FootballPosition.maxPerQuery], comme pour l'offre : c'est la
  /// borne d'`array-contains-any`, et une detection cherche souvent plusieurs
  /// postes a la fois.
  List<FootballPosition> positionCodes;

  /// Les categories d'age concernees.
  ///
  /// Un club n'organise pas une detection « pour les jeunes », il en organise
  /// une en U17. Filtre sur la page deja chargee, pas au serveur : un index
  /// composite Firestore n'accepte qu'un seul champ tableau, et [positionCodes]
  /// occupe cette place -- la meme contrainte, tranchee de la meme facon, que
  /// pour l'offre et pour la recherche de talents.
  List<AgeCategory> ageCategories;

  /// Le niveau de la structure qui organise.
  ///
  /// Une detection de centre de formation et un tournoi amateur ne s'adressent
  /// pas aux memes joueurs, et une fiche qui ne le dit pas oblige a demander.
  ClubLevel? clubLevel;

  // Optional fields.
  int? capaciteMax;
  List<String>? tags;
  String? streamingUrl;
  String? flyerUrl;
  int? views;

  /// Qui a deja compte dans [views].
  ///
  /// L'offre porte la meme paire depuis toujours, et c'est elle qui rend le
  /// compteur honnete : sans la liste, une regle ne peut pas verifier qu'un
  /// increment correspond a un lecteur nouveau, et un client boucle sur
  /// `FieldValue.increment(1)` autant qu'il veut.
  List<String>? viewedBy;

  DateTime? archivedAt;
  DateTime? lastUpdated;

  // Local read state only. Never serialize to the public document.
  bool participationUnavailable = false;
  // Le total privé inclut aussi les autres joueurs, absents de la liste locale.
  int? privateParticipantCount;
  int get participantCount => privateParticipantCount ?? participants.length;

  Event({
    this.privateParticipantCount,
    required this.id,
    required this.titre,
    required this.description,
    required this.dateDebut,
    required this.dateFin,
    required this.organisateur,
    required this.participants,
    required this.statut,
    required this.lieu,
    required this.estPublic,
    required this.createdAt,
    this.positionCodes = const <FootballPosition>[],
    this.ageCategories = const <AgeCategory>[],
    this.clubLevel,
    this.capaciteMax,
    this.tags,
    this.streamingUrl,
    this.flyerUrl,
    this.views,
    this.viewedBy,
    this.archivedAt,
    this.lastUpdated,
  });

  static String normalizeStatus(String rawStatus) {
    final value = rawStatus.trim().toLowerCase();
    switch (value) {
      case 'ouvert':
      case 'open':
        return 'ouvert';
      case 'ferme':
      case 'ferm\u00e9':
      case 'ferm\u00c3\u00a9':
      case 'ferm\u00c3\u00a3\u00c2\u00a9':
      case 'closed':
        return 'ferme';
      case 'archive':
      case 'archiv\u00e9':
      case 'archiv\u00c3\u00a9':
      case 'archiv\u00c3\u00a3\u00c2\u00a9':
      case 'archived':
        return 'archive';
      case 'brouillon':
      case 'draft':
        return 'brouillon';
      default:
        return value;
    }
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

  static List<Map<String, dynamic>> participantRows(Map<String, dynamic> map) {
    if (map['privateParticipation'] == true) return [];
    final rows = _readFirst(map, ['participants', 'inscrits', 'candidats']);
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

  static bool? _toNullableBool(dynamic value) => value is bool ? value : null;

  static int? _toNullableInt(dynamic value) {
    if (value == null) return null;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value);
    return null;
  }

  int get nbParticipants => participantCount;

  bool get isExpired => dateFin.isBefore(DateTime.now());

  bool get isOpenForRegistration =>
      normalizeStatus(statut) == 'ouvert' && archivedAt == null;

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'titre': titre,
      'description': description,
      'dateDebut': Timestamp.fromDate(dateDebut),
      'dateFin': Timestamp.fromDate(dateFin),
      'organisateur': organisateur.toEmbeddedMap(),
      'participants': participants.map((p) => p.toEmbeddedMap()).toList(),
      'statut': normalizeStatus(statut),
      'lieu': lieu,
      'estPublic': estPublic,
      'createdAt': Timestamp.fromDate(createdAt),
      // Ecrits sans condition, contrairement aux champs optionnels qui suivent.
      // Un `if (... != null)` les ferait disparaitre de la charge utile quand
      // ils sont vides, et `update()` garderait alors l'ancienne valeur : c'est
      // exactement le defaut corrige sur `tags` et `capaciteMax` dans 1b27d07.
      // Ici un decochage doit partir, sans quoi un evenement resterait affiche
      // dans une recherche par poste qu'il ne vise plus.
      'positionCodes': positionCodes.map((p) => p.code).toList(),
      'ageCategories': ageCategories.map((c) => c.code).toList(),
      'clubLevel': clubLevel?.code,
      if (capaciteMax != null) 'capaciteMax': capaciteMax,
      if (tags != null) 'tags': tags,
      if (streamingUrl != null) 'streamingUrl': streamingUrl,
      if (flyerUrl != null) 'flyerUrl': flyerUrl,
      if (views != null) 'views': views,
      if (viewedBy != null) 'viewedBy': viewedBy,
      if (archivedAt != null) 'archivedAt': Timestamp.fromDate(archivedAt!),
      if (lastUpdated != null) 'lastUpdated': Timestamp.fromDate(lastUpdated!),
    };
  }

  factory Event.fromMap(
    Map<String, dynamic> map, {
    String? fallbackId,
  }) {

    final rawOrganisateur =
        _readFirst(map, ['organisateur', 'owner', 'author', 'recruteur']);
    final organisateurMap = rawOrganisateur is Map
        ? Map<String, dynamic>.from(rawOrganisateur)
        : <String, dynamic>{
            'uid': _readFirst(
              map,
              ['organisateurUid', 'ownerUid', 'authorUid', 'recruteurUid'],
            ),
            'nom': _readFirst(
              map,
              ['organisateurNom', 'ownerName', 'authorName', 'recruteurNom'],
            ),
            'email': _readFirst(
              map,
              ['organisateurEmail', 'ownerEmail', 'authorEmail'],
            ),
            'role': _readFirst(
              map,
              [
                'organisateurRole',
                'ownerRole',
                'authorRole',
                'recruteurRole',
                'role',
              ],
            ),
            'photoProfil': _readFirst(
              map,
              [
                'organisateurPhoto',
                'ownerPhoto',
                'authorPhoto',
                'recruteurPhoto',
                'photoProfil',
              ],
            ),
          };

    final rawId = map['id']?.toString().trim() ?? '';
    final resolvedId = rawId.isNotEmpty ? rawId : (fallbackId ?? '');

    return Event(
      privateParticipantCount: map['privateParticipation'] == true
          ? (map['participantCount'] as num?)?.toInt() ?? 0 : null,
      id: resolvedId,
      titre: _readFirst(map, ['titre', 'title', 'nom'])?.toString() ?? '',
      description:
          _readFirst(map, ['description', 'details', 'contenu', 'body'])
                  ?.toString() ??
              '',
      dateDebut: _parseDate(
        _readFirst(map, ['dateDebut', 'startDate', 'date']),
      ),
      dateFin: _parseDate(
        _readFirst(map, ['dateFin', 'endDate', 'expirationDate']),
      ),
      organisateur: AppUser.fromEmbeddedMap(organisateurMap),
      participants: participantRows(map).map(AppUser.fromEmbeddedMap).toList(),
      statut: normalizeStatus(
        _readFirst(map, ['statut', 'status'])?.toString() ?? 'ouvert',
      ),
      lieu: _readFirst(map, ['lieu', 'location', 'localisation'])?.toString() ??
          '',
      estPublic:
          _toNullableBool(
            _readFirst(map, ['estPublic', 'isPublic', 'public']),
          ) ??
              true,
      createdAt: _parseDate(
        _readFirst(map, ['createdAt', 'dateCreation', 'publishedAt']),
      ),
      positionCodes: FootballVocabulary.positions(
        map['positionCodes'],
        max: FootballPosition.maxPerQuery,
      ),
      ageCategories: FootballVocabulary.ageCategories(map['ageCategories']),
      clubLevel: FootballVocabulary.clubLevel(map['clubLevel']),
      capaciteMax: _toNullableInt(
        _readFirst(map, ['capaciteMax', 'capacity', 'maxParticipants']),
      ),
      tags: map['tags'] is List
          ? (map['tags'] as List)
              .map((item) => item.toString().trim())
              .where((item) => item.isNotEmpty)
              .toList()
          : null,
      streamingUrl: map['streamingUrl']?.toString(),
      flyerUrl: map['flyerUrl']?.toString(),
      views: _toNullableInt(map['views']),
      viewedBy: map['viewedBy'] is List
          ? (map['viewedBy'] as List).map((id) => id.toString()).toList()
          : null,
      archivedAt: _parseNullableDate(map['archivedAt']),
      lastUpdated: _parseNullableDate(map['lastUpdated']),
    );
  }

  factory Event.fromDoc(DocumentSnapshot<Map<String, dynamic>> doc) {
    final data = doc.data() ?? <String, dynamic>{};
    return Event.fromMap(data, fallbackId: doc.id);
  }
}
