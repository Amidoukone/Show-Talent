import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';

/// Les fichiers de plateforme doivent rester du XML valide.
///
/// Ils ne sont jamais analyses par `flutter analyze` ni par aucun test : la
/// premiere chose qui les lit est Gradle ou Xcode, c'est-a-dire une trentaine
/// de secondes de build plus tard, et le message qui en sort ne designe pas la
/// faute. Le 2026-12-15, un commentaire ajoute au manifeste a fait echouer
/// `:app:processProductionReleaseMainManifest` sur
/// « Error parsing AndroidManifest.xml », sans numero de ligne ni raison.
///
/// La cause etait un double tiret a l'interieur d'un commentaire, que la
/// specification XML interdit. C'est un piege propre a ce depot : le double
/// tiret y sert de ponctuation dans les commentaires Dart et TypeScript, ou
/// il est parfaitement legal, et le reflexe le transporte naturellement dans
/// un fichier ou il ne l'est pas.
///
/// Ce test rend la faute visible en quelques millisecondes.
void main() {
  const platformXmlFiles = <String>[
    'android/app/src/main/AndroidManifest.xml',
    'ios/Runner/Info.plist',
    'ios/Runner/Runner.entitlements',
    'ios/Runner/Runner-Distribution.entitlements',
  ];

  group('les fichiers de plateforme restent du XML valide', () {
    for (final path in platformXmlFiles) {
      test(path, () {
        final file = File(path);
        expect(file.existsSync(), isTrue, reason: '$path est introuvable');

        expect(
          () => XmlDocument.parse(file.readAsStringSync()),
          returnsNormally,
          reason: '$path ne se lit pas comme du XML : balise non fermee, '
              'attribut mal forme, ou entite invalide.',
        );
      });
    }
  });

  // Verification separee, et non un repli de celle du dessus, parce que
  // `package:xml` accepte ce que Gradle refuse.
  //
  // Mesure le 2026-12-15 : avec le double tiret reintroduit dans un
  // commentaire du manifeste, `XmlDocument.parse` rend le document sans
  // broncher, alors que le merger de manifestes echoue. Un test qui ne
  // s'appuierait que sur le parseur passerait donc au vert devant exactement
  // la faute qu'il est cense arreter, ce qui vaut moins que pas de test du
  // tout.
  //
  // La regle est celle de la specification XML : la sequence "--" ne peut pas
  // apparaitre a l'interieur d'un commentaire. Elle est facile a enfreindre
  // ici, ou le double tiret sert de ponctuation dans les commentaires Dart et
  // TypeScript, ou il est parfaitement legal.
  group('aucun double tiret dans un commentaire XML', () {
    final commentPattern = RegExp(r'<!--(.*?)-->', dotAll: true);

    for (final path in platformXmlFiles) {
      test(path, () {
        final source = File(path).readAsStringSync();

        final offenders = <String>[];
        for (final match in commentPattern.allMatches(source)) {
          final body = match.group(1)!;
          if (!body.contains('--')) continue;

          final line = '\n'.allMatches(source.substring(0, match.start)).length;
          final guilty = body
              .split('\n')
              .firstWhere((candidate) => candidate.contains('--'))
              .trim();
          offenders.add('ligne ${line + 1} : $guilty');
        }

        expect(
          offenders,
          isEmpty,
          reason:
              '$path contient un "--" a l\'interieur d\'un commentaire. La '
              'specification XML l\'interdit, et Gradle n\'en dira que '
              '"Error parsing AndroidManifest.xml", sans ligne ni raison. '
              'Remplacez-le par une ponctuation ordinaire.\n'
              '${offenders.join('\n')}',
        );
      });
    }
  });

  // Le repli hors navigateur ne tient que si le manifeste declare vraiment le
  // filtre : une faute de frappe sur le placeholder laisserait un schema
  // litteral que le systeme n'associerait a rien, sans erreur de build.
  test('le manifeste declare le filtre de schema prive', () {
    final manifest = XmlDocument.parse(
      File('android/app/src/main/AndroidManifest.xml').readAsStringSync(),
    );

    final schemeData = manifest
        .findAllElements('data')
        .where(
          (element) =>
              element.getAttribute('android:scheme') ==
              r'${adfootLinkScheme}',
        )
        .toList();

    expect(
      schemeData,
      isNotEmpty,
      reason: 'aucun <data android:scheme="\${adfootLinkScheme}"> : la page '
          'de partage ne pourrait plus rendre la main a l\'application depuis '
          'un navigateur integre',
    );
    expect(
      schemeData.first.getAttribute('android:host'),
      'v',
      reason: 'le schema doit viser l\'hote "v", comme adfoot://v/<id>',
    );
  });
}
