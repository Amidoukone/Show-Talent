# AdFoot 1.2.0 — dossier de recette

**Build de recette du 13 décembre 2026** — Android staging `1.2.0+69`.
La recette sur téléphone du build 69 a été confirmée le 13 décembre.
Les services ont ensuite été déployés en production. Voir le
[bilan de mise en service](production-adfoot-1.2.0-69.md) pour le périmètre
effectif et les étapes mobiles restantes.

| Contrôle | Valeur attendue |
| --- | --- |
| APK | `build/app/outputs/flutter-apk/adfoot-staging-1.2.0-69-profile.apk` |
| SHA-256 profile | `CC8B2BBED8655F7F227E76FBCBD42E04636865F1F572F02D397B70CAE3F83008` |
| SHA-256 debug | `1FB584C9D75786EC1DB2D66F9F99CD25B314501BECBD054FD8CECFCF4059D300` |
| Identifiant Android | `org.adfoot.app.staging` |
| Projet Firebase | `adfoot-staging` |
| Portail de recette | [Administration de staging](https://adfoot-admin-staging.web.app) |

Installer le build 69 par-dessus le 68 sur un premier appareil pour vérifier
la conservation de la session. Tester aussi une installation neuve sur un
second appareil. Utiliser le mode profile pour les essais de performance.
Conserver l’APK du 68 pour les comparaisons. Son SHA-256 est
`01586DC11FE6F6F49E38592F3C9BCCFB65B1D6F321203279F8A950E79D1B2C69`.

### Périmètre transversal du build 69

Le document ADFOOT 2.0, sections 11 et 12, décrit l’architecture cible et les
contrôles de qualité. Pour la version actuelle, le [contrat partagé](../shared-backend-contract.md)
définit les droits et les états réellement pris en charge. La recette suit
le même dossier sur le mobile, le portail et les services Firebase.

| Parcours | Observation attendue après actualisation |
| --- | --- |
| Club et administration | Une seule déclaration après reprise réseau. Le dossier corrigé remplace la demande précédente. Une décision ouverte avant correction est refusée. |
| Joueur, recruteur et favoris | Pas de fiche avant validation. Après retrait, aucune fiche consultable ni vidéo publique. L’historique reste disponible pour l’administration. |
| Mineur et médias | Le retrait de l’accord parental prime sur les corrections et sur une session de dépôt déjà ouverte. Contrôler les anciennes vidéos, le droit de dépôt et la fiche séparément. |
| Comptes et suivi | Les créations administratives et par club ne réintroduisent aucun tableau de suivi obsolète. Vérifier les relations et les compteurs avant et après modification. |
| Utilisateurs déjà équipés | Maintenir le mode de participation compatible avec les anciennes versions. Vérifier offres, événements, messages, notifications, partage, liens et récupération de compte. |

Les mises à jour des API Flutter et des dépendances sont reportées après
publication. Référence de l’analyse du build 69, 124 dépréciations mobiles
et 60 sur le portail. Comparer la nature des diagnostics à chaque passe.

### Contrôles automatiques et en ligne du 13 décembre, build 69

| Vérification | Résultat |
| --- | --- |
| Mobile et portail | 1 282 tests mobiles et 388 tests du portail réussis. Contrat strict conforme. |
| APK | Les deux versions sont signées. Le certificat profile correspond au 68 et aux liens Android du staging. Le code du 69 est présent dans les trois architectures profile et le noyau Dart debug. |
| Fonctions et accès | 130 tests unitaires des fonctions, 262 scénarios Firestore, 80 Storage et 105 régressions d’intégration réussis. La suite des règles de transition passe également. |
| Données | Sauvegarde ciblée avant écriture sur le staging. Sept profils nettoyés et un marqueur retiré. Après les essais, 14 comptes, quatre documents de suivi, deux joueurs gérés et cinq déclarations, comme avant intervention. Aucun résidu détecté par les deux contrôles. |
| Firebase staging | Huit fonctions mises à jour, 93 actives dans `europe-west1`. Règles conformes, 63 index prêts et deux politiques d’expiration actives. |
| Essai client en ligne | Club temporaire avec une seule place. Refus du dossier incomplet, reprise de la création, correction répétée, lecture des deux versions et double retrait validés. Données temporaires supprimées. |
| Hébergement | 35 comparaisons de fichiers réussies sur les domaines publics et le portail. Liens de compte accessibles. Liens invalides et brouillon juridique refusés. |
| Authentification | Contrôles Android et iOS réussis. L’ancienne clé du SDK web dans les outils de recette a été synchronisée avec Firebase. Une divergence entre configurations locales pour la même application web fait désormais échouer le contrôle. |
| Production pendant la recette | Simulation uniquement. Cinq profils avec des tableaux de suivi vides. Le nettoyage ultérieur figure dans le bilan de mise en service. |

Pour reproduire la vérification en ligne, utiliser une clé de service locale
du projet de staging, en dehors de Git. Le test crée son propre club de
recette et supprime les données qu’il a créées. Le contrôle final doit
retrouver les mêmes effectifs qu’avant le test.

```powershell
node --test test/rules/profile-residue.test.mjs
node scripts/repair-profile-residue.mjs adfoot-staging $cleStaging
node scripts/smoke-managed-players-staging.mjs $cleStaging
node scripts/check-managed-player-consistency.mjs adfoot-staging $cleStaging
node scripts/check-legacy-profile-residue.mjs --project adfoot-staging --service-account $cleStaging --require-clean
node scripts/check-production-hosting.mjs staging
```

En cas d’incident, arrêter la diffusion du candidat. Conserver les
identifiants de version et les preuves expurgées. Revenir à une version
compatible du portail et des fonctions avant de reprendre les essais.
Ne pas restaurer une projection archivée dans les recherches. La sauvegarde
des champs historiques reste locale dans `artifacts/repair-69/`.

### Recette complémentaire après le test du build 68

La première recette sur téléphone portait sur le build 68. Les contrôles
ci-dessous doivent être rejoués sur le 69, même après réussite des tests
automatisés. Conserver les empreintes des deux versions séparément.

- [ ] Couper le réseau après l’envoi d’une déclaration, puis réessayer dans le même formulaire. Vérifier qu’une seule fiche et une seule place sont utilisées. Modifier la date après un envoi déjà traité doit signaler le conflit.
- [ ] Interrompre le chargement de l’effectif. Vérifier que « Réessayer » recharge la liste et que le club ne voit pas une liste vide pendant l’erreur.
- [ ] Sur une fiche de mineur approuvée, ouvrir une correction dans le portail, puis retirer l’accord parental depuis une autre session. L’ancien dialogue ne doit pouvoir ni republier la fiche ni réactiver le dépôt vidéo. Après un nouvel accord enregistré dans la fiche, vérifier séparément l’autorisation vidéo.
- [ ] Suspendre un joueur et tenter de valider une correction déjà ouverte. Vérifier que la suspension reste en vigueur.
- [ ] Répéter un retrait sur une ancienne fiche archivée. La projection résiduelle doit disparaître sans modification de la date ni de l’auteur du premier retrait.
- [ ] Vérifier les comptes créés par le club et l’administration. Les tableaux historiques de suivi doivent rester absents. Les relations existantes et leurs compteurs doivent être conservés.

Le contrôle en lecture seule `node scripts/check-managed-player-consistency.mjs <projet> <chemin-du-compte-de-service>` compare les déclarations, les fiches et la visibilité des vidéos. Il ne journalise que des compteurs. Le contrôle des anciens champs de suivi reste séparé dans `legacy:residue:gate:production`.

### Vérifications du 13 décembre sur le staging avant les corrections locales

- [x] Firebase confirme 93 fonctions actives dans `europe-west1`. Les règles Firestore et Storage correspondent aux sources locales. Les 63 index déclarés sont prêts.
- [x] Les empreintes des fichiers servis par le portail correspondent au build web local. Les routes de récupération et de vérification du compte répondent. Les liens invalides pour les vidéos, CV et passeports renvoient une erreur 404.
- [x] Android confirme la version `1.2.0`, le code `68`, le paquet staging et le certificat du build 67. Le certificat figure dans les associations de liens publiées.
- [ ] Sur appareil, commencer par un dossier incomplet du build 67. Compléter la fiche, vérifier l’examen dans le portail, retrouver le joueur depuis un compte autorisé, envoyer une vidéo et retirer le joueur. Vérifier le résultat après relance des deux applications.

## 1. Référence et compatibilité

Le travail part du commit `e5c2fa5` avec des modifications locales déjà présentes. La référence locale du 30 novembre indique `1.1.1+62` sur les deux stores. Avant tout envoi aux stores, comparer la version candidate à tous les builds déjà déposés, y compris les pistes internes, brouillons et TestFlight. Figer le commit testé et son empreinte avant diffusion.

| Surface modifiée | Point à vérifier lors de la mise à jour |
| --- | --- |
| Offres, événements et portail | Les anciens clients dépendent des tableaux publics. Maintenir `config/opportunity_privacy.enabled` absent ou faux tant que ces clients doivent encore inscrire des joueurs. |
| Authentification, site et comptes | Vérifier les liens déjà envoyés, le maintien de la session et la reprise des suppressions en attente. |
| Notifications | Vérifier le passage du jeton historique aux installations multiples et le changement de compte sur un appareil partagé. |
| Vidéos, consentement et documents | Tester les anciens médias et les nouveaux envois, la révocation des anciens liens et les accès après suspension. |
| Fonctions, règles et hébergement | Comparer les versions effectivement déployées à celles du dépôt avant de basculer un client. |

## 2 à 6. Parcours de contrôle

Utiliser des identités fictives en recette. Pour chaque essai, conserver la version, le modèle et le système de l’appareil, le réseau, le résultat et une preuve expurgée. Éviter les coordonnées, documents personnels, jetons et URL signées dans les tickets.

| Lot | Essai sur Android et iOS | Critère de réussite |
| --- | --- | --- |
| 2. Erreurs | Refuser les notifications, réactiver la permission, couper le réseau pendant l’enregistrement puis rétablir la connexion | Aucun succès prématuré, connexion utilisable, tentative suivante confirmée côté serveur |
| 3. Confidentialité | Avec un compte tiers, vérifier profil privé, CV, justificatifs et contacts. Retirer le consentement d’un profil mineur fictif et suspendre un opérateur déjà connecté | Aucune donnée réservée accessible. Vérifier les anciens liens et les sessions ouvertes |
| 3. Suppression | Supprimer un compte inscrit à une offre et propriétaire d’un événement | Les données du compte disparaissent, les autres inscriptions subsistent. Si la suppression reste en cours, le message l’indique |
| 4. Fonctionnel | Créer et vérifier les comptes joueur, agent, club et recruteur. Tester affiliation, recherche, messagerie, blocage, candidature, retrait, sélection et modération | Vérifier chaque résultat depuis le compte destinataire et le portail après relance |
| 4. Compatibilité | Installer la mise à jour sur une ancienne version du **même identifiant et de la même signature**. Tester le lancement depuis un lien et la récupération du mot de passe | Session et données conservées. L’APK staging ne remplace pas l’application des stores |
| 5. Réseau | Sur appareil peu puissant, lire 20 vidéos, passer en arrière-plan, interrompre puis reprendre un envoi, annuler pendant une sauvegarde | Aucun son résiduel, publication unique, aucune reprise après annulation. Comparer mémoire, données et délai de première image à la version précédente |
| 6. Suivi | Contrôler la remontée d’un incident non fatal de recette, d’une erreur d’envoi et d’une notification sur deux appareils | Retrouver le build et la cause sans contenu privé. Confirmer la livraison APNs et FCM et l’absence de notification du compte précédent |

Surveiller notamment `notifications/token_save`, `notifications/token_detach`, `notifications/token_delete`, `account/cleanup_session`, `upload/persist_session`, `video/autoplay` et `video/streaming_config`. Les avertissements sont échantillonnés. Mesurer les taux de succès avec le nombre total de tentatives, en distinguant refus volontaires et erreurs techniques.

## 7. Pilote et décision

1. Identifier un responsable technique et un référent par club. Vérifier les accords, les accès et la restauration d’une sauvegarde isolée avant toute utilisation de données réelles.
2. Après recette interne, inviter une première équipe sur les pistes de test. Le filtrage des fonctionnalités privées doit être vérifié côté serveur. Le réglage vidéo de diffusion progressive ne donne aucun droit d’accès.
3. Chaque jour, examiner les incidents, les inscriptions échouées et les retours des clubs. Ne pas élargir tant qu’un incident critique ou majeur reste ouvert. Un seul cas de divulgation, de perte de données ou de contournement d’autorisation impose l’arrêt du parcours concerné.
4. En cas de problème, suspendre les nouvelles invitations et la diffusion, conserver les preuves expurgées et corriger avec un numéro supérieur. Une pause de la migration ne restaure pas les tableaux déjà convertis. Conserver les fonctions et règles compatibles avec les deux formats. Voir le [plan de migration](../audit-transversal-2026-12-10.md).

## 8. Reproduction des builds internes

Depuis la racine avec Flutter et le SDK Android configurés, exécuter ces étapes en arrêtant au premier échec.

```powershell
npm.cmd run release:version:check
npm.cmd run mobile:config:check:staging
npm.cmd run mobile:auth:preflight:staging
npm.cmd run contract:admin-mobile:check
flutter analyze --no-fatal-infos
flutter test
npm.cmd run rules:test:all
flutter build apk --debug --flavor staging --dart-define-from-file=config/mobile/staging.json
flutter build apk --profile --flavor staging --dart-define-from-file=config/mobile/staging.json
powershell -ExecutionPolicy Bypass -File scripts/verify-staging-apks.ps1 -PreviousProfileApk build/app/outputs/flutter-apk/adfoot-staging-1.2.0-68-profile.apk
```

Utiliser le mode profile pour les mesures sur appareil physique. Ces APK sont réservés à l’équipe technique. Sur macOS, commencer par le workflow Codemagic `ios-simulator-preview`. Vérifier ensuite le verrou CocoaPods, les droits APNs, la signature et les liens associés. Les workflows signés actuels envoient le build à TestFlight. Prévoir leur exécution lors de la diffusion autorisée.

### Résultats locaux du 12 décembre

Les 1 265 tests Flutter passent. L’analyse signale 124 dépréciations sans erreur ni avertissement. Les contrôles du contrat mobile et portail et de préparation Android avec Play Integrity passent. Le contrôle iOS signale l’absence de `Podfile.lock`. Les 129 tests Node et les scénarios Firebase sur émulateurs ont été validés pendant la passe backend. Les résultats ne couvrent pas les services déployés.

Les deux APK de recette portent l’identifiant `org.adfoot.app.staging` et la version `1.2.0+65`. Les signatures sont valides. Ces empreintes SHA-256 concernent les fichiers produits pendant cette passe.

| Mode | Empreinte |
| --- | --- |
| debug | `1DD0C94DB7FEB2B634DE2411CE2AB3148C971E184C464D49B3D54AD3F5231E93` |
| profile | `34A63B612ABA7DE6B5957D83997484202403C2BA2D7E979294712A9CA0B64E38` |

Les tests matériels, les mesures de performances, la restauration et la vérification de la télémétrie restent ouverts. Aucun IPA n’a été produit. Planifier la migration Flutter et celle du plugin Gradle Kotlin avant une prochaine montée de version du SDK.

### Contre-visite des équipes pilotes du 13 décembre 2026

Le build 67 sert de référence pour reproduire les anomalies initiales. Son SHA-256 est `0B4D75549CA560C65035FDAD2394D0DF9A60FC04B0128FFA784358779067E40D`.

- [ ] Confirmer que `adb shell dumpsys package org.adfoot.app.staging | Select-String 'versionCode='` affiche `versionCode=69` après mise à jour.
- [ ] Tester le premier contact et un compte avec une ancienne conversation directe. Depuis un profil, une offre, une candidature et les deux listes de participants, vérifier que seul le fil Adfoot Support s’ouvre sans formulaire guidé. Modifier le brouillon puis quitter sans envoyer. Vérifier qu’aucun message ne part.
- [ ] Vérifier que les anciennes conversations entre utilisateurs restent en lecture seule et que le support peut répondre.

- [ ] Enregistrer un téléphone depuis le mobile. Vérifier sa présence dans le portail admin et son absence depuis un second compte ordinaire.
- [ ] Faire corriger une déclaration en attente par le club. Dans « Joueurs gérés », vérifier la nouvelle déclaration et refuser toute tentative de validation de l’ancienne. Contrôler séparément la certification.
- [ ] Vérifier le nom et le poste après confirmation du rattachement. Vérifier la confidentialité depuis un autre club et le statut en attente avant publication.
- [ ] Ouvrir la messagerie depuis un profil, une offre et un événement. Vérifier le destinataire Adfoot Support avant envoi.
- [ ] Annuler un partage, copier le lien, puis confirmer un seul partage. Vérifier une seule incrémentation. Ouvrir le lien reçu sur Android et iOS avec et sans application installée.
- [ ] Sur réseau limité, interrompre et reprendre un envoi vidéo. Mesurer le délai de première image, les interruptions et les échecs de lecture lors du défilement.
- [ ] Après correction des identifiants SMTP de staging, vérifier la réception et l’utilisation unique d’une invitation de test.

### Contrôles supplémentaires après le build 67

Utiliser une version qui intègre les corrections du 13 décembre, avec les
fonctions, les règles et le portail correspondants sur le même environnement.
Conserver le build 67 comme point de comparaison.

- [ ] Compléter une ancienne fiche sans nationalité. Vérifier le motif proposé
  côté portail, la correction côté club et la conservation de l’identifiant.
- [ ] Vérifier qu’une fiche retirée disparaît du mobile et de la liste de gestion
  du portail. Recharger les écrans et vérifier la recherche depuis un autre compte.
- [ ] Modifier le niveau d’un joueur certifié. Après approbation, vérifier la
  disparition du badge, la recherche et un dépôt vidéo complet sur téléphone.
- [ ] Interrompre une vidéo en cours de reprise. Changer de compte sur le même
  appareil et vérifier que le transfert précédent ne reprend pas.
- [ ] Contrôler la suppression interrompue avec un compte fictif. Vérifier les
  restrictions pendant le nettoyage puis la reprise de la suppression.
- [ ] Tester une inscription et une sélection. Vérifier qu’un organisateur peut
  retirer un joueur désactivé et que le compteur est à jour.

### Notes de mise à jour proposées

Cette version améliore le suivi des candidatures et des inscriptions aux événements. Elle renforce la confidentialité des données et la gestion des notifications sur plusieurs appareils. La reprise des envois vidéo est plus fiable en cas d’interruption.
