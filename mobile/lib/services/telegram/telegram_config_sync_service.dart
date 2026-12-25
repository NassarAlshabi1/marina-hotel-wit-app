import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../../utils/debug_log.dart';
import '../../utils/env.dart';
import '../../utils/safe_prefs.dart';
import '../cloudflare_config.dart';
import '../resilient_http_client.dart';
import 'telegram_config.dart';

/// نتيجة محاولة جلب/رفع إعداد Telegram من المسار المحمي.
enum TelegramConfigSyncResult {
  /// سبق إتمام الجلب/الرفع لهذا التثبيت والحساب — لا طلب جديد.
  alreadyDone,

  /// جُلب الإعداد من الخادم وحُفظ محلياً.
  fetched,

  /// لا إعداد خادمي بعد — المدير يرى حوار الإدخال الأول.
  notConfigured,

  /// رُفع إعداد محلي معلّق إلى الخادم بنجاح.
  uploadedPending,

  /// فشل شبكة/خادم — يعاد لاحقاً دون منع العمل دون اتصال.
  retryLater,
}

/// مزامنة إعداد Telegram عبر مسار محمي منفصل عن المزامنة العامة.
///
/// العقد مع Worker:
/// - `GET /api/telegram-config`
///   ← `{configured: bool, botToken?: string, chatId?: string}`
/// - `PUT /api/telegram-config` بجسم `{botToken, chatId}`
///   ← `{configured: true}`
/// - `DELETE /api/telegram-config` ← `{configured: false}`
///
/// التوكن لا يدخل pull العام ولا outbox ولا logs أبداً: يُطلب مرة
/// واحدة لكل تثبيت/حساب بعد الدخول (كل الأدوار، حتى يعمل الإرسال
/// والتقرير تلقائياً)، ويُحفظ في SecureStorage وChat ID محلياً.
/// العرض والتعديل والحذف وحوار الإدخال الأول للمدير فقط في الواجهة؛
/// الرفع والحذف لا يستدعيهما إلا مسار المدير.
///
/// علامة الإتمام تُختم فقط بعد جلب ناجح أو رفع ناجح أو وجود إعداد
/// محلي مكتمل بلا رفع معلّق. غياب الإعداد الخادمي أو فشل الشبكة
/// لا يختمها، فتُعاد المحاولة في تشغيل لاحق دون منع الأوفلاين.
class TelegramConfigSyncService {
  TelegramConfigSyncService({
    http.Client? client,
    Future<String?> Function()? tokenProvider,
    String Function()? baseUrlProvider,
    Duration tokenWait = const Duration(seconds: 30),
  }) : _client = client,
       _tokenProvider = tokenProvider,
       _baseUrlProvider = baseUrlProvider,
       _tokenWait = tokenWait;

  static final TelegramConfigSyncService instance = TelegramConfigSyncService();

  static const String configPath = '/api/telegram-config';
  static const String _doneKeyPrefix = 'telegram_config_sync_done_';
  static const String _pendingKeyPrefix = 'telegram_config_sync_pending_';

  final http.Client? _client;
  final Future<String?> Function()? _tokenProvider;
  final String Function()? _baseUrlProvider;
  final Duration _tokenWait;
  http.Client? _defaultClient;

  http.Client get _http =>
      _client ??
      (_defaultClient ??= createResilientHttpClient(
        timeout: const Duration(seconds: 20),
      ));

  String get _baseUrl =>
      (_baseUrlProvider?.call() ?? CloudflareConfig.workerUrl).replaceAll(
        RegExp(r'/+$'),
        '',
      );

  /// مفتاح علامة مرة-واحدة لكل تثبيت/حساب.
  static String accountKeyFor({
    required bool isManager,
    String? cloudUserId,
    String? username,
  }) {
    final cloud = cloudUserId?.trim() ?? '';
    if (cloud.isNotEmpty) return cloud;
    final name = username?.trim() ?? '';
    if (name.isNotEmpty) return name;
    return isManager ? 'local-manager' : 'local-user';
  }

  Future<bool> _isDone(String accountKey) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.safeBoolOrNull('$_doneKeyPrefix$accountKey') ?? false;
  }

  Future<void> _markDone(String accountKey) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('$_doneKeyPrefix$accountKey', true);
    await prefs.remove('$_pendingKeyPrefix$accountKey');
  }

  Future<String?> _pendingAction(String accountKey) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.safeString('$_pendingKeyPrefix$accountKey');
  }

  Future<void> _setPending(String accountKey, String? action) async {
    final prefs = await SharedPreferences.getInstance();
    if (action == null) {
      await prefs.remove('$_pendingKeyPrefix$accountKey');
    } else {
      await prefs.setString('$_pendingKeyPrefix$accountKey', action);
    }
  }

  /// توكن جلسة المزامنة — ينتظر تهيئتها بعد الدخول دون حجب الواجهة
  /// (المستدعي يشغّله في الخلفية). لا يُسجَّل التوكن أبداً.
  Future<String?> _syncToken() async {
    final deadline = DateTime.now().add(_tokenWait);
    while (true) {
      final token = _tokenProvider != null
          ? await _tokenProvider()
          : Env.cloudflareAuthToken;
      if (token != null && token.trim().isNotEmpty) return token.trim();
      if (!DateTime.now().isBefore(deadline)) return null;
      await Future<void>.delayed(const Duration(seconds: 2));
    }
  }

  Map<String, String> _headers(String token) => {
    'Authorization': 'Bearer $token',
    'Content-Type': 'application/json',
    'Accept': 'application/json',
  };

  /// جلب مرة واحدة لكل تثبيت/حساب — كل الأدوار.
  ///
  /// [isManager] يقرر فقط معالجة الرفع/الحذف المعلّقين (من إدخال
  /// المدير المحلي)؛ الجلب نفسه للجميع.
  Future<TelegramConfigSyncResult> fetchOnce({
    required String accountKey,
    required bool isManager,
  }) async {
    try {
      final pending = await _pendingAction(accountKey);
      final locallyConfigured = await TelegramConfig.isConfigured();

      if (pending == 'delete' && isManager) {
        final deleted = await _deleteRemote(accountKey);
        return deleted
            ? TelegramConfigSyncResult.alreadyDone
            : TelegramConfigSyncResult.retryLater;
      }
      if (pending == 'upload' && isManager && locallyConfigured) {
        final uploaded = await uploadLocalConfig(accountKey: accountKey);
        return uploaded
            ? TelegramConfigSyncResult.uploadedPending
            : TelegramConfigSyncResult.retryLater;
      }
      if (await _isDone(accountKey)) {
        return TelegramConfigSyncResult.alreadyDone;
      }
      if (locallyConfigured && pending == null) {
        await _markDone(accountKey);
        await TelegramConfig.markFirstSetupHandled();
        return TelegramConfigSyncResult.alreadyDone;
      }

      final token = await _syncToken();
      if (token == null) return TelegramConfigSyncResult.retryLater;

      final response = await _http
          .get(Uri.parse('$_baseUrl$configPath'), headers: _headers(token))
          .timeout(const Duration(seconds: 25));
      if (response.statusCode != 200) {
        dlog(
          () => '⚠️ Telegram config fetch failed: HTTP ${response.statusCode}',
        );
        return TelegramConfigSyncResult.retryLater;
      }
      final decoded = jsonDecode(response.body);
      if (decoded is! Map) return TelegramConfigSyncResult.retryLater;
      final configured = decoded['configured'] == true;
      if (!configured) return TelegramConfigSyncResult.notConfigured;

      final botToken = '${decoded['botToken'] ?? decoded['bot_token'] ?? ''}';
      final chatId = '${decoded['chatId'] ?? decoded['chat_id'] ?? ''}';
      if (!TelegramConfig.isValidBotToken(botToken) ||
          !TelegramConfig.isValidChatId(chatId)) {
        // رد خادمي ناقص الشكل: لا حفظ ولا ختم، يعاد لاحقاً.
        return TelegramConfigSyncResult.retryLater;
      }
      await TelegramConfig.saveFetchedConfig(
        botToken: botToken,
        chatId: chatId,
      );
      await _markDone(accountKey);
      dlog('✅ Telegram config fetched and stored locally');
      return TelegramConfigSyncResult.fetched;
    } catch (_) {
      // بلا تفاصيل في السجل حتى لا تتسرب قيم من جسم الرد/الطلب.
      dlog('⚠️ Telegram config fetch deferred (will retry later)');
      return TelegramConfigSyncResult.retryLater;
    }
  }

  /// رفع الإعداد المحلي (إدخال المدير) إلى المسار المحمي.
  ///
  /// الفشل يبقي الإعداد محلياً عاملاً ويعلّم رفعاً معلّقاً يعاد في
  /// تشغيل لاحق للمدير. لا يدخل outbox ولا logs.
  Future<bool> uploadLocalConfig({required String accountKey}) async {
    try {
      final botToken = await TelegramConfig.getBotToken();
      final chatId = await TelegramConfig.getChatId();
      if (!TelegramConfig.isValidBotToken(botToken) ||
          !TelegramConfig.isValidChatId(chatId)) {
        return false;
      }
      final token = await _syncToken();
      if (token == null) {
        await _setPending(accountKey, 'upload');
        return false;
      }
      final response = await _http
          .put(
            Uri.parse('$_baseUrl$configPath'),
            headers: _headers(token),
            body: jsonEncode({'botToken': botToken, 'chatId': chatId}),
          )
          .timeout(const Duration(seconds: 25));
      if (response.statusCode >= 200 && response.statusCode < 300) {
        await _markDone(accountKey);
        dlog('✅ Telegram config uploaded to protected endpoint');
        return true;
      }
      dlog(
        () => '⚠️ Telegram config upload failed: HTTP ${response.statusCode}',
      );
      await _setPending(accountKey, 'upload');
      return false;
    } catch (_) {
      dlog('⚠️ Telegram config upload deferred (pending)');
      await _setPending(accountKey, 'upload');
      return false;
    }
  }

  /// حذف الإعداد خادمياً ومحلياً — مسار المدير فقط في الواجهة.
  ///
  /// المحلي يُمسح فوراً؛ فشل الحذف الخادمي يعلّم حذفاً معلّقاً يعاد
  /// لاحقاً، وعلامة الإتمام تمنع إعادة جلبه لهذا الحساب.
  Future<bool> deleteConfig({required String accountKey}) async {
    await TelegramConfig.clearConfig();
    await TelegramConfig.markFirstSetupHandled();
    final deleted = await _deleteRemote(accountKey);
    if (!deleted) await _setPending(accountKey, 'delete');
    return deleted;
  }

  Future<bool> _deleteRemote(String accountKey) async {
    try {
      final token = await _syncToken();
      if (token == null) return false;
      final response = await _http
          .delete(Uri.parse('$_baseUrl$configPath'), headers: _headers(token))
          .timeout(const Duration(seconds: 25));
      final ok =
          (response.statusCode >= 200 && response.statusCode < 300) ||
          response.statusCode == 404;
      if (ok) {
        await _markDone(accountKey);
        dlog('✅ Telegram config deleted from protected endpoint');
      } else {
        dlog(
          () => '⚠️ Telegram config delete failed: HTTP ${response.statusCode}',
        );
      }
      return ok;
    } catch (_) {
      dlog('⚠️ Telegram config delete deferred (pending)');
      return false;
    }
  }
}
