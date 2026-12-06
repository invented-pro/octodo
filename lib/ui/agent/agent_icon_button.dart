// The local AI's buttons: icons, with the words in the tooltip. The dock's
// palette and the panel's rows carried text buttons, which took more room
// than the thing they did; a 28 px icon with a tooltip says the same and
// leaves the rows to the text that matters.

import 'package:flutter/material.dart';

/// A compact icon button for the local AI's UI: a 28 px square holding a
/// [size] px icon, with [tooltip] saying what it does. A null [onPressed]
/// disables it, as with any button.
class AgentIconButton extends StatelessWidget {
  const AgentIconButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.color,
    this.size = 16,
  });

  /// What the button shows.
  final IconData icon;

  /// What the button does, in words: the icon alone does not say it.
  final String tooltip;

  /// What a press does; null while it cannot be pressed.
  final VoidCallback? onPressed;

  /// The icon's colour. A disabled button takes the theme's own.
  final Color? color;

  /// The icon's size.
  final double size;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: Icon(icon, size: size),
      color: color,
      visualDensity: VisualDensity.compact,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 28, height: 28),
      tooltip: tooltip,
      onPressed: onPressed,
    );
  }
}
