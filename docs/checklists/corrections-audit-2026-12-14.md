# Adfoot — suivi des corrections du 14 décembre 2026

Les changements sont locaux. Les versions des stores, la production et le réglage de migration des participations restent inchangés. Ce document complète [l’audit initial](../audit-expert-2026-12-14.md) et le [contrat partagé](../shared-backend-contract.md).

## Résultats par constat

| Référence | Comportement obtenu | Vérification |
| --- | --- | --- |
| A1, B1 | Une réponse d’une ancienne requête ne remplit plus la liste après déconnexion ou changement de filtre. Une erreur de transformation entraîne l’annulation de l’ancienne écoute. Une frontière déplacée invalide les pages suivantes. | Les quatre reproductions des offres passent. Deux tests supplémentaires couvrent le changement direct de compte et la limite de trois reprises des événements. |
| A2 | Le bouton attend l’installation du gestionnaire. Les champs ne sont plus soumis par le navigateur. | Chrome local sans scripts ne trouve aucun paramètre. Les brouillons français et anglais sont contrôlés avec caractères spéciaux, sans ouvrir la messagerie. |
| A3 | La purge retire campagnes et anciens reçus identifiants. Les nouveaux reçus se limitent à la date dans le chemin du message. La suppression de conversation nettoie aussi ses reçus. | Après purge, aucun envoi au service simulé. Une fermeture, une recréation sous le même identifiant ou une suspension annule également le lot. |
| A4 | Les deux formats restent compatibles. Sur l’ancien format, le choix d’un joueur ajoute uniquement l’identifiant, le nom, le rôle et la photo. L’organisateur voit un avertissement de visibilité. | La restriction complète des anciennes listes dépend encore de la conversion en ligne. |
| A5 | Reprise automatique des déclencheurs de projection, de recherche et de calcul d’audience. | Vérification locale des transactions. La reprise réelle par la plateforme et le délai de convergence restent à observer en recette. |
| B2 | Une relation privée incohérente peut désormais être signalée séparément. Les clients compatibles neutralisent les actions concernées. | Lecture mixte sur émulateur. En test mobile, 39 listes restent utilisables sur 40 et la quarantième est explicitement indisponible. |
| B3 | Le portail fusionne les mises en relation avec le composant partagé, actualise les copies après modification et signale les dossiers illisibles. | Test de fusion avec 1 001 entrées, modification, suppression, insertion et réinitialisation. |
| B4 | L’organisateur d’un événement sur sélection peut ajouter et retirer des joueurs depuis la fiche. Le sélecteur propose les joueurs majeurs de l’annuaire ayant leur propre compte. | Tests des transactions historiques et privées, droits, capacité, retrait et double candidature pour une seule place. Parcours graphique complet à tester sur téléphone. |
| B5 | Une campagne sans cible est distincte d’une acceptation par le fournisseur. | Zéro appareil donne `no_targets`. Les erreurs temporaires restent isolées lors des reprises. |
| B6 | Les nouvelles vues privées n’allongent plus la liste commune des participants. La déduplication tient compte des anciennes vues. | Vues concurrentes du même lecteur, suppression du lecteur et suppression de la publication sur émulateur. Les membres restent dans un document commun et le compteur global reste sollicité. Mesurer sous charge avant une diffusion de grande ampleur. |

## Mise en service proposée

1. **Préparer les index en premier.** Dans chaque environnement, attendre que les index ascendants de groupe `messages.senderUid` et `messages.recipientUid` soient prêts. Le script `scripts/check-deployed-firestore-indexes.mjs` contrôle désormais ces deux champs. Sans eux, la recherche des anciens reçus peut interrompre une purge. Le contrôle s’appuie sur [la lecture de configuration d’un champ Firestore](https://firebase.google.com/docs/firestore/reference/rest/v1/projects.databases.collectionGroups.fields/get).
2. **Contrôler les campagnes existantes.** Laisser les campagnes en cours se terminer avant le changement de traitement. Une ancienne campagne sans date de création de la source sera annulée par le nouveau traitement. Un message déjà confié au fournisseur ne peut pas être rappelé.
3. **Déployer et valider en recette.** Installer les nouveaux traitements serveur avant les clients qui demandent les lectures partielles. Vérifier la suppression sur un compte fictif, le retrait d’une vidéo, la consultation des anciens liens, les fiches des mineurs et l’absence d’erreurs répétées. Ne pas rétablir isolément l’ancien compteur de vues une fois les nouveaux témoins écrits.
4. **Tester les clients.** Utiliser deux comptes successifs sur le même téléphone, une connexion instable et deux joueurs visant la dernière place. Contrôler le portail sur plusieurs pages, le site avec et sans JavaScript et la réception réelle sur Android et iOS.
5. **Décider de la conversion séparément.** Vérifier l’adoption des versions compatibles, compter les anciennes listes, puis contrôler chaque lot avant de poursuivre. Ne jamais recopier une liste privée vers une fiche publique pour revenir en arrière.

## Traçabilité locale

Les suites existantes et enrichies ont validé 1 287 tests mobiles, 389 tests portail, 139 tests Functions, 266 contrôles Firestore, 83 contrôles Storage et 105 régressions sur émulateurs. Les règles de transition et les trois scripts complémentaires de l’audit passent également. Compilation TypeScript, lint, contrat inter-dépôts strict, vérification des secrets suivis et contrôle des différences Git réussis. L’analyse Flutter conserve 125 informations sur le mobile et 60 sur le portail, sans erreur ni avertissement.

Le manifeste `artifacts/corrections-2026-12-14-sha256.json` recense 459 empreintes des deux dépôts, dont les 448 références du contrôle initial. Les journaux de cette passe portent le préfixe `artifacts/corrections-`. Conserver les fichiers nécessaires des deux dépôts lors de la préparation de version, notamment les nouveaux fichiers encore non suivis. Les deux commits actuels ne suffisent pas à reproduire le lot.
