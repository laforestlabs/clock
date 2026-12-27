import 'dart:math' as math;

import 'package:flutter/material.dart';

/// The editor stores RGB strings, but people choose colors by sight or name.
class ColorPickerTile extends StatelessWidget {
  const ColorPickerTile({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
  });

  final String label;
  final String value;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final rgb = int.tryParse(value.replaceFirst('#', ''), radix: 16);
    final color = Color(0xff000000 | (rgb ?? 0));
    return ListTile(
      leading: _Sample(color),
      title: Text(label),
      trailing: const Icon(Icons.chevron_right),
      onTap: () async {
        final result = await showDialog<Color>(
          context: context,
          builder: (_) => _ColorDialog(label: label, initial: color),
        );
        if (!context.mounted || result == null || result == color) return;
        final hex = (result.toARGB32() & 0xffffff).toRadixString(16);
        onChanged('#${hex.padLeft(6, '0').toUpperCase()}');
      },
    );
  }
}

String _name(Color color) {
  final hsv = HSVColor.fromColor(color);
  if (hsv.value < .06) return 'Black';
  if (hsv.saturation < .08) return hsv.value > .94 ? 'White' : 'Gray';
  const hues = [
    'Red',
    'Orange',
    'Yellow',
    'Lime',
    'Green',
    'Mint',
    'Cyan',
    'Sky blue',
    'Blue',
    'Purple',
    'Magenta',
    'Pink',
  ];
  final hue = hues[(hsv.hue / 30).round() % hues.length];
  return hsv.value < .5 ? 'Dark ${hue.toLowerCase()}' : hue;
}

class _Sample extends StatelessWidget {
  const _Sample(this.color, {this.selected = false});

  final Color color;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: _name(color),
      child: Container(
        width: 32,
        height: 32,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: color,
          border: Border.all(color: Theme.of(context).colorScheme.outline),
        ),
        child: selected
            ? Icon(Icons.check,
                size: 20,
                color:
                    color.computeLuminance() > .4 ? Colors.black : Colors.white)
            : null,
      ),
    );
  }
}

class _ColorDialog extends StatefulWidget {
  const _ColorDialog({required this.label, required this.initial});

  final String label;
  final Color initial;

  @override
  State<_ColorDialog> createState() => _ColorDialogState();
}

class _ColorDialogState extends State<_ColorDialog> {
  // The draft stays here. Dragging never generates undo steps or device writes.
  late HSVColor _draft = HSVColor.fromColor(widget.initial);
  Color get _selected => Color(_draft.toColor().toARGB32());

  static const _favorites = [
    Color(0xff000000),
    Color(0xffffffff),
    Color(0xff00e5ff),
    Color(0xff3366ff),
    Color(0xffaa55ff),
    Color(0xffff4081),
    Color(0xffff3333),
    Color(0xffff9f43),
    Color(0xffffea4d),
    Color(0xff55ee77),
  ];

  Widget _wheel(double size) {
    final radius = size / 2;
    void pick(Offset point) {
      final delta = point - Offset(radius, radius);
      setState(() {
        _draft = HSVColor.fromAHSV(
          1,
          (delta.direction * 180 / math.pi) % 360,
          (delta.distance / radius).clamp(0, 1),
          // A black background should respond to the very first touch.
          _draft.value == 0 ? 1 : _draft.value,
        );
      });
    }

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      excludeFromSemantics: true,
      onTapUp: (e) => pick(e.localPosition),
      onPanStart: (e) => pick(e.localPosition),
      onPanUpdate: (e) => pick(e.localPosition),
      child: CustomPaint(
        key: const ValueKey('color-wheel'),
        size: Size.square(size),
        painter: _WheelPainter(_draft),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final color = _selected;
    final theme = Theme.of(context);
    final wide = MediaQuery.sizeOf(context).width >= 600;
    final controls = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text('Brightness', style: theme.textTheme.labelLarge),
        Slider(
          value: _draft.value,
          semanticFormatterCallback: (v) => '${(v * 100).round()}%',
          onChanged: (v) => setState(() => _draft = _draft.withValue(v)),
        ),
        SizedBox(
          width: 240,
          child: Wrap(
            alignment: WrapAlignment.center,
            children: [
              for (final sample in _favorites)
                IconButton(
                  tooltip: _name(sample),
                  onPressed: () =>
                      setState(() => _draft = HSVColor.fromColor(sample)),
                  icon: ExcludeSemantics(
                      child: _Sample(sample, selected: sample == color)),
                ),
            ],
          ),
        ),
      ],
    );
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: SizedBox(
        width: wide ? 640 : 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                child: Column(
                  children: [
                    Row(children: [
                      Expanded(
                          child: Text(widget.label,
                              style: theme.textTheme.titleLarge)),
                      _Sample(color),
                    ]),
                    const SizedBox(height: 14),
                    LayoutBuilder(builder: (context, bounds) {
                      if (wide) {
                        return Row(children: [
                          _wheel(math.min(216, bounds.maxWidth * .42)),
                          const SizedBox(width: 16),
                          Expanded(child: controls),
                        ]);
                      }
                      return Column(children: [
                        _wheel(math.min(232, bounds.maxWidth - 16)),
                        const SizedBox(height: 16),
                        controls,
                      ]);
                    }),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(12),
              child: OverflowBar(
                alignment: MainAxisAlignment.end,
                spacing: 12,
                children: [
                  TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: const Text('Cancel')),
                  FilledButton(
                      onPressed: () => Navigator.pop(context, _selected),
                      child: const Text('Use color')),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _WheelPainter extends CustomPainter {
  const _WheelPainter(this.color);

  final HSVColor color;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final radius = size.width / 2;
    const hue = SweepGradient(colors: [
      Color(0xffff0000),
      Color(0xffffff00),
      Color(0xff00ff00),
      Color(0xff00ffff),
      Color(0xff0000ff),
      Color(0xffff00ff),
      Color(0xffff0000),
    ]);
    const saturation =
        RadialGradient(colors: [Colors.white, Color(0x00ffffff)]);
    for (final gradient in const <Gradient>[hue, saturation]) {
      canvas.drawCircle(
          rect.center, radius, Paint()..shader = gradient.createShader(rect));
    }
    final point = rect.center +
        Offset.fromDirection(
            color.hue * math.pi / 180, color.saturation * radius);
    final ring = Paint()..style = PaintingStyle.stroke;
    canvas.drawCircle(
        point,
        9,
        ring
          ..color = Colors.black
          ..strokeWidth = 5);
    canvas.drawCircle(
        point,
        9,
        ring
          ..color = Colors.white
          ..strokeWidth = 3);
  }

  @override
  bool shouldRepaint(_WheelPainter oldDelegate) =>
      color.hue != oldDelegate.color.hue ||
      color.saturation != oldDelegate.color.saturation;
}
