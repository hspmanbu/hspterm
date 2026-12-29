import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/prototype/files.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/run_log.dart';

/// Desktop SFTP delete flow: one batched call for a multi-selection that
/// includes a folder, a visible in-flight state, the entry point re-enabled
/// afterwards, Enter confirming the dialog and a result the user can see.
class _DeleteModel extends WorkbenchModel {
  final deleted = <List<String>>[];
  Completer<void>? gate;
  RemoteDeleteResult Function(List<String> paths)? decide;

  @override
  Future<RemoteDeleteResult> deleteRemotePaths(
    TerminalSession source,
    List<String> paths,
  ) async {
    deleted.add(List.of(paths));
    final held = gate;
    if (held != null) await held.future;
    final result = decide?.call(paths);
    await super.deleteRemotePaths(
      source,
      paths
          .where((path) => result == null || result.succeeded.contains(path))
          .toList(),
    );
    return result ??
        RemoteDeleteResult(succeeded: List.of(paths), failed: const []);
  }
}

Future<(_DeleteModel, TerminalSession)> _mount(WidgetTester tester) async {
  final model = _DeleteModel()..openHost(WorkbenchModel().hosts.first);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 1000,
          height: 700,
          child: FilesPanel(model: model, pane: model.focus!),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (model, model.focus!);
}

/// The compact icon row's delete entry, by its tooltip ('删除' when idle,
/// '正在删除…' while a batch is in flight). Null when absent/disabled.
IconButton? _deleteTool(WidgetTester tester, String tip) {
  for (final button in tester.widgetList<IconButton>(
    find.byWidgetPredicate(
      (widget) =>
          widget is IconButton &&
          widget.icon is Icon &&
          (widget.icon as Icon).icon == Icons.delete_outline,
    ),
  )) {
    if (button.tooltip == tip) return button;
  }
  return null;
}

Finder _tool(String tip) => find.byTooltip(tip);

bool _menuOpen(WidgetTester tester) =>
    _deleteTool(tester, '删除') != null || _deleteTool(tester, '正在删除…') != null;

/// Right-click opens the shared file menu with its compact icon row. A menu
/// that is still open consumes the next outside tap (the Windows shell rule:
/// that click only dismisses), so an open one is dismissed first on the blank
/// list area — the dismissing click never reaches a row or a tool.
Future<void> _openMenu(WidgetTester tester, Finder row) async {
  if (_menuOpen(tester)) {
    final blank =
        tester.getBottomRight(find.byType(FilesPanel)) - const Offset(16, 16);
    await tester.tapAt(
      blank,
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(
      _menuOpen(tester),
      isFalse,
      reason: 'the dismissing click must close the open menu',
    );
  }
  await tester.tapAt(
    tester.getCenter(row),
    kind: PointerDeviceKind.mouse,
    buttons: kSecondaryMouseButton,
  );
  await tester.pumpAndSettle();
}

/// Ctrl+click adds a row to the selection (the desktop multi-select).
Future<void> _ctrlTap(WidgetTester tester, Finder row) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.tap(row);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pumpAndSettle();
}

String _deleteEvent() => AppRunLog.instance
    .export('')
    .split('\n')
    .lastWhere((line) => line.contains('ui.fileDelete'));

void main() {
  testWidgets(
    'a multi-selection with a folder is one batch: in-flight state, Enter confirms, entry re-enabled, result shown',
    (tester) async {
      final (model, source) = await _mount(tester);
      final folder = source.files.firstWhere((f) => f.folder);
      final file = source.files.firstWhere((f) => !f.folder);
      // A row that survives the batch: the entry point is checked on it.
      final survivor = source.files.firstWhere(
        (f) => !f.folder && f.name != file.name,
      );
      await tester.tap(find.byKey(ValueKey('file-${file.name}')));
      await tester.pumpAndSettle();
      await _ctrlTap(tester, find.byKey(ValueKey('file-${folder.name}')));
      final folderRow = find.byKey(ValueKey('file-${folder.name}'));
      await _openMenu(tester, folderRow);
      expect(_deleteTool(tester, '删除')?.onPressed, isNotNull);

      model.gate = Completer<void>();
      AppRunLog.instance.clear();
      await tester.tap(_tool('删除'));
      await tester.pumpAndSettle();
      expect(find.text('确认永久删除 2 个项目？'), findsOneWidget);
      // Enter is the dialog's confirm key: the accept button has the focus.
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(model.deleted, hasLength(1), reason: 'exactly one batched call');
      expect(
        model.deleted.single,
        unorderedEquals([file.id, folder.id]),
        reason: 'files and folders travel in the same batch',
      );

      // In flight: the entry point is disabled and says why, not silently grey.
      await _openMenu(tester, folderRow);
      final inflight = _deleteTool(tester, '正在删除…');
      expect(
        inflight,
        isNotNull,
        reason: 'the open menu shows the in-flight state',
      );
      expect(inflight!.onPressed, isNull);
      expect(_tool('删除'), findsNothing);
      expect(tester.takeException(), isNull);

      model.gate!.complete();
      await tester.pumpAndSettle();
      expect(
        find.text('已删除 2 项'),
        findsOneWidget,
        reason: 'the result floats instead of only reaching the quiet line',
      );
      final event = _deleteEvent();
      expect(event, contains('kind=remote'));
      expect(event, contains('succeeded=2'));
      expect(event, contains('failed=0'));
      expect(event, contains('result=ok'));
      expect(
        find.byKey(ValueKey('file-${file.name}')),
        findsNothing,
        reason: 'the deleted rows leave the listing',
      );
      expect(find.byKey(ValueKey('file-${folder.name}')), findsNothing);

      // Afterwards the entry is usable again for the next selection.
      await _openMenu(tester, find.byKey(ValueKey('file-${survivor.name}')));
      expect(_deleteTool(tester, '删除')?.onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Escape declines the delete confirmation', (tester) async {
    final (model, source) = await _mount(tester);
    final file = source.files.firstWhere((f) => !f.folder);
    final row = find.byKey(ValueKey('file-${file.name}'));
    await tester.tap(row);
    await tester.pumpAndSettle();
    await _openMenu(tester, row);
    await tester.tap(_tool('删除'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(model.deleted, isEmpty);
    await _openMenu(tester, row);
    expect(_deleteTool(tester, '删除')?.onPressed, isNotNull);
  });

  testWidgets(
    'a delete key with nothing selected, or while a batch runs, says so instead of doing nothing silently',
    (tester) async {
      final (model, source) = await _mount(tester);
      final file = source.files.firstWhere((f) => !f.folder);
      final row = find.byKey(ValueKey('file-${file.name}'));
      await tester.tap(row);
      await tester.pumpAndSettle();
      // Deselect (Ctrl+click toggles), then the Delete key has nothing to act on.
      await _ctrlTap(tester, row);
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pumpAndSettle();
      expect(find.text('没有可删除的选中项'), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
      expect(model.deleted, isEmpty);
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();

      // A batch in flight: a second request is refused with a notice.
      await tester.tap(row);
      await tester.pumpAndSettle();
      final held = Completer<void>();
      model.gate = held;
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pumpAndSettle();
      expect(find.text('删除“${file.name}”？'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(model.deleted, hasLength(1));
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pumpAndSettle();
      expect(find.text('上一批删除仍在进行，请稍候'), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
      expect(model.deleted, hasLength(1), reason: 'no second batch');
      expect(tester.takeException(), isNull);
      held.complete();
      await tester.pumpAndSettle();
    },
  );

  testWidgets('a failed batch releases the entry and reports the refusal', (
    tester,
  ) async {
    final (model, source) = await _mount(tester);
    final file = source.files.firstWhere((f) => !f.folder);
    final row = find.byKey(ValueKey('file-${file.name}'));
    await tester.tap(row);
    await tester.pumpAndSettle();
    await _openMenu(tester, row);
    final held = Completer<void>();
    model.gate = held;
    AppRunLog.instance.clear();
    await tester.tap(_tool('删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();
    expect(model.deleted, hasLength(1));
    // A transport-level refusal: the request left but was not confirmed.
    held.completeError(StateError('SSH 连接已断开'));
    await tester.pumpAndSettle();
    expect(find.textContaining('删除未全部完成'), findsOneWidget);
    expect(find.textContaining('SSH 连接已断开'), findsOneWidget);
    final event = _deleteEvent();
    expect(event, contains('ui.fileDeleteFailed'));
    expect(event, contains('kind=remote'));
    expect(event, contains('result=refused'));
    expect(event, contains('count=1'));
    await _openMenu(tester, row);
    expect(
      _deleteTool(tester, '删除')?.onPressed,
      isNotNull,
      reason: 'a refused batch must not leave the entry disabled',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a batch refused before execution says nothing was deleted and releases the entry',
    (tester) async {
      final (model, source) = await _mount(tester);
      final file = source.files.firstWhere((f) => !f.folder);
      final row = find.byKey(ValueKey('file-${file.name}'));
      await tester.tap(row);
      await tester.pumpAndSettle();
      await _openMenu(tester, row);
      final held = Completer<void>();
      model.gate = held;
      AppRunLog.instance.clear();
      await tester.tap(_tool('删除'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(model.deleted, hasLength(1));
      // Generation drift: the bridge refused before touching anything.
      held.completeError(StateError('原SFTP操作绑定的SSH代次已改变，未执行'));
      await tester.pumpAndSettle();
      expect(find.text('会话已变化，未删除任何文件'), findsOneWidget);
      expect(find.textContaining('删除未全部完成'), findsNothing);
      expect(_deleteEvent(), contains('ui.fileDeleteFailed'));
      expect(
        find.byKey(ValueKey('file-${file.name}')),
        findsOneWidget,
        reason: 'nothing was deleted',
      );
      await _openMenu(tester, row);
      expect(_deleteTool(tester, '删除')?.onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a partial result keeps the failed rows and offers the details', (
    tester,
  ) async {
    final (model, source) = await _mount(tester);
    final files = source.files.where((f) => !f.folder).take(2).toList();
    await tester.tap(find.byKey(ValueKey('file-${files.first.name}')));
    await tester.pumpAndSettle();
    await _ctrlTap(tester, find.byKey(ValueKey('file-${files.last.name}')));
    model.decide = (paths) => RemoteDeleteResult(
      succeeded: [paths.first],
      failed: [RemoteDeleteFailure(paths.last, 'PermissionDenied', '权限不足')],
    );
    final row = find.byKey(ValueKey('file-${files.first.name}'));
    await _openMenu(tester, row);
    await tester.tap(_tool('删除'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('删除了 1 项，1 项失败'), findsOneWidget);
    expect(find.text('查看明细'), findsOneWidget);
    expect(
      AppRunLog.instance.export(''),
      contains('reason=PermissionDenied:1'),
    );
    expect(
      find.byKey(ValueKey('file-${files.last.name}')),
      findsOneWidget,
      reason: 'the refused row stays listed',
    );
    await tester.tap(find.text('查看明细'));
    await tester.pumpAndSettle();
    // The details dialog must lay out: AlertDialog measures its content,
    // which the old lazy ListView inside it could not answer.
    expect(find.text('删除失败明细'), findsOneWidget);
    expect(find.text('权限不足'), findsOneWidget);
    expect(find.text('重试失败项 (1)'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.text('删除失败明细'), findsNothing);
  });

  test(
    'the slow-path notice is derived from the engine the bridge reports',
    () {
      expect(
        const RemoteDeleteResult(succeeded: [], failed: []).notice,
        isNull,
      );
      expect(
        const RemoteDeleteResult(
          succeeded: [],
          failed: [],
          method: 'exec',
        ).notice,
        isNull,
        reason: 'the server-side command did the work: nothing to flag',
      );
      expect(
        const RemoteDeleteResult(
          succeeded: [],
          failed: [],
          method: 'exec_then_sftp',
        ).notice,
        '远程命令未删净，已改用逐项删除',
      );
      expect(
        const RemoteDeleteResult(
          succeeded: [],
          failed: [],
          method: 'sftp',
        ).notice,
        '远端命令不可用，已改用逐项删除（较慢）',
      );
      expect(
        const RemoteDeleteResult(
          succeeded: [],
          failed: [],
          method: 'future',
        ).notice,
        isNull,
        reason: 'an unknown code never becomes free text',
      );
    },
  );

  testWidgets(
    'an SFTP-fallback batch is reported as the slow path, logged with its engine, and leaves no progress behind',
    (tester) async {
      final (model, source) = await _mount(tester);
      final file = source.files.firstWhere((f) => !f.folder);
      // A row that survives the batch: the entry point is checked on it.
      final survivor = source.files.firstWhere(
        (f) => !f.folder && f.name != file.name,
      );
      final row = find.byKey(ValueKey('file-${file.name}'));
      await tester.tap(row);
      await tester.pumpAndSettle();
      await _openMenu(tester, row);
      model.gate = Completer<void>();
      model.decide = (paths) => RemoteDeleteResult(
        succeeded: List.of(paths),
        failed: const [],
        method: 'sftp',
      );
      AppRunLog.instance.clear();
      await tester.tap(_tool('删除'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(model.deleted, hasLength(1));

      // In flight: the entry point is disabled and says why.
      await _openMenu(tester, row);
      expect(_deleteTool(tester, '正在删除…'), isNotNull);
      expect(_tool('删除'), findsNothing);

      model.gate!.complete();
      await tester.pumpAndSettle();
      // The fallback is the visible part of the outcome, not a quiet line.
      expect(find.text('已删除 1 项（远端命令不可用，已改用逐项删除（较慢））'), findsOneWidget);
      final event = _deleteEvent();
      expect(event, contains('kind=remote'));
      expect(event, contains('result=ok'));
      expect(event, contains('method=sftp'));
      expect(find.byKey(ValueKey('file-${file.name}')), findsNothing);

      // Progress cleared: the entry is idle and usable again for the next
      // selection, exactly as after a server-side delete.
      await _openMenu(tester, find.byKey(ValueKey('file-${survivor.name}')));
      expect(_deleteTool(tester, '正在删除…'), isNull);
      expect(_deleteTool(tester, '删除')?.onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a partial result after the command ran keeps the failure details and names the fallback',
    (tester) async {
      final (model, source) = await _mount(tester);
      final files = source.files.where((f) => !f.folder).take(2).toList();
      await tester.tap(find.byKey(ValueKey('file-${files.first.name}')));
      await tester.pumpAndSettle();
      await _ctrlTap(tester, find.byKey(ValueKey('file-${files.last.name}')));
      model.decide = (paths) => RemoteDeleteResult(
        succeeded: [paths.first],
        failed: [RemoteDeleteFailure(paths.last, 'PermissionDenied', '权限不足')],
        method: 'exec_then_sftp',
      );
      final row = find.byKey(ValueKey('file-${files.first.name}'));
      await _openMenu(tester, row);
      await tester.tap(_tool('删除'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('删除了 1 项，1 项失败（远程命令未删净，已改用逐项删除）'), findsOneWidget);
      expect(find.text('查看明细'), findsOneWidget);
      expect(_deleteEvent(), contains('method=exec_then_sftp'));
      expect(_deleteTool(tester, '正在删除…'), isNull);
      await tester.tap(find.text('查看明细'));
      await tester.pumpAndSettle();
      expect(find.text('权限不足'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
    },
  );
}
