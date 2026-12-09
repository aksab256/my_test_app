// Independent tests for the Shira Buyer action bridge.
// Pure unit tests (memory store, no Firebase, no CartProvider): they verify
// identity/dedup semantics, crash/restart handling, and the proof rules.
import 'package:flutter_test/flutter_test.dart';
import 'package:my_test_app/services/shira_action_bridge.dart';

const String _owner = 'owner-1';
const String _uid = 'buyer-9';

String _block({
  String action = 'cart.add',
  String offer = 'offer-A',
  String product = 'prod-A',
  String seller = 'seller-S',
  int unit = 0,
  int qty = 2,
  String extra = '',
}) =>
    'نص الرد\n```shira_action\n{"action":"$action","offerId":"$offer","productId":"$product","sellerId":"$seller","unitIndex":$unit,"qty":$qty$extra}\n```';

Future<ShiraActionBridge> _bridge() async =>
    ShiraActionBridge(MemoryShiraActionStore());

void main() {
  group('parse: strict allow-list', () {
    test('accepts a well-formed cart.add block', () {
      final r = tryParseShiraActionBlock(_block());
      expect(r.isOk, isTrue);
      expect(r.action!.type, ShiraActionType.add);
      expect(r.action!.qty, 2);
    });

    test('rejects price injected by the model', () {
      final r = tryParseShiraActionBlock(_block(extra:',"price":50'));
      expect(r.isOk, isFalse);
      expect(r.error, 'forbidden_key:price');
    });

    test('rejects uid / idempotencyKey / replyId from the model', () {
      for (final k in ['uid', 'ownerId', 'idempotencyKey', 'replyId']) {
        final r =
            tryParseShiraActionBlock(_block(extra:',"$k":"x"'));
        expect(r.isOk, isFalse, reason: k);
        expect(r.error, 'forbidden_key:$k');
      }
    });

    test('rejects order/checkout/promo actions and extra keys', () {
      final r = tryParseShiraActionBlock(_block(action: 'order.place'));
      expect(r.isOk, isFalse);
      final r2 = tryParseShiraActionBlock(_block(extra:',"promo":"X"'));
      expect(r2.isOk, isFalse);
    });

    test('rejects multiple blocks as ambiguous', () {
      final r =
          tryParseShiraActionBlock('${_block()}\n${_block()}');
      expect(r.isOk, isFalse);
      expect(r.error, 'ambiguous_multiple_blocks');
    });

    test('rejects malformed json and bad qty', () {
      expect(tryParseShiraActionBlock('```shira_action\n{oops}\n```').isOk,
          isFalse);
      expect(tryParseShiraActionBlock(_block(qty: 0)).isOk, isFalse);
    });
  });

  group('identity: reply-bound fingerprint', () {
    test('same reply twice -> duplicate, never re-executes', () async {
      final b = await _bridge();
      const replyKey = 'reply:R1';
      final first = await b.registerReply(
          ownerId: _owner,
          uid: _uid,
          replyKey: replyKey,
          replyText: _block());
      expect(first!.outcome, ShiraRegisterOutcome.ready);
      final second = await b.registerReply(
          ownerId: _owner,
          uid: _uid,
          replyKey: replyKey,
          replyText: _block());
      expect(second!.outcome, ShiraRegisterOutcome.duplicate);
      expect(second.record.fingerprint, first.record.fingerprint);
      // Re-analysis of the same reply yields the same key -> duplicate.
      final again = await b.registerReply(
          ownerId: _owner,
          uid: _uid,
          replyKey: replyKey,
          replyText: _block());
      expect(again!.outcome, ShiraRegisterOutcome.duplicate);
    });

    test('new reply, same product+qty -> allowed (different fingerprint)',
        () async {
      final b = await _bridge();
      final r1 = await b.registerReply(
          ownerId: _owner,
          uid: _uid,
          replyKey: 'reply:R1',
          replyText: _block());
      final r2 = await b.registerReply(
          ownerId: _owner,
          uid: _uid,
          replyKey: 'reply:R2',
          replyText: _block());
      expect(r1!.outcome, ShiraRegisterOutcome.ready);
      expect(r2!.outcome, ShiraRegisterOutcome.ready);
      expect(r1.record.fingerprint, isNot(r2.record.fingerprint));
    });

    test('missing replyId falls back to reply-text hash (stable)', () async {
      final k1 = shiraReplyKey(replyId: null, replyText: _block());
      final k2 = shiraReplyKey(replyId: null, replyText: _block());
      final k3 = shiraReplyKey(replyId: null, replyText: _block(qty: 3));
      expect(k1, k2);
      expect(k1, isNot(k3));
    });
  });

  group('double press: single-flight + persisted state', () {
    test('second beginExecute while executing is refused', () async {
      final b = await _bridge();
      final reg = await b.registerReply(
          ownerId: _owner,
          uid: _uid,
          replyKey: 'reply:R1',
          replyText: _block());
      final fp = reg!.record.fingerprint;
      final first = await b.beginExecute(
          fingerprint: fp, ownerId: _owner, uid: _uid, prevQty: 0);
      expect(first.outcome, ShiraBeginOutcome.ok);
      // Same process, still in-flight (release not called): refused.
      final second = await b.beginExecute(
          fingerprint: fp, ownerId: _owner, uid: _uid, prevQty: 0);
      expect(second.outcome, isNot(ShiraBeginOutcome.ok));
      b.release(fp);
      // After release the record is still `executing` (not pending),
      // so a repeated begin is still refused — no double execution.
      final third = await b.beginExecute(
          fingerprint: fp, ownerId: _owner, uid: _uid, prevQty: 0);
      expect(third.outcome, ShiraBeginOutcome.notPending);
    });
  });

  group('crash after success, before completed', () {
    test('executing records become unknown on restart, never auto-run',
        () async {
      final store = MemoryShiraActionStore();
      final b1 = ShiraActionBridge(store);
      final reg = await b1.registerReply(
          ownerId: _owner,
          uid: _uid,
          replyKey: 'reply:R1',
          replyText: _block());
      final fp = reg!.record.fingerprint;
      // beginExecute persists `executing` BEFORE the cart call...
      await b1.beginExecute(
          fingerprint: fp, ownerId: _owner, uid: _uid, prevQty: 0);
      // ...then the process dies before `completed` (fresh bridge, same store).
      final b2 = ShiraActionBridge(store);
      final moved = await b2.reconcileAfterRestart();
      expect(moved, contains(fp));
      expect(b2.cached(fp)!.status, ShiraCommandStatus.unknown);
      // Unknown refuses a new begin: no silent re-execution after restart.
      final retry = await b2.beginExecute(
          fingerprint: fp, ownerId: _owner, uid: _uid, prevQty: 0);
      expect(retry.outcome, ShiraBeginOutcome.notPending);
    });

    test('reopening with unknown: provable success reconciles, else stays',
        () async {
      final b = await _bridge();
      final reg = await b.registerReply(
          ownerId: _owner,
          uid: _uid,
          replyKey: 'reply:R1',
          replyText: _block(qty: 2));
      final fp = reg!.record.fingerprint;
      await b.beginExecute(
          fingerprint: fp, ownerId: _owner, uid: _uid, prevQty: 5);
      b.release(fp);
      await b.reconcileAfterRestart();
      // Exact proof (7 - 5 == 2, no concurrency) -> completed.
      final ok = await b.resolveUnknown(
          fingerprint: fp, currentQty: 7, concurrentChange: false);
      expect(ok!.status, ShiraCommandStatus.completed);
    });

    test('larger currentQty alone is NOT proof (concurrent change)',
        () async {
      final b = await _bridge();
      final reg = await b.registerReply(
          ownerId: _owner,
          uid: _uid,
          replyKey: 'reply:R1',
          replyText: _block(qty: 2));
      final fp = reg!.record.fingerprint;
      await b.beginExecute(
          fingerprint: fp, ownerId: _owner, uid: _uid, prevQty: 5);
      b.release(fp);
      await b.reconcileAfterRestart();
      // 5 -> 9 with a concurrent change: unprovable, stays unknown.
      final kept = await b.resolveUnknown(
          fingerprint: fp, currentQty: 9, concurrentChange: true);
      expect(kept!.status, ShiraCommandStatus.unknown);
      // 5 -> 9 without concurrency is also NOT exact proof (9-5 != 2).
      final kept2 = await b.resolveUnknown(
          fingerprint: fp, currentQty: 9, concurrentChange: false);
      expect(kept2!.status, ShiraCommandStatus.unknown);
    });

    test('error with unchanged qty -> failed; error with moved qty -> unknown',
        () async {
      final b = await _bridge();
      final e = Exception('stock');
      final r1 = await b.registerReply(
          ownerId: _owner,
          uid: _uid,
          replyKey: 'reply:R1',
          replyText: _block());
      await b.beginExecute(
          fingerprint: r1!.record.fingerprint,
          ownerId: _owner,
          uid: _uid,
          prevQty: 4);
      final failed = await b.settleAfterAttempt(
          fingerprint: r1.record.fingerprint,
          prevQty: 4,
          currentQty: 4,
          concurrentChange: false,
          error: e);
      expect(failed!.status, ShiraCommandStatus.failed);

      final r2 = await b.registerReply(
          ownerId: _owner,
          uid: _uid,
          replyKey: 'reply:R2',
          replyText: _block());
      await b.beginExecute(
          fingerprint: r2!.record.fingerprint,
          ownerId: _owner,
          uid: _uid,
          prevQty: 4);
      final unknown = await b.settleAfterAttempt(
          fingerprint: r2.record.fingerprint,
          prevQty: 4,
          currentQty: 6,
          concurrentChange: false,
          error: e);
      expect(unknown!.status, ShiraCommandStatus.unknown);
    });
  });

  group('account switch with pending card', () {
    test('pending of another identity is cancelled, never runnable here',
        () async {
      final b = await _bridge();
      final reg = await b.registerReply(
          ownerId: _owner,
          uid: _uid,
          replyKey: 'reply:R1',
          replyText: _block());
      final fp = reg!.record.fingerprint;
      final moved = await b.invalidateOnIdentityChange(
          ownerId: _owner, uid: 'buyer-OTHER');
      expect(moved, contains(fp));
      expect(b.cached(fp)!.status, ShiraCommandStatus.cancelled);
      final begin = await b.beginExecute(
          fingerprint: fp, ownerId: _owner, uid: 'buyer-OTHER', prevQty: 0);
      expect(begin.outcome, ShiraBeginOutcome.identityChanged);
    });
  });

  group('price/stock change before confirm', () {
    test('drift forces renewed consent; equal passes; gone blocks', () {
      expect(
          checkFreshSnapshot(
              displayedPrice: 100,
              displayedStock: 10,
              freshPrice: 120,
              freshStock: 10,
              available: true),
          FreshCheckOutcome.needsReconfirm);
      expect(
          checkFreshSnapshot(
              displayedPrice: 100,
              displayedStock: 10,
              freshPrice: 100,
              freshStock: 7,
              available: true),
          FreshCheckOutcome.needsReconfirm);
      expect(
          checkFreshSnapshot(
              displayedPrice: 100,
              displayedStock: 10,
              freshPrice: 100,
              freshStock: 10,
              available: true),
          FreshCheckOutcome.ok);
      expect(
          checkFreshSnapshot(
              displayedPrice: 100,
              displayedStock: 10,
              freshPrice: 100,
              freshStock: 10,
              available: false),
          FreshCheckOutcome.unavailable);
      expect(
          checkFreshSnapshot(
              displayedPrice: 100,
              displayedStock: 10,
              freshPrice: 0,
              freshStock: 0,
              available: true),
          FreshCheckOutcome.unavailable);
    });
  });
}
