import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show GlobalCupertinoLocalizations;
import 'package:flutter_localizations/flutter_localizations.dart'
    hide GlobalMaterialLocalizations, GlobalCupertinoLocalizations;
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'core/providers/auth_provider.dart';
import 'core/providers/theme_provider.dart';
import 'core/providers/language_provider.dart';
import 'core/providers/settings_provider.dart';
import 'core/providers/update_provider.dart';
import 'core/database/database_manager.dart';
import 'core/theme/peadra_colors.dart';
import 'core/services/log_service.dart';
import 'features/auth/presentation/login_view.dart';

void main() async {
  runZonedGuarded(() async {
    WidgetsFlutterBinding.ensureInitialized();
    if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
      try {
        sqfliteFfiInit();
      } catch (e) {
        stderr.writeln('sqfliteFfiInit failed: $e');
      }
      databaseFactory = databaseFactoryFfi;
    }

    final db = DatabaseManager.instance;
    await db.database;

    runApp(
      MultiProvider(
        providers: [
          ChangeNotifierProvider(create: (_) => AuthProvider()),
          ChangeNotifierProvider(create: (_) => ThemeProvider()),
          ChangeNotifierProvider(create: (_) => LanguageProvider()),
          ChangeNotifierProvider(create: (_) => SettingsProvider()),
          ChangeNotifierProvider(create: (_) => UpdateProvider()),
        ],
        child: const PeadraApp(),
      ),
    );

    unawaited(_runStartupBackup(db));
  }, (error, stack) {
    LogService().error('Uncaught async error: $error', stack.toString());
    try {
      stderr.writeln('Peadra fatal error: $error');
      stderr.writeln(stack);
    } catch (_) {
      // stderr unavailable.
    }
  });
}

Future<void> _runStartupBackup(DatabaseManager db) async {
  try {
    await db.backup();
  } catch (e) {
    LogService().error('Startup backup failed: $e', '');
  }
}

class PeadraApp extends StatelessWidget {
  const PeadraApp({super.key});

  @override
  Widget build(BuildContext context) {
    final themeProvider = context.watch<ThemeProvider>();
    final languageProvider = context.watch<LanguageProvider>();
    final colors = PeadraTheme.getColors(themeProvider.themeName);

    final locale = switch (languageProvider.language) {
      'fr' => const Locale('fr', 'FR'),
      'es' => const Locale('es', 'ES'),
      'ja' => const Locale('ja', 'JP'),
      'zh' => const Locale('zh', 'CN'),
      'de' => const Locale('de', 'DE'),
      _ => const Locale('en', 'US'),
    };

    return MaterialApp(
      title: 'Peadra',
      debugShowCheckedModeBanner: false,
      locale: locale,
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: const [
        Locale('en', 'US'),
        Locale('fr', 'FR'),
        Locale('es', 'ES'),
        Locale('ja', 'JP'),
        Locale('zh', 'CN'),
        Locale('de', 'DE'),
      ],
      themeMode: themeProvider.themeMode,
      theme: ThemeData(
        useMaterial3: true,
        colorSchemeSeed: colors.accent,
        brightness: Brightness.light,
        scaffoldBackgroundColor: colors.bg,
        cardColor: colors.surface,
      ),
      darkTheme: ThemeData(
        useMaterial3: true,
        colorSchemeSeed: colors.accent,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: colors.bg,
        cardColor: colors.surface,
      ),
      home: const LoginView(),
    );
  }
}
