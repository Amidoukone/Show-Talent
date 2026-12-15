# Adfoot 1.2.0+69 — contrôle du 14 décembre 2026

Cette passe complète [la mise en service du 13 décembre](production-adfoot-1.2.0-69.md).
Elle conserve les versions des applications, les dépendances et le réglage
existant de la migration des candidatures.

## Décisions de visibilité

- Un joueur géré attend sa première validation avant toute diffusion publique.
  L’archivage reste prioritaire si les autres marqueurs sont en retard.
- Le refus explicite d’une vidéo prime sur une ancienne date de consentement.
  Le calcul de l’audience, la modération, les interactions et la page de
  partage utilisent la même décision de consentement. Les règles contrôlent
  aussi les accès directs aux documents et aux fichiers.
- Une fiche masquée ne prouve aucune publication antérieure. Une deuxième
  synchronisation doit conserver le retrait et la date de la première écriture.
- La page de partage réutilise le profil déjà lu. La synchronisation charge
  uniquement les champs nécessaires des vidéos, conversations et interlocuteurs.
  Un profil public inchangé ne déclenche plus de réécriture systématique.

## Résultats avant production

| Contrôle | Résultat |
| --- | --- |
| Mobile et portail | 1 282 et 388 tests réussis. Contrat strict validé. Les 124 et 60 dépréciations restent planifiées après publication. |
| Serveur et outils | Compilation et lint réussis. 138 tests passés. Contrôle des secrets suivis réussi. |
| Émulateurs | 266 tests Firestore, 83 tests Storage et 105 régressions réussis. Règles de transition validées. |
| Staging | 30 fonctions mises à jour. 93 actives. Règles conformes, 63 index prêts et deux politiques d’expiration actives. |
| Données de staging | Six fiches anciennes complétées, trois fiches de retrait créées. Deuxième simulation vide. Aucun écart sur les 15 profils internes, 13 projections, 4 vidéos et 2 conversations. |
| Recette de staging | Un club temporaire a soumis un dossier incomplet puis un dossier valide, rejoué la création et la correction, et retiré le joueur deux fois. Liste et retrait vérifiés, données temporaires supprimées. |

Les 32 requêtes observées pendant cette recette incluent 31 réponses 200
et une réponse 400 compatible avec le refus attendu du dossier incomplet.
Le test côté client a bien reçu `invalid-argument`. Le contrôle a aussi
vérifié trois joueurs gérés et sept déclarations déjà présents en staging.
La validation administrative et les protections vidéo ont été exercées
avec les émulateurs.

## Intervention en production

Le premier examen des journaux a isolé six erreurs de quota lors du
déploiement du 13 décembre à 23 h 48 UTC. Les six opérations concernaient
la mise à jour de fonctions. Les services concernés ont ensuite été
confirmés actifs. Entre 23 h 53 et 0 h 13 UTC, aucune erreur serveur
n’a été relevée sur les 33 requêtes enregistrées.

Le 14 décembre entre 0 h 30 et 0 h 33 UTC, les 30 mises à jour ciblées
ont réussi. Les empreintes Firestore et Storage correspondent à celles
validées en staging. Les 63 index sont prêts et les deux politiques
d’expiration actives.

Une transaction a ajouté `profileState`, `isManagedProfile` et
`updatedAt` à six fiches existantes. Elle a créé un document minimal
`withheld` sans messagerie pour le septième profil. Le compte demeure
masqué. La seconde simulation a proposé zéro écriture. La comparaison
des sept profils, deux vidéos et trois conversations a confirmé les
audiences attendues. Un seul compte possède des privilèges administrateur,
en accord avec Firestore. Aucun joueur géré n’était présent en production.
Les huit documents de suivi sont toujours présents. Aucun ancien tableau de
suivi, jeton FCM historique ou ancien lien de CV n’a été trouvé.

## Observation après intervention

Les 93 fonctions sont actives dans `europe-west1`. Les 51 comparaisons de
fichiers du site et du portail ont réussi. Les deux vidéos conservent un
mode de lecture cohérent avec les sources présentes.

Du 13 décembre à 23 h 53 UTC au 14 décembre à 0 h 34 UTC, Cloud Run a
enregistré 71 requêtes. Les 65 réponses 200 et les six réponses 404 pour
des liens volontairement invalides couvrent tout le trafic de la période.
Aucune erreur serveur ni autre alerte de niveau WARNING ou supérieur
n’a été constatée dans les journaux Cloud Run et Cloud Functions consultés.

La médiane est de 155 ms et le 95e percentile de 4,4 s. Les sept requêtes
d’au moins deux secondes concernent quatre contrôles de liens invalides et
trois tâches planifiées. Cet échantillon ne permet pas d’estimer le temps
de réponse perçu sur téléphone en charge. Les courriels, les notifications
sur appareil et la publication mobile restent hors de cette passe.

Le manifeste local `artifacts/dec14-source-sha256.json` contient les
empreintes de 448 fichiers et les noms des 30 fonctions. Les sources
contiennent toujours des modifications locales non commitées. Conserver le
manifeste de décembre et le manifeste initial du build 69 séparément.

## Contrôles reproductibles

Compiler les fonctions avant de comparer les données. Les outils lisent le
code compilé dans `functions/lib`. Les commandes suivantes utilisent le
compte de service du projet indiqué et ne modifient aucune donnée en ligne.

```powershell
npm.cmd --prefix functions run build
npm.cmd --prefix functions test
node scripts/prepare-release-candidate.mjs --environment production --credentials $cleProduction
node scripts/check-managed-player-consistency.mjs adfoot-production $cleProduction
node scripts/audit_admin_claims.mjs --service-account $cleProduction
npm.cmd run backend:parity:check:production
node scripts/check-production-runtime.mjs $debutUtc --firebase-cli-auth production
```

Le contrôle des droits rapproche les rôles Firestore et les privilèges
Auth dans les deux sens. Une page de journaux incomplète, une erreur
serveur ou une entrée de gravité ERROR invalide le contrôle d’exploitation.
Vérifier le volume et les codes HTTP même si la commande réussit. Un trafic
nul ne démontre aucun parcours. Les sondes de liens invalides attendent 404.

La migration ponctuelle `scripts/repair-profile-metadata.mjs` simule par
défaut. Elle refuse toute divergence de contenu ou de volume hors des cas
prévus. Elle ne crée jamais de fiche publiée. En cas d’écart ultérieur,
recalculer la visibilité à partir de l’état actuel du compte, de la date de
naissance privée et des consentements avant toute intervention. Ne jamais
réactiver une fiche en restaurant des données anciennes sans ce contrôle.
