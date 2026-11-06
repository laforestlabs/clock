import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mirror_designer/src/engine/engine.dart';
import 'package:mirror_designer/src/ui/app.dart';
import 'package:mirror_designer/src/ui/color_field.dart';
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

    final quadChip = find.widgetWithText(ChoiceChip, 'quad');
    await pumpUntil(tester, () => quadChip.evaluate().isNotEmpty);
    final controller =
        tester.widget<PanelView>(find.byType(PanelView)).controller;
    await pumpUntil(tester,
        () => controller.doc.name == 'mini' && controller.image != null);
    expect(controller.dirty, isFalse);
    expect(controller.canUndo, isFalse);
    final original = controller.exportJson();
    final originalBackground = controller.doc.background;
    const editedBackground = '#123456';
    expect(originalBackground, isNot(editedBackground));
    await tester.runAsync(() => savedFile.writeAsString(original));
    controller.markSaved(savedFile.path);

    Finder backgroundInput() => find.descendant(
          of: find.byWidgetPredicate(
              (widget) => widget is ColorField && widget.label == 'Background'),
          matching: find.byType(TextFormField),
        );

    Future<void> editBackground(String value) async {
      final input = backgroundInput();
      await tester.ensureVisible(input);
      await tester.enterText(input, value);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await pumpUntil(tester, () => controller.doc.background == value);
      await tester.pump();
    }

    Future<void> pick(String name) async {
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

    await editBackground(editedBackground);
    expect(jsonDecode(controller.exportJson())['background'], editedBackground);
    final edited = controller.exportJson();
    await pick('quad');
    await expectGuard();
    expect(controller.exportJson(), edited,
        reason: 'replacement must wait for the discard decision');
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(controller.exportJson(), edited);
    expect(controller.dirty, isTrue);
    expect(controller.canUndo, isTrue);

    // The simplified view has no undo buttons; use the same controller actions
    // that the developer view exposes, after editing through the real control.
    await tester.runAsync(controller.undo);
    await tester.pump();
    expect(controller.exportJson(), original);
    expect(controller.doc.background, originalBackground);
    expect(controller.canUndo, isFalse,
        reason: 'one background edit is one undo');
    await tester.runAsync(controller.redo);
    await tester.pump();
    expect(controller.exportJson(), edited);
    expect(controller.canRedo, isFalse);

    // The existing Save branch must persist the edited value before replacing
    // the document, without needing a platform file-picker in this host test.
    await pick('quad');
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
    await editBackground('#654321');
    final discardable = controller.exportJson();
    await pick('mini');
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
  });
}
