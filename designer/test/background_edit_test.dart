import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mirror_designer/src/engine/engine.dart';
import 'package:mirror_designer/src/ui/app.dart';
import 'package:mirror_designer/src/ui/panel_view.dart';

// As in preset_push_test.dart, keep the real-asset workspace flow first:
// this harness only delivers the stock manifest in the first widget test.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues(<String, Object>{}));

  Future<void> pumpUntil(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 240 && !done(); i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue, reason: 'the workspace did not finish the action');
  }

  testWidgets(
      'Background edits survive cancellation, undo, redo and saving; '
      'only explicit discard loses them', (tester) async {
    final directory = Directory.systemTemp.createTempSync('background-edit');
    addTearDown(() => directory.deleteSync(recursive: true));
    final savedFile = File('${directory.path}/layout.json');
    final engine = MirrorEngine.open();
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(home: WorkspaceScreen(engine: engine)));
    // The workspace owns and disposes the engine through its controller.
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));

    await pumpUntil(
        tester, () => find.text('Clock style').evaluate().isNotEmpty);
    final controller =
        tester.widget<PanelView>(find.byType(PanelView)).controller;
    await pumpUntil(tester,
        () => controller.doc.name == 'mini' && controller.image != null);
    expect(controller.dirty, isFalse);
    expect(controller.canUndo, isFalse);
    final original = controller.exportJson();
    final originalBackground = controller.doc.background;
    const editedBackground = '#FF9F43';
    expect(originalBackground, isNot(editedBackground));
    await tester.runAsync(() => savedFile.writeAsString(original));
    controller.markSaved(savedFile.path);

    Future<void> openBackground() async {
      final tile = find.text('Background');
      await tester.ensureVisible(tile);
      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(find.byType(TextFormField), findsNothing);
    }

    Future<void> editBackground(String swatch, String value) async {
      await openBackground();
      await tester.tap(find.byTooltip(swatch));
      await tester.pump();
      await tester.tap(find.text('Use color'));
      await pumpUntil(
          tester, () => find.byTooltip('Undo').evaluate().isNotEmpty);
      expect(controller.doc.background, value);
      await tester.pumpAndSettle();
    }

    Future<void> pick(String name) async {
      await tester.ensureVisible(find.text('Clock style'));
      await tester.tap(find.text('Clock style'));
      await tester.pumpAndSettle();
      final chip = find.widgetWithText(ChoiceChip, name);
      await tester.ensureVisible(chip);
      await tester.tap(chip);
      await tester.pump();
    }

    Future<void> expectGuard() async {
      await pumpUntil(
          tester, () => find.byType(AlertDialog).evaluate().isNotEmpty);
      expect(find.widgetWithText(TextButton, 'Cancel'), findsOneWidget);
      expect(find.widgetWithText(TextButton, 'Discard'), findsOneWidget);
    }

    await openBackground();
    await tester.tap(find.byKey(const ValueKey('color-wheel')));
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(controller.exportJson(), original);
    expect(controller.canUndo, isFalse);

    await editBackground('Orange', editedBackground);
    expect(jsonDecode(controller.exportJson())['background'], editedBackground);
    final edited = controller.exportJson();
    await pick('Detailed weather');
    await expectGuard();
    expect(controller.exportJson(), edited,
        reason: 'replacement must wait for the discard decision');
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(controller.exportJson(), edited);
    expect(controller.dirty, isTrue);
    expect(controller.canUndo, isTrue);

    await tester.tap(find.byTooltip('Undo'));
    await pumpUntil(
        tester,
        () =>
            tester
                .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.redo))
                .onPressed !=
            null);
    expect(controller.exportJson(), original);
    expect(controller.doc.background, originalBackground);
    expect(controller.canUndo, isFalse,
        reason: 'one background edit is one undo');
    await tester.tap(find.byTooltip('Redo'));
    await pumpUntil(
        tester,
        () =>
            tester
                .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.undo))
                .onPressed !=
            null);
    expect(controller.exportJson(), edited);
    expect(controller.canRedo, isFalse);

    // The existing Save branch must persist the edited value before replacing
    // the document, without needing a platform file-picker in this host test.
    await pick('Detailed weather');
    await expectGuard();
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await pumpUntil(
        tester, () => controller.doc.name == 'quad' && !controller.dirty);
    final saved = await tester.runAsync(savedFile.readAsString);
    expect(jsonDecode(saved!), jsonDecode(edited));
    final quad = await tester
        .runAsync(() => File('../layouts/quad.json').readAsString());
    expect(jsonDecode(controller.exportJson()), jsonDecode(quad!));

    // A second edit still cannot disappear until Discard is chosen explicitly.
    await tester.pumpAndSettle();
    await editBackground('White', '#FFFFFF');
    final discardable = controller.exportJson();
    await pick('Clock & weather');
    await expectGuard();
    expect(controller.exportJson(), discardable);
    await tester.tap(find.widgetWithText(TextButton, 'Discard'));
    await pumpUntil(
        tester, () => controller.doc.name == 'mini' && !controller.dirty);
    expect(controller.exportJson(), original);
    expect(controller.canUndo, isFalse);
    expect(controller.canRedo, isFalse);
    expect(jsonDecode((await tester.runAsync(savedFile.readAsString))!),
        jsonDecode(edited),
        reason: 'discarding the later draft must not overwrite saved work');

    // Text and accent can belong to different parts of a clock. Selecting
    // either must leave the other colors (and the message itself) alone.
    tester.view.physicalSize = const Size(360, 640);
    await tester.runAsync(() => controller.loadJson('''
      {"canvas":{"width":64,"height":32},"background":"#000000","widgets":[
        {"type":"text","rect":[0,0,64,8],"text":"HELLO","color":"#FFFFFF"},
        {"type":"weather","rect":[0,8,64,24],"color":"#00E5FF","accent":"#FF9F43"}
      ]}
    '''));
    await tester.pumpAndSettle();
    for (final label in ['Text color', 'Accent', 'Main color']) {
      await tester.ensureVisible(find.text(label));
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
      expect(find.byType(EditableText), findsNothing);
      await tester.tap(find.byTooltip('Green'));
      await tester.pump();
      await tester.tap(find.text('Use color'));
      await tester.pumpAndSettle();
      final main = controller.doc.widgetAt(1)!;
      expect(controller.doc.widgetAt(0)!.getString('text'), 'HELLO');
      expect(controller.doc.widgetAt(0)!.getString('color'), '#55EE77');
      expect(main.getString('color'),
          label == 'Main color' ? '#55EE77' : '#00E5FF');
      expect(main.getString('accent'),
          label == 'Text color' ? '#FF9F43' : '#55EE77');
      expect(controller.doc.background, '#000000');
    }
    await tester.ensureVisible(find.text('HELLO'));
    await tester.tap(find.text('HELLO'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), 'HI');
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(controller.doc.widgetAt(0)!.getString('text'), 'HI');
  });
}
