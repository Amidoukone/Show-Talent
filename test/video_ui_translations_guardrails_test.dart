import 'dart:io';

import 'package:adfoot/l10n/video_ui_translations.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('every literal .tr key used in lib/ exists in both FR and EN maps', () {
    final translations = VideoUiTranslations().keys;
    final fr = translations['fr'] ?? const <String, String>{};
    final en = translations['en'] ?? const <String, String>{};

    expect(fr, isNotEmpty);
    expect(fr.keys.toSet(), equals(en.keys.toSet()));

    final pattern = RegExp(r'''['"]([a-zA-Z0-9_]+)['"]\s*\.tr\b''');
    final missingFr = <String>[];
    final missingEn = <String>[];

    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final content = entity.readAsStringSync();
      for (final match in pattern.allMatches(content)) {
        final key = match.group(1)!;
        if (!fr.containsKey(key)) {
          missingFr.add('$key (${entity.path})');
        }
        if (!en.containsKey(key)) {
          missingEn.add('$key (${entity.path})');
        }
      }
    }

    expect(missingFr, isEmpty, reason: 'Missing French .tr keys');
    expect(missingEn, isEmpty, reason: 'Missing English .tr keys');
  });
}
