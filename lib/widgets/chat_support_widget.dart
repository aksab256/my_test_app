import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:permission_handler/permission_handler.dart';
import 'package:record/record.dart';
import 'package:path_provider/path_provider.dart';
import 'package:http_parser/http_parser.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:provider/provider.dart';
import 'package:my_test_app/providers/buyer_data_provider.dart';
import 'package:my_test_app/providers/cart_provider.dart';
import 'package:my_test_app/services/shira_action_bridge.dart';
import 'package:my_test_app/services/shira_buyer_draft_context.dart';
import 'package:my_test_app/services/user_session.dart';
import 'package:shared_preferences/shared_preferences.dart';

class ChatSupportWidget extends StatefulWidget {
  final String uid;
  final String role;

  const ChatSupportWidget({
    Key? key,
    required this.uid,
    required this.role,
  }) : super(key: key);

  @override
  State<ChatSupportWidget> createState() => _ChatSupportWidgetState();
}

class _ChatSupportWidgetState extends State<ChatSupportWidget>
    with SingleTickerProviderStateMixin {
  final TextEditingController _messageController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  final List<Map<String, dynamic>> _messages = [];

  final AudioRecorder _audioRecorder = AudioRecorder();
  final AudioPlayer _audioPlayer = AudioPlayer();

  bool _isLoading = false;
  bool _isFetchingHistory = true;
  bool _isRecording = false;
  bool _isPlayingAudio = false;
  String? _currentlyPlayingUrl;
  String? _recordedAudioPath;

  // Shira Buyer Action Bridge: confirmable cart cards with app-side
  // idempotency (fingerprint log + single-flight + crash reconciliation).
  // Buyer-only. Never builds cart state — official CartProvider calls only.
  late final ShiraActionBridge _shiraBridge =
      ShiraActionBridge(const PrefsShiraActionStore());
  final Set<String> _shiraBusy = {};
  final Map<String, String> _shiraNotes = {};
  final Map<String, Map<String, dynamic>> _shiraFreshShown = {};

  // Shira Buyer draft continuity (client side, additive): a stable
  // conversationId is minted once per buyer uid and threaded inside every
  // outbound message so the stateless backend can keep working the SAME
  // server draft; a draftId echoed by the model is captured and re-threaded
  // on the next turn. Nothing here is shown to the user or saved to the
  // visible history — the trailer travels only in the HTTP request.
  String? _shiraConversationId;
  String? _shiraActiveDraftId;
  bool _shiraBatchBusy = false;

  String get _shiraCtxPrefsKey => 'shira_ctx_${widget.uid}';

  Future<void> _loadShiraDraftSession() async {
    if (widget.role != 'buyer') return;
    if (_shiraConversationId != null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_shiraCtxPrefsKey);
      Map<String, dynamic>? decoded;
      if (raw != null && raw.isNotEmpty) {
        final d = jsonDecode(raw);
        if (d is Map) decoded = Map<String, dynamic>.from(d);
      }
      final session = ShiraDraftSession.fromJson(decoded);
      _shiraConversationId = session.conversationId;
      _shiraActiveDraftId = session.activeDraftId;
    } catch (_) {}
    if ((_shiraConversationId ?? '').isEmpty) {
      _shiraConversationId =
          'c_${widget.uid}_${DateTime.now().millisecondsSinceEpoch}';
      await _saveShiraDraftSession();
    }
  }

  Future<void> _saveShiraDraftSession() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final session = ShiraDraftSession(
        conversationId: _shiraConversationId,
        activeDraftId: _shiraActiveDraftId,
      );
      await prefs.setString(
          _shiraCtxPrefsKey,
          '{"conversationId":${session.conversationId == null ? 'null' : '"${session.conversationId}"'}'
          ',"activeDraftId":${session.activeDraftId == null ? 'null' : '"${session.activeDraftId}"'}}');
    } catch (_) {}
  }

  // أنيميشن التأثير السحري لجيمناي
  late AnimationController _glowController;

  @override
  void initState() {
    super.initState();
    _initAudioPlayer();
    _fetchChatHistory();
    _reconcileBridge();
    _glowController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 4),
    )..repeat(reverse: true);
  }

  // تهيئة مشغل الصوت للردود الصوتية المباشرة من Gemini
  void _initAudioPlayer() {
    _audioPlayer.onPlayerStateChanged.listen((state) {
      if (mounted) {
        setState(() {
          _isPlayingAudio = (state == PlayerState.playing);
          if (state == PlayerState.completed || state == PlayerState.stopped) {
            _currentlyPlayingUrl = null;
          }
        });
      }
    });
  }

  // تحديد المسار الصحيح للمستخدم حسب نوع حسابه (Role)
  String _getUserCollection() {
    switch (widget.role) {
      case 'seller':
        return 'sellers';
      case 'consumer':
        return 'consumers';
      case 'sales_representative':
        return 'salesRep';
      case 'freelance_agent':
        return 'freeDrivers';
      case 'company_agent':
        return 'deliveryReps';
      case 'sales_supervisor':
      case 'delivery_supervisor':
      case 'sales_manager':
      case 'delivery_manager':
      case 'admin':
      case 'financial':
        return 'managers';
      case 'buyer':
      default:
        return 'users';
    }
  }

  // جلب آخر 15 رسالة فقط من سجل المحادثات
  Future<void> _fetchChatHistory() async {
    try {
      final collectionName = _getUserCollection();
      final snapshot = await FirebaseFirestore.instance
          .collection(collectionName)
          .doc(widget.uid)
          .collection('chats')
          .doc('shira_main')
          .collection('messages')
          .orderBy('timestamp', descending: true)
          .limit(15)
          .get();

      if (snapshot.docs.isNotEmpty) {
        final docs = snapshot.docs.reversed.toList();
        setState(() {
          for (var doc in docs) {
            final data = doc.data();
            _messages.add({
              "sender": data['sender'] ?? 'bot',
              "text": data['text'] ?? '',
              "isAudio": data['isAudio'] ?? false,
              "audioUrl": data['audioUrl'],
              "file": data['file'],
            });
          }
        });
        _scrollToBottom();
      }
    } catch (e) {
      debugPrint("Error fetching chat history: $e");
    } finally {
      if (mounted) {
        setState(() {
          _isFetchingHistory = false;
        });
      }
    }
  }

  // حفظ الرسالة في Firestore لضمان استرجاع التاريخ مستقبلاً
  Future<void> _saveMessageToFirestore({
    required String sender,
    required String text,
    bool isAudio = false,
    String? audioUrl,
    Map<String, dynamic>? file,
  }) async {
    try {
      final collectionName = _getUserCollection();
      await FirebaseFirestore.instance
          .collection(collectionName)
          .doc(widget.uid)
          .collection('chats')
          .doc('shira_main')
          .collection('messages')
          .add({
        "sender": sender,
        "text": text,
        "isAudio": isAudio,
        "audioUrl": audioUrl,
        "file": file,
        "timestamp": FieldValue.serverTimestamp(),
      });
    } catch (e) {
      debugPrint("Error saving message to Firestore: $e");
    }
  }

  // تشغيل أو إيقاف المقطع الصوتي القادم من Gemini TTS
  Future<void> _playGeminiAudio(String? url) async {
    if (url == null || url.isEmpty) return;

    if (_isPlayingAudio && _currentlyPlayingUrl == url) {
      await _audioPlayer.stop();
      setState(() {
        _isPlayingAudio = false;
        _currentlyPlayingUrl = null;
      });
    } else {
      await _audioPlayer.stop();
      setState(() {
        _currentlyPlayingUrl = url;
      });
      await _audioPlayer.play(UrlSource(url));
    }
  }

  @override
  void dispose() {
    _messageController.dispose();
    _scrollController.dispose();
    _audioRecorder.dispose();
    _audioPlayer.dispose();
    _glowController.dispose();
    super.dispose();
  }

  // التمرير لأسفل القائمة تلقائياً
  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOut,
        );
      }
    });
  }

  // --- إدارة الأذونات والتسجيل الصوتي وفق اشتراطات جوجل ---
  Future<void> _handleMicrophonePermissionAndRecord() async {
    if (_isRecording) {
      final path = await _audioRecorder.stop();
      setState(() {
        _isRecording = false;
        _recordedAudioPath = path;
      });
      return;
    }

    var status = await Permission.microphone.status;

    if (status.isDenied) {
      bool proceed = await _showPermissionDialog();
      if (!proceed) return;
      status = await Permission.microphone.request();
    }

    if (status.isPermanentlyDenied) {
      _showSettingsDialog();
      return;
    }

    if (status.isGranted) {
      if (await _audioRecorder.hasPermission()) {
        final Directory tempDir = await getTemporaryDirectory();
        final String filePath =
            '${tempDir.path}/shira_audio_${DateTime.now().millisecondsSinceEpoch}.m4a';

        await _audioRecorder.start(
          const RecordConfig(encoder: AudioEncoder.aacLc),
          path: filePath,
        );

        setState(() {
          _isRecording = true;
          _recordedAudioPath = null;
        });
      }
    }
  }

  Future<bool> _showPermissionDialog() async {
    return await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16)),
            title: const Text("إذن تسجيل الصوت",
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
            content: const Text(
              "نحتاج الوصول للميكروفون لتتمكن من إرسال الاستفسارات والرسائل الصوتية المباشرة لشيرا.",
              style: TextStyle(fontSize: 15),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text("إلغاء",
                    style: TextStyle(color: Colors.grey, fontSize: 15)),
              ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF1E88E5),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8)),
                ),
                onPressed: () => Navigator.pop(context, true),
                child: const Text("سماح",
                    style: TextStyle(color: Colors.white, fontSize: 15)),
              ),
            ],
          ),
        ) ??
        false;
  }

  void _showSettingsDialog() {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        shape:
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text("الميكروفون محظور",
            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
        content: const Text(
          "يبدو أنك رفضت الإذن بشكل دائم. يمكنك تفعيله يدويًا من إعدادات التطبيق للاستفادة من الميزة الصوتية.",
          style: TextStyle(fontSize: 15),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text("إلغاء",
                style: TextStyle(color: Colors.grey, fontSize: 15)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF1E88E5)),
            onPressed: () {
              Navigator.pop(context);
              openAppSettings();
            },
            child: const Text("الإعدادات",
                style: TextStyle(color: Colors.white, fontSize: 15)),
          ),
        ],
      ),
    );
  }

  // --- إرسال الرسائل (نص أو صوت) مع تأمين الاستلام ومعالجة الـ Timeout ---
  Future<void> _sendMessage() async {
    final textMessage = _messageController.text.trim();
    final hasAudio = _recordedAudioPath != null;

    if (textMessage.isEmpty && !hasAudio) return;

    final userMsgText = hasAudio ? "🎤 [رسالة صوتية]" : textMessage;

    setState(() {
      _messages.add({
        "sender": "user",
        "text": userMsgText,
        "isAudio": hasAudio,
        "audioPath": _recordedAudioPath,
      });
      _isLoading = true;
    });

    // حفظ رسالة المستخدم في الهيستوري
    _saveMessageToFirestore(
      sender: "user",
      text: userMsgText,
      isAudio: hasAudio,
    );

    // Draft continuity (buyer only): the context trailer travels ONLY in
    // the HTTP request — the visible bubble and saved history keep the
    // clean user text.
    await _loadShiraDraftSession();
    final outboundMessage = widget.role == 'buyer'
        ? attachShiraContext(textMessage,
            conversationId: _shiraConversationId,
            draftId: _shiraActiveDraftId)
        : textMessage;

    _messageController.clear();
    final audioToSend = _recordedAudioPath;
    setState(() {
      _recordedAudioPath = null;
    });

    _scrollToBottom();

    try {
      final url = Uri.parse("https://shirachat-tmfag3rhdq-uc.a.run.app");
      http.Response response;
final currentUser = FirebaseAuth.instance.currentUser;

if (currentUser == null) {
  setState(() {
    _messages.add({
      "sender": "bot",
      "text": "انتهت جلسة تسجيل الدخول، يرجى تسجيل الدخول مرة أخرى."
    });
  });
  return;
}

final idToken = await currentUser.getIdToken();

// موقع المشتري الفعّال (GPS الجلسة أولًا ثم العنوان الثابت) — يُرسل لشيرا
// لفلترة التوصيل الجغرافي بنفس قواعد التطبيق. يُتجاهل بصمت لغير المشتري.
double? shiraLat;
double? shiraLng;
if (widget.role == 'buyer') {
  try {
    final buyerProvider = Provider.of<BuyerDataProvider>(context, listen: false);
    shiraLat = buyerProvider.effectiveLat;
    shiraLng = buyerProvider.effectiveLng;
  } catch (_) {}
}

if (idToken == null || idToken.isEmpty) {
  setState(() {
    _messages.add({
      "sender": "bot",
      "text": "تعذر تأمين الاتصال بشيرا، يرجى تسجيل الدخول مرة أخرى."
    });
  });
  return;
}
      if (hasAudio) {
        var request = http.MultipartRequest("POST", url);
       request.headers.addAll({
  'Accept': 'application/json',
  'Authorization': 'Bearer $idToken',
});

        request.fields['uid'] = widget.uid;
        if (shiraLat != null && shiraLng != null) {
          request.fields['lat'] = shiraLat.toString();
          request.fields['lng'] = shiraLng.toString();
        }
        request.fields['role'] = widget.role;
        if (outboundMessage.isNotEmpty) {
          request.fields['message'] = outboundMessage;
          // P0-2 contract: top-level ids the server validates and echoes.
          // Old servers ignore unknown fields; the trailer stays as fallback.
          if (widget.role == 'buyer') {
            if ((_shiraConversationId ?? '').isNotEmpty) {
              request.fields['conversationId'] = _shiraConversationId!;
            }
            if ((_shiraActiveDraftId ?? '').isNotEmpty) {
              request.fields['draftId'] = _shiraActiveDraftId!;
            }
          }
        }

        final file = await http.MultipartFile.fromPath(
          'file',
          audioToSend!,
          contentType: MediaType('audio', 'm4a'),
        );
        request.files.add(file);

        var streamedResponse = await request.send().timeout(
          const Duration(seconds: 90),
          onTimeout: () {
            throw TimeoutException("استغرقت الاستجابة وقتاً أطول من المتوقع.");
          },
        );
        response = await http.Response.fromStream(streamedResponse);
      } else {
        response = await http.post(
          url,
          headers: {
  "Content-Type": "application/json",
  "Authorization": "Bearer $idToken",
},
          body: jsonEncode({
            "uid": widget.uid,
            if (shiraLat != null && shiraLng != null) "lat": shiraLat,
            if (shiraLng != null && shiraLat != null) "lng": shiraLng,
            "role": widget.role,
            // P0-2 contract: top-level ids the server validates and echoes.
            if (widget.role == 'buyer') "conversationId": _shiraConversationId,
            if (widget.role == 'buyer') "draftId": _shiraActiveDraftId,
            "message": outboundMessage,
          }),
        ).timeout(
          const Duration(seconds: 90),
          onTimeout: () {
            throw TimeoutException("استغرقت الاستجابة وقتاً أطول من المتوقع.");
          },
        );
      }

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);

        // تأمين وتصفية الاستجابة لمنع عرض نصوص الأخطاء الخام
        String reply = data["fullText"] ?? data["message"] ?? data["reply"] ?? "";
        // Shira action bridge: keep the raw reply for block parsing, strip
        // the machine block from user-visible text, bind card to replyId.
        final String rawReply = reply;
        final String? shiraReplyId =
            (data["replyId"] ?? data["reply_id"])?.toString();
        reply = rawReply
            .replaceAll(RegExp(r'```shira_action\s*[\s\S]*?```'), '')
            .trim();
        if (reply.isEmpty) {
          reply = rawReply.contains('shira_action')
              ? 'وصل اقتراح سلة جديد من شيرا — راجعه وأكّد قبل التنفيذ.'
              : 'تم استلام الطلب وبانتظار رد المساعد، يرجى المحاولة مرة أخرى.';
        }
        if (reply.isEmpty) {
          reply = "تم استلام الطلب وبانتظار رد المساعد، يرجى المحاولة مرة أخرى.";
        }

        final audioUrl = data["audioUrl"] ?? data["audio_url"];
        final fileData = data["file"];
        final List<Map<String, dynamic>> shiraCards =
            await _registerShiraCards(rawReply, shiraReplyId);
        final int shiraBadBlocks =
            shiraCards.isEmpty ? 0 : _shiraFailedBlocks(rawReply);

        // Draft continuity: capture a draftId echoed by the model so the
        // NEXT turn resumes the same server draft (client-side only —
        // never shown, never saved to the visible history).
        if (widget.role == 'buyer') {
          // P0-2 contract first: server-verified echo wins over prose parsing.
          final echo = harvestShiraDraftEcho(
              data is Map<String, dynamic> ? data : null);
          bool echoUpdated = false;
          if (echo.draftId != null &&
              echo.draftId != _shiraActiveDraftId) {
            _shiraActiveDraftId = echo.draftId;
            echoUpdated = true;
          }
          final echoedConv = echo.conversationId;
          if (echoedConv != null &&
              echoedConv.isNotEmpty &&
              echoedConv != _shiraConversationId) {
            _shiraConversationId = echoedConv;
            echoUpdated = true;
          }
          if (echoUpdated) await _saveShiraDraftSession();
          final capturedDraft =
              echoUpdated ? null : extractDraftIdFromReply(rawReply);
          if (capturedDraft != null && capturedDraft != _shiraActiveDraftId) {
            _shiraActiveDraftId = capturedDraft;
            await _saveShiraDraftSession();
          }
        }

        setState(() {
          _messages.add({
            "sender": "bot",
            "text": reply,
            "audioUrl": audioUrl,
            "file": fileData,
            "shiraCards": shiraCards,
            if (shiraBadBlocks > 0) "shiraBadBlocks": shiraBadBlocks,
          });
        });

        // حفظ رد الباك إند في الهيستوري
        _saveMessageToFirestore(
          sender: "bot",
          text: reply,
          audioUrl: audioUrl,
          file: fileData,
        );

        // تشغيل صوت Gemini TTS الأصلي القادم من الخادم فور استلامه
        if (audioUrl != null && audioUrl.toString().isNotEmpty) {
          _playGeminiAudio(audioUrl);
        }
      } else if (response.statusCode == 504) {
        setState(() {
          _messages.add({
            "sender": "bot",
            "text": "انتهت مهلة الاتصال بالخادم (504). جاري معالجة الطلب، يرجى إعادة المحاولة."
          });
        });
      } else {
        setState(() {
          _messages.add({
            "sender": "bot",
            "text": "حدث خطأ في الاتصال بالخادم (${response.statusCode})."
          });
        });
      }
    } catch (e) {
      setState(() {
        _messages.add({
          "sender": "bot",
          "text": "عذراً، حدث خطأ أثناء الاتصال: ${e is TimeoutException ? 'استغرقت الاستجابة وقتاً طويلاً' : 'تعذر الاتصال بالخادم'}"
        });
      });
    } finally {
      setState(() {
        _isLoading = false;
      });
      _scrollToBottom();
    }
  }

  @override
  Widget build(BuildContext context) {
    // زيادة المسافة العلوية لتقصير النافذة وإظهار جزء واضح من هيدر التطبيق الأصلي
    final topPadding = MediaQuery.of(context).size.height * 0.18;

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Scaffold(
        backgroundColor: Colors.black.withOpacity(0.4), // خلفية شبه شفافة لخلق انطباع Sheet
        body: Padding(
          padding: EdgeInsets.only(top: topPadding),
          child: Container(
            decoration: const BoxDecoration(
              color: Color(0xFF0F131C), // خلفية جيمناي المظلمة الفاخرة
              borderRadius: BorderRadius.only(
                topLeft: Radius.circular(28),
                topRight: Radius.circular(28),
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black54,
                  blurRadius: 25,
                  spreadRadius: 5,
                )
              ],
            ),
            child: ClipRRect(
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(28),
                topRight: Radius.circular(28),
              ),
              child: Stack(
                children: [
                  // خلفية إضاءة جيمناي المتدرجة الحركية (Gemini Mesh Glow Effect)
                  Positioned.fill(
                    child: AnimatedBuilder(
                      animation: _glowController,
                      builder: (context, child) {
                        return Container(
                          decoration: BoxDecoration(
                            gradient: RadialGradient(
                              center: Alignment(
                                0.7 * (1 - _glowController.value * 2),
                                -0.8,
                              ),
                              radius: 1.2,
                              colors: const [
                                Color(0x334285F4), // جوجل أزرق شفاف
                                Color(0x229B51E0), // بنفسجي متوهج
                                Color(0x000F131C), // دمج مع الخلفية
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),

                  Column(
                    children: [
                      // مقبض السحب وتكتيك الهيدر المزدوج
                      _buildHeader(context),

                      // منطقة المحادثات والأصناف
                      Expanded(
                        child: _isFetchingHistory
                            ? const Center(
                                child: CircularProgressIndicator(
                                  valueColor: AlwaysStoppedAnimation<Color>(
                                      Color(0xFF8AB4F8)),
                                ),
                              )
                            : _messages.isEmpty
                                ? _buildGeminiWelcomeState()
                                : ListView.builder(
                                    controller: _scrollController,
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 16, vertical: 12),
                                    itemCount: _messages.length,
                                    itemBuilder: (context, index) {
                                      final msg = _messages[index];
                                      final isUser = msg["sender"] == "user";
                                      return _buildMessageBubble(
                                        text: msg["text"],
                                        isUser: isUser,
                                        isAudio: msg["isAudio"] ?? false,
                                        audioUrl: msg["audioUrl"],
                                        fileData: msg["file"],
                                        shiraCards: _shiraCardsOf(msg),
                                        shiraBadBlocks:
                                            msg["shiraBadBlocks"] as int?,
                                      );
                                    },
                                  ),
                      ),

                      // ملخص مسودة شيرا (مشتري فقط) — معلّق + إجماليات حية.
                      _buildShiraDraftSummary(),

                      // مؤشر التحميل بتأثير توهج ذكي
                      if (_isLoading)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 10.0),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  valueColor: AlwaysStoppedAnimation<Color>(
                                      Color(0xFF8AB4F8)),
                                ),
                              ),
                              const SizedBox(width: 10),
                              ShaderMask(
                                shaderCallback: (bounds) => const LinearGradient(
                                  colors: [Color(0xFF8AB4F8), Color(0xFFC084FC)],
                                ).createShader(bounds),
                                child: const Text(
                                  "شيرا تفكر الآن...",
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 13,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              )
                            ],
                          ),
                        ),

                      // شريط الإدخال العائم الأنيق
                      _buildInputArea(),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  // هيدر بمقبض سحب علوي وأزرار تحكم متميزة
  Widget _buildHeader(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
      decoration: const BoxDecoration(
        border: Border(
          bottom: BorderSide(color: Color(0x1FA0AAB8), width: 0.8),
        ),
      ),
      child: Column(
        children: [
          // مقبض السحب العلوي (Sheet Handle Bar)
          Container(
            width: 38,
            height: 4.5,
            decoration: BoxDecoration(
              color: Colors.grey.shade600.withOpacity(0.5),
              borderRadius: BorderRadius.circular(10),
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              // آيكون الأيقونة النجمية لجيمناي
              AnimatedBuilder(
                animation: _glowController,
                builder: (context, child) {
                  return Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: LinearGradient(
                        colors: const [Color(0xFF1E88E5), Color(0xFF9C27B0)],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        transform: GradientRotation(_glowController.value * 6.28),
                      ),
                    ),
                    child: const Icon(Icons.auto_awesome, color: Colors.white, size: 20),
                  );
                },
              ),
              const SizedBox(width: 12),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: const [
                  Text(
                    "شيرا الذكية (Shira AI)",
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                      letterSpacing: 0.3,
                    ),
                  ),
                  Text(
                    "مساعد إدارة العهدة والاستفسارات",
                    style: TextStyle(color: Color(0xFF9AA0A6), fontSize: 11.5),
                  ),
                ],
              ),
              const Spacer(),
              // زر إغلاق شيك وأنيق للعودة للتطبيق
              IconButton(
                icon: const Icon(Icons.keyboard_arrow_down_rounded,
                    color: Color(0xFFE8EAED), size: 30),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // واجهة الترحيب الخاطفة عند فتح الشات لأول مرة (Gemini Intro)
  Widget _buildGeminiWelcomeState() {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            ShaderMask(
              shaderCallback: (bounds) => const LinearGradient(
                colors: [Color(0xFF4285F4), Color(0xFF9B51E0), Color(0xFFE91E63)],
              ).createShader(bounds),
              child: const Icon(Icons.auto_awesome, size: 56, color: Colors.white),
            ),
            const SizedBox(height: 16),
            ShaderMask(
              shaderCallback: (bounds) => const LinearGradient(
                colors: [Colors.white, Color(0xFFC8D6E5)],
              ).createShader(bounds),
              child: const Text(
                "أهلاً بك، أنا شيرا!",
                style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.bold,
                  color: Colors.white,
                ),
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              "كيف يمكنني مساعدتك في متابعة عهدتك أو الاستفسار عن المنتجات اليوم؟",
              textAlign: TextAlign.center,
              style: TextStyle(color: Color(0xFF9AA0A6), fontSize: 13.5, height: 1.5),
            ),
            const SizedBox(height: 24),
            // مقترحات نقر سريعة Quick Chips
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                _buildQuickActionChip("ما هي العروض المتاحة؟"),
                _buildQuickActionChip("استفسار عن الكاش باك"),
                _buildQuickActionChip("مراجعة حالة العهدة"),
              ],
            )
          ],
        ),
      ),
    );
  }

  Widget _buildQuickActionChip(String label) {
    return InkWell(
      onTap: () {
        _messageController.text = label;
        _sendMessage();
      },
      borderRadius: BorderRadius.circular(20),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: const Color(0xFF1E2330),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: const Color(0x28A0AAB8)),
        ),
        child: Text(
          label,
          style: const TextStyle(color: Color(0xFFE8EAED), fontSize: 12.5),
        ),
      ),
    );
  }

  /// Message-level Shira cards: the new "shiraCards" list (multi-item
  /// baskets, one card per proposed line) with fallback to the legacy
  /// singular keys for older in-memory entries.
  static List<Map<String, dynamic>> _shiraCardsOf(
      Map<String, dynamic> msg) {
    final raw = msg["shiraCards"];
    if (raw is List) {
      return raw
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .where((c) => c["shiraFp"] is String && c["shiraAction"] is Map)
          .toList();
    }
    final fp = msg["shiraFp"];
    final action = msg["shiraAction"];
    if (fp is String && action is Map) {
      return [
        {
          'shiraFp': fp,
          'shiraAction': Map<String, dynamic>.from(action),
          'shiraDup': msg["shiraDup"] == true,
        }
      ];
    }
    return const [];
  }

  /// Fingerprints of still-pending cards across visible messages — drives
  /// the draft summary strip and batch confirm.
  List<String> _shiraPendingFps() {
    final out = <String>[];
    for (final msg in _messages) {
      if (msg["sender"] == "user") continue;
      for (final card in _shiraCardsOf(msg)) {
        final fp = card['shiraFp'] as String?;
        if (fp == null || _shiraBusy.contains(fp)) continue;
        final record = _shiraBridge.cached(fp);
        if (record != null &&
            record.status == ShiraCommandStatus.pending) {
          out.add(fp);
        }
      }
    }
    return out;
  }

  /// Draft summary strip (buyer only): pending Shira proposals + live cart
  /// totals. Rebuilds on every setState AND on cart changes (via the cart
  /// below it listens through Provider), so add/remove/qty edits reflect
  /// immediately. Purely informational — applies nothing by itself.
  Widget _buildShiraDraftSummary() {
    if (widget.role != 'buyer') return const SizedBox.shrink();
    CartProvider? cart;
    try {
      cart = Provider.of<CartProvider>(context);
    } catch (_) {
      cart = null;
    }
    final pending = _shiraPendingFps();
    final lines = cart?.cartTotalQuantity ?? 0;
    final total = cart?.finalTotal ?? 0.0;
    if (pending.isEmpty && lines == 0) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 4, 16, 0),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFF141A28),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0x328AB4F8)),
      ),
      child: Row(
        children: [
          const Icon(Icons.shopping_basket_outlined,
              size: 16, color: Color(0xFF8AB4F8)),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'مسودة شيرا: ${pending.isEmpty ? 'لا مقترحات معلقة' : '${pending.length} بانتظار الموافقة'}'
              ' • السلة: $lines صنف / الإجمالي ${total.toStringAsFixed(2)}',
              style: const TextStyle(
                  color: Color(0xFFE8EAED), fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }

  /// Multi-card block: one confirmable card per proposed line (possibly
  /// across sellers) + a batch bar. Partially-invalid baskets still show
  /// their valid lines with a warning about the dropped blocks.
  Widget _buildShiraCardsBlock(
      List<Map<String, dynamic>> cards, int badBlocks) {
    final pendingFps = <String>[];
    for (final card in cards) {
      final fp = card['shiraFp'] as String?;
      if (fp == null) continue;
      final record = _shiraBridge.cached(fp);
      if (record != null &&
          record.status == ShiraCommandStatus.pending &&
          !(card['shiraDup'] == true)) {
        pendingFps.add(fp);
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (badBlocks > 0)
          const Padding(
            padding: EdgeInsets.only(bottom: 6),
            child: Text(
              'تنبيه: تجاهلنا بلوكًا غير صالح في نفس الرد — راجع الأصناف قبل التأكيد.',
              style: TextStyle(color: Color(0xFFFDD663), fontSize: 12),
            ),
          ),
        if (cards.length > 1)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Text(
              'اقتراح متعدد الأصناف (${cards.length}) — راجع كل سطر وأكّد.',
              style: const TextStyle(
                  color: Color(0xFF8AB4F8),
                  fontSize: 12,
                  fontWeight: FontWeight.bold),
            ),
          ),
        for (final card in cards)
          _buildShiraActionCard(
            card['shiraFp'] as String,
            Map<String, dynamic>.from(card['shiraAction'] as Map),
            card['shiraDup'] == true,
          ),
        if (pendingFps.length > 1)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Row(
              children: [
                Expanded(
                  child: ElevatedButton(
                    onPressed: _shiraBatchBusy
                        ? null
                        : () => _confirmAllShira(pendingFps),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF1E88E5),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8)),
                    ),
                    child: Text(
                        _shiraBatchBusy
                            ? 'جارٍ تنفيذ الكل...'
                            : 'تأكيد الكل (${pendingFps.length})',
                        style: const TextStyle(
                            color: Colors.white, fontSize: 13)),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton(
                    onPressed: _shiraBatchBusy
                        ? null
                        : () => _rejectAllShira(pendingFps),
                    style: OutlinedButton.styleFrom(
                      side: const BorderSide(color: Color(0xFFF28B82)),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8)),
                    ),
                    child: const Text('رفض الكل',
                        style: TextStyle(
                            color: Color(0xFFF28B82), fontSize: 13)),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  /// Batch confirm: each card is STILL gated individually (fresh-price gate
  /// + single-flight + persisted state). Already-executed or non-pending
  /// cards are skipped — every approved line applies exactly once.
  Future<void> _confirmAllShira(List<String> fps) async {
    if (_shiraBatchBusy) return;
    setState(() => _shiraBatchBusy = true);
    try {
      for (final fp in fps) {
        final record = _shiraBridge.cached(fp);
        if (record == null ||
            record.status != ShiraCommandStatus.pending) {
          continue;
        }
        await _confirmShiraAction(fp);
      }
    } finally {
      if (mounted) setState(() => _shiraBatchBusy = false);
    }
  }

  Future<void> _rejectAllShira(List<String> fps) async {
    for (final fp in fps) {
      await _rejectShiraCard(fp, silent: true);
    }
    if (mounted) setState(() {});
  }

  /// Explicit rejection: pending -> cancelled. The real cart is never
  /// touched — rejection only ever marks a proposal that never executed.
  Future<void> _rejectShiraCard(String fp, {bool silent = false}) async {
    if (_shiraBusy.contains(fp)) return;
    final record = _shiraBridge.cached(fp);
    if (record == null) return;
    final cancelled = await _shiraBridge.cancelProposal(
      fingerprint: fp,
      ownerId: _shiraOwnerId,
      uid: widget.uid,
    );
    if (!silent && mounted) {
      setState(() {
        _shiraNotes[fp] = cancelled != null
            ? 'تم رفض المقترح — لم تتغير السلة.'
            : 'لا يمكن الرفض (خارج الحالة القابلة للرفض).';
      });
    } else if (mounted) {
      setState(() {
        _shiraNotes[fp] = 'تم رفض المقترح — لم تتغير السلة.';
      });
    }
  }

  // تصميم فقاعة المحادثة المستقبلية
  Widget _buildMessageBubble({
    required String text,
    required bool isUser,
    bool isAudio = false,
    String? audioUrl,
    Map<String, dynamic>? fileData,
    List<Map<String, dynamic>>? shiraCards,
    int? shiraBadBlocks,
    // Legacy singular key retired — cards travel in shiraCards above.
  }) {
    final bool isThisPlaying = _isPlayingAudio && _currentlyPlayingUrl == audioUrl;

    return Align(
      alignment: isUser ? Alignment.centerLeft : Alignment.centerRight,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 6),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * 0.82,
        ),
        decoration: BoxDecoration(
          gradient: isUser
              ? const LinearGradient(
                  colors: [Color(0xFF2563EB), Color(0xFF1D4ED8)],
                )
              : null,
          color: isUser ? null : const Color(0xFF1E2330),
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(20),
            topRight: const Radius.circular(20),
            bottomLeft: Radius.circular(isUser ? 4 : 20),
            bottomRight: Radius.circular(isUser ? 20 : 4),
          ),
          border: isUser ? null : Border.all(color: const Color(0x1FA0AAB8)),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withOpacity(0.15),
              blurRadius: 6,
              offset: const Offset(0, 3),
            ),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isAudio) ...[
                  Icon(Icons.mic,
                      size: 18, color: isUser ? Colors.white : const Color(0xFF8AB4F8)),
                  const SizedBox(width: 6),
                ],
                Flexible(
                  child: SelectableText(
                    text,
                    style: TextStyle(
                      fontSize: 14.5,
                      height: 1.45,
                      color: isUser ? Colors.white : const Color(0xFFE8EAED),
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                ),
                if (!isUser && audioUrl != null && audioUrl.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  GestureDetector(
                    onTap: () => _playGeminiAudio(audioUrl),
                    child: Icon(
                      isThisPlaying ? Icons.stop_circle_rounded : Icons.play_circle_fill_rounded,
                      size: 24,
                      color: const Color(0xFF8AB4F8),
                    ),
                  ),
                ],
              ],
            ),
            if (shiraCards != null && shiraCards.isNotEmpty)
              _buildShiraCardsBlock(shiraCards, shiraBadBlocks ?? 0),
            if (fileData != null && fileData["url"] != null) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: const Color(0x1F8AB4F8),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.insert_drive_file, color: Color(0xFF8AB4F8), size: 18),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        fileData["name"] ?? "تحميل التقرير",
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.bold,
                          color: Color(0xFF8AB4F8),
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  // ============ Shira Buyer Action Bridge (buyer-only) ============
  String get _shiraOwnerId {
    final o = UserSession.ownerId;
    if (o != null && o.isNotEmpty) return o;
    return widget.uid;
  }

  Future<void> _reconcileBridge() async {
    if (widget.role != 'buyer') return;
    try {
      final moved = await _shiraBridge.reconcileAfterRestart();
      await _shiraBridge.invalidateOnIdentityChange(
        ownerId: _shiraOwnerId,
        uid: widget.uid,
      );
      if (moved.isNotEmpty && mounted) {
        setState(() {
          _messages.add({
            'sender': 'bot',
            'text':
                'تنبيه: وُجدت عملية سلة غير محسومة من الجلسة السابقة — لن تُنفَّذ تلقائيًا. راجع السلة الحالية قبل أي إجراء جديد.',
          });
        });
      }
    } catch (_) {}
  }

  // Multi-card registration (basket replies): every valid block becomes
  // one confirmable card; invalid blocks never drop the valid ones.
  // Legacy single-card shape is preserved per card ({shiraFp, shiraAction,
  // shiraDup}) inside the message-level "shiraCards" list.
  Future<List<Map<String, dynamic>>> _registerShiraCards(
      String rawReply, String? replyId) async {
    if (widget.role != 'buyer') return [];
    if (!rawReply.contains('shira_action')) return [];
    try {
      final key = shiraReplyKey(replyId: replyId, replyText: rawReply);
      final batch = await _shiraBridge.registerReplies(
        ownerId: _shiraOwnerId,
        uid: widget.uid,
        replyKey: key,
        replyText: rawReply,
      );
      if (!batch.hasCards) return [];
      await _shiraBridge.supersedeOlderPending(
        ownerId: _shiraOwnerId,
        uid: widget.uid,
        keepReplyKey: key,
      );
      if (mounted) setState(() {});
      return batch.registered
          .map((r) => {
                'shiraFp': r.record.fingerprint,
                'shiraAction': r.record.action.toJson(),
                'shiraDup': r.outcome == ShiraRegisterOutcome.duplicate,
              })
          .toList();
    } catch (_) {
      return [];
    }
  }

  int _shiraFailedBlocks(String rawReply) {
    if (widget.role != 'buyer') return 0;
    try {
      return tryParseShiraActionBlocks(rawReply).failedBlocks;
    } catch (_) {
      return 0;
    }
  }

  // Fresh official read — the ONLY price/stock source for execution.
  // Nothing is ever taken from the model block (ids only).
  Future<Map<String, dynamic>?> _readFreshOffer(
      String offerId, int unitIndex) async {
    try {
      if (offerId.startsWith('bundle:')) return null;
      final doc = await FirebaseFirestore.instance
          .collection('productOffers')
          .doc(offerId)
          .get();
      if (!doc.exists) return null;
      final data = doc.data()!;
      final units = (data['units'] as List?) ?? const [];
      if (unitIndex < 0 || unitIndex >= units.length) return null;
      final unit = Map<String, dynamic>.from(units[unitIndex] as Map);
      // Backend parity (buyerPricing.effectiveUnitPrice): unit.offerPrice
      // -> doc.offerPrice -> unit.price. The card AND the confirm call must
      // use the effective price, never a stale/higher list price.
      final eff = shiraEffectiveOfferPrice(docData: data, unitIndex: unitIndex);
      if (!eff.priceKnown) return null;
      return {
        'price': eff.price,
        'basePrice': eff.basePrice,
        'hasDiscount': eff.hasDiscount,
        'stock': (unit['availableStock'] as num?)?.toInt() ?? 0,
        'status': '${data['status'] ?? ''}',
        'name': '${data['productName'] ?? 'صنف'}',
        'unit': '${unit['unitName'] ?? ''}',
        'imageUrl': '${data['imageUrl'] ?? ''}',
        'sellerName': '${data['sellerName'] ?? ''}',
        'sellerId': '${data['sellerId'] ?? ''}',
      };
    } catch (_) {
      return null;
    }
  }

  int _shiraLineQty(CartProvider cart, String offerId, int unitIndex) {
    var sum = 0;
    for (final order in cart.sellersOrders.values) {
      for (final item in order.items) {
        if (!item.isGift &&
            item.offerId == offerId &&
            item.unitIndex == unitIndex) {
          sum += item.quantity;
        }
      }
    }
    return sum;
  }

  CartItem? _shiraFindLine(CartProvider cart, String offerId, int unitIndex) {
    for (final order in cart.sellersOrders.values) {
      for (final item in order.items) {
        if (!item.isGift &&
            item.offerId == offerId &&
            item.unitIndex == unitIndex) {
          return item;
        }
      }
    }
    return null;
  }

  // Official CartProvider calls ONLY — no parallel cart logic.
  Future<void> _runOfficialCartCall(CartProvider cart,
      ShiraCommandRecord record, Map<String, dynamic> fresh) async {
    final a = record.action;
    switch (a.type) {
      case ShiraActionType.add:
        double? lat;
        double? lng;
        try {
          final buyer = Provider.of<BuyerDataProvider>(context, listen: false);
          lat = buyer.effectiveLat;
          lng = buyer.effectiveLng;
        } catch (_) {}
        final sellerId = (fresh['sellerId'] as String).isNotEmpty
            ? fresh['sellerId'] as String
            : a.sellerId;
        await cart.addItemToCart(
          offerId: a.offerId,
          productId: a.productId,
          sellerId: sellerId,
          sellerName: fresh['sellerName'] as String,
          name: fresh['name'] as String,
          price: (fresh['price'] as num).toDouble(),
          unit: fresh['unit'] as String,
          unitIndex: a.unitIndex,
          quantityToAdd: a.qty,
          imageUrl: fresh['imageUrl'] as String,
          userRole: 'buyer',
          buyerLat: lat,
          buyerLng: lng,
        );
        break;
      case ShiraActionType.setQty:
        final line = _shiraFindLine(cart, a.offerId, a.unitIndex);
        if (line == null) throw Exception('السطر غير موجود في السلة');
        final delta = a.qty - line.quantity;
        if (delta == 0) return;
        if (a.qty <= 0) {
          await cart.removeItem(line, 'buyer');
          break;
        }
        await cart.changeQty(line, delta, 'buyer');
        // changeQty refuses silently outside limits — verify, never assume.
        final check = _shiraFindLine(cart, a.offerId, a.unitIndex);
        if (check == null || check.quantity != a.qty) {
          throw Exception('تعذّر ضبط الكمية المطلوبة (خارج الحدود المتاحة)');
        }
        break;
      case ShiraActionType.remove:
        final line = _shiraFindLine(cart, a.offerId, a.unitIndex);
        if (line == null) return;
        await cart.removeItem(line, 'buyer');
        break;
      case ShiraActionType.show:
        return;
    }
  }

  Future<void> _confirmShiraAction(String fp) async {
    if (_shiraBusy.contains(fp)) return; // double-press guard
    final record = _shiraBridge.cached(fp);
    if (record == null) return;
    if (record.action.type == ShiraActionType.show) {
      setState(() {
        _shiraNotes[fp] = 'افتح سلة المشتريات من التطبيق لمراجعة الأصناف.';
      });
      return;
    }
    setState(() => _shiraBusy.add(fp));
    try {
      final cart = Provider.of<CartProvider>(context, listen: false);
      final prevQty = _shiraLineQty(
          cart, record.action.offerId, record.action.unitIndex);

      // Fresh read at confirm moment — price/stock from server only.
      final fresh = await _readFreshOffer(
          record.action.offerId, record.action.unitIndex);
      if (fresh == null ||
          '${fresh['status']}' != 'active' ||
          (fresh['price'] as num).toDouble() <= 0) {
        setState(() {
          _shiraNotes[fp] = 'العرض غير متاح حاليًا — لم يتم أي تنفيذ.';
        });
        return;
      }
      final shown = _shiraFreshShown[fp];
      if (shown != null) {
        final gate = checkFreshSnapshot(
          displayedPrice: (shown['price'] as num).toDouble(),
          displayedStock: (shown['stock'] as num).toInt(),
          freshPrice: (fresh['price'] as num).toDouble(),
          freshStock: (fresh['stock'] as num).toInt(),
          available: true,
        );
        if (gate != FreshCheckOutcome.ok) {
          setState(() {
            _shiraFreshShown[fp] = {
              'price': (fresh['price'] as num).toDouble(),
              'stock': (fresh['stock'] as num).toInt(),
            };
            _shiraNotes[fp] = gate == FreshCheckOutcome.unavailable
                ? 'العرض أصبح غير متاح — لم يتم أي تنفيذ.'
                : 'تغيّر السعر أو المخزون قبل التأكيد — راجع الأرقام الجديدة وأكّد مجددًا.';
          });
          return;
        }
      } else {
        _shiraFreshShown[fp] = {
          'price': (fresh['price'] as num).toDouble(),
          'stock': (fresh['stock'] as num).toInt(),
        };
      }

      // Persist `executing` BEFORE the official cart call.
      final begin = await _shiraBridge.beginExecute(
        fingerprint: fp,
        ownerId: _shiraOwnerId,
        uid: widget.uid,
        prevQty: prevQty,
      );
      if (begin.outcome != ShiraBeginOutcome.ok) {
        setState(() {
          _shiraNotes[fp] = begin.outcome == ShiraBeginOutcome.identityChanged
              ? 'تبدّلت الجلسة/الحساب — أُلغيت العملية.'
              : 'هذه العملية خارج الحالة القابلة للتنفيذ (مكررة أو محسومة).';
        });
        return;
      }
      try {
        await _runOfficialCartCall(cart, record, fresh);
        final afterQty = _shiraLineQty(
            cart, record.action.offerId, record.action.unitIndex);
        final settled = await _shiraBridge.settleAfterAttempt(
          fingerprint: fp,
          prevQty: prevQty,
          currentQty: afterQty,
          concurrentChange: false,
        );
        setState(() {
          _shiraNotes[fp] =
              settled?.status == ShiraCommandStatus.completed
                  ? 'تمت الإضافة إلى السلة بنجاح.'
                  : 'نتيجة غير متوقعة — راجع السلة.';
        });
      } catch (e) {
        // Official call threw: prove no-op via qty, else `unknown`.
        var afterQty = prevQty;
        try {
          afterQty = _shiraLineQty(
              cart, record.action.offerId, record.action.unitIndex);
        } catch (_) {}
        final settled = await _shiraBridge.settleAfterAttempt(
          fingerprint: fp,
          prevQty: prevQty,
          currentQty: afterQty,
          concurrentChange: false,
          error: e,
        );
        setState(() {
          _shiraNotes[fp] =
              settled?.status == ShiraCommandStatus.failed
                  ? 'تعذّر التنفيذ: ${'$e'.length > 100 ? '$e'.substring(0, 100) : '$e'}'
                  : 'عملية غير محسومة بعد خطأ — لن تُعاد تلقائيًا. راجع السلة.';
        });
      } finally {
        _shiraBridge.release(fp);
      }
    } finally {
      if (mounted) setState(() => _shiraBusy.remove(fp));
    }
  }

  Future<void> _resolveUnknownShira(String fp) async {
    if (_shiraBusy.contains(fp)) return;
    final record = _shiraBridge.cached(fp);
    if (record == null) return;
    setState(() => _shiraBusy.add(fp));
    try {
      final cart = Provider.of<CartProvider>(context, listen: false);
      final current = _shiraLineQty(
          cart, record.action.offerId, record.action.unitIndex);
      // Manual check only — NEVER re-adds.
      final res = await _shiraBridge.resolveUnknown(
        fingerprint: fp,
        currentQty: current,
        concurrentChange: false,
      );
      setState(() {
        _shiraNotes[fp] = res?.status == ShiraCommandStatus.completed
            ? 'تم التحقق: العملية كانت ناجحة.'
            : res?.status == ShiraCommandStatus.failed
                ? 'تم التحقق: لم تتم أي إضافة.'
                : 'لا يمكن الجزم بالنتيجة — تبقى غير محسومة ولا إعادة تلقائية.';
      });
    } finally {
      if (mounted) setState(() => _shiraBusy.remove(fp));
    }
  }

  String _shiraTitle(Map<String, dynamic> actionJson) {
    final t = '${actionJson['action'] ?? ''}';
    final qty = actionJson['qty'] ?? '';
    switch (t) {
      case 'cart.add':
        return 'إضافة إلى السلة × $qty';
      case 'cart.setQty':
        return 'ضبط الكمية إلى $qty';
      case 'cart.remove':
        return 'حذف من السلة';
      case 'cart.show':
        return 'عرض السلة';
      default:
        return 'اقتراح سلة';
    }
  }

  Widget _buildShiraActionCard(
      String fp, Map<String, dynamic> actionJson, bool dup) {
    final record = _shiraBridge.cached(fp);
    final status = record?.status;
    final busy = _shiraBusy.contains(fp);
    final note = _shiraNotes[fp];
    final offerId = '${actionJson['offerId'] ?? ''}';
    final unitIndex =
        int.tryParse('${actionJson['unitIndex'] ?? -1}') ?? -1;

    Widget body;
    if (dup) {
      body = const Text(
        'تمت معالجة هذا الاقتراح مسبقًا — مرفوض كمكرر.',
        style: TextStyle(color: Color(0xFF9AA0A6), fontSize: 12.5),
      );
    } else if (status == ShiraCommandStatus.completed) {
      body = const Text(
        'تم التنفيذ بنجاح.',
        style: TextStyle(
            color: Color(0xFF81C995),
            fontSize: 12.5,
            fontWeight: FontWeight.bold),
      );
    } else if (status == ShiraCommandStatus.failed) {
      body = const Text(
        'فشل التنفيذ — لم تتغير السلة.',
        style: TextStyle(color: Color(0xFFF28B82), fontSize: 12.5),
      );
    } else if (status == ShiraCommandStatus.unknown) {
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'عملية غير محسومة — لن تُعاد تلقائيًا. راجع السلة الحالية.',
            style: TextStyle(
                color: Color(0xFFFDD663),
                fontSize: 12.5,
                fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          ElevatedButton(
            onPressed: busy ? null : () => _resolveUnknownShira(fp),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF33394A),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8)),
            ),
            child: const Text('تحقق من النتيجة',
                style: TextStyle(color: Colors.white, fontSize: 12.5)),
          ),
        ],
      );
    } else if (status == ShiraCommandStatus.superseded) {
      body = const Text(
        'حلّ محلّ هذا الاقتراح رد أحدث من شيرا.',
        style: TextStyle(color: Color(0xFF9AA0A6), fontSize: 12.5),
      );
    } else if (status == ShiraCommandStatus.cancelled) {
      body = const Text(
        'أُلغيت العملية (تبدّل الحساب أو الجلسة).',
        style: TextStyle(color: Color(0xFF9AA0A6), fontSize: 12.5),
      );
    } else if (busy || status == ShiraCommandStatus.executing) {
      body = const Row(
        children: [
          SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          SizedBox(width: 8),
          Text('جارٍ التنفيذ...',
              style: TextStyle(color: Colors.white, fontSize: 12.5)),
        ],
      );
    } else {
      // pending (default): fresh-gated confirm card.
      body = FutureBuilder<Map<String, dynamic>?>(
        future: _readFreshOffer(offerId, unitIndex),
        builder: (context, snap) {
          if (snap.connectionState == ConnectionState.waiting) {
            return const Text('جاري جلب السعر والمخزون الحاليين...',
                style: TextStyle(color: Color(0xFF9AA0A6), fontSize: 12.5));
          }
          final fresh = snap.data;
          if (fresh == null ||
              '${fresh['status']}' != 'active' ||
              (fresh['price'] as num).toDouble() <= 0) {
            return const Text(
              'العرض غير متاح حاليًا — لا يمكن التنفيذ.',
              style: TextStyle(color: Color(0xFFF28B82), fontSize: 12.5),
            );
          }
          final shown = _shiraFreshShown[fp];
          if (shown == null) {
            _shiraFreshShown[fp] = {
              'price': (fresh['price'] as num).toDouble(),
              'stock': (fresh['stock'] as num).toInt(),
            };
          }
          final hasDiscount = fresh['hasDiscount'] == true;
          final basePrice = fresh['basePrice'];
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${fresh['name']} • ${fresh['unit']} • السعر الحالي: ${fresh['price']}'
                '${hasDiscount && basePrice != null ? ' (بدل $basePrice)' : ''} • المتاح: ${fresh['stock']}',
                style: const TextStyle(
                    color: Color(0xFFE8EAED), fontSize: 12.5, height: 1.5),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: ElevatedButton(
                      onPressed:
                          busy ? null : () => _confirmShiraAction(fp),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF1E88E5),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8)),
                      ),
                      child: const Text('تأكيد التنفيذ',
                          style: TextStyle(
                              color: Colors.white, fontSize: 13)),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton(
                      onPressed: busy ? null : () => _rejectShiraCard(fp),
                      style: OutlinedButton.styleFrom(
                        side: const BorderSide(color: Color(0xFFF28B82)),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8)),
                      ),
                      child: const Text('رفض',
                          style: TextStyle(
                              color: Color(0xFFF28B82), fontSize: 13)),
                    ),
                  ),
                ],
              ),
            ],
          );
        },
      );
    }

    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0xFF141A28),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0x328AB4F8)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.shopping_cart_outlined,
                  size: 16, color: Color(0xFF8AB4F8)),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  _shiraTitle(actionJson),
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      fontWeight: FontWeight.bold),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          body,
          if (note != null && note.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(note,
                style: const TextStyle(
                    color: Color(0xFF9AA0A6), fontSize: 12)),
          ],
        ],
      ),
    );
  }

  // تصميم منطقة الإدخال السفلية العائمة بأسلوب جيمناي الحديث
  Widget _buildInputArea() {
    final bool hasText = _messageController.text.trim().isNotEmpty;
    final bool hasAudioReady = _recordedAudioPath != null;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: const BoxDecoration(
        color: Color(0xFF0F131C),
      ),
      child: SafeArea(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: const Color(0xFF1E2330),
            borderRadius: BorderRadius.circular(28),
            border: Border.all(color: const Color(0x28A0AAB8)),
          ),
          child: Row(
            children: [
              // زر الميكروفون
              GestureDetector(
                onTap: _handleMicrophonePermissionAndRecord,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 250),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: _isRecording ? Colors.red.withOpacity(0.2) : Colors.transparent,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    _isRecording ? Icons.stop_circle : Icons.mic_rounded,
                    color: _isRecording ? Colors.redAccent : const Color(0xFF8AB4F8),
                    size: 24,
                  ),
                ),
              ),
              const SizedBox(width: 4),

              // حقل النص أو حالة التسجيل
              Expanded(
                child: _isRecording
                    ? Row(
                        children: const [
                          Icon(Icons.fiber_manual_record, color: Colors.redAccent, size: 12),
                          SizedBox(width: 8),
                          Text(
                            "جاري تسجيل الصوت...",
                            style: TextStyle(
                              color: Colors.redAccent,
                              fontSize: 13.5,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      )
                    : hasAudioReady
                        ? Row(
                            children: [
                              const Icon(Icons.audio_file, color: Color(0xFF8AB4F8), size: 18),
                              const SizedBox(width: 6),
                              const Expanded(
                                child: Text(
                                  "صوت جاهز للإرسال",
                                  style: TextStyle(fontSize: 13.5, color: Colors.white),
                                ),
                              ),
                              IconButton(
                                icon: const Icon(Icons.close, size: 18, color: Colors.grey),
                                onPressed: () {
                                  setState(() {
                                    _recordedAudioPath = null;
                                  });
                                },
                              ),
                            ],
                          )
                        : TextField(
                            controller: _messageController,
                            onChanged: (_) => setState(() {}),
                            style: const TextStyle(fontSize: 14.5, color: Colors.white),
                            decoration: const InputDecoration(
                              hintText: "اسأل شيرا أي شيء...",
                              hintStyle: TextStyle(color: Color(0xFF9AA0A6), fontSize: 13.5),
                              border: InputBorder.none,
                            ),
                          ),
              ),

              const SizedBox(width: 6),

              // زر الإرسال المتوهج
              InkWell(
                onTap: (hasText || hasAudioReady) && !_isLoading ? _sendMessage : null,
                borderRadius: BorderRadius.circular(24),
                child: Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: (hasText || hasAudioReady) && !_isLoading
                        ? const LinearGradient(
                            colors: [Color(0xFF4285F4), Color(0xFF9B51E0)],
                          )
                        : null,
                    color: (hasText || hasAudioReady) && !_isLoading
                        ? null
                        : const Color(0xFF2D323F),
                  ),
                  child: const Icon(Icons.send_rounded, color: Colors.white, size: 18),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}