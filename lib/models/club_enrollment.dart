import 'package:cloud_firestore/cloud_firestore.dart';

/// L'habilitation d'un club a declarer ses joueurs, telle que le mobile la lit.
///
/// Deux habilitations vivent sur un compte club, et elles ne se conditionnent
/// jamais l'une l'autre.
///
/// Celle-ci est le droit de declarer des joueurs, et **elle ne s'achete pas** :
/// un club qui enrole quarante joueurs fait le travail de saisie a la place
/// d'Adfoot. [Membership] est l'abonnement professionnel, qui achete autre
/// chose : publier des opportunites, chercher des profils, recevoir des mises
/// en relation. Un club peut donc declarer son effectif gratuitement et pour
/// toujours, et payer le jour ou il veut recruter.
///
/// Lecture seule cote client. `clubEnrollment` est absent de la liste blanche
/// `canUpdateOwnProfile` dans firestore.rules, et les regles refusent qu'un
/// club se l'accorde, y compris en passager d'une edition de profil par
/// ailleurs legitime. Seuls `setClubEnrollmentRight` et
/// `revokeClubEnrollment`, sous le SDK Admin, l'ecrivent.
///
/// Miroir de `readClubEnrollmentRight` dans
/// `functions/src/club_enrollment.ts`, et du modele du meme nom cote portail.
/// Les trois doivent lire la meme chose, sinon l'application propose une
/// action que le serveur refuse.
class ClubEnrollment {
  const ClubEnrollment({
    this.granted = false,
    this.grantedAt,
    this.validUntil,
    this.agreementRef,
  });

  /// Si une habilitation a ete enregistree un jour.
  final bool granted;

  final DateTime? grantedAt;

  /// Terme de l'habilitation.
  ///
  /// Toujours renseigne sur une habilitation accordee : le callable l'exige,
  /// contrairement a l'abonnement qui accepte un droit sans terme.
  final DateTime? validUntil;

  /// Reference de l'accord signe avec ce club.
  ///
  /// Le document lui-meme vit dans `clubAgreements/{clubUid}` sur le stockage,
  /// en lecture administration seule : le club en a son exemplaire, et
  /// l'application n'en parle a personne.
  final String? agreementRef;

  static const ClubEnrollment absent = ClubEnrollment();

  /// Si l'habilitation a depasse son terme.
  ///
  /// Une habilitation sans terme lisible est traitee comme echue, exactement
  /// comme cote serveur : un document a moitie ecrit ne doit pas valoir
  /// autorisation, et proposer d'enroler sur cette base ferait echouer
  /// l'appel sans que le club comprenne pourquoi.
  bool expiredAt(DateTime now) {
    if (!granted) return false;
    final deadline = validUntil;
    if (deadline == null) return true;
    return !deadline.isAfter(now);
  }

  /// Si l'habilitation autorise un enrolement maintenant.
  bool activeAt(DateTime now) => granted && !expiredAt(now);

  static DateTime? _readDate(Object? value) {
    if (value is Timestamp) return value.toDate();
    if (value is DateTime) return value;
    if (value is String) return DateTime.tryParse(value);
    if (value is int) return DateTime.fromMillisecondsSinceEpoch(value);
    return null;
  }

  factory ClubEnrollment.fromMap(Object? raw) {
    if (raw is! Map) return absent;
    final map = Map<String, dynamic>.from(raw);
    final reference = map['agreementRef']?.toString().trim();
    return ClubEnrollment(
      granted: true,
      grantedAt: _readDate(map['grantedAt']),
      validUntil: _readDate(map['validUntil']),
      agreementRef: (reference == null || reference.isEmpty) ? null : reference,
    );
  }
}
