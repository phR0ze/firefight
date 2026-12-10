import 'package:firefight/deck/adjust_panel.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const screen = Size(400, 800);
  const panel = Size(264, 330);
  Offset place(Rect anchor, {double keyboard = 0}) =>
      NextToAnchor(anchor, keyboard: keyboard).getPositionForChild(screen, panel);

  test('the panel opens below the chip when it fits', () {
    expect(place(const Rect.fromLTWH(40, 100, 120, 32)), const Offset(40, 138));
  });

  test('the panel moves above the chip to stay clear of the keyboard', () {
    // Below fits on its own, but not once a 300px keyboard is up.
    const chip = Rect.fromLTWH(40, 400, 120, 32);
    expect(place(chip).dy, 438);
    expect(place(chip, keyboard: 300).dy, 400 - 6 - 330);
  });

  test('with no room either side it sits just above the keyboard', () {
    const chip = Rect.fromLTWH(300, 200, 120, 32);
    final at = place(chip, keyboard: 300);
    expect(at.dy + panel.height, 800 - 300 - 8);
    expect(at.dx, 400 - 264 - 8, reason: 'kept on screen horizontally');
  });
}
