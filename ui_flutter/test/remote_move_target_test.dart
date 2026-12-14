import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/workbench/remote_move_target.dart';

/// The same-host move target picker: the remote root's folders, walk in and
/// back up by breadcrumb or 上一级, confirm the directory shown. The listing
/// comes from the caller; errors surface inside the dialog.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<String?> pick(
    WidgetTester tester, {
    required Future<List<DemoFile>> Function(String) listFolders,
    Future<void> Function(WidgetTester)? drive,
  }) async {
    String? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                result = await showRemoteMoveTarget(
                  context,
                  hostLabel: 'web-01',
                  count: 2,
                  listFolders: listFolders,
                );
              },
              child: const Text('pick'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('pick'));
    await tester.pumpAndSettle();
    await drive?.call(tester);
    await tester.pumpAndSettle();
    return result;
  }

  DemoFile folder(String path, String name) =>
      DemoFile('$path/$name', name, folder: true, kind: '文件夹');

  testWidgets(
    'starts at the root, walks into a folder, back up, and confirms the directory shown',
    (tester) async {
      final listed = <String>[];
      final result = await pick(
        tester,
        listFolders: (path) async {
          listed.add(path);
          return switch (path) {
            '/' => [
              folder('', 'var'),
              folder('', 'home'),
              DemoFile('/readme.md', 'readme.md', size: '1 KB'),
              DemoFile('/link', 'link', folder: true, symlink: true),
            ],
            '/home' => [folder('/home', 'ubuntu')],
            _ => [],
          };
        },
        drive: (tester) async {
          expect(find.text('移动 2 项到…'), findsOneWidget);
          expect(find.textContaining('在 web-01 本机移动'), findsOneWidget);
          expect(
            find.byKey(const ValueKey('remote-move-target-folder-var')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('remote-move-target-folder-home')),
            findsOneWidget,
          );
          // Only plain folders: files and symlinked directories are not targets.
          expect(find.text('readme.md'), findsNothing);
          expect(find.text('link'), findsNothing);
          IconButton upButton() => tester.widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.arrow_upward),
          );
          expect(upButton().onPressed, isNull, reason: 'already at the root');
          await tester.tap(
            find.byKey(const ValueKey('remote-move-target-folder-home')),
          );
          await tester.pumpAndSettle();
          expect(listed, ['/', '/home']);
          expect(
            find.byKey(const ValueKey('remote-move-target-folder-ubuntu')),
            findsOneWidget,
          );
          // The breadcrumb's root segment returns to the root.
          expect(find.text('home'), findsOneWidget, reason: 'breadcrumb');
          await tester.tap(find.text('/'));
          await tester.pumpAndSettle();
          expect(listed.last, '/');
          await tester.tap(
            find.byKey(const ValueKey('remote-move-target-folder-var')),
          );
          await tester.pumpAndSettle();
          await tester.tap(
            find.byKey(const ValueKey('remote-move-target-confirm')),
          );
        },
      );
      expect(result, '/var');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('an empty root says so; a failed listing shows its reason', (
    tester,
  ) async {
    final result = await pick(
      tester,
      listFolders: (path) async => [],
      drive: (tester) async {
        expect(find.text('此目录没有子文件夹'), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey('remote-move-target-confirm')),
        );
      },
    );
    expect(result, '/');
    final cancelled = await pick(
      tester,
      listFolders: (path) async => throw StateError('SSH 会话已断开'),
      drive: (tester) async {
        expect(find.text('SSH 会话已断开'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('remote-move-target-error')),
          findsOneWidget,
        );
        await tester.tap(find.text('取消'));
      },
    );
    expect(cancelled, isNull);
    expect(tester.takeException(), isNull);
  });
}
