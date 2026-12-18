//! Real Vault round trip of the SFTP listing's remembered columns and sort:
//! a touch resize and a header sort reach `record_sftp_column_pref` /
//! `record_sftp_sort_pref` (SQLite), and a new model — an app restart —
//! restores the widths and the sort from `load_sftp_column_prefs` /
//! `load_sftp_sort_prefs`.
import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/files.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/terminal/backend.dart';
import 'package:hspterm/workbench/model.dart';

import 'support/fake_backend.dart';

/// A live model over one fixture session (no transport): the SFTP panel
/// reads the listing from the session and remembers through the real
/// model, whose writers are the FRB functions over the open Vault.
class _Model extends LiveWorkbenchModel {
  final fixtures = <LiveTerminalSession>[];
  @override
  List<TerminalSession> get sessions => fixtures;
  @override
  TerminalSession? get focus => fixtures.firstOrNull;
}

final host = DemoHost(
  'host-0123456789abcdef0123456789abcd',
  'Columns',
  'loopback',
  'fixture',
);

LiveTerminalSession session() =>
    LiveTerminalSession('session', host, FakeBackend())
      ..controller.phase = 'Connected'
      ..sftpEnabled = true
      ..path = '/srv'
      ..directories['/srv'] = [
        DemoFile('/srv/a.txt', 'a.txt', size: '1 KB', byteSize: 1024),
        DemoFile('/srv/b.txt', 'b.txt', size: '2 KB', byteSize: 2048),
      ];

Future<void> _mount(WidgetTester tester, _Model m) async {
  await tester.pumpWidget(
    MaterialApp(
      home: AnimatedBuilder(
        animation: m,
        builder: (_, _) => Scaffold(
          body: SizedBox(
            width: 400,
            child: FilesPanel(model: m, pane: m.focus!),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Rect _cell(WidgetTester tester, String id) =>
    tester.getRect(find.byKey(ValueKey('sftp-column-$id')));

/// Runs [work] across both clocks: the widget clock pumps the fake
/// microtasks of the model's chain, the real clock lets the FRB replies
/// of the Vault arrive. Returns once the work completed.
Future<void> _pumpWork(WidgetTester tester, Future<void> work) async {
  var done = false;
  Object? failure;
  unawaited(
    work.then(
      (_) => done = true,
      onError: (Object error) {
        done = true;
        failure = error;
      },
    ),
  );
  for (var n = 0; n < 300 && !done; n++) {
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
  }
  expect(done, true, reason: 'the work did not complete');
  final problem = failure;
  if (problem != null) throw problem;
}

/// Closes the panel, then the model: the shutdown drains the queued
/// Vault writes, so the record is complete once this returns.
Future<void> _close(WidgetTester tester, _Model m) async {
  await tester.pumpWidget(const SizedBox());
  await _pumpWork(tester, m.shutdown());
  m.dispose();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(initializeRust);
  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('hspterm-sftp-columns-');
    await rust.unlockVault(
      path: '${dir.path}/columns.vault',
      password: 'synthetic-sftp-columns-master',
    );
  });
  tearDown(() async {
    touchShellOverride = null;
    await dir.delete(recursive: true);
  });

  testWidgets(
    'SFTP: a touch column resize and a header sort reach the Vault; a new model (app restart) restores both',
    (tester) async {
      touchShellOverride = true;
      final first = _Model();
      await tester.runAsync(first.load);
      first.fixtures.add(session());
      await _mount(tester, first);
      expect(_cell(tester, 'name').width, 210);
      // Drag the name/size boundary to the right through the 12dp zone.
      final name = _cell(tester, 'name');
      final drag = await tester.startGesture(
        Offset(name.right - 6, name.center.dy),
        kind: PointerDeviceKind.touch,
      );
      await drag.moveBy(const Offset(20, 0));
      await tester.pump();
      await drag.moveBy(const Offset(40, 0));
      await tester.pump();
      await drag.up();
      await tester.pumpAndSettle();
      expect(_cell(tester, 'name').width, closeTo(250, 1));
      // Sort by 大小 ascending through the header tap.
      await tester.tapAt(
        _cell(tester, 'size').center,
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      expect(find.text('大小  ↑'), findsOneWidget);
      await _close(tester, first);
      // The record on disk holds the width and the sort for this host.
      final stored = (await tester.runAsync(rust.loadSftpColumnPrefs))!;
      expect(stored.single.hostId, host.id);
      expect(stored.single.widths, contains(('name', 250)));
      final sorts = (await tester.runAsync(rust.loadSftpSortPrefs))!;
      expect(sorts.single.hostId, host.id);
      expect((sorts.single.column, sorts.single.ascending), (1, true));
      // App restart: a new model over the same Vault, a new panel. The
      // catalog load restores the prefs in the background; a panel that
      // mounted before that reply arrived picks the layout up when the
      // model announces it (the workspace rebuilds the panel).
      final second = _Model();
      await tester.runAsync(second.load);
      second.fixtures.add(session());
      await _mount(tester, second);
      expect(
        _cell(tester, 'name').width,
        210,
        reason: 'precondition: the panel mounted before the prefs arrived',
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 150)),
      );
      await tester.pumpAndSettle();
      expect(
        _cell(tester, 'name').width,
        closeTo(250, 1),
        reason: 'the width came back from the Vault',
      );
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('file-a.txt'))).dy,
        lessThan(
          tester.getTopLeft(find.byKey(const ValueKey('file-b.txt'))).dy,
        ),
        reason: '大小 ascending: the 1 KB file comes first',
      );
      expect(find.text('大小  ↑'), findsOneWidget);
      await _close(tester, second);
    },
  );
}
