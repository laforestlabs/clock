import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show CachingAssetBundle;
import 'package:flutter_test/flutter_test.dart';
import 'package:mirror_designer/src/ui/third_party_notices.dart';

const _phoneTerms = 'Copyright the phone library authors.\nRetain this notice.';
const _fontTerms = 'Crédit : René.\nRedistributions must preserve this notice.';
final _pem = '-----BEGIN CERTIFICATE-----\n'
    '${List.filled(64, 'A' * 64).join('\n')}\n-----END CERTIFICATE-----\n';

class _Bundle extends CachingAssetBundle {
  final files = <String, Uint8List>{};

  @override
  Future<ByteData> load(String key) async {
    final bytes = files[key];
    if (bytes == null) throw FlutterError('Missing fixture: $key');
    return ByteData.sublistView(bytes);
  }

  Map<String, String> document(String target, String title, String file, Uint8List bytes) {
    files['assets/notices/$target/$file'] = bytes;
    return {'title': title, 'file': file, 'sha256': sha256.convert(bytes).toString()};
  }

  void index(String target, String version, List<Map<String, Object>> entries) {
    files['assets/notices/$target/index.json'] = utf8.encode(jsonEncode({
      'schema': 1, 'target': target, 'version': version, 'entries': entries,
    }));
  }
}

_Bundle _fixture() {
  final bundle = _Bundle();
  bundle.index('android', '1.2.3', [
    {
      'id': 'phone-library', 'title': 'Phone library', 'version': '2.1',
      'scope': 'android', 'summary': 'The Android app uses this library.',
      'documents': [bundle.document('android', 'Library notice', 'terms.txt', utf8.encode(_phoneTerms))],
    },
  ]);
  bundle.index('firmware', '0.4.26', [
    {
      'id': 'typeface', 'title': 'Panel typeface', 'version': '1.10',
      'scope': 'shared', 'summary': 'Glyphs were rasterized for the mirror and the app preview.',
      // Same basename as an Android document; the shared notice belongs to
      // the firmware index. This upstream credit isn't UTF-8.
      'documents': [bundle.document('firmware', 'Font notice', 'terms.txt', latin1.encode(_fontTerms))],
    },
    {
      'id': 'certificate-roots', 'title': 'Certificate roots', 'version': '',
      'scope': 'firmware', 'summary': 'Root certificates included in this firmware release.',
      'documents': [bundle.document('firmware', 'Certificate source', 'roots.pem', utf8.encode(_pem))],
    },
  ]);
  return bundle;
}

Future<void> _open(WidgetTester tester, _Bundle bundle) async {
  await tester.binding.setSurfaceSize(const Size(360, 600));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(MaterialApp(
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(1.6)),
      child: child!,
    ),
    home: DefaultAssetBundle(bundle: bundle, child: const ThirdPartyNotices()),
  ));
  await tester.pumpAndSettle();
}

Future<void> _choose(WidgetTester tester, String label) async {
  final destination = find.text(label);
  await tester.ensureVisible(destination);
  await tester.tap(destination);
  await tester.pumpAndSettle();
}

Future<void> _back(WidgetTester tester) async {
  await tester.pageBack();
  await tester.pumpAndSettle();
}

void main() {
  group('offline notices', () {
    testWidgets('show both releases and let the reader browse shared terms and firmware source',
        (tester) async {
      await _open(tester, _fixture());
      expect(find.text('Android app'), findsOneWidget);
      expect(find.textContaining('1.2.3'), findsOneWidget);
      expect(find.textContaining('0.4.26'), findsOneWidget);

      await _choose(tester, 'Shared by app and mirror');
      await _choose(tester, 'Panel typeface');
      expect(find.textContaining('1.10'), findsOneWidget);
      expect(find.textContaining('rasterized'), findsOneWidget);
      await _choose(tester, 'Font notice');
      expect(find.text(_fontTerms), findsOneWidget);
      await _back(tester);
      expect(find.text('Font notice'), findsOneWidget);
      await _back(tester);

      await _choose(tester, 'Mirror firmware');
      await _choose(tester, 'Certificate roots');
      await _choose(tester, 'Certificate source');
      expect(find.textContaining('-----BEGIN CERTIFICATE-----'), findsOneWidget);
      final end = find.textContaining('-----END CERTIFICATE-----');
      await tester.scrollUntilVisible(end, 480);
      expect(end.hitTestable(), findsOneWidget);
      await _back(tester);
      expect(find.text('Certificate roots'), findsOneWidget);
    });

    testWidgets('a damaged catalogue does not hide another product’s local licence', (tester) async {
      final bundle = _fixture();
      bundle.files['assets/notices/firmware/index.json'] = utf8.encode('{incomplete');
      await _open(tester, bundle);
      expect(find.textContaining(RegExp('firmware.*could not be read')), findsOneWidget);
      await _choose(tester, 'Android app');
      await _choose(tester, 'Phone library');
      await _choose(tester, 'Library notice');
      expect(find.text(_phoneTerms), findsOneWidget);
    });

    testWidgets('missing and mismatched documents report failure without stranding the reader',
        (tester) async {
      final bundle = _fixture();
      bundle.files.remove('assets/notices/firmware/terms.txt');
      bundle.files['assets/notices/firmware/roots.pem'] = utf8.encode('Not the listed source');
      await _open(tester, bundle);
      await _choose(tester, 'Shared by app and mirror');
      await _choose(tester, 'Panel typeface');
      await _choose(tester, 'Font notice');
      expect(find.textContaining(RegExp('Font notice.*could not be read')), findsOneWidget);
      await _back(tester);
      await _back(tester);
      await _choose(tester, 'Mirror firmware');
      await _choose(tester, 'Certificate roots');
      await _choose(tester, 'Certificate source');
      expect(find.textContaining(RegExp('Certificate source.*could not be read')), findsOneWidget);
      expect(find.text('Not the listed source'), findsNothing);
    });
  });
}
