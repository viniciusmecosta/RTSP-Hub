import 'dart:collection';

import 'engine_abi.dart';
import 'engine_envelope.dart';

enum EngineAdmission { accepted, coalesced, dropped, rejected, invalid }

final class EngineEventQueue {
  EngineEventQueue({
    this.pendingCapacity = EngineLimits.pendingEvents,
    this.controlReserve = EngineLimits.controlReserve,
  });

  final int pendingCapacity;
  final int controlReserve;
  final LinkedHashMap<Object, EngineEvent> _entries = LinkedHashMap();
  int _nextAnonymousKey = 0;
  int _control = 0;
  bool _frozen = false;

  int get length => _entries.length;
  bool get isEmpty => _entries.isEmpty;
  bool get frozen => _frozen;
  int get _pending => _entries.length - _control;

  EngineAdmission add(EngineEvent event) {
    if (_frozen) return EngineAdmission.rejected;
    if (!event.isValid) return EngineAdmission.invalid;
    if (event is LifecycleEvent && !event.active) _cancelDroppable();
    final key = event.coalesceKey;
    final previous = key == null ? null : _entries[key];
    if (key != null && previous != null) {
      if (previous is ReplaceLayoutEvent && event is ReplaceLayoutEvent) {
        _replaceLayout(previous, event);
        return EngineAdmission.coalesced;
      }
      _remove(key);
      _insert(key, event);
      return EngineAdmission.coalesced;
    }
    if (_fits(event) || (!event.isDroppable && _evictDroppable())) {
      _insert(key ?? _AnonymousKey(_nextAnonymousKey++), event);
      return EngineAdmission.accepted;
    }
    if (event.isDroppable) return EngineAdmission.dropped;
    _frozen = true;
    return EngineAdmission.rejected;
  }

  List<EngineEvent> peek(int count) =>
      _entries.values.take(count).toList(growable: false);

  void removeFirst(int count) {
    final keys = _entries.keys.take(count).toList(growable: false);
    keys.forEach(_remove);
  }

  List<EngineEvent> drain() {
    final events = _entries.values.toList(growable: false);
    _entries.clear();
    _control = 0;
    return events;
  }

  void freeze() => _frozen = true;

  void _replaceLayout(ReplaceLayoutEvent previous, ReplaceLayoutEvent next) {
    if (next.pageRevision.compareTo(previous.pageRevision) < 0) return;
    final keys = _entries.keys.toList(growable: false);
    final later = [
      for (final key in keys.skip(keys.indexOf(ReplaceLayoutEvent) + 1))
        if (_entries[key] case final ResizeEvent resize) (key, resize),
    ];
    for (final (key, _) in later) {
      _remove(key);
    }
    _remove(ReplaceLayoutEvent);
    _insert(ReplaceLayoutEvent, next);
    for (final (key, resize) in later) {
      if (_sameSource(previous, next, resize.slot)) _insert(key, resize);
    }
  }

  static bool _sameSource(
    ReplaceLayoutEvent previous,
    ReplaceLayoutEvent next,
    int slot,
  ) =>
      slot < previous.slots.length &&
      slot < next.slots.length &&
      previous.slots[slot].source == next.slots[slot].source;

  bool _fits(EngineEvent event) {
    if (event.isControl) {
      return _entries.length < pendingCapacity + controlReserve;
    }
    return _pending < pendingCapacity &&
        _entries.length < pendingCapacity + controlReserve;
  }

  bool _evictDroppable() {
    for (final entry in _entries.entries) {
      if (entry.value.isDroppable) {
        _remove(entry.key);
        return true;
      }
    }
    return false;
  }

  void _cancelDroppable() {
    final keys = [
      for (final entry in _entries.entries)
        if (entry.value.isDroppable) entry.key,
    ];
    keys.forEach(_remove);
  }

  void _insert(Object key, EngineEvent event) {
    _entries[key] = event;
    if (event.isControl) _control++;
  }

  void _remove(Object key) {
    final removed = _entries.remove(key);
    if (removed != null && removed.isControl) _control--;
  }
}

final class _AnonymousKey {
  const _AnonymousKey(this.value);

  final int value;

  @override
  bool operator ==(Object other) =>
      other is _AnonymousKey && other.value == value;

  @override
  int get hashCode => value.hashCode;
}
