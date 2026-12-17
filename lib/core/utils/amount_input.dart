import 'package:decimal/decimal.dart';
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

/// Parses a user-typed amount accepting both `.` and `,` as decimal or
/// thousands separators:
/// `12,50` → 12.50, `1.234,56` → 1234.56, `1,234.56` → 1234.56,
/// `1.234.567` → 1234567.
Decimal? parseAmountInput(String raw) {
  final s = raw.trim().replaceAll(RegExp(r'\s'), '');
  if (s.isEmpty) return null;
  final lastDot = s.lastIndexOf('.');
  final lastComma = s.lastIndexOf(',');
  var normalized = s;
  if (lastDot >= 0 && lastComma >= 0) {
    // Both separators present: the rightmost is the decimal one.
    if (lastComma > lastDot) {
      normalized = s.replaceAll('.', '').replaceAll(',', '.');
    } else {
      normalized = s.replaceAll(',', '');
    }
  } else if (lastDot >= 0 || lastComma >= 0) {
    final sep = lastDot >= 0 ? '.' : ',';
    final parts = s.split(sep);
    if (parts.length > 2 && parts.sublist(1).every((p) => p.length == 3)) {
      // Repeated separator with 3-digit groups: thousands separators only.
      normalized = parts.join();
    } else {
      normalized =
          '${parts.sublist(0, parts.length - 1).join()}.${parts.last}';
    }
  }
  if (normalized.endsWith('.')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  if (normalized.isEmpty) return null;
  return Decimal.tryParse(normalized);
}
