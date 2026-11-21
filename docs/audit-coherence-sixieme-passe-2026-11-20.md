# Sixième passe de cohérence — 20 novembre 2026

Cette passe complète [la cinquième](audit-coherence-cinquieme-passe-2026-11-20.md) par une vérification des parcours entre mobile, backend, portail admin et site public : déclaration de joueur, invitation, suppression et retours affichés. Des incohérences ont été reproduites puis corrigées. Les vérifications locales décrites ici passent ; elles ne remplacent pas la recette staging et sur appareils.

Références publiées communiquées : Android **1.1.0 (58)** et iOS **1.1.0 (59)**. Candidat local : **1.1.1+60**. Aucun déploiement, envoi Git, commit, modification de données distantes ou publication sur les stores pendant cette passe. Les changements des passes précédentes ont été conservés.

## Erreurs confirmées et corrections

| Parcours | Écart confirmé | Comportement corrigé |
| --- | --- | --- |
| Déclaration par un club | Le profil était créé et l’invitation tentée avant l’écriture séparée du rattachement. Une panne pouvait laisser un joueur sans déclaration, impossible à recréer depuis le club. | Profil et déclaration sont écrits dans la même transaction Firestore ; l’invitation vient après le commit. R61 et R66. |
| Autorisation du club | Un droit retiré après le contrôle initial pouvait encore permettre une déclaration. | La transaction relit le club, son rôle, sa désactivation et son droit avec sa référence d’accord. Une révocation concurrente annule l’opération. R60. |
| Échec du provisionnement | Une identité Auth créée avant l’échec de la transaction pouvait rester orpheline et bloquer une nouvelle tentative. | Le chemin d’échec tente la suppression de cette nouvelle identité seulement si aucun profil n’existe ; une panne Auth est mise en attente. Une identité préexistante n’est pas supprimée par ce nettoyage. R60–R61. |
| Lien d’activation indisponible | Une panne de génération du lien après le commit renvoyait une erreur, alors que le club ne pouvait plus recréer ce joueur. | Le résultat conserve la création réussie et signale explicitement l’invitation non envoyée ; le message demande de contacter Adfoot pour son renvoi administratif. R68. |
| Suppression administrative | Après la purge, une panne Auth pouvait laisser l’identité sans demande de relance durable. | Le chemin partagé avec la suppression personnelle enregistre la demande avant l’appel Auth, puis laisse la relance horaire existante finaliser l’opération. Une identité déjà absente compte comme supprimée. R62 et R67. |
| Suppression et recréation concurrentes | Une relance ancienne pouvait supprimer l’Auth d’un profil restauré ; un provisionnement engagé avant la suppression pouvait recréer le profil ensuite. | La relance vérifie le profil et annule une ancienne demande si celui-ci existe. Le provisionnement vérifie la trace de suppression dans sa transaction. Une trace terminée conserve une barrière par UID et sort de la requête de relance. R63–R65. |
| Retour du portail admin | Le service jetait la réponse de suppression et l’écran affichait un succès générique même si Auth restait en attente. | Le service conserve l’enveloppe `AdminActionResponse`. L’écran affiche le message serveur et un retour informatif pour `authDeleted: false`. Deux tests admin supplémentaires. |
| Page d’activation | Deux soumissions pouvaient lancer deux réinitialisations simultanées ; les champs de mot de passe restaient remplis après réussite. | Soumission bloquée pendant la requête et après réussite ; champs effacés après succès. Deux tests comportementaux supplémentaires, initialement en échec. |
| Site FR/EN | Les textes omettaient la déclaration par club habilité, promettaient un contact direct trop général et une gratuité sans nuance ; le bouton e-mail suggérait un envoi immédiat. | Textes alignés sur les parcours et les CGU existants : ouverture par Adfoot ou déclaration autorisée, mise en relation, médiation pour les mineurs, distinction des joueurs pris en charge et des prestations payantes. Le bouton indique qu’il prépare une demande par e-mail. |

Les explications de la page d’activation parlent désormais de création du mot de passe et de validation de l’adresse, et une erreur de lien propose de contacter Adfoot. Elles n’exposent plus les détails techniques de configuration Firebase.

Le [contrat partagé](shared-backend-contract.md) décrit les réponses et les nouvelles garanties serveur. Aucun nouveau paramètre obligatoire n’est imposé au mobile ou au portail. Le mobile gérait déjà la déconnexion et le message de suppression en attente ; son code n’a pas nécessité de modification supplémentaire pendant cette passe.

## Vérifications exécutées

Les cinq premières régressions de cette passe, R60 à R64, échouaient avant correction ; les 59 scénarios antérieurs passaient. Les deux nouveaux tests de page d’activation échouaient aussi avant correction. Preuves : `artifacts/coherence-pass6-before.log` et `artifacts/coherence-pass6-web-before.log`.

| Contrôle | Résultat | Journal local |
| --- | --- | --- |
| Mobile, suite Flutter complète | **1 179 tests réussis** | `artifacts/coherence-pass6-mobile-tests.log` |
| Admin, suite Flutter complète | **295 tests réussis**, dont deux nouveaux | `artifacts/coherence-pass6-admin-tests.log` |
| Backend et page d’activation, suite Node | **106 tests réussis**, dont deux nouveaux | `artifacts/coherence-pass6-functions.log` |
| Compilation TypeScript et ESLint | Réussies après la dernière correction | Compilation préalable aux régressions ; `artifacts/coherence-pass6-lint.log` |
| Règles et intégrations Firestore | **182/182** | `artifacts/coherence-pass6-rules.log` |
| Règles Storage | **65/65** | Même journal |
| Régressions comportementales | **68/68**, dont neuf nouvelles | `artifacts/coherence-pass6-regressions-final.log` |
| Analyse Flutter mobile | **0 erreur, 0 warning, 115 informations existantes** | `artifacts/coherence-pass6-mobile-analyze.log`, option `--no-fatal-infos` |
| Analyse Flutter admin | **0 erreur, 0 warning, 51 informations existantes** | `artifacts/coherence-pass6-admin-analyze.log`, option `--no-fatal-infos` |
| Contrat admin/mobile strict | Conforme | `artifacts/coherence-pass6-contract.log` |
| Encodage des sources livrables | **351 fichiers, aucun signalement** | `artifacts/coherence-pass6-encoding.log` |
| Configurations locales staging/production | Validation stricte réussie, `-SkipLocal` | `artifacts/coherence-pass6-release-config.log` |
| Version candidate et intégrité des images du site | Contrôles réussis | `release:version:check`, `site:images:check` |
| Recherche de secrets dans les fichiers suivis | Aucun signalement | `artifacts/coherence-pass6-tracked-secrets.log` |
| Espaces Git | `git diff --check` réussi dans les deux dépôts | Contrôle local |

Les suites Firestore et Storage ont été exécutées avec les 65 régressions alors présentes. Les trois derniers scénarios et le traitement de panne d’activation ont ensuite été validés en relançant la compilation et les **68 régressions**, ainsi que les **106 tests Node** et ESLint. Les sources Dart n’ont plus changé depuis leurs suites complètes.

Les intégrations tournent sur **demo-adfoot** avec les véritables émulateurs Firestore/Storage. Auth et l’envoi des invitations sont simulés, y compris leurs pannes. Les messages d’erreur injectés volontairement sont attendus dans ces journaux ; chaque scénario vérifie le résultat métier, les documents conservés et les opérations refusées. R67 contrôle aussi l’exigence de connexion récente avant la suppression personnelle.

Le site a été ouvert dans Chrome avec serveur local, en français et en anglais, aux dimensions **1280 × 900** et **390 × 844**. Les quatre contrôles ne détectent ni exception JavaScript ni débordement horizontal ; les textes et la langue du document sont vérifiés. Les captures de la section Protection en français sur mobile et en anglais sur ordinateur ont aussi été inspectées visuellement. Résultats : `artifacts/coherence-pass6-site-browser.json` et `artifacts/site-pass6-*.png`. Ces contrôles ne constituent pas une recette exhaustive de toutes les interactions du site.

## Fichiers et limites de la validation

Les modifications principales concernent `functions/src/account_auth_deletion.ts`, `managed_accounts.ts`, `club_links.ts`, les actions de suppression, la relance dans `cleanup.ts`, `site_pub/auth-action.js`, `site_pub/index.html` et leurs tests. Dans le dépôt admin voisin, cette passe modifie `lib/services/managed_account_service.dart`, `lib/dashboard/user_management_widget.dart` et les deux fichiers de test correspondants. Les autres modifications déjà présentes appartiennent aux passes précédentes.

La trace de suppression terminée contient une référence technique par UID et des métadonnées de traitement, sans coordonnées ni mot de passe. Elle reste conservée pour interdire une recréation tardive avec cet UID. La protection ne transforme pas Auth et Firestore en une transaction distribuée. La relance reste dépendante du scheduler et de la disponibilité des services.

Avant production, il reste à exécuter une recette staging avec une véritable invitation, une activation et une suppression Auth, dont un échec temporaire et sa relance ; vérifier les notifications et les préconditions Cloud Storage décrites dans la cinquième passe ; puis tester les clients Android 58, iOS 59 et le candidat 60 sur appareils. La parité avec la configuration effectivement déployée n’a pas été contrôlée pendant cette passe. Aucun binaire de production n’a été construit ici.

Les règles, index et migrations des passes précédentes restent à livrer selon leur ordre coordonné. Les résultats locaux ne suffisent donc pas à autoriser, à eux seuls, une publication immédiate.
