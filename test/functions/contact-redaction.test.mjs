import test from 'node:test';
import assert from 'node:assert/strict';

import {
  findContactLeakFields,
  redactProjectionFreeText,
  scanFreeText,
} from '../../functions/lib/contact_redaction.js';

/**
 * Les faux positifs comptent autant que les detections.
 *
 * Une biographie de joueur est faite de chiffres : saisons, buts, taille,
 * poids, categories, formations. Un controle qui mord sur ce vocabulaire-la
 * serait retire du produit en une semaine, et la fuite resterait ouverte.
 * C'est pourquoi ce fichier teste d'abord ce qui doit passer.
 */
test('le vocabulaire chiffre du football passe intact', () => {
  const innocents = [
    'Attaquant, 12 buts en 2023',
    'Saison 2022-2023 : 24 matchs, 8 passes decisives',
    'Saison 2022/2023 avec la reserve',
    'Saison 2022-23, promu en D1',
    '180 cm, 75 kg, pied droit',
    'Formation en 4-3-3, parfois 3-5-2',
    'Capitaine des U17 depuis 2024',
    'Ne en 2003 a Bamako',
    'Player at Real Madrid academy',
    'Played at Bamako. Very fast winger',
    'Trial at stadium. Bring boots',
    'Formation. Venez nombreux',
    'Contrat pro. Club de Bamako',
    'Championnat national. Venez nombreux',
    'Joueur au Stade Malien de Bamako',
    '3 selections en equipe nationale U20',
  ];

  for (const value of innocents) {
    const result = scanFreeText(value);
    assert.equal(
      result.redacted,
      false,
      `faux positif sur : ${value} -> ${result.cleaned}`,
    );
    assert.equal(result.cleaned, value);
  }
});

test('un numero de telephone est retire quelle que soit son ecriture', () => {
  const numbers = [
    'Contactez moi au 76123456',
    'Appelez le 76 12 34 56',
    'Mon numero : 76.12.34.56',
    'Tel 76-12-34-56',
    'Joignable au +223 76 12 34 56',
    'Appel (+223) 76123456',
    '0022376123456',
    'Whatsapp 76 12 34 56',
    'wa.me/22376123456',
  ];

  for (const value of numbers) {
    const result = scanFreeText(value);
    assert.equal(result.redacted, true, `non detecte : ${value}`);
    assert.ok(
      !/\d{7}/.test(result.cleaned.replace(/[\s.\-()/+]/g, '')),
      `numero encore lisible : ${value} -> ${result.cleaned}`,
    );
  }
});

test('une adresse e-mail est retiree, obfusquee ou non', () => {
  const emails = [
    'Ecrivez a moussa.diarra@gmail.com',
    'contact : moussa2024@yahoo.fr',
    'moussa (at) gmail.com',
    'moussa [at] gmail.com',
    'moussa arobase gmail point com',
    'moussa at gmail dot com',
    'moussa (at) gmail (dot) com',
    'moussa at gmail . com',
  ];

  for (const value of emails) {
    const result = scanFreeText(value);
    assert.equal(result.redacted, true, `non detecte : ${value}`);
    assert.ok(
      !result.cleaned.includes('@'),
      `arobase subsistante : ${result.cleaned}`,
    );
    assert.ok(
      !/gmail|yahoo/i.test(result.cleaned),
      `domaine subsistant : ${value} -> ${result.cleaned}`,
    );
  }
});

test('le texte utile survit au retrait', () => {
  const result = scanFreeText(
    'Attaquant rapide, 12 buts en 2023. Appelez le 76 12 34 56 svp',
  );
  assert.equal(result.redacted, true);
  assert.ok(result.cleaned.startsWith('Attaquant rapide, 12 buts en 2023.'));
  assert.ok(result.cleaned.includes('svp'));
  assert.ok(!result.cleaned.includes('76'));
});

test('une saison voisine d un numero reste une saison', () => {
  const result = scanFreeText('Saison 2022-2023, tel 76123456');
  assert.equal(result.redacted, true);
  assert.ok(
    result.cleaned.includes('2022-2023'),
    `saison perdue : ${result.cleaned}`,
  );
  assert.ok(!result.cleaned.includes('76123456'));
});

test('une date de naissance complete ne se publie pas par la biographie', () => {
  // Le produit ne publie que birthYear, precisement pour ne pas exposer une
  // date complete. La laisser passer par le texte libre annulerait ce choix.
  const result = scanFreeText('Ne le 12/03/2003 a Segou');
  assert.equal(result.redacted, true);
  assert.ok(!result.cleaned.includes('12/03/2003'));
  assert.ok(result.cleaned.includes('Segou'));
});

test('un numero seme de caracteres invisibles est quand meme vu', () => {
  // L'evasion est gratuite et efficace : le numero s'affiche normalement, et
  // aucun separateur reconnu ne relie ses chiffres. Le retrait des caracteres
  // invisibles se fait donc avant toute analyse, avec la meme definition que
  // celle des notifications.
  const zeroWidth = String.fromCharCode(0x200b);
  const bidi = String.fromCharCode(0x202e);
  const wordJoiner = String.fromCharCode(0x2060);
  const bom = String.fromCharCode(0xfeff);
  const softHyphen = String.fromCharCode(0x00ad);

  for (const invisible of [zeroWidth, bidi, wordJoiner, bom, softHyphen]) {
    const value = `Tel 76${invisible}12${invisible}34${invisible}56`;
    const result = scanFreeText(value);
    assert.equal(result.redacted, true, `non detecte avec ${invisible.charCodeAt(0).toString(16)}`);
    assert.ok(!/\d/.test(result.cleaned), `chiffres restants : ${result.cleaned}`);
  }
});

test('les valeurs non textuelles traversent sans dommage', () => {
  assert.deepEqual(scanFreeText(undefined), {cleaned: '', redacted: false});
  assert.deepEqual(scanFreeText(null), {cleaned: '', redacted: false});
  assert.deepEqual(scanFreeText(42), {cleaned: '', redacted: false});
  assert.deepEqual(scanFreeText(''), {cleaned: '', redacted: false});
});

test('les cles imbriquees arbitraires (*Url/*Id), langues et licences sont controlees', () => {
  const projection = {
    uid: 'player-leak',
    nom: 'Moussa Diarra',
    languages: ['Francais', 'WhatsApp 76123456'],
    agentLicenceNumber: 'FIFA-202600123',
    clubFederationId: 'contact@club.ml',
    playerProfile: {
      contactUrl: 'wa.me/22507010203',
      phoneId: '76 12 34 56',
      status: 'active',
    },
  };
  const redacted = redactProjectionFreeText(projection);
  assert.equal(projection.agentLicenceNumber, 'FIFA-202600123');
  assert.equal('clubFederationId' in projection, false);
  assert.equal(projection.playerProfile.status, 'active');
  assert.ok(!projection.playerProfile.contactUrl.includes('wa.me'));
  assert.ok(!projection.playerProfile.phoneId.includes('76'));
  assert.ok(redacted.includes('clubFederationId'));
  assert.ok(redacted.includes('languages.1'));
  assert.ok(redacted.includes('playerProfile.contactUrl'));
  assert.ok(redacted.includes('playerProfile.phoneId'));
});

test('la projection est expurgee champ par champ', () => {
  const projection = {
    uid: 'player-1',
    nom: 'Moussa Diarra',
    bio: 'Attaquant. Tel 76 12 34 56',
    team: 'Stade Malien',
    city: 'Bamako',
    positionCodes: ['ST'],
  };

  const redacted = redactProjectionFreeText(projection);

  assert.deepEqual(redacted, ['bio']);
  // Le mot « Tel » survit, et c'est voulu : seule la charge utile part. Retirer
  // les mots d'annonce demanderait une liste de mots-cles qui mordrait sur du
  // texte legitime, pour un gain nul puisque sans numero ils n'annoncent rien.
  // Ce residu est par ailleurs assez visible pour que la file de moderation,
  // alimentee par le signalement, le fasse nettoyer.
  assert.equal(projection.bio, 'Attaquant. Tel');
  assert.equal(projection.nom, 'Moussa Diarra');
  assert.equal(projection.team, 'Stade Malien');
  assert.deepEqual(projection.positionCodes, ['ST']);
});

test('un champ vide apres retrait est retire plutot que vide', () => {
  // Publier une chaine vide la ou le client attend parfois une absence
  // creerait un etat que personne n'a prevu. Le signalement porte
  // l'information utile a l'administration.
  const projection = {uid: 'player-2', nom: 'Moussa', bio: '76 12 34 56'};
  const redacted = redactProjectionFreeText(projection);

  assert.deepEqual(redacted, ['bio']);
  assert.ok(!Object.prototype.hasOwnProperty.call(projection, 'bio'));
});

test('le signalement nomme les champs du document interne', () => {
  const source = {
    nom: 'Moussa Diarra',
    bio: 'Appelez le 76123456',
    entreprise: 'Ecrivez a scout@club.com',
    city: 'Bamako',
  };

  assert.deepEqual(findContactLeakFields(source), ['bio', 'entreprise']);
  assert.deepEqual(findContactLeakFields({nom: 'Moussa Diarra'}), []);
});
