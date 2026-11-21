# Troisième passe de cohérence — 19 novembre 2026

La [quatrième passe](audit-coherence-quatrieme-passe-2026-11-19.md) complète ces travaux et présente les résultats les plus récents. Ce rapport conserve les résultats de la troisième passe.

Cette passe complète [l’audit initial](audit-preproduction-2026-11-19.md), [les premières corrections](audit-corrections-2026-11-19.md) et [la deuxième passe](audit-coherence-seconde-passe-2026-11-19.md). Elle porte sur les autorisations effectives de lecture, les courses entre traitements, les critères de certification et les retours visibles du parcours de consentement.

Les changements restent locaux. Aucun déploiement, aucune publication et aucun envoi Git n’ont été effectués. Le candidat reste **1.1.1+60**, après les références publiées communiquées : Android **1.1.0 (58)** et iOS **1.1.0 (59)**.

## Défauts confirmés et corrections

| Domaine | Constat | Correction et contrôle |
| --- | --- | --- |
| Lecture des pièces et des médias protégés | Storage reconnaissait encore comme recruteur vérifié un compte désactivé ou inactif. Les liens serveur de CV/passeport le refusaient déjà. | Les règles Storage contrôlent l’activation du lecteur. Un recruteur actif conserve son accès autorisé ; une désactivation ou une inactivité ferme la lecture des CV, passeports et médias de mineurs. R33. |
| Accès privé à une vidéo et consentement | La lecture privée d’un auteur/sujet vidéo ne contrôlait pas sa désactivation. La branche publique des objets vidéo ne contrôlait pas directement le consentement du joueur. | L’accès privé exige un compte non désactivé. Les octets publics exigent une vidéo prête et le consentement lorsqu’il est requis. L’aperçu privé reste accessible aux parties actives avant consentement. R41. |
| Modération pendant l’optimisation | Une remise en attente décidait de l’état `processing`/`under_review` à partir d’une lecture extérieure à la transaction. Un optimiseur ayant terminé entre-temps pouvait donc laisser une vidéo optimisée remise artificiellement en traitement. | L’état écrit et renvoyé au portail est calculé depuis le document relu dans la transaction. R34. |
| Finalisation et réservation de miniature | Une suppression intervenue pendant les lectures Storage ou la création d’un ticket pouvait être suivie d’un `set` qui recréait la vidéo supprimée. La finalisation pouvait aussi conserver une éligibilité devenue obsolète. | Le document doit encore exister et appartenir au même auteur/sujet au moment de l’écriture. L’éligibilité du joueur, le rôle et le droit du club ainsi que le rattachement sont relus dans la transaction. La miniature actualise un document existant. R35, R40, R43. |
| Rattachement au club | Certains chemins relisaient le droit du club sans revérifier son rôle ou sa désactivation. Une confirmation déclarée par un admin pouvait également viser un compte qui n’était plus un club. | Proposition et confirmation contrôlent le rôle et la désactivation du club à partir de l’état courant. Le privilège de déclaration administrative ne transforme pas un autre rôle en club. R36. |
| Certification d’un joueur | Les deux clients considèrent le profil de base complet avec un nom et `team` ou `clubActuel`. Le serveur exigeait encore l’ancien champ `position`, devenu distinct des faits sportifs avancés. | Le serveur suit les critères actuels des clients. Les deux variantes de profil sont certifiables sans cet ancien champ. Les exigences d’activité et de majorité restent appliquées. R37. |
| Modification administrative concurrente | Une écriture de profil pouvait recréer un compte supprimé entre la première lecture et la transaction, ou certifier un compte désactivé entre-temps. Le contrôle de complétude utilisait aussi l’ancien rôle. | Le compte doit toujours exister. Un changement de rôle pendant l’opération exige une recharge. La certification vérifie l’état Firestore relu et le rôle courant, en plus des informations Auth disponibles. R38. |
| Remplacement d’un justificatif | Remplacer une pièce dont la purge avait déjà été revendiquée réinitialisait le marqueur `purging` et repoussait son échéance, alors que sa destruction pouvait déjà être en cours. | Le remplacement est permis, mais il ne réécrit pas la tâche déjà revendiquée de l’ancien fichier. La nouvelle pièce reste indépendante de cette destruction. R39. |
| Retour utilisateur du consentement | Une vidéo non finalisée présentait des commandes désactivées sans expliquer l’attente. Une dégradation après aperçu pouvait laisser l’acceptation activée. Les erreurs natives de lecture/pause pouvaient sortir d’un callback asynchrone. | Le message FR/EN existant explique l’indisponibilité. L’acceptation exige toujours un média prêt à lire. Les erreurs de lecture/pause passent par l’état d’échec visible. Le test widget du consentement vérifie aussi le message d’attente. |
| Page publique de partage | Un identifiant contenant un encodage URI malformé pouvait lever une exception avant la gestion d’erreur de la page. | Ces adresses renvoient une page d’indisponibilité en HTTP 404. R42. |

Le [contrat partagé](shared-backend-contract.md) décrit maintenant les critères actuels de certification, le provisionnement par un club habilité et les garanties de conservation des pièces. Aucun paramètre ni schéma obligatoire supplémentaire n’a été ajouté aux requêtes des clients installés pendant cette passe.

## Vérifications et preuves

Les scénarios R33–R40 ont d’abord été exécutés avant correction : les **8 écarts ont été reproduits**, tandis que les 32 scénarios existants restaient valides. Le journal correspondant est `artifacts/coherence-pass3-before.log`. Les cas R41–R43 complètent la couverture de la lecture privée/publique, des adresses de partage et de la réservation de miniature.

| Contrôle | Résultat final | Journal local |
| --- | --- | --- |
| Flutter mobile, suite complète | **1 178 tests réussis** | `artifacts/coherence-pass3-mobile-tests.log` |
| Backend Node, suite configurée | **97 tests réussis** | `artifacts/coherence-pass3-functions.log` |
| TypeScript et ESLint backend | Réussis après la dernière correction | Compilation préalable aux suites ; `artifacts/coherence-pass3-lint.log` |
| Firestore, règles et intégrations existantes | **182/182** | `artifacts/coherence-pass3-rules.log` |
| Storage, règles | **65/65** | Même journal |
| Régressions comportementales | **43/43**, soit **11 supplémentaires** | `artifacts/coherence-pass3-regressions-final.log` |
| Analyse Flutter mobile | **0 erreur, 0 warning, 115 informations de dépréciation** | `artifacts/coherence-pass3-mobile-analyze.log`, avec `--no-fatal-infos` |
| Contrat strict admin/mobile | Conforme | `artifacts/coherence-pass3-contract.log` |
| Encodage des sources livrables | **349 fichiers, aucun signalement** | `artifacts/coherence-pass3-encoding.log` |
| Version | Contrôle **1.1.1+60** réussi | `npm run release:version:check` |
| Espaces Git | `git diff --check` réussi dans les deux dépôts | Contrôle local |

Le premier lancement global de cette passe a validé les règles Firestore et Storage et reproduit le dernier cas de réservation de miniature sur le backend compilé précédent. Après sa correction, le backend a été recompilé, les 97 tests Node et ESLint ont été relancés, puis les 43 scénarios ont réussi. Les règles n’ont pas changé entre ces exécutions. Le journal global initial est conservé ; le résultat final des régressions est celui du journal `regressions-final`.

Les sources du portail admin n’ont pas changé pendant cette passe. Ses 293 tests réussis restent ceux de la première passe, sans nouvelle exécution revendiquée ici. Le contrat strict a été relancé avec le dépôt admin voisin et les sources backend finales.

## Limites et étape suivante

Les intégrations utilisent uniquement les émulateurs du projet `demo-adfoot`, avec Auth et l’envoi d’invitations simulés. Les tests de course intercalent volontairement une suppression, une désactivation ou une fin d’optimisation avant l’écriture transactionnelle. Les lectures et les écritures Firestore/Storage concernées utilisent les émulateurs ; aucune donnée de production n’a été modifiée.

Les tests ne remplacent pas une recette sur staging avec les anciens clients Android 58/iOS 59 et le candidat 60. Les courriels, notifications, véritables tickets de dépôt, lectures vidéo natives, transitions réseau et passages en arrière-plan restent à vérifier sur appareils. Aucun binaire Android/iOS de production n’a été construit pendant cette passe.

L’ordre de livraison et les contrôles de migration/index décrits dans les rapports précédents restent applicables. Les corrections de cette passe renforcent les contrôles existants et les transitions ; elles ne constituent pas une certification de l’environnement déployé.
