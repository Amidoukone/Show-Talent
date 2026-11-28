# Audit avant déploiement — Adfoot — 19 novembre 2026

**Décision recommandée : ne pas déployer le lot actuel.** Les vérifications existantes passent, mais des scénarios supplémentaires reproduisent des défauts d’autorisation, de confidentialité, de cohérence des données et de fonctionnement. Cette conclusion concerne le code candidat ; elle ne signifie pas que ces nouvelles anomalies sont présentes sur les versions actuellement distribuées.

## 1. Périmètre, références et méthode

Versions de production communiquées par le propriétaire : **Android 1.1.0 (58)** et **iOS 1.1.0 (59)**. La version du dépôt est encore `1.1.0+59`.

Révisions examinées :

| Surface | Référence examinée | Comparaison principale |
| --- | --- | --- |
| Mobile Flutter, backend Firebase, règles, index, site public | `672eba0a5c183a9b3a203d130e9ce75c615c5a11` | `0c50dba..672eba0`, 24 commits, 86 fichiers modifiés |
| Portail admin Flutter | `d8fc2863fea1734f8a550ff5d9860c276cd57aed` | `0e6bf0c..d8fc286`, 12 commits, 60 fichiers modifiés |
| Application distribuée | Versions ci-dessus | Aucun binaire des stores n’a été extrait et comparé au code |

Le commit `0c50dba` est une borne de travail située après le passage à iOS 59 et avant les lots métier des 18–19 novembre. Le numéro de version seul ne prouve pas le SHA exact d’un binaire distribué. La comparaison principale vise donc les changements récents identifiables, complétés par la lecture de leurs dépendances existantes : suppression de compte, purge des médias, partage web, authentification et scripts de livraison.

Les parcours examinés couvrent : habilitation du club → création d’un joueur → invitation → rattachement → confirmation/contestation/clôture ; dépôt vidéo → reprise → consentement → modération → lecture → retrait ; justificatif contractuel → examen → publication → conservation ; nettoyage des coordonnées ; reprise des anciennes fiches ; contrat admin/mobile ; site et configuration des environnements.

Aucun déploiement, aucune modification de compte de production, aucun changement de règles distantes n’a été effectué. Les reproductions utilisent les émulateurs `demo-adfoot`. Les envois de courriel et les appels Auth sont simulés. Les sources applicatives n’ont pas été corrigées pendant cet audit : les ajouts sont ce rapport et un script de reproduction.

## 2. Vérifications réellement exécutées

| Vérification | Résultat | Preuve locale |
| --- | --- | --- |
| Suite Flutter mobile entière | **1 172 réussis** | `artifacts/audit-2026-11-19-mobile-tests.log` |
| Suite Flutter admin entière | **293 réussis** | `artifacts/audit-2026-11-19-admin-tests.log` |
| Compilation TypeScript du backend | Réussie | Exécutée avant les suites backend et règles |
| ESLint backend | Réussi | `artifacts/audit-2026-11-19-functions-lint.log` |
| Tests Node/backend configurés | **93 réussis** | `artifacts/audit-2026-11-19-functions-tests.log` |
| Règles Firestore et intégrations configurées | **182/182 conformes** | `artifacts/audit-2026-11-19-rules.log` |
| Règles Storage | **65/65 conformes** | Même journal |
| Contrat inter-dépôts en mode strict | Réussi | `artifacts/audit-2026-11-19-contract.log` |
| Analyse statique mobile | **111 diagnostics `info` ; aucune erreur ni warning relevé** | `artifacts/audit-2026-11-19-mobile-analyze.log` |
| Analyse statique admin | **51 diagnostics `info` ; aucune erreur ni warning relevé** | `artifacts/audit-2026-11-19-admin-analyze.log` |
| Identifiants natifs mobile | Conformes à `org.adfoot.app` en production | `scripts/check-mobile-identifiers.ps1` |
| Configuration Firebase mobile production | Contrôle local réussi ; projet et bucket cohérents | `scripts/check-mobile-firebase-config.ps1 -Environment production` |
| Syntaxe du JavaScript autonome du site | `site_pub/auth-action.js` valide | `node --check` |
| Reproductions supplémentaires de cet audit | **18 scénarios reproduits** | `artifacts/audit-2026-11-19-reproductions.log` |

Les commandes `flutter analyze` ordinaires sortent avec un code non nul à cause des diagnostics informatifs. Il ne faut donc pas présenter leur exécution comme « zéro anomalie ». Les diagnostics observés concernent les dépréciations des bibliothèques Material/Cupertino ; ils n’expliquent pas les défauts métier ci-dessous.

Les règles ont été testées avec le JDK 25 déjà présent dans Android Studio : le Java 17 disponible par défaut ne satisfait pas la CLI Firebase installée. Ce problème d’environnement a été résolu pour l’exécution des tests ; il n’est pas compté comme un défaut de l’application.

**Pourquoi des tests réussis coexistent avec ces défauts :** une partie des garde-fous vérifie le texte des sources ; les tests de widgets et de dépôts emploient aussi une base simulée. Les scénarios existants n’exercent pas toutes les combinaisons club/auteur/joueur/sujet, les nouveaux filtres avec les vraies règles, ni les écritures concurrentes. La présence d’un nom de callable dans les deux dépôts prouve son raccordement, pas la cohérence de ses autorisations ou de ses transitions.

## 3. Constats classés par priorité

`P1` : correction nécessaire avant activation du lot en production. `P2` : correction ou arbitrage explicite avant ouverture du parcours concerné. Les mentions « reproduit » renvoient au script joint ; « lecture » distingue une conclusion tirée du code d’un parcours matériellement exécuté.

### A01 — P1 — Le club reçoit le lien permettant de définir le mot de passe du joueur

**Sources :** [club_links.ts:657](../functions/src/club_links.ts#L657), [managed_accounts.ts:354](../functions/src/managed_accounts.ts#L354).

`provisionAccountCore` retourne `passwordSetupLink`, ce qui est attendu pour un opérateur admin. `enrollClubPlayer` retransmet l’intégralité de `provisioned.data` au club. Masquer ce champ dans l’interface ne protège pas la réponse réseau.

Le club dispose ainsi de la capacité de définir le mot de passe du nouveau joueur, puis d’agir sous son identité, notamment pour confirmer un rattachement ou accepter une vidéo. La séparation « le club déclare, le joueur confirme » perd sa valeur. Le rôle de ces liens de réinitialisation est documenté par [Firebase](https://firebase.google.com/docs/auth/admin/email-action-links).

**Preuve : R01.** Le véritable handler retourne au club le lien factice fourni par le SDK Auth simulé. Aucun mot de passe réel n’a été changé. La possibilité de prise de contrôle découle de la nature du lien exposé.

**Correction attendue :** définir une réponse distincte pour l’appelant club, sans lien ni code d’activation/réinitialisation. Livrer l’invitation au destinataire prévu uniquement. Vérifier cette séparation côté serveur, y compris si l’envoi du courriel échoue.

### A02 — P1 — Un club peut accorder lui-même les validations parentale et média

**Sources :** [club_links.ts:624](../functions/src/club_links.ts#L624), [managed_accounts.ts:124](../functions/src/managed_accounts.ts#L124), [managed_accounts.ts:244](../functions/src/managed_accounts.ts#L244).

Le callable club transmet `payload.guardianConsent` au cœur auparavant réservé au provisionnement administratif. Le cœur accepte ce consentement, met `minorProfileApproved` et `minorMediaConsentApproved` à vrai, et écrit l’UID du club dans `recordedByAdminUid` sans exiger de claim admin. Le formulaire mobile n’envoie pas ce champ, mais un appel direct du callable le peut.

**Preuve : R02.** Un club sans claim administratif crée un joueur mineur avec les deux approbations actives et une trace présentée comme administrative. Cela contredit le contrat et le texte publié prévus pour les mineurs.

**Correction attendue :** une entrée club peut recueillir une déclaration ou une pièce à examiner ; elle ne doit jamais matérialiser l’approbation administrative. Imposer la distinction dans le serveur partagé selon l’acteur, et vérifier que le club ne reçoit pas des capacités d’activation privilégiées.

### A03 — P1 — La protection des vidéos est encore calculée sur le club sur plusieurs surfaces

**Sources :** [profile_access_sync.ts:45](../functions/src/profile_access_sync.ts#L45), [profile_access_sync.ts:74](../functions/src/profile_access_sync.ts#L74), [storage.rules:61](../storage.rules#L61), [video_share_page.ts:269](../functions/src/video_share_page.ts#L269), [firestore.rules:969](../firestore.rules#L969).

Le nouveau `syncVideoAudience` prend correctement `playerUid` comme sujet. D’autres chemins conservent l’ancienne hypothèse « auteur = personne filmée » :

- `readProfileAccess(clubUid)` inclut les vidéos déposées par le club ; `writeProfileAccess` leur applique ensuite le statut de majorité du club. Une synchronisation de sa fiche peut passer une vidéo de mineur à `publicFeedVisible: true`.
- Le déclencheur vidéo peut corriger ensuite ce marqueur, mais l’intervalle entre les deux écritures permet déjà la requête publique. Une réparation asynchrone ne rend pas l’écriture initiale sûre.
- `storage.rules` utilise seulement `video.uid` : une vidéo de mineur déposée par un club public hérite des droits du club. La lecture anonyme du fichier réussit même si la vidéo attend encore la modération et le consentement.
- La route web de partage vérifie aussi la majorité de `uid`, donc du club. Elle ne constitue pas une seconde barrière correcte si le marqueur public est erroné.

**Preuves : R07 et R16.** La synchronisation réelle du club rend la vidéo du mineur interrogeable anonymement dans Firestore ; le moteur Storage autorise réellement le téléchargement anonyme d’un objet associé à un mineur non approuvé.

**Correction attendue :** établir une seule notion de sujet et l’appliquer au flux, au stockage, au partage web, aux écritures de profil et à la modération. Les droits de l’auteur pour suivre son dépôt doivent rester distincts de l’audience du média. Ajouter des tests d’accès négatifs sur chaque surface.

### A04 — P1 — Le retrait parental et la suppression de compte oublient les vidéos déposées par le club

**Sources :** [admin_account_actions.ts:308](../functions/src/admin_account_actions.ts#L308), [admin_account_actions.ts:331](../functions/src/admin_account_actions.ts#L331), [admin_account_actions.ts:484](../functions/src/admin_account_actions.ts#L484).

`purgeMinorPublicMedia` et `deleteManagedVideos` cherchent uniquement `videos.uid == joueur`. Les nouvelles vidéos ont `uid == club` et `playerUid == joueur` : elles échappent à la purge, alors que `withdrawManagedMinorConsent` peut annoncer que les médias ont été purgés. Les objets et leurs éventuelles URL porteuses de jeton survivent.

**Preuve : R17.** Après exécution de la véritable fonction de purge du mineur, le document vidéo du club et ses octets sont toujours présents ; le téléchargement anonyme décrit en A03 reste possible.

Les nouveaux rattachements et les fichiers de justificatifs nécessitent également une politique explicite lors de la suppression du compte ; la cascade actuelle ne traite pas `player_club_links` ni le dossier des justificatifs contractuels. Ce dernier point est établi par lecture de la cascade, sans suppression de compte réelle pendant l’audit.

**Correction attendue :** rechercher auteur et sujet, dédupliquer les vidéos, supprimer les documents et objets concernés, traiter les rattachements et les justificatifs selon leur politique de conservation, puis rendre une reprise interrompue vérifiable.

### A05 — P1 — La nouvelle requête des vidéos de profil est refusée par les règles

**Sources :** [profile_repository.dart:1008](../lib/services/users/profile_repository.dart#L1008), [firestore.rules:820](../firestore.rules#L820).

`fetchUserVideos` remplace la recherche sur `uid` par `uid == joueur OR playerUid == joueur`. Cette nouvelle forme n’est pas autorisable dans les mêmes conditions par les règles actuelles.

**Preuve : R18.** Avec un seul joueur majeur et sa vidéo historique, l’ancienne requête réussit ; la nouvelle échoue avec `permission-denied` sur sa propre liste. Le scénario comprend aussi le contrôle de la requête publique d’un visiteur. Ce n’est pas une absence d’index : le refus vient des autorisations dans le moteur de règles.

**Correction attendue :** concevoir ensemble requêtes, données d’audience et règles. Tester réellement les listes propriétaire/visiteur/club/recruteur/admin, les mineurs et la pagination. Si deux requêtes séparées sont retenues, leur fusion doit conserver un ordre et un curseur corrects.

### A06 — P1 — Un club peut ouvrir une session vidéo, mais pas terminer le parcours

**Sources :** [upload_session.ts:748](../functions/src/upload_session.ts#L748), [upload_session.ts:895](../functions/src/upload_session.ts#L895), [upload_session.ts:975](../functions/src/upload_session.ts#L975).

`createUploadSession` résout le joueur sujet et accepte le rôle club. `requestThumbnailUploadUrl` et `finalizeUpload` appellent encore `assertUploadCallerEligible(uid, token, uid)`. Ce dernier argument fait traiter l’appel comme un dépôt sur soi et exige le rôle joueur.

**Preuve : R03.** Les deux handlers refusent le club avec « Upload réservé aux comptes joueur » avant même d’examiner sa session. Une partie des octets peut donc avoir été envoyée avant le blocage.

**Correction attendue :** relire la session serveur pour en déduire le sujet, vérifier son propriétaire, l’habilitation et le rattachement encore valides, puis appliquer les protections du joueur à toutes les étapes.

### A07 — P2 — La reprise vidéo perd le joueur pour lequel le club dépose

**Source :** [upload_client.dart:416](../lib/services/videos/data/upload_client.dart#L416), [upload_client.dart:459](../lib/services/videos/data/upload_client.dart#L459).

`UploadSessionState` sait sérialiser `playerUid`, mais les deux constructions utilisées par `_reserveSession` et `_createSession` ne lui passent pas cette valeur. La propriété est donc déjà nulle avant la persistance. Une actualisation rappelle le serveur sans joueur sujet et retombe sur le refus de rôle club.

`ensureSession` réutilise aussi une session à partir du seul chemin du fichier, sans comparer le joueur cible : choisir le même fichier pour deux joueurs peut réutiliser la mauvaise association.

**Établi par lecture des constructions et du chemin de reprise ; pas de reprise sur appareil exécutée.**

**Correction attendue :** conserver l’identité du sujet à la réservation, à la réponse, sur disque et à chaque reprise ; intégrer le sujet et le compte connecté à la clé de réutilisation.

### A08 — P1 — Fermer une proposition peut effacer l’affiliation réelle du joueur

**Source :** [club_links.ts:500](../functions/src/club_links.ts#L500).

`endClubLink` efface systématiquement `currentClubName` et `clubAffiliation`, même si le lien fermé était seulement `declared` ou s’il ne correspond pas au lien actif de la fiche. Le club déclarant est autorisé à appeler ce chemin.

**Preuve : R04.** Un joueur a une affiliation A ; un club ferme sa proposition B jamais confirmée ; A disparaît. Le même défaut pénalise l’arbitrage des doublons dans le portail : fermer le lien de trop peut supprimer celui qu’il fallait conserver.

**Correction attendue :** ne retirer l’affiliation que si son `linkId` correspond au lien fermé, avec lecture et mise à jour atomiques. Une proposition jamais appliquée ne doit pas modifier le profil.

### A09 — P1 — Les transitions de rattachement ne sont pas atomiques

**Sources :** [club_links.ts:182](../functions/src/club_links.ts#L182), [club_links.ts:326](../functions/src/club_links.ts#L326), [club_links.ts:351](../functions/src/club_links.ts#L351).

Les handlers lisent le statut, puis écrivent par batch sans protéger la lecture. Un batch rend les écritures simultanées, mais ne vérifie pas que l’état lu est toujours actuel. Deux propositions peuvent aussi franchir ensemble `assertNoOpenLink`.

**Preuve : R15.** Le test suspend une confirmation après sa lecture du lien, laisse une clôture réelle se terminer, puis reprend la confirmation. Le lien revient à `confirmed` tout en conservant `endedAt`. Le joueur est rattaché de nouveau après une clôture réussie.

**Correction attendue :** transactions pour les transitions et les états de profil associés, verrou ou clé d’unicité par joueur pour l’affiliation ouverte, préconditions sur le statut attendu, et validation de l’état actif des comptes.

### A10 — P1 — La confirmation de faits nouveaux conserve un ancien badge vérifié

**Source :** [club_links.ts:378](../functions/src/club_links.ts#L378).

Le callable écrit les faits sportifs et le club courant avec le SDK Admin sans appliquer l’invalidation de vérification requise pour les changements équivalents dans le formulaire de profil. Les règles clientes sont contournées par ce SDK.

**Preuve : R05.** Le poste d’un joueur vérifié passe de gardien à attaquant ; `profileVerified: true` et `profileVerificationStatus: verified` restent inchangés.

**Correction attendue :** partager la règle de modification des faits sensibles entre les chemins client, admin et confirmation de club. Distinguer la provenance de la déclaration de sa vérification par Adfoot.

### A11 — P2 — Une déclaration contestée d’un club révoqué peut encore être confirmée

**Sources :** [club_links.ts:326](../functions/src/club_links.ts#L326), [club_links.ts:740](../functions/src/club_links.ts#L740).

La révocation laisse volontairement les contestations à l’administration. `confirmClubLink` accepte pourtant encore `contested` sans relire le droit du club ni son expiration. La contestation peut donc devenir une affiliation après le retrait du droit, sans avertissement de provenance si elle n’avait jamais été confirmée auparavant.

**Preuve : R06.** Un club sans habilitation conserve un ancien lien contesté ; le joueur peut le confirmer et obtenir une affiliation courante.

**Correction attendue :** définir explicitement les transitions permises après révocation/expiration et les appliquer dans la même transaction que la confirmation. Ne pas faire disparaître la nécessité de l’arbitrage par une nouvelle confirmation ordinaire.

### A12 — P1 — Les octets d’un justificatif approuvé restent modifiables par le joueur

**Source :** [storage.rules:407](../storage.rules#L407).

La suppression d’une pièce approuvée est restreinte, mais `allow create, update` permet toujours au joueur de téléverser un nouveau contenu au même chemin. Le verdict reste `approved` alors que la pièce examinée a changé.

**Preuve : R09.** Le moteur Storage autorise deux téléversements successifs au même chemin ; les octets sont différents et le document utilisateur reste approuvé.

**Correction attendue :** objets immuables après dépôt, identité/génération ou empreinte de la pièce examinée, remplacement par un nouvel objet et un nouvel état d’examen. Protéger l’intégrité de la pièce, pas seulement son droit de suppression.

### A13 — P1 — Le verdict admin n’identifie pas la pièce réellement examinée

**Sources :** [contract_proof_actions.ts:214](../functions/src/contract_proof_actions.ts#L214), [contract_proof_actions.ts:231](../functions/src/contract_proof_actions.ts#L231) ; portail `lib/services/admin_content_service.dart:162`.

Le portail transmet l’UID et le verdict, sans identifiant de pièce attendu. Si le joueur remplace A par B pendant que l’opérateur lit A, le serveur approuve B, qu’il trouve à l’instant de l’appel. Une autre course existe entre la lecture du handler et son `update` : un verdict peut réinstaller un ancien état et écraser un dépôt plus récent.

**Preuve : R13 pour l’absence de contrôle d’identité.** Le serveur approuve la référence courante sans que l’appel nomme le fichier examiné. La course entre lecture et écriture est établie par lecture du handler non transactionnel.

**Correction attendue :** envoyer l’identité et la version de la soumission examinée, exiger qu’elles soient encore courantes et rendre le verdict transactionnel. Si la pièce change, demander un nouvel examen.

### A14 — P2 — Une ancienne échéance de purge peut détruire une pièce réapprouvée

**Source :** [contract_proof_actions.ts:101](../functions/src/contract_proof_actions.ts#L101), [contract_proof_actions.ts:301](../functions/src/contract_proof_actions.ts#L301).

Chaque examen ajoute une ligne de purge indépendante. Rejeter une pièce puis approuver le même fichier laisse l’échéance de 90 jours et ajoute celle de 730 jours. Le planificateur supprime le fichier à la première échéance sans vérifier son état actuel. Le verdict public demeure, mais sa justification matérielle disparaît avant la durée annoncée.

**Établi par lecture ; aucun délai de conservation réel n’a été attendu.**

**Correction attendue :** une politique de conservation par objet/génération et des tâches idempotentes. Une révision doit recalculer ou invalider l’ancienne échéance. L’état d’examen et sa tâche de conservation doivent être enregistrés de manière cohérente.

### A15 — P2 — La modération impose un quota de joueur à tout le club

**Source :** [admin_content_actions.ts:541](../functions/src/admin_content_actions.ts#L541), [admin_content_actions.ts:851](../functions/src/admin_content_actions.ts#L851).

Les quotas de création ont été adaptés au joueur sujet, mais l’approbation compte toujours les vidéos `uid == club`. Après dix vidéos publiques réparties entre plusieurs joueurs, une vidéo du joueur suivant est refusée avec un message affirmant que « ce joueur » a atteint son plafond. À l’inverse, les publications d’un même joueur via plusieurs auteurs ne sont pas réunies par ce contrôle.

**Preuve : R08.** Dix vidéos de joueurs différents déposées par un club empêchent l’approbation d’un nouveau joueur qui n’a aucune vidéo publique.

**Correction attendue :** compter sur le sujet avec déduplication ; conserver séparément la borne de coût du compte club.

### A16 — P1 — Le nettoyage d’un événement ancien écrase une correction plus récente

**Source :** [opportunity_moderation.ts:50](../functions/src/opportunity_moderation.ts#L50), [opportunity_moderation.ts:67](../functions/src/opportunity_moderation.ts#L67).

Le déclencheur calcule son patch depuis le snapshot de l’événement reçu, puis fait `ref.update` sans relire le document courant. Les événements Firestore peuvent arriver dans un ordre différent de celui des écritures ; [Firebase documente aussi leur livraison au moins une fois](https://firebase.google.com/docs/functions/firestore-events).

**Preuve : R10.** Le document contient une description récemment corrigée. Un événement plus ancien contenant un numéro est traité ensuite : son ancienne description nettoyée remplace le texte récent.

Le nettoyage du document et l’écriture du signalement sont également deux opérations distinctes : si la seconde échoue, le texte d’origine a déjà été effacé ; le prochain événement propre ne suffit pas à reconstruire ce signalement.

**Correction attendue :** relire, nettoyer et écrire le document courant avec son signalement dans une transaction ; tester événements dupliqués et inversés, ainsi que les suppressions simultanées.

### A17 — P2 — Le retrait des coordonnées reste incomplet et intervient après exposition sur les opportunités

**Sources :** [contact_redaction.ts:43](../functions/src/contact_redaction.ts#L43), [public_profile_projection.ts:64](../functions/src/public_profile_projection.ts#L64), [opportunity_redaction.ts:172](../functions/src/opportunity_redaction.ts#L172).

Le contrôle traite des champs plats, mais certaines chaînes publiées dans des structures imbriquées passent intactes : `clubAffiliation.clubName`, `currentSeason.clubName` et les autres contenus imbriqués autorisés. Le bloc d’auteur d’une opportunité est filtré sur les noms des clés, sans nettoyer les valeurs de `nom`, `nomClub`, etc.

**Preuve : R11.** Un numéro dans un nom d’auteur ou une provenance de club, et une adresse dans une saison, restent présents dans les résultats de projection/nettoyage.

Sur les offres/événements, le document client contenant du texte libre est immédiatement lisible avant le déclencheur. Un ancien client sans validation locale peut donc exposer brièvement ses coordonnées. Le commentaire affirmant un retrait « avant que quiconque lise » ne correspond pas à cette architecture asynchrone.

**Correction attendue :** contrôler les valeurs de tous les champs effectivement publiés, y compris imbriqués. Si l’absence de coordonnées avant publication est une exigence, prévoir une écriture serveur contrôlée ou une projection publique séparée. Maintenir les exemptions métier explicites, notamment les montants de rémunération.

### A18 — P1 — Les migrations peuvent dépublier, publier trop tôt ou ignorer définitivement des fiches

**Sources :** [cleanup.ts:661](../functions/src/cleanup.ts#L661), [cleanup.ts:673](../functions/src/cleanup.ts#L673), [cleanup.ts:735](../functions/src/cleanup.ts#L735), [public_profile_projection.ts:281](../functions/src/public_profile_projection.ts#L281), [opportunity_moderation.ts:172](../functions/src/opportunity_moderation.ts#L172).

Trois problèmes distincts nécessitent un ordre de déploiement explicite :

1. Le nouveau contrôle de soumission prend effet dès que le backend est remplacé. Le maintien des anciennes fiches dépend d’un autre planificateur horaire. Une écriture utilisateur ou la reprojection contractuelle peut supprimer la projection d’un compte historique avant que sa date de soumission soit rattrapée. Les anciens builds n’ont pas le nouveau bouton de soumission.
2. Le seuil de compatibilité est la date du premier passage du planificateur, pas celle du changement de politique. Un joueur déclaré par un club après le déploiement mais avant ce premier passage peut être estampillé comme historique et publié sans confirmation. `shouldGrandfatherSubmission` ne distingue pas la provenance club pour ce cas.
3. Les migrations capturent les erreurs documentaires, puis avancent leur curseur ou écrivent `completed: true`. Les documents échoués sortent définitivement du rattrapage normal.

**Preuve : R14 pour le troisième problème.** Le test force l’échec de chaque reprojection ; la véritable migration inscrit néanmoins `completed: true`. Les deux problèmes de séquencement sont établis par lecture des planificateurs et de la porte de publication, pas par un déploiement de production.

**Correction attendue :** frontière de migration fixe et vérifiable ; exclusions fondées sur la provenance ; reprise des échecs ; compteurs attendus/réels ; phase de compatibilité avant activation des nouvelles règles de publication. Ne pas assimiler « planificateur terminé » à « migration intégralement réussie ».

### A19 — P2 — Le joueur n’a pas de commande mobile pour quitter son affiliation confirmée

**Sources :** [club_link_repository.dart:87](../lib/services/clubs/club_link_repository.dart#L87), [club_link_repository.dart:273](../lib/services/clubs/club_link_repository.dart#L273), [profile_screen.dart:447](../lib/screens/profile_screen.dart#L447).

`watchActiveLink` et `end` existent dans le dépôt, mais aucune interface mobile ne les appelle. La bannière montre uniquement les liens `declared`/`contested` ; après confirmation, elle disparaît. L’arbitrage admin dispose bien de la clôture, contrairement au joueur.

**Établi par recherche de toutes les utilisations et lecture des écrans.** La promesse d’un départ unilatéral existe dans le serveur et les CGU, mais le parcours n’est pas accessible dans l’application.

**Correction attendue :** action visible sur l’affiliation active, confirmation explicite, état d’erreur et mise à jour immédiate de la fiche, avec le correctif A08 avant son ouverture.

### A20 — P2 — Plusieurs nouveaux parcours transforment les erreurs en silence

**Sources :** [club_link_repository.dart:277](../lib/services/clubs/club_link_repository.dart#L277), [club_player_declaration_screen.dart:156](../lib/screens/club_player_declaration_screen.dart#L156), [club_link_confirmation_screen.dart:115](../lib/screens/club_link_confirmation_screen.dart#L115), [club_video_consent_notice.dart:67](../lib/widgets/club_video_consent_notice.dart#L67), [club_player_picker_sheet.dart:74](../lib/widgets/club_player_picker_sheet.dart#L74) ; portail `lib/controller/contact_leak_controller.dart:209`.

Le dépôt transmet les exceptions Firebase ; plusieurs écrans ont seulement `try/finally`. Leur branche `response.success == false` ne capture donc pas un vrai `permission-denied`, `already-exists`, un délai dépassé ou une panne réseau : l’état occupé se réinitialise, mais aucun message métier n’est garanti.

Les flux de rattachement/consentement absorbent les erreurs et les widgets peuvent disparaître comme si aucune action n’était en attente. Le sélecteur de joueur remplace toute erreur par une liste vide. Dans le portail, le flux des profils signalés efface ses données sur erreur sans renseigner `lastError`, alors que l’autre flux peut indiquer un chargement réussi.

**Établi par lecture des chemins d’exception.** Ces états doivent être testés avec des exceptions réelles, et pas seulement une réponse d’échec construite par un faux service.

**Correction attendue :** contrat uniforme d’erreur, état « impossible de charger » distinct d’une liste vide, relance visible et journal avec identifiant de l’opération.

### A21 — P2 — Le consentement vidéo ne permet pas de savoir quelle vidéo est acceptée ; son retrait ne dépublie pas

**Sources :** [club_video_consent_notice.dart:101](../lib/widgets/club_video_consent_notice.dart#L101), [club_links.ts:855](../functions/src/club_links.ts#L855), [admin_content_actions.ts:841](../functions/src/admin_content_actions.ts#L841).

La bannière prend la première vidéo de la liste et propose accepter/refuser, sans lecture, vignette, titre ni identification précise du dépôt. Lorsqu’il y a plusieurs vidéos, le joueur ne dispose pas du contenu nécessaire pour choisir.

Le callable accepte aussi un refus après une acceptation : il efface `playerConsentAt`, mais ne change ni `status`, ni `isPublic`. L’admin ne vérifie le consentement qu’avant la transaction d’approbation, ce qui laisse également une fenêtre de concurrence avec un refus.

**Preuve : R12 pour le retrait.** Une vidéo `ready`, publique et approuvée reste publiée après un appel de refus réussi ; la réponse annonce pourtant qu’elle ne sera pas publiée. L’absence de prévisualisation est établie par lecture du widget.

**Correction attendue :** un consentement lié à une version identifiable et consultable du média ; transitions explicites ; refus/retrait et approbation sérialisés. Une réponse serveur ne doit pas promettre un état qu’elle n’impose pas.

### A22 — P2 — Le site passe aux CGU 1.3, mais l’activation reste configurée par défaut en 1.2

**Sources :** [terms.html:22](../site_pub/legal/terms.html#L22), [terms.en.html:22](../site_pub/legal/terms.en.html#L22), [set-legal-gate.mjs:39](../scripts/set-legal-gate.mjs#L39), [terms_acceptance_service.dart:74](../lib/services/legal/terms_acceptance_service.dart#L74).

Les deux pages annoncent 1.3 au 20 novembre 2026. Le script d’activation utilise toujours `requiredVersion: 1.2` et le 15 octobre par défaut ; les URLs restent les mêmes. Publier le site seul ne déclenche donc pas une nouvelle acceptation chez les titulaires ayant déjà accepté 1.2. Employer la commande d’activation par défaut peut aussi enregistrer 1.2 pour un texte désormais 1.3.

La section 2 des pages continue d’attribuer la création de tous les comptes à un administrateur, alors que la section 7.2 introduit la création via club. Il s’agit ici d’une incohérence documentaire et de version technique ; cet audit ne rend pas d’avis juridique sur le fond des CGU.

**Correction attendue :** préparer ensemble texte servi, version requise, date, preuve d’acceptation et anciens clients. Vérifier les pages réellement servies avant activation. Ne pas modifier la configuration distante pendant la seule revue.

### A23 — P2 — Le candidat iOS réutilise le numéro de build déjà distribué

**Sources :** [pubspec.yaml:19](../pubspec.yaml#L19), [codemagic.yaml:180](../codemagic.yaml#L180), [check-android-release-readiness.ps1:637](../scripts/check-android-release-readiness.ps1#L637).

Le propriétaire confirme iOS 1.1.0 (59) en production. La commande de build iOS de Codemagic n’impose pas de nouveau `--build-number` et le pubspec reste à 59. Le prochain candidat doit recevoir un numéro admissible distinct ; le code actuel ne prépare pas cette incrémentation. Android a pour référence distribuée 58, mais les numéros déjà téléversés hors production doivent aussi être vérifiés avant de choisir le candidat.

Le contrôle Android nommé `RequireVersionBump` vérifie essentiellement que le numéro est supérieur à 1 ; il ne le compare pas au dernier numéro téléversé. Ce garde-fou ne prouve donc pas l’absence de réutilisation.

**Correction attendue :** déterminer le prochain numéro à partir des téléversements des stores et l’appliquer de façon cohérente. Ce point est une préparation de livraison, pas une raison de modifier le numéro pendant une analyse seule.

## 4. Lecture d’ensemble de la structure

La structure conserve des séparations utiles : coordonnées privées distinctes des projections publiques, mutations sensibles via callables, état de rattachement séparé de la fiche, validation du statut contractuel séparée de la déclaration, paramètres d’environnement explicites et contrat inter-dépôts vérifiable. Les nouveaux écrans admin et les nouveaux exports backend sont effectivement raccordés.

Le défaut transversal est le changement de modèle de confiance. Des fonctions conçues pour un administrateur deviennent accessibles à un club ; des vidéos qui avaient un seul propriétaire ont maintenant un auteur et un sujet ; une création auparavant assimilée à une décision de publication doit désormais attendre une action du titulaire. Ces changements ont été appliqués à plusieurs points d’entrée, mais pas à tous leurs lecteurs, leurs suppressions, leurs quotas et leurs transitions.

Le correctif doit donc porter sur les invariants partagés, pas seulement sur les écrans où un problème se manifeste. Les commentaires expriment souvent correctement l’intention, mais ne remplacent pas un test de comportement du handler, des règles ou du parcours complet.

## 5. Ordre de correction recommandé

| Ordre | Travail | Validation minimale avant de passer à la suite |
| --- | --- | --- |
| 1 | Fermer les capacités privilégiées retournées/acceptées pour les clubs : A01–A02 | Appels directs de club incapables de recevoir un lien d’activation ou de matérialiser une approbation administrative |
| 2 | Unifier la notion de sujet vidéo et les suppressions : A03–A04 | Mineurs protégés sur Firestore, Storage, partage web, purge et suppression de compte ; tests négatifs anonymes |
| 3 | Réparer listes et dépôt vidéo : A05–A07, A15 | Anciennes et nouvelles vidéos visibles à la bonne audience ; cycle complet club → consentement → modération ; reprise après coupure |
| 4 | Rendre le rattachement cohérent et transactionnel : A08–A11, A19 | Pas de doublon concurrent, pas de résurrection après clôture, pas de perte d’une autre affiliation, badge correctement invalidé |
| 5 | Garantir identité, intégrité et conservation des pièces : A12–A14 | Impossible d’approuver une autre pièce que celle vue, de modifier une pièce examinée ou de la purger trop tôt |
| 6 | Fiabiliser nettoyage et reprise des données : A16–A18 | Événements inversés sans perte de texte ; migrations reprenant les échecs et sans publication indue |
| 7 | Corriger les retours utilisateur et préparer la livraison : A20–A23 | Erreurs explicites, aperçu avant consentement, retrait effectif, versions et CGU cohérentes |

## 6. Conditions de déploiement après correction

Préparer un candidat identifié par les SHA mobile/backend/site et admin, le numéro de build, la configuration ciblée et les empreintes des règles/index. Chaque défaut reproduit doit devenir un test de non-régression qui exige le comportement corrigé. Le script de cet audit attend au contraire le comportement défectueux : son succès prouve la reproduction, il ne constitue pas une autorisation de release.

En staging, tester au minimum un joueur majeur historique, un joueur nouvellement déclaré, un mineur sans accord, un mineur approuvé sans accord média, un mineur avec accord média, un club habilité, un club expiré/révoqué, un visiteur ordinaire, un recruteur vérifié et un admin. Tester aussi les deux versions encore installées : Android 58 et iOS 59. Elles doivent continuer à lire leurs fiches, listes et médias légitimes après le remplacement du backend.

Ordre cible à finaliser dans un runbook après implémentation :

1. Créer les index requis et attendre leur disponibilité ; déployer les capacités backend compatibles avec les anciens clients, sans ouvrir prématurément les nouveaux parcours.
2. Exécuter les migrations de compatibilité avec une frontière fixe et des compteurs contrôlés. Ne pas activer une nouvelle porte de publication avant ce maintien de l’existant.
3. Déployer les règles adaptées et le portail compatible ; vérifier les refus attendus, l’absence de fuite et les parcours admin complets.
4. Publier et vérifier les documents du site, puis faire correspondre la configuration d’acceptation au texte réellement servi, à la date retenue.
5. Construire les binaires avec de nouveaux numéros et les valider par les pistes de test des stores. Ouvrir les parcours club seulement lorsque leurs dépendances sont disponibles.
6. Contrôler après chaque étape les erreurs de requête, les durées et abandons d’upload, les consentements en attente, les échecs de purge et les migrations incomplètes. Prévoir un retour à un backend compatible, sans effacer les nouveaux états déjà écrits.

L’audit ne fournit pas de preuve d’une compilation AAB/IPA de ce candidat, d’une archive macOS, d’une validation Play/TestFlight, du comportement matériel caméra/photothèque/arrière-plan, de la réception effective des invitations et notifications, ni d’une recette en réseau faible sur appareils. Il ne vérifie pas non plus les règles/index/configurations actuellement déployés : les vérifications Firebase rapportées portent sur les sources locales et les émulateurs. Ces validations restent requises après les corrections, avant l’autorisation de production.

## 7. Reproductions et conservation des preuves

Script versionnable : [audit-predeployment-2026-11-19-reproductions.mjs](../scripts/audit-predeployment-2026-11-19-reproductions.mjs). Journal : `artifacts/audit-2026-11-19-reproductions.log`.

Le script exige `GCLOUD_PROJECT=demo-adfoot`, un hôte Firestore local et l’émulateur Storage. Il efface les données de ce projet de démonstration avant de créer ses fixtures. Il ne doit pas être ajouté à la suite courante comme validation de bon fonctionnement : il constate volontairement les comportements à supprimer.

Commande de reproduction depuis la racine, avec le JDK adapté :

```powershell
$env:JAVA_HOME = 'C:/Program Files/Android/Android Studio/jbr'
$env:PATH = "$env:JAVA_HOME/bin;$env:PATH"
npm.cmd --prefix functions run build
node_modules/.bin/firebase.cmd emulators:exec --only firestore,storage --project demo-adfoot "node scripts/audit-predeployment-2026-11-19-reproductions.mjs"
```

| Scénario | Constat principal |
| --- | --- |
| R01 | Lien de définition du mot de passe remis au club ; invitation annoncée envoyée même si le résultat d’envoi est faux |
| R02 | Approbations parentale et média enregistrées par un club sans claim admin |
| R03 | Miniature et finalisation refusées à un club |
| R04 | Clôture d’une proposition effaçant une autre affiliation |
| R05 | Faits sportifs modifiés sans invalidation du badge |
| R06 | Confirmation possible après révocation du club |
| R07 | Marqueur public d’une vidéo de mineur modifié par synchronisation du club et lu anonymement |
| R08 | Quota d’approbation partagé entre les joueurs du club |
| R09 | Octets d’un justificatif approuvé réécrits par le titulaire |
| R10 | Ancien événement de nettoyage écrasant un texte courant |
| R11 | Coordonnées conservées dans les valeurs imbriquées autorisées |
| R12 | Refus de consentement laissant une vidéo publiée |
| R13 | Approbation sans identité de pièce attendue |
| R14 | Migration marquée complète malgré l’échec de chaque document |
| R15 | Confirmation concurrente ressuscitant un lien clos |
| R16 | Lecture anonyme Storage d’une vidéo de mineur déposée par le club |
| R17 | Vidéo et fichier du club survivant à la purge du mineur |
| R18 | Anciennes requêtes vidéo autorisées, nouvelles requêtes de profil refusées |

Les journaux `artifacts/` restent des preuves locales et peuvent être ignorés par Git. Le rapport et le script sont les livrables à conserver avec la revue du candidat.
