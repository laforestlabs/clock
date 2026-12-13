import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mirror_designer/src/services/mirror_ble.dart';
import 'package:mirror_designer/src/services/mirror_owner.dart';

import 'support/panel_check.dart';

const _id = '000000000001';
String _hex(int n) => n.toRadixString(16).padLeft(64, '0');
MirrorOwner _record({String id = _id, int token = 27, int pin = 2}) =>
    MirrorOwner(id: id, pin: _hex(pin), token: _hex(token));
bool _active() => true;
Future<VerifiedOwner> _verify(MirrorOwner candidate, {String? expected = _id,
    bool fresh = false, OwnerCheckPrompt? prompt, bool Function() live = _active}) =>
    OwnerStore.verify(candidate: candidate, expectedId: expected,
        freshBond: fresh, prompt: prompt, isCurrent: live);

class _Char extends Fake implements BluetoothCharacteristic {
  _Char(String id, this.properties) : uuid = Guid(id);
  @override
  final Guid uuid;
  @override
  final CharacteristicProperties properties;
}

class _Service extends Fake implements BluetoothService {
  _Service(String id, this.characteristics, {this.isPrimary = true}) : uuid = Guid(id);
  @override
  final Guid uuid;
  @override
  final bool isPrimary;
  @override
  final List<BluetoothCharacteristic> characteristics;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final unavailable = throwsA(isA<OwnerAccessException>());
  final owner = _record();
  final proof = fixturePanelCheck(owner);
  const channel = MethodChannel('com.example.mirror_designer/owners');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Map<String, Uint8List> records;
  late int saves;
  void Function()? onCommit;
  setUp(() {
    records = {};
    saves = 0;
    onCommit = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map<Object?, Object?>;
      final id = args['id'] as String;
      switch (call.method) {
        case 'read': return records[id];
        case 'forget': records.remove(id); return null;
        case 'compareAndSet':
          if (!listEquals(records[id], args['previous'] as Uint8List?)) return false;
          final next = args['next'] as Uint8List?;
          if (next == null) {
            records.remove(id);
          } else {
            records[id] = Uint8List.fromList(next);
          }
          onCommit?.call();
          saves++;
          return true;
        default: throw MissingPluginException();
      }
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('CHECK includes the entire credential tuple, unsigned and zero padded', () {
    // This fixture's first digest word has its high bit set, and the decimal
    // remainder needs a leading zero. Never print the check on failure.
    expect(proof.startsWith('0'), isTrue);
    expect(owner.verifiesCheck(proof), isTrue);
    expect(owner.verifiesCheck(proof.substring(1)), isFalse);
    expect(owner.verifiesCheck(' $proof'), isFalse);
    expect(_record(id: '000000000002').verifiesCheck(proof), isFalse);
    expect(_record(pin: 3).verifiesCheck(proof), isFalse);
    expect(_record(token: 28).verifiesCheck(proof), isFalse);
  });

  test('malformed and noncanonical credentials are rejected without echoing input', () {
    final valid = {'id': owner.id, 'pin': owner.pin, 'token': owner.token};
    final bad = <List<int>>[
      utf8.encode('{"token":"${owner.token}",'), [0xff],
      utf8.encode('{"id":"${owner.id}",${jsonEncode(valid).substring(1)}'),
      for (final change in [
        {'id': '00000000000A'}, {'id': 'bad/path'}, {'pin': owner.pin.substring(1)},
        {'token': 'g' * 64}, {'token': '${'a' * 63}\n'}, {'other': 'data'},
      ]) utf8.encode(jsonEncode({...valid, ...change})),
    ];
    for (final bytes in bad) {
      expect(() => MirrorOwner.fromCharacteristic(bytes), throwsA(isA<OwnerAccessException>()
          .having((e) => e.toString().contains(owner.token), 'echoes payload', isFalse)));
    }
    expect(MirrorOwner.fromCharacteristic(utf8.encode(jsonEncode(valid))).verifiesCheck(proof), isTrue);
  });

  test('no first trust on reconnect, cancellation, incorrect check or wrong selected ID', () async {
    await expectLater(OwnerStore.requireRemembered(null), unavailable);
    await expectLater(OwnerStore.requireRemembered(_id), unavailable);
    await expectLater(_verify(owner), unavailable);
    await expectLater(_verify(owner, prompt: ({required bool replacing}) async => null), unavailable);
    await expectLater(_verify(owner, prompt: ({required bool replacing}) async => 'wrong'), unavailable);
    await expectLater(_verify(owner, expected: '000000000002',
        prompt: ({required bool replacing}) async => fail('must not offer replacement for a different ID')), unavailable);
    expect(await OwnerStore.read(_id), isNull);
    expect(saves, 0);
  });

  test('exact trusted reconnect is silent; changed credentials require explicit new proof', () async {
    await _verify(owner, expected: null, fresh: true, prompt: ({required bool replacing}) async {
      expect(replacing, isFalse);
      return proof;
    });
    await _verify(owner, prompt: ({required bool replacing}) async => fail('unchanged owner prompted'));
    final rotated = _record(token: 28);
    for (final other in [_record(pin: 3), rotated]) {
      await expectLater(_verify(other), unavailable);
      await expectLater(_verify(other, prompt: ({required bool replacing}) async {
        expect(replacing, isTrue);
        return proof; // old panel code
      }), unavailable);
    }
    expect((await OwnerStore.read(_id))!.verifiesCheck(proof), isTrue);
    expect(saves, 1);
    await _verify(rotated, prompt: ({required bool replacing}) async {
      expect(replacing, isTrue);
      return fixturePanelCheck(rotated);
    });
    expect((await OwnerStore.read(_id))!.verifiesCheck(proof), isFalse);
    expect(saves, 2);
  });

  test('an existing credential cannot silently bless a fresh bond or unknown record', () async {
    await _verify(owner, prompt: ({required bool replacing}) async => proof);
    await expectLater(_verify(owner, fresh: true), unavailable);
    await expectLater(_verify(owner, expected: null), unavailable);
    for (final fresh in [false, true]) {
      await expectLater(_verify(owner, expected: fresh ? _id : null, fresh: fresh,
          prompt: ({required bool replacing}) async => null), unavailable);
    }
    expect(saves, 1);
  });

  test('Forget and a dropped link invalidate a pending physical confirmation', () async {
    for (final forget in [false, true]) {
      final asked = Completer<void>();
      final entry = Completer<String?>();
      var live = true;
      final result = _verify(owner, live: () => live, prompt: ({required bool replacing}) {
        asked.complete();
        return entry.future;
      });
      await asked.future;
      if (forget) {
        await OwnerStore.forget(_id);
      } else {
        live = false;
      }
      entry.complete(proof);
      await expectLater(result, unavailable);
      expect(await OwnerStore.read(_id), isNull);
    }
    expect(saves, 0);
  });

  test('a native write that lands after abandonment cannot resurrect trust', () async {
    var live = true;
    onCommit = () => live = false;
    await expectLater(_verify(owner, live: () => live,
        prompt: ({required bool replacing}) async => proof), unavailable);
    expect(await OwnerStore.read(_id), isNull);
  });

  test('Forget invalidates an issued link grant immediately', () async {
    final grant = await _verify(owner, prompt: ({required bool replacing}) async => proof);
    expect(grant.isCurrent, isTrue);
    final forgetting = OwnerStore.forget(_id);
    expect(grant.isCurrent, isFalse);
    await forgetting;
  });

  test('unreadable vault record is not treated as permission to overwrite', () async {
    records[_id] = Uint8List.fromList([0xff]);
    await expectLater(_verify(owner, prompt: ({required bool replacing}) async => fail('vault error prompted')), unavailable);
    expect(saves, 0);
  });

  test('preflight requires a unique primary mirror service with a read-only owner value', () {
    final regular = [
      _Char(BleSession.cmdUuid, const CharacteristicProperties(write: true)),
      _Char(BleSession.dataUuid, const CharacteristicProperties(write: true, writeWithoutResponse: true)),
      _Char(BleSession.statusUuid, const CharacteristicProperties(read: true, notify: true)),
    ];
    final ownerChar = _Char(BleSession.ownerUuid, const CharacteristicProperties(read: true));
    final legacy = _Service(BleSession.serviceUuid, regular);
    final valid = _Service(BleSession.serviceUuid, [...regular, ownerChar]);
    for (final services in [
      [legacy],
      [legacy, _Service('180f', [ownerChar])],
      [_Service(BleSession.serviceUuid, [...regular, ownerChar], isPrimary: false)],
      [valid, legacy],
      [_Service(BleSession.serviceUuid, [...regular, ownerChar, ownerChar])],
      [_Service(BleSession.serviceUuid, [...regular, _Char(BleSession.ownerUuid,
          const CharacteristicProperties(read: true, write: true))])],
    ]) {
      expect(() => BleSession.preflight(services), unavailable);
    }
    expect(BleSession.preflight([valid]).owner, same(ownerChar));
  });
}
