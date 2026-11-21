# Quatrième passe de cohérence — 19 novembre 2026

La [cinquième passe du 20 novembre](audit-coherence-cinquieme-passe-2026-11-20.md) complète ces travaux, avec des contrôles supplémentaires sur la concurrence et une nouvelle exécution des suites admin. Les résultats ci-dessous restent ceux de la quatrième passe.

Cette passe complète [la troisième passe](audit-coherence-troisieme-passe-2026-11-19.md). Elle vérifie le reprovisionnement de comptes existants, les écritures tardives de l’optimiseur et le parcours de contact médiatisé. Les versions publiées de référence restent Android **1.1.0 (58)** et iOS **1.1.0 (59)** ; le candidat reste **1.1.1+60**.

Toutes les modifications restent locales. Aucun déploiement, aucune publication sur les stores et aucun envoi Git n’ont été effectués.

## Écarts confirmés et corrections

| Domaine | Défaut observé | Correction |
| --- | --- | --- |
| Reprovisionnement et préférences | Le cœur de provisionnement conservait des valeurs issues de lectures hors transaction. Une préférence de confidentialité, des compteurs, une photo ou un téléphone modifiés pendant l’opération pouvaient être remplacés par leur ancienne valeur. | Le profil, le contact privé et le dossier de consentement sont relus dans la transaction. Les champs conservés et les marqueurs d’audience sont calculés depuis cet état courant. R44. |
| Suppression, rôle et activation | Un compte supprimé pouvait être recréé par le reprovisionnement. Un changement de rôle ou une désactivation intervenue après la première lecture pouvait être écrasé. | La transaction refuse ces transitions concurrentes et demande de recharger le compte. Le comportement existant de reprovisionnement d’un compte déjà désactivé au départ reste distinct d’une nouvelle désactivation concurrente. R45. |
| Identité certifiée | Reprovisionner un joueur en modifiant son identité pouvait conserver le badge de l’identité précédente. | Un changement du nom, du téléphone fourni ou de la date de naissance invalide la vérification existante avec sa trace administrative. Une identité inchangée conserve sa vérification. R46. |
| Retrait parental | Un accord retiré pendant l’opération pouvait être rétabli depuis l’ancienne lecture. Le dossier privé de retrait pouvait aussi être remplacé par un simple état « pending ». | Sans nouvel accord explicite, les droits retirés restent retirés et la trace du retrait est préservée. La purge utilise le profil relu. Une date de naissance privée existante reste prise en compte pour la protection d’un profil non joueur reprovisionné. R47 et R52. |
| Événements tardifs de l’optimiseur | Les branches d’erreur, de mesure et de réussite utilisaient des `set` susceptibles de recréer une vidéo supprimée ou de dégrader un état terminé. Un événement signalant l’arrivée du fichier optimisé marquait aussi la vidéo optimisée avant l’écriture de son contrat de lecture. | Toutes les écritures Firestore de l’optimiseur passent par une relecture transactionnelle liée à l’auteur, au sujet et à la date de création de la soumission. Elles refusent les documents absents/remplacés et les états déjà optimisés/publiés. Les sources et l’état optimisé sont écrits ensemble. Les événements du fichier de sortie sont ignorés. R48–R50. |
| Modération et fichiers temporaires | La fin du traitement pouvait remettre en attente une vidéo masquée/retirée. Les noms temporaires étaient partagés par les invocations traitant le même identifiant vidéo. | La décision de masquage/retrait est préservée lors de l’écriture des données techniques. Chaque invocation utilise des noms temporaires distincts. Les suppressions de sources invalides ne sont engagées qu’après une mise à jour acceptée ; elles ciblent la génération de l’événement lorsqu’elle est fournie. R50 couvre la préservation des décisions. |
| Demande de contact d’un mineur | Le bouton de profil appliquait la restriction de conversation directe avant d’identifier le parcours de demande à l’administration. En mode médiatisé, il pouvait donc bloquer une demande que le serveur autorise. | La politique distingue la demande de contact destinée à l’administration et l’ouverture d’une conversation. Un recruteur vérifié conserve le premier parcours ; le mineur ne reçoit aucune conversation directe. Un test Flutter vérifie cette distinction et R51 vérifie l’écriture réelle de la demande sur émulateur. |

Les corrections conservent les formes de requêtes et les paramètres obligatoires des clients distribués. Le [contrat partagé](shared-backend-contract.md) a été complété pour documenter ces garanties.

## Vérifications réalisées

Les **6 scénarios R44–R49 ont été exécutés avant correction** et ont reproduit les écarts, avec les 43 scénarios précédents toujours réussis. Le journal `artifacts/coherence-pass4-before.log` conserve cette reproduction. Les scénarios R50–R53 complètent les contrôles après correction.

| Vérification | Résultat | Journal local |
| --- | --- | --- |
| Flutter mobile, suite complète | **1 179 tests réussis** | `artifacts/coherence-pass4-mobile-tests.log` |
| Backend Node, suite configurée | **99 tests réussis** | `artifacts/coherence-pass4-functions.log` |
| TypeScript et ESLint | Réussis | Compilation préalable aux suites ; `artifacts/coherence-pass4-lint.log` |
| Firestore, règles et intégrations existantes | **182/182** | `artifacts/coherence-pass4-rules.log` |
| Storage, règles | **65/65** | Même journal |
| Régressions comportementales | **53/53**, dont **10 supplémentaires** | Même journal |
| Analyse mobile | **0 erreur, 0 warning, 115 informations de dépréciation existantes** | `artifacts/coherence-pass4-mobile-analyze.log`, avec `--no-fatal-infos` |
| Contrat admin/mobile strict | Conforme | `artifacts/coherence-pass4-contract.log` |
| Encodage des sources livrables | **350 fichiers, aucun signalement** | `artifacts/coherence-pass4-encoding.log` |
| Version | Contrôle **1.1.1+60** réussi | `npm run release:version:check` |
| Espaces Git | `git diff --check` réussi dans les deux dépôts | Contrôle local |

R53 crée un MP4 synthétique de **1 seconde, 160 × 90**, puis exécute le véritable handler d’optimisation avec le binaire FFmpeg local et les émulateurs Firestore/Storage. La politique existante choisit le **remux sans réencodage** pour cette source H.264. Le test vérifie la vidéo optimisée en attente d’examen, ses sources et son contrat de lecture. Il simule ensuite sa publication et vérifie qu’un événement répété conserve l’état publié. Ce test valide ce chemin réel du backend ; il ne mesure ni un encodage long ni les performances en production.

Les deux nouveaux tests Node vérifient le lien à la soumission d’origine et le refus de dégrader un traitement terminé. R50 exerce les écritures transactionnelles de réussite/erreur avec Firestore, y compris sur un document supprimé, remplacé, masqué ou déjà publié.

Les sources admin n’ont pas changé pendant cette passe. Leurs **293 tests réussis** restent les résultats de la première passe ; ils n’ont pas été réexécutés ici. Le contrat strict a été contrôlé à nouveau avec le dépôt admin voisin.

## Limites et suite opérationnelle

Toutes les intégrations utilisent exclusivement le projet local `demo-adfoot`. Firebase Auth et l’envoi des invitations restent simulés. Le nouveau test FFmpeg traite une source synthétique locale ; il n’utilise aucune vidéo utilisateur.

Les tests n’établissent pas une atomicité globale entre Firebase Auth, Firestore et Storage. Ils ne constituent pas non plus une preuve de comportement du service déployé sous plusieurs encodages simultanés. Les écritures Firestore tardives sont protégées ; le cycle complet des fichiers et des événements Storage reste à vérifier sur staging, notamment lors d’une suppression pendant un encodage.

La recette de staging et les essais sur appareils restent nécessaires : Android 58/iOS 59 et candidat 60, vraies invitations, notifications, reprise d’upload, vidéos longues, mises en arrière-plan et erreurs réseau. Les migrations, index et livraisons coordonnées admin/backend restent ceux décrits dans les rapports précédents. Aucun binaire de production n’a été construit pendant cette passe.
