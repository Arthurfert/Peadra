import 'package:decimal/decimal.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:peadra/core/utils/amount_input.dart';

void main() {
  group('CommaToDotFormatter', () {
    test('rewrites commas as periods', () {
      const formatter = CommaToDotFormatter();
      final result = formatter.formatEditUpdate(
        TextEditingValue.empty,
        const TextEditingValue(
          text: '12,50',
          selection: TextSelection.collapsed(offset: 5),
        ),
      );
      expect(result.text, '12.50');
      expect(result.selection.baseOffset, 5);
    });

    test('leaves dot input untouched', () {
      const formatter = CommaToDotFormatter();
      const value = TextEditingValue(
        text: '12.50',
        selection: TextSelection.collapsed(offset: 5),
      );
      expect(formatter.formatEditUpdate(TextEditingValue.empty, value), value);
    });
  });

  group('parseAmountInput', () {
    test('accepts dot or comma decimals', () {
      expect(parseAmountInput('12.50'), Decimal.parse('12.50'));
      expect(parseAmountInput('12,50'), Decimal.parse('12.50'));
      expect(parseAmountInput('-12,5'), Decimal.parse('-12.5'));
    });

    test('handles thousands separators', () {
      expect(parseAmountInput('1.234,56'), Decimal.parse('1234.56'));
      expect(parseAmountInput('1,234.56'), Decimal.parse('1234.56'));
      expect(parseAmountInput('1.234.567'), Decimal.parse('1234567'));
      expect(parseAmountInput('1 234,56'), Decimal.parse('1234.56'));
    });

    test('handles the formatter output for grouped input', () {
      // Typing 1.234,56 through CommaToDotFormatter yields 1.234.56.
      expect(parseAmountInput('1.234.56'), Decimal.parse('1234.56'));
    });

    test('returns null for empty or invalid input', () {
      expect(parseAmountInput(''), isNull);
      expect(parseAmountInput('   '), isNull);
      expect(parseAmountInput('abc'), isNull);
    });
  });
}
