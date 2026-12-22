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

<ja-JP>
### 新機能
- 株式。
</ja-JP>

<zh-CN>
### 新内容
- 股票。
</zh-CN>

<de-DE>
### Neu
- Aktien.
</de-DE>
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
      expect(ChangelogService.parseNotes(_changelog, 'ja'),
          '### 新機能\n- 株式。');
      expect(ChangelogService.parseNotes(_changelog, 'zh'),
          '### 新内容\n- 股票。');
      expect(ChangelogService.parseNotes(_changelog, 'de'),
          '### Neu\n- Aktien.');
    });

    test('falls back to English for an unknown or missing language', () {
      expect(ChangelogService.parseNotes(_changelog, 'xx'),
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
