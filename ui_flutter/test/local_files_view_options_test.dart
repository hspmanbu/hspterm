import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/local_storage.dart';
import 'package:hspterm/prototype/local_files.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/workbench/local_files_model.dart';

/// The 本地文件 panel's 文件视图选项 menu (the ⋯ button of the toolbar): the
/// four toggles show their live check mark and flip it on click. Round-8
/// regression — 目录优先 / 显示隐藏文件 / 紧凑列表 were built without their
/// state bound, so the check marks never appeared (the SFTP panel's menu
/// already bound them).

final menu = find.byKey(const ValueKey('local-view-options'));

/// The filter entry keeps its own key; the three toggles carry menu keys.
Finder item(String id) => find.byKey(
  id == 'filter' ? const ValueKey('local-filter') : ValueKey('local-menu-$id'),
);

/// The check mark the user sees: the item's Checkbox.
bool checked(WidgetTester tester, String id) => tester
    .widget<Checkbox>(
      find.descendant(of: item(id), matching: find.byType(Checkbox)),
    )
    .value!;

Future<void> openMenu(WidgetTester tester) async {
  await tester.tap(menu);
  await tester.pumpAndSettle();
}

Future<void> click(WidgetTester tester, String id) async {
  await tester.tap(item(id));
  await tester.pumpAndSettle();
}

Future<void> mount(WidgetTester tester, WorkbenchModel m) async {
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

void main() {
  late WorkbenchModel m;

  setUp(() {
    m = WorkbenchModel()..demo();
    m.localStore = LocalFilesController(backend: MemoryLocalStorage());
  });

  tearDown(() {
    m.dispose();
  });

  testWidgets('the four options show their default check marks', (
    tester,
  ) async {
    await mount(tester, m);
    await openMenu(tester);
    expect(checked(tester, 'folders-first'), isTrue, reason: 'on by default');
    expect(checked(tester, 'filter'), isFalse);
    expect(checked(tester, 'hidden'), isFalse);
    expect(checked(tester, 'compact'), isFalse);
    // Close the menu on a far corner, well clear of where it opened.
    await tester.tapAt(const Offset(760, 560));
    await tester.pumpAndSettle();
    expect(menu, findsOneWidget);
  });

  testWidgets('clicking 显示隐藏文件 toggles its check mark both ways', (
    tester,
  ) async {
    await mount(tester, m);
    await openMenu(tester);
    expect(checked(tester, 'hidden'), isFalse);
    await click(tester, 'hidden');
    await openMenu(tester);
    expect(checked(tester, 'hidden'), isTrue, reason: 'lit after the click');
    // The other three did not move.
    expect(checked(tester, 'folders-first'), isTrue);
    expect(checked(tester, 'compact'), isFalse);
    expect(checked(tester, 'filter'), isFalse);
    await click(tester, 'hidden');
    await openMenu(tester);
    expect(checked(tester, 'hidden'), isFalse, reason: 'cleared again');
    // The menu stays usable: dismiss through an item that opens nothing.
    await click(tester, 'compact');
    await openMenu(tester);
    expect(checked(tester, 'compact'), isTrue);
    await click(tester, 'compact');
  });

  testWidgets('目录优先 flips off and back on without touching the others', (
    tester,
  ) async {
    await mount(tester, m);
    await openMenu(tester);
    await click(tester, 'folders-first');
    await openMenu(tester);
    expect(checked(tester, 'folders-first'), isFalse);
    expect(checked(tester, 'hidden'), isFalse);
    expect(checked(tester, 'compact'), isFalse);
    await click(tester, 'folders-first');
    await openMenu(tester);
    expect(checked(tester, 'folders-first'), isTrue);
    await click(tester, 'filter');
    await openMenu(tester);
    expect(checked(tester, 'filter'), isTrue);
    await click(tester, 'filter');
  });
}
