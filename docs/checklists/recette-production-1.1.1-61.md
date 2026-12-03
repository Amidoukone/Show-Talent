# Recette Adfoot 1.1.1 (61)

L’APK de production porte l’identifiant `org.adfoot.app` et la même signature Adfoot que l’APK 60 installé directement. Son empreinte SHA-256 est `b3c98c7b557dd28823fabbbdca81d24877f8585601e3e301574002831f7d21c0`.

Installer d’abord la mise à jour par-dessus l’APK 60 pour conserver la session et exercer le chemin avec cache. Réserver l’effacement des données au second essai, sur un appareil de recette.

Cet APK utilise Firebase **production**. Le 27 novembre 2026, les neuf fonctions concernées, les règles Firestore et Storage et le [portail admin](https://adfoot-admin.web.app) ont été déployés après la recette sur staging. Les contrôles en production ont confirmé que les règles correspondent aux fichiers validés, que les 60 index sont prêts et que le portail sert la version testée. La messagerie dirige les utilisateurs vers `support@adfoot.org`.

Au contrôle après déploiement, un dossier adulte soumis était dans la file de validation et sa fiche était absente du répertoire public. Les deux vidéos avaient `publicFeedVisible: true`. Ces nombres décrivent l’état au moment du contrôle et peuvent évoluer pendant la recette.

Le message du commit `231b5c8` (28 novembre 2026, fix du dépassement de budget de lecture des règles sur le premier message à Adfoot Support) indiquait « adfoot-production reste à déployer », sans qu'aucun commit ou document ultérieur ne confirme le déploiement. Vérifié le 3 décembre 2026 directement auprès de l'API Firebase Rules (`firebaserules.googleapis.com`) : la règle active sur `adfoot-production` est identique octet pour octet au `firestore.rules` du dépôt, et la release porte `updateTime: 2026-11-28T15:07:30Z` — quatre minutes après le commit. Le fix était donc bien en production ; seule la trace écrite manquait.

| Parcours à tester sur appareil | Résultat attendu |
| --- | --- |
| Premier démarrage sur réseau lent, puis lecture sur une bonne connexion | Avant la mesure du débit, le lecteur privilégie une source légère et réserve la connexion à la vidéo courante. Noter l’appareil, le réseau, la vidéo, le délai avant la première image et les pauses pendant les 30 premières secondes. |
| Fil avec cache, puis fil après effacement des données | Le flux public reflète les vidéos prêtes et accessibles selon le serveur. Vérifier aussi un compte dont la dernière vidéo est retirée du fil, puis relancer le téléphone et comparer. |
| Profil d’un nouveau joueur ou club | À la connexion, remplir les données de base et le dossier professionnel. Soumettre, retrouver le dossier en attente dans l’admin, puis vérifier la publication de la fiche après validation. La visibilité d’une vidéo déjà modérée suit ses propres règles. |
| Favoris sur une vidéo | Avec un club, un agent ou un recruteur, ouvrir le marque-page sur une vidéo d’un joueur au profil public approuvé. L’ajouter à une liste, relancer et vérifier sa présence. Sur une vidéo déposée par le club, c’est le joueur filmé qui doit être proposé. Une fiche inaccessible ne doit pas être ajoutée. |
| Support | Avec deux comptes adultes ordinaires, vérifier le blocage des nouveaux échanges directs et de l’envoi dans un ancien fil. Depuis la messagerie, écrire à **Adfoot Support**, puis répondre depuis ce compte. Vérifier également le cas d’un adulte dont le dossier attend la validation. Les protections existantes des mineurs restent applicables. |
| Rattachement | Depuis un club habilité, inviter un joueur de test. La création du mot de passe donne accès au compte. Sur le profil joueur, relire puis confirmer ou contester la déclaration. Vérifier la ligne et les compteurs du portail après la décision. |
| Consentement vidéo du joueur | Déposer depuis le club une vidéo concernant ce joueur et contrôler les deux décisions sur deux contenus de recette. Un refus empêche la diffusion. L’accord laisse ensuite la modération admin suivre son cours. |

Utiliser des comptes de recette pour les écritures en production. Pour chaque écart, relever l’heure UTC, le rôle, le canal d’installation et l’identifiant du contenu de test.
