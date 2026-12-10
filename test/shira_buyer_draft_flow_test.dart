// Shira Buyer draft-flow tests: multi-item baskets, draft continuity
// context, effective-price parity, explicit rejection, and apply-once
// guarantees. Pure unit tests (memory store, no Firebase/CartProvider).
import 'package:flutter_test/flutter_test.dart';
import 'package:my_test_app/services/shira_action_bridge.dart';
import 'package:my_test_app/services/shira_buyer_draft_context.dart';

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
    '```shira_action\n{"action":"$action","offerId":"$offer","productId":"$product","sellerId":"$seller","unitIndex":$unit,"qty":$qty$extra}\n```';

Future<ShiraActionBridge> _bridge() async =>
    ShiraActionBridge(MemoryShiraActionStore());

void main() {
  group('multi-block replies: one card per proposed line', () {
    test('two valid blocks register as two ready cards', () async {
      final b = await _bridge();
      final reply =
          'سلة مقترحة:\n${_block(offer: 'offer-A', seller: 'seller-S')}\n${_block(offer: 'offer-B', seller: 'seller-T', qty: 3)}';
      final batch = await b.registerReplies(
          ownerId: _owner,
          uid: _uid,
          replyKey: 'reply:R1',
          replyText: reply);
      expect(batch.hasCards, isTrue);
      expect(batch.failedBlocks, 0);
      expect(batch.registered.length, 2);
      expect(batch.readyCount, 2);
      final fps = batch.registered
          .map((r) => r.record.fingerprint)
          .toSet();
      expect(fps.length, 2, reason: 'distinct fingerprints per line');
    });

    test('re-delivered basket reply collapses to duplicates (apply once)',
        () async {
      final b = await _bridge();
      final reply =
          '${_block(offer: 'offer-A')}\n${_block(offer: 'offer-B', qty: 3)}';
      final first = await b.registerReplies(
          ownerId: _owner,
          uid: _uid,
          replyKey: 'reply:R1',
          replyText: reply);
      expect(first.readyCount, 2);
      final second = await b.registerReplies(
          ownerId: _owner,
          uid: _uid,
          replyKey: 'reply:R1',
          replyText: reply);
      expect(second.registered.length, 2);
      expect(second.readyCount, 0);
      expect(
          second.registered
              .every((r) => r.outcome == ShiraRegisterOutcome.duplicate),
          isTrue);
    });

    test('partially-invalid basket keeps valid lines, reports bad blocks',
        () async {
      final b = await _bridge();
      final reply =
          '${_block(offer: 'offer-A')}\n${_block(offer: 'offer-B', extra: ',"price":50')}';
      final batch = await b.registerReplies(
          ownerId: _owner,
          uid: _uid,
          replyKey: 'reply:R1',
          replyText: reply);
      expect(batch.hasCards, isTrue);
      expect(batch.registered.length, 1);
      expect(batch.failedBlocks, 1);
      expect(batch.errors.single, contains('forbidden_key:price'));
    });

    test('identical blocks inside one reply collapse to a single card',
        () async {
      final b = await _bridge();
      final batch = await b.registerReplies(
          ownerId: _owner,
          uid: _uid,
          replyKey: 'reply:R1',
          replyText: '${_block()}\n${_block()}');
      expect(batch.registered.length, 1);
      expect(batch.readyCount, 1);
    });

    test('reply without blocks registers nothing', () async {
      final b = await _bridge();
      final batch = await b.registerReplies(
          ownerId: _owner,
          uid: _uid,
          replyKey: 'reply:R1',
          replyText: 'نص عادي بلا بلوكات');
      expect(batch.hasCards, isFalse);
      expect(batch.failedBlocks, 0);
    });

    test('legacy single-block parser still rejects multi-block input',
        () async {
      final r =
          tryParseShiraActionBlock('${_block()}\n${_block(qty: 3)}');
      expect(r.isOk, isFalse);
      expect(r.error, 'ambiguous_multiple_blocks');
    });
  });

  group('batch apply-once across sellers', () {
    test('each approved line executes exactly once, then refuses',
        () async {
      final b = await _bridge();
      final batch = await b.registerReplies(
          ownerId: _owner,
          uid: _uid,
          replyKey: 'reply:R1',
          replyText:
              '${_block(offer: 'offer-A', seller: 'seller-S')}\n${_block(offer: 'offer-B', seller: 'seller-T', qty: 3)}');
      for (final reg in batch.registered) {
        final fp = reg.record.fingerprint;
        final begin = await b.beginExecute(
            fingerprint: fp, ownerId: _owner, uid: _uid, prevQty: 0);
        expect(begin.outcome, ShiraBeginOutcome.ok);
        b.release(fp);
        await b.settleAfterAttempt(
            fingerprint: fp,
            prevQty: 0,
            currentQty: reg.record.action.qty,
            concurrentChange: false);
        final retry = await b.beginExecute(
            fingerprint: fp, ownerId: _owner, uid: _uid, prevQty: 0);
        expect(retry.outcome, isNot(ShiraBeginOutcome.ok),
            reason: 'no second execution for $fp');
      }
    });
  });

  group('explicit rejection never touches the cart', () {
    test('pending -> cancelled; beginExecute refuses afterwards', () async {
      final b = await _bridge();
      final reg = await b.registerReply(
          ownerId: _owner,
          uid: _uid,
          replyKey: 'reply:R1',
          replyText: _block());
      final fp = reg!.record.fingerprint;
      final cancelled = await b.cancelProposal(
          fingerprint: fp, ownerId: _owner, uid: _uid);
      expect(cancelled!.status, ShiraCommandStatus.cancelled);
      final begin = await b.beginExecute(
          fingerprint: fp, ownerId: _owner, uid: _uid, prevQty: 0);
      expect(begin.outcome, ShiraBeginOutcome.notPending);
    });

    test('completed records and foreign identities are not cancellable',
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
      await b.settleAfterAttempt(
          fingerprint: fp,
          prevQty: 5,
          currentQty: 7,
          concurrentChange: false);
      expect(b.cached(fp)!.status, ShiraCommandStatus.completed);
      final noCancel = await b.cancelProposal(
          fingerprint: fp, ownerId: _owner, uid: _uid);
      expect(noCancel, isNull);
      expect(b.cached(fp)!.status, ShiraCommandStatus.completed);

      final reg2 = await b.registerReply(
          ownerId: _owner,
          uid: _uid,
          replyKey: 'reply:R2',
          replyText: _block(qty: 1));
      final fp2 = reg2!.record.fingerprint;
      final foreign = await b.cancelProposal(
          fingerprint: fp2, ownerId: _owner, uid: 'buyer-OTHER');
      expect(foreign, isNull);
      expect(b.cached(fp2)!.status, ShiraCommandStatus.pending);
      expect(await b.cancelProposal(
          fingerprint: 'missing', ownerId: _owner, uid: _uid), isNull);
    });

    test('pendingRecords lists only pending of the identity, oldest first',
        () async {
      final b = await _bridge();
      final t0 = DateTime(2026, 12, 10, 10, 0, 0);
      final t1 = DateTime(2026, 12, 10, 10, 0, 1);
      await b.registerReply(
          ownerId: _owner,
          uid: _uid,
          replyKey: 'reply:R1',
          replyText: _block(offer: 'offer-A'),
          at: t1);
      await b.registerReply(
          ownerId: _owner,
          uid: _uid,
          replyKey: 'reply:R2',
          replyText: _block(offer: 'offer-B'),
          at: t0);
      final mine = await b.pendingRecords(ownerId: _owner, uid: _uid);
      expect(mine.length, 2);
      expect(mine.first.createdAt, t0);
      final other =
          await b.pendingRecords(ownerId: _owner, uid: 'buyer-OTHER');
      expect(other, isEmpty);
      // Complete the first; it must drop out of pending.
      final fp = mine.first.fingerprint;
      await b.beginExecute(
          fingerprint: fp, ownerId: _owner, uid: _uid, prevQty: 0);
      b.release(fp);
      await b.settleAfterAttempt(
          fingerprint: fp,
          prevQty: 0,
          currentQty: mine.first.action.qty,
          concurrentChange: false);
      expect((await b.pendingRecords(ownerId: _owner, uid: _uid)).length, 1);
    });
  });

  group('draft continuity context (client-side trailer)', () {
    test('empty without ids; attaches both when present', () {
      expect(buildShiraContextTrailer(), isEmpty);
      expect(attachShiraContext('هات العروض'), 'هات العروض');
      final withConv = attachShiraContext('هات العروض',
          conversationId: 'c_buyer-9_123');
      expect(withConv, contains('[app-context'));
      expect(withConv, contains('conversationId="c_buyer-9_123"'));
      expect(withConv.startsWith('هات العروض'), isTrue);
      final full = attachShiraContext('',
          conversationId: 'c1', draftId: 'd_abc_xyz');
      expect(full, contains('conversationId="c1"'));
      expect(full, contains('draftId="d_abc_xyz"'));
    });

    test('strip removes the trailer, keeps user text', () {
      final withTrailer = attachShiraContext('زود الزيت',
          conversationId: 'c1', draftId: 'd_a_b');
      expect(withTrailer.contains('زود الزيت'), isTrue);
      expect(stripShiraContextTrailer(withTrailer), 'زود الزيت');
      expect(stripShiraContextTrailer('نص عادي'), 'نص عادي');
    });

    test('draftId capture from model prose', () {
      expect(
          extractDraftIdFromReply(
              'تم إنشاء المسودة draftId: "d_m12_abc34" بنجاح'),
          'd_m12_abc34');
      expect(extractDraftIdFromReply('draftId=d_x1_y2'), 'd_x1_y2');
      expect(extractDraftIdFromReply('لا يوجد معرف هنا'), isNull);
      expect(extractDraftIdFromReply('draftId: 123'), isNull);
    });

    test('server echo harvest beats prose parsing', () {
      final echo = harvestShiraDraftEcho({
        'draftId': 'd_live_9',
        'draftStatus': 'modified',
        'conversationId': 'c_buyer9_1',
      });
      expect(echo.isEmpty, isFalse);
      expect(echo.draftId, 'd_live_9');
      expect(echo.conversationId, 'c_buyer9_1');

      expect(harvestShiraDraftEcho(null).isEmpty, isTrue);
      expect(harvestShiraDraftEcho({}).isEmpty, isTrue);
      // Garbage never overwrites the persisted session.
      expect(harvestShiraDraftEcho({'draftId': 'oops'}).draftId, isNull);
      expect(
          harvestShiraDraftEcho(
              {'draftId': ' d_live_9 ', 'conversationId': '  '}).draftId,
          'd_live_9');
      expect(
          harvestShiraDraftEcho({'conversationId': '  '}).conversationId,
          isNull);
    });

    test('session serialization round-trip', () {
      final s = ShiraDraftSession(
          conversationId: 'c1', activeDraftId: 'd_a_b');
      expect(s.hasContext, isTrue);
      final back = ShiraDraftSession.fromJson(s.toJson());
      expect(back.conversationId, 'c1');
      expect(back.activeDraftId, 'd_a_b');
      expect(ShiraDraftSession().hasContext, isFalse);
      expect(
          ShiraDraftSession.fromJson(null).conversationId, isNull);
    });
  });

  group('effective price parity with the backend', () {
    Map<String, dynamic> doc({Object? unitOffer, Object? rootOffer}) => {
          'offerPrice': rootOffer,
          'units': [
            {'price': 100, 'offerPrice': unitOffer}
          ],
        };

    test('unit offer wins over root offer and list price', () {
      final eff = shiraEffectiveOfferPrice(
          docData: doc(unitOffer: 80, rootOffer: 90), unitIndex: 0);
      expect(eff.priceKnown, isTrue);
      expect(eff.price, 80);
      expect(eff.hasDiscount, isTrue);
      expect(eff.basePrice, 100);
    });

    test('root offer is the fallback, then list price', () {
      final root = shiraEffectiveOfferPrice(
          docData: doc(rootOffer: 90), unitIndex: 0);
      expect(root.price, 90);
      expect(root.hasDiscount, isTrue);
      final base = shiraEffectiveOfferPrice(docData: doc(), unitIndex: 0);
      expect(base.price, 100);
      expect(base.hasDiscount, isFalse);
    });

    test('unknown price fails closed; bad index fails closed', () {
      final noPrice = shiraEffectiveOfferPrice(
          docData: {
            'units': [
              {'price': 0}
            ]
          },
          unitIndex: 0);
      expect(noPrice.priceKnown, isFalse);
      expect(
          shiraEffectiveOfferPrice(docData: doc(), unitIndex: 5)
              .priceKnown,
          isFalse);
      expect(
          shiraEffectiveOfferPrice(
                  docData: {'units': 'nope'}, unitIndex: 0)
              .priceKnown,
          isFalse);
    });
  });
}
