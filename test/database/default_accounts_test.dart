import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:peadra/core/database/database_manager.dart';
import 'package:peadra/core/i18n/translator.dart';

void main() {
  sqfliteFfiInit();

  test('ensureDefaultAccounts names defaults in the active language', () async {
    final db = DatabaseManager.instance;
    await db.openInMemoryForTest(
        userId: 'user-${DateTime.now().microsecondsSinceEpoch}');
    Translator.setLanguage('fr');
    addTearDown(() => Translator.setLanguage('en'));

    await db.ensureDefaultAccounts();
    final names = (await db.getAllAccounts()).map((a) => a.name).toList();
    expect(names, containsAll([
      'Compte courant',
      "Compte d'épargne A",
      "Compte d'épargne B",
    ]));

    // Existing accounts mean the defaults must not be seeded again.
    await db.addAccount('Extra', '#000000', 'savings', 'EUR');
    await db.ensureDefaultAccounts();
    expect(await db.getAllAccounts(), hasLength(4));
  });

  test('setUserId no longer seeds default accounts', () async {
    final db = DatabaseManager.instance;
    await db.openInMemoryForTest();
    db.setUserId('user-${DateTime.now().microsecondsSinceEpoch}');
    expect(await db.getAllAccounts(), isEmpty);
  });
}
