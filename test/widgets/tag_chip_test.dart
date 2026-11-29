import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:peadra/shared/widgets/tag_chip.dart';

void main() {
  test('readableTextColor picks the higher contrast option', () {
    expect(TagChip.readableTextColor(const Color(0xFF000000)), Colors.white);
    expect(TagChip.readableTextColor(const Color(0xFFFFFFFF)), Colors.black);
    expect(TagChip.readableTextColor(const Color(0xFFFFEB3B)), Colors.black);
    expect(TagChip.readableTextColor(const Color(0xFF0D47A1)), Colors.white);
  });
}
