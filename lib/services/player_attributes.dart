import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// Player attributes (backend docs/PLAYER_PLUGIN_CONTRACT.md): values like
/// `temperature` or `promo_mode`, set by hand in the CMS (`{code}/attrs`,
/// `update_player_attributes`, and the pairing response's `attrs`) or by a
/// plugin page. Kept on disk so they survive a reboot, evaluated by the
/// `player_attribute` restriction, and reported upstream with
/// `player_attributes` when a plugin sets them.
class AttrValue {
  final Object value; // String | num | bool
  final DateTime updatedAt;
  final String source;
  const AttrValue(this.value, this.updatedAt, this.source);

  Map<String, dynamic> toJson() =>
      {'value': value, 'updated_at': updatedAt.toUtc().toIso8601String(), 'source': source};

  static AttrValue? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final v = raw['value'];
    if (v is! String && v is! num && v is! bool) return null;
    final at = DateTime.tryParse('${raw['updated_at'] ?? ''}');
    if (at == null) return null;
    return AttrValue(v as Object, at, '${raw['source'] ?? 'manual'}');
  }
}

class PlayerAttributes {
  PlayerAttributes._();
  static final PlayerAttributes instance = PlayerAttributes._();

  static final keyPattern = RegExp(r'^[a-z][a-z0-9_]{0,63}$');
  static const maxKeys = 100;
  static const maxText = 500;

  final Map<String, AttrValue> values = {};
  Directory? _dir;
  bool _loaded = false;

  /// Called after any change (restrictions re-checked by the player).
  void Function()? onChanged;

  /// Told which keys changed (plain values; null = removed). Open web apps
  /// get these as a `state` message (APP_SDK_CONTRACT.md section 9).
  final List<void Function(Map<String, Object?> changed, {String? except})> listeners = [];

  void _notify(Map<String, Object?> changed, {String? except}) {
    if (changed.isEmpty) return;
    for (final l in List.of(listeners)) {
      try {
        l(changed, except: except);
      } catch (_) {}
    }
  }

  /// Ported from the Linux player; kept in the app's data folder on Windows
  /// (outside the install folder, so an update does not wipe it).
  Future<void> load({Directory? directory}) async {
    if (_loaded) return;
    try {
      _dir = directory ?? await getApplicationSupportDirectory();
    } catch (_) {
      _dir = null;
    }
    if (_dir == null) {
      _loaded = true;
      return;
    }
    _loaded = true;
    try {
      final f = File('${_dir!.path}${Platform.pathSeparator}attrs.json');
      if (!await f.exists()) return;
      final raw = jsonDecode(await f.readAsString());
      if (raw is Map) {
        raw.forEach((k, v) {
          final a = AttrValue.fromJson(v);
          if (a != null && keyPattern.hasMatch('$k')) values['$k'] = a;
        });
      }
    } catch (_) {}
  }

  /// `update_player_attributes` / the pairing response: for each key keep the
  /// newer `updated_at`; delete every key in `removed`. Returns true if changed.
  bool applyFromCms(Object? data) {
    if (data is! Map) return false;
    final diff = <String, Object?>{};
    final attrs = data['attrs'];
    if (attrs is Map) {
      attrs.forEach((k, v) {
        final key = '$k';
        final incoming = AttrValue.fromJson(v);
        if (!keyPattern.hasMatch(key) || incoming == null) return;
        final mine = values[key];
        if (mine == null || incoming.updatedAt.isAfter(mine.updatedAt)) {
          values[key] = _clip(incoming);
          diff[key] = values[key]!.value;
        }
      });
    }
    final removed = data['removed'];
    if (removed is List) {
      for (final k in removed) {
        if (values.remove('$k') != null) diff['$k'] = null;
      }
    }
    _enforceCap();
    if (diff.isNotEmpty) {
      _changed();
      _notify(diff);
    }
    return diff.isNotEmpty;
  }

  /// A plugin page's setAttributes: returns the accepted plain values (what
  /// to report upstream as `player_attributes`).
  Map<String, Object> setFromPlugin(String instanceId, Map attrs, {DateTime? now}) {
    final at = (now ?? DateTime.now()).toUtc();
    final accepted = <String, Object>{};
    attrs.forEach((k, v) {
      final key = '$k';
      if (!keyPattern.hasMatch(key)) return;
      if (v is! String && v is! num && v is! bool) return;
      final a = _clip(AttrValue(v as Object, at, instanceId));
      values[key] = a;
      accepted[key] = a.value;
    });
    _enforceCap();
    if (accepted.isNotEmpty) {
      _changed();
      // The calling page has already updated itself.
      _notify(accepted, except: instanceId);
    }
    return accepted;
  }

  /// Unpair / account_deleted.
  void clear() {
    if (values.isEmpty) return;
    final gone = {for (final k in values.keys) k: null};
    values.clear();
    _changed();
    _notify(gone);
  }

  /// Plain values of every stored attribute (the web app `welcome`).
  Map<String, Object> plainValues() => values.map((k, v) => MapEntry(k, v.value));

  AttrValue _clip(AttrValue a) => a.value is String && (a.value as String).length > maxText
      ? AttrValue((a.value as String).substring(0, maxText), a.updatedAt, a.source)
      : a;

  void _enforceCap() {
    if (values.length <= maxKeys) return;
    final keys = values.keys.toList()
      ..sort((a, b) => values[a]!.updatedAt.compareTo(values[b]!.updatedAt));
    for (final k in keys.take(values.length - maxKeys)) {
      values.remove(k);
    }
  }

  void _changed() {
    unawaited(_persist());
    onChanged?.call();
  }

  // Saves run one after another: two at once could leave no file at all.
  Future<void> _persistChain = Future.value();

  Future<void> _persist() {
    _persistChain = _persistChain.then((_) => _writeNow()).catchError((_) {});
    return _persistChain;
  }

  Future<void> _writeNow() async {
    final dir = _dir;
    if (dir == null) return;
    try {
      await dir.create(recursive: true);
      final sep = Platform.pathSeparator;
      final tmp = File('${dir.path}${sep}attrs.json.part');
      await tmp.writeAsString(jsonEncode(values.map((k, v) => MapEntry(k, v.toJson()))), flush: true);
      // Replaces the old file in one step (on Windows too).
      await tmp.rename('${dir.path}${sep}attrs.json');
    } catch (_) {}
  }

  /// The `player_attribute` restriction: `values[0]` is the key, then operands.
  bool matches(String? operator, List<String>? args) =>
      evaluate(operator, args, (key) => values[key]?.value);

  /// Same rules as the Android player (RestrictionEngine
  /// evaluateAttributeRestriction, PLAYER_PLUGIN_CONTRACT.md section 4):
  /// numbers compare numerically when both sides parse, otherwise as
  /// case-sensitive text; booleans as "true"/"false". With no value stored
  /// only `empty` matches, so a "play only when" rule waits for a value.
  static bool evaluate(String? operator, List<String>? args, Object? Function(String key) lookup) {
    final key = (args == null || args.isEmpty) ? '' : args.first.trim();
    if (key.isEmpty) return true; // no key: not evaluable
    final operands = args!.sublist(1);
    final stored = lookup(key);
    final String? value = stored == null
        ? null
        : stored is List
            ? stored.join(',')
            : '$stored';
    final op = (operator ?? '').trim().toLowerCase().replaceAll('_', '-');
    double? num(String? s) => s == null ? null : double.tryParse(s.trim());
    bool equalsOperand(String operand) {
      final a = num(value), b = num(operand);
      return (a != null && b != null) ? a == b : value == operand;
    }

    final first = operands.isEmpty ? null : operands.first;
    switch (op) {
      case 'empty':
        return value == null;
      case 'not-empty':
        return value != null;
      case 'is':
        return value != null && first != null && equalsOperand(first);
      case 'is-not':
        return value != null && first != null && !equalsOperand(first);
      case 'contains':
        return value != null && first != null && value.contains(first);
      case 'not-contains':
        return value != null && first != null && !value.contains(first);
      case 'greater-than':
        final v = num(value), o = num(first);
        return v != null && o != null && v > o;
      case 'less-than':
        final v = num(value), o = num(first);
        return v != null && o != null && v < o;
      case 'is-between':
        final v = num(value);
        final lo = num(operands.isNotEmpty ? operands[0] : null);
        final hi = num(operands.length > 1 ? operands[1] : null);
        if (v == null || lo == null || hi == null) return false;
        final low = lo < hi ? lo : hi, high = lo < hi ? hi : lo;
        return v >= low && v <= high;
      default:
        return true; // unknown operator: ignored, as on Android
    }
  }
}
