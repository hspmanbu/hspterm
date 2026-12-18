//! Real Vault round trip of the 本地文件 list's remembered columns and
//! sort under the reserved 本地 key: a touch resize and a header sort reach
//! `record_sftp_column_pref` / `record_sftp_sort_pref` (SQLite), and a new
//! model — an app restart — restores them through the live model.
import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/local_storage.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/files.dart';
import 'package:hspterm/prototype/local_files.dart';
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/terminal/backend.dart';
import 'package:hspterm/workbench/local_files_model.dart';
import 'package:hspterm/workbench/model.dart';

/// A live model whose 本地文件 store browses the prototype's memory
/// storage; the column and sort memory still goes through the real model
/// and its FRB writers over the open Vault.
class _Model extends LiveWorkbenchModel {
  _Model() {
    localStore = LocalFilesController(backend: MemoryLocalStorage());
  }
}

Future<void> _mount(WidgetTester tester, _Model m) async {
  await tester.pumpWidget(
    MaterialApp(
      home: AnimatedBuilder(
        animation: Listenable.merge([m, m.localStore]),
        builder: (_, _) => Scaffold(
          body: SizedBox(width: 400, child: LocalFilesPanel(model: m)),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Rect _cell(WidgetTester tester, String id) =>
    tester.getRect(find.byKey(ValueKey('local-column-cell-$id')));

double _rowY(WidgetTester tester, String name) =>
    tester.getTopLeft(find.byKey(ValueKey('local-file-$name'))).dy;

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

/// Drags the name/size boundary 40dp to the right through the 12dp zone.
Future<void> _widenName(WidgetTester tester) async {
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
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(initializeRust);
  late Directory dir;
  setUp(() async {
    touchShellOverride = true;
    dir = await Directory.systemTemp.createTemp('hspterm-local-columns-');
    await rust.unlockVault(
      path: '${dir.path}/columns.vault',
      password: 'synthetic-local-columns-master',
    );
  });
  tearDown(() async {
    touchShellOverride = null;
    await dir.delete(recursive: true);
  });

  testWidgets(
    '本地文件: a touch column resize reaches the Vault under 本地; a new model (app restart) restores the width',
    (tester) async {
      final first = _Model();
      await tester.runAsync(first.load);
      await _mount(tester, first);
      expect(_cell(tester, 'name').width, 210);
      await _widenName(tester);
      expect(_cell(tester, 'name').width, closeTo(250, 1));
      await _close(tester, first);
      final stored = (await tester.runAsync(rust.loadSftpColumnPrefs))!;
      expect(stored.map((e) => e.hostId), [
        localFilesColumnKey,
      ], reason: 'the local list remembers under 本地, never a host');
      expect(stored.single.widths, contains(('name', 250)));
      // App restart: a new model over the same Vault, a new panel.
      final second = _Model();
      await tester.runAsync(second.load);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 150)),
      );
      await _mount(tester, second);
      expect(
        _cell(tester, 'name').width,
        closeTo(250, 1),
        reason: 'the width came back from the Vault',
      );
      await _close(tester, second);
    },
  );

  testWidgets(
    '本地文件: a panel mounted before the prefs reply arrived picks the remembered width up when the model announces it',
    (tester) async {
      await tester.runAsync(
        () => rust.recordSftpColumnPref(
          hostId: localFilesColumnKey,
          order: ['name', 'size', 'modified', 'kind'],
          hidden: [],
          widths: [('name', 300)],
        ),
      );
      final m = _Model();
      // The catalog load restores the prefs in the background (the app's
      // landscape start page mounts 本地文件 in that window).
      await tester.runAsync(m.load);
      await _mount(tester, m);
      expect(
        _cell(tester, 'name').width,
        210,
        reason: 'precondition: mounted before the prefs arrived',
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 150)),
      );
      await tester.pumpAndSettle();
      expect(
        _cell(tester, 'name').width,
        300,
        reason: 'the workspace rebuilt the panel on the prefs revision',
      );
      await _close(tester, m);
    },
  );

  testWidgets(
    '本地文件: the header sort (column and direction) is remembered under 本地 across an app restart',
    (tester) async {
      final first = _Model();
      await tester.runAsync(first.load);
      await _mount(tester, first);
      // Default: by name ascending — backup-2026-12-11.tar before notes.txt.
      expect(
        _rowY(tester, 'backup-2026-12-11.tar'),
        lessThan(_rowY(tester, 'notes.txt')),
      );
      await tester.tapAt(
        _cell(tester, 'size').center,
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      expect(find.text('大小  ↑'), findsOneWidget);
      expect(
        _rowY(tester, 'notes.txt'),
        lessThan(_rowY(tester, 'backup-2026-12-11.tar')),
      );
      await _close(tester, first);
      final sorts = (await tester.runAsync(rust.loadSftpSortPrefs))!;
      expect(sorts.map((e) => e.hostId), [
        localFilesColumnKey,
      ], reason: 'the local list remembers under 本地, never a host');
      expect((sorts.single.column, sorts.single.ascending), (1, true));
      // App restart: a new model over the same Vault, a new panel.
      final second = _Model();
      await tester.runAsync(second.load);
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 150)),
      );
      await _mount(tester, second);
      expect(find.text('大小  ↑'), findsOneWidget);
      expect(
        _rowY(tester, 'notes.txt'),
        lessThan(_rowY(tester, 'backup-2026-12-11.tar')),
        reason: 'the listing came back sorted by size ascending',
      );
      await _close(tester, second);
    },
  );
}
