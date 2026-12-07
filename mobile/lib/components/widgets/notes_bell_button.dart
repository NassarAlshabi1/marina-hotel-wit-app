import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../providers/repository_providers.dart';
import '../../screens/notes/notes_screen.dart' deferred as notes;

/// زر التنبيهات مع عدّاد غير المقروء.
///
/// زر واحد يعزل الاستيراد المؤجل لشاشة الملاحظات، حتى لا تستورد
/// [AppScaffoldView] أي شاشة.
class NotesBellButton extends ConsumerWidget {
  const NotesBellButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final unreadCountAsync = ref.watch(simpleNotesUnreadCountProvider);
    final unreadCount = unreadCountAsync.maybeWhen(
      data: (count) => count,
      orElse: () => 0,
    );
    final hasUnread = unreadCount > 0;

    return IconButton(
      onPressed: () async {
        await notes.loadLibrary();
        if (context.mounted) {
          unawaited(
            Navigator.of(context).push<void>(
              MaterialPageRoute<void>(
                builder: (_) => notes.NotesScreen(),
              ),
            ),
          );
        }
      },
      tooltip: 'التنبيهات',
      icon: Stack(
        clipBehavior: Clip.none,
        children: [
          Icon(
            hasUnread ? Icons.notifications_active : Icons.notifications_none,
          ),
          if (hasUnread)
            Positioned(
              right: -2,
              top: -2,
              child: Container(
                padding: const EdgeInsets.all(4),
                decoration: const BoxDecoration(
                  color: Colors.red,
                  shape: BoxShape.circle,
                ),
                constraints: const BoxConstraints(
                  minWidth: 16,
                  minHeight: 16,
                ),
                child: Text(
                  unreadCount > 9 ? '9+' : '$unreadCount',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                  ),
                  textAlign: TextAlign.center,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
