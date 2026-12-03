//! Address-bar submissions that name a file reuse the terminal locate flow:
//! the parent directory opens and the file is selected there.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/prototype/files.dart';
import 'package:hspterm/prototype/model.dart';

/// Mimics the live directory reader's ENOTDIR failure: a path whose parent
/// listing holds a same-name non-folder entry cannot be opened as a
/// directory and leaves the panel error state behind, exactly like the real
/// reader before the locate fallback runs.
class _FileAwareModel extends WorkbenchModel {
  @override
  Future<void> loadDirectory(
    TerminalSession source,
    String path, {
    bool remember = true,
    bool refresh = false,
  }) async {
    final slash = path.lastIndexOf('/');
    final parent = slash == 0 ? '/' : path.substring(0, slash);
    final name = path.substring(slash + 1);
    final file = (source.directories[parent] ?? const <DemoFile>[]).any(
      (f) => !f.folder && f.name == name,
    );
    if (file) {
      source.sftpError = '目录读取失败：不是目录';
      throw StateError('不是目录');
    }
    await super.loadDirectory(source, path, remember: remember);
  }
}

Future<void> _mount(WidgetTester tester, WorkbenchModel model) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 1000,
          height: 700,
          child: AnimatedBuilder(
            animation: model,
            builder: (_, _) => FilesPanel(model: model, pane: model.focus!),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _submit(WidgetTester tester, String path) async {
  await tester.tap(find.byKey(const ValueKey('sftp-path-bar')));
  await tester.pumpAndSettle();
  await tester.enterText(find.byKey(const ValueKey('remote-path')), path);
  await tester.testTextInput.receiveAction(TextInputAction.done);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('file path in the current directory selects it in place', (
    tester,
  ) async {
    final m = _FileAwareModel()..demo();
    final source = m.focus!;
    await _mount(tester, m);
    await _submit(tester, '/home/ubuntu/project/README.md');
    // The parent directory stayed current; the file row is highlighted.
    expect(source.path, '/home/ubuntu/project');
    final row = find.byKey(const ValueKey('file-README.md'));
    expect(row, findsOneWidget);
    expect(
      tester.widget<Container>(row).color,
      isNotNull,
      reason: 'located file is selected',
    );
    expect(find.textContaining('操作失败'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    m.dispose();
  });

  testWidgets('file path in another directory navigates there and selects', (
    tester,
  ) async {
    final m = _FileAwareModel()..demo();
    final source = m.focus!;
    source.directories['/opt'] = [
      DemoFile('/opt/tool.conf', 'tool.conf', kind: '配置文件', size: '12 B'),
    ];
    await _mount(tester, m);
    await _submit(tester, '/opt/tool.conf');
    expect(source.path, '/opt');
    expect(source.back, ['/home/ubuntu/project']);
    expect(
      source.pendingFileLocation?.file,
      isNull,
      reason: 'the panel already consumed the pending selection',
    );
    final row = find.byKey(const ValueKey('file-tool.conf'));
    expect(row, findsOneWidget);
    expect(tester.widget<Container>(row).color, isNotNull);
    expect(find.textContaining('操作失败'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    m.dispose();
  });

  testWidgets('directory path still navigates plainly without locate', (
    tester,
  ) async {
    final m = _FileAwareModel()..demo();
    final source = m.focus!;
    source.directories['/home/ubuntu'] = [
      DemoFile('/home/ubuntu/project', 'project', folder: true, kind: '文件夹'),
    ];
    await _mount(tester, m);
    await _submit(tester, '/home/ubuntu');
    expect(source.path, '/home/ubuntu');
    expect(source.back, ['/home/ubuntu/project']);
    expect(source.pendingFileLocation, isNull);
    expect(source.sftpError, isNull);
    await tester.pumpWidget(const SizedBox());
    m.dispose();
  });
}
