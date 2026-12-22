import 'package:flutter/services.dart';

import 'log_service.dart';

/// Reads the bundled release notes from the asset.
///
/// The file ships with the app, so it only contains the notes of the current
/// version, grouped by language tag:
///
///     <en-US> ... </en-US>
///     <fr-FR> ... </fr-FR>
///     <es-ES> ... </es-ES>
///     <ja-JP> ... </ja-JP>
///     <zh-CN> ... </zh-CN>
///     <de-DE> ... </de-DE>
///
/// English is the fallback when the requested language is missing.
class ChangelogService {
  static const String assetPath = 'assets/CHANGELOG.md';

  static const Map<String, String> _languageTags = {
    'en': 'en-US',
    'fr': 'fr-FR',
    'es': 'es-ES',
    'ja': 'ja-JP',
    'zh': 'zh-CN',
    'de': 'de-DE',
  };

  /// Release notes in [language], or null when the asset has none.
  Future<String?> notes(String language) async {
    try {
      final content = await rootBundle.loadString(assetPath);
      return parseNotes(content, language);
    } catch (e) {
      LogService().warn('Changelog: failed to read $assetPath: $e');
      return null;
    }
  }

  /// Extracts the notes of [language] from changelog [content].
  /// Returns null when no language block has any text.
  static String? parseNotes(String content, String language) {
    final tag = _languageTags[language] ?? _languageTags['en']!;
    return _taggedText(content, tag) ??
        _taggedText(content, _languageTags['en']!);
  }

  static String? _taggedText(String content, String tag) {
    final match = RegExp(
            '<${RegExp.escape(tag)}>([\\s\\S]*?)</${RegExp.escape(tag)}>')
        .firstMatch(content);
    final text = match?.group(1)?.trim();
    return text == null || text.isEmpty ? null : text;
  }
}
