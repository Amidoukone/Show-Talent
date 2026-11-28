/// Detection des coordonnees dans les champs libres, cote client.
///
/// Miroir de `functions/src/contact_redaction.ts`. Les deux copies existent
/// parce qu'elles ne font pas le meme travail : le serveur **expurge** avant de
/// publier, et c'est l'autorite ; ce fichier **refuse** a la saisie, et c'est
/// l'explication.
///
/// Sans ce controle, l'utilisateur saisit son numero, enregistre, et le voit
/// disparaitre de sa fiche publique sans un mot. Une disparition silencieuse
/// passe pour un bogue, et elle le reste jusqu'a ce que quelqu'un ecrive au
/// support. Un refus immediat qui dit quoi faire vaut mieux, et il ne peut pas
/// etre l'autorite : un client se contourne, la fonction serveur non.
///
/// Les deux copies derivent donc ensemble, et
/// `test/contact_redaction_parity_test.dart` echoue si l'une bouge seule.
///
/// Une divergence connue et assumee : Dart n'offre pas la normalisation Unicode
/// NFKC du serveur. Le repli est un pliage des chiffres pleine largeur, qui
/// couvre le cas reel ; une variante typographique plus exotique passerait ici
/// et serait expurgee cote serveur, donc silencieusement. C'est la seule
/// asymetrie, et elle va dans le sens sur : le client peut laisser passer, il
/// ne peut pas autoriser.
library;

/// Champs libres publies dont le texte est controle avant projection.
///
/// Identique a `CONTACT_SCANNED_FIELDS` cote serveur, verifie par le test de
/// parite. `performances` n'a aujourd'hui aucun champ de saisie, et reste dans
/// la liste parce que le serveur le scanne.
const contactScannedFields = <String>[
  'nom',
  'bio',
  'position',
  'performances',
  'clubActuel',
  'currentClubName',
  'nomClub',
  'ligue',
  'entreprise',
  'team',
  'city',
  'region',
];

/// Champs libres publies dont le texte est controle sans la passe sur les
/// chiffres.
///
/// Identique a `NON_DIGIT_CONTACT_SCANNED_FIELDS` cote serveur, verifie par
/// le test de parite. Les deux champs sont des identifiants officiels -- un
/// numero de licence, un numero d'affiliation -- dont la raison d'etre est
/// de porter des chiffres, comme `remuneration` pour les offres : la passe
/// sur les suites de chiffres y est desactivee, celle sur les mots-cles
/// (e-mail, whatsapp...) reste active.
const nonDigitContactScannedFields = <String>[
  'clubFederationId',
  'agentLicenceNumber',
];

/// Nombre de chiffres a partir duquel une suite devient un numero.
///
/// Huit est la longueur d'un mobile malien. Le seuil est pose a sept pour
/// attraper les saisies partielles et les numeros fixes courts, sans descendre
/// jusqu'a six ou les annees collees et les cotes commencent a mordre.
const contactPhoneMinDigits = 7;

/// Construit une plage de caracteres depuis ses points de code.
///
/// Comme `charRange` cote serveur, et pour la meme raison : aucun caractere
/// invisible ni typographique n'est ecrit en clair dans ce fichier. Un octet de
/// controle litteral rend le source illisible aux outils, et un tiret cadratin
/// ecrit tel quel finit par voyager dans du texte produit.
String _charRange(int startCodePoint, int endCodePointInclusive) {
  final buffer = StringBuffer();
  for (var code = startCodePoint; code <= endCodePointInclusive; code++) {
    buffer.writeCharCode(code);
  }
  return buffer.toString();
}

String _char(int codePoint) => String.fromCharCode(codePoint);

/// Caracteres invisibles, retires avant toute analyse.
///
/// Memes plages que `INVISIBLE_CHARACTERS` cote serveur. Sans ce passage, un
/// numero seme d'espaces de largeur nulle s'affiche comme un numero sans jamais
/// se lire comme tel : chaque chiffre est separe par un caractere qui
/// n'appartient a aucune classe de separateurs admise.
final RegExp _invisibleCharacters = RegExp(
  '['
  '${_charRange(0x00, 0x08)}'
  '${_charRange(0x0e, 0x1f)}'
  '${_charRange(0x7f, 0x9f)}'
  '${_char(0x00ad)}'
  '${_charRange(0x200b, 0x200f)}'
  '${_charRange(0x202a, 0x202e)}'
  '${_char(0x2060)}'
  '${_charRange(0x2066, 0x2069)}'
  '${_char(0xfeff)}'
  ']',
);

/// Suites d'annees, neutralisees avant l'analyse des chiffres.
///
/// « 2022-2023 » porte huit chiffres et serait lu comme un numero. Une saison
/// est precisement ce qu'une biographie de joueur contient, donc le faux
/// positif ne serait pas rare : il serait la regle.
final RegExp _yearRange = RegExp(
  r'\b(?:19|20)\d{2}\s*'
  '(?:[-${_char(0x2013)}${_char(0x2014)}/]'
  r'|\s+a\s+)\s*'
  r'(?:19|20)?\d{2}\b',
);

/// Suite de chiffres eventuellement ponctuee, candidate a etre un numero.
///
/// Les separateurs admis couvrent les ecritures reelles : « 76 12 34 56 »,
/// « 76.12.34.56 », « 76-12-34-56 », « (+223) 76123456 ». Le nombre de chiffres
/// est compte ensuite, la longueur de la suite ne decidant rien par elle-meme.
final RegExp _digitRun = RegExp(r'\(?\+?\d[\d\s.\-()/]{3,}\d');

/// Adresse e-mail sous sa forme ordinaire.
final RegExp _emailPlain = RegExp(
  r'[\w.%+-]+@[\w-]+(?:\.[\w-]+)+',
  caseSensitive: false,
);

/// Adresse e-mail dont l'arobase ou le point sont ecrits en mots.
///
/// Le separateur final est obligatoire, et c'est ce qui rend ce motif
/// utilisable : rendu optionnel, il faisait de « player at Real Madrid » une
/// adresse e-mail, et une biographie en anglais aurait ete refusee a chaque
/// phrase.
final RegExp _emailObfuscated = RegExp(
  r'[\w.%+\-]+'
  r'\s*(?:\(|\[)?\s*\b(?:at|arobase|arrobase)\b\s*(?:\)|\])?\s*'
  r'[\w\-]+'
  r'(?:\.(?!\s)|\s+\.\s+|\s*(?:\(|\[)?\s*\b(?:point|dot)\b\s*(?:\)|\])?\s*)'
  r'[a-z]{2,6}\b',
  caseSensitive: false,
);

/// Canaux de messagerie nommes.
///
/// Seul le nom du canal est retire, pas ce qui le suit : l'identifiant qui
/// l'accompagne est de toute facon une suite de chiffres, que la passe suivante
/// traite. Manger le mot d'apres couterait des phrases entieres pour ne rien
/// gagner.
final RegExp _messagingHandle = RegExp(
  r'\b(?:wa\.me|t\.me|whats?app|telegram|viber|imo)\b',
  caseSensitive: false,
);

/// Delimiteurs du marqueur qui met une saison de cote.
///
/// Zone a usage prive, et non des espaces : un index entoure d'espaces serait
/// indistinguable d'un nombre legitime du texte, et la restitution aurait
/// remplace « 5 buts » par le contenu de l'index 5, c'est-a-dire le plus
/// souvent par rien. La zone a usage prive n'apparait pas dans une saisie, et
/// aucune classe de separateurs admise par [_digitRun] ne la contient.
final String _markerOpen = _char(0xE000);
final String _markerClose = _char(0xE001);
final RegExp _markerPattern = RegExp('$_markerOpen(\\d+)$_markerClose');

/// Espaces consecutifs, espace insecable comprise.
final RegExp _repeatedSpaces = RegExp('[ \\t${_char(0x00a0)}]{2,}');
final RegExp _spaceBeforePunctuation = RegExp(r'\s+([,;.!?])');
final RegExp _edgePunctuation = RegExp(r'^[\s,;:.-]+|[\s,;:.-]+$');

const _asciiZero = 0x30;
const _asciiNine = 0x39;
const _fullWidthZero = 0xFF10;
const _fullWidthNine = 0xFF19;

/// Replie les chiffres pleine largeur sur leurs equivalents ASCII.
///
/// Le peu de NFKC dont ce controle a besoin.
String _foldFullWidthDigits(String value) {
  final buffer = StringBuffer();
  for (final rune in value.runes) {
    if (rune >= _fullWidthZero && rune <= _fullWidthNine) {
      buffer.writeCharCode(rune - _fullWidthZero + _asciiZero);
    } else {
      buffer.writeCharCode(rune);
    }
  }
  return buffer.toString();
}

String _normalize(String value) =>
    _foldFullWidthDigits(value.replaceAll(_invisibleCharacters, ''));

int _countDigits(String value) {
  var total = 0;
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    if (code >= _asciiZero && code <= _asciiNine) total++;
  }
  return total;
}

/// Resserre les espaces laisses par un retrait.
///
/// `replaceAllMapped` et non `replaceAll` pour la ponctuation : en Dart,
/// `replaceAll` insere la chaine de remplacement telle quelle, donc un `$1`
/// aurait ete ecrit litteralement dans le texte de l'utilisateur.
String _tidy(String value) => value
    .replaceAll(_repeatedSpaces, ' ')
    .replaceAllMapped(_spaceBeforePunctuation, (match) => match.group(1)!)
    .replaceAll(_edgePunctuation, '')
    .trim();

/// Resultat de l'examen d'un champ.
class ContactScanResult {
  const ContactScanResult({required this.cleaned, required this.redacted});

  /// Texte debarrasse de ce qui permettait un contact direct.
  final String cleaned;

  /// Si quelque chose a ete retire.
  final bool redacted;
}

/// Examine un texte libre et dit ce qu'il en resterait apres publication.
///
/// L'ordre des passes compte, et il est le meme que cote serveur. Les suites
/// d'annees sont neutralisees d'abord, sinon une saison serait lue comme un
/// numero. Les adresses e-mail passent avant les chiffres, sinon
/// « nom2024@domaine.com » perdrait ses chiffres et resterait une adresse
/// valide.
/// Si les suites de chiffres sont lues comme des numeros.
///
/// Miroir de `ContactScanOptions.scanDigitRuns` cote serveur, et la seule
/// exemption declaree de ce controle : une remuneration est le champ dont la
/// raison d'etre est de porter un nombre, et « 1 500 000 FCFA par mois »
/// compte sept chiffres. Les autres passes s'y appliquent toujours : une
/// adresse e-mail dans un champ de salaire n'est jamais legitime.
ContactScanResult scanFreeText(Object? value, {bool scanDigitRuns = true}) {
  if (value is! String || value.isEmpty) {
    return ContactScanResult(
      cleaned: value is String ? value : '',
      redacted: false,
    );
  }

  final source = _normalize(value);
  var working = source;

  final preservedYears = <String>[];
  working = working.replaceAllMapped(_yearRange, (match) {
    preservedYears.add(match.group(0)!);
    return '$_markerOpen${preservedYears.length - 1}$_markerClose';
  });

  working = working.replaceAll(_emailPlain, '');
  working = working.replaceAll(_emailObfuscated, '');
  working = working.replaceAll(_messagingHandle, '');
  if (scanDigitRuns) {
    working = working.replaceAllMapped(_digitRun, (match) {
      final matched = match.group(0)!;
      return _countDigits(matched) >= contactPhoneMinDigits ? '' : matched;
    });
  }

  working = working.replaceAllMapped(_markerPattern, (match) {
    final index = int.tryParse(match.group(1)!);
    if (index == null || index >= preservedYears.length) return '';
    return preservedYears[index];
  });

  final cleaned = _tidy(working);
  return ContactScanResult(
    cleaned: cleaned,
    redacted: cleaned != _tidy(source),
  );
}

/// Si [value] contient de quoi joindre son auteur hors de la plateforme.
///
/// C'est la forme utile aux validateurs de formulaire : ils n'ont pas besoin du
/// texte expurge, seulement de savoir s'il faut refuser.
bool containsContactDetails(Object? value, {bool scanDigitRuns = true}) =>
    scanFreeText(value, scanDigitRuns: scanDigitRuns).redacted;
