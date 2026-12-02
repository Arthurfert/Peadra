import 'package:flutter_test/flutter_test.dart';
import 'package:peadra/core/services/changelog_service.dart';

const _changelog = '''
# Changelog

<en-US>
### New
- Stocks.
</en-US>

<fr-FR>
### Nouveautés
- Actions.
</fr-FR>

<es-ES>
### Novedades
- Acciones.
</es-ES>
''';

void main() {
  group('ChangelogService.parseNotes', () {
    test('returns the notes of the requested language', () {
      expect(ChangelogService.parseNotes(_changelog, 'fr'),
          '### Nouveautés\n- Actions.');
      expect(ChangelogService.parseNotes(_changelog, 'es'),
          '### Novedades\n- Acciones.');
      expect(ChangelogService.parseNotes(_changelog, 'en'),
          '### New\n- Stocks.');
    });

    test('falls back to English for an unknown or missing language', () {
      expect(ChangelogService.parseNotes(_changelog, 'de'),
          '### New\n- Stocks.');
    });

    test('returns null when the requested and fallback blocks are missing',
        () {
      expect(ChangelogService.parseNotes('<fr-FR>- Actions.</fr-FR>', 'en'),
          isNull);
    });

    test('returns null for empty block content', () {
      expect(ChangelogService.parseNotes('<en-US>  </en-US>', 'en'), isNull);
    });
  });
}
