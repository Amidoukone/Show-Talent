# Corrections de l’audit avant déploiement — 19 novembre 2026

Dernier état de la vérification : [sixième passe de cohérence, 20 novembre 2026](audit-coherence-sixieme-passe-2026-11-20.md). Les résultats historiques ci-dessous sont conservés.

Une [deuxième passe de cohérence](audit-coherence-seconde-passe-2026-11-19.md) complète ce lot et consigne les corrections supplémentaires et les vérifications les plus récentes. Les résultats ci-dessous décrivent la première passe.

Le lot décrit dans [l’audit initial](audit-preproduction-2026-11-19.md) a été corrigé dans les dépôts mobile/backend/site et admin. Les changements sont locaux, non déployés et non poussés. Le candidat mobile est **1.1.1+60**, après les références distribuées communiquées : Android **1.1.0 (58)** et iOS **1.1.0 (59)**.

**État : vérifications locales réussies ; recette staging et appareils à effectuer avant publication.** Ce rapport ne certifie pas le comportement d’un binaire qui n’a pas encore été construit et installé.

## Corrections par constat

| Audit | Correction appliquée |
| --- | --- |
| A01 | Le cœur de provisionnement distingue la réponse club de la réponse admin. Aucun lien de définition du mot de passe ou de vérification n’est renvoyé au club. Le cœur refuse aussi de mettre à jour un compte existant pour un acteur club, même si une course contourne la recherche initiale d’adresse. Un échec d’envoi n’est plus annoncé comme une invitation partie. |
| A02 | Le serveur refuse un consentement parental fourni par un acteur club, avant création du compte. Un mineur déclaré sans consentement reste en attente ; seules les opérations administratives peuvent approuver sa fiche et ses médias. |
| A03 | La synchronisation d’un club ne modifie plus l’audience d’un joueur qu’il filme. Storage et la page publique de partage vérifient le sujet `playerUid`, avec repli sur l’auteur pour les vidéos historiques. Les fichiers en attente sont lisibles par les parties autorisées, pas anonymement. |
| A04 | Purge et suppression réunissent les vidéos dont le compte est auteur ou sujet et dédupliquent leurs références. La suppression de compte traite les nouveaux rattachements, les objets d’identité et les tâches de conservation des pièces. La fermeture d’un club retire une affiliation uniquement si son identifiant correspond au lien concerné. |
| A05 | Les règles autorisent explicitement les listes du propriétaire et conservent les requêtes des anciens clients joueurs. Les listes publiques du nouveau client prouvent leur audience par `publicFeedVisible`. Les recruteurs vérifiés gardent l’accès autorisé aux fiches de mineurs ; une fiche de mineur masquée reste refusée. Deux index composites supplémentaires sont déclarés. |
| A06 | Miniature et finalisation relisent la session serveur, son propriétaire et le joueur sujet. Elles recontrôlent le rattachement confirmé, l’habilitation du club et l’éligibilité du joueur, au lieu d’exiger à tort le rôle joueur du déposant. |
| A07 | Le cache conserve `playerUid` et `ownerUid`, à la réservation et après réponse du serveur. La réutilisation exige le même fichier, le même compte et le même sujet. Une session historique sans propriétaire identifié n’est pas réutilisée ; une déconnexion ne permet pas de reprendre son URL signée. |
| A08 | La clôture transactionnelle ne retire `clubAffiliation` et `currentClubName` que si le `linkId` courant correspond au lien clos. Fermer une simple proposition ne touche pas une autre affiliation. |
| A09 | Proposition, confirmation, contestation et clôture relisent leurs états dans des transactions. Les propositions concurrentes sont sérialisées sur le joueur ; une confirmation refuse une autre affiliation active. La cascade de révocation relit aussi chaque lien et l’affiliation courante avant d’écrire. |
| A10 | La confirmation compare les faits réellement appliqués au profil. Si elle change des faits sensibles sur un profil vérifié, elle remet le badge en attente avec sa trace d’invalidation. |
| A11 | La confirmation recontrôle le droit du club et la référence d’accord applicable. Une ancienne contestation ne devient pas une nouvelle affiliation après révocation ou changement d’accord. Les déclarations administratives sont identifiées explicitement côté serveur. |
| A12 | Un objet de justificatif ne peut être créé que s’il n’existe pas déjà. Il n’est ni réinscriptible ni supprimable par le titulaire ; remplacement et conservation passent par le serveur. Cette protection s’applique dès le dépôt, pour empêcher aussi une substitution pendant l’examen. |
| A13 | Le portail mémorise la référence de la pièce effectivement ouverte et la transmet comme `expectedFileUrl`. Un verdict exige cette référence, vérifie l’existence du fichier et compare l’état courant dans une transaction. Une pièce remplacée pendant l’examen doit être ouverte et examinée à nouveau. |
| A14 | Une tâche déterministe de conservation existe par fichier. Les verdicts mettent à jour cette tâche dans la même transaction que le dossier. La purge revendique la tâche après relecture de son échéance ; un examen ne peut approuver un fichier déjà revendiqué pour destruction. |
| A15 | L’approbation compte les vidéos publiques du joueur sujet, y compris celles déposées par le club, au lieu de partager le plafond entre tout l’effectif. Le consentement et l’éligibilité du sujet sont revérifiés dans la transaction d’approbation. |
| A16 | Le nettoyage relit le document actuel, écrit son patch et son signalement dans une transaction. Un événement ancien ne réinstalle plus un ancien texte, et un signalement ne peut plus être perdu entre deux écritures séparées. |
| A17 | Le nettoyage couvre les valeurs des noms d’auteur et les textes imbriqués publiés. Les règles refusent les coordonnées usuelles avant qu’une écriture cliente d’offre/événement devienne publique. Les saisons et les montants de rémunération légitimes restent acceptés. Le contrôle n’a pas vocation à interpréter toutes les formulations humaines possibles ; les numéros écrits en lettres restent notamment du ressort de la modération. |
| A18 | Les nouveaux comptes portent un marqueur serveur de soumission requise ; la provenance club est exclue du rattrapage historique. Une projection historique existante est maintenue dans la transaction de sa première synchronisation, sans attendre le planificateur. Les migrations n’avancent plus leur page et ne se déclarent plus terminées si un document a échoué. Le rattrapage de soumission relit chaque compte avant de l’estampiller. |
| A19 | La fiche du joueur expose son affiliation active et une commande de départ avec confirmation. Le flux serveur retire ensuite le lien et actualise la fiche. |
| A20 | Les erreurs de callables sont converties en réponses affichables ; les écrans capturent aussi leurs exceptions. Les flux présentent un état d’échec avec relance. Le sélecteur distingue erreur et résultat vide, et ignore les réponses de recherches dépassées. Les deux flux de signalements admin conservent des états d’erreur distincts. |
| A21 | Le joueur ouvre une prévisualisation privée avant que l’acceptation soit proposée. Le serveur refuse une acceptation tant que le dépôt n’est pas finalisé et optimisé. Un refus remet une vidéo publiée en attente et privée ; refus et approbation sont transactionnels. |
| A22 | Les valeurs par défaut de l’outil d’activation correspondent aux CGU **1.3, 20 novembre 2026**. Les textes FR/EN décrivent la création par club habilité et la remise personnelle du lien d’invitation au joueur. La configuration distante n’a pas été activée pendant les corrections. |
| A23 | Le candidat passe à **1.1.1+60**. Un contrôle compare réellement version et build à une référence publiée versionnée, et est raccordé aux contrôles Android/iOS et au workflow de production iOS. Les témoins de contenu AAB sont relus pour 60 et incluent les nouvelles actions de départ du club et de prévisualisation. Les éventuels numéros déjà téléversés sans publication restent à vérifier dans les consoles avant soumission. |

## Vérifications finales

| Contrôle | Résultat | Journal local |
| --- | --- | --- |
| Flutter mobile, suite entière | **1 176 réussis** | `artifacts/correction-2026-11-19-mobile-tests.log` |
| Flutter admin, suite entière | **293 réussis** | `artifacts/correction-2026-11-19-admin-tests.log` |
| Backend Node, suite configurée | **96 réussis** | `artifacts/correction-2026-11-19-functions-tests.log` |
| TypeScript et ESLint backend | Réussis | `artifacts/correction-2026-11-19-functions-lint.log` et compilation préalable aux suites |
| Firestore, règles et intégrations existantes | **182/182** | `artifacts/correction-2026-11-19-rules.log` |
| Storage, règles | **65/65** | Même journal |
| Scénarios comportementaux ajoutés | **24/24** | Même journal, après les deux suites ci-dessus |
| Analyse mobile | **0 erreur, 0 warning, 115 infos de dépréciation** | `artifacts/correction-2026-11-19-mobile-analyze.log` |
| Analyse admin | **0 erreur, 0 warning, 51 infos de dépréciation** | `artifacts/correction-2026-11-19-admin-analyze.log` |
| Contrat admin/mobile strict | Conforme | `artifacts/correction-2026-11-19-contract.log` |
| Encodage des sources livrables | **349 fichiers, aucun signalement** | `artifacts/correction-2026-11-19-encoding.log` |
| Version du candidat | **1.1.1+60**, supérieure aux deux références publiées | `npm run release:version:check` |
| Espaces et liens de travail Git | `git diff --check` réussi dans les deux dépôts | Contrôle local |

Les analyses emploient `--no-fatal-infos`, comme la CI existante. Les dépréciations Material/Cupertino restent présentes ; elles ne sont pas comptées comme des erreurs applicatives corrigées.

Les quatre nouveaux tests Flutter vérifient le retour visible et la relance d’un flux en erreur, la sortie d’un club après confirmation, l’impossibilité d’accepter une vidéo avant prévisualisation et la non-réutilisation d’une session signée après déconnexion. Les fixtures de vidéos utilisent maintenant leur vrai marqueur d’audience.

Le script historique de reproduction de l’audit est conservé comme preuve de l’état initial. Il attend volontairement les anciens défauts et n’est pas une suite de validation du candidat corrigé. La suite correcte est [predeployment-regressions.integration.mjs](../test/rules/predeployment-regressions.integration.mjs), intégrée à `npm run rules:test:all` et donc au job CI des règles.

## Compatibilité et livraison

Le serveur conserve le repli `playerUid → uid` pour les vidéos historiques et les formes de requêtes des applications déjà installées. Les comptes historiques qui avaient une projection ne dépendent pas d’un nouveau geste disponible seulement dans le prochain build. Les callables de provisionnement administratif conservent leur réponse administrative ; la réponse restreinte concerne les acteurs clubs.

L’examen des nouveaux justificatifs exige en revanche le portail corrigé : il faut livrer ce portail avec le backend correspondant. Les changements d’administration se trouvent dans le dépôt voisin `WEB/Show_talent_web`, sur cinq fichiers, dont un fichier de tests. Le contrat de `expectedFileUrl` est consigné dans [shared-backend-contract.md](shared-backend-contract.md).

Ordre à respecter pour la recette :

1. Préparer ensemble les sources backend, règles, index, mobile et portail corrigés. Les index supplémentaires doivent être prêts avant d’utiliser les nouvelles requêtes sur un vrai projet.
2. Sur staging, exécuter les migrations corrigées avec suivi des pages et des échecs. Vérifier les états historiques, les nouveaux comptes non soumis et les mineurs avant et après les premiers passages des planificateurs.
3. Exécuter les parcours avec Android 58 et iOS 59 encore installés, puis avec le nouveau candidat : invitation réelle, rattachement, contestation, départ, dépôt et reprise vidéo, aperçu, consentement, modération, justificatif remplacé pendant examen et retrait parental.
4. Vérifier les erreurs réseau, le passage en arrière-plan, les autorisations caméra/photothèque, les courriels et les notifications sur appareils. Les tests locaux ne remplacent pas ces contrôles.
5. Construire de nouveaux AAB et IPA, contrôler signature, numéro et contenu, puis valider par les pistes de test des stores. Aucun AAB/IPA de ce candidat n’est attesté par ce rapport.
6. Vérifier les pages juridiques réellement servies, puis faire correspondre la version requise à ces pages à la date décidée. Ne pas activer une acceptation distante sur une page non publiée.

Les règles/index/configurations actuellement en production n’ont pas été comparés ou modifiés pendant ces corrections. Aucun déploiement, aucune migration distante et aucune publication dans les stores n’ont été effectués. L’étape suivante est la recette coordonnée sur staging, avec conservation des preuves et possibilité de retour à une version de backend compatible.
