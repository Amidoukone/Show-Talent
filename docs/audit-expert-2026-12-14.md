# Adfoot — audit transversal du 14 décembre 2026

> État initial avant corrections. Les résultats des nouveaux essais et les conditions de mise en service figurent dans le [suivi des corrections](checklists/corrections-audit-2026-12-14.md).

**Décision recommandée.** Corriger en priorité le retour de données après changement de session, le formulaire public en mode dégradé et les envois après suppression. Conserver le réglage actuel de migration des participations pendant la correction des parcours privés. Le format historique continue de transporter des identités. Réduire cette période de coexistence et fixer un seuil de compatibilité mesurable avec les versions installées.

Les essais ont reproduit des défauts locaux avec des données fictives. Ils ne démontrent ni consultation par un tiers, ni notification réellement reçue après suppression, ni incident en production. Aucune modification du produit ou des services en ligne pendant cette revue.

## Portée et preuves

Revue du mobile Flutter, du portail Flutter Web dans le dépôt voisin, du site statique, des Cloud Functions, des règles Firestore et Storage et des contrôles de livraison. Les parcours examinés en priorité concernent les sessions, la visibilité des profils et vidéos, les candidatures, les événements, la suppression des comptes, la messagerie et les notifications. Les chemins commençant par `portail/` correspondent à `WEB/Show_talent_web`.

Le mobile déclare **1.2.0+69**. Les bases Git sont `e5c2fa5` et `57bb7a6`. Au début de la revue, le dépôt mobile comportait 101 fichiers suivis modifiés et 24 fichiers non suivis, le portail 23 fichiers modifiés. Les **448 empreintes SHA-256** du manifeste local `artifacts/dec14-source-sha256.json` concordaient. Parmi les 439 références du manifeste du 13, neuf différaient, toutes côté serveur, configuration Functions ou règles. Cette comparaison porte uniquement sur les fichiers recensés. Les [contrôles du 13](checklists/production-adfoot-1.2.0-69.md) et [du 14 décembre](checklists/controle-production-2026-12-14.md) documentent les publications précédentes. Ils ne certifient pas la version actuellement installée sur chaque appareil.

| Vérification relancée | Résultat |
| --- | --- |
| Flutter avec les dépendances locales | 1 282 tests mobiles et 388 tests portail réussis |
| Analyse statique Flutter | Aucune erreur ni avertissement. 124 informations sur mobile et 60 sur le portail |
| Functions sous Node 22 | Compilation TypeScript et lint sans erreur signalée, 138 tests réussis |
| Émulateurs du projet fictif demo-adfoot | 266 contrôles Firestore, 83 Storage et 105 régressions réussis. Suite de transition réussie |
| Contrat inter-dépôts et secrets suivis | Contrôles fournis terminés sans alerte. Portée limitée aux fichiers et motifs vérifiés |
| `npm audit --omit=dev` | Aucun avis remonté pour les trois ensembles Node. Hors dépendances de développement, Dart, composants natifs et binaires externes |

Ces résultats portent sur les suites existantes. Les **trois scripts supplémentaires** livrés avec cet audit testent des situations différentes. Les échecs attendus sont détaillés ci-dessous. « Reproduit » désigne une observation locale. « Code » indique une conclusion tirée du chemin d’exécution. « Risque » précise la condition nécessaire.

## 1. Confidentialité et cycle de vie

### A1 · Élevée · Reproduit — une page revient après la déconnexion

Dans le vrai `OffreController`, un dépôt fictif retarde la seconde page. Après l’événement de déconnexion, la liste est bien vide. Lorsque la requête se termine, elle contient à nouveau `ancienne-page`. Le changement de filtre produit aussi un mélange entre `ancienne-page` et `nouveau`. Le test vérifie l’état du contrôleur. L’affichage par un autre compte sur téléphone reste à vérifier.

Le contrôleur fusionne la réponse avec la liste courante sans vérifier l’utilisateur ni la requête qui l’a lancée. Les événements et les mises en relation administratives suivent le même schéma. Ces dernières peuvent contenir des données de suivi confidentielles. La déconnexion peut également laisser une ancienne requête modifier les indicateurs de chargement.

**Correction et validation.** Incrémenter un compteur de génération à chaque changement de session ou filtre. Vérifier ce compteur et l’identité après chaque attente, y compris dans les traitements d’erreur et de fin. Vider immédiatement les données au changement de compte. Rejouer sur A puis B avec réponse de A retardée et vérifier la liste, les détails et le curseur. Le portail possède déjà un exemple dans `paged_firestore_merge.dart`.

Sources — [offres](../lib/controller/offre_controller.dart#L243), [événements](../lib/controller/event_controller.dart#L278), portail `lib/controller/contact_intake_controller.dart:148–211`.

### A2 · Élevée · Reproduit — les données du formulaire public entrent dans l’URL

Le formulaire prépare normalement un courriel et le précise à l’utilisateur. Chrome local, avec les scripts de page retirés pour simuler un chargement interrompu, a utilisé GET. Les paramètres observés étaient `role`, `name`, `email`, `city` et `message`. Le texte libre peut notamment décrire l’âge et le club d’un joueur. La demande ne part pas par courriel et les informations peuvent rester dans l’historique ou les journaux d’accès. Leur conservation réelle en ligne n’a pas été vérifiée. Le comportement par défaut est documenté par [MDN](https://developer.mozilla.org/en-US/docs/Web/HTML/Reference/Elements/form).

**Correction et validation.** Laisser les champs désactivés avant l’installation du gestionnaire, retirer les attributs de soumission inutiles et conserver une adresse de secours visible. Tester clic, touche Entrée, script absent ou interrompu et appareil sans application mail. Aucun champ ne doit apparaître dans l’URL. Éviter toute confirmation d’envoi lorsque seul un brouillon est préparé.

Sources — [formulaire](../site_pub/index.html#L319), [gestionnaire](../site_pub/index.html#L486).

### A3 · Élevée · Reproduit — une campagne survit à la suppression du compte et de l’événement

Le test crée une campagne pour un événement ouvert puis exécute `purgeAccountData`. Le profil et l’événement ont disparu. La campagne est encore `queued`. Le traitement planifié appelle ensuite le service simulé pour un appareil et termine en `delivered`. Un reçu de message fictif conserve également l’identifiant de l’émetteur supprimé. Ce reçu est distinct du contenu du message.

Le contrôle du propriétaire et du statut intervient à la mise en file. Le traitement différé utilise les données copiées dans la campagne. Les deux politiques d’expiration déclarées dans les index ciblent les journaux client et vidéo. Aucune expiration des reçus de messages n’y est définie.

**Correction et validation.** Annuler les campagnes du compte dès le début de l’effacement. Vérifier à chaque page l’existence, la version, le propriétaire et le statut de la source. Traiter aussi clôture, archivage et suppression isolée. Documenter la durée nécessaire à la déduplication des reçus, supprimer les identifiants devenus inutiles et prévoir l’expiration des historiques. Tester une suppression entre deux lots et pendant une reprise. Une demande déjà transmise à FCM peut rester en transit.

Sources — [purge](../functions/src/admin_account_actions.ts#L529), [reçus](../functions/src/actions.ts#L907), [campagnes](../functions/src/fanout_campaigns.ts#L78), [expirations](../firestore.indexes.json#L1033).

### A4 · Élevée pendant la transition · Code — les anciennes fiches transportent les listes des autres membres

La [fiche de mise en service](checklists/production-adfoot-1.2.0-69.md) indique que la migration privée est désactivée. Tant qu’un document reste au format historique, les comptes actifs autorisés à le consulter reçoivent les listes nominatives intégrées et les identifiants de consultation présents. Firestore applique les droits de lecture au document complet, comme le précise [la documentation Firebase](https://firebase.google.com/docs/firestore/security/rules-fields). La quantité de données concernée aujourd’hui reste inconnue.

La nouvelle structure réduit cette diffusion. La fonction renvoie les membres à l’organisateur ou à l’administration autorisée, et seulement sa propre ligne à un autre membre. Les contrôles de génération évitent de réutiliser les relations d’un document supprimé puis recréé. La conversion dépend toutefois d’une tâche différée et de la compatibilité des anciennes applications.

**Réception de la migration.** Mesurer les versions actives et le nombre de documents historiques sans exporter les listes. Valider A5, B1, B2 et B4 en recette. Vérifier propriétaire, candidat, tiers, administration et compte supprimé. Comparer les effectifs avant et après chaque lot. Après conversion, contrôler l’absence des anciens champs. En cas d’arrêt, suspendre le traitement en conservant les relations privées déjà converties. Désactiver le traitement ne restaure pas le format précédent.

Sources — [règles des offres et événements](../firestore.rules#L1439), [lecture et migration](../functions/src/opportunity_participation.ts#L59), [client mobile](../lib/services/opportunity_participation.dart#L25).

### A5 · Élevée si incident de synchronisation · Risque — le recalcul de visibilité peut rester incomplet

La synchronisation relit l’utilisateur, sa fiche privée, ses vidéos, les conversations et les interlocuteurs dans une transaction. Ce choix protège contre une écriture partielle. Le volume croît avec l’historique. Les déclencheurs des profils et de l’audience vidéo ne déclarent pas de reprise automatique, contrairement à la révocation des liens. Le rattrapage existant s’arrête une fois son marqueur de fin inscrit. Une erreur persistante après les reprises internes peut donc laisser des données dérivées en retard jusqu’au prochain changement ou contrôle. Aucune exposition réelle de profil protégé n’a été établie.

**Correction et validation.** Enregistrer les synchronisations inachevées, réessayer les erreurs temporaires avec déduplication, surveiller le plus ancien retard et comparer périodiquement les décisions de visibilité. Préserver une décision restrictive pendant la convergence. Tester un retrait de consentement avec interruption, reprise et profil volumineux. Vérifier les fiches, le flux, le partage, les anciennes URL et les conversations. Les [reprises des fonctions](https://firebase.google.com/docs/functions/retries) et les [limites Firestore](https://firebase.google.com/docs/firestore/quotas) encadrent ce traitement.

Sources — [projection](../functions/src/public_profile_projection.ts#L618), [audience](../functions/src/profile_access_sync.ts#L58), [révocation](../functions/src/video_media_revocation.ts#L91), [rattrapage](../functions/src/cleanup.ts#L243).

## 2. Erreurs silencieuses et cohérence métier

### B1 · Élevée · Reproduit sur les offres — reprise de flux et données obsolètes

Après une seconde page, le contrôleur conserve toutes les anciennes lignes puis ajoute ou remplace les lignes reçues. Dans le scénario de retrait, `debut` reste présent après son remplacement dans la première page. Une disparition de la fenêtre peut aussi être un simple déplacement. Il faut réconcilier la frontière des pages avant de conclure à une suppression.

Un second scénario produit une erreur de transformation asynchrone. Le contrôleur oublie l’abonnement sans l’annuler. Une émission ultérieure provenant de l’ancien flux remplace la nouvelle liste. Le test simule la transformation. Il ne suppose pas que Firestore continue après une erreur terminale de son propre flux.

**Correction et validation.** Conserver la référence jusqu’à annulation, ignorer toute émission d’une génération obsolète et réinitialiser les pages supplémentaires si leur frontière change. Tester suppression, insertion en tête, erreur de transformation, nouvel abonnement et déconnexion. L’ancien flux ne doit plus pouvoir publier.

Sources — [écoute des offres](../lib/controller/offre_controller.dart#L182), [transformation](../lib/services/offers/offer_repository.dart#L111), [même motif dans les événements](../lib/controller/event_controller.dart#L166).

### B2 · Élevée avant migration · Code — une fiche incorrecte peut bloquer toute la page

Le serveur rejette la demande groupée si une relation manque, si sa génération est incohérente ou si la liste demandée est invalide. Le client attend ce résultat avant la boucle protégée par document. Un défaut isolé peut donc interrompre une page qui contient aussi des fiches saines. Dans les événements, chaque nouvel échec relance `_scheduleRebind` avec un nouveau numéro. En cas d’échec rapide et récurrent, la première attente de deux secondes peut se répéter et rendre inopérante la limite annoncée de trois essais. Une panne de production de ce type n’a pas été mesurée.

**Correction et validation.** Distinguer erreur réseau, refus d’accès et état de participation indisponible. Retourner un état par fiche sans exposer de membres supplémentaires. Conserver la liste saine et désactiver les actions ambiguës. Porter le budget de reprise au niveau de la session de requête. Injecter une seule relation incohérente parmi 40, vérifier les 39 autres et compter les abonnements sur une minute.

Sources — [validation serveur](../functions/src/opportunity_participation.ts#L72), [lecture mobile](../lib/services/opportunity_participation.dart#L40), [traitement des offres](../lib/services/offers/offer_repository.dart#L358), [traitement des événements](../lib/services/events/event_repository.dart#L522), [reprise](../lib/controller/event_controller.dart#L214).

### B3 · Moyenne · Code — le portail peut réafficher un dossier traité

Les mises en relation administratives conservent leur propre pagination par 500. Après deux pages, une émission de la première page rétablit son curseur. Le clic suivant peut relire la deuxième page. La déduplication rend l’erreur discrète. Le traitement et la suppression modifient la liste affichée, tandis que les copies des pages supplémentaires peuvent encore contenir l’ancien dossier. Une fusion ultérieure peut le faire réapparaître dans l’interface. Cela ne recrée pas le document serveur.

**Correction et validation.** Adopter le composant de pagination déjà utilisé pour les offres, ajouter la mise à jour ou l’invalidation des copies en mémoire et compter les dossiers illisibles. Tester 1 001 dossiers synthétiques, une suppression en page 2, une insertion en tête et un nouveau chargement. Vérifier également la fin de session pendant la lecture.

Sources — portail `lib/controller/contact_intake_controller.dart:37–70, 118–183, 243–305, 319–358` et `lib/controller/paged_firestore_merge.dart:50–98`.

### B4 · Moyenne · Code — événement « sur sélection » sans parcours de sélection identifié

Le formulaire promet à l’organisateur de choisir les joueurs. Le mobile refuse l’inscription libre pour ce mode. « Gérer les participants » ouvre la liste existante, qui peut être vide. Le serveur accepte `select` et `unselect` avec une identité de participant, mais aucun appel correspondant n’a été trouvé dans les deux clients examinés. Une sélection effectuée hors application reste possible en tant que pratique métier.

Après migration, un tiers non inscrit peut recevoir une liste vide alors que le compteur global est positif. Le détail affiche « Aucun participant pour le moment » au-dessous d’une capacité déjà partiellement remplie.

**Correction et validation.** Confirmer le parcours attendu, proposer une sélection effective à l’organisateur ou expliquer le traitement hors application. Distinguer liste réservée, liste indisponible et absence réelle. Tester un organisateur, un inscrit et un tiers sur le même événement avec une place occupée sur trois.

Sources — [promesse utilisateur](../lib/l10n/app_fr.arb#L898), [actions](../lib/screens/event_list_screen.dart#L1175), [détail](../lib/screens/event_detail_screen.dart#L370), [API mobile](../lib/services/opportunity_participation.dart#L19), [serveur](../functions/src/opportunity_participation.ts#L50).

### B5 · Moyenne · Reproduit — le bilan annonce une livraison sans appareil

Dans l’émulateur, un profil éligible sans jeton produit `targeted=0`, `sent=0`, `failed=0` et `outcome=delivered`. La décision finale dépend uniquement du nombre d’échecs. Pour un envoi réel, l’acceptation par le fournisseur et la réception par un appareil correspondent aussi à deux mesures distinctes, décrites dans [la documentation FCM](https://firebase.google.com/docs/cloud-messaging/understand-delivery).

**Correction et validation.** Compter séparément profils éligibles, profils sans appareil, appareils ciblés, acceptations et échecs. Introduire un résultat sans cible et réserver le terme « reçu » aux confirmations observées. Contrôler zéro profil, zéro jeton, succès partiel et panne temporaire.

Sources — [constitution des lots](../functions/src/fanout_campaigns.ts#L104), [bilan](../functions/src/fanout_campaigns.ts#L182).

### B6 · Moyenne à terme · Risque — la participation privée concentre toutes les écritures

Une seule fiche de relations contient les membres et les identifiants de consultation. Chaque nouvelle vue et inscription touche le même état. Les mutations d’inscription reconstruisent la liste. Le plafond par document est de 1 Mio selon les [quotas Firestore](https://firebase.google.com/docs/firestore/quotas). Le nombre de personnes correspondant dépend des données. Aucun seuil de fréquentation problématique n’a été mesuré.

**Correction et validation.** Mesurer taille, reprises de transactions et latences sous charge synthétique. Avant de généraliser, prévoir un document par participation et par vue unique si les mesures le justifient. Garantir la capacité maximale avec des inscriptions concurrentes et vérifier l’effacement d’un utilisateur dans les deux formats.

Sources — [transactions](../functions/src/opportunity_participation.ts#L100), [stockage des relations](../functions/src/opportunity_participation.ts#L195).

## 3. Contrôles acquis et points d’exploitation

- **Administration.** Le contrôle partagé combine attribut signé et état du profil. Les règles présentent la même exigence. Cet écart relevé le 10 décembre a été traité dans les chemins relus. Maintenir les tests de suspension d’une session existante. Voir [Functions](../functions/src/admin_account_support.ts#L131), [Firestore](../firestore.rules#L204) et [Storage](../storage.rules#L166).
- **Protection des joueurs.** Le calcul de visibilité tient compte du joueur concerné, de la première validation des profils gérés et du refus explicite. La révocation des liens a une reprise dédiée. Reste à vérifier le résultat sur les anciens liens et caches de téléphones après un retrait réel en recette.
- **Attestation.** Dans [la configuration serveur](../functions/src/function_runtime.ts#L116), le drapeau historique actif correspond au mode de mesure. Le contrôle obligatoire dépend du mode explicite. Vérifier la configuration effective par environnement et les versions compatibles avant toute modification. La présence de Play Integrity dans le bundle ne suffit pas à établir la configuration serveur.
- **Livraison reproductible.** Des sources nécessaires à la compilation comme `account_access.ts`, `opportunity_participation.ts` et `video_media_revocation.ts` étaient encore non suivies. Un checkout des deux commits ne reconstitue pas le lot audité. Conserver les deux références Git, les empreintes des artefacts et les paramètres non sensibles dans une fiche de livraison commune. Valider depuis une copie propre avant toute nouvelle mise en ligne.
- **Tests.** Sur 174 fichiers de tests Flutter mobiles, 71 portent le suffixe `guardrails_test.dart`. Ce nombre décrit les noms de fichiers, sans mesurer la couverture. Les nouvelles reproductions montrent l’intérêt de tests sur l’ordre de résolution des réponses, en complément des contrôles de structure.

## 4. Ordre d’intervention recommandé

| Ordre | Équipe | Condition de sortie |
| --- | --- | --- |
| 1 | Mobile et portail | A1 et B1 corrigés. Une session terminée et une ancienne requête ne peuvent plus alimenter la suivante |
| 1 | Site | A2 corrigé. Aucune donnée de formulaire dans l’URL, avec ou sans script |
| 1 | Backend | A3 et B5 corrigés. Aucun nouvel envoi après effacement, conservation maîtrisée et bilan fidèle |
| 2 | Backend et mobile | A4, A5, B2 et B4 validés en recette, y compris avec les versions anciennes encore admises |
| 2 | Portail | B3 validé avec plusieurs pages, une modification concurrente et une reconnexion |
| 3 | Exploitation | B6 mesuré, livraison reconstruite, appareils Android et iOS vérifiés et décision de migration documentée |

## 5. Reproductions livrées

Depuis la racine mobile, avec les dépendances locales et les émulateurs configurés. Le test du site utilise Chrome sous Windows et un dossier `artifacts` existant. Les commandes sont indépendantes. Les trois scripts échouent sur les assertions du comportement attendu au 14 décembre. Ces échecs sont séparés des suites habituelles.

```powershell
flutter test --no-pub --reporter expanded scripts/audit-2026-12-14/revue14_offres_test.dart
node scripts/audit-2026-12-14/revue14-site.mjs
npm.cmd --prefix functions run build
firebase.cmd emulators:exec --only firestore,storage --project demo-adfoot "node scripts/audit-2026-12-14/revue14-notifications.cjs"
```

Les scripts couvrent [les offres](../scripts/audit-2026-12-14/revue14_offres_test.dart), [le site](../scripts/audit-2026-12-14/revue14-site.mjs) et [les notifications](../scripts/audit-2026-12-14/revue14-notifications.cjs). Les journaux locaux `artifacts/revue14-final-*.log` conservent les résultats. Le scénario du site retire les scripts de la réponse locale et n’envoie aucun courriel. Les appels FCM sont remplacés par une simulation.

**Limites.** Revue défensive ciblée du code et des parcours. Aucun test intrusif, accès aux comptes réels, lecture des journaux de production, contrôle direct IAM, vérification des consoles des stores ou envoi à des personnes. Les performances en charge, les versions effectivement distribuées, l’arrivée des courriels, les notifications APNs et FCM sur appareil et la compilation signée iOS restent à confirmer. Les résultats ne constituent pas une certification générale de sécurité.
