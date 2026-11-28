# Deuxième passe de cohérence — 19 novembre 2026

La [troisième passe](audit-coherence-troisieme-passe-2026-11-19.md) complète ces corrections et consigne les vérifications les plus récentes. Les résultats ci-dessous restent ceux de la deuxième passe.

Cette passe complète [l’audit initial](audit-preproduction-2026-11-19.md) et [le premier lot de corrections](audit-corrections-2026-11-19.md). Elle vérifie les interactions entre les états du compte, le rattachement au club, les vidéos, les justificatifs et les parcours du mobile. Les corrections restent locales : aucun déploiement, aucune publication sur les stores et aucun envoi Git pendant cette passe.

Le candidat reste **1.1.1+60**. Les références publiées communiquées sont Android **1.1.0 (58)** et iOS **1.1.0 (59)**.

## Corrections supplémentaires

| Sujet | Défaut confirmé et comportement corrigé |
| --- | --- |
| Audience des vidéos | Le marqueur public ne dépendait que de l’âge. Le calcul commun à la synchronisation, à la modération et au déclencheur vidéo tient maintenant compte du compte désactivé/inactif, du profil privé et du consentement requis. Les requêtes historiques par joueur respectent aussi les restrictions du sujet. |
| Déclenchement de la synchronisation | Un profil sans projection publiée pouvait changer de confidentialité sans produire de différence dans la projection, donc sans resynchroniser ses vidéos. Les changements de confidentialité et d’activation sont désormais comparés explicitement, même pour un profil non soumis. |
| Désactivation administrative | Le retrait de la projection et des marqueurs vidéo est écrit avec les indicateurs de désactivation dans la même transaction Firestore. La réactivation recalcule l’audience depuis l’état courant. L’opération Firebase Auth reste distincte de cette transaction, comme dans la structure existante. |
| Changement de rôle | La date de naissance est lue dans `users/{uid}/private/contact`, son emplacement réel. Le serveur relit le rôle, refuse un changement lorsqu’un rattachement reste ouvert et invalide une vérification existante si le rôle change. Une demande du rôle déjà présent reste sans effet. |
| Fin du rattachement | Le départ invalide le badge lorsque l’affiliation effectivement retirée appartient au profil vérifié. La suppression d’un club applique aussi cette règle. Une ancienne proposition ou un ancien lien ne retire ni une autre affiliation ni son badge. |
| Justificatifs | Un nouveau verdict ou un remplacement ne raccourcit plus une échéance de conservation déjà acquise. La nouvelle soumission d’un fichier déjà archivé est refusée ; la répétition de la soumission du fichier courant renvoie son statut réel, y compris un refus. L’examen refuse un compte désactivé ou devenu non joueur. Les durées configurées restent celles de la structure existante. |
| Reprise d’upload | L’existence de la session, son propriétaire, son joueur et sa finalisation sont relus dans la transaction de réservation. Une reprise ne peut plus transférer une session à un autre joueur ou écraser un état finalisé. Le droit du club, le rattachement et l’éligibilité du joueur y sont également recontrôlés. |
| Modèle vidéo | La sérialisation conserve `playerUid` : un aller-retour par le modèle ne perd plus le joueur concerné par une vidéo déposée par son club. Le repli historique vers `uid` est conservé. |
| Messagerie et consentement | La politique de conversation tient compte de l’expéditeur support, pour lui permettre de contacter un joueur lorsque la médiation est imposée. Les vidéos finalisées et optimisées sont présentées avant les dépôts en traitement dans la file de consentement ; un premier dépôt non lisible ne bloque plus les autres. |

## Vérifications réalisées

| Vérification | Résultat de cette passe | Preuve locale |
| --- | --- | --- |
| Flutter mobile, suite complète | **1 178 tests réussis** | `artifacts/coherence-pass2-mobile-tests.log` |
| Backend Node, suite configurée | **97 tests réussis** | `artifacts/coherence-pass2-functions.log` |
| TypeScript | Compilation réussie après les dernières corrections | Compilation préalable aux tests backend et aux régressions finales |
| ESLint backend | Réussi | `artifacts/coherence-pass2-lint.log` |
| Firestore, règles et intégrations existantes | **182/182** | `artifacts/coherence-pass2-rules.log` |
| Storage, règles | **65/65** | Même journal |
| Scénarios de régression comportementaux | **32/32**, dont 8 supplémentaires | `artifacts/coherence-pass2-regressions-final.log` |
| Analyse mobile | **0 erreur, 0 warning, 115 informations de dépréciation** | `artifacts/coherence-pass2-mobile-analyze.log`, exécuté avec `--no-fatal-infos` |
| Contrat strict admin/mobile | Conforme | `scripts/check-admin-mobile-contract.ps1 -Strict` avec le dépôt admin voisin |
| Encodage des sources livrables | **349 fichiers, aucun signalement** | `scripts/audit-source-encoding.mjs` sur les racines livrables |
| Version du candidat | **1.1.1+60**, contrôle réussi | `npm run release:version:check` |
| Diff Git | `git diff --check` réussi dans les deux dépôts | Vérification locale |

La suite complète des règles a d’abord réussi avec 31 scénarios. Après les dernières corrections sur le déclenchement et la suppression d’un club, TypeScript, les 97 tests backend et les 32 scénarios comportementaux ont été exécutés à nouveau. Les règles Firestore et Storage n’ont pas changé entre ces deux exécutions.

Les scénarios ajoutés R25–R32 vérifient la confidentialité et la désactivation, la date de naissance privée lors du changement de rôle, les badges à la fin d’une affiliation, la conservation après réexamen, l’impossibilité de changer le sujet d’une session, la finalisation concurrente, le retrait administratif atomique des marqueurs et la suppression d’un club sans altérer une autre affiliation. Les nouveaux tests Flutter couvrent la messagerie support et l’ordre des vidéos à examiner ; une assertion supplémentaire contrôle la sérialisation du sujet vidéo.

Les tests utilisent uniquement le projet local `demo-adfoot`. Ils exécutent les handlers avec Firestore et Storage sur émulateurs. Firebase Auth et l’envoi des invitations sont simulés ; ils ne constituent pas une preuve d’envoi réel de courriels ou de comportement des services déployés. La suite mobile ne construit pas un binaire de production.

Les cinq fichiers du portail admin corrigés lors de la première passe n’ont pas été modifiés ici. Leurs **293 tests réussis** et leur analyse sans erreur ni warning restent les résultats de la première passe, pas une nouvelle exécution de cette passe. Le contrôle du contrat a été relancé avec ces sources admin.

## Points à vérifier avant publication

La prochaine validation opérationnelle reste la recette sur staging et sur appareils décrite dans le premier rapport de corrections. Elle doit couvrir les anciens clients Android 58/iOS 59, le candidat 60, les vrais courriels, les notifications, les transitions réseau et les opérations vidéo natives.

Les index supplémentaires doivent être prêts avant l’utilisation des nouvelles requêtes. Les migrations corrigées doivent être suivies jusqu’à leur achèvement sans erreur. La reprojection `backfillContractStatusVisibility` appelle `syncPublicProfile` sur les comptes et recalcule aussi leurs marqueurs vidéo : vérifier son état `migration_state/public_profiles_contract_status_v1` sur staging et sa complétion avant de considérer l’audience historique entièrement remise en cohérence. Un marqueur déjà terminé ne provoque pas une nouvelle migration automatiquement.

Le portail corrigé et le backend doivent être livrés ensemble pour l’examen des justificatifs, car le serveur exige la référence `expectedFileUrl` de la pièce ouverte. Aucune configuration distante ni donnée de production n’a été modifiée pendant cette passe.
