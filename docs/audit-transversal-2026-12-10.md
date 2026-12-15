# Audit technique transversal Adfoot du 10 décembre 2026

Les constats ci-dessous décrivent la situation du 10 décembre. Le [suivi des corrections](#suivi-des-corrections-du-11-décembre-2026) présente les changements locaux, leur vérification et les conditions de mise en service.

## Décisions prioritaires

Traiter d’abord l’effacement réel des données et la révocation des accès aux médias. Deux parcours peuvent annoncer une suppression alors que des informations restent disponibles. Corriger aussi la liaison des pages de mot de passe au projet Firebase attendu. Ces trois corrections peuvent être livrées côté serveur ou Hosting indépendamment d’une nouvelle version des stores, sous réserve de préserver le contrat des applications installées. La migration des candidatures demandera, elle, de coordonner les lecteurs et les écrivains des deux dépôts.

L’analyse porte sur le dépôt mobile, site et backend `e5c2fa5` (version déclarée `1.1.3+64`), ainsi que sur le dépôt Flutter du portail `57bb7a6`. La gravité exprime l’impact produit et la priorité de correction. La fréquence en production est précisée uniquement lorsqu’une mesure est disponible. Les chemins commençant par `portail/` désignent le dépôt voisin `Show_talent_web`.

## Confidentialité, sécurité et intégrité

### 1. Élevée — les candidatures survivent à la suppression du joueur

La candidature enregistre une copie du joueur dans l’offre du recruteur. L’inscription fait de même dans l’événement de l’organisateur. Ces copies comprennent notamment l’UID, le nom, le rôle et la référence de photo. La suppression, depuis le mobile comme depuis le portail, passe par la même cascade. Celle-ci recherche les offres et événements dont le compte est **auteur**. Elle ne retire pas ses entrées dans les documents détenus par d’autres comptes. Une offre encore consultable peut donc continuer à présenter un joueur supprimé. La page publique d’effacement inclut expressément les candidatures dans les données retirées.

**Correction et réception.** Identifier les relations par joueur, rendre leur effacement reprenable, traiter les copies historiques et contrôler la fin de purge avant d’annoncer la fin du traitement. Vérifier le cas d’un adulte qui candidate chez un tiers et participe à son événement, pour les deux points d’entrée de suppression. L’offre et l’événement doivent subsister, tandis que les copies identifiantes et les références de consultation destinées à être effacées doivent disparaître.

Sources — [cascade](../functions/src/admin_account_actions.ts), [suppression mobile](../functions/src/account_deletion_actions.ts), [candidatures](../lib/services/offers/offer_repository.dart), [participants](../lib/services/events/event_repository.dart), [champs copiés](../lib/models/user.dart), [engagement publié](https://adfoot.org/legal/account-deletion.html).

### 2. Élevée — le retrait de visibilité et la suppression des fichiers ne sont pas équivalents dans le produit

Le lecteur et la page de partage reçoivent des URL de médias portant un jeton de téléchargement réutilisable. La page de partage contrôle l’état du sujet, le statut de la vidéo et le consentement. Le retrait d’accord d’un joueur pour une vidéo déposée par son club met à jour le document et retire la visibilité. Cette opération laisse le fichier et son jeton en place. Une personne ayant précédemment reçu l’URL du média peut conserver l’accès à l’original hébergé. Le problème concerne les accès futurs à cet original, indépendamment des copies déjà enregistrées.

Un deuxième chemin concerne la modération. La suppression administrative d’une vidéo intercepte les erreurs de suppression Storage, puis peut effacer le document et répondre avec succès. Une nouvelle tentative via le portail trouve alors une vidéo déjà supprimée. La purge de compte, elle, écrit certains échecs dans `storage_purge_failures`. Un producteur de cette file a été trouvé dans le dépôt audité, sans consommateur de reprise identifié. Le comptage de production a donné **0 entrée** lors de l’audit. Les échecs du chemin de modération sont simplement journalisés et ne sont pas mesurés par ce compteur. La purge spécifique au retrait parental existe et suit un parcours différent.

**Correction et réception.** Servir les médias à audience restreinte via un contrôle d’accès ou un lien à durée courte. À chaque restriction d’audience, invalider les accès antérieurs aux originaux, variantes et miniatures. Pour les suppressions, conserver le manifeste des objets jusqu’à confirmation de Storage, avec reprise et visibilité de l’état dans le portail. Vérifier la publication suivie d’un retrait d’accord et le comportement de la suppression lors d’une indisponibilité temporaire de Storage.

Sources — [jetons de téléchargement](../functions/src/storage_download_url.ts), [page de partage](../functions/src/video_share_page.ts), [décision du joueur](../functions/src/club_links.ts), [suppression par le portail](../functions/src/admin_content_actions.ts), [purge du compte](../functions/src/admin_account_actions.ts).

### 3. Élevée — la page de mot de passe publiée ne lie pas le lien entrant au projet Adfoot

Les pages publiques de réinitialisation et de vérification servies le jour de l’audit chargent le gestionnaire d’action. Le script servi utilise la clé de projet présente dans le lien pour ses appels Firebase. Les deux pages publiées ne référencent pas la table des domaines prévue par le dépôt. Son URL publique a répondu HTTP 404. Le dépôt a déjà ajouté une comparaison entre domaine et clé, mais son gestionnaire accepte l’absence de table ou d’entrée. Son générateur peut également réussir lorsqu’un des environnements manque. Cela laisse l’identité visuelle Adfoot utilisable pour une action relevant d’un autre projet. Aucun traitement de mot de passe réel n’a été effectué.

**Correction et réception.** Exiger la configuration du domaine au moment de construire le site destiné à cet environnement, vérifier sa présence après publication et afficher une erreur avant la saisie si elle manque. Contrôler en recette le parcours valide dans chaque environnement, ainsi que l’indisponibilité du fichier de configuration.

Sources — [gestionnaire du dépôt](../site_pub/auth-action.js), [générateur](../scripts/generate-auth-action-domain-config.mjs), [page publiée](https://adfoot.org/reset), [gestionnaire publié](https://adfoot.org/auth-action.js).

### 4. Élevée si un opérateur est suspendu avec une session encore valide — autorisations administratives divergentes

Le portail exige un compte, un rôle administratif, un attribut d’administration signé dans le jeton et un profil actif. Le contrôle commun des Cloud Functions et les prédicats administratifs Firestore et Storage reconnaissent les attributs signés du jeton sans exiger le même état du profil. Les règles correspondantes sont identiques en production. Un changement limité au profil peut donc fermer l’interface tout en laissant des opérations privilégiées autorisées tant qu’un jeton conserve les attributs nécessaires. L’audit n’a pas identifié d’opérateur ayant utilisé cet écart.

**Correction et réception.** Définir un état de suspension faisant autorité et le faire appliquer aux trois surfaces backend en plus des attributs signés. Prévoir le retrait des privilèges et la révocation des sessions dans la procédure d’exploitation. Couvrir le cas d’une session antérieure à la suspension et conserver un test garantissant qu’un simple rôle de profil n’accorde jamais le droit d’administration.

Sources — portail `lib/controller/user_controller.dart:398`, [contrôle des fonctions](../functions/src/admin_account_support.ts), [authentification des appels](../functions/src/callable_auth.ts), [règles Firestore](../firestore.rules), [règles Storage](../storage.rules).

### 5. Importante — la fiche d’opportunité transporte des informations sur les autres utilisateurs

Les documents d’offre et d’événement sont lisibles par les comptes authentifiés actifs. Ils embarquent les listes nominatives de candidats ou de participants et les UID des lecteurs dans `viewedBy`. L’application exclut le téléphone et l’e-mail des nouvelles copies. Elle y conserve le nom, la photo, le statut de vérification et d’autres attributs du compte. Le filtrage d’une liste à l’écran ne réduit pas les données que reçoit le client. L’option « sur sélection » concerne le mode d’inscription et n’établit pas une confidentialité particulière de l’événement.

L’intégrité présente une seconde limite. Le client retire de ses formulaires les listes et compteurs qu’une transaction métier doit gérer, alors que la branche d’écriture du propriétaire dans les règles admet ces champs parmi les clés modifiables. L’ajout individuel contrôle notamment l’UID, sans dériver côté serveur l’ensemble des attributs d’identité recopiés. Les règles et les formulaires offrent donc des garanties différentes sur l’historique présenté au recruteur.

**Correction et réception.** Séparer la fiche diffusée, les candidatures individuelles et les mesures d’audience. Définir qui peut consulter chaque relation et établir l’identité depuis le profil de référence. Tester les droits de l’organisateur, du candidat, d’un autre compte actif et de l’administration sur des documents anciens et nouveaux. Les applications déjà installées lisent les anciens champs : prévoir une transition et la suppression des anciennes copies.

Sources — [règles des opportunités](../firestore.rules), [modèle embarqué](../lib/models/user.dart), [écriture des offres](../lib/services/offers/offer_repository.dart), [écriture des événements](../lib/services/events/event_repository.dart).

## Erreurs silencieuses et cohérence fonctionnelle

| Priorité | Constat et conséquence | Correction et critère de réception |
| --- | --- | --- |
| Importante | **Notifications après déconnexion.** Le serveur conserve un jeton par compte. À la déconnexion, le mobile peut échouer à relire le jeton dans le délai de trois secondes et appeler quand même le détachement. Le serveur accepte un jeton absent. Même avec un jeton présent, sa comparaison et sa suppression sont deux opérations distinctes. Une déconnexion peut enlever le jeton d’une autre installation ou un jeton fraîchement renouvelé. | Associer les jetons aux installations, exiger une identité d’installation et effectuer le détachement conditionnel dans une transaction. Vérifier deux appareils avec rotation pendant la déconnexion. Sources — [mobile](../lib/services/notifications.dart), [serveur](../functions/src/actions.ts). |
| Importante | **Diffusion des notifications d’offres et événements.** Lorsqu’un lot FCM revient avec des succès et des erreurs individuelles, le traitement comptabilise les erreurs et avance le curseur. Un échec temporaire individuel peut donc devenir définitif. En production, 12 campagnes sont au statut terminé, aucune au statut échoué, et une campagne a enregistré au moins un échec individuel. Le dernier comptage couvre tous les statuts ; il ne révèle pas la cause de l’échec. | Distinguer les rejets définitifs des erreurs temporaires, reprendre uniquement les destinataires concernés avec une limite de tentatives et afficher les résultats partiels. Vérifier un lot à résultats mixtes et la reprise après interruption. Source — [traitement des campagnes](../functions/src/fanout_campaigns.ts). |
| Moyenne | **Date de clôture.** L’affichage ferme les opportunités expirées mais la persistance ordinaire de cette fermeture dépend de la consultation par le propriétaire. Les transactions et règles d’inscription vérifient le statut enregistré sans comparer la date de fin à l’heure serveur. Une opération entamée avant l’échéance peut encore être acceptée après celle-ci si le statut reste ouvert. | Décider l’admission avec l’heure serveur à l’instant de l’écriture et synchroniser le statut d’affichage. Tester un formulaire laissé ouvert au passage de l’échéance, organisateur déconnecté. Sources — [offres](../lib/services/offers/offer_repository.dart), [événements](../lib/controller/event_controller.dart), [règles](../firestore.rules). |
| Moyenne | **Pagination du portail.** Après un « Charger plus », la prochaine émission temps réel remplace le curseur de fin par le dernier document de la première page. Les pages supplémentaires restent en mémoire. Le prochain clic peut relire une page déjà chargée et la déduplication masque cette régression. Une insertion en tête peut également faire sortir une ligne de la première page sans la transférer dans la suite. Les offres et les exceptions de rattachement club partagent ce composant. | Conserver séparément la fin du chargement et la fenêtre temps réel. Réconcilier les changements à leur frontière. Vérifier l’ordre et l’exhaustivité après deux pages, une insertion en tête, puis un troisième chargement. Sources — portail `lib/controller/paged_firestore_merge.dart:54`, `offre_controller.dart:143`, `club_link_controller.dart:176`. |
| Faible | **Activation incohérente entre le site et l’invitation.** Le site présente le mot de passe avant la confirmation de l’adresse. L’e-mail d’invitation numérote la vérification puis la création du mot de passe, ordre également repris sur la page de vérification. Une personne peut suivre deux consignes différentes au cours du même parcours. | Aligner les libellés français et anglais, de la demande d’accès à la première connexion. Sources — [accueil](https://adfoot.org/), [e-mail](../functions/src/email_delivery.ts), [écran de vérification](../site_pub/verify/index.html). |

## Dépendances et exploitation

L’audit npm limité aux dépendances d’exécution des Functions signale sept entrées de sévérité modérée dans l’arbre de dépendances, dont des remontées transitives via `glob`, `minimatch` et `uuid`. Un même avis peut se répercuter sur plusieurs paquets. L’atteignabilité depuis un parcours Adfoot reste à établir. Actualiser le verrou dans une branche dédiée puis vérifier compilation, tests et traitements de fichiers. [Verrou des Functions](../functions/package-lock.json).

Les comptages de production ont également donné zéro profil avec une purge média de mineur marquée en attente. Ce résultat ponctuel et le résultat nul de la file Storage portent sur les marqueurs enregistrés. Ils ne constituent pas un inventaire des objets du bucket.

## Vérifications exécutées

| Surface | Résultat du 10 décembre 2026 |
| --- | --- |
| Mobile Flutter | **1 255 tests réussis, 1 échec** sur le contrôle iOS de l’ordre d’enregistrement APNs. L’analyse statique termine avec 124 observations de niveau information sous la configuration de CI. |
| Portail Flutter | **382 tests réussis**. Le contrôle strict inter-dépôts passe sur les composants et modèles qu’il compare. |
| Cloud Functions | Lint et compilation TypeScript réussis, **127 tests réussis**. Audit npm limité à l’arbre d’exécution, résultats ci-dessus. |
| Firebase sur émulateurs | Les suites Firestore et Storage passent. La suite d’intégration qui leur succède obtient **98 réussites sur 99**. Le scénario R99 échoue également lors d’une seconde exécution. |
| Firebase déployé | Empreintes des règles Firestore et Storage identiques au dépôt. Les 63 index déclarés sont déployés et prêts, et les deux politiques d’expiration des journaux sont actives. |
| Livraison | Les contrôles locaux de version, d’identifiants et de préparation Android et iOS passent. Le contrôle Android exécuté ne requiert pas Play Integrity. Le contrôle iOS avertit de l’absence de `Podfile.lock`. Codemagic exécute `pod install` avec CocoaPods par défaut : les versions natives transitives résolues ne sont pas intégralement figées par ce dépôt. Conserver le verrou issu du build validé permettrait de comparer deux livraisons. |
| Site et dépôt | Contrôle des images du site et scanner des secrets suivis par Git réussis. Accueil, pages publiques d’activation et liens de boutique examinés. Les deux fiches de boutique interrogées pour le Mali ont répondu HTTP 200. |

**Échec mobile iOS.** Le test compare deux positions dans le texte de `AppDelegate.swift`. La demande APNs et l’enregistrement des plugins vivent désormais dans deux méthodes distinctes, dont l’une est appelée lors de l’initialisation du moteur Flutter implicite. Leur ordre dans le fichier ne mesure pas leur ordre à l’exécution. Le comptage de production trouve un document de jeton étiqueté iOS et quatre Android. Cela atteste d’enregistrements observés. La réception effective sur un iPhone avec la version distribuée reste à vérifier. Corriger le test pour la nouvelle architecture et couvrir une installation propre sur appareil. [Test iOS](../test/ios_apns_registration_guardrails_test.dart), [délégué natif](../ios/Runner/AppDelegate.swift).

**Échec d’intégration R99.** Le serveur classe une déclaration en attente comme `withdrawn` lorsque la structure archive son joueur. Les modèles des deux applications reconnaissent ce statut. Le test attend encore `pending_review` et s’arrête avant les assertions qui vérifient le refus d’approbation et le maintien du compte du mineur à l’état désactivé. Mettre à jour la précondition du test, conserver les assertions de sécurité et couvrir séparément un ancien dossier archivé encore marqué en attente. [Transition serveur](../functions/src/managed_players.ts), [contrat mobile](../lib/models/managed_player_declaration.dart), [scénario R99](../test/rules/predeployment-regressions.integration.mjs).

**Portée des conclusions.** Les contrôles de production ont porté sur la configuration des règles et index, des compteurs agrégés et les ressources web publiques. Le rapport ne mesure ni le nombre de joueurs dont une candidature a survécu à l’effacement, ni le nombre de médias encore accessibles après retrait. Les révisions exactes de toutes les Functions et du portail hébergé, les droits IAM complets, la télémétrie des appareils et les binaires téléchargés depuis les stores restent hors des vérifications réalisées. Aucune donnée métier de production n’a été modifiée.

## Ordre de livraison

1. Sécuriser les pages d’activation et vérifier la livraison sur les domaines cibles. En parallèle, faire appliquer la suspension des opérateurs aux contrôles backend.
2. Rendre la suppression des médias et la révocation des anciens liens effectives, avec état observable en cas d’échec. Traiter l’effacement des copies de candidatures, y compris celles déjà créées.
3. Migrer les données de participation et de consultation hors de la fiche commune, en tenant compte des applications déjà installées. Corriger l’échéance au moment de l’écriture.
4. Corriger la gestion des installations push, la reprise des campagnes et la pagination. Rejouer les scénarios métier ci-dessus en complément des suites existantes.

## Suivi des corrections du 11 décembre 2026

Les changements concernent les deux dépôts de travail. La version mobile déclarée est toujours 1.1.3+64. La publication des nouvelles versions et l’activation de la migration restent à effectuer.

| Parcours | Correction locale et réception |
| --- | --- |
| Suppression du compte | La purge recherche aussi les candidatures, inscriptions et consultations chez des tiers. Elle garde un point de reprise pour les pages complètes, conserve les fiches des autres utilisateurs et attend Storage avant de confirmer la suppression. Les pièces jointes et les relations privées des annonces du compte supprimé sont effacées. Le scénario R100 contrôle notamment la fiche 101 et une offre dont le compte était propriétaire. |
| Retrait d’une vidéo | Le retrait de consentement déclenche la rotation des jetons de l’original, des variantes et des miniatures. Une nouvelle tentative sur la même révision conserve les nouveaux liens. Les suppressions administratives utilisent les chemins propres à la vidéo, y compris les variantes absentes de sa fiche. Le scénario R102 vérifie la rotation et la reprise. Les corrections agissent sur les objets hébergés lors des opérations futures. L’exposition passée et les copies déjà téléchargées restent indéterminées. |
| Actions de compte sur le site | Le hook Hosting charge les configurations web, Android et iOS du projet cible. Le site reconnaît une clé native de ce projet et utilise sa clé web pour exécuter l’action. Une configuration absente ou une clé étrangère bloque le formulaire. L’invitation et les instructions françaises et anglaises suivent le même ordre. |
| Administration | Firestore, Storage et les opérations privilégiées vérifient le rôle et la suspension courants de l’opérateur en complément des attributs signés. R104 vérifie l’effet d’une suspension sur une session déjà ouverte. |
| Opportunités | Après conversion, la fiche commune publie le compteur. Le serveur lit les relations nominatives pour l’organisateur et l’administration autorisée, et renvoie à un joueur sa propre relation. Il déduit l’identité du profil et contrôle l’admission, la capacité, les blocages et la clôture. Les règles de l’ancien format vérifient également l’échéance des inscriptions. Une date ancienne au format texte doit être normalisée ou la fiche convertie pour permettre une inscription directe. |
| Notifications | Chaque nouvelle installation garde son identifiant. La limite technique est de 500 jetons par compte et par envoi groupé. Une rotation, un changement de compte et un détachement sont traités en transaction. Les campagnes mémorisent les échecs transitoires par appareil et les reprennent jusqu’à cinq tentatives. Le résultat final distingue la livraison partielle. R101 et R103 couvrent ces parcours sur émulateur avec un transport FCM simulé. Une interruption entre l’acceptation par FCM et l’écriture du résultat Firestore laisse une possibilité de double livraison. |
| Portail | Le curseur survit aux réémissions de la première page. Si sa frontière change, le chargement suivant relit la suite et ignore les réponses en vol devenues obsolètes. Les compteurs d’offres et d’événements utilisent le total public après migration. |
| Dépendances et livraison | Les versions résolues de Firebase Admin, Storage et Nodemailer ont été actualisées. Deux substitutions ciblées dans l’arbre npm des Functions corrigent les alertes transitives de Firestore et d’ESLint. L’audit npm complet des Functions revient à zéro. Codemagic conservera le fichier Podfile.lock comme artefact du prochain build iOS. |

### Vérifications après correction

| Surface | Résultat local |
| --- | --- |
| Mobile Android et iOS | 1 256 tests Flutter réussis. L’analyse statique termine avec 124 observations de niveau information. Le contrôle Android avec Play Integrity passe. Le contrôle iOS passe avec un avertissement sur le verrou CocoaPods. |
| Portail | 383 tests Flutter réussis. La compilation web en mode production et le contrôle strict des modèles partagés passent. |
| Backend et site | 129 tests Node réussis. TypeScript et ESLint passent. La génération des configurations Hosting a été vérifiée avec les applications web, Android et iOS des deux projets. |
| Firebase local | Les règles Firestore et Storage passent sur les émulateurs. Les 104 scénarios d’intégration réussissent avec le nouveau CLI Firebase, dont R99 sur un dossier archivé et R100 à R104 sur les corrections de cet audit. Les transports FCM et e-mail sont simulés. |
| Dépendances npm | Les trois audits complets reviennent à zéro alerte connue. L’outillage du dépôt mobile est passé de 47 entrées signalées à zéro, celui du portail de 11 à zéro. Les six substitutions ciblées du paquet d’outillage conservent Node 22. Les opérations locales de création d’archives ZIP et TAR et d’initialisation des clients Pub/Sub et Firestore ont été vérifiées avec les versions résolues. |
| Dépôts | Le scanner des secrets suivis, la vérification des images du site et les contrôles d’espacement Git passent. |

Une installation propre depuis le répertoire des Functions a confirmé que le paquet se résout indépendamment du dépôt parent. npm signale encore la fin de maintenance de `fluent-ffmpeg` et d’ESLint 8. La chaîne de transcodage et la configuration de lint dépendent encore de ces composants.

Les avis sur `glob` et `minimatch` illustrent pourquoi l’audit initial comptait plusieurs entrées pour un même chemin de dépendances. [Avis glob](https://github.com/advisories/GHSA-3g3m-2fjr-6pw4), [avis minimatch](https://github.com/advisories/GHSA-g3hv-75wg-m249).

### Mise en service des participations privées

Le mobile, le portail et la migration donnent la priorité à la liste actuelle, même vide. Sur une fiche ancienne, le premier ajout ou retrait recopie les entrées déjà inscrites depuis le champ historique. Après conversion, les modèles écartent les noms éventuellement restés sur la fiche publique. Le mobile interroge le serveur pour les listes privées dont le compteur est positif ou absent. Les scénarios de régression couvrent les fiches avec plusieurs listes, un retrait antérieur, une conversion entre affichage et inscription, et la reprise après une pause.

1. Livrer les fonctions et les règles de ce dépôt avec le paramètre `config/opportunity_privacy.enabled` absent ou à `false`. Déployer le site et vérifier ses actions sur le domaine cible. Publier ensuite le portail et une version mobile compatible, avec un nouveau numéro de build pour les stores.
2. En recette, contrôler l’inscription, le retrait, le compteur et la vue de l’organisateur depuis les deux plateformes. Une ancienne application lit les tableaux intégrés et perd la possibilité de s’inscrire sur une fiche déjà convertie. Décider du seuil d’adoption ou de la version minimale avant la bascule en production.
3. Après cette décision, positionner le booléen `enabled` à `true` dans le projet choisi. Les nouvelles fiches passent par un déclencheur. Le traitement des anciennes avance par lots de 50 fiches par collection toutes les quinze minutes. Les champs `offresCursor`, `eventsCursor`, `offresComplete` et `eventsComplete` permettent de suivre son avancement.
4. Pour suspendre les conversions, passer `enabled` à `false`. Les fiches déjà converties continuent d’utiliser le nouveau serveur. Lorsqu’une fiche est créée pendant la pause dans une partie déjà parcourue, son déclencheur remet automatiquement à zéro le curseur de sa collection. Pour reprendre, repasser `enabled` à `true`. Le balayage ignore les fiches déjà converties.

Les liens vidéo régénérés restent réutilisables jusqu’à la prochaine rotation. Le retrait invalide les anciens jetons. Un destinataire qui transmet ensuite un nouveau lien valide peut encore le partager pendant cette période.

Les validations locales n’établissent ni la réception APNs sur un iPhone installé depuis le store, ni la conformité des objets et données historiques en production. Le dépôt ne contient pas encore de verrou CocoaPods issu d’une compilation iOS validée.
