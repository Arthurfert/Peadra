import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:peadra/core/providers/theme_provider.dart';
import 'package:peadra/core/theme/peadra_colors.dart';
import 'package:peadra/shared/widgets/changelog_modal.dart';
import 'package:peadra/shared/widgets/peadra_modal.dart';
import 'package:provider/provider.dart';

void main() {
  testWidgets('changelog modal renders as a dialog on desktop',
      (tester) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final colors = PeadraTheme.getColors('dark');
    await tester.pumpWidget(
      MultiProvider(
        providers: [ChangeNotifierProvider(create: (_) => ThemeProvider())],
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => showChangelogModal(
                    context: context,
                    colors: colors,
                    version: '2.7.1',
                    notes: '### New\n- Something.',
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('2.7.1 - What\'s new'), findsOneWidget);
    expect(find.textContaining('Something.'), findsOneWidget);
    expect(find.text('Understood'), findsOneWidget);
  });

  testWidgets('changelog modal renders in a bottom sheet on phones',
      (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final colors = PeadraTheme.getColors('dark');
    await tester.pumpWidget(
      MultiProvider(
        providers: [ChangeNotifierProvider(create: (_) => ThemeProvider())],
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => showChangelogModal(
                    context: context,
                    colors: colors,
                    version: '2.7.1',
                    notes: '### New\n- Something.',
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('2.7.1 - What\'s new'), findsOneWidget);
    expect(find.textContaining('Something.'), findsOneWidget);
    expect(find.text('Understood'), findsOneWidget);
    // The sheet is sized to its content, not to the sheet max height.
    expect(tester.getSize(find.byType(PeadraModal)).height, lessThan(400));
  });
}
