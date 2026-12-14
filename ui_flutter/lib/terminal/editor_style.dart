import 'package:flutter/material.dart';

/// Fixed-width Latin/space metrics; CJK glyphs use the bundled fallback.
/// Editing is plain text: no automatic correction or smart punctuation.
///
/// The chain matters for alignment: JetBrainsMono ships with the app, so every
/// Latin glyph and every space comes from one truly monospace face on Windows
/// and Android alike (measured 0.6em per glyph including U+0020). Cascadia Mono
/// and Consolas only fill in glyphs JetBrainsMono lacks (never Latin), then the
/// bundled CJK face for ideographs, then whatever the system calls monospace.
const editorFontFamily = 'JetBrainsMono';
const editorFontFallback = [
  'NotoSansCJK',
  'Cascadia Mono',
  'Consolas',
  'monospace',
];
const editorFontSize = 14.0;

/// Line height as a multiple of the font size. 1.4 is the common light-editor
/// default (VS Code 1.5 with a taller face, Sublime/Notepad++ ~1.3–1.4).
const editorLineHeight = 1.4;

TextStyle plainEditorStyle(
  BuildContext context, {
  double size = editorFontSize,
}) => Theme.of(context).textTheme.bodyMedium!.copyWith(
  fontFamily: editorFontFamily,
  fontFamilyFallback: editorFontFallback,
  fontSize: size,
  fontWeight: FontWeight.normal,
  letterSpacing: 0,
  wordSpacing: 0,
  height: editorLineHeight,
  fontFeatures: const [
    FontFeature.disable('liga'),
    FontFeature.disable('calt'),
  ],
);

/// Width of one character cell for [style] under [scaler], measured from the
/// font that actually renders instead of assumed. Tab placeholders and the
/// no-wrap width derive from it, so a platform fallback that broke the 1:1
/// space/character ratio would show up as wrong tab widths in tests rather
/// than as silently misaligned indentation.
double editorCellWidth(TextStyle style, TextScaler scaler) {
  const probe = '00000000001111111111';
  final painter = TextPainter(
    text: TextSpan(text: probe, style: style),
    textDirection: TextDirection.ltr,
    textScaler: scaler,
  )..layout();
  try {
    return painter.width / probe.length;
  } finally {
    painter.dispose();
  }
}
