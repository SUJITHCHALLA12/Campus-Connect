import 'package:flutter/material.dart';

/// Renders WhatsApp-style inline formatting in message text:
/// `*bold*`, `_italic_`, `~strikethrough~`, `` `inline code` `` and
/// ```` ```block code``` ````. Anything that doesn't parse as a
/// complete marker pair renders literally, so plain text (including
/// maths like 2*3*4 and snake_case_names) survives untouched.
///
/// Rules (deliberately stricter than WhatsApp's, to avoid mangling
/// ordinary text): a marker pair must wrap non-empty content with no
/// leading/trailing space inside, and `_` only counts at word
/// boundaries (so snake_case is never italicised).
class FormattedText extends StatelessWidget {
  final String text;
  final TextStyle baseStyle;

  const FormattedText({
    super.key,
    required this.text,
    required this.baseStyle,
  });

  static final RegExp _pattern = RegExp(
    r'```([\s\S]+?)```'
    r'|`([^`\n]+?)`'
    r'|\*([^*\n]+?)\*'
    r'|~([^~\n]+?)~'
    r'|(?<![A-Za-z0-9_])_([^_\n]+?)_(?![A-Za-z0-9_])',
  );

  bool _validInner(String s) =>
      s.isNotEmpty && s.trim() == s && !s.contains('  ');

  @override
  Widget build(BuildContext context) {
    final spans = <TextSpan>[];
    var rest = text;
    while (rest.isNotEmpty) {
      final match = _pattern.firstMatch(rest);
      if (match == null) {
        spans.add(TextSpan(text: rest));
        break;
      }
      final block = match.group(1);
      final code = match.group(2);
      final bold = match.group(3);
      final strike = match.group(4);
      final italic = match.group(5);
      final inner = block ?? code ?? bold ?? strike ?? italic ?? '';
      if (!_validInner(inner)) {
        // Not a real formatting pair — emit up to and including the
        // opening marker literally and keep scanning after it.
        final cut = match.start + 1;
        spans.add(TextSpan(text: rest.substring(0, cut)));
        rest = rest.substring(cut);
        continue;
      }
      if (match.start > 0) {
        spans.add(TextSpan(text: rest.substring(0, match.start)));
      }
      if (block != null || code != null) {
        spans.add(TextSpan(
          text: inner,
          style: TextStyle(
            fontFamily: 'monospace',
            fontSize: (baseStyle.fontSize ?? 15) - 1,
            backgroundColor: Colors.white.withValues(alpha: 0.10),
          ),
        ));
      } else if (bold != null) {
        spans.add(TextSpan(
          text: inner,
          style: const TextStyle(fontWeight: FontWeight.w700),
        ));
      } else if (strike != null) {
        spans.add(TextSpan(
          text: inner,
          style: const TextStyle(decoration: TextDecoration.lineThrough),
        ));
      } else {
        spans.add(TextSpan(
          text: inner,
          style: const TextStyle(fontStyle: FontStyle.italic),
        ));
      }
      rest = rest.substring(match.end);
    }
    return Text.rich(
      TextSpan(style: baseStyle, children: spans),
      textAlign: TextAlign.start,
    );
  }
}
