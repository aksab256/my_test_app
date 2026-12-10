// Shira Buyer — draft conversation context (client side, additive).
//
// WHAT THIS IS: the shiraChat HTTP contract carries only
// uid/role/message/lat/lng upstream and returns no draftId/conversationId.
// The backend is stateless across turns (history is write-only), so the app
// threads continuity INSIDE the message text the backend already forwards
// verbatim into the model prompt. The model already understands
// draftId/conversationId (buyer tool schemas accept both), so a machine
// trailer lets it resume the same server-side draft instead of starting
// over. No backend change is involved: unknown JSON fields would be dropped
// by the server, therefore the trailer travels in `message`.
//
// Price rule mirror: backend effectiveUnitPrice precedence is
// unit.offerPrice -> doc.offerPrice -> unit.price. The app's fresh read must
// use the same precedence or it displays (and seeds the cart with) a higher
// price than the backend charges.
//
// Nothing here touches orders/checkout/payment. Pure Dart: no Flutter,
// no Firebase — fully unit-testable.
library;

/// Machine trailer appended to the OUTBOUND user message only (never saved
/// to the visible chat history, never shown to the user).
/// Omitted entirely when both ids are null/empty.
String buildShiraContextTrailer({String? conversationId, String? draftId}) {
  final parts = <String>[];
  final conv = (conversationId ?? '').trim();
  final draft = (draftId ?? '').trim();
  if (conv.isNotEmpty) parts.add('conversationId="$conv"');
  if (draft.isNotEmpty) parts.add('draftId="$draft"');
  if (parts.isEmpty) return '';
  return '\n\n[app-context ${parts.join(' ')}]';
}

/// Attaches the trailer to an outbound message. Returns the user text
/// unchanged when there is nothing to thread (first run without context).
String attachShiraContext(String userText,
    {String? conversationId, String? draftId}) {
  final trailer =
      buildShiraContextTrailer(conversationId: conversationId, draftId: draftId);
  if (trailer.isEmpty) return userText;
  if (userText.trim().isEmpty) return trailer.trimLeft();
  return '$userText$trailer';
}

/// Removes a previously attached trailer (idempotent).
String stripShiraContextTrailer(String message) {
  return message
      .replaceAll(
          RegExp(r'\n*\[app-context[^\]]*\]'), '')
      .trimRight();
}

/// Best-effort capture of a draftId the model echoes in prose, e.g.
/// `draftId: "d_lx2_abc123"`. Returns null when absent. The app re-threads a
/// captured id on the NEXT turn so the model can draftGet instead of
/// drafting anew. A missing echo simply means "no capture" — never an error.
String? extractDraftIdFromReply(String replyText) {
  final m = RegExp(
          'draftId\\s*[:=]\\s*["\']?(d_[A-Za-z0-9]+_[A-Za-z0-9]+)["\']?')
      .firstMatch(replyText);
  if (m == null) return null;
  return m.group(1);
}

/// Server-verified draft echo (P0-2 contract): the backend echoes top-level
/// `{draftId, draftStatus, conversationId?}` in the JSON reply. Prefer this
/// over prose parsing — it passed server ownership/expiry/status checks.
/// Prose capture stays only as fallback for pre-contract servers.
/// Returns the ids to persist (null = keep current, never an error).
class ShiraDraftEcho {
  final String? draftId;
  final String? conversationId;
  const ShiraDraftEcho({this.draftId, this.conversationId});
  bool get isEmpty => draftId == null && conversationId == null;
}

bool _looksLikeDraftId(String? v) {
  if (v == null) return false;
  final t = v.trim();
  return t.startsWith('d_') && t.length >= 4 && t.length <= 64;
}

bool _looksLikeConversationId(String? v) {
  if (v == null) return false;
  final t = v.trim();
  return t.startsWith('c_') && t.length >= 4 && t.length <= 128;
}

ShiraDraftEcho harvestShiraDraftEcho(Map<String, dynamic>? json) {
  if (json == null) return const ShiraDraftEcho();
  final d = json['draftId']?.toString();
  final c = json['conversationId']?.toString();
  return ShiraDraftEcho(
    draftId: _looksLikeDraftId(d) ? d!.trim() : null,
    conversationId: _looksLikeConversationId(c) ? c!.trim() : null,
  );
}

/// Backend `effectiveUnitPrice` precedence, mirrored client-side:
/// unit.offerPrice -> doc.offerPrice -> unit.price.
/// `priceKnown` is false when no positive price exists anywhere (fail-closed,
/// same as the backend: unknown price never executes).
class ShiraEffectivePrice {
  final double? price;
  final double? basePrice;
  final bool hasDiscount;
  final bool priceKnown;

  const ShiraEffectivePrice({
    this.price,
    this.basePrice,
    this.hasDiscount = false,
    this.priceKnown = false,
  });
}

double? _positiveNum(dynamic v) {
  final n = v is num ? v.toDouble() : double.tryParse('$v');
  if (n == null || n.isNaN || n <= 0) return null;
  return n;
}

ShiraEffectivePrice shiraEffectiveOfferPrice({
  required Map<String, dynamic> docData,
  required int unitIndex,
}) {
  const unknown = ShiraEffectivePrice();
  final units = docData['units'];
  if (units is! List || unitIndex < 0 || unitIndex >= units.length) {
    return unknown;
  }
  final unit = units[unitIndex];
  if (unit is! Map) return unknown;
  final base = _positiveNum(unit['price']);
  final unitOffer = _positiveNum(unit['offerPrice']);
  if (unitOffer != null) {
    return ShiraEffectivePrice(
      price: unitOffer,
      basePrice: base,
      hasDiscount: base != null && unitOffer < base,
      priceKnown: true,
    );
  }
  final rootOffer = _positiveNum(docData['offerPrice']);
  if (rootOffer != null) {
    return ShiraEffectivePrice(
      price: rootOffer,
      basePrice: base,
      hasDiscount: base != null && rootOffer < base,
      priceKnown: true,
    );
  }
  if (base != null) {
    return ShiraEffectivePrice(
        price: base, basePrice: base, hasDiscount: false, priceKnown: true);
  }
  return unknown;
}

/// In-memory draft session for one buyer identity. Persistence (prefs key
/// `shira_ctx_<uid>`) is owned by the widget; this object is pure state +
/// serialization so it stays unit-testable without plugins.
class ShiraDraftSession {
  String? conversationId;
  String? activeDraftId;

  ShiraDraftSession({this.conversationId, this.activeDraftId});

  bool get hasContext =>
      (conversationId ?? '').trim().isNotEmpty ||
      (activeDraftId ?? '').trim().isNotEmpty;

  Map<String, dynamic> toJson() => {
        'conversationId': conversationId,
        'activeDraftId': activeDraftId,
      };

  static ShiraDraftSession fromJson(Map<String, dynamic>? json) {
    if (json == null) return ShiraDraftSession();
    return ShiraDraftSession(
      conversationId: json['conversationId']?.toString(),
      activeDraftId: json['activeDraftId']?.toString(),
    );
  }
}
