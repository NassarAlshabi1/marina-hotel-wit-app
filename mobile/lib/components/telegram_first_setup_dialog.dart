import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/telegram_provider.dart';
import '../services/telegram/telegram_config.dart';

/// إدخال Telegram عند التثبيت/أول تشغيل — للمدير فقط.
///
/// اختياري وقابل للتخطي: لا يمنع الدخول ولا العمل دون اتصال، ولا
/// يتكرر بعد التخطي أو الحفظ. الحقول تبدأ فارغة دائماً، والتوكن
/// مخفي، والحفظ عبر TelegramConfig فقط (من خلال الـ provider) دون
/// تسجيل القيم أو عرضها.
class TelegramFirstSetupDialog extends ConsumerStatefulWidget {
  const TelegramFirstSetupDialog({super.key, this.accountKey});

  /// حساب المدير الحالي — لرفع الإعداد للمسار المحمي بعد الحفظ
  /// المحلي حتى يجلبه جهاز آخر مرة واحدة.
  final String? accountKey;

  /// يعرض حوار الإدخال الأول — للمدير فقط، ويستدعيه AdminLayout
  /// بعد فشل/غياب الجلب الخادمي وعدم وجود إعداد محلي أو تخطٍّ سابق.
  ///
  /// الإغلاق بأي طريقة غير الحفظ يُختم كتخطٍّ حتى لا يتكرر الإزعاج،
  /// بينما يستمر الجلب الخادمي الصامت في تشغيلات لاحقة.
  static Future<void> show(
    BuildContext context, {
    required String accountKey,
  }) async {
    final saved = await showDialog<bool>(
      context: context,
      builder: (_) => TelegramFirstSetupDialog(accountKey: accountKey),
    );
    if (saved != true) {
      try {
        await TelegramConfig.markFirstSetupSkipped();
      } catch (_) {
        // فشل ختم التخطي لا يمنع الدخول أو العمل دون اتصال.
      }
    }
  }

  @override
  ConsumerState<TelegramFirstSetupDialog> createState() =>
      _TelegramFirstSetupDialogState();
}

class _TelegramFirstSetupDialogState
    extends ConsumerState<TelegramFirstSetupDialog> {
  final _botTokenController = TextEditingController();
  final _chatIdController = TextEditingController();
  String? _tokenError;
  String? _chatIdError;
  String? _formError;
  bool _saving = false;

  @override
  void dispose() {
    _botTokenController.dispose();
    _chatIdController.dispose();
    super.dispose();
  }

  Future<void> _skip() async {
    try {
      await TelegramConfig.markFirstSetupSkipped();
    } catch (_) {
      // التخطي يجب ألا يعلّق المستخدم حتى لو فشل الحفظ المحلي.
    }
    // false تعني «لم يُحفظ» فيعيد showIfNeeded ختم التخطي احتياطاً.
    if (mounted) Navigator.of(context).pop(false);
  }

  Future<void> _save() async {
    final botToken = _botTokenController.text.trim();
    final chatId = _chatIdController.text.trim();
    setState(() {
      _tokenError = TelegramConfig.isValidBotToken(botToken)
          ? null
          : 'أدخل Bot Token بصيغة صحيحة';
      _chatIdError = TelegramConfig.isValidChatId(chatId)
          ? null
          : 'أدخل Chat ID رقمياً صحيحاً';
      _formError = null;
    });
    if (_tokenError != null || _chatIdError != null) return;

    setState(() => _saving = true);
    try {
      await ref
          .read(telegramProvider.notifier)
          .saveFirstSetup(
            botToken: botToken,
            chatId: chatId,
            accountKey: widget.accountKey,
          );
      _botTokenController.clear();
      _chatIdController.clear();
      if (!mounted) return;
      Navigator.of(context).pop(true);
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('تم حفظ إعداد Telegram')),
      );
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _formError = 'تعذر الحفظ محلياً — جرّب مجدداً أو تخطَّ الآن';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.rtl,
      child: AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.telegram, color: Color(0xFF0088cc)),
            SizedBox(width: 8),
            Expanded(child: Text('إعداد Telegram (اختياري)')),
          ],
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'لاستلام الإشعارات والتقرير اليومي أدخل بيانات بوت '
                'Telegram. يمكنك التخطي الآن وإعداده لاحقاً من '
                'الإعدادات — التخطي لا يمنع الدخول ولا العمل دون اتصال.',
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _botTokenController,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                textDirection: TextDirection.ltr,
                decoration: InputDecoration(
                  labelText: 'Bot Token',
                  hintText: 'من @BotFather',
                  errorText: _tokenError,
                  prefixIcon: const Icon(Icons.vpn_key, size: 20),
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _chatIdController,
                autocorrect: false,
                enableSuggestions: false,
                textDirection: TextDirection.ltr,
                keyboardType: const TextInputType.numberWithOptions(
                  signed: true,
                ),
                decoration: InputDecoration(
                  labelText: 'Chat ID',
                  hintText: 'من @userinfobot',
                  errorText: _chatIdError,
                  prefixIcon: const Icon(Icons.tag, size: 20),
                  border: const OutlineInputBorder(),
                ),
              ),
              if (_formError != null) ...[
                const SizedBox(height: 12),
                Text(
                  _formError!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _saving ? null : () => unawaited(_skip()),
            child: const Text('تخطي الآن'),
          ),
          FilledButton(
            onPressed: _saving ? null : () => unawaited(_save()),
            child: _saving
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Text('حفظ وتفعيل'),
          ),
        ],
      ),
    );
  }
}
