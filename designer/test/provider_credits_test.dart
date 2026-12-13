import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mirror_designer/src/ui/location_picker.dart';

import 'support/credit_links.dart';

void main() {
  testWidgets('location credits open source pages without sharing the choice',
      (tester) async {
    final urls = captureCreditLinks(tester);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: LocationPicker(
            initial: const LocationChoice(
              latitude: 18.4486,
              longitude: -66.0473,
              place: 'My mirror',
            ),
            onChanged: (_) => fail('Opening credits changed the location'),
            geocode: (_) => fail('Opening credits searched for a place'),
            timezoneLookup: (_, __) => fail('Opening credits sent coordinates'),
          ),
        ),
      ),
    ));

    expect(urls, isEmpty);
    for (final label in ['Open-Meteo', 'GeoNames', 'CC BY 4.0']) {
      final link = find.text(label);
      await tester.ensureVisible(link);
      await tester.tap(link);
      await tester.pump();
    }
    expect(urls, <String>[
      'https://open-meteo.com/',
      'https://www.geonames.org/',
      'https://creativecommons.org/licenses/by/4.0/',
    ]);
  });

  testWidgets('an unavailable link handler leaves the address readable',
      (tester) async {
    captureCreditLinks(tester, canOpen: false);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: LocationPicker(onChanged: (_) {})),
    ));

    await tester.tap(find.text('GeoNames'));
    await tester.pumpAndSettle();
    expect(find.text('Could not open this link'), findsOneWidget);
    expect(find.text('https://www.geonames.org/'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.text('GeoNames'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
  });
}
