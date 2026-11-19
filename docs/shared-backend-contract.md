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

Tous les comptes metier sont provisionnes par l administration :

- `joueur`
- `fan`
- `club`
- `recruteur`
- `agent`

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

### Liste verifiee par le garde-fou

Ces 18 callables sont la liste complete et doivent rester en phase avec
`functions/src/index.ts`, `lib/utils/admin_callable_action_catalog.dart` (admin)
et `lib/services/admin_content_service.dart` (admin) -- verifie par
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
