import 'package:cloud_firestore/cloud_firestore.dart';

import 'football_vocabulary.dart';

/// Les quatre etats d'un rattachement club-joueur.
///
/// Miroir de `LINK_STATUS` dans `functions/src/club_links.ts`. Les quatre
/// valeurs sont celles que le document porte ; `unknown` n'existe que pour un
/// document ecrit par une version plus recente du serveur, auquel cas le
/// client doit se taire plutot que de deviner.
enum ClubLinkStatus {
  /// Le club a declare le joueur, le joueur n'a pas encore repondu.
  declared,

  /// Le joueur a confirme : l'affiliation est active.
  confirmed,

  /// Le joueur conteste : l'etat public est gele, Adfoot tranche.
  contested,

  /// Le rattachement est termine et conserve en historique.
  ended,

  /// Etat inconnu de cette version du client.
  unknown;

  static ClubLinkStatus parse(Object? raw) {
    switch (raw?.toString().trim().toLowerCase()) {
      case 'declared':
        return ClubLinkStatus.declared;
      case 'confirmed':
        return ClubLinkStatus.confirmed;
      case 'contested':
        return ClubLinkStatus.contested;
      case 'ended':
        return ClubLinkStatus.ended;
      default:
        return ClubLinkStatus.unknown;
    }
  }

  /// Si le rattachement attend une reponse du joueur.
  bool get awaitsPlayer =>
      this == ClubLinkStatus.declared || this == ClubLinkStatus.contested;

  /// Si le rattachement est encore en cours.
  bool get isOpen =>
      this == ClubLinkStatus.declared ||
      this == ClubLinkStatus.confirmed ||
      this == ClubLinkStatus.contested;
}

/// Ce qu'un club a declare sur un joueur, tel que le joueur le relit.
///
/// Les faits vivent dans ce document et non dans le profil du joueur jusqu'a
/// sa confirmation : c'est une zone de quarantaine, et rien de ce que le club
/// saisit ne touche la fiche publique avant que l'interesse l'accepte.
///
/// Volontairement restreint aux faits que le serveur accepte dans une
/// declaration (`sanitizeDeclaredFacts`). Le nom du club n'en fait pas partie
/// et se lit sur [clubName] : il est deduit du club declarant, sans quoi un
/// club pourrait rattacher un joueur a un autre club que lui.
class ClubLinkFacts {
  const ClubLinkFacts({
    this.positionCodes = const <FootballPosition>[],
    this.nationalities = const <String>[],
    this.strongFoot,
    this.currentClubLevel,
    this.heightCm,
    this.weightKg,
  });

  final List<FootballPosition> positionCodes;
  final List<String> nationalities;
  final StrongFoot? strongFoot;
  final ClubLevel? currentClubLevel;
  final int? heightCm;
  final int? weightKg;

  static const ClubLinkFacts empty = ClubLinkFacts();

  bool get isEmpty =>
      positionCodes.isEmpty &&
      nationalities.isEmpty &&
      strongFoot == null &&
      currentClubLevel == null &&
      heightCm == null &&
      weightKg == null;

  static List<String> _stringList(Object? raw) {
    if (raw is! List) return const <String>[];
    return raw
        .map((entry) => entry?.toString().trim().toUpperCase() ?? '')
        .where((entry) => entry.isNotEmpty)
        .toList(growable: false);
  }

  static int? _intOrNull(Object? raw) {
    if (raw is int) return raw;
    if (raw is num) return raw.round();
    return int.tryParse(raw?.toString() ?? '');
  }

  factory ClubLinkFacts.fromMap(Object? raw) {
    if (raw is! Map) return empty;
    final map = Map<String, dynamic>.from(raw);
    return ClubLinkFacts(
      positionCodes: FootballVocabulary.positions(map['positionCodes']),
      nationalities: _stringList(map['nationalities']),
      strongFoot: FootballVocabulary.strongFoot(map['strongFoot']),
      currentClubLevel: FootballVocabulary.clubLevel(map['currentClubLevel']),
      heightCm: _intOrNull(map['heightCm']),
      weightKg: _intOrNull(map['weightKg']),
    );
  }

  /// La charge utile d'une correction, dans la forme que le callable attend.
  ///
  /// Seuls les champs renseignes sont envoyes. Le serveur fusionne les
  /// corrections sur la declaration, donc omettre un champ veut dire « je
  /// garde ce que le club a ecrit » et non « efface-le ».
  Map<String, dynamic> toCorrectionPayload() {
    return <String, dynamic>{
      if (positionCodes.isNotEmpty)
        'positionCodes': positionCodes
            .map((position) => position.code)
            .toList(growable: false),
      if (nationalities.isNotEmpty) 'nationalities': nationalities,
      if (strongFoot != null) 'strongFoot': strongFoot!.code,
      if (currentClubLevel != null) 'currentClubLevel': currentClubLevel!.code,
      if (heightCm != null) 'heightCm': heightCm,
      if (weightKg != null) 'weightKg': weightKg,
    };
  }

  ClubLinkFacts copyWith({
    List<FootballPosition>? positionCodes,
    List<String>? nationalities,
    StrongFoot? strongFoot,
    ClubLevel? currentClubLevel,
    int? heightCm,
    int? weightKg,
  }) {
    return ClubLinkFacts(
      positionCodes: positionCodes ?? this.positionCodes,
      nationalities: nationalities ?? this.nationalities,
      strongFoot: strongFoot ?? this.strongFoot,
      currentClubLevel: currentClubLevel ?? this.currentClubLevel,
      heightCm: heightCm ?? this.heightCm,
      weightKg: weightKg ?? this.weightKg,
    );
  }
}

/// Un rattachement club-joueur, tel que le mobile le lit.
///
/// Lecture seule : les regles Firestore refusent toute ecriture cliente sur
/// `player_club_links`, et les transitions passent par les callables de
/// `functions/src/club_links.ts`. Un club qui pourrait ecrire ici pourrait se
/// declarer confirme.
class ClubLink {
  const ClubLink({
    required this.id,
    required this.clubUid,
    required this.playerUid,
    required this.status,
    this.clubName,
    this.declaredFacts = ClubLinkFacts.empty,
    this.confirmedFacts = ClubLinkFacts.empty,
    this.declaredAt,
    this.confirmedAt,
    this.contestedAt,
    this.endedAt,
    this.contestReason,
    this.reviewRequired = false,
  });

  final String id;
  final String clubUid;
  final String playerUid;
  final ClubLinkStatus status;

  /// Nom du club declarant, ecrit par le serveur depuis le compte du club.
  final String? clubName;

  final ClubLinkFacts declaredFacts;
  final ClubLinkFacts confirmedFacts;

  final DateTime? declaredAt;
  final DateTime? confirmedAt;
  final DateTime? contestedAt;
  final DateTime? endedAt;

  final String? contestReason;

  /// Si Adfoot a demande un reexamen de ce rattachement.
  ///
  /// Pose par la cascade de revocation : l'habilitation du club declarant a
  /// ete retiree. L'affiliation n'est pas defaite pour autant, le joueur
  /// l'ayant acceptee.
  final bool reviewRequired;

  static DateTime? _readDate(Object? value) {
    if (value is Timestamp) return value.toDate();
    if (value is DateTime) return value;
    if (value is String) return DateTime.tryParse(value);
    return null;
  }

  factory ClubLink.fromMap(Map<String, dynamic> map, {String? fallbackId}) {
    final rawId = map['id']?.toString().trim() ?? '';
    return ClubLink(
      id: rawId.isNotEmpty ? rawId : (fallbackId ?? ''),
      clubUid: map['clubUid']?.toString() ?? '',
      playerUid: map['playerUid']?.toString() ?? '',
      status: ClubLinkStatus.parse(map['status']),
      clubName: map['clubName']?.toString().trim().isEmpty ?? true
          ? null
          : map['clubName'].toString().trim(),
      declaredFacts: ClubLinkFacts.fromMap(map['declaredFacts']),
      confirmedFacts: ClubLinkFacts.fromMap(map['confirmedFacts']),
      declaredAt: _readDate(map['declaredAt']),
      confirmedAt: _readDate(map['confirmedAt']),
      contestedAt: _readDate(map['contestedAt']),
      endedAt: _readDate(map['endedAt']),
      contestReason: map['contestReason']?.toString(),
      reviewRequired: map['reviewRequired'] == true,
    );
  }
}

/// La provenance d'une fiche : le club qui l'a déclarée, tel que la fiche
/// publique le porte.
///
/// C'est la moitié du garde-fou qui rend la délégation aux clubs tenable. Une
/// déclaration fausse doit être attribuable publiquement, sinon il ne reste que
/// la confirmation du joueur. Écrit par `confirmClubLink` sur le document du
/// joueur, puis recopié dans la projection publique.
///
/// Lecture seule : `clubAffiliation` est absent de la liste blanche
/// `canUpdateOwnProfile`, donc ni le joueur ni le club ne l'écrivent.
class ClubAffiliation {
  const ClubAffiliation({
    required this.clubUid,
    this.clubName,
    this.linkId,
    this.confirmedAt,
    this.provenanceRevoked = false,
    this.provenanceRevokedAt,
  });

  final String clubUid;
  final String? clubName;
  final String? linkId;
  final DateTime? confirmedAt;

  /// Vrai quand l'habilitation du club déclarant a été retirée.
  ///
  /// La fiche garde le nom du club, qui est vrai, et cesse d'être présentée
  /// comme adossée à un club habilité : l'affiliation a été acceptée par le
  /// joueur, et la lui retirer serait le punir d'une paperasse qui n'est pas
  /// la sienne.
  final bool provenanceRevoked;
  final DateTime? provenanceRevokedAt;

  static ClubAffiliation? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    final clubUid = map['clubUid']?.toString().trim() ?? '';
    if (clubUid.isEmpty) return null;
    final clubName = map['clubName']?.toString().trim();
    final linkId = map['linkId']?.toString().trim();
    return ClubAffiliation(
      clubUid: clubUid,
      clubName: (clubName == null || clubName.isEmpty) ? null : clubName,
      linkId: (linkId == null || linkId.isEmpty) ? null : linkId,
      confirmedAt: _readDate(map['confirmedAt']),
      provenanceRevoked: map['provenanceRevoked'] == true,
      provenanceRevokedAt: _readDate(map['provenanceRevokedAt']),
    );
  }

  /// Meme lecture tolerante que [ClubLink], dont la copie privee est
  /// inaccessible depuis cette classe.
  static DateTime? _readDate(Object? value) {
    if (value is Timestamp) return value.toDate();
    if (value is DateTime) return value;
    if (value is String) return DateTime.tryParse(value);
    return null;
  }
}
