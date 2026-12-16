import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/terminal/backend.dart';
import 'package:hspterm/terminal/controller.dart';

import 'native_bridge_test.dart' show screen, waitFor;
import 'support/local_sshd.dart';

/// The copy of a selection that paged across the viewport reads the rows the
/// viewport no longer shows from the core's retained history, through the
/// real bridge, with the text the on-screen rows give for the rest.
void main() {
  test(
    'a selection reaching into the history copies every swept row through the core',
    () async {
      await initializeRust();
      final server = await LocalSshd.start();
      final c = TerminalController(const NativeTerminalBackend());
      try {
        await rust.unlockVault(
          path: '${server.directory.path}/selection.vault',
          password: 'test-only-selection-vault',
        );
        final profile = await rust.saveProfile(
          profile: rust.Profile(
            id: '',
            name: 'Selection fixture',
            address: '127.0.0.1',
            port: server.port,
            username: server.username,
            privateKey: true,
          ),
          secret: server.privateKey,
          passphrase: 'test-only-passphrase',
        );
        c.confirmHostKey = (_) async => true;
        await c.start();
        await c.connect(profile.id);
        await waitFor(() => c.connected, 'selection SSH: ${c.error}');
        // Eight rows of twenty-four columns: the twelve numbered lines push
        // their first rows into the retained history.
        await c.backend.resize(c.id!, 24, 8, 9, 21);
        await c.text("seq -f 'line-%g' 1 12; printf '%s%s\\n' READY_ SEL");
        await c.key(
          const rust.KeyboardInput(key: 'Enter', modifiers: 0, kind: 0),
        );
        try {
          await waitFor(
            () => screen(c).contains('READY_SEL'),
            'numbered lines',
          );
        } catch (_) {
          throw StateError(
            'fixture frame=${screen(c)} meta=${c.metadata?.rows}x${c.metadata?.columns} '
            'history=${c.metadata?.historyLines} phase=${c.phase} error=${c.error}',
          );
        }
        final visible = screen(c).split('\n');
        final readyRow = visible.indexWhere((r) => r.contains('READY_SEL'));
        expect(readyRow, greaterThan(0));
        final history = c.metadata!.historyLines;
        expect(history, greaterThanOrEqualTo(3), reason: 'lines scrolled away');
        // Where line-1 sits on the content: the viewport paged to the top of
        // the history shows it at its content row.
        await c.scroll(history);
        await waitFor(
          () => c.metadata!.displayOffset == history,
          'viewport at the top of the history',
        );
        final top = screen(c).split('\n');
        final firstRow = top.indexWhere(RegExp(r'^line-1 *$').hasMatch);
        expect(firstRow, greaterThanOrEqualTo(0), reason: 'line-1 retained');
        await c.scroll(-history);
        await waitFor(
          () => c.metadata!.displayOffset == 0,
          'viewport back at the bottom',
        );
        expect(
          screen(c).split('\n').indexWhere((r) => r.contains('READY_SEL')),
          readyRow,
        );
        // From line-1 (history, above the viewport) down to READY_SEL: the
        // highlighted rows the viewport still holds are only the last ones.
        c.select(Point(0, firstRow - history), Point(5, readyRow));
        // Thirteen content rows are swept; the viewport holds only the last
        // few of them.
        expect(c.selectedText().split('\n').length, lessThan(13));
        expect(c.selectedText(), endsWith('line-12\nREADY_'));
        final expected = [
          for (var i = 1; i <= 12; i++) 'line-$i',
          'READY_',
        ].join('\n');
        expect(await c.selectionText(), expected);
        // The same sweep read while the viewport is paged to the top: the
        // content rows do not move, so the copy does not change.
        await c.scroll(history);
        await waitFor(
          () => c.metadata!.displayOffset == history,
          'viewport at the top again',
        );
        expect(await c.selectionText(), expected);
        // A single history row alone copies as it reads on the content.
        c.select(Point(0, firstRow), Point(5, firstRow));
        expect(await c.selectionText(), 'line-1');
      } finally {
        await c.shutdown();
        c.dispose();
        await server.close();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
    skip: !Platform.isLinux,
  );
}
