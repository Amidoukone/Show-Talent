# Adfoot 1.2.0+69 — mise en service du 13 décembre 2026

La [recette Android de staging](recette-adfoot-1.2.0.md) a été validée sur
téléphone par le responsable du projet. Le déploiement concerne Firebase,
le [site public](https://adfoot.org) et le [portail](https://adfoot-admin.web.app).
Le bundle Android est préparé localement. Aucun envoi aux stores ou à
TestFlight n’a été effectué.

Le [contrôle complémentaire du 14 décembre](controle-production-2026-12-14.md)
documente la mise à jour ultérieure du serveur, des règles et des fiches
publiques. Le bundle mobile reste identique.

## Contrôles de production

| Surface | Résultat observé |
| --- | --- |
| Données | Sauvegarde relue avant la transaction. Seuls les anciens tableaux vides des cinq profils identifiés ont été retirés. Sept comptes et huit documents de suivi avant et après. Aucun joueur géré présent lors du contrôle. |
| Fonctions | 85 mises à jour et huit créations. Les 93 fonctions attendues sont actives dans `europe-west1`. Le contrôle de la maintenance planifiée passe. |
| Accès | Règles Firestore et Storage identiques aux sources. Les 63 index sont prêts et les deux politiques d’expiration actives. |
| Compatibilité | La conversion des inscriptions privées reste désactivée. Conserver ce réglage jusqu’à la décision d’adoption des nouvelles versions mobiles. |
| Hébergement | 51 comparaisons de fichiers conformes sur les trois domaines publics et le portail. Les routes de récupération et de vérification répondent. Les liens invalides vers vidéos, CV et passeports ainsi que le brouillon juridique renvoient 404. |
| Authentification et vidéo | Contrôles de configuration et des points d’entrée Android et iOS réussis. Aucune divergence de mode de lecture sur les deux vidéos examinées. |

Le scénario fonctionnel complet avec un club temporaire a été exécuté en
staging. Les contrôles effectués en production après publication sont des
lectures. Ils ne valident ni la réception d’un courriel d’invitation ni la
livraison de notifications sur un appareil physique.

## Traçabilité locale

- Le bundle `artifacts/android/adfoot-production-20261213T234645Z.aab`
  porte le paquet `org.adfoot.app`, la version `1.2.0` et le code `69`.
  Play Integrity est activé. Le contrôle de contenu et la validation
  `bundletool` passent. Les 538 fichiers signés ont le même certificat
  d’envoi que le précédent bundle de référence.
- SHA-256 du bundle `BF32544E76218EF34AB342CD18E5FE19B91DACC1AB029436AB65BA0B8116AB70`.
- Le manifeste local `artifacts/prod69-source-sha256.json` recense 439
  fichiers des deux dépôts. Le déploiement inclut des changements locaux
  non commités. Le commit mobile `e5c2fa5` seul ne reproduit pas ce lot.
- La sauvegarde des champs retirés se trouve dans `artifacts/repair-69/`.
  Les règles précédentes se trouvent dans `artifacts/deployed-rules/adfoot-production/`.
  Conserver ces sauvegardes hors de Git. En cas d’incident, vérifier les
  versions des documents avant toute restauration et préserver les
  retraits de consentement enregistrés entre-temps.

## Avant diffusion mobile

- [ ] Vérifier le numéro disponible sur toutes les pistes et soumissions
  en cours des consoles. La référence locale date du 30 novembre.
- [ ] Tester le paquet Android de production via une piste interne approuvée,
  notamment la mise à jour depuis la version du store, les liens de compte,
  les notifications et les autorisations vidéo.
- [ ] Sur macOS, générer et contrôler `ios/Podfile.lock`, produire et vérifier
  l’IPA signée et valider les liens associés et APNs sur un iPhone.
- [ ] Décider séparément de la publication et de l’activation de la migration
  des inscriptions. Les mises à jour des API et dépendances restent prévues
  après publication.
