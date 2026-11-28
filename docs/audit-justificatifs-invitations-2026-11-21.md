# Audit avant déploiement du 21 novembre 2026

## Justificatif contractuel interrompu

Le mobile transférait la pièce dans Storage puis appelait `submitContractStatusProof`. En cas d’arrêt entre les deux opérations, le serveur ne disposait ni d’un dossier à examiner ni d’une échéance. La purge quotidienne lisait uniquement sa file Firestore. Relancer cette purge ne pouvait donc pas découvrir le fichier.

Le candidat enregistre désormais une tâche à la finalisation de l’objet, avec une échéance fixée à sept jours après sa création. Le joueur peut sélectionner le même fichier sur le même appareil et avec le même compte. Le mobile retrouve la référence par empreinte du contenu et vérifie que l’objet existe avant de reprendre. Si les données locales ont été effacées, un nouveau transfert est nécessaire et le serveur conserve la responsabilité de purger le précédent.

La soumission consomme la tâche de brouillon dans la transaction qui place le dossier en attente. Une notification de finalisation tardive vérifie le dossier courant et les tâches existantes, y compris les anciennes tâches identifiées par le chemin Storage. La purge quotidienne traite jusqu’à 200 tâches. Sept jours constituent donc le seuil d’éligibilité, et le délai effectif dépend de l’exécution du traitement et de sa file. Un échec est signalé au planificateur et la tâche reste disponible au passage suivant.

L’inventaire en lecture seule du bucket `adfoot-production.firebasestorage.app` a compté **0 pièce soumise, 0 pièce déjà suivie et 0 pièce jamais soumise** dans les chemins reconnus par le candidat. Ce comptage porte sur les objets courants du bucket le 21 novembre. Il ne permet pas de reconstituer les objets supprimés antérieurement. Aucun contenu de pièce n’a été téléchargé.

## Déclaration d’un joueur de 13 à 17 ans

La déclaration par un club habilité et le provisionnement par le portail passent par le même backend. Celui-ci créait une identité Auth active et générait une invitation, même lorsque le consentement privé portait encore le statut `pending`. Les contrôles de projection du profil et de diffusion des médias ne conditionnaient pas cet envoi.

Le club peut toujours préparer le dossier. La nouvelle identité technique reste désactivée tant que l’accord manque et le backend ne délivre alors aucun lien d’activation. Un opérateur enregistre l’accord parental, active l’accès puis utilise le renvoi de l’invitation. L’autorisation de publier des médias reste un choix distinct. Le portail présente l’étape attendue et le mobile, le site et les CGU expliquent le moment de l’ouverture. La correction ne constitue pas une révocation rétroactive d’éventuels liens historiques.

## Validation et décision

Les suites Flutter complètes ont réussi sur le mobile (1 179 tests) et le portail (301 tests). Les 108 tests Node, les 182 scénarios Firestore et les 65 scénarios Storage ont réussi. Les intégrations sur émulateurs exercent le blocage initial, le renvoi administratif, le traitement d’une pièce abandonnée et la préservation d’une pièce soumise. Les identités Auth et la livraison SMTP y sont simulées.

Le candidat est prêt pour la recette sur environnement de staging. Avant la décision de publication, interrompre réellement l’application sur Android et iOS, reprendre le fichier, observer la notification Storage et le traitement planifié, puis effectuer le parcours complet d’invitation d’un mineur avec une boîte mail de test. Contrôler aussi les clients déjà distribués contre le backend candidat. Le détail opératoire figure dans [le contrat partagé](shared-backend-contract.md).
