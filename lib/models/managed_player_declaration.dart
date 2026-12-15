import 'package:cloud_firestore/cloud_firestore.dart';

import 'club_link.dart';

/// Les quatre etats d'une declaration de joueur gere.
///
/// Miroir des valeurs ecrites par `functions/src/managed_players.ts`.
/// `withdrawn` marque une declaration encore en attente d'examen au moment
/// ou la structure retire le joueur de sa gestion (archiveManagedPlayer) :
/// `archived` est alors deja vrai et prime sur l'affichage partout ou ce
/// statut est lu ici, donc ce cas n'a pas besoin de son propre libelle.
/// `unknown` n'existe que pour un document ecrit par une version plus
/// recente du serveur.
enum ManagedPlayerDeclarationStatus {
  pendingReview,
  approved,
  rejected,
  withdrawn,
  unknown;

  static ManagedPlayerDeclarationStatus parse(Object? raw) {
    switch (raw?.toString().trim().toLowerCase()) {
      case 'pending_review':
        return ManagedPlayerDeclarationStatus.pendingReview;
      case 'approved':
        return ManagedPlayerDeclarationStatus.approved;
      case 'rejected':
        return ManagedPlayerDeclarationStatus.rejected;
      case 'withdrawn':
        return ManagedPlayerDeclarationStatus.withdrawn;
      default:
        return ManagedPlayerDeclarationStatus.unknown;
    }
  }
}

/// Ce qu'une structure a declare pour un joueur qu'elle gere, sans compte
/// propre pour lui.
///
/// Lecture seule : les regles Firestore refusent toute ecriture cliente sur
/// `managed_player_declarations`, et les transitions passent par les
/// callables de `functions/src/managed_players.ts`.
///
/// [declaredFacts] reutilise [ClubLinkFacts] : les deux systemes passent par
/// la meme `sanitizeDeclaredFacts` cote serveur, donc la meme forme suffit.
class ManagedPlayerDeclaration {
  const ManagedPlayerDeclaration({
    required this.id,
    required this.managedPlayerUid,
    required this.clubUid,
    required this.status,
    this.managedPlayerNom,
    this.declaredFacts = ClubLinkFacts.empty,
    this.declaredAt,
    this.reviewedAt,
    this.rejectionReason,
    this.archived = false,
    this.mediaAllowed = true,
  });

  final String id;
  final String managedPlayerUid;
  final String clubUid;
  final ManagedPlayerDeclarationStatus status;

  /// Reference seule, saisie a la declaration -- voir le commentaire du
  /// meme nom cote serveur.
  final String? managedPlayerNom;

  final ClubLinkFacts declaredFacts;
  final DateTime? declaredAt;
  final DateTime? reviewedAt;
  final String? rejectionReason;

  /// Si la structure (ou Adfoot) a mis fin a la gestion de ce joueur.
  ///
  /// Mirroir pose par archiveManagedPlayer sur la declaration la plus
  /// recente : la structure ne peut pas relire users/{uid} pour le savoir
  /// autrement, cette collection est tout ce qu'elle peut interroger.
  final bool archived;

  // Older declarations have no media flag. The upload service always
  // rechecks the current consent when reserving and finalizing a video.
  final bool mediaAllowed;

  bool get needsCompletion =>
      declaredFacts.positionCodes.isEmpty ||
      declaredFacts.nationalities.isEmpty;

  static DateTime? _readDate(Object? value) {
    if (value is Timestamp) return value.toDate();
    if (value is DateTime) return value;
    if (value is String) return DateTime.tryParse(value);
    return null;
  }

  factory ManagedPlayerDeclaration.fromMap(
    Map<String, dynamic> map, {
    String? fallbackId,
  }) {
    final rawId = map['id']?.toString().trim() ?? '';
    final nom = map['managedPlayerNom']?.toString().trim();
    return ManagedPlayerDeclaration(
      id: rawId.isNotEmpty ? rawId : (fallbackId ?? ''),
      managedPlayerUid: map['managedPlayerUid']?.toString() ?? '',
      clubUid: map['clubUid']?.toString() ?? '',
      status: ManagedPlayerDeclarationStatus.parse(map['status']),
      managedPlayerNom: (nom == null || nom.isEmpty) ? null : nom,
      declaredFacts: ClubLinkFacts.fromMap(map['declaredFacts']),
      declaredAt: _readDate(map['declaredAt']),
      reviewedAt: _readDate(map['reviewedAt']),
      rejectionReason: map['rejectionReason']?.toString(),
      archived: map['managedPlayerArchived'] == true,
      mediaAllowed: map['mediaAllowed'] != false,
    );
  }
}
