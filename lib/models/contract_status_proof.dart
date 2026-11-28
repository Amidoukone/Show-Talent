import 'package:cloud_firestore/cloud_firestore.dart';

import 'package:adfoot/models/football_vocabulary.dart';

/// Le sort fait a une piece de statut contractuel.
enum ContractProofStatus {
  /// Deposee, en attente d'examen.
  pending('pending'),

  /// Examinee et retenue : le statut est publie sur la fiche.
  approved('approved'),

  /// Examinee et ecartee : rien n'est publie.
  rejected('rejected');

  const ContractProofStatus(this.code);

  final String code;

  static ContractProofStatus? fromCode(Object? raw) {
    final value = raw?.toString().trim().toLowerCase();
    if (value == null || value.isEmpty) return null;
    for (final status in ContractProofStatus.values) {
      if (status.code == value) return status;
    }
    return null;
  }
}

/// La piece qui justifie un statut contractuel public, telle que le mobile la
/// lit.
///
/// Sans club declare ne veut pas dire libre de tout engagement. Un joueur peut
/// ecrire « libre » dans sa fiche sans que personne n'ait rien verifie, et
/// c'est exactement la declaration qu'un club lit avant d'engager des frais.
/// La fiche publique n'affiche donc un statut contractuel que sur piece
/// approuvee, et n'affiche rien sinon : ni « libre », ni « non verifie ». Un
/// champ absent ne ment pas, la ou une etiquette prudente inquiete le
/// recruteur et devalorise le joueur.
///
/// Lecture seule cote client, du meme regime que [Membership] et
/// [ClubEnrollment] : `contractStatusProof` est absent de la liste blanche
/// `canUpdateOwnProfile` dans firestore.rules, et les regles refusent qu'un
/// joueur se l'accorde, y compris en passager d'une edition de profil par
/// ailleurs legitime. Le depot passe par le callable
/// `submitContractStatusProof`, l'examen par `reviewContractStatusProof`.
///
/// Miroir de `readContractStatusProof` dans
/// `functions/src/contract_status_proof.ts`. Les deux doivent lire la meme
/// chose, sinon l'application annonce un statut publie que la fiche n'affiche
/// pas.
class ContractStatusProof {
  const ContractStatusProof({
    this.submitted = false,
    this.status,
    this.fileUrl,
    this.submittedAt,
    this.reviewedAt,
    this.reviewNote,
    this.approvedContractStatus,
    this.approvedContractEndDate,
  });

  /// Si une piece a ete deposee un jour.
  final bool submitted;

  final ContractProofStatus? status;

  /// Reference `gs://` du fichier, jamais un lien de telechargement.
  final String? fileUrl;

  final DateTime? submittedAt;
  final DateTime? reviewedAt;

  /// Motif de l'examen, ecrit par l'administration pour le titulaire.
  final String? reviewNote;

  /// Statut que l'examen a couvert.
  final ContractStatus? approvedContractStatus;

  /// Fin de contrat que l'examen a couverte, quand le statut en attend une.
  final DateTime? approvedContractEndDate;

  static const ContractStatusProof absent = ContractStatusProof();

  /// Si l'examen est favorable.
  bool get approved => status == ContractProofStatus.approved;

  /// Si une piece attend l'examen de l'administration.
  bool get awaitingReview => status == ContractProofStatus.pending;

  /// Si le statut saisi aujourd'hui est celui que l'examen a couvert.
  ///
  /// Meme calcul que `publishedContractStatus` cote serveur, et c'est la
  /// seule chose qui decide de l'affichage public. Sans cette comparaison, un
  /// joueur ferait approuver une lettre de liberation puis ecrirait ce qu'il
  /// veut dans le champ, l'approbation servant de caution a une declaration
  /// que personne n'a lue.
  static bool _sameUtcCalendarDate(DateTime a, DateTime b) {
    final left = a.toUtc();
    final right = b.toUtc();
    return left.year == right.year &&
        left.month == right.month &&
        left.day == right.day;
  }

  bool covers(ContractStatus? current, DateTime? currentEndDate) {
    if (!approved || current == null) return false;
    if (approvedContractStatus != current) return false;
    if (!current.expectsEndDate) return true;
    if (currentEndDate == null || approvedContractEndDate == null) return false;
    return _sameUtcCalendarDate(currentEndDate, approvedContractEndDate!);
  }

  static DateTime? _readDate(Object? value) {
    if (value is Timestamp) return value.toDate();
    if (value is DateTime) return value;
    if (value is String) return DateTime.tryParse(value);
    if (value is int) return DateTime.fromMillisecondsSinceEpoch(value);
    return null;
  }

  factory ContractStatusProof.fromMap(Object? raw) {
    if (raw is! Map) return absent;
    final map = Map<String, dynamic>.from(raw);
    final reference = map['fileUrl']?.toString().trim();
    final note = map['reviewNote']?.toString().trim();
    return ContractStatusProof(
      submitted: true,
      status: ContractProofStatus.fromCode(map['status']),
      fileUrl: (reference == null || reference.isEmpty) ? null : reference,
      submittedAt: _readDate(map['submittedAt']),
      reviewedAt: _readDate(map['reviewedAt']),
      reviewNote: (note == null || note.isEmpty) ? null : note,
      approvedContractStatus: FootballVocabulary.contractStatus(
        map['approvedContractStatus'],
      ),
      approvedContractEndDate: _readDate(map['approvedContractEndDate']),
    );
  }
}
