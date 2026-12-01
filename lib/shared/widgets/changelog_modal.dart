import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/i18n/translator.dart';
import '../../core/theme/peadra_colors.dart';
import 'peadra_modal.dart';

/// Shows the "What's new" modal for [version] with Markdown [notes].
///
/// Used by the settings update section and at startup after an update.
Future<void> showChangelogModal({
  required BuildContext context,
  required PeadraColors colors,
  required String version,
  required String notes,
}) {
  return showPeadraModal(
    context: context,
    builder: (ctx) => PeadraModal(
      title: Row(
        children: [
          Expanded(
            child: Text(
              '$version - ${Translator.t('param_changelog_title')}',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: colors.text,
              ),
            ),
          ),
          IconButton(
            icon: Icon(Icons.close, color: colors.placeholderColor, size: 20),
            onPressed: () => Navigator.of(ctx).pop(),
          ),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 500, maxHeight: 500),
        child: SingleChildScrollView(
          child: notes.isNotEmpty
              ? Padding(
                  padding: const EdgeInsets.fromLTRB(4, 8, 4, 4),
                  child: MarkdownBody(
                    data: notes,
                    selectable: true,
                    styleSheet: MarkdownStyleSheet(
                      p: TextStyle(
                        color: colors.text,
                        fontSize: 14,
                        height: 1.5,
                      ),
                      h1: TextStyle(
                        color: colors.text,
                        fontSize: 22,
                        fontWeight: FontWeight.bold,
                      ),
                      h2: TextStyle(
                        color: colors.text,
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                      ),
                      h3: TextStyle(
                        color: colors.text,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                      h4: TextStyle(
                        color: colors.text,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                      h5: TextStyle(
                        color: colors.text,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                      h6: TextStyle(
                        color: colors.textSecondary,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                      blockquote: TextStyle(
                        color: colors.textSecondary,
                        fontSize: 14,
                        height: 1.5,
                      ),
                      blockquoteDecoration: BoxDecoration(
                        border: Border(
                          left: BorderSide(color: colors.accent, width: 3),
                        ),
                      ),
                      code: TextStyle(
                        color: colors.textSecondary,
                        fontSize: 13,
                        fontFamily: 'monospace',
                        backgroundColor: colors.bg,
                      ),
                      codeblockDecoration: BoxDecoration(
                        color: colors.bg,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      listBullet: TextStyle(color: colors.text, fontSize: 14),
                      listIndent: 24,
                      horizontalRuleDecoration: BoxDecoration(
                        border: Border(
                          top: BorderSide(color: colors.borderColor, width: 1),
                        ),
                      ),
                      a: TextStyle(
                        color: colors.accent,
                        decoration: TextDecoration.underline,
                      ),
                    ),
                  ),
                )
              : Text(
                  Translator.t('param_changelog_empty'),
                  style: TextStyle(color: colors.placeholderColor),
                ),
        ),
      ),
    ),
  );
}
