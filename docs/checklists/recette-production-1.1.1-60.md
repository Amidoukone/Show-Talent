# Recette interne Adfoot 1.1.1 (60)

La candidate mobile utilise le projet Firebase `adfoot-production`. Le portail à tester est le build web production du commit `d7411bb`. Utiliser des comptes et des contenus de recette identifiables pour les actions qui écrivent en production.

## Résultats du 26 novembre 2026

| Périmètre | Résultat obtenu |
| --- | --- |
| Mobile et backend, commit `f83f1e2` | 1 239 tests Flutter et 119 tests unitaires Cloud Functions réussis. Compilation TypeScript et lint réussis. Les suites Firestore, Storage et régressions passent sur émulateurs. |
| Portail admin | 346 tests Flutter réussis, contrôles de release réussis et 23 fonctions appelées par le portail retrouvées dans le backend. Le build web production monte sa vue Flutter dans Chrome. |
| Analyse statique | 123 diagnostics de niveau information sur mobile, 56 sur le portail. Les deux analyses réussissent selon les seuils du projet. |
| Production en lecture seule | Règles Firestore et Storage identiques aux sources, 60 index prêts, deux politiques TTL actives. Le contrôle des projections porte sur 6 utilisateurs, 6 profils publics, 2 vidéos et 1 conversation et ne relève aucun écart. Les précontrôles Firebase Auth répondent sur Android et iOS. |
| Test intégré en staging | Recherche filtrée, vidéo, boîte de réception, refus attendus et pages publiques vérifiés après correction du scénario de messagerie médiatisée et remise à niveau du site de recette. |
| APK production | Signature v2 vérifiée, paquet `org.adfoot.app`, version `1.1.1` et code `60`. Alignement ZIP et bibliothèques 64 bits vérifiés à 16 Kio. Le code Dart compilé satisfait les 26 contrôles de contenu. |
| AAB production | Version et contenu compilé vérifiés. L’empreinte du code Dart diffère de celle du précédent bundle de production. Alignement natif à 16 Kio réussi. La vérification JAR se termine avec des avertissements sur les différences de lecture entre JarFile et JarInputStream. L’acceptation du bundle par Play reste à confirmer sur la piste interne. |
| iOS | Précontrôle de release réussi pour `org.adfoot.app`. L’archive signée, l’installation TestFlight et la mise à jour sur iPhone restent à vérifier. |

L’empreinte SHA-256 de l’APK installé pour cette campagne doit être `cf4781dfcd7107214f2e3a587509f0b9731ec33497025bafa0a6fd206fcf0327`. Les scénarios ci-dessous restent à exécuter sur appareil.

## Installation et mise à jour

| Essai | Manipulation | Résultat attendu |
| --- | --- | --- |
| Installation Android | Installer l’APK de production sur un appareil de recette, ouvrir l’application, se connecter et la relancer. | Le système affiche la version 1.1.1 (60). Le compte retrouvé est celui du test. |
| Mise à jour Android | Sur un appareil avec la version Play 1.1.0 et une session active, installer la candidate depuis la piste interne Play lorsque l’AAB y sera disponible. Conserver les données de l’application. | La mise à jour s’installe par-dessus la version publiée. La session, le profil et l’historique restent accessibles. |
| Mise à jour iPhone | Sur un iPhone avec la version publiée, installer le build de production via TestFlight dès qu’il sera disponible. Ouvrir un lien de vérification ou de réinitialisation destiné au compte de test. | Adfoot retrouve le compte et ouvre le bon parcours. |

Le certificat de distribution Play peut différer du certificat local. Un refus de signature lors de l’installation directe appelle un essai via la piste interne. Une désinstallation effacerait les données locales et invaliderait l’essai de mise à jour.

La candidate utilise App Check avec Play Integrity. Si une action protégée échoue sur l’APK installé directement, relever l’action et l’heure, puis la reproduire avec la distribution interne Play. Cette vérification permet de tenir compte du canal d’installation avant de conclure à une régression applicative.

## Parcours croisés sur les builds de production

| Parcours | Manipulation | Résultat à observer |
| --- | --- | --- |
| Comptes et invitations | Inviter un joueur de recette depuis le portail, ouvrir le lien sur téléphone, définir son mot de passe puis se reconnecter. | Une seule identité est créée. Le rôle et l’état de vérification concordent entre le portail et le mobile. |
| Dossier joueur | Tenter de soumettre une fiche vide, compléter les champs requis, soumettre, puis traiter le dossier dans le portail. | La fiche vide reste à compléter. La soumission valide apparaît dans le portail et la décision se retrouve sur le mobile après actualisation. |
| Club et effectif | Avec un club de recette habilité, déclarer un joueur de recette et faire confirmer le rattachement par le joueur. | Les deux comptes retrouvent le même rattachement et un seul joueur apparaît dans l’effectif. |
| Protection des mineurs | Sur un dossier fictif réservé à la recette, comparer les accès avant et après validation de l’accord parental par l’admin. Contrôler la fiche depuis les rôles joueur, fan et recruteur vérifié. | L’accord détermine la visibilité autorisée. Les coordonnées et les justificatifs privés restent protégés, et un tiers ne peut pas ouvrir de conversation directe avec le mineur. |
| Recrutement | Avec un recruteur vérifié, filtrer les talents, ajouter un joueur à une liste de favoris, relancer puis le retirer. | Le résultat correspond aux filtres. L’ajout persiste et le retrait se répercute dans la liste. |
| Vidéo et modération | Déposer une courte vidéo de recette, observer son traitement, l’examiner dans le portail puis vérifier son accès depuis un autre compte autorisé. | Le dépôt se termine une seule fois. Le lecteur fonctionne et la visibilité suit le consentement et la décision de modération. |
| Messagerie | Tester une boîte existante et l’envoi depuis deux comptes de recette en tenant compte du mode configuré sur cet environnement. | En mode médiatisé, l’historique reste accessible et seuls les échanges avec le support autorisé peuvent recevoir de nouveaux messages. |
| Offres et événements | Avec le rôle habilité, ouvrir un contenu existant puis tester le parcours de modification sur un contenu de recette. | Les anciennes fiches s’affichent. Le détail et la liste reflètent les modifications autorisées. |
| Notifications et liens | Envoyer une notification de recette, l’ouvrir depuis l’arrière-plan puis avec l’application arrêtée. Vérifier les liens des conditions et de confidentialité dans les deux langues. | Le bon écran s’ouvre pour le bon compte et les documents sont lisibles. |
| Connexion intermittente | Couper puis rétablir le réseau pendant la navigation. Reprendre le fil et rouvrir la messagerie. | L’état de connexion et la reprise sont compréhensibles. La session reste utilisable et les actions ne sont pas dupliquées. |

Pour chaque essai, consigner la plateforme, le modèle, la version du système, le canal d’installation, le rôle, le résultat et l’heure UTC d’une anomalie. Une capture ou un identifiant de contenu de recette permet de rapprocher l’observation des journaux techniques.
