# Cinquième passe de cohérence — 20 novembre 2026

Suite : [sixième passe, création des comptes, suppressions et site public](audit-coherence-sixieme-passe-2026-11-20.md). Les résultats ci-dessous restent ceux de la cinquième passe.

Les corrections de cette passe portent sur les liens de lecture, les traitements vidéo concurrents et la traçabilité de la modération. Elles complètent [la quatrième passe](audit-coherence-quatrieme-passe-2026-11-19.md). Les vérifications locales passent sur le candidat **1.1.1+60** ; aucune modification n’a été déployée, publiée sur les stores ou envoyée vers Git.

Les références publiées communiquées restent Android **1.1.0 (58)** et iOS **1.1.0 (59)**.

## Corrections et comportement obtenu

| Domaine | Écart confirmé | Correction |
| --- | --- | --- |
| Jetons de lecture concurrents | Deux appels pouvaient lire simultanément l’absence de jeton et en écrire deux différents. Le premier lien renvoyé pouvait ainsi être invalidé par le second appel. | La création utilise une écriture conditionnelle sur la génération du fichier et la version de ses métadonnées. Un conflit provoque une relecture, dans une limite de cinq tentatives. |
| Panne de lecture des métadonnées | Une erreur de lecture était interprétée comme une absence de jeton, puis suivie d’une écriture susceptible de remplacer le jeton et des métadonnées existantes. | L’erreur est propagée au chemin de gestion d’échec existant ; aucune écriture de remplacement n’est engagée sur cette lecture échouée. |
| Anciennes références à plusieurs jetons | Un champ contenant plusieurs jetons séparés par des virgules était renvoyé intégralement comme un seul jeton de lien. | Le helper conserve les métadonnées et choisit un jeton individuel non vide. Un jeton unique existant reste réutilisé sans écriture. |
| Ancien événement Storage | Un événement relatif à une ancienne génération pouvait traiter le nouveau fichier arrivé au même emplacement. | La génération courante est comparée à celle de l’événement avant traitement. Le téléchargement vise cette version ; le remplacement du fichier impose une précondition de génération. R54. |
| Deux workers pour une vidéo | La protection des écritures Firestore ne suffisait pas à empêcher deux encodages ou remux simultanés d’écrire les mêmes objets Storage. | Une réservation transactionnelle serveur attribue le traitement à un seul worker. Elle est liée à la soumission et vérifiée à l’écriture. Elle expire après dix minutes et sa libération contrôle son propriétaire. R56 et R58. |
| Suppression pendant l’upload optimisé | Les écritures Firestore refusaient déjà de recréer la vidéo supprimée, mais le fichier de sortie pouvait rester après une suppression intervenue pendant son upload. | Le worker suit les générations des sorties qu’il a créées. Si la soumission disparaît ou est remplacée, il engage leur suppression par génération. R57 vérifie le chemin natif avec une suppression intercalée pendant l’upload. |
| Approbation et audit | L’état approuvé était commité avant l’écriture de la trace administrative. Un échec de cette trace pouvait donc renvoyer une erreur tout en laissant la vidéo publiée. La trace utilisait aussi un ancien contenu lu avant la transaction. | Approbation et trace sont écrites dans la même transaction depuis le document courant. L’échec de la trace annule l’approbation ; une modification concurrente est reflétée dans le titre audité. La notification reste après le commit. R55 et R59. |

Le [contrat partagé](shared-backend-contract.md) décrit ces garanties. Aucun paramètre obligatoire supplémentaire n’a été ajouté aux requêtes du mobile ou du portail admin.

## Vérifications

Avant correction, quatre des cinq nouveaux tests de jetons échouaient. Les deux scénarios d’intégration ajoutés à ce stade reproduisaient le traitement d’un ancien événement et l’approbation conservée malgré un échec d’audit ; les 53 scénarios précédents passaient. Ces preuves restent dans `artifacts/coherence-pass5-token-before.log` et `artifacts/coherence-pass5-before.log`.

| Contrôle | Résultat final | Journal local |
| --- | --- | --- |
| Flutter mobile, suite complète | **1 179 tests réussis** | `artifacts/coherence-pass5-mobile-tests.log` |
| Flutter admin, suite complète réexécutée | **293 tests réussis** | `artifacts/coherence-pass5-admin-tests.log` |
| Backend Node, suite configurée | **104 tests réussis** | `artifacts/coherence-pass5-functions.log` |
| TypeScript et ESLint | Réussis | Compilation préalable aux suites ; `artifacts/coherence-pass5-lint.log` |
| Firestore, règles et intégrations existantes | **182/182** | `artifacts/coherence-pass5-rules.log` |
| Storage, règles | **65/65** | Même journal |
| Régressions comportementales | **59/59**, dont **6 supplémentaires** | `artifacts/coherence-pass5-regressions-final.log` |
| Analyse mobile réexécutée | **0 erreur, 0 warning, 115 informations de dépréciation existantes** | `artifacts/coherence-pass5-mobile-analyze.log`, avec `--no-fatal-infos` |
| Analyse admin réexécutée | **0 erreur, 0 warning, 51 informations de dépréciation existantes** | `artifacts/coherence-pass5-admin-analyze.log`, avec `--no-fatal-infos` |
| Contrat strict admin/mobile | Conforme | `artifacts/coherence-pass5-contract.log` |
| Encodage des sources livrables | **350 fichiers, aucun signalement** | `artifacts/coherence-pass5-encoding.log` |
| Version | Contrôle **1.1.1+60** réussi | `npm run release:version:check` |
| Espaces Git | `git diff --check` réussi dans les deux dépôts | Contrôle local |

Le premier lancement global a validé les suites Firestore et Storage, puis révélé une erreur d’interception dans deux nouveaux tests natifs : le banc de test ciblait la variante CommonJS du SDK alors que le backend charge sa variante ESM. Après correction du banc, les 59 scénarios ont été relancés avec succès. Le résultat final est celui du journal `regressions-final` ; le journal global initial est conservé.

Les scénarios natifs utilisent le véritable binaire FFmpeg avec de courts MP4 synthétiques H.264, et exercent le chemin de remux choisi par la politique existante. Deux événements sont synchronisés avant leur réservation pour tester la concurrence : un seul upload optimisé est observé, avec un jeton correspondant au lien conservé. Un autre scénario supprime réellement le document pendant l’upload de sortie, puis vérifie l’absence du document et du fichier abandonné.

La réservation et son expiration sont testées avec Firestore : un seul propriétaire est accepté, un successeur peut reprendre après expiration, et l’ancien worker ne peut ni écrire à sa place ni supprimer sa réservation. L’expiration autorise une nouvelle invocation ; elle ne crée pas de relance automatique après un arrêt brutal.

Les préconditions de version GCS et les conflits de métadonnées sont exercés par les cinq tests de l’API Storage simulée. L’émulateur Storage installé ne vérifie pas ces préconditions : leur application par Cloud Storage reste à contrôler sur staging. Les transactions, la concurrence des workers et les parcours FFmpeg décrits ci-dessus sont exercés avec les vrais émulateurs Firestore/Storage du projet `demo-adfoot`.

## Validation avant publication

Firebase Auth et l’envoi des invitations restent simulés dans les intégrations. Les essais natifs locaux ne couvrent pas un encodage long en production, un arrêt forcé de l’instance ni la livraison réelle de notifications. La recette doit encore vérifier ces cas sur staging, avec les préconditions Cloud Storage, puis les anciens clients Android 58/iOS 59 et le candidat 60 sur appareils.

Les règles, index, migrations et livraisons coordonnées décrits dans les rapports précédents restent applicables. Les sources admin n’ont pas changé pendant cette passe ; leurs tests et leur analyse ont été réexécutés avec le backend final. Aucun binaire mobile de production n’a été construit pendant cette passe.
