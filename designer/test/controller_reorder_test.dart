import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mirror_designer/src/controller.dart';
import 'package:mirror_designer/src/engine/engine.dart';

String _document() => jsonEncode(<String, Object>{
      'canvas': <String, int>{'width': 64, 'height': 32},
      'background': '#000000',
      'widgets': <Object>[
        for (final id in <String>['A', 'B', 'C', 'D'])
          <String, Object>{
            'type': 'text',
            'id': id,
            'text': id,
            'rect': <int>[0, 0, 16, 8],
            'font': 'display6',
            'color': '#FFFFFF',
          },
      ],
    });

List<String> _ids(DesignerController controller) => <String>[
      for (var i = 0; i < controller.doc.widgetCount; i++)
        controller.doc.widgetAt(i)!.id,
    ];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<DesignerController> boot() async {
    final controller = DesignerController(MirrorEngine.open());
    addTearDown(controller.dispose);
    await controller.loadJson(_document());
    expect(controller.error, isNull);
    expect(controller.dirty, isFalse);
    return controller;
  }

  for (final move
      in <({int selected, int from, int to, int expected, List<String> order})>[
    (
      selected: 1,
      from: 0,
      to: 3,
      expected: 0,
      order: <String>['B', 'C', 'D', 'A']
    ),
    (
      selected: 2,
      from: 3,
      to: 0,
      expected: 3,
      order: <String>['D', 'A', 'B', 'C']
    ),
    (
      selected: 3,
      from: 0,
      to: 3,
      expected: 2,
      order: <String>['B', 'C', 'D', 'A']
    ),
    (
      selected: 0,
      from: 3,
      to: 0,
      expected: 1,
      order: <String>['D', 'A', 'B', 'C']
    ),
    (
      selected: 0,
      from: 0,
      to: 3,
      expected: 3,
      order: <String>['B', 'C', 'D', 'A']
    ),
    (
      selected: 3,
      from: 3,
      to: 0,
      expected: 0,
      order: <String>['D', 'A', 'B', 'C']
    ),
    (
      selected: 0,
      from: 1,
      to: 3,
      expected: 0,
      order: <String>['A', 'C', 'D', 'B']
    ),
    (
      selected: 3,
      from: 2,
      to: 0,
      expected: 3,
      order: <String>['C', 'A', 'B', 'D']
    ),
  ]) {
    test(
        'move ${move.from} to ${move.to} retains selected '
        '${move.selected} for subsequent edit and delete', () async {
      final controller = await boot();
      controller.select(move.selected);
      final selectedId = controller.doc.widgetAt(controller.selected)!.id;

      await controller.reorder(move.from, move.to);
      expect(_ids(controller), move.order);
      expect(controller.selected, move.expected);
      expect(controller.doc.widgetAt(controller.selected)!.id, selectedId);
      expect(controller.dirty, isTrue);
      expect(controller.canUndo, isTrue);

      await controller
          .updateSelected((widget) => widget.setString('text', 'edited'));
      for (var i = 0; i < controller.doc.widgetCount; i++) {
        final widget = controller.doc.widgetAt(i)!;
        expect(widget.getString('text'),
            widget.id == selectedId ? 'edited' : widget.id);
      }
      await controller.deleteSelected();
      expect(_ids(controller),
          move.order.where((id) => id != selectedId).toList());
    });
  }

  test('a reorder without a selection does not select a widget', () async {
    final controller = await boot();
    await controller.reorder(0, 3);
    expect(controller.selected, -1);
    expect(_ids(controller), <String>['B', 'C', 'D', 'A']);
    await controller.reorder(3, 0);
    expect(controller.selected, -1);
    expect(_ids(controller), <String>['A', 'B', 'C', 'D']);
  });

  for (final move in <(int, int)>[
    (-1, 0),
    (4, 0),
    (0, -1),
    (0, 4),
    (1, 1),
    (-1, -1),
    (4, 4),
  ]) {
    test('invalid or same-index move $move preserves clean state and history',
        () async {
      final controller = await boot();
      controller.select(1);
      final before = controller.exportJson();
      await controller.reorder(move.$1, move.$2);
      expect(controller.exportJson(), before);
      expect(controller.selected, 1);
      expect(controller.dirty, isFalse);
      expect(controller.canUndo, isFalse);
      expect(controller.canRedo, isFalse);

      // An ignored move must not consume an existing redo branch either.
      await controller.reorder(0, 3);
      await controller.undo();
      controller.markSaved('layout.json');
      await controller.reorder(move.$1, move.$2);
      expect(controller.exportJson(), before);
      expect(controller.dirty, isFalse);
      expect(controller.canUndo, isFalse);
      expect(controller.canRedo, isTrue);
      await controller.redo();
      expect(_ids(controller), <String>['B', 'C', 'D', 'A']);
    });
  }

  test('undo and redo restore document order for both move directions',
      () async {
    final controller = await boot();
    controller.select(1);
    await controller.reorder(0, 3);
    await controller.reorder(2, 0);
    expect(_ids(controller), <String>['D', 'B', 'C', 'A']);
    await controller.undo();
    expect(_ids(controller), <String>['B', 'C', 'D', 'A']);
    await controller.undo();
    expect(_ids(controller), <String>['A', 'B', 'C', 'D']);
    expect(controller.canUndo, isFalse);
    await controller.redo();
    expect(_ids(controller), <String>['B', 'C', 'D', 'A']);
    await controller.redo();
    expect(_ids(controller), <String>['D', 'B', 'C', 'A']);
    expect(controller.canRedo, isFalse);
    // Selection history is deliberately not part of the document undo contract.
  });
}
