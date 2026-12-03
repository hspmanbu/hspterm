import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/terminal/controller.dart';
import 'package:hspterm/terminal/view.dart';
import 'package:hspterm/src/rust/api.dart' as rust;

import 'support/fake_backend.dart';
import 'support/terminal_cleanup.dart';

void main() {
  testWidgets(
    'tmux local drag owns press move release even with mouse capture',
    (tester) async {
      final backend = FakeBackend();
      final c = TerminalController(backend);
      await c.start();
      c.phase = 'Connected';
      c.tmuxReadonly = false;
      c.applyFrame(fixture(line: 'hello-world', mouse: true));
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: TerminalView(controller: c)),
          ),
        );
        await tester.pumpAndSettle();
        final drag = await tester.startGesture(
          const Offset(4, 6),
          kind: ui.PointerDeviceKind.mouse,
          buttons: kPrimaryMouseButton,
        );
        await drag.moveTo(const Offset(50, 6));
        await tester.pump();
        await drag.up();
        await tester.pump();
        expect(c.selectedText(), isNotEmpty);
        expect(backend.mouseActions, isEmpty);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await closeTerminal(tester, c);
      }
    },
  );
  testWidgets('Alt override sends an ordinary tmux click through release', (
    tester,
  ) async {
    final backend = FakeBackend();
    final c = TerminalController(backend);
    await c.start();
    c.phase = 'Connected';
    c.tmuxReadonly = false;
    c.applyFrame(fixture(line: 'hello-world', mouse: true));
    try {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: TerminalView(controller: c)),
        ),
      );
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      final click = await tester.startGesture(
        const Offset(4, 6),
        kind: ui.PointerDeviceKind.mouse,
      );
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await click.up();
      await tester.pump();
      expect(backend.mouseActions, [0, 1]);
      expect(backend.mouseModifiers.every((m) => m & 2 == 0), isTrue);
    } finally {
      await tester.pumpWidget(const SizedBox());
      await closeTerminal(tester, c);
    }
  });
  testWidgets(
    'manual tmux drag forwards every event AND mirrors a local selection',
    (tester) async {
      // A tmux started inside a plain shell session: mouse reporting is on,
      // the terminal is not an integrated attach (tmuxReadonly == null), so
      // before the mirror fix the drag only reached tmux and nothing was
      // selected or copied locally.
      final backend = FakeBackend();
      final c = TerminalController(backend);
      await c.start();
      c.phase = 'Connected';
      c.copyOnSelection = true;
      c.applyFrame(fixture(line: 'hello-world', mouse: true));
      var clipboard = '';
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            clipboard = (call.arguments as Map?)?['text'] as String? ?? '';
          }
          if (call.method == 'Clipboard.getData') {
            return {'text': clipboard};
          }
          return null;
        },
      );
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: TerminalView(controller: c)),
          ),
        );
        await tester.pumpAndSettle();
        final drag = await tester.startGesture(
          const Offset(4, 6),
          kind: ui.PointerDeviceKind.mouse,
          buttons: kPrimaryMouseButton,
        );
        await drag.moveTo(const Offset(50, 6));
        await tester.pump();
        await drag.up();
        await tester.pump();
        // tmux itself still sees the full press/drag/release stream.
        expect(backend.mouseActions, [0, 2, 1]);
        expect(c.selectedText(), isNotEmpty);
        expect(clipboard, c.selectedText());
      } finally {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
        await tester.pumpWidget(const SizedBox());
        await closeTerminal(tester, c);
      }
    },
  );
  testWidgets(
    'Alt forwarding and the tmux scrollbar strip never start a mirrored selection',
    (tester) async {
      final backend = FakeBackend();
      final c = TerminalController(backend);
      await c.start();
      c.phase = 'Connected';
      c.copyOnSelection = true;
      c.applyFrame(fixture(line: 'hello-world', mouse: true));
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: TerminalView(controller: c)),
          ),
        );
        await tester.pumpAndSettle();
        // Alt stays the explicit "give the drag to the remote" override.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
        final altDrag = await tester.startGesture(
          const Offset(4, 6),
          kind: ui.PointerDeviceKind.mouse,
          buttons: kPrimaryMouseButton,
        );
        await altDrag.moveTo(const Offset(50, 6));
        await tester.pump();
        await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
        await altDrag.up();
        await tester.pump();
        expect(backend.mouseActions, [0, 2, 1]);
        expect(c.selectedText(), isEmpty);
        // The two rightmost columns stay tmux's native scrollbar strip.
        final strip = await tester.startGesture(
          const Offset(200, 6),
          kind: ui.PointerDeviceKind.mouse,
          buttons: kPrimaryMouseButton,
        );
        await strip.moveTo(const Offset(200, 40));
        await tester.pump();
        await strip.up();
        await tester.pump();
        expect(backend.mouseActions, [0, 2, 1, 0, 2, 1]);
        expect(c.selectedText(), isEmpty);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await closeTerminal(tester, c);
      }
    },
  );
  testWidgets(
    'a plain remote click neither clears nor re-copies an older selection',
    (tester) async {
      final backend = FakeBackend();
      final c = TerminalController(backend);
      await c.start();
      c.phase = 'Connected';
      c.copyOnSelection = true;
      c.applyFrame(fixture(line: 'hello-world', mouse: true));
      var clipboard = '';
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            clipboard = (call.arguments as Map?)?['text'] as String? ?? '';
          }
          if (call.method == 'Clipboard.getData') {
            return {'text': clipboard};
          }
          return null;
        },
      );
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: TerminalView(controller: c)),
          ),
        );
        await tester.pumpAndSettle();
        // Build a selection first (Shift drag is always local), then a plain
        // forwarded click must leave both the selection and the clipboard
        // untouched — same as before the mirrored drags existed.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        final select = await tester.startGesture(
          const Offset(4, 6),
          kind: ui.PointerDeviceKind.mouse,
          buttons: kPrimaryMouseButton,
        );
        await select.moveTo(const Offset(50, 6));
        await tester.pump();
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await select.up();
        await tester.pump();
        expect(c.selectedText(), isNotEmpty);
        expect(clipboard, c.selectedText());
        clipboard = 'kept';
        final click = await tester.startGesture(
          const Offset(4, 6),
          kind: ui.PointerDeviceKind.mouse,
          buttons: kPrimaryMouseButton,
        );
        await tester.pump();
        await click.up();
        await tester.pump();
        // The Shift drag stayed local (no forwarding); only the plain click
        // went to the remote.
        expect(backend.mouseActions, [0, 1]);
        expect(clipboard, 'kept');
        expect(c.selectedText(), isNotEmpty);
      } finally {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
        await tester.pumpWidget(const SizedBox());
        await closeTerminal(tester, c);
      }
    },
  );
  test('newline compatibility is explicit, per tmux tab and consumes matching release', () async {
    final backend = FakeBackend();
    final c = TerminalController(backend);
    await c.start();
    c.phase = 'Connected';
    c.tmuxReadonly = false;
    const press = rust.KeyboardInput(key: 'Enter', modifiers: 1, kind: 0);
    try {
      await c.key(press);
      expect(backend.keys, [press]);
      expect(backend.texts, isEmpty);
      c.setTmuxShiftEnterLf(true);
      await c.key(press);
      await c.key(
        const rust.KeyboardInput(key: 'Enter', modifiers: 1, kind: 2),
      );
      expect(backend.texts, ['\n']);
      expect(backend.keys, [press]);
      c.tmuxReadonly = null;
      await c.key(press);
      expect(backend.keys, [press, press]);
    } finally {
      await c.shutdown();
      c.dispose();
    }
  });
}
