// Shira Buyer — Action Bridge (idempotency + execution state machine).
//
// SCOPE: buyer cart actions proposed by the Shira model via a
// ```shira_action {...}``` block. This file owns: strict parsing of that
// block, stable command identity (fingerprint), the persisted execution log,
// the single-flight lock, crash/restart reconciliation, and fresh-snapshot
// gating. It NEVER touches orders/checkout/payment/promos and NEVER builds
// cart state itself — mutation happens only through the official
// CartProvider methods, invoked by the caller (widget) via callbacks.
//
// Identity of a command (all required):
//   ownerId + uid + replyId + action + offerId + productId + sellerId +
//   unitIndex + qty
// A re-analysed / re-delivered reply yields the SAME fingerprint and is
// rejected as a duplicate. A NEW reply (new replyId) for the same product
// and qty yields a DIFFERENT fingerprint and is allowed.
//
// Crash rule: the `executing` record is persisted BEFORE the official cart
// call. Anything that interrupts between the cart mutation and `completed`
// (crash, exception with unprovable outcome) leaves the record `unknown`.
// `unknown` is NEVER auto-retried: the UI must show it as unresolved.
// Proof of success requires ALL of: no concurrent change AND
// (currentQty - prevQty == requestedQty). A larger currentQty alone proves
// nothing.
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Actions the model is allowed to propose. Anything else (order, checkout,
/// place, create, promo, pay, ...) is rejected at parse time.
enum ShiraActionType { add, setQty, remove, show }

/// Lifecycle of one command fingerprint.
enum ShiraCommandStatus {
  pending,
  executing,
  completed,
  failed,
  unknown,
  superseded,
  cancelled,
}

ShiraActionType? shiraActionTypeFrom(String raw) {
  switch (raw) {
    case 'cart.add':
      return ShiraActionType.add;
    case 'cart.setQty':
      return ShiraActionType.setQty;
    case 'cart.remove':
      return ShiraActionType.remove;
    case 'cart.show':
      return ShiraActionType.show;
    default:
      return null;
  }
}

String shiraActionTypeName(ShiraActionType t) {
  switch (t) {
    case ShiraActionType.add:
      return 'cart.add';
    case ShiraActionType.setQty:
      return 'cart.setQty';
    case ShiraActionType.remove:
      return 'cart.remove';
    case ShiraActionType.show:
      return 'cart.show';
  }
}

/// Parsed, validated model proposal. Prices/ids never come from here —
/// price always comes from a fresh official read at confirm time.
class ShiraAction {
  final ShiraActionType type;
  final String offerId;
  final String productId;
  final String sellerId;
  final int unitIndex;
  final int qty;

  const ShiraAction({
    required this.type,
    required this.offerId,
    required this.productId,
    required this.sellerId,
    required this.unitIndex,
    required this.qty,
  });

  Map<String, dynamic> toJson() => {
        'action': shiraActionTypeName(type),
        'offerId': offerId,
        'productId': productId,
        'sellerId': sellerId,
        'unitIndex': unitIndex,
        'qty': qty,
      };
}

class ShiraActionParseResult {
  final ShiraAction? action;
  final String? error;
  const ShiraActionParseResult.ok(this.action) : error = null;
  const ShiraActionParseResult.fail(this.error) : action = null;
  bool get isOk => action != null;
}

/// Strict allow-list of keys the model may send. EVERYTHING else —
/// price, uid, ownerId, idempotencyKey, replyId, order/checkout/promo keys —
/// is rejected. The idempotency key is derived inside the app only.
const Set<String> _allowedActionKeys = {
  'action',
  'offerId',
  'productId',
  'sellerId',
  'unitIndex',
  'qty',
};

ShiraActionParseResult tryParseShiraActionBlock(String replyText) {
  final pattern = RegExp(r'```shira_action\s*([\s\S]*?)```');
  final matches = pattern.allMatches(replyText).toList();
  if (matches.isEmpty) return const ShiraActionParseResult.fail('no_block');
  if (matches.length > 1) {
    return const ShiraActionParseResult.fail('ambiguous_multiple_blocks');
  }
  return _parseSingleActionJson(matches.first.group(1)!.trim());
}

/// Multi-item replies: one ```shira_action``` block PER proposed line
/// (multi-seller baskets arrive as several blocks in one model reply).
/// The legacy single-block parser above intentionally still rejects
/// multi-block input; use this collector for the widget path so a basket
/// reply is never silently dropped in full. Every block faces the SAME
/// strict allow-list — failed blocks are counted, never smuggled in.
class ShiraActionBlocksResult {
  final List<ShiraAction> actions;
  final int failedBlocks;
  final List<String> errors;
  const ShiraActionBlocksResult({
    this.actions = const [],
    this.failedBlocks = 0,
    this.errors = const [],
  });
  bool get hasActions => actions.isNotEmpty;
}

ShiraActionBlocksResult tryParseShiraActionBlocks(String replyText) {
  final pattern = RegExp(r'```shira_action\s*([\s\S]*?)```');
  final matches = pattern.allMatches(replyText).toList();
  if (matches.isEmpty) {
    return const ShiraActionBlocksResult();
  }
  final actions = <ShiraAction>[];
  final errors = <String>[];
  for (final m in matches) {
    final parsed = _parseSingleActionJson(m.group(1)!.trim());
    if (parsed.isOk) {
      actions.add(parsed.action!);
    } else {
      errors.add(parsed.error ?? 'invalid_block');
    }
  }
  return ShiraActionBlocksResult(
    actions: actions,
    failedBlocks: errors.length,
    errors: errors,
  );
}

ShiraActionParseResult _parseSingleActionJson(String rawJson) {
  dynamic decoded;
  try {
    decoded = jsonDecode(rawJson);
  } catch (_) {
    return const ShiraActionParseResult.fail('malformed_json');
  }
  if (decoded is! Map) return const ShiraActionParseResult.fail('not_object');
  final map = Map<String, dynamic>.from(decoded);

  for (final key in map.keys) {
    if (!_allowedActionKeys.contains(key)) {
      return ShiraActionParseResult.fail('forbidden_key:$key');
    }
  }

  final type = shiraActionTypeFrom((map['action'] ?? '').toString());
  if (type == null) return const ShiraActionParseResult.fail('bad_action');

  if (type == ShiraActionType.show) {
    return ShiraActionParseResult.ok(const ShiraAction(
      type: ShiraActionType.show,
      offerId: '',
      productId: '',
      sellerId: '',
      unitIndex: -1,
      qty: 0,
    ));
  }

  final offerId = (map['offerId'] ?? '').toString();
  final productId = (map['productId'] ?? '').toString();
  final sellerId = (map['sellerId'] ?? '').toString();
  if (offerId.isEmpty || productId.isEmpty || sellerId.isEmpty) {
    return const ShiraActionParseResult.fail('missing_ids');
  }
  final unitIndex = map['unitIndex'] is num
      ? (map['unitIndex'] as num).toInt()
      : int.tryParse('${map['unitIndex']}');
  final qty = map['qty'] is num
      ? (map['qty'] as num).toInt()
      : int.tryParse('${map['qty']}');
  if (unitIndex == null || unitIndex < -1) {
    return const ShiraActionParseResult.fail('bad_unitIndex');
  }
  if (qty == null || qty < 1) return const ShiraActionParseResult.fail('bad_qty');

  return ShiraActionParseResult.ok(ShiraAction(
    type: type,
    offerId: offerId,
    productId: productId,
    sellerId: sellerId,
    unitIndex: unitIndex,
    qty: qty,
  ));
}

/// Stable command identity. `replyKey` is the backend `replyId` when present,
/// otherwise `text:<sha256 hex of the raw reply>` so a re-delivered reply
/// still maps to the same fingerprint while a genuinely new reply differs.
String shiraActionFingerprint({
  required String ownerId,
  required String uid,
  required String replyKey,
  required ShiraAction action,
}) {
  final material =
      '$ownerId|$uid|$replyKey|${shiraActionTypeName(action.type)}|${action.offerId}|${action.productId}|${action.sellerId}|${action.unitIndex}|${action.qty}';
  return sha256.convert(utf8.encode(material)).toString();
}

String shiraReplyKey({String? replyId, required String replyText}) {
  final id = (replyId ?? '').trim();
  if (id.isNotEmpty) return 'reply:$id';
  return 'text:${sha256.convert(utf8.encode(replyText)).toString()}';
}

class ShiraCommandRecord {
  final String fingerprint;
  final String ownerId;
  final String uid;
  final String replyKey;
  final ShiraAction action;
  final ShiraCommandStatus status;
  final int? prevQty;
  final String? evidence;
  final DateTime createdAt;
  final DateTime updatedAt;

  const ShiraCommandRecord({
    required this.fingerprint,
    required this.ownerId,
    required this.uid,
    required this.replyKey,
    required this.action,
    required this.status,
    this.prevQty,
    this.evidence,
    required this.createdAt,
    required this.updatedAt,
  });

  Map<String, dynamic> toJson() => {
        'fingerprint': fingerprint,
        'ownerId': ownerId,
        'uid': uid,
        'replyKey': replyKey,
        'action': action.toJson(),
        'status': status.name,
        'prevQty': prevQty,
        'evidence': evidence,
        'createdAt': createdAt.toIso8601String(),
        'updatedAt': updatedAt.toIso8601String(),
      };

  static ShiraCommandRecord? fromJson(Map<String, dynamic> json) {
    try {
      final parsed = tryParseShiraActionBlock(
          '```shira_action\n${jsonEncode(json['action'])}\n```');
      if (!parsed.isOk) return null;
      return ShiraCommandRecord(
        fingerprint: '${json['fingerprint']}',
        ownerId: '${json['ownerId']}',
        uid: '${json['uid']}',
        replyKey: '${json['replyKey']}',
        action: parsed.action!,
        status: ShiraCommandStatus.values.byName('${json['status']}'),
        prevQty: (json['prevQty'] as num?)?.toInt(),
        evidence: json['evidence']?.toString(),
        createdAt: DateTime.parse('${json['createdAt']}'),
        updatedAt: DateTime.parse('${json['updatedAt']}'),
      );
    } catch (_) {
      return null;
    }
  }
}

/// Persisted execution log. Implementations must survive app restart
/// (SharedPreferences) or at least the test process (memory).
abstract class ShiraActionStore {
  Future<Map<String, ShiraCommandRecord>> loadAll();
  Future<void> save(ShiraCommandRecord record);
  Future<void> clear();
}

/// Production store: SharedPreferences, key `shira_cmd_<fp>`, 48h TTL,
/// hard cap of 200 entries (oldest evicted). Cleared automatically with
/// the existing logout wipe (`prefs.clear()`), so no logout hook is needed.
class PrefsShiraActionStore implements ShiraActionStore {
  static const String keyPrefix = 'shira_cmd_';
  static const Duration ttl = Duration(hours: 48);
  static const int cap = 200;

  const PrefsShiraActionStore();

  @override
  Future<Map<String, ShiraCommandRecord>> loadAll() async {
    final prefs = await SharedPreferences.getInstance();
    final out = <String, ShiraCommandRecord>{};
    final now = DateTime.now();
    for (final key in prefs.getKeys().where((k) => k.startsWith(keyPrefix))) {
      final raw = prefs.getString(key);
      if (raw == null) continue;
      try {
        final rec = ShiraCommandRecord.fromJson(
            Map<String, dynamic>.from(jsonDecode(raw) as Map));
        if (rec == null) {
          await prefs.remove(key);
          continue;
        }
        if (now.difference(rec.updatedAt) > ttl) {
          await prefs.remove(key);
          continue;
        }
        out[rec.fingerprint] = rec;
      } catch (_) {
        await prefs.remove(key);
      }
    }
    return out;
  }

  @override
  Future<void> save(ShiraCommandRecord record) async {
    final prefs = await SharedPreferences.getInstance();
    final keys =
        prefs.getKeys().where((k) => k.startsWith(keyPrefix)).toList();
    if (!prefs.containsKey(keyPrefix + record.fingerprint) &&
        keys.length >= cap) {
      // Evict the oldest entry to stay under the cap.
      String? oldestKey;
      DateTime? oldestAt;
      for (final key in keys) {
        try {
          final raw = prefs.getString(key);
          if (raw == null) continue;
          final at = DateTime.parse(
              (jsonDecode(raw) as Map)['updatedAt'].toString());
          if (oldestAt == null || at.isBefore(oldestAt)) {
            oldestAt = at;
            oldestKey = key;
          }
        } catch (_) {}
      }
      if (oldestKey != null) await prefs.remove(oldestKey);
    }
    await prefs.setString(
        keyPrefix + record.fingerprint, jsonEncode(record.toJson()));
  }

  @override
  Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    for (final key in prefs.getKeys().where((k) => k.startsWith(keyPrefix))) {
      await prefs.remove(key);
    }
  }
}

/// Volatile store for unit tests (same contract, no platform channels).
class MemoryShiraActionStore implements ShiraActionStore {
  final Map<String, ShiraCommandRecord> _records = {};
  @override
  Future<Map<String, ShiraCommandRecord>> loadAll() async =>
      Map<String, ShiraCommandRecord>.from(_records);
  @override
  Future<void> save(ShiraCommandRecord record) async {
    _records[record.fingerprint] = record;
  }

  @override
  Future<void> clear() async => _records.clear();
}

enum ShiraRegisterOutcome { ready, duplicate }

class ShiraRegisterResult {
  final ShiraRegisterOutcome outcome;
  final ShiraCommandRecord record;
  const ShiraRegisterResult(this.outcome, this.record);
}

enum ShiraBeginOutcome {
  ok,
  notFound,
  notPending,
  identityChanged,
  alreadyRunning,
}

/// Outcome of [ShiraActionBridge.registerReplies]: every valid block in
/// the reply becomes one registered card; invalid blocks never block the
/// valid ones but are reported.
class ShiraBatchRegisterResult {
  final List<ShiraRegisterResult> registered;
  final int failedBlocks;
  final List<String> errors;
  const ShiraBatchRegisterResult({
    this.registered = const [],
    this.failedBlocks = 0,
    this.errors = const [],
  });
  bool get hasCards => registered.isNotEmpty;
  int get readyCount => registered
      .where((r) => r.outcome == ShiraRegisterOutcome.ready)
      .length;
}

class ShiraBeginResult {
  final ShiraBeginOutcome outcome;
  final ShiraCommandRecord? record;
  const ShiraBeginResult(this.outcome, [this.record]);
}

/// The bridge: parse-once, fingerprint, persist-before-execute, reconcile.
class ShiraActionBridge {
  final ShiraActionStore _store;
  final DateTime Function() _now;

  /// Single-flight lock: fingerprints with an in-progress `execute()` call
  /// in THIS process. Survives nothing — persistence covers restarts.
  final Set<String> _inFlight = {};

  Map<String, ShiraCommandRecord> _cache = {};
  bool _loaded = false;

  ShiraActionBridge(this._store, {DateTime Function()? now})
      : _now = now ?? DateTime.now;

  Future<void> _ensureLoaded() async {
    if (!_loaded) {
      _cache = await _store.loadAll();
      _loaded = true;
    }
  }

  Future<void> _persist(ShiraCommandRecord record) async {
    _cache[record.fingerprint] = record;
    await _store.save(record);
  }

  /// Parse + register a model reply. Never throws for model input: parse
  /// failures return null so the caller can ignore the block safely.
  /// A second registration of the SAME fingerprint (same reply re-delivered
  /// or re-analysed) returns [ShiraRegisterOutcome.duplicate].
  Future<ShiraRegisterResult?> registerReply({
    required String ownerId,
    required String uid,
    required String replyKey,
    required String replyText,
    DateTime? at,
  }) async {
    await _ensureLoaded();
    if (ownerId.isEmpty || uid.isEmpty) return null;
    final parsed = tryParseShiraActionBlock(replyText);
    if (!parsed.isOk) return null;
    final action = parsed.action!;
    final fp = shiraActionFingerprint(
        ownerId: ownerId, uid: uid, replyKey: replyKey, action: action);
    final existing = _cache[fp];
    if (existing != null) {
      return ShiraRegisterResult(ShiraRegisterOutcome.duplicate, existing);
    }
    final timestamp = at ?? _now();
    final record = ShiraCommandRecord(
      fingerprint: fp,
      ownerId: ownerId,
      uid: uid,
      replyKey: replyKey,
      action: action,
      status: ShiraCommandStatus.pending,
      createdAt: timestamp,
      updatedAt: timestamp,
    );
    await _persist(record);
    return ShiraRegisterResult(ShiraRegisterOutcome.ready, record);
  }

  ShiraCommandRecord? cached(String fingerprint) => _cache[fingerprint];

  /// Batch registration for multi-block basket replies. Each valid block is
  /// registered through the SAME single-block path (identical fingerprint
  /// semantics: a re-delivered reply collapses to duplicates, never to a
  /// second execution). Failed blocks are counted in [failedBlocks] and
  /// skipped — a partially valid basket still shows its valid lines.
  Future<ShiraBatchRegisterResult> registerReplies({
    required String ownerId,
    required String uid,
    required String replyKey,
    required String replyText,
    DateTime? at,
  }) async {
    final parsed = tryParseShiraActionBlocks(replyText);
    final registered = <ShiraRegisterResult>[];
    final seenFp = <String>{};
    for (final action in parsed.actions) {
      final fp = shiraActionFingerprint(
          ownerId: ownerId,
          uid: uid,
          replyKey: replyKey,
          action: action);
      // Two identical blocks inside ONE reply collapse to a single card.
      if (!seenFp.add(fp)) continue;
      final one = await _registerParsedAction(
        ownerId: ownerId,
        uid: uid,
        replyKey: replyKey,
        action: action,
        fingerprint: fp,
        at: at,
      );
      if (one != null) registered.add(one);
    }
    return ShiraBatchRegisterResult(
      registered: registered,
      failedBlocks: parsed.failedBlocks,
      errors: parsed.errors,
    );
  }

  /// Shared tail of single + batch registration (parse already done).
  Future<ShiraRegisterResult?> _registerParsedAction({
    required String ownerId,
    required String uid,
    required String replyKey,
    required ShiraAction action,
    required String fingerprint,
    DateTime? at,
  }) async {
    await _ensureLoaded();
    if (ownerId.isEmpty || uid.isEmpty) return null;
    final existing = _cache[fingerprint];
    if (existing != null) {
      return ShiraRegisterResult(ShiraRegisterOutcome.duplicate, existing);
    }
    final timestamp = at ?? _now();
    final record = ShiraCommandRecord(
      fingerprint: fingerprint,
      ownerId: ownerId,
      uid: uid,
      replyKey: replyKey,
      action: action,
      status: ShiraCommandStatus.pending,
      createdAt: timestamp,
      updatedAt: timestamp,
    );
    await _persist(record);
    return ShiraRegisterResult(ShiraRegisterOutcome.ready, record);
  }

  /// Pending proposals of one identity, oldest first — drives the draft
  /// summary strip and batch confirm. Read-only.
  Future<List<ShiraCommandRecord>> pendingRecords({
    required String ownerId,
    required String uid,
  }) async {
    await _ensureLoaded();
    final out = _cache.values
        .where((r) =>
            r.status == ShiraCommandStatus.pending &&
            r.ownerId == ownerId &&
            r.uid == uid)
        .toList();
    out.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return out;
  }

  /// Explicit user rejection: pending -> cancelled. Nothing is applied to
  /// the cart (rejection only ever touches records that never executed).
  /// Non-pending or foreign records are left untouched (returns null).
  Future<ShiraCommandRecord?> cancelProposal({
    required String fingerprint,
    required String ownerId,
    required String uid,
  }) async {
    await _ensureLoaded();
    final record = _cache[fingerprint];
    if (record == null) return null;
    if (record.status != ShiraCommandStatus.pending) return null;
    if (record.ownerId != ownerId || record.uid != uid) return null;
    return _setStatus(fingerprint, ShiraCommandStatus.cancelled,
        evidence: 'user_rejected');
  }

  /// Mark `executing` and persist BEFORE the caller invokes the official
  /// cart function. Returns non-ok unless the transition is legal.
  Future<ShiraBeginResult> beginExecute({
    required String fingerprint,
    required String ownerId,
    required String uid,
    required int prevQty,
  }) async {
    await _ensureLoaded();
    final record = _cache[fingerprint];
    if (record == null) return const ShiraBeginResult(ShiraBeginOutcome.notFound);
    if (record.ownerId != ownerId || record.uid != uid) {
      final cancelled = ShiraCommandRecord(
        fingerprint: record.fingerprint,
        ownerId: record.ownerId,
        uid: record.uid,
        replyKey: record.replyKey,
        action: record.action,
        status: ShiraCommandStatus.cancelled,
        prevQty: record.prevQty,
        evidence: 'identity_changed',
        createdAt: record.createdAt,
        updatedAt: _now(),
      );
      await _persist(cancelled);
      return ShiraBeginResult(ShiraBeginOutcome.identityChanged, cancelled);
    }
    if (record.status != ShiraCommandStatus.pending) {
      return ShiraBeginResult(ShiraBeginOutcome.notPending, record);
    }
    if (_inFlight.contains(fingerprint)) {
      return ShiraBeginResult(ShiraBeginOutcome.alreadyRunning, record);
    }
    _inFlight.add(fingerprint);
    final executing = ShiraCommandRecord(
      fingerprint: record.fingerprint,
      ownerId: record.ownerId,
      uid: record.uid,
      replyKey: record.replyKey,
      action: record.action,
      status: ShiraCommandStatus.executing,
      prevQty: prevQty,
      createdAt: record.createdAt,
      updatedAt: _now(),
    );
    await _persist(executing);
    return ShiraBeginResult(ShiraBeginOutcome.ok, executing);
  }

  /// Release the single-flight lock. Call in `finally` around execution.
  void release(String fingerprint) => _inFlight.remove(fingerprint);

  bool get isLocked => _inFlight.isNotEmpty;
  bool isInFlight(String fingerprint) => _inFlight.contains(fingerprint);

  Future<ShiraCommandRecord?> _setStatus(
    String fingerprint,
    ShiraCommandStatus status, {
    String? evidence,
    int? prevQty,
  }) async {
    await _ensureLoaded();
    final record = _cache[fingerprint];
    if (record == null) return null;
    final next = ShiraCommandRecord(
      fingerprint: record.fingerprint,
      ownerId: record.ownerId,
      uid: record.uid,
      replyKey: record.replyKey,
      action: record.action,
      status: status,
      prevQty: prevQty ?? record.prevQty,
      evidence: evidence ?? record.evidence,
      createdAt: record.createdAt,
      updatedAt: _now(),
    );
    await _persist(next);
    return next;
  }

  /// Settle after the official cart call returns/throws.
  ///
  /// - No error → `completed` with evidence.
  /// - Error with PROVEN no-op (qty unchanged since [prevQty] and no
  ///   concurrent change) → `failed`.
  /// - Anything else (qty moved, concurrent change, unprovable) → `unknown`.
  ///   `unknown` is never auto-retried.
  Future<ShiraCommandRecord?> settleAfterAttempt({
    required String fingerprint,
    required int prevQty,
    required int currentQty,
    required bool concurrentChange,
    Object? error,
    String? evidence,
  }) async {
    if (error == null) {
      return _setStatus(fingerprint, ShiraCommandStatus.completed,
          evidence: evidence ?? 'executed:$prevQty->$currentQty',
          prevQty: prevQty);
    }
    if (!concurrentChange && currentQty == prevQty) {
      return _setStatus(fingerprint, ShiraCommandStatus.failed,
          evidence: 'error_no_mutation:${_shortError(error)}',
          prevQty: prevQty);
    }
    return _setStatus(fingerprint, ShiraCommandStatus.unknown,
        evidence: 'unprovable_after_error:${_shortError(error)}',
        prevQty: prevQty);
  }

  /// Restart recovery: every `executing` record becomes `unknown`.
  /// Pending records stay pending (confirm re-reads fresh data anyway).
  /// Returns the fingerprints moved to `unknown`.
  Future<List<String>> reconcileAfterRestart() async {
    await _ensureLoaded();
    final moved = <String>[];
    for (final record in _cache.values.toList()) {
      if (record.status == ShiraCommandStatus.executing) {
        await _setStatus(record.fingerprint, ShiraCommandStatus.unknown,
            evidence: 'restart_during_execution');
        moved.add(record.fingerprint);
      }
    }
    return moved;
  }

  /// Manual resolution of an `unknown` record — no cart mutation here.
  /// Success is provable ONLY when there was no concurrent change AND
  /// (currentQty - prevQty == requestedQty). A merely-larger currentQty is
  /// NOT proof. A provable no-op (unchanged, no concurrency) → `failed`.
  /// Otherwise the record stays `unknown` and the UI must show it as
  /// unresolved without re-adding.
  Future<ShiraCommandRecord?> resolveUnknown({
    required String fingerprint,
    required int currentQty,
    required bool concurrentChange,
  }) async {
    await _ensureLoaded();
    final record = _cache[fingerprint];
    if (record == null || record.status != ShiraCommandStatus.unknown) {
      return record;
    }
    final prev = record.prevQty;
    if (prev == null) return record; // cannot prove anything without a base.
    final qty = record.action.qty;
    if (!concurrentChange && currentQty - prev == qty) {
      return _setStatus(fingerprint, ShiraCommandStatus.completed,
          evidence: 'reconciled:$prev->$currentQty');
    }
    if (!concurrentChange && currentQty == prev) {
      return _setStatus(fingerprint, ShiraCommandStatus.failed,
          evidence: 'reconciled_no_mutation:$prev->$currentQty');
    }
    return record;
  }

  /// Account switch: pending/executing records of another identity can never
  /// run here — mark them `cancelled`. Returns the affected fingerprints.
  Future<List<String>> invalidateOnIdentityChange({
    required String ownerId,
    required String uid,
  }) async {
    await _ensureLoaded();
    final moved = <String>[];
    for (final record in _cache.values.toList()) {
      if ((record.status == ShiraCommandStatus.pending ||
              record.status == ShiraCommandStatus.executing) &&
          (record.ownerId != ownerId || record.uid != uid)) {
        await _setStatus(record.fingerprint, ShiraCommandStatus.cancelled,
            evidence: 'identity_changed');
        moved.add(record.fingerprint);
      }
    }
    return moved;
  }

  /// A newer reply supersedes older pending cards of the same identity so
  /// only the latest proposal is confirmable.
  Future<List<String>> supersedeOlderPending({
    required String ownerId,
    required String uid,
    required String keepReplyKey,
  }) async {
    await _ensureLoaded();
    final moved = <String>[];
    for (final record in _cache.values.toList()) {
      if (record.status == ShiraCommandStatus.pending &&
          record.ownerId == ownerId &&
          record.uid == uid &&
          record.replyKey != keepReplyKey) {
        await _setStatus(record.fingerprint, ShiraCommandStatus.superseded,
            evidence: 'newer_reply');
        moved.add(record.fingerprint);
      }
    }
    return moved;
  }

  String _shortError(Object error) {
    final s = '$error'.replaceAll('\n', ' ');
    return s.length > 120 ? s.substring(0, 120) : s;
  }
}

/// Fresh-snapshot gate: the card displays [displayedPrice]/[displayedStock]
/// from the read at card-open time; the confirm handler re-reads. Any drift
/// means the buyer must re-confirm on the new numbers — never execute on
/// stale consent.
enum FreshCheckOutcome { ok, needsReconfirm, unavailable }

FreshCheckOutcome checkFreshSnapshot({
  required double displayedPrice,
  required int displayedStock,
  required double freshPrice,
  required int freshStock,
  required bool available,
}) {
  if (!available || freshPrice <= 0 || freshStock <= 0) {
    return FreshCheckOutcome.unavailable;
  }
  if (freshPrice != displayedPrice || freshStock != displayedStock) {
    return FreshCheckOutcome.needsReconfirm;
  }
  return FreshCheckOutcome.ok;
}
