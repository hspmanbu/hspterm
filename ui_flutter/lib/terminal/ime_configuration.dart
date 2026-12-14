import 'package:flutter/services.dart';

/// What the terminal declares to the platform IME when it attaches its text
/// input connection ([TextInput.attach]).
///
/// Terminal input is plain text and must never look like a password field to
/// Android: the system "安全键盘" of MIUI/HyperOS, ColorOS and similar ROMs
/// replaces the current IME with a secure one as soon as the focused editor
/// reports a password variation, and that secure keyboard cannot type Chinese.
/// Dart reaches such a declaration through three settings:
///
/// * `obscureText: true` → `TYPE_TEXT_VARIATION_PASSWORD`;
/// * `keyboardType: TextInputType.visiblePassword` →
///   `TYPE_TEXT_VARIATION_VISIBLE_PASSWORD`;
/// * `enableSuggestions: false` on a non-obscured field → the Android embedder
///   (`TextInputPlugin.inputTypeFromTextInputType`) adds
///   `TYPE_TEXT_FLAG_NO_SUGGESTIONS` *and*
///   `TYPE_TEXT_VARIATION_VISIBLE_PASSWORD`, because some keyboards ignore the
///   former flag.
///
/// The last one is the trap: it reads as "turn off prediction", exactly what a
/// terminal wants, yet it is what switched HSPTerm to the secure keyboard.
/// Suggestions therefore stay enabled on the wire. Autocorrection and smart
/// punctuation stay disabled, which is what keeps the IME from rewriting
/// commands on the platforms that honour those settings; Flutter's embedders
/// other than Android do not read `enableSuggestions` at all.
///
/// `inputType` stays a single-line [TextInputType.text] with
/// [TextInputAction.done]: the soft keyboard's Enter keeps arriving as
/// `performAction`, like a hardware Enter. A multiline type would deliver it
/// as committed "\n" text and change the IME buffer's behaviour.
TextInputConfiguration terminalInputConfiguration({required int viewId}) {
  return TextInputConfiguration(
    // Windows rejects setClient with a null viewId before creating its text
    // model. Control keys still work, hiding the missing IME client.
    viewId: viewId,
    inputType: TextInputType.text,
    inputAction: TextInputAction.done,
    obscureText: false,
    autocorrect: false,
    enableSuggestions: true,
    smartDashesType: SmartDashesType.disabled,
    smartQuotesType: SmartQuotesType.disabled,
    // Typed commands and passwords answered at a prompt must not teach the
    // keyboard's personal model. Android receives this as
    // EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING, outside the input type.
    enableIMEPersonalizedLearning: false,
  );
}
