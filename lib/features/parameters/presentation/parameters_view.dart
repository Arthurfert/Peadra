import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/i18n/translator.dart';
import '../../../core/providers/auth_provider.dart';
import '../../../core/providers/theme_provider.dart';
import '../../../core/providers/settings_provider.dart';
import '../../../core/providers/language_provider.dart';
import '../../../core/providers/update_provider.dart';
import '../../../core/database/database_manager.dart';
import '../../../core/models/account.dart';
import '../../../core/theme/peadra_colors.dart';
import '../../../core/utils/nav_views.dart';
import '../../../core/services/auth_service.dart';
import '../../../core/services/biometric_service.dart';
import '../../../core/services/currency_service.dart';
import '../../../core/services/export_service.dart';
import '../../../core/services/update_service.dart';
import '../../../shared/widgets/peadra_notification.dart';
import '../../../shared/widgets/changelog_modal.dart';
import '../../../shared/widgets/peadra_modal.dart';
import '../../../core/services/log_service.dart';
import '../../import_data/presentation/import_data_view.dart';
import '../../auth/presentation/login_view.dart';
import '../../sync/presentation/peers_list_screen.dart';
import '../../sync/presentation/qr_pairing_screen.dart';
import '../../sync/presentation/scanner_screen.dart';
import '../../../core/responsive/responsive_layout.dart';

class ParametersView extends StatefulWidget {
  final bool showBackButton;

  const ParametersView({super.key, this.showBackButton = true});

  @override
  State<ParametersView> createState() => _ParametersViewState();
}

class _ParametersViewState extends State<ParametersView> {
  final _db = DatabaseManager.instance;
  final _authService = AuthService(DatabaseManager.instance);
  final _biometricService = BiometricService();
  final _updateService = UpdateService();

  String _currentVersion = '';
  _UpdateStatus _updateStatus = _UpdateStatus.idle;
  bool _biometricAvailable = false;

  // Hoisted username field controller: built once, synced when the stored
  // username changes externally, disposed with the state.
  TextEditingController? _usernameCtrl;
  String? _usernameSynced;

  // Hoisted hourly-rate field controller, shared by the desktop row and the
  // mobile modal, disposed with the state.
  TextEditingController? _hourlyRateCtrl;

  @override
  void initState() {
    super.initState();
    _loadVersion();
    _checkBiometricAvailability();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncUsernameController();
  }

  @override
  void didUpdateWidget(covariant ParametersView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncUsernameController();
  }

  @override
  void dispose() {
    _usernameCtrl?.dispose();
    _hourlyRateCtrl?.dispose();
    super.dispose();
  }

  void _syncUsernameController() {
    final username = context.read<AuthProvider>().username;
    if (_usernameCtrl == null) {
      _usernameCtrl = TextEditingController(text: username);
      _usernameSynced = username;
    } else if (_usernameSynced != username &&
        _usernameCtrl!.text == _usernameSynced) {
      // External change only: never clobber in-progress edits.
      _usernameCtrl!.text = username;
      _usernameSynced = username;
    } else {
      _usernameSynced = username;
    }
  }

  Future<void> _checkBiometricAvailability() async {
    final available = await _biometricService.isAvailable();
    if (mounted) setState(() => _biometricAvailable = available);
  }

  Future<void> _loadVersion() async {
    final version = await _updateService.getCurrentVersion();
    if (mounted) setState(() => _currentVersion = version);
  }

  Future<void> _checkForUpdate() async {
    setState(() => _updateStatus = _UpdateStatus.checking);
    try {
      await context.read<UpdateProvider>().checkForUpdate(force: true);
      if (!mounted) return;
      final update = context.read<UpdateProvider>().availableUpdate;
      setState(() {
        if (update != null) {
          _updateStatus = _UpdateStatus.available;
        } else {
          _updateStatus = _UpdateStatus.upToDate;
        }
      });
    } catch (e) {
      if (mounted) setState(() => _updateStatus = _UpdateStatus.error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final themeName = context.watch<ThemeProvider>().themeName;
    final colors = PeadraTheme.getColors(themeName);
    final settings = context.watch<SettingsProvider>();
    final lang = context.watch<LanguageProvider>();

    final isPhone = ResponsiveLayout.isPhone(context);

    return Scaffold(
      backgroundColor: colors.bg,
      appBar: isPhone ? null : AppBar(
        title: Text(Translator.t('param_title'),
            style: TextStyle(color: colors.text)),
        backgroundColor: colors.bg,
        iconTheme: IconThemeData(color: colors.text),
        automaticallyImplyLeading: widget.showBackButton,
      ),
      body: ListView(
        padding: ResponsiveLayout.pagePaddingAll(context),
        children: [
          if (isPhone) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 16),
              child: Text(
                Translator.t('param_title'),
                style: TextStyle(
                  fontSize: 28,
                  fontWeight: FontWeight.bold,
                  color: colors.text,
                ),
              ),
            ),
          ],
          _buildSection(Translator.t('param_general'), colors, [
            _buildLanguageTile(lang, colors),
            _buildCurrencyTile(settings, colors),
            _buildThemeTile(colors, themeName),
            if (isPhone) _buildNavLabelsTile(settings, colors),
            if (isPhone) _buildNavOrderTile(settings, colors),
            _buildStatSubtitlesTile(settings, colors),
            _buildExcludeStocksTile(settings, colors),
          ], icon: Icons.settings),
          const SizedBox(height: 8),
          _buildSection(Translator.t('param_transactions'), colors, [
            _buildDisplayLimitTile(settings, colors),
            _buildWorkHoursTile(settings, colors),
          ], icon: Icons.receipt_long),
          const SizedBox(height: 8),
          _buildSection(Translator.t('param_charts'), colors, [
            _buildCategoriesViewTile(settings, colors),
            _buildDashboardPieViewTile(settings, colors),
            _buildLineChartDotsTile(settings, colors),
            _buildAssetsGranularityTile(settings, colors),
            _buildMonthModeTile(settings, colors),
            _buildMaxPieCategoriesTile(settings, colors),
          ], icon: Icons.bar_chart),
          const SizedBox(height: 8),
          _buildSection(Translator.t('param_database'), colors, [
            if (!Platform.isAndroid && !Platform.isIOS)
              _buildLocateDatabaseTile(colors),
            _buildSwitchBackupTile(colors),
          ], icon: Icons.storage),
          const SizedBox(height: 8),
          _buildSection(Translator.t('param_security'), colors, [
            _buildUsernameTile(colors),
            _buildPasswordTile(colors),
            if (_biometricAvailable) _buildBiometricTile(settings, colors),
          ], icon: Icons.shield),
          const SizedBox(height: 8),
          _buildSection(Translator.t('sync_title'), colors, [
            _buildPairTile(colors),
            if (Platform.isAndroid || Platform.isIOS) _buildScanTile(colors),
            _buildManagePeersTile(colors),
          ], icon: Icons.sync),
          const SizedBox(height: 8),
          _buildSection(Translator.t('param_import'), colors, [
            _buildImportTile(colors),
            _buildExportCsvTile(colors),
            _buildExportLogsTile(colors),
          ], icon: Icons.import_export),
          const SizedBox(height: 8),
          _buildSection(Translator.t('param_updates'), colors, [
            _buildVersionTile(colors),
            _buildCheckUpdateTile(colors),
            Selector<UpdateProvider, UpdateInfo?>(
              selector: (_, u) => u.availableUpdate,
              builder: (_, update, _) => update == null
                  ? const SizedBox.shrink()
                  : _buildUpdateAvailableTile(colors, update),
            ),
            _buildHideUpdateNotificationsTile(settings, colors),
            _buildShowWhatsNewTile(settings, colors),
          ], icon: Icons.system_update),
          const SizedBox(height: 8),
          _buildSection(Translator.t('param_feedback'), colors, [
            _buildFeedbackTile(colors),
          ], icon: Icons.feedback_outlined),
          const SizedBox(height: 8),
          _buildSection(Translator.t('param_danger_zone'), colors, [
            _buildDeleteAccountTile(colors),
          ], icon: Icons.warning_amber, iconColor: colors.error),
          const SizedBox(height: 16),
          _buildPrivacyPolicyLink(colors),
        ],
      ),
    );
  }

  static const _feedbackEmail = 'peadra@arthurfert.com';

  /// Open an external URL (browser, mail app, store…). Returns true on
  /// success. Never fails silently: failures are logged so they show up in
  /// the exported session logs.
  Future<bool> _openExternalUrl(Uri uri) async {
    try {
      if (await canLaunchUrl(uri)) {
        final launched =
            await launchUrl(uri, mode: LaunchMode.externalApplication);
        if (!launched) {
          LogService().warn('Could not launch URL: $uri');
        }
        return launched;
      }
      LogService().warn('No app can handle URL: $uri');
      return false;
    } catch (e) {
      LogService().warn('Failed to open URL $uri: $e');
      return false;
    }
  }

  Future<void> _sendFeedback() async {
    final uri = Uri(
      scheme: 'mailto',
      path: _feedbackEmail,
    );
    final opened = await _openExternalUrl(uri);
    if (!opened && mounted) {
      // No mail app (or blocked by the OS): hand the user the address
      // so they can reach out manually instead of nothing happening.
      await Clipboard.setData(const ClipboardData(text: _feedbackEmail));
      if (!mounted) return;
      PeadraNotification.show(context,
          message: Translator.t('param_feedback_no_mail_app'),
          type: NotificationType.warning);
    }
  }

  Widget _feedbackButton(PeadraColors c) {
    return ElevatedButton.icon(
      icon: const Icon(Icons.mail_outline, color: Colors.white, size: 16),
      label: Text(Translator.t('param_feedback_mail_me'),
          style: const TextStyle(color: Colors.white, fontSize: 12)),
      style: ElevatedButton.styleFrom(
        backgroundColor: c.accent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
        ),
      ),
      onPressed: _sendFeedback,
    );
  }

  Widget _buildFeedbackTile(PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_feedback_mail_me'),
        onTap: () => _showMobileSetting(
          title: Translator.t('param_feedback_mail_me'),
          subtitle: Translator.t('param_feedback_text'),
          controlBuilder: (sheetCtx, c) => _feedbackButton(c),
        ),
      );
    }

    return ListTile(
      title: Text(Translator.t('param_feedback_mail_me'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_feedback_text'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: _feedbackButton(colors),
    );
  }

  Widget _buildPrivacyPolicyLink(PeadraColors colors) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: InkWell(
          onTap: () async {
            final uri = Uri.parse('https://arthurfert.com/privacy/peadra');
            final opened = await _openExternalUrl(uri);
            if (!opened && mounted) {
              PeadraNotification.show(context,
                  message: Translator.t('param_link_open_failed'),
                  type: NotificationType.error);
            }
          },
          child: Text(
            Translator.t('param_privacy_policy'),
            style: TextStyle(
              fontSize: 12,
              color: colors.accent,
              decoration: TextDecoration.underline,
              decorationColor: colors.placeholderColor,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSection(
      String title, PeadraColors colors, List<Widget> children, {
      IconData? icon, Color? iconColor}) {
    final isPhone = ResponsiveLayout.isPhone(context);
    final sectionColor = iconColor ?? colors.accent;

    return Card(
      color: colors.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      clipBehavior: Clip.antiAlias,
      child: isPhone
          ? _buildSectionVertical(title, colors, children, sectionColor, icon)
          : _buildSectionHorizontal(title, colors, children, sectionColor, icon),
    );
  }

  Widget _buildSectionVertical(
      String title, PeadraColors colors, List<Widget> children,
      Color sectionColor, IconData? icon) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: sectionColor.withValues(alpha: 0.1),
          ),
          child: Row(
            children: [
              if (icon != null) ...[
                Icon(icon, color: sectionColor, size: 16),
                const SizedBox(width: 6),
              ],
              Text(title,
                  style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: sectionColor)),
            ],
          ),
        ),
        Column(crossAxisAlignment: CrossAxisAlignment.start, children: children),
      ],
    );
  }

  Widget _buildSectionHorizontal(
      String title, PeadraColors colors, List<Widget> children,
      Color sectionColor, IconData? icon) {
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            width: 110,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
            decoration: BoxDecoration(
              color: sectionColor.withValues(alpha: 0.1),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (icon != null) ...[
                  Icon(icon, color: sectionColor, size: 20),
                  const SizedBox(height: 6),
                ],
                Text(title,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: sectionColor)),
              ],
            ),
          ),
          VerticalDivider(width: 1, color: colors.borderColor),
          Expanded(
            child: Column(children: children),
          ),
        ],
      ),
    );
  }

  /// Mobile-only compact row: title on the left, chevron on the right.
  /// Tapping opens a [PeadraModal] with title, subtitle and control.
  Widget _mobileSettingRow(
    PeadraColors colors,
    String title, {
    VoidCallback? onTap,
    Color? titleColor,
    Widget? trailing,
  }) {
    final hasAction = onTap != null;
    return ListTile(
      title: Text(title, style: TextStyle(color: titleColor ?? colors.text)),
      trailing: trailing ??
          Icon(
            Icons.chevron_right,
            color: hasAction
                ? colors.placeholderColor
                : colors.placeholderColor.withValues(alpha: 0.4),
          ),
      onTap: onTap,
      enabled: hasAction,
    );
  }

  /// Opens the mobile setting modal: title as modal title, subtitle as
  /// description, [controlBuilder] builds the live control (dropdown,
  /// switch, button…) with a modal descendant context so provider updates
  /// rebuild inside the sheet.
  /// State button for mobile-only boolean settings: filled accent when
  /// enabled, outline-only when disabled. Tapping toggles the value.
  Widget _boolStateButton(PeadraColors c, bool value, ValueChanged<bool> onChanged) {
    final label = Text(
      Translator.t(value ? 'common_enabled' : 'common_disabled'),
      style: const TextStyle(fontSize: 13),
    );
    return value
        ? FilledButton(
            onPressed: () => onChanged(false),
            style: FilledButton.styleFrom(
              backgroundColor: c.accent,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              minimumSize: const Size(0, 36),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: label,
          )
        : OutlinedButton(
            onPressed: () => onChanged(true),
            style: OutlinedButton.styleFrom(
              foregroundColor: c.accent,
              side: BorderSide(color: c.accent),
              padding: const EdgeInsets.symmetric(horizontal: 16),
              minimumSize: const Size(0, 36),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: label,
          );
  }

  void _showMobileSetting({
    required String title,
    required String subtitle,
    required Widget Function(BuildContext sheetContext, PeadraColors c)
        controlBuilder,
  }) {
    final colors =
        PeadraTheme.getColors(context.read<ThemeProvider>().themeName);
    showPeadraModal(
      context: context,
      builder: (ctx) => PeadraModal(
        title: Text(title,
            style: TextStyle(
                color: colors.text,
                fontSize: 16,
                fontWeight: FontWeight.w600)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(subtitle,
                style: TextStyle(
                    color: colors.textSecondary, fontSize: 13, height: 1.4)),
            const SizedBox(height: 16),
            controlBuilder(ctx, colors),
          ],
        ),
      ),
    );
  }

  Widget _buildLanguageTile(LanguageProvider lang, PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_language_label'),
        onTap: () => _showMobileSetting(
          title: Translator.t('param_language_label'),
          subtitle: Translator.t('param_language_desc'),
          controlBuilder: (sheetCtx, c) =>
              Selector<LanguageProvider, String>(
            selector: (_, l) => l.language,
            builder: (_, current, _) => _languageFlagPicker(c, current),
          ),
        ),
      );
    }
    return ListTile(
      title: Text(Translator.t('param_language_label'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_language_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: DropdownButton<String>(
        value: lang.language,
        dropdownColor: colors.surface,
        style: TextStyle(color: colors.text),
        items: const [
          DropdownMenuItem(value: 'en', child: Text('English')),
          DropdownMenuItem(value: 'fr', child: Text('Français')),
          DropdownMenuItem(value: 'es', child: Text('Español')),
          DropdownMenuItem(value: 'ja', child: Text('日本語')),
          DropdownMenuItem(value: 'zh', child: Text('简体中文')),
          DropdownMenuItem(value: 'de', child: Text('Deutsch')),
        ],
        onChanged: (v) async {
          if (v != null) {
            lang.setLanguage(v);
            await _db.setSetting('language', v);
          }
        },
      ),
    );
  }

  Widget _buildCurrencyTile(SettingsProvider settings, PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_currency'),
        onTap: () => _showMobileSetting(
          title: Translator.t('param_currency'),
          subtitle: Translator.t('param_currency_desc'),
          controlBuilder: (sheetCtx, c) =>
              Selector<SettingsProvider, String>(
            selector: (_, s) => s.currency,
            builder: (_, current, _) => _styledDropdown<String>(
              c: c,
              current: current,
              items: CurrencyService.allCodes
                  .map((code) => DropdownMenuItem<String>(
                        value: code,
                        child: Text(
                          '$code ${CurrencyService.getSymbol(code)}',
                          style: TextStyle(color: c.text, fontSize: 16),
                        ),
                      ))
                  .toList(),
              onChanged: (v) =>
                  context.read<SettingsProvider>().setCurrency(v, _db),
            ),
          ),
        ),
      );
    }
    return ListTile(
      title: Text(Translator.t('param_currency'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_currency_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: DropdownButton<String>(
        value: settings.currency,
        dropdownColor: colors.surface,
        style: TextStyle(color: colors.text),
        items: CurrencyService.allCodes
            .map((c) => DropdownMenuItem(
                  value: c,
                  child: Text('$c ${CurrencyService.getSymbol(c)}'),
                ))
            .toList(),
        onChanged: (v) async {
          if (v != null) settings.setCurrency(v, _db);
        },
      ),
    );
  }

  /// Mobile-only language picker: flag squares, selected outlined in accent.
  Widget _languageFlagPicker(PeadraColors c, String current) {
    const options = [
      ('en', '🇬🇧'),
      ('fr', '🇫🇷'),
      ('es', '🇪🇸'),
      ('ja', '🇯🇵'),
      ('zh', '🇨🇳'),
      ('de', '🇩🇪'),
    ];
    return Wrap(
      spacing: 12,
      runSpacing: 12,
      children: [
        for (final (code, flag) in options)
          GestureDetector(
            onTap: () async {
              context.read<LanguageProvider>().setLanguage(code);
              await _db.setSetting('language', code);
            },
            child: Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(
                color: c.surface,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: code == current ? c.accent : c.borderColor,
                  width: 2,
                ),
              ),
              alignment: Alignment.center,
              child: Text(flag, style: const TextStyle(fontSize: 24)),
            ),
          ),
      ],
    );
  }

  /// Mobile-only theme picker: wide rects, accent swatch left, selected
  /// outlined in accent.
  Widget _themeSwatchPicker(PeadraColors c, String current) {
    const themes = [
      ('system', 'param_system_theme'),
      ('light', 'param_light_theme'),
      ('dark', 'param_dark_theme'),
      ('valentine', 'param_valentine_theme'),
      ('autumn', 'param_autumn_theme'),
      ('summer', 'param_summer_theme'),
      ('sakura', 'param_sakura_theme'),
      ('spring', 'param_spring_theme'),
      ('high_contrast_light', 'param_high_contrast_light_theme'),
      ('high_contrast_dark', 'param_high_contrast_dark_theme'),
    ];
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (int i = 0; i < themes.length; i++)
          Padding(
            padding: EdgeInsets.only(bottom: i == themes.length - 1 ? 0 : 8),
            child: GestureDetector(
              onTap: () async {
                context.read<ThemeProvider>().setTheme(themes[i].$1);
                await _db.setSetting('theme_mode', themes[i].$1);
              },
              child: Container(
                width: double.infinity,
                height: 48,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                decoration: BoxDecoration(
                  color: c.surface,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: themes[i].$1 == current ? c.accent : c.borderColor,
                    width: 2,
                  ),
                ),
                alignment: Alignment.centerLeft,
                child: Row(
                  children: [
                    Container(
                      width: 22,
                      height: 22,
                      decoration: BoxDecoration(
                        color: PeadraTheme.getColors(themes[i].$1)
                          .representative,
                        borderRadius: const BorderRadius.all(
                            Radius.circular(6)),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(Translator.t(themes[i].$2),
                          style: TextStyle(color: c.text, fontSize: 14)),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _themeDropdown(PeadraColors c, String current) {
    return DropdownButton<String>(
      value: current,
      dropdownColor: c.surface,
      style: TextStyle(color: c.text),
      items: [
        DropdownMenuItem(
            value: 'system', child: Text(Translator.t('param_system_theme'))),
        DropdownMenuItem(
            value: 'light', child: Text(Translator.t('param_light_theme'))),
        DropdownMenuItem(
            value: 'dark', child: Text(Translator.t('param_dark_theme'))),
        DropdownMenuItem(
            value: 'valentine',
            child: Text(Translator.t('param_valentine_theme'))),
        DropdownMenuItem(
            value: 'autumn',
            child: Text(Translator.t('param_autumn_theme'))),
        DropdownMenuItem(
            value: 'summer',
            child: Text(Translator.t('param_summer_theme'))),
        DropdownMenuItem(
            value: 'sakura',
            child: Text(Translator.t('param_sakura_theme'))),
        DropdownMenuItem(
            value: 'spring',
            child: Text(Translator.t('param_spring_theme'))),
        DropdownMenuItem(
            value: 'high_contrast_light',
            child: Text(Translator.t('param_high_contrast_light_theme'))),
        DropdownMenuItem(
            value: 'high_contrast_dark',
            child: Text(Translator.t('param_high_contrast_dark_theme'))),
      ],
      onChanged: (v) async {
        if (v != null) {
          context.read<ThemeProvider>().setTheme(v);
          await _db.setSetting('theme_mode', v);
        }
      },
    );
  }

  Widget _buildThemeTile(PeadraColors colors, String themeName) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_theme_label'),
        onTap: () => _showMobileSetting(
          title: Translator.t('param_theme_label'),
          subtitle: Translator.t('param_theme_desc'),
          controlBuilder: (sheetCtx, c) =>
              Selector<ThemeProvider, String>(
            selector: (_, t) => t.themeName,
            builder: (_, current, _) => _themeSwatchPicker(c, current),
          ),
        ),
      );
    }
    return ListTile(
      title: Text(Translator.t('param_theme_label'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_theme_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: _themeDropdown(colors, themeName),
    );
  }

  Widget _buildNavLabelsTile(SettingsProvider settings, PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_nav_labels'),
        trailing: _boolStateButton(
          colors,
          settings.showNavLabels,
          (value) => settings.setShowNavLabels(value, _db),
        ),
      );
    }
    return ListTile(
      title: Text(Translator.t('param_nav_labels'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_nav_labels_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: Switch(
        value: settings.showNavLabels,
        onChanged: (value) => settings.setShowNavLabels(value, _db),
        activeThumbColor: colors.accent,
      ),
    );
  }

  Widget _buildStatSubtitlesTile(SettingsProvider settings, PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_stat_subtitles'),
        trailing: _boolStateButton(
          colors,
          settings.showStatSubtitles,
          (value) => settings.setShowStatSubtitles(value, _db),
        ),
      );
    }

    return ListTile(
      title: Text(Translator.t('param_stat_subtitles'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_stat_subtitles_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: Switch(
        value: settings.showStatSubtitles,
        onChanged: (value) => settings.setShowStatSubtitles(value, _db),
        activeThumbColor: colors.accent,
      ),
    );
  }

  Widget _buildExcludeStocksTile(
      SettingsProvider settings, PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_exclude_stocks'),
        trailing: _boolStateButton(
          colors,
          settings.excludeStocksFromTotal,
          (value) => settings.setExcludeStocksFromTotal(value, _db),
        ),
      );
    }

    return ListTile(
      title: Text(Translator.t('param_exclude_stocks'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_exclude_stocks_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: Switch(
        value: settings.excludeStocksFromTotal,
        onChanged: (value) => settings.setExcludeStocksFromTotal(value, _db),
        activeThumbColor: colors.accent,
      ),
    );
  }

  /// Work-hours equivalent: toggle + hourly-rate input. On mobile both
  /// controls live in the same modal; on desktop the toggle sits inline and
  /// the rate input appears directly on the row once toggled on.
  Widget _buildWorkHoursTile(SettingsProvider settings, PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_work_hours'),
        onTap: () => _showWorkHoursModal(colors),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          title: Text(Translator.t('param_work_hours'),
              style: TextStyle(color: colors.text)),
          subtitle: Text(Translator.t('param_work_hours_desc'),
              style: TextStyle(color: colors.textSecondary, fontSize: 12)),
          trailing: Switch(
            value: settings.showWorkHours,
            onChanged: (value) => settings.setShowWorkHours(value, _db),
            activeThumbColor: colors.accent,
          ),
        ),
        if (settings.showWorkHours)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(Translator.t('param_work_hours_rate'),
                    style: TextStyle(
                        color: colors.textSecondary, fontSize: 13)),
                const SizedBox(height: 8),
                SizedBox(width: 260, child: _hourlyRateField(colors)),
              ],
            ),
          ),
      ],
    );
  }

  /// The hourly-rate input, shared by the desktop row and the mobile modal.
  /// The controller is created once and reused so typing (which saves on
  /// every keystroke and rebuilds the view) doesn't reset the field.
  Widget _hourlyRateField(PeadraColors c) {
    final ctrl = _hourlyRateCtrl ??= TextEditingController(
        text: context.read<SettingsProvider>().hourlyRate.toString());
    return TextField(
      controller: ctrl,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      decoration: InputDecoration(
        hintText: Translator.t('param_work_hours_rate'),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
        ),
        filled: true,
        fillColor: c.bg,
      ),
      onChanged: (v) {
        final rate = double.tryParse(v.trim().replaceFirst(',', '.'));
        if (rate != null && rate >= 0) {
          context.read<SettingsProvider>().setHourlyRate(rate, _db);
        }
      },
    );
  }

  void _showWorkHoursModal(PeadraColors colors) {
    _showMobileSetting(
      title: Translator.t('param_work_hours'),
      subtitle: Translator.t('param_work_hours_desc'),
      controlBuilder: (sheetCtx, c) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Selector<SettingsProvider, bool>(
            selector: (_, s) => s.showWorkHours,
            builder: (_, current, _) => SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: current,
              onChanged: (value) =>
                  context.read<SettingsProvider>().setShowWorkHours(value, _db),
              activeThumbColor: c.accent,
              title: Text(Translator.t('param_work_hours'),
                  style: TextStyle(color: c.text, fontSize: 14)),
            ),
          ),
          Text(Translator.t('param_work_hours_rate_desc'),
              style: TextStyle(color: c.textSecondary, fontSize: 13)),
          const SizedBox(height: 8),
          _hourlyRateField(c),
        ],
      ),
    );
  }

  Widget _buildNavOrderTile(SettingsProvider settings, PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_nav_order'),
        onTap: () => _showNavOrderModal(settings, colors),
      );
    }
    final firstNavViews = navViewsFor(settings.navOrder)
        .take(mobileNavBarSlots)
        .map((v) => v.label)
        .join(', ');

    return ListTile(
      title: Text(Translator.t('param_nav_order'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(
        firstNavViews.isEmpty
            ? Translator.t('param_nav_order_desc')
            : '${Translator.t('param_nav_order_desc')}\n$firstNavViews',
        style: TextStyle(color: colors.textSecondary, fontSize: 12),
      ),
      isThreeLine: true,
      trailing: Icon(Icons.swap_vert, color: colors.accent),
      onTap: () => _showNavOrderModal(settings, colors),
    );
  }

  /// Lets the user drag the mobile destinations into their preferred order:
  /// the first [mobileNavBarSlots] go into the bottom bar, the rest into the
  /// burger menu.
  void _showNavOrderModal(SettingsProvider settings, PeadraColors colors) {
    showPeadraModal(
      context: context,
      builder: (ctx) {
        // Working copy so a cancelled edit leaves the saved order untouched.
        final order = List<String>.of(settings.navOrder);

        return StatefulBuilder(
          builder: (ctx, setModalState) {
            final views = navViewsFor(order);
            final barCount = mobileNavBarSlots;

            void reset() =>
                setModalState(() => order
                  ..clear()
                  ..addAll(defaultNavOrder));

            return PeadraModal(
              title: Text(Translator.t('param_nav_order'),
                  style: TextStyle(color: colors.text)),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    Translator.t('param_nav_order_hint'),
                    style: TextStyle(
                        color: colors.textSecondary, fontSize: 12, height: 1.4),
                  ),
                  const SizedBox(height: 12),
                  ReorderableListView(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    buildDefaultDragHandles: false,
                    // onReorderItem already reports newIndex relative to
                    // the list without the dragged item.
                    onReorderItem: (oldIndex, newIndex) {
                      setModalState(() {
                        final item = order.removeAt(oldIndex);
                        order.insert(newIndex, item);
                      });
                    },
                    children: [
                      for (var i = 0; i < views.length; i++)
                        ListTile(
                          key: ValueKey(views[i].key),
                          contentPadding: EdgeInsets.zero,
                          leading: CircleAvatar(
                            radius: 14,
                            backgroundColor: i < barCount
                                ? colors.accent
                                : colors.placeholderColor,
                            child: Text(
                              '${i + 1}',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          title: Text(views[i].label,
                              style: TextStyle(color: colors.text)),
                          subtitle: Text(
                            i < barCount
                                ? Translator.t('param_nav_order_bar')
                                : Translator.t('param_nav_order_menu'),
                            style: TextStyle(
                                color: colors.textSecondary, fontSize: 11),
                          ),
                          trailing: ReorderableDragStartListener(
                            index: i,
                            child: Icon(Icons.drag_handle,
                                color: colors.placeholderColor),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  TextButton(
                    onPressed: reset,
                    child: Text(Translator.t('param_nav_order_reset'),
                        style: TextStyle(color: colors.textSecondary)),
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: Text(Translator.t('btn_cancel'),
                      style: TextStyle(color: colors.textSecondary)),
                ),
                ElevatedButton(
                  onPressed: () async {
                    final saved =
                        await settings.setNavOrder(order, _db);
                    if (!ctx.mounted) return;
                    Navigator.of(ctx).pop();
                    if (saved && mounted) {
                      PeadraNotification.show(context,
                          message: Translator.t('param_nav_order_saved'));
                    }
                  },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: colors.accent,
                    foregroundColor: Colors.white,
                  ),
                  child: Text(Translator.t('btn_save')),
                ),
              ],
            );
          },
        );
      },
    );
  }

  /// Mobile-only styled dropdown: full-width rounded field with a larger
  /// value and taller menu rows.
  Widget _styledDropdown<T>({
    required PeadraColors c,
    required T current,
    required List<DropdownMenuItem<T>> items,
    required ValueChanged<T> onChanged,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(
        color: c.bg,
        borderRadius: BorderRadius.circular(10),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<T>(
          value: current,
          isExpanded: true,
          itemHeight: 56,
          dropdownColor: c.surface,
          borderRadius: BorderRadius.circular(10),
          icon: Icon(Icons.expand_more, color: c.accent, size: 26),
          style: TextStyle(
            color: c.text,
            fontSize: 16,
            fontWeight: FontWeight.w600,
          ),
          items: items,
          onChanged: (v) {
            if (v != null) onChanged(v);
          },
        ),
      ),
    );
  }

  Widget _numberDropdown({
    required PeadraColors c,
    required int current,
    required List<int> values,
    required ValueChanged<int> onChanged,
  }) {
    return _styledDropdown<int>(
      c: c,
      current: current,
      items: values
          .map((n) => DropdownMenuItem<int>(
                value: n,
                child: Text('$n',
                    style: TextStyle(color: c.text, fontSize: 16)),
              ))
          .toList(),
      onChanged: onChanged,
    );
  }

  Widget _buildDisplayLimitTile(SettingsProvider settings, PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_display_limit'),
        onTap: () => _showMobileSetting(
          title: Translator.t('param_display_limit'),
          subtitle: Translator.t('param_display_limit_desc'),
          controlBuilder: (sheetCtx, c) =>
              Selector<SettingsProvider, int>(
            selector: (_, s) => s.displayLimit,
            builder: (_, current, _) => _numberDropdown(
              c: c,
              current: current,
              values: const [15, 30, 50, 100],
              onChanged: (v) => context
                  .read<SettingsProvider>()
                  .setDisplayLimit(v, _db),
            ),
          ),
        ),
      );
    }
    return ListTile(
      title: Text(Translator.t('param_display_limit'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_display_limit_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: DropdownButton<int>(
        value: settings.displayLimit,
        dropdownColor: colors.surface,
        style: TextStyle(color: colors.text),
        items: [15, 30, 50, 100]
            .map((n) => DropdownMenuItem(value: n, child: Text('$n')))
            .toList(),
        onChanged: (v) async {
          if (v != null) settings.setDisplayLimit(v, _db);
        },
      ),
    );
  }

  Widget _categoriesViewControl(PeadraColors c, String current) {
    Future<void> set(String v) =>
        context.read<SettingsProvider>().setCategoriesView(v, _db);
    return Container(
      decoration: BoxDecoration(
        color: c.bg,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: ResponsiveLayout.isPhone(context)
            ? MainAxisSize.max
            : MainAxisSize.min,
        children: [
          _buildPillButton(
            label: Translator.t('param_categories_descriptions'),
            icon: Icons.description,
            isSelected: current == 'descriptions',
            colors: c,
            onTap: () => set('descriptions'),
          ),
          _buildPillButton(
            label: Translator.t('param_categories_tags'),
            icon: Icons.tag,
            isSelected: current == 'tags',
            colors: c,
            onTap: () => set('tags'),
          ),
        ],
      ),
    );
  }

  Widget _buildCategoriesViewTile(SettingsProvider settings, PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_categories_view'),
        onTap: () => _showMobileSetting(
          title: Translator.t('param_categories_view'),
          subtitle: Translator.t('param_categories_view_desc'),
          controlBuilder: (sheetCtx, c) =>
              Selector<SettingsProvider, String>(
            selector: (_, s) => s.categoriesView,
            builder: (_, current, _) =>
                _categoriesViewControl(c, current),
          ),
        ),
      );
    }

    return ListTile(
      title: Text(Translator.t('param_categories_view'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_categories_view_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: _categoriesViewControl(colors, settings.categoriesView),
    );
  }

  Widget _dashboardPieViewControl(PeadraColors c, String current) {
    Future<void> set(String v) =>
        context.read<SettingsProvider>().setDashboardPieView(v, _db);
    return Container(
      decoration: BoxDecoration(
        color: c.bg,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: ResponsiveLayout.isPhone(context)
            ? MainAxisSize.max
            : MainAxisSize.min,
        children: [
          _buildPillButton(
            label: Translator.t('param_categories_descriptions'),
            icon: Icons.description,
            isSelected: current == 'descriptions',
            colors: c,
            onTap: () => set('descriptions'),
          ),
          _buildPillButton(
            label: Translator.t('param_categories_tags'),
            icon: Icons.tag,
            isSelected: current == 'tags',
            colors: c,
            onTap: () => set('tags'),
          ),
        ],
      ),
    );
  }

  Widget _buildDashboardPieViewTile(SettingsProvider settings, PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_dashboard_pie_view'),
        onTap: () => _showMobileSetting(
          title: Translator.t('param_dashboard_pie_view'),
          subtitle: Translator.t('param_dashboard_pie_view_desc'),
          controlBuilder: (sheetCtx, c) =>
              Selector<SettingsProvider, String>(
            selector: (_, s) => s.dashboardPieView,
            builder: (_, current, _) =>
                _dashboardPieViewControl(c, current),
          ),
        ),
      );
    }

    return ListTile(
      title: Text(Translator.t('param_dashboard_pie_view'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_dashboard_pie_view_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: _dashboardPieViewControl(colors, settings.dashboardPieView),
    );
  }

  Widget _buildLineChartDotsTile(SettingsProvider settings, PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_line_chart_dots'),
        trailing: _boolStateButton(
          colors,
          settings.lineChartDots,
          (value) => settings.setLineChartDots(value, _db),
        ),
      );
    }

    return ListTile(
      title: Text(Translator.t('param_line_chart_dots'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_line_chart_dots_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: Switch(
        value: settings.lineChartDots,
        onChanged: (value) => settings.setLineChartDots(value, _db),
        activeThumbColor: colors.accent,
      ),
    );
  }

  Widget _assetsGranularityControl(PeadraColors c, String current) {
    Future<void> set(String v) =>
        context.read<SettingsProvider>().setAssetsGranularity(v, _db);
    return Container(
      decoration: BoxDecoration(
        color: c.bg,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: ResponsiveLayout.isPhone(context)
            ? MainAxisSize.max
            : MainAxisSize.min,
        children: [
          _buildPillButton(
            label: Translator.t('param_assets_monthly'),
            icon: Icons.calendar_month,
            isSelected: current == 'monthly',
            colors: c,
            onTap: () => set('monthly'),
          ),
          _buildPillButton(
            label: Translator.t('param_assets_daily'),
            icon: Icons.today,
            isSelected: current == 'daily',
            colors: c,
            onTap: () => set('daily'),
          ),
        ],
      ),
    );
  }

  Widget _buildAssetsGranularityTile(
      SettingsProvider settings, PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_assets_granularity'),
        onTap: () => _showMobileSetting(
          title: Translator.t('param_assets_granularity'),
          subtitle: Translator.t('param_assets_granularity_desc'),
          controlBuilder: (sheetCtx, c) =>
              Selector<SettingsProvider, String>(
            selector: (_, s) => s.assetsGranularity,
            builder: (_, current, _) =>
                _assetsGranularityControl(c, current),
          ),
        ),
      );
    }

    return ListTile(
      title: Text(Translator.t('param_assets_granularity'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_assets_granularity_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: _assetsGranularityControl(colors, settings.assetsGranularity),
    );
  }

  Widget _monthModeControl(PeadraColors c, String current) {
    final isStrict = current == 'strict';
    Future<void> set(String v) =>
        context.read<SettingsProvider>().setMonthMode(v, _db);
    return Container(
      decoration: BoxDecoration(
        color: c.bg,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: ResponsiveLayout.isPhone(context)
            ? MainAxisSize.max
            : MainAxisSize.min,
        children: [
          _buildPillButton(
            label: Translator.t('param_calendar_month'),
            icon: Icons.calendar_month,
            isSelected: isStrict,
            colors: c,
            onTap: () => set('strict'),
          ),
          _buildPillButton(
            label: Translator.t('param_rolling_30'),
            icon: Icons.update,
            isSelected: !isStrict,
            colors: c,
            onTap: () => set('rolling'),
          ),
        ],
      ),
    );
  }

  Widget _buildMonthModeTile(SettingsProvider settings, PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_month_mode'),
        onTap: () => _showMobileSetting(
          title: Translator.t('param_month_mode'),
          subtitle: Translator.t('param_month_mode_desc'),
          controlBuilder: (sheetCtx, c) =>
              Selector<SettingsProvider, String>(
            selector: (_, s) => s.monthMode,
            builder: (_, current, _) => _monthModeControl(c, current),
          ),
        ),
      );
    }

    return ListTile(
      title: Text(Translator.t('param_month_mode'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_month_mode_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: _monthModeControl(colors, settings.monthMode),
    );
  }

  Widget _buildPillButton({
    required String label,
    required IconData icon,
    required bool isSelected,
    required PeadraColors colors,
    required VoidCallback onTap,
  }) {
    final isPhone = ResponsiveLayout.isPhone(context);
    final text = Text(
      label,
      maxLines: 2,
      textAlign: TextAlign.center,
      style: TextStyle(
        fontSize: isPhone ? 15 : 11,
        fontWeight: isPhone ? FontWeight.w500 : FontWeight.normal,
        color: isSelected ? Colors.white : colors.placeholderColor,
      ),
    );
    final button = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        padding: isPhone
            ? const EdgeInsets.symmetric(horizontal: 12, vertical: 12)
            : const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: isSelected ? colors.accent : Colors.transparent,
          borderRadius: BorderRadius.circular(isPhone ? 10 : 6),
        ),
        child: Row(
          mainAxisSize: isPhone ? MainAxisSize.max : MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon,
                size: isPhone ? 20 : 14,
                color: isSelected ? Colors.white : colors.placeholderColor),
            SizedBox(width: isPhone ? 8 : 4),
            isPhone ? Flexible(child: text) : text,
          ],
        ),
      ),
    );
    return isPhone
        ? Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: button,
            ),
          )
        : button;
  }

  Widget _buildMaxPieCategoriesTile(
      SettingsProvider settings, PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_max_categories'),
        onTap: () => _showMobileSetting(
          title: Translator.t('param_max_categories'),
          subtitle: Translator.t('param_max_categories_desc'),
          controlBuilder: (sheetCtx, c) =>
              Selector<SettingsProvider, int>(
            selector: (_, s) => s.maxPieCategories,
            builder: (_, current, _) => _numberDropdown(
              c: c,
              current: current,
              values: const [3, 5, 7, 10],
              onChanged: (v) => context
                  .read<SettingsProvider>()
                  .setMaxPieCategories(v, _db),
            ),
          ),
        ),
      );
    }
    return ListTile(
      title: Text(Translator.t('param_max_categories'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_max_categories_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: DropdownButton<int>(
        value: settings.maxPieCategories,
        dropdownColor: colors.surface,
        style: TextStyle(color: colors.text),
        items: [3, 5, 7, 10]
            .map((n) => DropdownMenuItem(value: n, child: Text('$n')))
            .toList(),
        onChanged: (v) async {
          if (v != null) settings.setMaxPieCategories(v, _db);
        },
      ),
    );
  }

  Future<void> _locateDatabase() async {
    final path = _db.dbPath;
    if (path == null) return;
    final dir = File(path).parent.path;
    if (Platform.isLinux) {
      await Process.run('xdg-open', [dir]);
    } else if (Platform.isMacOS) {
      await Process.run('open', [dir]);
    } else if (Platform.isWindows) {
      await Process.run('explorer', [dir]);
    }
  }

  Widget _locateDatabaseButton(PeadraColors c) {
    return ElevatedButton.icon(
      icon: const Icon(Icons.folder_open, color: Colors.white, size: 16),
      label: Text(Translator.t('param_locate_database'),
          style: const TextStyle(color: Colors.white, fontSize: 12)),
      style: ElevatedButton.styleFrom(
        backgroundColor: c.accent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
        ),
      ),
      onPressed: _locateDatabase,
    );
  }

  Widget _buildLocateDatabaseTile(PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_locate_database'),
        onTap: () => _showMobileSetting(
          title: Translator.t('param_locate_database'),
          subtitle: Translator.t('param_locate_database_desc'),
          controlBuilder: (sheetCtx, c) => _locateDatabaseButton(c),
        ),
      );
    }
    return ListTile(
      title: Text(Translator.t('param_locate_database'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_locate_database_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: _locateDatabaseButton(colors),
    );
  }

  Widget _buildSwitchBackupTile(PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      // The backup picker is already a modal with title/subtitle/control,
      // so open it directly for a one-step mobile flow.
      return _mobileSettingRow(
        colors,
        Translator.t('param_switch_backup'),
        onTap: () => _showSwitchBackupDialog(colors),
      );
    }

    final button = ElevatedButton.icon(
      icon: const Icon(Icons.restore, color: Colors.white, size: 16),
      label: Text(Translator.t('param_switch_backup'),
          style: const TextStyle(color: Colors.white, fontSize: 12)),
      style: ElevatedButton.styleFrom(
        backgroundColor: colors.accent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
        ),
      ),
      onPressed: () => _showSwitchBackupDialog(colors),
    );

    return ListTile(
      title: Text(Translator.t('param_switch_backup'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_switch_backup_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: button,
    );
  }

  void _showSwitchBackupDialog(PeadraColors colors) {
    final backups = _db.getBackups();

    if (backups.isEmpty) {
      PeadraNotification.show(context,
          message: Translator.t('param_switch_backup_no_backups'),
          type: NotificationType.warning);
      return;
    }

    showPeadraModal(
      context: context,
      builder: (ctx) => PeadraModal(
        title: Text(Translator.t('param_switch_backup_title'),
            style: TextStyle(color: colors.text)),
        content: SizedBox(
          width: double.maxFinite,
          child: ListView.builder(
            shrinkWrap: true,
            itemCount: backups.length,
            itemBuilder: (context, index) {
              final backup = backups[index];
              final fileName = backup.path.split(Platform.pathSeparator).last;
              final date = backup.lastModifiedSync();
              final dateStr = '${date.day.toString().padLeft(2, '0')}/${date.month.toString().padLeft(2, '0')}/${date.year} ${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';

              return Card(
                color: colors.bg,
                child: ListTile(
                  leading: Icon(Icons.storage, color: colors.accent),
                  title: Text(dateStr,
                      style: TextStyle(color: colors.text, fontSize: 14)),
                  subtitle: Text(fileName,
                      style: TextStyle(color: colors.textSecondary, fontSize: 11)),
                  trailing: Icon(Icons.chevron_right, color: colors.placeholderColor),
                  onTap: () {
                    Navigator.of(ctx).pop();
                    _confirmSwitchBackup(backup, colors);
                  },
                ),
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(Translator.t('btn_cancel'),
                style: TextStyle(color: colors.textSecondary)),
          ),
        ],
      ),
    );
  }

  void _confirmSwitchBackup(File backup, PeadraColors colors) {
    final fileName = backup.path.split(Platform.pathSeparator).last;

    showPeadraModal(
      context: context,
      builder: (ctx) => PeadraModal(
        title: Row(
          children: [
            Icon(Icons.warning, color: colors.warning),
            const SizedBox(width: 8),
            Expanded(
              child: Text(Translator.t('param_switch_backup_confirm'),
                  style: TextStyle(color: colors.text)),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(Translator.t('param_switch_backup_warning'),
                style: TextStyle(color: colors.text)),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: colors.bg,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  Icon(Icons.storage, color: colors.accent, size: 16),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(fileName,
                        style: TextStyle(color: colors.text, fontSize: 12)),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(Translator.t('btn_cancel'),
                style: TextStyle(color: colors.textSecondary)),
          ),
          ElevatedButton(
            onPressed: () async {
              Navigator.of(ctx).pop();
              try {
                await _db.switchToBackup(backup.path);
                if (mounted) {
                  PeadraNotification.show(context,
                      message: Translator.t('param_switch_backup_success'));
                  // Restart the app
                  exit(0);
                }
              } catch (e) {
                if (mounted) {
                  PeadraNotification.show(context,
                      message: e.toString(), type: NotificationType.error);
                }
              }
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: colors.warning,
              foregroundColor: Colors.white,
            ),
            child: Text(Translator.t('param_switch_backup_confirm')),
          ),
        ],
      ),
    );
  }

  Widget _buildUsernameTile(PeadraColors colors) {
    // Narrow rebuilds: only this tile rebuilds when username/userId change,
    // not the whole page.
    return Selector<AuthProvider, (String, String?)>(
      selector: (_, auth) => (auth.username, auth.userId),
      builder: (context, data, _) {
        final username = data.$1;
        final userId = data.$2;
        final controller =
            _usernameCtrl ??= TextEditingController(text: username);
        return _buildUsernameContent(colors, controller, username, userId);
      },
    );
  }

  Future<void> _saveUsername(String value, String username, String? userId) async {
    if (value.trim().isEmpty || value.trim() == username || userId == null) {
      return;
    }
    try {
      final success =
          await _authService.updateUsername(userId, value.trim());
      if (success && mounted) {
        context.read<AuthProvider>().setUsername(value.trim());
        PeadraNotification.show(
            context, message: Translator.t('param_username_saved'));
      }
    } catch (e) {
      if (mounted) {
        PeadraNotification.show(context,
            message: e.toString(), type: NotificationType.error);
      }
    }
  }

  Widget _usernameField(PeadraColors c, TextEditingController controller,
      String username, String? userId,
      {bool fullWidth = false}) {
    return SizedBox(
      width: fullWidth ? double.infinity : 180,
      child: TextField(
        controller: controller,
        style: TextStyle(color: c.text),
        maxLength: 50,
        decoration: InputDecoration(
          isDense: true,
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
            borderSide: BorderSide(color: c.borderColor),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
            borderSide: BorderSide(color: c.borderColor),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
            borderSide: BorderSide(color: c.accent),
          ),
          filled: true,
          fillColor: c.bg,
        ),
        onSubmitted: (value) => _saveUsername(value, username, userId),
      ),
    );
  }

  Widget _buildUsernameContent(PeadraColors colors,
      TextEditingController controller, String username, String? userId) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_username'),
        onTap: () => _showMobileSetting(
          title: Translator.t('param_username'),
          subtitle: Translator.t('param_username_desc'),
          controlBuilder: (sheetCtx, c) =>
              _usernameField(c, controller, username, userId, fullWidth: true),
        ),
      );
    }

    return ListTile(
      title: Text(Translator.t('param_username'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_username_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: _usernameField(colors, controller, username, userId),
    );
  }

  Widget _buildPasswordTile(PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      // The change-password form is already a modal: open it directly.
      return _mobileSettingRow(
        colors,
        Translator.t('param_password'),
        onTap: () => _showChangePasswordDialog(colors),
      );
    }

    final changeButton = ElevatedButton.icon(
      icon: const Icon(Icons.lock, color: Colors.white, size: 16),
      label: Text(Translator.t('param_change_password'),
          style: const TextStyle(color: Colors.white, fontSize: 12)),
      style: ElevatedButton.styleFrom(
        backgroundColor: colors.accent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
        ),
      ),
      onPressed: () => _showChangePasswordDialog(colors),
    );

    return ListTile(
      title: Text(Translator.t('param_password'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_password_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: changeButton,
    );
  }

  void _showChangePasswordDialog(PeadraColors colors) {
    final oldPasswordController = TextEditingController();
    final newPasswordController = TextEditingController();
    final confirmPasswordController = TextEditingController();

    showPeadraModal(
      context: context,
      builder: (ctx) {
        bool obscureOld = true;
        bool obscureNew = true;
        bool obscureConfirm = true;
        return PeadraModal(
          title: Text(Translator.t('param_change_password'),
              style: TextStyle(color: colors.text)),
          content: StatefulBuilder(
            builder: (ctx, setDialogState) {
              return SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(
                      controller: oldPasswordController,
                      obscureText: obscureOld,
                      maxLength: 128,
                      style: TextStyle(color: colors.text),
                      decoration: InputDecoration(
                        labelText: Translator.t('param_old_password'),
                        labelStyle: TextStyle(color: colors.textSecondary),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                        filled: true,
                        fillColor: colors.bg,
                        suffixIcon: IconButton(
                          icon: Icon(
                            obscureOld ? Icons.visibility_off : Icons.visibility,
                            color: colors.textSecondary,
                          ),
                          onPressed: () => setDialogState(() => obscureOld = !obscureOld),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: newPasswordController,
                      obscureText: obscureNew,
                      maxLength: 128,
                      style: TextStyle(color: colors.text),
                      decoration: InputDecoration(
                        labelText: Translator.t('param_new_password'),
                        labelStyle: TextStyle(color: colors.textSecondary),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                        filled: true,
                        fillColor: colors.bg,
                        suffixIcon: IconButton(
                          icon: Icon(
                            obscureNew ? Icons.visibility_off : Icons.visibility,
                            color: colors.textSecondary,
                          ),
                          onPressed: () => setDialogState(() => obscureNew = !obscureNew),
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: confirmPasswordController,
                      obscureText: obscureConfirm,
                      maxLength: 128,
                      style: TextStyle(color: colors.text),
                      decoration: InputDecoration(
                        labelText: Translator.t('param_password_confirm'),
                        labelStyle: TextStyle(color: colors.textSecondary),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                        filled: true,
                        fillColor: colors.bg,
                        suffixIcon: IconButton(
                          icon: Icon(
                            obscureConfirm ? Icons.visibility_off : Icons.visibility,
                            color: colors.textSecondary,
                          ),
                          onPressed: () => setDialogState(() => obscureConfirm = !obscureConfirm),
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: Text(Translator.t('btn_cancel'),
                      style: TextStyle(color: colors.textSecondary)),
                ),
                ElevatedButton(
                  onPressed: () async {
                    final oldPass = oldPasswordController.text;
                    final newPass = newPasswordController.text;
                    final confirmPass = confirmPasswordController.text;

                    if (oldPass.isEmpty || newPass.isEmpty) {
                      PeadraNotification.show(context, message: Translator.t('param_password_empty'), type: NotificationType.warning);
                      return;
                    }
                    if (newPass != confirmPass) {
                      PeadraNotification.show(context, message: Translator.t('param_password_mismatch'), type: NotificationType.warning);
                      return;
                    }

                    try {
                      final auth = context.read<AuthProvider>();
                      final settings = context.read<SettingsProvider>();
                      final success = await _authService.updatePassword(
                          auth.userId!, oldPass, newPass);
                      if (success && mounted) {
                        await _biometricService.clearCredentials();
                        await settings.setBiometricEnabled(false, _db);
                        if (!ctx.mounted || !mounted) return;
                        Navigator.of(ctx).pop();
                        PeadraNotification.show(context, message: Translator.t('param_biometric_re_enable'), type: NotificationType.warning);
                      }
                    } catch (e) {
                      if (mounted) {
                        PeadraNotification.show(context, message: Translator.t('param_old_password_incorrect'), type: NotificationType.error);
                      }
                    }
                  },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: colors.accent,
                    foregroundColor: Colors.white,
                  ),
                  child: Text(Translator.t('param_btn_save')),
                ),
              ],
        );
      },
    );
  }

  Future<void> _setBiometricEnabled(
      bool value, SettingsProvider settings) async {
    if (value) {
      final authenticated = await _biometricService.authenticate(
        reason: Translator.t('param_biometric_desc'),
      );
      if (!authenticated) {
        if (mounted) {
          PeadraNotification.show(context,
              message: Translator.t('param_biometric_failed'),
              type: NotificationType.error);
        }
        return;
      }
      if (!mounted) return;
      final auth = context.read<AuthProvider>();
      await _biometricService.saveCredentials(
          auth.userId!, auth.username,
          encryptionKey: _db.encryptionKey);
      await settings.setBiometricEnabled(true, _db);
      if (mounted) {
        PeadraNotification.show(context,
            message: Translator.t('param_biometric_enabled'));
      }
    } else {
      await _biometricService.clearCredentials();
      await settings.setBiometricEnabled(false, _db);
      if (mounted) {
        PeadraNotification.show(context,
            message: Translator.t('param_biometric_disabled'));
      }
    }
  }

  Widget _buildBiometricTile(SettingsProvider settings, PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_biometric'),
        trailing: _boolStateButton(
          colors,
          settings.biometricEnabled,
          (value) => _setBiometricEnabled(
              value, context.read<SettingsProvider>()),
        ),
      );
    }

    return ListTile(
      title: Text(Translator.t('param_biometric'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_biometric_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: Switch(
        value: settings.biometricEnabled,
        onChanged: (value) => _setBiometricEnabled(value, settings),
        activeThumbColor: colors.accent,
      ),
    );
  }

  Widget _buildPairTile(PeadraColors colors) {
    void open() {
      Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => const QrPairingScreen()),
      );
    }

    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(colors, Translator.t('sync_pair'), onTap: open);
    }
    return ListTile(
      title: Text(Translator.t('sync_pair'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('sync_pair_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: Icon(Icons.chevron_right, color: colors.placeholderColor),
      onTap: open,
    );
  }

  Widget _buildScanTile(PeadraColors colors) {
    void open() {
      Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => const ScannerScreen()),
      );
    }

    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(colors, Translator.t('sync_scan'), onTap: open);
    }
    return ListTile(
      title: Text(Translator.t('sync_scan'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('sync_scan_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: Icon(Icons.chevron_right, color: colors.placeholderColor),
      onTap: open,
    );
  }

  Widget _buildManagePeersTile(PeadraColors colors) {
    void open() {
      Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => const PeersListScreen()),
      );
    }

    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
          colors, Translator.t('sync_manage'),
          onTap: open);
    }
    return ListTile(
      title: Text(Translator.t('sync_manage'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('sync_manage_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: Icon(Icons.chevron_right, color: colors.placeholderColor),
      onTap: open,
    );
  }

  Widget _buildImportTile(PeadraColors colors) {
    void open() {
      Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => const ImportDataView()),
      );
    }

    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(colors, Translator.t('btn_import'), onTap: open);
    }
    return ListTile(
      title: Text(Translator.t('btn_import'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('import_select_csv_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: Icon(Icons.chevron_right, color: colors.placeholderColor),
      onTap: open,
    );
  }

  Widget _buildExportCsvTile(PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      // The account picker is already a modal: open it directly.
      return _mobileSettingRow(
        colors,
        '${Translator.t('btn_export')} CSV',
        onTap: () => _showExportAccountDialog(colors),
      );
    }
    return ListTile(
      title: Text('${Translator.t('btn_export')} CSV',
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('btn_export_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      onTap: () => _showExportAccountDialog(colors),
    );
  }

  /// Account picker for CSV export. The import handles a single account, so
  /// the export is scoped to one account to keep the round-trip exact.
  Future<void> _showExportAccountDialog(PeadraColors colors) async {
    List<Account> accounts;
    try {
      accounts = await _db.getAllAccounts();
    } catch (e) {
      if (mounted) {
        PeadraNotification.show(context, message: Translator.t('msg_export_error'), type: NotificationType.error);
      }
      return;
    }
    if (!mounted) return;

    if (accounts.isEmpty) {
      PeadraNotification.show(context,
          message: Translator.t('export_no_accounts'),
          type: NotificationType.warning);
      return;
    }

    String selectedId = accounts.first.id!;

    final confirmed = await showPeadraModal<bool>(
      context: context,
      builder: (ctx) {
        String localSelected = selectedId;
        return PeadraModal(
          title: Text('${Translator.t('btn_export')} CSV',
              style: TextStyle(color: colors.text)),
          content: _ExportAccountPicker(
            accounts: accounts,
            initialId: localSelected,
            onChanged: (v) => selectedId = v,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(Translator.t('btn_cancel'),
                  style: TextStyle(color: colors.textSecondary)),
            ),
            ElevatedButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              style: ElevatedButton.styleFrom(
                backgroundColor: colors.accent,
                foregroundColor: Colors.white,
              ),
              child: Text(Translator.t('btn_export')),
            ),
          ],
        );
      },
    );

    if (confirmed != true || !mounted) return;

    final account = accounts.firstWhere((a) => a.id == selectedId,
        orElse: () => accounts.first);
    try {
      final exportService = ExportService();
      final content =
          await exportService.exportToCsv(accountId: account.id!);
      final timestamp =
          DateTime.now().toIso8601String().substring(0, 19).replaceAll(':', '-');
      final path = await exportService.saveToFile(
        content: content,
        format: 'csv',
        fileName: exportService.exportFileName(account.name, timestamp),
      );
      if (mounted && path != null) {
        LogService().log('CSV exported to: $path');
        final isMobile = Platform.isAndroid || Platform.isIOS;
        final message = isMobile
            ? Translator.t('msg_export_success_mobile')
            : Translator.t('msg_export_success').replaceAll('{file_path}', path);
        PeadraNotification.show(context, message: message);
      }
    } catch (e) {
      if (mounted) {
        PeadraNotification.show(context, message: Translator.t('msg_export_error'), type: NotificationType.error);
      }
    }
  }

  Future<void> _exportLogs() async {
    try {
      final isMobile = Platform.isAndroid || Platform.isIOS;
      final content = LogService().buildContent();

      if (isMobile) {
        final path = await LogService().export();
        LogService().log('Session logs exported to: $path');
        if (mounted) {
          PeadraNotification.show(context,
              message: Translator.t('msg_export_success_mobile')
                  .replaceAll('CSV', 'logs'));
        }
      } else {
        final exportService = ExportService();
        final path = await exportService.saveToFile(
            content: content, format: 'txt', fileName: 'peadra_log.txt');
        if (mounted && path != null) {
          LogService().log('Session logs exported to: $path');
          PeadraNotification.show(context,
              message: Translator.t('msg_export_success')
                  .replaceAll('{file_path}', path));
        }
      }
    } catch (e) {
      if (mounted) {
        PeadraNotification.show(context,
            message: Translator.t('msg_export_error'),
            type: NotificationType.error);
      }
    }
  }

  Widget _exportLogsButton(PeadraColors c) {
    return ElevatedButton.icon(
      icon: const Icon(Icons.download_outlined,
          color: Colors.white, size: 16),
      label: Text(Translator.t('param_export_logs'),
          style: const TextStyle(color: Colors.white, fontSize: 12)),
      style: ElevatedButton.styleFrom(
        backgroundColor: c.accent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
        ),
      ),
      onPressed: () async {
        if (ResponsiveLayout.isPhone(context)) {
          Navigator.of(context).pop();
        }
        await _exportLogs();
      },
    );
  }

  Widget _buildExportLogsTile(PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_export_logs'),
        onTap: () => _showMobileSetting(
          title: Translator.t('param_export_logs'),
          subtitle: Translator.t('param_export_logs_desc'),
          controlBuilder: (sheetCtx, c) => _exportLogsButton(c),
        ),
      );
    }
    return ListTile(
      title: Text(Translator.t('param_export_logs'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_export_logs_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      onTap: _exportLogs,
    );
  }

  Widget _buildDeleteAccountTile(PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      // The delete confirmation is already a modal: open it directly.
      return _mobileSettingRow(
        colors,
        Translator.t('param_delete_account'),
        titleColor: colors.error,
        onTap: () => _showDeleteAccountDialog(colors),
      );
    }

    final deleteButton = ElevatedButton.icon(
      icon: const Icon(Icons.delete, color: Colors.white, size: 16),
      label: Text(Translator.t('param_delete_account'),
          style: const TextStyle(color: Colors.white, fontSize: 12)),
      style: ElevatedButton.styleFrom(
        backgroundColor: colors.deleteColor,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
        ),
      ),
      onPressed: () => _showDeleteAccountDialog(colors),
    );

    return ListTile(
      title: Text(Translator.t('param_delete_account'),
          style: TextStyle(color: colors.error)),
      subtitle: Text(Translator.t('param_delete_account_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: deleteButton,
    );
  }

  Widget _buildVersionTile(PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_version'),
        trailing: Text(
          _currentVersion.isNotEmpty ? 'v$_currentVersion' : '...',
          style: TextStyle(
            color: colors.textSecondary,
            fontSize: 14,
            fontWeight: FontWeight.w500,
          ),
        ),
      );
    }
    return ListTile(
      title: Text(Translator.t('param_version'),
          style: TextStyle(color: colors.text)),
      trailing: Text(
        _currentVersion.isNotEmpty ? 'v$_currentVersion' : '...',
        style: TextStyle(
          color: colors.textSecondary,
          fontSize: 14,
          fontWeight: FontWeight.w500,
        ),
      ),
    );
  }

  Widget _buildCheckUpdateTile(PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      final isChecking = _updateStatus == _UpdateStatus.checking;
      final status =
          _updateStatus == _UpdateStatus.upToDate ||
                  _updateStatus == _UpdateStatus.error
              ? _updateStatusText(colors)
              : '';
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ElevatedButton.icon(
              icon: isChecking
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : const Icon(Icons.refresh, color: Colors.white, size: 16),
              label: Text(
                isChecking
                    ? Translator.t('param_update_status_checking')
                    : Translator.t('param_check_updates'),
                style: const TextStyle(color: Colors.white, fontSize: 13),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: colors.accent,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
                padding: const EdgeInsets.symmetric(vertical: 12),
              ),
              onPressed: isChecking ? null : _checkForUpdate,
            ),
            if (status.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                status,
                textAlign: TextAlign.center,
                style:
                    TextStyle(color: colors.textSecondary, fontSize: 12),
              ),
            ],
          ],
        ),
      );
    }
    final isChecking = _updateStatus == _UpdateStatus.checking;
    return ListTile(
      title: Text(Translator.t('param_check_updates'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(_updateStatusText(colors),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: isChecking
          ? SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: colors.accent,
              ),
            )
          : IconButton(
              icon: Icon(Icons.refresh, color: colors.accent),
              onPressed: _checkForUpdate,
            ),
    );
  }

  Widget _buildHideUpdateNotificationsTile(SettingsProvider settings, PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_hide_update_notifications'),
        trailing: _boolStateButton(
          colors,
          !settings.hideUpdateNotifications,
          (enabled) => settings.setHideUpdateNotifications(!enabled, _db),
        ),
      );
    }

    return ListTile(
      title: Text(Translator.t('param_hide_update_notifications'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_hide_update_notifications_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: Switch(
        value: !settings.hideUpdateNotifications,
        onChanged: (value) => settings.setHideUpdateNotifications(!value, _db),
        activeThumbColor: colors.accent,
      ),
    );
  }

  Widget _buildShowWhatsNewTile(SettingsProvider settings, PeadraColors colors) {
    if (ResponsiveLayout.isPhone(context)) {
      return _mobileSettingRow(
        colors,
        Translator.t('param_show_whats_new'),
        trailing: _boolStateButton(
          colors,
          settings.showWhatsNew,
          (enabled) => settings.setShowWhatsNew(enabled, _db),
        ),
      );
    }

    return ListTile(
      title: Text(Translator.t('param_show_whats_new'),
          style: TextStyle(color: colors.text)),
      subtitle: Text(Translator.t('param_show_whats_new_desc'),
          style: TextStyle(color: colors.textSecondary, fontSize: 12)),
      trailing: Switch(
        value: settings.showWhatsNew,
        onChanged: (value) => settings.setShowWhatsNew(value, _db),
        activeThumbColor: colors.accent,
      ),
    );
  }

  Widget _updateAvailableControl(PeadraColors c, UpdateInfo update) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextButton(
                onPressed: () => showChangelogModal(
                  context: context,
                  colors: c,
                  version: update.version,
                  notes: update.releaseNotes,
                ),
                child: Text(
                  Translator.t('param_see_whats_new'),
                  style: TextStyle(color: c.success, fontSize: 12),
                ),
              ),
              const SizedBox(width: 8),
              ElevatedButton.icon(
                icon:
                    const Icon(Icons.open_in_new, color: Colors.white, size: 16),
                label: Text(Translator.t('param_install_update'),
                    style:
                        const TextStyle(color: Colors.white, fontSize: 12)),
                style: ElevatedButton.styleFrom(
                  backgroundColor: c.success,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
                onPressed: () => Platform.isAndroid
                    ? _updateService.openPlayStore()
                    : _updateService.openDownloadUrl(update.downloadUrl),
              ),
            ],
          ),
        ),
        if (Platform.isAndroid) ...[
          const SizedBox(height: 4),
          Center(
            child: TextButton.icon(
              icon: Icon(Icons.download_outlined,
                  color: c.success, size: 16),
              label: Text(Translator.t('param_install_apk_github'),
                  style:
                      TextStyle(color: c.success, fontSize: 12)),
              onPressed: () =>
                  _updateService.openDownloadUrl(update.downloadUrl),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildUpdateAvailableTile(PeadraColors colors, UpdateInfo update) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.download, color: colors.success, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  Translator.t('param_update_status_available', params: {'version': update.version}),
                  style: TextStyle(color: colors.success, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          _updateAvailableControl(colors, update),
        ],
      ),
    );
  }

  String _updateStatusText(PeadraColors colors) {
    switch (_updateStatus) {
      case _UpdateStatus.idle:
        return Translator.t('param_update_status_idle');
      case _UpdateStatus.checking:
        return Translator.t('param_update_status_checking');
      case _UpdateStatus.available:
        return '';
      case _UpdateStatus.upToDate:
        return Translator.t('param_update_status_up_to_date');
      case _UpdateStatus.error:
        return Translator.t('param_update_status_error', params: {'error': ''});
    }
  }

  void _showDeleteAccountDialog(PeadraColors colors) {
    final passwordController = TextEditingController();

    showPeadraModal(
      context: context,
      builder: (ctx) {
        bool obscureDelete = true;
        return PeadraModal(
          title: Row(
            children: [
              Icon(Icons.warning, color: colors.error),
              const SizedBox(width: 8),
              Text(Translator.t('param_delete_confirm'),
                  style: TextStyle(color: colors.error)),
            ],
          ),
          content: StatefulBuilder(
            builder: (ctx, setDialogState) {
              return SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(Translator.t('param_delete_warning'),
                        style: TextStyle(color: colors.text)),
                    const SizedBox(height: 16),
                    Text(Translator.t('param_delete_password_prompt'),
                        style: TextStyle(color: colors.text)),
                    const SizedBox(height: 8),
                    TextField(
                      controller: passwordController,
                      obscureText: obscureDelete,
                      maxLength: 128,
                      style: TextStyle(color: colors.text),
                      decoration: InputDecoration(
                        labelText: Translator.t('param_password'),
                        labelStyle: TextStyle(color: colors.placeholderColor),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                        filled: true,
                        fillColor: colors.bg,
                        suffixIcon: IconButton(
                          icon: Icon(
                            obscureDelete ? Icons.visibility_off : Icons.visibility,
                            color: colors.placeholderColor,
                          ),
                        onPressed: () => setDialogState(() => obscureDelete = !obscureDelete),
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(Translator.t('btn_cancel'),
                style: TextStyle(color: colors.placeholderColor)),
          ),
          ElevatedButton(
            onPressed: () async {
              final password = passwordController.text;
              if (password.isEmpty) {
                PeadraNotification.show(context, message: Translator.t('param_delete_password_required'), type: NotificationType.warning);
                return;
              }

              try {
                final success = await _db.deleteUserAccount(password);
                if (success && mounted) {
                  if (!ctx.mounted || !mounted) return;
                  Navigator.of(ctx).pop();
                  final auth = context.read<AuthProvider>();
                  auth.logout(_db);
                  Navigator.of(context).pushAndRemoveUntil(
                    MaterialPageRoute(builder: (_) => const LoginView()),
                    (route) => false,
                  );
                } else if (mounted) {
                  PeadraNotification.show(context, message: Translator.t('param_delete_password_incorrect'), type: NotificationType.error);
                }
              } catch (e) {
                if (mounted) {
                  PeadraNotification.show(context, message: e.toString(), type: NotificationType.error);
                }
              }
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: colors.deleteColor,
              foregroundColor: Colors.white,
            ),
            child: Text(Translator.t('param_delete_confirm')),
          ),
        ],
        );
      },
    );
  }
}

enum _UpdateStatus { idle, checking, available, upToDate, error }

class _ExportAccountPicker extends StatefulWidget {
  final List<Account> accounts;
  final String initialId;
  final ValueChanged<String> onChanged;

  const _ExportAccountPicker({
    required this.accounts,
    required this.initialId,
    required this.onChanged,
  });

  @override
  State<_ExportAccountPicker> createState() => _ExportAccountPickerState();
}

class _ExportAccountPickerState extends State<_ExportAccountPicker> {
  late String _selectedId;

  @override
  void initState() {
    super.initState();
    _selectedId = widget.initialId;
  }

  @override
  Widget build(BuildContext context) {
    final themeName = context.watch<ThemeProvider>().themeName;
    final colors = PeadraTheme.getColors(themeName);
    return DropdownButtonFormField<String>(
      initialValue: _selectedId,
      isExpanded: true,
      decoration: InputDecoration(
        labelText: Translator.t('export_select_account'),
        labelStyle: TextStyle(color: colors.placeholderColor),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
        filled: true,
        fillColor: colors.bg,
      ),
      dropdownColor: colors.surface,
      style: TextStyle(color: colors.text),
      items: widget.accounts
          .map((a) => DropdownMenuItem(
                value: a.id,
                child:
                    Text(a.name, overflow: TextOverflow.ellipsis),
              ))
          .toList(),
      onChanged: (v) {
        if (v == null) return;
        setState(() => _selectedId = v);
        widget.onChanged(v);
      },
    );
  }
}
