// The guided setup walkthrough, driven end to end with fake device seams:
// the Name step (keep the generated identity, rename, reject junk), the WiFi
// step (a confirmed join continues by itself; a rejection or an unanswered
// push stays on the step and offers the list again), the three location
// sources (ZIP → candidate list, GPS, map pin, raw coordinates) and the
// display step's prefills (timezone from whatever the source said about the
// zone, Fahrenheit from the country). No BLE, no network and no device
// position in any of it, which is the whole point of the injected seams on
// MirrorOnboardingPage.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:mirror_designer/src/services/device_location.dart';
import 'package:mirror_designer/src/services/mirror_location.dart';
import 'package:mirror_designer/src/services/mirror_wifi.dart';
import 'package:mirror_designer/src/services/mirror_wifi_status.dart';
import 'package:mirror_designer/src/ui/onboarding_screen.dart';

const String _zipJson = '''
{"results":[
  {"name":"San Francisco","latitude":37.77493,"longitude":-122.41942,
   "country_code":"US","admin1":"California","timezone":"America/Los_Angeles",
   "country":"United States"},
  {"name":"Saint-Maur-des-Fosses","latitude":48.79395,"longitude":2.49323,
   "country_code":"FR","admin1":"Ile-de-France Region",
   "timezone":"Europe/Paris","country":"France"}
]}''';

void main() {
  // Phone-ish surface so the test catches what an owner on a phone would
  // see, including any bottom-bar overflow.
  setUp(() {
    final view =
        TestWidgetsFlutterBinding.instance.platformDispatcher.views.single;
    view.devicePixelRatio = 3;
    view.physicalSize = const Size(420 * 3, 840 * 3);
    addTearDown(view.resetDevicePixelRatio);
    addTearDown(view.resetPhysicalSize);
  });

  /// Pushes the wizard over a placeholder route so its final pop behaves like
  /// the real screen's Navigator.pop over the Mirror page.
  Future<void> open(WidgetTester tester, MirrorOnboardingPage page) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              Navigator.of(context)
                  .push(MaterialPageRoute<void>(builder: (_) => page));
            });
            return const SizedBox.shrink();
          },
        ),
      ),
    ));
    await tester.pumpAndSettle(); // push animation
  }

  /// The wizard's primary button (Connect / Continue / Finish setup).
  Finder primary(String label) => find.widgetWithText(FilledButton, label);

  Finder queryField() => find.widgetWithText(TextField, 'ZIP or city name');

  Finder nameField() => find.widgetWithText(TextField, 'Mirror name');

  /// The picker's place label, as the owner would read it.
  String placeLabel(WidgetTester tester) => tester
      .widget<TextField>(find.ancestor(
          of: find.text('Place name'), matching: find.byType(TextField)))
      .controller!
      .text;

  /// Leave the Name step: the one decision every walkthrough starts with.
  Future<void> passName(WidgetTester tester) async {
    await tester.tap(primary('Continue'));
    await tester.pump();
    await tester.pump();
  }

  /// Pick a scanned network and type a password, leaving the draft with the
  /// wizard.
  Future<void> pickNetwork(WidgetTester tester, String ssid) async {
    await tester.tap(find.widgetWithText(ListTile, ssid));
    await tester.pump();
    await tester.enterText(
      find.ancestor(of: find.text('Password'), matching: find.byType(TextField)),
      'hunter2',
    );
    await tester.pump();
  }

  Future<void> tapVisible(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.tap(target);
    await tester.pump();
  }

  Future<void> confirm(WidgetTester tester, String action) async {
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(
        of: find.byType(AlertDialog).last,
        matching: find.widgetWithText(FilledButton, action)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('full walkthrough: WiFi, ZIP search, derived display step',
      (tester) async {
    WifiConfig? pushedWifi;
    Map<String, dynamic>? pushedConfig;
    final requests = <Uri>[];

    await open(
      tester,
      MirrorOnboardingPage(
        includeWifi: true,
        wifiScan: () async => const <BleWifiNetwork>[
          BleWifiNetwork(
              ssid: 'CafeNet', rssi: -50, security: WifiSecurity.secured),
        ],
        wifiPush: (w) async {
          pushedWifi = w;
          return 'wifi ok';
        },
        wifiAwait: () async =>
            const BleWifiResult(connected: true, detail: '192.168.1.9'),
        geocode: (q) => geocodeSearch(q, fetcher: (uri) async {
          requests.add(uri);
          return _zipJson;
        }),
        // The geocoder's hit carries its own zone; asking again would be a
        // second provider round trip for nothing.
        timezoneLookup: (lat, lon) async =>
            fail('the ZIP hit already knows its timezone'),
        configPush: (json) async {
          pushedConfig = json;
          return 'config ok';
        },
      ),
    );

    // Step 1: name the mirror, replacing the generated identity that is
    // pushed with the rest of the config at the end.
    await tester.enterText(nameField(), 'Kitchen');
    await tester.pump();
    await passName(tester);

    // Step 2: pick the scanned network, type the password, connect.
    expect(find.text('Looking for Wi-Fi networks…'), findsNothing);
    await pickNetwork(tester, 'CafeNet');
    await tester.tap(primary('Connect'));
    await tester.pump();
    await tester.pump();
    expect(pushedWifi, isNotNull);
    expect(pushedWifi!.ssid, 'CafeNet');
    // A confirmed join continues by itself: no second tap, and no note the
    // owner has nothing to do about.
    expect(queryField(), findsOne);

    // Step 3: the ZIP resolves to a candidate list; pick the first hit.
    await tester.enterText(queryField(), '94105');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Find'));
    await tester.pumpAndSettle();
    expect(requests, isEmpty);
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(requests, isEmpty);
    await tester.tap(find.widgetWithText(FilledButton, 'Find'));
    await confirm(tester, 'Search Open-Meteo');
    expect(requests.single.scheme, 'https');
    expect(requests.single.host, 'geocoding-api.open-meteo.com');
    expect(requests.single.queryParameters['name'], '94105');
    expect(find.text('Did you mean:'), findsOne);
    await tapVisible(tester, find.text('San Francisco, California, United States'));
    await tester.pump();
    // The card shows what will be pushed; the place label prefills from the
    // selection.
    expect(find.text('37.77493, -122.41942'), findsOne);
    expect(placeLabel(tester), 'San Francisco');
    await tester.tap(primary('Use location'));
    await tester.pump();
    await tester.pump();

    // Step 4: timezone prefilled from America/Los_Angeles, Fahrenheit
    // prefilled from the US; the owner switches to a 24-hour clock.
    expect(find.text('Los Angeles'), findsOne);
    await tester.tap(find.text('24-hour clock'));
    await tester.pump();
    await tester.tap(primary('Finish setup'));
    await tester.pumpAndSettle();

    expect(pushedConfig, isNotNull);
    expect(pushedConfig!['name'], 'Kitchen');
    expect(pushedConfig!['timezone'], 'PST8PDT,M3.2.0,M11.1.0');
    expect(pushedConfig!['latitude'], '37.77493');
    expect(pushedConfig!['longitude'], '-122.41942');
    expect(pushedConfig!['place'], 'San Francisco');
    expect(pushedConfig!['clock12h'], isFalse);
    expect(pushedConfig!['temp_unit'], 'F');
    expect(find.text('Set up your mirror'), findsNothing); // popped
  });

  testWidgets('a map pin carries coordinates, the default label and a zone',
      (tester) async {
    Map<String, dynamic>? pushedConfig;
    final maps = <LatLng?>[];
    final timezones = <Uri>[];
    await open(
      tester,
      MirrorOnboardingPage(
        includeWifi: false,
        geocode: (q) async => fail('search must not run when pinning'),
        timezoneLookup: (lat, lon) =>
            timezoneIanaForCoordinates(lat, lon, fetcher: (uri) async {
          timezones.add(uri);
          return '{"timezone":"Europe/Berlin"}';
        }),
        pickOnMap: (context, {initial}) async {
          maps.add(initial);
          return const LatLng(52.52437, 13.41053);
        },
        configPush: (json) async {
          pushedConfig = json;
          return 'config ok';
        },
      ),
    );
    await passName(tester);

    await tester.tap(find.text('Map'));
    await tester.pump();
    await tester.tap(find.text('Pin it on a map'));
    await tester.pumpAndSettle();
    expect(maps, isEmpty);
    await confirm(tester, 'Load map');
    expect(maps, <LatLng?>[null]);
    expect(timezones, isEmpty);
    expect(find.text('52.52437, 13.41053'), findsOne);
    expect(placeLabel(tester), 'Home');
    await tapVisible(tester, find.text('Look up timezone'));
    expect(timezones, isEmpty);
    await confirm(tester, 'Send coordinates');
    expect(timezones.single.scheme, 'https');
    expect(timezones.single.host, 'api.open-meteo.com');
    expect(timezones.single.queryParameters, {
      'latitude': '52.52', 'longitude': '13.41', 'timezone': 'auto',
    });
    await tester.tap(primary('Use location'));
    await tester.pump();
    await tester.pump();

    // A pin says nothing about its own zone, so the lookup's answer is what
    // prefills the display step.
    expect(find.text('Berlin'), findsOne);
    await tester.tap(primary('Finish setup'));
    await tester.pumpAndSettle();
    expect(pushedConfig!['latitude'], '52.52437');
    expect(pushedConfig!['longitude'], '13.41053');
    expect(pushedConfig!['place'], 'Home');
    expect(pushedConfig!['timezone'], 'CET-1CEST,M3.5.0,M10.5.0/3');
    expect(pushedConfig!.containsKey('temp_unit'), isFalse);
  });

  testWidgets('GPS uses an approximate point without a timezone lookup',
      (tester) async {
    Map<String, dynamic>? pushedConfig;
    final previous = GeolocatorPlatform.instance;
    final locator = _PhonePosition();
    GeolocatorPlatform.instance = locator;
    addTearDown(() => GeolocatorPlatform.instance = previous);
    await open(
      tester,
      MirrorOnboardingPage(
        includeWifi: false,
        geocode: (q) async => fail('search must not run for GPS'),
        timezoneLookup: (lat, lon) async => fail('GPS does not send a point'),
        configPush: (json) async {
          pushedConfig = json;
          return 'config ok';
        },
      ),
    );
    await passName(tester);

    await tester.tap(find.text('GPS'));
    await tester.pump();
    await tester.tap(find.text('Use my location'));
    await tester.pump();
    await tester.pump();

    expect(locator.accuracy, LocationAccuracy.low);
    expect(find.text('48.86000, 2.29000'), findsOne);
    expect(placeLabel(tester), 'Home');
    // Nothing pages on its own here: the owner leaves when they are ready.
    expect(pushedConfig, isNull);

    await tester.tap(primary('Use location'));
    await tester.pump();
    await tester.pump();
    await tester.tap(primary('Finish setup'));
    await tester.pumpAndSettle();
    expect(pushedConfig!['latitude'], '48.86000');
    expect(pushedConfig!['longitude'], '2.29000');
    expect(pushedConfig!['place'], 'Home');
    expect(pushedConfig!.containsKey('timezone'), isFalse);
  });

  testWidgets('a refused position is reported and blocks the step',
      (tester) async {
    await open(
      tester,
      MirrorOnboardingPage(
        includeWifi: false,
        geocode: (q) async => fail('search must not run for GPS'),
        deviceLocation: () async => throw const DeviceLocationException(
            'Location services are turned off on this device.'),
        timezoneLookup: (lat, lon) async => fail('no fix, no lookup'),
        configPush: (json) async => fail('skip with no changes must not push'),
      ),
    );
    await passName(tester);

    await tester.tap(find.text('GPS'));
    await tester.pump();
    await tester.tap(find.text('Use my location'));
    await tester.pump();
    await tester.pump();

    expect(find.text('Location services are turned off on this device.'),
        findsOne);
    expect(tester.widget<FilledButton>(primary('Use location')).onPressed, isNull);
    await tester.tap(find.text('Skip'));
    await tester.pumpAndSettle();
    await tester.tap(primary('Finish setup'));
    await tester.pumpAndSettle();
  });

  testWidgets('a failed optional lookup still allows using the point',
      (tester) async {
    Map<String, dynamic>? pushedConfig;
    await open(
      tester,
      MirrorOnboardingPage(
        includeWifi: false,
        geocode: (q) async => fail('search must not run for GPS'),
        deviceLocation: () async => const LatLng(48.8584, 2.2945),
        timezoneLookup: (lat, lon) async => null,
        configPush: (json) async {
          pushedConfig = json;
          return 'config ok';
        },
      ),
    );
    await passName(tester);

    await tester.tap(find.text('GPS'));
    await tester.pump();
    await tester.tap(find.text('Use my location'));
    await tester.pump();
    await tester.pump();
    await tapVisible(tester, find.text('Look up timezone'));
    await confirm(tester, 'Send coordinates');

    expect(
      find.textContaining('No timezone found.'),
      findsOne,
    );
    await tester.tap(primary('Use location'));
    await tester.pump();
    await tester.pump();

    await tester.tap(primary('Finish setup'));
    await tester.pumpAndSettle();
    expect(pushedConfig!.containsKey('timezone'), isFalse);
    expect(pushedConfig!['latitude'], '48.85840');
  });

  testWidgets('raw coordinates are accepted without the geocoder',
      (tester) async {
    Map<String, dynamic>? pushedConfig;
    await open(
      tester,
      MirrorOnboardingPage(
        includeWifi: false,
        geocode: (q) async => fail('a coordinate pair must not search'),
        timezoneLookup: (lat, lon) async => fail('manual coordinates stay local'),
        configPush: (json) async {
          pushedConfig = json;
          return 'config ok';
        },
      ),
    );
    await passName(tester);

    await tester.enterText(queryField(), '48.8584, 2.2945');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Find'));
    await tester.pump();
    await tester.pump();
    // The pair selects itself (no candidate list) and labels like a pin:
    // there is no place name to be had from two numbers.
    expect(find.text('48.85840, 2.29450'), findsOne);
    expect(placeLabel(tester), 'Pinned location');
    await tapVisible(tester, find.text('Look up timezone'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    await tester.tap(primary('Use location'));
    await tester.pump();
    await tester.pump();
    await tester.tap(primary('Finish setup'));
    await tester.pumpAndSettle();
    expect(pushedConfig!['latitude'], '48.85840');
    expect(pushedConfig!['longitude'], '2.29450');
  });

  testWidgets('no hits leaves Use location disabled', (tester) async {
    await open(
      tester,
      MirrorOnboardingPage(
        includeWifi: false,
        geocode: (q) async => const <GeocodeResult>[],
        timezoneLookup: (lat, lon) async => fail('no location chosen'),
        configPush: (json) async => 'unused',
      ),
    );
    await passName(tester);

    await tester.enterText(queryField(), 'Atlantis');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Find'));
    await confirm(tester, 'Search Open-Meteo');
    expect(find.textContaining('Nothing found for "Atlantis".'), findsOne);
    expect(tester.widget<FilledButton>(primary('Use location')).onPressed, isNull);
  });

  testWidgets('Skip discards a chosen place and all its display suggestions',
      (tester) async {
    Map<String, dynamic>? pushedConfig;
    await open(
      tester,
      MirrorOnboardingPage(
        includeWifi: false,
        geocode: (q) async => [_parse(_zipJson).last],
        timezoneLookup: (lat, lon) async => fail('no location chosen'),
        configPush: (json) async {
          pushedConfig = json;
          return 'config ok';
        },
      ),
    );
    await passName(tester);
    await tester.enterText(queryField(), 'Saint-Maur');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Find'));
    await confirm(tester, 'Search Open-Meteo');
    // Visit the prefilled display step before changing our mind: even a
    // previously accepted suggestion must not survive Back, then Skip.
    await tester.tap(primary('Use location'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Back'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Skip'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('24-hour clock'));
    await tester.pump();
    await tester.tap(primary('Finish setup'));
    await tester.pumpAndSettle();
    expect(pushedConfig, {
      'clock12h': false,
    });
  });

  testWidgets('late search and GPS answers cannot replace an offline point',
      (tester) async {
    final search = Completer<List<GeocodeResult>>();
    final fix = Completer<LatLng>();
    final sentQueries = <String>[];
    Map<String, dynamic>? payload;
    await open(tester, MirrorOnboardingPage(
      includeWifi: false,
      geocode: (q) {
        sentQueries.add(q);
        return search.future;
      },
      deviceLocation: () => fix.future,
      timezoneLookup: (_, __) async => fail('no timezone was requested'),
      configPush: (json) async {
        payload = json;
        return 'config ok';
      },
    ));
    await passName(tester);
    await tester.enterText(queryField(), 'Paris');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await confirm(tester, 'Search Open-Meteo');
    expect(sentQueries, ['Paris']);
    await tester.tap(find.text('GPS'));
    await tester.pump();
    await tester.tap(find.text('Use my location'));
    await tester.pump();
    await tester.tap(find.text('City / ZIP'));
    await tester.pump();
    await tester.enterText(queryField(), '12.3, -45.6');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Find'));
    await tester.pump();
    search.complete([_parse(_zipJson).last]);
    fix.complete(const LatLng(1, 2));
    await tester.pump();
    await tester.tap(primary('Use location'));
    await tester.pump();
    await tester.tap(primary('Finish setup'));
    await tester.pumpAndSettle();
    expect(payload, {
      'latitude': '12.30000', 'longitude': '-45.60000', 'place': 'Pinned location',
    });
  });

  testWidgets('Skip during an approved timezone lookup never sends its result',
      (tester) async {
    final response = Completer<String?>();
    final requests = <LatLng>[];
    final payloads = <Map<String, dynamic>>[];
    await open(tester, MirrorOnboardingPage(
      includeWifi: false,
      currentName: 'Office',
      timezoneLookup: (lat, lon) {
        requests.add(LatLng(lat, lon));
        return response.future;
      },
      configPush: (json) async {
        payloads.add(json);
        return 'config ok';
      },
    ));
    await tester.enterText(nameField(), 'Hall');
    await passName(tester);
    await tester.enterText(queryField(), '12, -45');
    await tester.pump();
    await tester.tap(find.text('Find'));
    await tester.pump();
    await tapVisible(tester, find.text('Look up timezone'));
    await confirm(tester, 'Send coordinates');
    await tester.tap(find.text('Skip'));
    response.complete('America/Los_Angeles');
    await tester.pumpAndSettle();
    await tester.tap(primary('Finish setup'));
    await tester.pumpAndSettle();
    expect(requests, [const LatLng(12, -45)]);
    expect(payloads, [{'name': 'Hall'}]);
  });

  testWidgets('cancelling setup while GPS is pending does not share the fix',
      (tester) async {
    final fix = Completer<LatLng>();
    final requests = <LatLng>[];
    final payloads = <Map<String, dynamic>>[];
    await open(tester, MirrorOnboardingPage(
      includeWifi: false,
      deviceLocation: () => fix.future,
      timezoneLookup: (lat, lon) async {
        requests.add(LatLng(lat, lon));
        return 'America/Los_Angeles';
      },
      configPush: (json) async {
        payloads.add(json);
        return 'config ok';
      },
    ));
    await passName(tester);
    await tapVisible(tester, find.text('GPS'));
    await tapVisible(tester, find.text('Use my location'));
    await tester.tap(find.byTooltip('Cancel setup'));
    fix.complete(const LatLng(12, -45));
    await tester.pumpAndSettle();
    expect(find.text('Set up your mirror'), findsNothing);
    expect(requests, isEmpty);
    expect(payloads, isEmpty);
  });

  testWidgets('the prefilled name, kept as-is, pushes no rename',
      (tester) async {
    Map<String, dynamic>? pushedConfig;
    await open(
      tester,
      MirrorOnboardingPage(
        includeWifi: false,
        currentName: 'Dashing Dolphin',
        geocode: (q) async => fail('search must not run here'),
        timezoneLookup: (lat, lon) async => null,
        configPush: (json) async {
          pushedConfig = json;
          return 'config ok';
        },
      ),
    );

    // The field starts at the identity the device advertised. Leaving it
    // untouched must not send a name at all: "unchanged" in the config
    // JSON, not a rename to the same string.
    expect(
      tester.widget<TextField>(nameField()).controller!.text,
      'Dashing Dolphin',
    );
    await passName(tester);
    await tester.enterText(queryField(), '48.8584, 2.2945');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Find'));
    await tester.pump();
    await tester.pump();
    await tester.tap(primary('Use location'));
    await tester.pump();
    await tester.pump();
    await tester.tap(primary('Finish setup'));
    await tester.pumpAndSettle();
    expect(pushedConfig, isNotNull);
    expect(pushedConfig!.containsKey('name'), isFalse);
  });

  testWidgets('a typed rename rides the config push and the callback',
      (tester) async {
    Map<String, dynamic>? pushedConfig;
    String? renamed;
    await open(
      tester,
      MirrorOnboardingPage(
        includeWifi: false,
        currentName: 'Dashing Dolphin',
        nameApplied: (n) => renamed = n,
        geocode: (q) async => fail('search must not run here'),
        timezoneLookup: (lat, lon) async => null,
        configPush: (json) async {
          pushedConfig = json;
          return 'config ok';
        },
      ),
    );

    await tester.enterText(nameField(), 'Hallway');
    await tester.pump();
    await passName(tester);
    await tester.enterText(queryField(), '48.8584, 2.2945');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Find'));
    await tester.pump();
    await tester.pump();
    await tester.tap(primary('Use location'));
    await tester.pump();
    await tester.pump();
    await tester.tap(primary('Finish setup'));
    await tester.pumpAndSettle();
    expect(pushedConfig!['name'], 'Hallway');
    expect(renamed, 'Hallway');
  });

  testWidgets('a name with non-printable characters stops at the step',
      (tester) async {
    await open(
      tester,
      MirrorOnboardingPage(
        includeWifi: false,
        geocode: (q) async => fail('search must not run here'),
        timezoneLookup: (lat, lon) async => fail('no location chosen'),
        configPush: (json) async => 'never',
      ),
    );

    await tester.enterText(nameField(), 'Küche');
    await tester.pump();
    await tester.tap(primary('Continue'));
    await tester.pump();
    expect(find.text('Name can only contain printable characters'), findsOne);
    // Still on the name step: the wizard did not page.
    expect(nameField(), findsOne);
  });

  testWidgets('a rejected join keeps Wi-Fi selection and retry available',
      (tester) async {
    final pushed = <WifiConfig>[];
    final results = <BleWifiResult>[
      const BleWifiResult(connected: false, detail: 'wrong password'),
      const BleWifiResult(connected: true, detail: '192.168.1.9'),
    ];
    await open(
      tester,
      MirrorOnboardingPage(
        includeWifi: true,
        wifiScan: () async => const <BleWifiNetwork>[
          BleWifiNetwork(
              ssid: 'CafeNet', rssi: -50, security: WifiSecurity.secured),
          BleWifiNetwork(
              ssid: 'Home WiFi', rssi: -40, security: WifiSecurity.secured),
        ],
        wifiPush: (w) async {
          pushed.add(w);
          return 'wifi ok';
        },
        wifiAwait: () async => results.removeAt(0),
        geocode: (q) async => fail('the walkthrough stops on WiFi'),
        timezoneLookup: (lat, lon) async => fail('no location yet'),
        configPush: (json) async => 'unused',
      ),
    );
    await passName(tester);

    await pickNetwork(tester, 'CafeNet');
    await tester.tap(primary('Connect'));
    await tester.pump();
    await tester.pump();

    expect(
      find.textContaining('Check the password and try again.'),
      findsOne,
    );
    // Retry the same draft or pick another network directly.
    expect(find.widgetWithText(ListTile, 'Home WiFi'), findsOne);
    expect(tester.widget<FilledButton>(primary('Connect')).onPressed, isNotNull);

    await pickNetwork(tester, 'Home WiFi');
    await tester.tap(primary('Connect'));
    await tester.pump();
    await tester.pump();
    expect(pushed.map((w) => w.ssid).toList(), <String>['CafeNet', 'Home WiFi']);
    // The second join was confirmed, so the walkthrough moved on by itself.
    expect(queryField(), findsOne);
  });

  testWidgets('manual Wi-Fi entry survives a search retry after a failure',
      (tester) async {
    final retry = Completer<List<BleWifiNetwork>>();
    var scans = 0;
    WifiConfig? pushed;
    await open(
      tester,
      MirrorOnboardingPage(
        wifiScan: () async {
          if (scans++ == 0) throw Exception('scan unavailable');
          return retry.future;
        },
        wifiPush: (draft) async {
          pushed = draft;
          return 'wifi ok';
        },
        wifiAwait: () async =>
            const BleWifiResult(connected: true, detail: '192.168.1.9'),
        configPush: (_) async => 'unused',
      ),
    );
    await passName(tester);
    expect(find.textContaining('Couldn’t look for Wi-Fi networks'), findsOne);

    await tapVisible(tester, find.text('Enter network name'));
    final network = find.widgetWithText(TextField, 'Network name');
    final password = find.widgetWithText(TextField, 'Password');
    await tester.enterText(network, 'Hidden network');
    await tester.enterText(password, 'a secret with spaces ');
    expect(tester.widget<TextField>(password).obscureText, isTrue);
    await tapVisible(tester, find.byTooltip('Show password'));
    expect(tester.widget<TextField>(password).obscureText, isFalse);
    await tapVisible(tester, find.byTooltip('Hide password'));
    expect(tester.widget<TextField>(password).obscureText, isTrue);

    await tapVisible(tester, find.text('Search again'));
    expect(tester.widget<FilledButton>(primary('Connect')).onPressed, isNull);
    expect(
      tester.widget<TextButton>(find.widgetWithText(TextButton, 'Search again'))
          .onPressed,
      isNull,
    );
    retry.complete(const [
      BleWifiNetwork(ssid: 'Guest', rssi: -50, security: WifiSecurity.open),
    ]);
    await tester.pumpAndSettle();

    expect(find.widgetWithText(ListTile, 'Guest'), findsOne);
    await tester.tap(primary('Connect'));
    await tester.pumpAndSettle();
    expect(pushed?.ssid, 'Hidden network');
    expect(pushed?.pass, 'a secret with spaces ');
    expect(queryField(), findsOne);
  });

  testWidgets('an unanswered push asks the device, then gives up honestly',
      (tester) async {
    await open(
      tester,
      MirrorOnboardingPage(
        includeWifi: true,
        wifiScan: () async => const <BleWifiNetwork>[
          BleWifiNetwork(
              ssid: 'CafeNet', rssi: -50, security: WifiSecurity.secured),
        ],
        wifiPush: (w) async => 'wifi ok',
        wifiAwait: () async => null,
        geocode: (q) async => fail('the walkthrough stops on WiFi'),
        timezoneLookup: (lat, lon) async => fail('no location yet'),
        configPush: (json) async => 'unused',
      ),
    );
    await passName(tester);

    await pickNetwork(tester, 'CafeNet');
    await tester.tap(primary('Connect'));
    await tester.pump();
    await tester.pump();

    // A push that gets no outcome is not a success: the old flow walked on
    // and left a mirror that never joined.
    expect(
      find.textContaining('The mirror didn’t confirm that it joined CafeNet.'),
      findsOne,
    );
    expect(
      tester.widget<FilledButton>(primary('Connect')).onPressed,
      isNotNull,
    );
  });

  testWidgets('a device on a different network is not a confirmed join',
      (tester) async {
    await open(
      tester,
      MirrorOnboardingPage(
        includeWifi: true,
        wifiScan: () async => const <BleWifiNetwork>[
          BleWifiNetwork(
              ssid: 'CafeNet', rssi: -50, security: WifiSecurity.secured),
        ],
        wifiPush: (w) async => 'wifi ok',
        wifiAwait: () async => null,
        wifiStatus: () async => const BleWifiStatus(
            saved: true,
            ssid: 'OldNet',
            ip: '192.168.1.4',
            connected: true),
        geocode: (q) async => fail('the walkthrough stops on WiFi'),
        timezoneLookup: (lat, lon) async => fail('no location yet'),
        configPush: (json) async => 'unused',
      ),
    );
    await passName(tester);

    await pickNetwork(tester, 'CafeNet');
    await tester.tap(primary('Connect'));
    await tester.pump();
    await tester.pump();

    expect(
      find.textContaining('The mirror didn’t confirm that it joined CafeNet.'),
      findsOne,
    );
  });

  testWidgets('an unanswered push the device confirms is a success',
      (tester) async {
    await open(
      tester,
      MirrorOnboardingPage(
        includeWifi: true,
        wifiScan: () async => const <BleWifiNetwork>[
          BleWifiNetwork(
              ssid: 'CafeNet', rssi: -50, security: WifiSecurity.secured),
        ],
        wifiPush: (w) async => 'wifi ok',
        wifiAwait: () async => null,
        wifiStatus: () async => const BleWifiStatus(
            saved: true,
            ssid: 'CafeNet',
            ip: '192.168.1.9',
            connected: true),
        geocode: (q) async => fail('the walkthrough stops after WiFi'),
        timezoneLookup: (lat, lon) async => fail('no location yet'),
        configPush: (json) async => 'unused',
      ),
    );
    await passName(tester);

    await pickNetwork(tester, 'CafeNet');
    await tester.tap(primary('Connect'));
    await tester.pump();
    await tester.pump();

    // The device says it is on the network that was asked for: that is the
    // confirmation the async outcome never delivered.
    expect(queryField(), findsOne);
  });
}

/// Parse a fixture through the same model the service uses, so the test
/// cannot drift from the field names the API actually ships.
List<GeocodeResult> _parse(String json) {
  final decoded = jsonDecode(json) as Map<String, dynamic>;
  final results = decoded['results'];
  if (results is! List) return const <GeocodeResult>[];
  return results
      .whereType<Map<String, dynamic>>()
      .map(GeocodeResult.fromJson)
      .whereType<GeocodeResult>()
      .toList();
}

class _PhonePosition extends GeolocatorPlatform {
  LocationAccuracy? accuracy;

  @override
  Future<bool> isLocationServiceEnabled() async => true;

  @override
  Future<LocationPermission> checkPermission() async =>
      LocationPermission.whileInUse;

  @override
  Future<Position> getCurrentPosition({
    LocationSettings? locationSettings,
  }) async {
    accuracy = locationSettings?.accuracy;
    return Position(
      latitude: 48.8584123,
      longitude: 2.2945123,
      timestamp: DateTime.utc(2025),
      accuracy: 3,
      altitude: 0,
      altitudeAccuracy: 0,
      heading: 0,
      headingAccuracy: 0,
      speed: 0,
      speedAccuracy: 0,
    );
  }
}
