import 'package:flutter_test/flutter_test.dart';
import 'package:peadra/core/services/changelog_service.dart';

const _changelog = '''
# Changelog

## 2.7.1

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

## 2.6.0

<en-US>
- Older release.
</en-US>
''';

void main() {
  group('ChangelogService.parseNotes', () {
    test('returns the notes of the requested version and language', () {
      expect(ChangelogService.parseNotes(_changelog, '2.7.1', 'fr'),
          '### Nouveautés\n- Actions.');
      expect(ChangelogService.parseNotes(_changelog, '2.7.1', 'es'),
          '### Novedades\n- Acciones.');
      expect(ChangelogService.parseNotes(_changelog, '2.7.1', 'en'),
          '### New\n- Stocks.');
    });

    test('accepts a v-prefixed version', () {
      expect(ChangelogService.parseNotes(_changelog, 'v2.7.1', 'en'),
          '### New\n- Stocks.');
    });

    test('does not leak content from other versions', () {
      expect(ChangelogService.parseNotes(_changelog, '2.6.0', 'en'),
          '- Older release.');
    });

    test('falls back to English for an unknown or missing language', () {
      expect(ChangelogService.parseNotes(_changelog, '2.6.0', 'fr'),
          '- Older release.');
      expect(ChangelogService.parseNotes(_changelog, '2.7.1', 'de'),
          '### New\n- Stocks.');
    });

    test('returns null for a version missing from the changelog', () {
      expect(ChangelogService.parseNotes(_changelog, '9.9.9', 'en'), isNull);
    });

    test('returns null for empty input', () {
      expect(ChangelogService.parseNotes(_changelog, '', 'en'), isNull);
    });
  });
}
