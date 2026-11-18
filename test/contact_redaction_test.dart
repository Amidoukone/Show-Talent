import 'package:adfoot/utils/contact_redaction.dart';
import 'package:flutter_test/flutter_test.dart';

/// Les memes cas que `test/functions/contact-redaction.test.mjs`.
///
/// Dupliquer les cas est le prix de deux implementations, et c'est le prix
/// utile : une divergence de comportement se verrait ici, la ou un test de
/// parite textuelle ne verrait qu'une divergence de source.
void main() {
  group('contact redaction', () {
    test('le vocabulaire chiffre du football passe intact', () {
      const innocents = <String>[
        'Attaquant, 12 buts en 2023',
        'Saison 2022-2023 : 24 matchs, 8 passes decisives',
        'Saison 2022/2023 avec la reserve',
        'Saison 2022-23, promu en D1',
        '180 cm, 75 kg, pied droit',
        'Formation en 4-3-3, parfois 3-5-2',
        'Capitaine des U17 depuis 2024',
        'Ne en 2003 a Bamako',
        'Player at Real Madrid academy',
        'Joueur au Stade Malien de Bamako',
        '3 selections en equipe nationale U20',
      ];

      for (final value in innocents) {
        final result = scanFreeText(value);
        expect(
          result.redacted,
          isFalse,
          reason: 'faux positif sur : $value -> ${result.cleaned}',
        );
        expect(result.cleaned, value);
      }
    });

    test('un numero de telephone est detecte quelle que soit son ecriture', () {
      const numbers = <String>[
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

      for (final value in numbers) {
        expect(
          containsContactDetails(value),
          isTrue,
          reason: 'non detecte : $value',
        );
      }
    });

    test('une adresse e-mail est detectee, obfusquee ou non', () {
      const emails = <String>[
        'Ecrivez a moussa.diarra@gmail.com',
        'contact : moussa2024@yahoo.fr',
        'moussa (at) gmail.com',
        'moussa [at] gmail.com',
        'moussa arobase gmail point com',
        'moussa at gmail dot com',
      ];

      for (final value in emails) {
        final result = scanFreeText(value);
        expect(result.redacted, isTrue, reason: 'non detecte : $value');
        expect(
          result.cleaned.contains('@'),
          isFalse,
          reason: 'arobase subsistante : ${result.cleaned}',
        );
      }
    });

    test('le texte utile survit au retrait', () {
      final result = scanFreeText(
        'Attaquant rapide, 12 buts en 2023. Appelez le 76 12 34 56 svp',
      );
      expect(result.redacted, isTrue);
      expect(result.cleaned, startsWith('Attaquant rapide, 12 buts en 2023.'));
      expect(result.cleaned, contains('svp'));
      expect(result.cleaned.contains('76'), isFalse);
    });

    test('une saison voisine d un numero reste une saison', () {
      final result = scanFreeText('Saison 2022-2023, tel 76123456');
      expect(result.redacted, isTrue);
      expect(
        result.cleaned,
        contains('2022-2023'),
        reason: 'saison perdue : ${result.cleaned}',
      );
      expect(result.cleaned.contains('76123456'), isFalse);
    });

    test('une date de naissance complete ne passe pas par la biographie', () {
      // Le produit ne publie que birthYear, precisement pour ne pas exposer une
      // date complete. La laisser passer par le texte libre annulerait ce choix.
      final result = scanFreeText('Ne le 12/03/2003 a Segou');
      expect(result.redacted, isTrue);
      expect(result.cleaned.contains('12/03/2003'), isFalse);
      expect(result.cleaned, contains('Segou'));
    });

    test('un numero seme de caracteres invisibles est quand meme vu', () {
      final zeroWidth = String.fromCharCode(0x200b);
      final bidi = String.fromCharCode(0x202e);

      for (final invisible in <String>[zeroWidth, bidi]) {
        final value = 'Tel 76${invisible}12${invisible}34${invisible}56';
        expect(
          containsContactDetails(value),
          isTrue,
          reason: 'non detecte avec U+${invisible.codeUnitAt(0).toRadixString(16)}',
        );
      }
    });

    test('les chiffres pleine largeur sont replies avant analyse', () {
      // Le repli que Dart doit faire a la main, NFKC n'existant pas ici.
      final fullWidth = String.fromCharCodes(
        '76123456'.codeUnits.map((unit) => unit - 0x30 + 0xFF10),
      );
      expect(containsContactDetails('Tel $fullWidth'), isTrue);
    });

    test('les valeurs non textuelles traversent sans dommage', () {
      for (final value in <Object?>[null, 42, '']) {
        final result = scanFreeText(value);
        expect(result.redacted, isFalse);
        expect(result.cleaned, '');
      }
    });

    test('le marqueur de saison ne devore pas un nombre legitime', () {
      // La regression que le delimiteur en zone a usage prive previent : avec
      // un index entoure d'espaces, « 5 buts » devenait le contenu de
      // l'index 5, donc rien.
      final result = scanFreeText('Saison 2022-2023, 5 buts, 9 passes');
      expect(result.redacted, isFalse);
      expect(result.cleaned, 'Saison 2022-2023, 5 buts, 9 passes');
    });
  });
}
