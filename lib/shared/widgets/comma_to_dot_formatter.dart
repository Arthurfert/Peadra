import 'package:flutter/services.dart';

/// Rewrites typed or pasted commas as periods so an amount like "5,20"
/// becomes "5.20" and parses with a plain decimal point, whatever the
/// keyboard's locale decimal separator is.
class CommaToDotFormatter extends TextInputFormatter {
  const CommaToDotFormatter();

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    if (!newValue.text.contains(',')) return newValue;
    final text = newValue.text.replaceAll(',', '.');
    return TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(
        offset: newValue.selection.baseOffset.clamp(0, text.length),
      ),
    );
  }
}
