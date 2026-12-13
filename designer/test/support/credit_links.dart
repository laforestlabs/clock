import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Record exactly what would be handed to Android, without opening a browser.
List<String> captureCreditLinks(WidgetTester tester, {bool canOpen = true}) {
  const channel = MethodChannel('com.example.mirror_designer/links');
  final messenger = tester.binding.defaultBinaryMessenger;
  final urls = <String>[];
  messenger.setMockMethodCallHandler(channel, (call) async {
    if (call.method != 'openHttps') throw MissingPluginException();
    urls.add(call.arguments as String);
    return canOpen;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  return urls;
}
