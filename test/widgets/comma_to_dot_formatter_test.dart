import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:peadra/shared/widgets/comma_to_dot_formatter.dart';

void main() {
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
}
