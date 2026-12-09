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

### Joueurs geres : `declareManagedPlayer`, `submitManagedPlayerDeclaration`,
### `reviewManagedPlayerDeclaration`, `archiveManagedPlayer`

Un second cas de delegation aux clubs, additif au rattachement decrit plus
haut et qui reste inchange : un joueur **sans aucun compte Firebase Auth**,
declare et entierement pilote par sa structure (club, academie, centre de
formation). Different du rattachement sur le point qui en est la raison
d etre : il n y a personne pour confirmer une declaration, ni pour consentir
a une video. La structure en est l unique titulaire, de facon directe et
exclusive.

Le joueur gere est un document `users/{autoId}` ordinaire, sans `UserRecord`
Auth derriere -- `updateManagedAccountProfile`/`loadManagedTarget` le
supportent deja (`createdByAdmin: true` suffit). Champs distinctifs :
`isManagedProfile: true`, `managedByClubUid`, `managedPlayerArchived`
(toujours pose, jamais absent -- sert au comptage du plafond),
`futureAuthClaimUid` (reserve pour une eventuelle conversion future vers un
compte propre, non lu par aucun code aujourd hui).

**Plafond contractuel.** `clubEnrollment.managedPlayerLimit` (entier, 0 par
defaut y compris pour un club habilite avant que ce champ n existe) plafonne
le nombre de joueurs geres actifs simultanement. Distinct du droit
d enroler lui-meme : un club habilite a declarer des joueurs a compte n a pas
automatiquement celui de declarer des joueurs geres. Pose par
`setClubEnrollmentRight` (parametre optionnel `managedPlayerLimit` ; omis a
un renouvellement, il est preserve et non remis a zero).

**Quarantaine.** `managed_player_declarations/{declarationId}` reprend le
gabarit de `player_club_links` : `allow write: if false`, lecture restreinte
a `clubUid == request.auth.uid || isAdminOperator()` -- pas de troisieme
partie, il n y a pas de joueur. Champs : `managedPlayerUid`, `clubUid`,
`managedPlayerNom` (reference seule, pour que la structure retrouve qui est
qui avant toute premiere approbation -- jamais fusionne dans le profil),
`declaredFacts` (meme forme que pour le rattachement, via
`sanitizeDeclaredFacts`), `status` (`pending_review` / `approved` /
`rejected`).

- `declareManagedPlayer` (club habilite ou admin pour son compte) : cree le
  joueur et sa premiere declaration. Charge utile : `{clubUid?, nom,
  birthDate, declaredFacts?}`. `birthDate` part immediatement dans
  `users/{uid}/private/contact`, et `isMinorProfile`/`authDisabled` sont
  derives a la creation (pas de trigger asynchrone pour une classification
  de securite) : un mineur nait `authDisabled: true`, en attente de
  `reviewManagedPlayerDeclaration`.
- `submitManagedPlayerDeclaration` (structure proprietaire) : corrige les
  faits sportifs d un joueur deja declare. Jamais une reecriture directe,
  toujours une nouvelle declaration `pending_review` -- refuse s il en existe
  deja une en attente.
- `reviewManagedPlayerDeclaration` (**admin seul**) : approuve ou refuse.
  Approuver fait ce que `confirmClubLink` fait pour un joueur a compte --
  publier les faits acceptes et valoir soumission du dossier -- sauf qu il
  n y a personne d autre pour le faire. Pour un mineur pas encore approuve,
  exige `guardianConsent` au meme format que partout ailleurs dans ce depot
  (`validateGuardianConsent` dans `minor_consent.ts`) : c est le moment ou
  l administration consigne que la structure, responsable de l avoir obtenu
  par son accord signe, l a effectivement obtenu -- jamais une case cochee
  dans la declaration elle-meme. Charge utile : `{declarationId, decision:
  "approve"|"reject", rejectionReason?, guardianConsent?}`.
- `archiveManagedPlayer` (structure proprietaire ou admin) : met fin a la
  gestion. Le document reste, en historique ; `authDisabled: true` /
  `estActif: false` le font disparaitre de la recherche et des favoris
  exactement comme un compte desactive, et liberent la place sur le plafond.

**Un seul des quatre est un callable admin.** L ecran de revue des
`managed_player_declarations` existe desormais cote admin
(`ManagedPlayerDeclarationReviewWidget`, `AdminContentService.reviewManagedPlayerDeclaration`),
donc `reviewManagedPlayerDeclaration` est entre dans `$requiredCallables` de
`scripts/check-admin-mobile-contract.ps1`, suivant la meme regle que
`setClubEnrollmentRight`/`setManagedAccountMembership` ci-dessus : un
callable y entre quand le portail a une interface qui l appelle, pas a sa
creation. `declareManagedPlayer`, `submitManagedPlayerDeclaration` et
`archiveManagedPlayer` restent hors de cette liste, et le resteront : ce sont
des actions de la structure cote mobile, jamais des actions admin.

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
