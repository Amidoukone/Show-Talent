import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import test from 'node:test';

const require = createRequire(import.meta.url);
const {
  EMBEDDED_OWNER_KEYS,
  contactLeakReportId,
  redactOpportunity,
} = require('../../functions/lib/opportunity_redaction.js');

test('un numero dans une description d offre ne survit pas', () => {
  const {patch, flaggedFields, originals} = redactOpportunity({
    titre: 'Attaquant recherche',
    description: 'Essais lundi. Appelez le 76 12 34 56.',
    recruteur: {uid: 'club-1', nom: 'AS Bamako'},
  }, 'offer');

  assert.deepEqual(flaggedFields, ['description']);
  assert.equal(patch.description.includes('76'), false);
  assert.equal(patch.description, 'Essais lundi. Appelez le');
  assert.equal(originals.description.includes('76 12 34 56'), true);
});

test('une adresse dans un lieu d evenement ne survit pas non plus', () => {
  const {patch, flaggedFields} = redactOpportunity({
    titre: 'Detection U17',
    description: 'Inscriptions sur place.',
    lieu: 'Stade Modibo Keita, contact@club.ml',
    organisateur: {uid: 'club-1'},
  }, 'event');

  assert.deepEqual(flaggedFields, ['lieu']);
  assert.equal(patch.lieu, 'Stade Modibo Keita');
});

test('un texte propre ne produit aucune ecriture', () => {
  // La garde qui empeche le declencheur de se rappeler lui-meme : sans patch,
  // l'appelant n'ecrit pas, et il n'y a pas de second tour.
  const resultat = redactOpportunity({
    titre: 'Milieu defensif recherche',
    description: 'Saison 2025-2026, categorie U19, essai le 12 janvier.',
    localisation: 'Bamako',
    recruteur: {uid: 'club-1', nom: 'AS Bamako', role: 'club'},
  }, 'offer');

  assert.deepEqual(resultat.patch, {});
  assert.deepEqual(resultat.flaggedFields, []);
});

test('une saison n est pas lue comme un numero', () => {
  const {flaggedFields} = redactOpportunity({
    description: 'Bilan 2022-2023 et 2023-2024 du centre de formation.',
  }, 'offer');

  assert.deepEqual(flaggedFields, []);
});

test('le bloc du recruteur perd les cles hors liste blanche', () => {
  // Le cas majoritaire du nettoyage : un document ecrit avant que les
  // coordonnees quittent le profil porte encore l'adresse e-mail de son
  // auteur, recopiee a la publication.
  const {patch, flaggedFields, originals} = redactOpportunity({
    description: 'Offre propre.',
    recruteur: {
      uid: 'club-1',
      nom: 'AS Bamako',
      role: 'club',
      email: 'contact@asbamako.ml',
      phone: '76123456',
    },
  }, 'offer');

  assert.deepEqual(flaggedFields, ['recruteur.email', 'recruteur.phone']);
  assert.deepEqual(patch.recruteur, {
    uid: 'club-1',
    nom: 'AS Bamako',
    role: 'club',
  });
  assert.equal(originals['recruteur.email'], 'contact@asbamako.ml');
});

test('une cle inventee est retiree comme les deux connues', () => {
  // Une liste blanche, et non l'interdiction de `email` et `phone` nommement.
  const {patch, flaggedFields} = redactOpportunity({
    organisateur: {uid: 'club-1', whatsapp: '+223 76 12 34 56'},
  }, 'event');

  assert.deepEqual(flaggedFields, ['organisateur.whatsapp']);
  assert.deepEqual(patch.organisateur, {uid: 'club-1'});
});

test('un bloc d auteur conforme n est pas reecrit', () => {
  const block = {};
  for (const key of EMBEDDED_OWNER_KEYS) block[key] = 'x';
  const {patch, flaggedFields} = redactOpportunity(
    {recruteur: block},
    'offer',
  );

  assert.deepEqual(flaggedFields, []);
  assert.equal('recruteur' in patch, false);
});

test('le texte et le bloc sont traites dans la meme passe', () => {
  const {flaggedFields} = redactOpportunity({
    description: 'Ecrivez a recruteur arobase club point ml',
    localisation: 'Bamako, 76 12 34 56',
    recruteur: {uid: 'club-1', email: 'x@y.ml'},
  }, 'offer');

  assert.deepEqual(
    flaggedFields,
    ['description', 'localisation', 'recruteur.email'],
  );
});

test('un salaire a sept chiffres n est pas lu comme un numero', () => {
  // Le faux positif que l'exemption ferme : « 1 500 000 FCFA » compte sept
  // chiffres, soit le seuil telephonique, et c'est le champ dont la raison
  // d'etre est de porter un nombre. Sans exemption, le serveur viderait le
  // salaire et le formulaire parlerait de numero de telephone.
  const propre = redactOpportunity({
    remuneration: '1 500 000 FCFA par mois, logement inclus',
  }, 'offer');
  assert.deepEqual(propre.flaggedFields, []);

  // Les autres passes s'y appliquent toujours.
  const fuite = redactOpportunity({
    remuneration: 'A discuter, ecrivez a rh@club.ml',
  }, 'offer');
  assert.deepEqual(fuite.flaggedFields, ['remuneration']);
  assert.equal(fuite.patch.remuneration.includes('@'), false);

  // Et l'exemption ne vaut que pour ce champ.
  const description = redactOpportunity({
    description: 'Salaire 1 500 000 FCFA, appelez le 76 12 34 56.',
  }, 'offer');
  assert.deepEqual(description.flaggedFields, ['description']);
});

test('un signalement par document, pas un par ecriture', () => {
  // Une offre corrigee trois fois produit un signalement mis a jour, pas
  // trois lignes a trier.
  assert.equal(contactLeakReportId('offres', 'abc'), 'offres__abc');
  assert.notEqual(
    contactLeakReportId('offres', 'abc'),
    contactLeakReportId('events', 'abc'),
  );
});

test('la liste blanche porte les cles du mobile et pas les coordonnees', () => {
  for (const key of ['uid', 'nom', 'role', 'profileVerified']) {
    assert.equal(EMBEDDED_OWNER_KEYS.includes(key), true, key);
  }
  for (const key of ['email', 'phone', 'birthDate', 'membership']) {
    assert.equal(EMBEDDED_OWNER_KEYS.includes(key), false, key);
  }
});

test('les tags d evenement sont aussi expurges des coordonnees', () => {
  const dirty = redactOpportunity({
    titre: 'Detection U19',
    description: 'Essai technique au stade.',
    tags: ['U19', 'contact@club.ml', '76 12 34 56', 'Bamako'],
  }, 'event');

  assert.deepEqual(dirty.flaggedFields, ['tags']);
  assert.deepEqual(dirty.patch.tags, ['U19', 'Bamako']);

  const clean = redactOpportunity({
    titre: 'Detection U19',
    description: 'Essai technique au stade.',
    tags: ['U19', 'Bamako'],
  }, 'event');
  assert.deepEqual(clean.flaggedFields, []);
  assert.equal('tags' in clean.patch, false);
});
