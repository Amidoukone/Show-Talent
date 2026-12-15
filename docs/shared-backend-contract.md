# Admin / Mobile Shared Backend Contract

Le projet mobile public et le projet admin utilisent le meme backend Firebase
partage, mais cible selon l environnement actif :

- `APP_ENV=local` -> projet Firebase `adfoot-staging`
- `APP_ENV=staging` -> projet Firebase `adfoot-staging`
- `APP_ENV=production` -> projet Firebase `adfoot-production`
- region Functions admin : `europe-west1`

Le `projectId` effectif est determine par `APP_ENV` et `FIREBASE_PROJECT_ID`.
Le `Storage bucket` suit le projet Firebase actif.

## Roles

Aucune creation publique mobile n est autorisee.

L administration peut provisionner tous les comptes metier :

- `joueur`
- `fan`
- `club`
- `recruteur`
- `agent`

Un club habilite peut aussi declarer un nouveau joueur via `enrollClubPlayer`.
Ce callable utilise le meme coeur de provisionnement, avec une reponse
restreinte au club et sans pouvoir d approbation du consentement parental.
Ce chemin ne constitue pas une inscription publique.

La declaration initiale et le profil joueur sont ecrits dans une meme
transaction Firestore. Celle-ci relit le club, son droit actif et sa reference
d accord ; un retrait du droit avant le commit annule la creation. Le champ
interne `clubDeclaration` appartient au coeur serveur et ne constitue pas un
nouveau parametre public. Une identite Auth nouvellement creee est nettoyee
si cette transaction echoue sans laisser de profil.

Un dossier mineur peut être déclaré par le club. Pour un nouveau dossier
sans accord, Auth est désactivé dès la création. Le serveur renvoie
`guardian_consent_pending` sans lien. L’opérateur enregistre l’accord
parental, active le compte, puis renvoie l’invitation. L’autorisation média
est indépendante.

Pour les comptes autorisés, l’invitation est tentée après le commit. Pour une declaration par un club,
une panne de generation du lien conserve le resultat de creation et renvoie
`inviteEmailSent: false`, avec `inviteEmailReason: activation_link_unavailable`.
Le club est invite a contacter Adfoot pour un renvoi depuis l administration ;
il ne recoit aucun lien d activation. La livraison de l invitation reste
distincte de la reussite de creation du compte et de sa declaration.

Le reprovisionnement relit le profil et ses donnees privees dans la transaction
qui les ecrit. Il preserve les compteurs, preferences et consentements courants,
refuse une suppression, un changement de role ou une nouvelle desactivation
intervenus depuis la lecture initiale, et remet une verification en attente si
l identite certifiee est modifiee. Sans nouvel accord explicite, il ne restaure
pas un consentement parental retire et conserve sa trace de retrait.

Role Firestore des operateurs admin :

- `admin`

Claims admin reconnus :

- `admin`
- `platformAdmin`
- `superAdmin`

Le niveau reel d administration repose sur les custom claims, pas sur le seul
champ Firestore `role`.

## Mobile public

L application mobile publique :

- n ouvre plus aucun parcours de creation publique
- refuse la connexion si `/users/{uid}` est absent
- refuse la connexion si `authDisabled == true`
- refuse les comptes reserves au portail admin

## Portail admin

Le portail admin :

- authentifie uniquement des operateurs admin valides
- exige un document `/users/{uid}`
- exige `role == 'admin'`
- exige au moins un claim `admin|platformAdmin|superAdmin`
- refuse `authDisabled == true`
- ne cree plus d admins cote client
- provisionne tous les comptes metier via backend partage

## Cloud Functions admin

Toutes les operations sensibles passent par les callables backend partagees :

Gestion de comptes :

- `provisionManagedAccount`
- `deleteManagedAccount`
- `changeManagedAccountRole`
- `resendManagedAccountInvite`
- `disableManagedAccountAuth`
- `enableManagedAccountAuth`
- `updateManagedAccountProfile`
- `withdrawManagedMinorConsent`
- `setManagedAccountMembership`
- `setClubEnrollmentRight`
- `revokeClubEnrollment`

`disableManagedAccountAuth`, `deleteManagedAccount` et `changeManagedAccountRole`
refusent (`failed-precondition`) de cibler le compte nomme dans
`config/messaging.supportUids` (aujourd'hui `adfoot-support`) : le desactiver,
le supprimer ou changer son role fermerait la messagerie mediatisee pour toute
la plateforme, sans que rien d'autre ne l'annonce. `resendManagedAccountInvite`
et `updateManagedAccountProfile` restent autorises sur ce compte (voir
`isSupportInvitationTarget` / `canReviewSubmittedAccount`,
`functions/src/admin_account_permissions.ts`) : c'est la designation, pas le
compte entier, qui est protegee.

### Suppression du compte et finalisation Auth

La suppression administrative et la suppression personnelle utilisent le meme
helper de finalisation Auth apres la purge des donnees. Avant l appel Auth,
une trace serveur `account_deletion_pending/{uid}` est enregistree. Une panne
Auth laisse cette demande disponible pour la relance horaire existante.
Une identite Auth deja absente est consideree comme supprimee.

Une reponse `success: true` avec `data.authDeleted: false` indique que la purge
est terminee et que la finalisation Auth reste en attente. Le code admin est
`managed_account_deleted_auth_pending` ; le code de suppression personnelle
reste `account_data_deleted_auth_pending`. Le portail affiche le message
serveur avec un ton informatif pour ce resultat, et le mobile conserve son
traitement existant de deconnexion et de message de finalisation.

La relance relit le profil : un profil restaure annule une ancienne demande
en attente. Le provisionnement relit lui aussi la trace dans sa transaction
et refuse cet UID. Apres suppression Auth, la trace minimale conserve
`state: completed` et retire `lastErrorAt`, ce qui l exclut de la requete de
relance. Cette barriere empeche une requete de provisionnement ayant lu Auth
avant la suppression de recreer ensuite le profil avec cet ancien UID.
Il ne s agit pas d une transaction distribuee entre Auth et Firestore.

Moderation de contenu (appelees depuis `AdminContentService` cote admin) :

- `adminSetOfferStatus`
- `adminDeleteOffer`
- `adminSetEventStatus`
- `adminDeleteEvent`
- `adminSetVideoStatus`
- `adminRejectVideo`
- `adminDeleteVideo`
- `adminSetContactIntakeFollowUp`
- `adminDeleteContactIntake`
- `adminDeleteContactIntakeConversation`
- `reviewContractStatusProof`
- `endClubLink`

### Certification du profil : `updateManagedAccountProfile`

Pour les comptes gérés portant `profileSubmissionRequired`, la soumission
enregistre `profileSubmittedAt` et place le dossier adulte en `pending`.
La validation admin rend la fiche publique selon les préférences du titulaire.
Après un retrait de certification, un compte soumis à ce circuit peut soumettre
à nouveau son dossier. Une ancienne date de soumission reste dans l’historique.
Le mobile utilise le statut en cours pour présenter les actions et les favoris.
Pour un joueur ou un fan adulte hors des rôles administrés, le portail autorise
la validation d’un dossier en attente et le retrait d’une certification active.
Le serveur contrôle le statut dans la transaction qui écrit la décision.
Les fiches historiques déjà soumises avant ce circuit conservent leur
visibilité tant qu’aucune décision de réexamen ou de refus ne les masque.
La validation d’une vidéo concerne le média et reste soumise au consentement
du joueur, au statut du compte et aux protections d’âge.

Le profil de base d un joueur est complet avec un nom et une valeur non vide
pour `currentClubName`, `team` ou `clubActuel`, comme dans les deux clients. L ancien champ
`position` n est plus requis ; les faits sportifs avances utilisent leur
vocabulaire propre. Le callable relit le compte dans sa transaction : il ne
recree pas un compte supprime, refuse un role change pendant l operation et
ne certifie pas un compte devenu inactif/desactive ou un joueur mineur.

### Optimisation des videos

Un evenement Storage de sortie portant `optimized=true` ne marque pas a lui
seul la video comme prete : le worker ecrit les sources et leur contrat de
lecture avec l etat optimise. Ses ecritures Firestore sont transactionnelles,
liees a l auteur, au sujet et a la date de creation de la soumission. Elles ne
recreent pas un document supprime, ne remplacent pas une soumission differente,
et ne degradent pas une video deja optimisee ou publiee. Une decision de masquage
ou de retrait est preservee si le traitement du media termine apres elle.

Une reservation serveur de dix minutes attribue le traitement a un seul worker.
Elle est liberee en fin d execution ; son expiration permet une nouvelle
invocation sans autoriser un ancien worker a ecrire ou liberer la reservation
de son successeur. Cette expiration ne programme pas elle-meme une relance.
La generation Storage de la source est controlee avant traitement et au
remplacement du fichier. Les sorties creees pour une soumission supprimee ou
remplacee sont nettoyees en ciblant leur generation propre.

La creation d un jeton de telechargement utilise des preconditions sur les
versions du fichier et de ses metadonnees, avec cinq tentatives au maximum.
Une erreur de lecture ne declenche pas de remplacement de jeton. Un ancien
champ contenant plusieurs jetons renvoie un jeton individuel utilisable.

L approbation d une video et sa trace dans `videoModerationDecisions` sont
ecrites dans la meme transaction, depuis le contenu courant. Un echec de
cette trace annule aussi l approbation. La notification reste posterieure
au commit et conserve son resultat de livraison distinct.

Le mode de messagerie mediatisee ne ferme pas les demandes de contact d un
mineur deposees par un recruteur verifie : ces demandes vont a l administration
via `contact_intakes` et n ouvrent aucune conversation directe avec le mineur.

### Examen d une piece de statut contractuel : `reviewContractStatusProof`

Le joueur depose sa piece par `submitContractStatusProof`. L operateur rend le
verdict par ce callable, qui n accepte que deux valeurs : `approved` ou
`rejected`. Remettre une piece en attente n existe pas -- ce n est pas une
decision mais son absence.

Approuver demande de dire **quel** statut la piece justifie, et la date de fin
quand ce statut en attend une. C est cette valeur que la projection publique
recompare au statut saisi par le joueur avant de publier quoi que ce soit : un
joueur qui change de statut apres coup perd l affichage, et l approbation ne
sert donc jamais de caution a une declaration que personne n a lue.

Le verdict exige aussi `expectedFileUrl`, la reference `gs://` exacte de la
piece ouverte par l operateur. Le portail la memorise a l ouverture du
document. Le callable refuse un verdict sans reference, sur une piece absente,
remplacee ou en cours de purge, et relit l etat dans une transaction. Un
nouveau depot survenu pendant la lecture oblige donc a ouvrir et examiner la
nouvelle piece.

La file ordinaire transmet `expectedStatus: "pending"`. Un ancien portail
qui omet ce champ examine aussi une pièce en attente. Un réexamen volontaire
d'une décision existante transmet le statut lu et sa `expectedReviewRevision`.
La première révision vaut zéro, y compris pour un dossier historique sans
champ `reviewRevision`. Chaque verdict accepté incrémente la révision dans
la transaction. Si le fichier, le statut ou la révision a changé, le serveur
renvoie `failed-precondition` et conserve le verdict déjà enregistré.

Les objets `contractProofs` sont immuables des leur depot : le titulaire cree
un nouvel objet pour remplacer une piece, mais ne reecrit ni ne supprime celui
qui a ete soumis. La suppression releve du serveur selon la conservation ou
la suppression du compte. Une seule tache de conservation existe par objet ;
un nouvel examen actualise son echeance sans raccourcir une conservation deja
acquise. Un remplacement ne reinitialise pas une purge qui a deja revendique
un objet arrive a echeance. Le fichier courant et son statut sont lus dans
la transaction de soumission ; une soumission repetee renvoie le statut reel.

La piece elle-meme est lue depuis
`identityDocuments/{uid}/contractProofs/{fileName}`, en lecture proprietaire et
administration seule -- jamais un recruteur verifie, contrairement a la photo
de passeport qui partage le meme dossier. Le portail la convertit en reference
Storage et presente le jeton de l operateur a chaque lecture, sans jamais
fabriquer d URL signee : un lien signe survivrait au retrait du claim admin.

Interface : onglet « Statuts contractuels » du portail.

### Cloture d un rattachement : `endClubLink`

Accepte le joueur, son club declarant, ou un operateur admin reconnu a son
claim signe. Passe le rattachement en `ended`, enregistre `endedBy`, et retire
`currentClubName` et `clubAffiliation` de la fiche du joueur. Les faits
sportifs lui restent : son poste et sa nationalite ne changent pas parce qu il
a quitte un club. Le callable refuse un rattachement deja clos.

C est **la seule issue d arbitrage** dont le portail dispose sur un
rattachement, et c est volontaire : `confirmClubLink` exige
`playerUid == uid`, donc aucun callable ne permet de confirmer a la place du
joueur. Un doublon se resout en closant le rattachement de trop, jamais en
validant l autre d office.

Interface : onglet « Rattachements » du portail, qui montre les trois
exceptions a trancher -- contestations, affiliations signalees apres une
revocation d habilitation, et doublons.

### Retrait d autorisation parentale : `withdrawManagedMinorConsent`

Un operateur admin confirme la demande recue a `support@adfoot.org`, puis
appelle ce callable avec `{uid}`. L operation est reservee aux comptes joueur
mineurs. Elle masque immediatement la fiche, bloque les messages et medias,
supprime la projection publique et purge les photos, CV et videos publies. Le
document de consentement conserve son historique avec le statut `withdrawn`.
Le portail admin propose cette action et affiche son resultat. Le backend et
le portail doivent etre deployes ensemble ; un message au support seul ne
modifie pas les autorisations.

### Preuve d un accord parental

`guardianConsent.evidenceReference` (120 caracteres au plus,
`functions/src/minor_consent.ts`) reste une reference libre : jusqu ici, rien
ne prevoyait de deposer le document lui-meme. Le chemin existe desormais,
sur le modele exact de `contractProofs` au-dessus : administration seule,
dans les deux sens, aucune lecture proprietaire ni recruteur -- un mineur ne
gere pas son propre compte, et c est l administration qui recueille l accord
du representant legal.

La piece se lit et s ecrit depuis
`identityDocuments/{uid}/guardianConsent/{fileName}`, `fileName` au format
`guardian_consent_<ms>.(pdf|jpg|jpeg|png)`, 8 Mo au plus. Le portail la
convertit en reference Storage et presente le jeton de l operateur a chaque
lecture, sans jamais fabriquer d URL signee -- meme regle que pour
`contractProofs`, et pour la meme raison. Une fois la piece televersee, le
portail peut ecrire sa reference `gs://` dans
`guardianConsent.evidenceReference` via `updateManagedAccountProfile`, qui
l accepte deja comme chaine libre : aucun nouveau champ Firestore, aucun
nouveau callable.

### Droits d acces : `setManagedAccountMembership`

Enregistre ou retire les droits d acces d un compte : `tier` valant `adfoot`
(joueur sous contrat avec l agence, ne paie rien), `external` (joueur libre qui
paie les services), ou `none` (aucun dossier, etat par defaut de tout compte
existant). Champs optionnels : `validUntil` (date ISO ou millisecondes, cinq
ans maximum) et `reference` (reference interne du paiement ou du contrat).

Ce callable ne connait aucun prix et ne deplace aucun argent. Le paiement a
lieu hors plateforme et l administration enregistre le resultat ; l application
mobile n affiche aucun prix, n offre aucun moyen de payer et ne renvoie vers
aucun. C est ce qui maintient vraie la declaration Play Console « aucun achat
integre ». Ne pas ajouter de montant a la charge utile.

Le portail admin l appelle depuis « Gestion des utilisateurs » (action
« Gerer les droits »), via `ManagedAccountService.setManagedAccountMembership`.
Il est donc dans `$requiredCallables` de
`scripts/check-admin-mobile-contract.ps1`, avec son entree dans
`lib/utils/admin_callable_action_catalog.dart` cote admin.

### Habilitation a enroler : `setClubEnrollmentRight` et `revokeClubEnrollment`

Deux habilitations vivent sur un compte club, et elles ne se conditionnent
jamais l une l autre.

`clubEnrollment` est le droit de declarer des joueurs, et il ne s achete pas :
un club qui enrole quarante joueurs fait le travail de saisie a la place
d Adfoot. `membership`, decrit au-dessus, est l abonnement professionnel, qui
achete de publier des opportunites, de chercher et de recevoir des mises en
relation. Un club peut donc declarer son effectif gratuitement et pour
toujours, et payer le jour ou il veut recruter.

Le droit ne vient jamais du role. Un compte de role `club` sans habilitation
n enrole personne : `assertEnrollerCaller` l exige, et `firestore.rules`
refuse qu un club se l accorde lui-meme, y compris en passager d une edition
de profil par ailleurs legitime.

`setClubEnrollmentRight` n accorde que. Charge utile : `{uid, granted: true,
agreementRef, validUntil}`. Les deux derniers sont obligatoires : tous les
clubs n ont pas le meme accord, donc l habilitation pointe vers celui qui a
ete signe, et elle a un terme, parce qu un droit que personne ne revisite
finit par survivre a l accord qu il represente. Cinq ans maximum. Un
`granted: false` envoye ici est refuse avec un message qui renvoie vers le
callable de retrait.

`revokeClubEnrollment` est la seule porte de retrait, parce qu il traite aussi
ce que le club a declare pendant qu il etait habilite. Charge utile :
`{uid, reason}`. Trois traitements : une declaration non confirmee est annulee,
elle n a jamais commence ; une affiliation confirmee n est pas defaite, le
joueur l ayant acceptee, mais elle est signalee pour reexamen et la fiche cesse
d etre presentee comme adossee a un club habilite ; une contestation est
laissee a l administration, qui l examinait deja. Le droit part avant la
cascade, qui est paginee et idempotente.

Les accords signes eux-memes vivent dans `clubAgreements/{clubUid}` sur le
stockage, en lecture et ecriture administration seule. Ce n est pas une piece
que son proprietaire depose, comme un CV ou un passeport : c est un acte signe
entre deux parties.

Le portail admin appelle les deux depuis « Gestion des utilisateurs » (action
« Habiliter le club »), via `ManagedAccountService.grantClubEnrollment` et
`ManagedAccountService.revokeClubEnrollment`. Ils sont donc dans
`$requiredCallables` de `scripts/check-admin-mobile-contract.ps1`, avec leurs
entrees dans `lib/utils/admin_callable_action_catalog.dart` cote admin.

### Joueurs gérés par une structure

Un joueur géré possède une fiche `users/{uid}` sans compte Firebase Auth.
Le club est identifié par `managedByClubUid`. Le serveur renseigne
`isManagedProfile`, `managedPlayerArchived` et `currentClubName`.
Il réserve `futureAuthClaimUid` à une éventuelle conversion future.
Le portail ne propose ni invitation, ni changement de rôle, ni gestion de
connexion pour cette fiche. Un club doit régler la situation de ses joueurs
gérés actifs avant de changer de rôle.

**Création.** Le club habilité appelle `declareManagedPlayer` avec
`{nom, birthDate, declaredFacts, requestId?}`. Un administrateur précise aussi `clubUid`.
Le plafond `clubEnrollment.managedPlayerLimit` compte les fiches actives,
y compris les dossiers en attente ou refusés. Sa valeur par défaut est zéro.
Un renouvellement via `setClubEnrollmentRight` conserve le plafond si le
paramètre est omis. La date complète reste dans `users/{uid}/private/contact`.
Le serveur calcule le statut de mineur à la création et protège la fiche
jusqu’à la décision de l’administration.

**Données sportives.** Le serveur applique `sanitizeDeclaredFacts`. Les
tableaux `positionCodes` et `nationalities` doivent chacun conserver au moins
une valeur valide. Le club peut préciser `strongFoot`, `currentClubLevel`,
`heightCm` (120 à 230) et `weightKg` (30 à 150). Les anciennes fiches
incomplètes peuvent être complétées sans changer l’identifiant du joueur.

**Correction.** Seule la structure propriétaire habilitée peut appeler
`submitManagedPlayerDeclaration` avec `{playerUid, declaredFacts, requestId?}`.
Pour remplacer une demande en attente, elle fournit aussi
`replacesDeclarationId`. La transaction passe l’ancienne demande à
`withdrawn` et crée une nouvelle demande `pending_review` avec un identifiant
distinct. Un examen ouvert sur l’ancienne demande échoue. Les données
déjà approuvées restent en vigueur pendant la nouvelle revue.

**Reprise après interruption.** Le mobile conserve un identifiant aléatoire
par formulaire ouvert. Une nouvelle tentative avec les mêmes données et le
même identifiant retrouve la décision courante, même si le plafond est
atteint depuis la création. Le serveur vérifie les droits du club avant
chaque reprise. Une modification du contenu avec la même référence après
enregistrement renvoie `already-exists`. Les anciennes versions peuvent
omettre la référence. Après fermeture du formulaire, vérifier l’effectif
avant de saisir une nouvelle demande. Aucun rapprochement automatique sur
le nom et la date de naissance ne doit fusionner deux joueurs.

**Décision.** Le portail appelle `reviewManagedPlayerDeclaration` avec
`{declarationId, decision, rejectionReason?, guardianConsent?}`.
Seul un administrateur actif peut accepter (`approve`) ou refuser (`reject`).
Un refus exige un motif. Le portail propose un motif modifiable quand un
poste ou une nationalité manque. Pour une ancienne correction partielle,
l’examen tient aussi compte des données sportives déjà enregistrées.
L’accord parental requis pour un mineur est validé par `validateGuardianConsent`.

Une première approbation renseigne `profileSubmittedAt`. La publication
et la certification sont distinctes. Une correction approuvée portant sur
un champ certifié retire le badge jusqu’à une nouvelle certification.
Le serveur contrôle l’habilitation et le consentement média au dépôt et
à la finalisation d’une vidéo. Le champ `mediaAllowed` de la déclaration
sert uniquement à présenter la décision au club.
Un retrait parental modifie aussi la dernière déclaration approuvée,
y compris si une correction est en attente. La revue sportive ne permet
pas de lever une suspension ou un retrait parental. Le nouvel accord
parental doit être enregistré depuis la fiche par un administrateur.

**Retrait.** Le club propriétaire ou un administrateur peut appeler
`archiveManagedPlayer`. La transaction retire la projection publique, masque
les vidéos du fil, désactive la fiche et libère la place. La déclaration
la plus récente reçoit `managedPlayerArchived: true`. Une demande en attente
passe à `withdrawn`. Le mobile regroupe les déclarations par joueur avant
de filtrer les archives pour éviter de réafficher une ancienne approbation.
Un second retrait supprime une éventuelle projection résiduelle en
conservant la date et l’auteur du retrait initial. Les comptes créés
ou mis à jour conservent les compteurs et les sous-collections de suivi
sans initialiser les anciens tableaux `followersList` et `followingsList`.

Les documents `managed_player_declarations/{declarationId}` sont accessibles
en lecture à la structure propriétaire et à l’administration. Seul le serveur
les écrit. Parmi ces quatre opérations, le portail utilise uniquement
`reviewManagedPlayerDeclaration`, contrôlée par
`scripts/check-admin-mobile-contract.ps1`.

### Liste verifiee par le garde-fou

Ces 24 callables (`$requiredCallables` + `$requiredContentCallables`) sont la
liste complete et doivent rester en phase avec `functions/src/index.ts`,
`lib/utils/admin_callable_action_catalog.dart` (admin) et
`lib/services/admin_content_service.dart` (admin) -- verifie par
`scripts/check-admin-mobile-contract.ps1`. `submitContactIntakeFeedback` est
volontairement absent : c'est un callable participant, pas un callable admin.

Le portail admin doit appeler ces fonctions via :

- `FirebaseFunctions.instanceFor(region: AppEnvironmentConfig.functionsRegion)`

## Bootstrap admin

Les operateurs admin sont crees uniquement via Admin SDK, depuis le depot
admin, avec :

- `scripts/create_admin_account.mjs`

Le bootstrap doit :

- creer ou mettre a jour Firebase Auth
- poser le custom claim admin
- creer ou mettre a jour `/users/{uid}`

Le document Firestore admin attendu :

- `role: 'admin'`
- `authDisabled: false`
- `createdByAdmin: false`

## Comptes provisionnes

Les comptes `joueur`, `fan`, `club`, `recruteur` et `agent` sont provisionnes
uniquement via `provisionManagedAccount`.

Le portail admin recupere :

- `uid`
- `email`
- `role`
- `existingUser`
- `passwordSetupLink`
- `emailVerificationLink`
- `inviteEmailSent` : le backend a expedie l invitation lui meme
- `inviteEmailReason` : `not_configured` | `send_failed` | `invalid_recipient`,
  ou `null` quand l envoi a reussi

`passwordSetupLink` est retourne dans tous les cas, envoi reussi ou non. C est
le repli de l admin, et c est ce qui fait qu une panne du relais SMTP coute un
copier coller et jamais un compte injoignable. Un portail plus ancien, qui ne
lit pas les deux nouveaux champs, continue de fonctionner a l identique.

Le cycle de vie d un compte provisionne repose uniquement sur :

- la verification d e mail
- `authDisabled`
- la suppression definitive

## Regle de coherence

Les requetes du candidat du 4 octobre 2026 utilisent aussi deux champs
d'acces materialises : `videos.publicFeedVisible` et
`conversations.readableBy`. Les clients ne peuvent pas modifier ces droits.
Une nouvelle conversation adulte initialise `readableBy` avec ses deux
participants, sous controle des regles. Les Functions synchronisent les
audiences lors des changements de profil ; les corrections de naissance et
retraits parentaux ferment les audiences dans la transaction du compte.
`syncVideoAudience` initialise les nouvelles videos. Le backfill v5 appelle
`syncPublicProfile` pour preparer les documents historiques.

Les nouveaux index, le backfill et les regles correspondantes doivent etre
valides sur l'environnement de test avant les nouveaux clients. Les anciens
clients qui interrogent seulement `utilisateurIds` ou `status=ready` ne sont
pas compatibles avec les regles finales de ce candidat. Le fichier
`firestore.transition.rules` historique ne certifie pas ces nouveaux parcours.

Le backend Firebase partage est la source d autorite unique pour :

- Auth
- custom claims
- Firestore `/users`
- cycle de vie des comptes crees par l administration

## Recette de reprise des justificatifs et des invitations

- Interrompre l’application après la fin du transfert et avant la soumission.
  Le dossier opérateur reste vide. Sur le même appareil, sélectionner le même
  fichier avec le même compte. Vérifier qu’un seul objet Storage existe, que
  la soumission apparaît en attente et que la tâche de brouillon disparaît.
- Laisser un autre dépôt sans soumission. Son échéance est fixée à sept jours
  après la création Storage. Le traitement quotidien prend au plus 200 tâches
  par passage. Vérifier la disparition des octets et de la tâche à l’exécution
  de la purge, ainsi que la conservation de la pièce soumise.
- Inventaire historique après compilation des Functions, en lecture seule
  par défaut avec `node functions/scripts/inventory-contract-proof-drafts.cjs --project PROJECT_ID --bucket BUCKET`. Le bilan compte
  les objets référencés, déjà suivis et jamais soumis. L’option explicite
  `--enqueue` inscrit les derniers dans la file avec leur échéance initiale.
- Déclarer un joueur de 13 à 17 ans depuis le club. Vérifier le dossier privé,
  l’identité Auth désactivée, l’absence de lien et d’e-mail. Refuser l’activation
  et le renvoi tant que l’accord manque. Enregistrer l’accord depuis le portail,
  laisser l’autorisation média décochée, activer le compte et renvoyer le lien.
  Ouvrir le message sur appareil et vérifier l’activation puis la connexion.

## Participations et notifications — révision du 14 décembre 2026

- La fonction `opportunityParticipation` accepte `allowPartial: true`
  pour `read`. Une liste vide représente une lecture autorisée sans ligne
  visible. Une valeur nulle ou une clé absente signifie que la liste est
  indisponible. Dans ce cas le client conserve la fiche et désactive les
  actions sur les inscriptions. La propriété locale `participationUnavailable`
  ne doit jamais être enregistrée dans Firestore. Les anciens clients
  conservent le comportement strict pour une relation incohérente.
- Pour un événement sur sélection, l’organisateur transmet `participantUid`
  avec `select` ou `unselect` pour une fiche privée. Sur une fiche historique,
  le mobile relit le document dans une transaction et applique les règles de
  sélection existantes. Une conversion entre affichage et action doit amener
  le client à appeler la fonction après la transaction.
- Le nombre global `participantCount` et la liste visible sont distincts.
  Pour les listes privées, le serveur compare le compteur à la liste complète
  dans la même transaction et contrôle l’unicité des identifiants avant de
  filtrer la réponse selon le lecteur. Une incohérence bloque la modification
  de la liste. La réponse contient uniquement `uid`, `nom`, `role` et
  `photoProfil`. Le mobile peut ignorer une lecture si le compteur vaut zéro.
  Un compteur nul erroné doit donc être recherché lors du contrôle de migration.
  Le mobile ajuste le total local seulement si la présence du joueur change.
  En cas de refus, il rétablit la liste et le total ensemble, sauf si une
  nouvelle version a déjà remplacé la fiche.
- Le suivi des vues est indépendant de la lecture des membres.
  Les anciennes vues restent dédupliquées par `viewedBy` dans la relation
  privée. Les nouvelles vues privées utilisent un témoin serveur par lecteur
  dans `participation_views/{generation}/viewers/{uid}` sous la publication.
  La génération reprend les secondes et nanosecondes de la création du parent.
  La suppression retire les témoins de la génération concernée.
- Une campagne mémorise `sourceCreatedAt`. Le serveur vérifie à nouveau la
  publication et son propriétaire juste avant chaque lot. Une campagne sans
  source vérifiable devient `cancelled`. Les bilans des campagnes terminées
  distinguent `no_targets`, `accepted`, `partial` et `rejected`. Les compteurs
  `eligible` et `withoutDevices` décrivent des profils. Les compteurs
  `targeted`, `sent` et `failed` décrivent des appareils. Le succès du service
  d’envoi ne confirme pas la réception sur téléphone.
- Les nouveaux reçus de message ne recopient plus les identifiants de
  l’émetteur et du destinataire. Leur déduplication repose sur le chemin du
  message. Leur durée de vie suit celle de la conversation. Le retrait des
  anciens reçus lors de la purge exige les index de groupe ascendants
  `messages.senderUid` et `messages.recipientUid`.

Voir le [plan de validation et de mise en service](checklists/corrections-audit-2026-12-14.md).
