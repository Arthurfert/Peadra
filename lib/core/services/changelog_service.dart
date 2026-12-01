import 'package:flutter/services.dart';

import 'log_service.dart';

/// Reads version-specific release notes from the bundled [assetPath].
///
/// The file is Markdown split by version headings (`## 2.7.1`). Inside each
/// version section the notes are grouped by language tag:
///
///     <en-US> ... </en-US>
///     <fr-FR> ... </fr-FR>
///     <es-ES> ... </es-ES>
///
/// English is the fallback when the requested language is missing.
class ChangelogService {
  static const String assetPath = 'assets/CHANGELOG.md';

  static const Map<String, String> _languageTags = {
    'en': 'en-US',
    'fr': 'fr-FR',
    'es': 'es-ES',
  };

  /// Release notes for [version] in [language], or null when the bundled
  /// changelog has no entry for that version.
  Future<String?> notesForVersion(String version, String language) async {
    try {
      final content = await rootBundle.loadString(assetPath);
      return parseNotes(content, version, language);
    } catch (e) {
      LogService().warn('Changelog: failed to read $assetPath: $e');
      return null;
    }
  }

  /// Extracts the notes of [version] for [language] from changelog [content].
  /// Returns null when the version section or its text is missing.
  static String? parseNotes(
      String content, String version, String language) {
    final wanted = _normalizeVersion(version);
    if (wanted.isEmpty) return null;

    final lines = content.split('\n');
    int? start;
    int? end;
    for (int i = 0; i < lines.length; i++) {
      final line = lines[i].trimLeft();
      if (!line.startsWith('## ')) continue;
      if (start == null) {
        if (_normalizeVersion(line.substring(3)) == wanted) start = i;
      } else {
        end = i;
        break;
      }
    }
    if (start == null) return null;

    final section = lines.sublist(start + 1, end ?? lines.length).join('\n');
    final tag = _languageTags[language] ?? _languageTags['en']!;
    return _taggedText(section, tag) ??
        _taggedText(section, _languageTags['en']!);
  }

  static String? _taggedText(String section, String tag) {
    final match = RegExp(
            '<${RegExp.escape(tag)}>([\\s\\S]*?)</${RegExp.escape(tag)}>')
        .firstMatch(section);
    final text = match?.group(1)?.trim();
    return text == null || text.isEmpty ? null : text;
  }

  static String _normalizeVersion(String version) =>
      version.trim().replaceFirst(RegExp('^[vV]'), '').trim();
}
