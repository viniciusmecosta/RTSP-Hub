import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_abi.dart';
import 'package:rtsp_hub/features/monitor/application/engine/bridge/engine_envelope.dart';

Map<String, Object?> _fixture(String name) =>
    jsonDecode(File('test/fixtures/engine/abi/$name.json').readAsStringSync())
        as Map<String, Object?>;

List<Map<String, Object?>> _cases(Map<String, Object?> fixture, String key) =>
    (fixture[key]! as List<Object?>).cast<Map<String, Object?>>();

Uint8List _payload(Map<String, Object?> vector) {
  if (vector['payload_base64'] case final String encoded) {
    return base64.decode(encoded);
  }
  return utf8.encode(vector['payload']! as String);
}

String _wire(EngineStatus status) => switch (status) {
  EngineStatus.invalidId => 'invalid_id',
  _ => status.name,
};

void _expectVectors(
  String name,
  Map<String, Object?> Function(Uint8List bytes) roundTrip,
) {
  final fixture = _fixture(name);
  for (final vector in _cases(fixture, 'valid')) {
    test('$name valid ${vector['name']}', () {
      final document = vector['document']! as Map<String, Object?>;
      final bytes = utf8.encode(jsonEncode(document));
      expect(roundTrip(bytes), equals(document));
    });
  }
  for (final vector in _cases(fixture, 'invalid')) {
    test('$name invalid ${vector['name']}', () {
      expect(
        () => roundTrip(_payload(vector)),
        throwsA(
          isA<EngineFormatException>().having(
            (error) => _wire(error.status),
            'status',
            vector['status'],
          ),
        ),
      );
    });
  }
}

void main() {
  _expectVectors('config', (bytes) => EngineConfig.decode(bytes).toJson());
  _expectVectors('input', (bytes) => EngineBatch.decode(bytes).toJson());
  _expectVectors('output', (bytes) => EngineStepOutput.decode(bytes).toJson());

  test(
    'status codes map to the shared table and unknown codes to unavailable',
    () {
      final fixture = _fixture('status');
      expect(fixture['abi_version'], engineAbiVersion);
      for (final entry in _cases(fixture, 'codes')) {
        expect(
          _wire(EngineStatus.fromCode(entry['code']! as int)),
          entry['status'],
        );
      }
      final unexpected = fixture['unexpected']! as Map<String, Object?>;
      for (final code in (unexpected['codes']! as List<Object?>).cast<int>()) {
        expect(_wire(EngineStatus.fromCode(code)), unexpected['status']);
      }
    },
  );

  test('fixture limits match the Dart limits', () {
    final input = _fixture('input')['limits']! as Map<String, Object?>;
    final output = _fixture('output')['limits']! as Map<String, Object?>;
    expect(input['max_events'], EngineLimits.maxEventsPerBatch);
    expect(input['max_bytes'], EngineLimits.maxBatchBytes);
    expect(input['max_slots'], EngineLimits.maxSlots);
    expect(input['max_dimension'], EngineLimits.maxDimension);
    expect(input['max_safe_integer'], EngineLimits.maxSafeInteger);
    expect(output['max_effects'], EngineLimits.maxEffects);
    expect(output['max_sessions'], EngineLimits.maxSessions);
    expect(output['max_bytes'], EngineLimits.maxBatchBytes);
  });

  test('encoding refuses empty, oversized and over-long batches', () {
    EngineBatch batch(List<EngineEvent> events) => EngineBatch(
      epoch: EngineId.of(1),
      seq: EngineId.of(1),
      nowMs: 0,
      events: events,
    );
    final largeLayout = ReplaceLayoutEvent(
      pageRevision: EngineId.of(1),
      slots: [
        for (var index = 0; index < EngineLimits.maxSlots; index++)
          EngineSlot(
            source: EngineId.of(index + 1),
            visible: true,
            hasSubStream: true,
            revision: EngineId.of(1),
          ),
      ],
    );
    expect(
      batch([largeLayout]).encode().length,
      lessThan(EngineLimits.maxBatchBytes),
    );
    expect(
      () => batch(const []).encode(),
      throwsA(isA<EngineFormatException>()),
    );
    expect(
      () => batch(List.filled(65, const TickEvent())).encode(),
      throwsA(isA<EngineFormatException>()),
    );
    expect(
      () => batch(List.filled(64, largeLayout)).encode(),
      throwsA(
        isA<EngineFormatException>().having(
          (error) => error.status,
          'status',
          EngineStatus.limit,
        ),
      ),
    );
  });

  test('ids are canonical unsigned 64-bit decimals', () {
    expect(EngineId.tryParse('18446744073709551615'), isNotNull);
    expect(EngineId.tryParse('18446744073709551616'), isNull);
    expect(EngineId.tryParse('007'), isNull);
    expect(EngineId.tryParse('-1'), isNull);
    expect(EngineId.tryParse(''), isNull);
    expect(EngineId.of(42), EngineId.tryParse('42'));
  });
}
