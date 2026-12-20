import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_abi.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_envelope.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_native.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_native_ffi.dart';

final String? _packagedLibrary = Platform.environment['RTSP_HUB_TEST_LIBRARY'];
final String _library =
    _packagedLibrary ??
    '${Directory.current.path}/rust/target/release/librtsp_ffi.so';

Object _skipReason() {
  if (!Platform.isLinux && !Platform.isWindows) {
    return 'native ABI test only runs on Linux and Windows hosts';
  }
  if (_packagedLibrary != null) return false;
  if (Platform.isWindows) {
    return 'set RTSP_HUB_TEST_LIBRARY to the absolute path of the packaged DLL';
  }
  if (!File(_library).existsSync()) {
    return 'rust/target/release/librtsp_ffi.so is missing; run '
        'cargo build --release --locked -p rtsp-ffi first';
  }
  return false;
}

Uint8List _config() => EngineConfig(epoch: EngineId.of(1)).encode();

Uint8List _batch(int seq, List<EngineEvent> events) => EngineBatch(
  epoch: EngineId.of(1),
  seq: EngineId.of(seq),
  nowMs: seq * 100,
  events: events,
).encode();

Uint8List _largestLayout(int seq) => _batch(seq, [
  ReplaceLayoutEvent(
    pageRevision: EngineId.of(1),
    slots: [
      for (var index = 0; index < EngineLimits.maxSlots; index++)
        EngineSlot(
          source: EngineId.of(index + 1),
          visible: true,
          hasSubStream: index.isEven,
          revision: EngineId.of(1),
        ),
    ],
  ),
  const LifecycleEvent(active: true),
]);

FfiEngineNative _load() => FfiEngineNative.load(
  EngineLibraryLoader(
    platform: currentEngineHostPlatform(),
    candidates: [_library],
  ),
);

int _create(FfiEngineNative native) {
  final created = native.create(_config());
  expect(created.status, EngineStatus.ok.code);
  expect(created.handle, isNot(0));
  return created.handle;
}

PublishStateEffect _state(EngineStepOutput output) =>
    output.effects.whereType<PublishStateEffect>().single;

void main() {
  final skip = _skipReason();

  test('loads the release library with ABI version one', () {
    expect(_load().abiVersion(), engineAbiVersion);
  }, skip: skip);

  test('encoded config, batches and decoded state round-trip natively', () {
    final native = _load();
    final handle = _create(native);
    final probe = native.step(handle, _largestLayout(1), 64);
    expect(probe.status, EngineStatus.capacity.code);
    expect(probe.written, greaterThan(EngineLimits.initialOutputCapacity));
    expect(probe.written, lessThanOrEqualTo(EngineLimits.maxBatchBytes));

    final full = native.step(handle, _largestLayout(1), probe.written);
    expect(full.status, EngineStatus.ok.code);
    expect(full.written, probe.written);
    final output = EngineStepOutput.decode(full.output!);
    expect(output.seq.decimal, '1');
    expect(output.effects.whereType<OpenEffect>(), isNotEmpty);
    final state = _state(output);
    expect(state.sessions, hasLength(EngineLimits.maxSessions));
    expect(state.recovery, isFalse);

    final repeat = native.step(handle, _largestLayout(1), probe.written);
    expect(repeat.status, EngineStatus.ok.code);
    expect(repeat.output, full.output);

    final stale = native.step(handle, _batch(1, [const TickEvent()]), 1024);
    expect(stale.status, EngineStatus.format.code);
    expect(stale.written, 0);

    final garbage = native.step(handle, Uint8List.fromList([0x7b]), 1024);
    expect(garbage.status, EngineStatus.format.code);

    expect(native.destroy(handle), EngineStatus.ok.code);
    expect(native.destroy(handle), EngineStatus.invalidId.code);
    expect(
      native.step(handle, _batch(2, [const TickEvent()]), 1024).status,
      EngineStatus.invalidId.code,
    );
  }, skip: skip);

  test('worker core drives the real library with its capacity retry', () {
    final core = EngineWorkerCore(_load);
    expect(core.start(_config()), isA<EngineWorkerReady>());
    final reply = core.step(_largestLayout(1));
    expect(reply, isA<EngineWorkerOutput>());
    final output = (reply as EngineWorkerOutput).output;
    expect(output.seq.decimal, '1');
    expect(_state(output).sessions, hasLength(EngineLimits.maxSessions));
    final tick = core.step(_batch(2, [const TickEvent()]));
    expect(tick, isA<EngineWorkerOutput>());
    expect((tick as EngineWorkerOutput).output.seq.decimal, '2');
    core.stop();
    expect(core.live, isFalse);
  }, skip: skip);

  test('replays the shared vectors through the real ABI', () {
    final native = _load();
    Map<String, Object?> read(String name) => jsonDecode(
      File('test/fixtures/engine/abi/$name.json').readAsStringSync(),
    ) as Map<String, Object?>;
    Uint8List payload(Map<String, Object?> entry) =>
        entry.containsKey('payload')
        ? Uint8List.fromList(utf8.encode(entry['payload']! as String))
        : base64Decode(entry['payload_base64']! as String);

    final config = read('config');
    for (final vector in config['valid']! as List<Object?>) {
      final entry = vector! as Map<String, Object?>;
      final bytes = Uint8List.fromList(
        utf8.encode(jsonEncode(entry['document'])),
      );
      final created = native.create(bytes);
      expect(created.status, EngineStatus.ok.code, reason: '${entry['name']}');
      expect(native.destroy(created.handle), EngineStatus.ok.code);
    }
    for (final vector in config['invalid']! as List<Object?>) {
      final entry = vector! as Map<String, Object?>;
      final created = native.create(payload(entry));
      expect(
        EngineStatus.fromCode(created.status).name,
        entry['status'],
        reason: '${entry['name']}',
      );
      expect(created.handle, 0);
    }

    final input = read('input');
    for (final vector in input['valid']! as List<Object?>) {
      final entry = vector! as Map<String, Object?>;
      final body = entry['document']! as Map<String, Object?>;
      final created = native.create(
        EngineConfig(epoch: EngineId.tryParse(body['epoch']! as String)!)
            .encode(),
      );
      expect(created.status, EngineStatus.ok.code);
      final bytes = Uint8List.fromList(utf8.encode(jsonEncode(body)));
      var result = native.step(
        created.handle,
        bytes,
        EngineLimits.initialOutputCapacity,
      );
      if (result.status == EngineStatus.capacity.code) {
        result = native.step(created.handle, bytes, result.written);
      }
      expect(result.status, EngineStatus.ok.code, reason: '${entry['name']}');
      final output = EngineStepOutput.decode(result.output!);
      expect(output.seq.decimal, body['seq'], reason: '${entry['name']}');
      expect(native.destroy(created.handle), EngineStatus.ok.code);
    }
    for (final vector in input['invalid']! as List<Object?>) {
      final entry = vector! as Map<String, Object?>;
      final handle = _create(native);
      final result = native.step(handle, payload(entry), 1024);
      expect(
        EngineStatus.fromCode(result.status).name,
        entry['status'],
        reason: '${entry['name']}',
      );
      expect(native.destroy(handle), EngineStatus.ok.code);
    }
  }, skip: skip);
}
