import 'package:flutter/material.dart';

import '../core/engine.dart';
import '../core/models.dart';
import '../core/store.dart';
import '../lock.dart';
import '../notify.dart';
import 'chat.dart';
import 'common.dart';
import 'people.dart';
import 'settings.dart';
import 'theme.dart';

class HomePage extends StatelessWidget {
  const HomePage({
    super.key,
    this.notifier,
    this.onLeave,
    this.onLink,
    this.onErase,
  });

  final Notifier? notifier;
  final void Function(String? passphrase)? onLeave;
  final void Function(String? passphrase)? onLink;
  final VoidCallback? onErase;

  @override
  Widget build(BuildContext context) => Live(
    builder: (context, engine) {
      final chats = engine.chats;
      return Scaffold(
        appBar: AppBar(
          toolbarHeight: 72,
          title: Text('Chats', style: context.type.headlineMedium),
          actions: [
            ListenableBuilder(
              listenable: lock,
              builder: (_, _) => lock.on
                  ? IconButton(
                      tooltip: 'Lock now',
                      icon: const Icon(Icons.lock_outline),
                      onPressed: lock.now,
                    )
                  : const SizedBox(),
            ),
            IconButton(
              tooltip: 'Settings',
              icon: const Icon(Icons.settings_outlined),
              onPressed: () => push(
                context,
                SettingsPage(
                  notifier: notifier,
                  onLeave: onLeave,
                  onLink: onLink,
                  onErase: onErase,
                ),
              ),
            ),
            const SizedBox(width: 8),
          ],
        ),
        floatingActionButton: chats.isEmpty
            ? null
            : FloatingActionButton.extended(
                backgroundColor: context.colors.primary,
                foregroundColor: context.colors.onPrimary,
                elevation: 2,
                onPressed: () => _startSomething(context, engine),
                icon: const Icon(Icons.add),
                label: const Text('New chat'),
              ),
        body: Column(
          children: [
            const ConnectionNotice(),
            if (notifier != null && chats.isNotEmpty)
              NotificationOffer(notifier!),
            Expanded(
              child: chats.isEmpty
                  ? const _FirstChat()
                  : ListView.builder(
                      padding: const EdgeInsets.only(bottom: 96),
                      itemCount: chats.length,
                      itemBuilder: (_, i) => _ChatRow(chats[i], engine),
                    ),
            ),
          ],
        ),
      );
    },
  );

  void _startSomething(BuildContext context, Engine engine) {
    void go(BuildContext sheet, Widget page) {
      Navigator.pop(sheet);
      push(context, page);
    }

    showModalBottomSheet<void>(
      context: context,
      builder: (sheet) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.qr_code_2),
              title: const Text('Invite someone'),
              subtitle: const Text('Show a code or copy it to send'),
              onTap: () => go(sheet, const InvitePage()),
            ),
            ListTile(
              leading: const Icon(Icons.qr_code_scanner),
              title: const Text('Use an invite'),
              subtitle: const Text('Scan a code or paste one'),
              onTap: () => go(sheet, const AddPage()),
            ),
            if (engine.contacts.isNotEmpty)
              ListTile(
                leading: const Icon(Icons.group_outlined),
                title: const Text('New group'),
                subtitle: const Text('Choose from people you have added'),
                onTap: () => go(sheet, const NewGroupPage()),
              ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }
}

/// Asks once whether to turn on notifications, after there is someone to hear
/// from.
class NotificationOffer extends StatelessWidget {
  const NotificationOffer(this.notifier, {super.key});

  final Notifier notifier;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: notifier,
    builder: (context, _) {
      final db = EngineScope.of(context).db;
      if (!notifier.supported || notifier.on || db.get('offered') != null) {
        return const SizedBox.shrink();
      }
      void done() {
        db.put('offered', '1');
        (context as Element).markNeedsBuild();
      }

      return Container(
        margin: const EdgeInsets.fromLTRB(20, 0, 20, 8),
        padding: const EdgeInsets.fromLTRB(16, 14, 8, 6),
        decoration: BoxDecoration(
          color: context.hues.landed,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Text(
                'Messages only arrive while Supi is open. Turn on '
                'notifications to hear about them at any time.',
                style: context.type.bodyMedium,
              ),
            ),
            OverflowBar(
              alignment: MainAxisAlignment.end,
              children: [
                TextButton(onPressed: done, child: const Text('Not now')),
                TextButton(
                  onPressed: () async {
                    await turnOnNotifications(context, notifier);
                    if (context.mounted) done();
                  },
                  child: const Text('Turn on'),
                ),
              ],
            ),
          ],
        ),
      );
    },
  );
}

class ConnectionNotice extends StatelessWidget {
  const ConnectionNotice({super.key});

  @override
  Widget build(BuildContext context) => Live(
    builder: (context, engine) {
      if (engine.relays.any(engine.pool.isConnected)) {
        return const SizedBox.shrink();
      }
      return Semantics(
        liveRegion: true,
        child: Container(
          width: double.infinity,
          color: context.colors.surfaceContainerHighest,
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
          child: Text(
            'Connecting. New messages will be sent once you are online.',
            style: context.type.bodySmall!.copyWith(
              color: context.colors.onSurface,
            ),
          ),
        ),
      );
    },
  );
}

class _FirstChat extends StatelessWidget {
  const _FirstChat();

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) => SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 24, 20, 32),
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: box.maxHeight - 56),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            Text('Add your first person', style: context.type.headlineSmall),
            const SizedBox(height: 8),
            Text(
              'There is no directory to search and no address book to upload. '
              'One of you shows an invite and the other one scans it.',
              style: context.type.bodyLarge!.copyWith(
                color: context.hues.quiet,
              ),
            ),
            const SizedBox(height: 28),
            FilledButton(
              onPressed: () => push(context, const InvitePage()),
              child: const Text('Invite someone'),
            ),
            const SizedBox(height: 12),
            OutlinedButton(
              onPressed: () => push(context, const AddPage()),
              child: const Text('Use an invite'),
            ),
          ],
        ),
      ),
    ),
  );
}

class _ChatRow extends StatelessWidget {
  const _ChatRow(this.chat, this.engine);

  final Chat chat;
  final Engine engine;

  @override
  Widget build(BuildContext context) {
    final last = chat.last;
    final unread = chat.unread > 0;
    final preview = switch (last) {
      null => 'Say hello',
      Message(kind: 'deleted') => 'Message deleted',
      Message(kind: 'note') => last.body,
      _ when last.sender == engine.me => 'You: ${last.summary}',
      _ when chat.group != null =>
        '${engine.nameOf(last.sender, inGroup: chat.group)}: ${last.summary}',
      _ => last.summary,
    };
    final when = last == null
        ? ''
        : dayName(context, last.at) == 'Today'
        ? clock(context, last.at)
        : dayName(context, last.at);
    return InkWell(
      onTap: () => push(context, ChatPage(chat.id)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 11),
        child: Row(
          children: [
            Avatar(chat.id, size: 52),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          chat.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: context.type.titleMedium,
                        ),
                      ),
                      if (chat.contact?.verified ?? false) ...[
                        const SizedBox(width: 4),
                        const VerifiedMark(),
                      ],
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    preview.replaceAll('\n', ' '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.type.bodyMedium!.copyWith(
                      color: unread
                          ? context.colors.onSurface
                          : context.hues.quiet,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(when, style: context.type.labelSmall),
                const SizedBox(height: 4),
                if (unread)
                  Semantics(
                    label: '${chat.unread} unread',
                    excludeSemantics: true,
                    child: Container(
                      constraints: const BoxConstraints(minWidth: 24),
                      height: 24,
                      alignment: Alignment.center,
                      padding: const EdgeInsets.symmetric(horizontal: 7),
                      decoration: BoxDecoration(
                        color: context.hues.unread,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        chat.unread > 99 ? '99+' : '${chat.unread}',
                        style: context.type.labelMedium!.copyWith(
                          color: const Color(0xff24142d),
                        ),
                      ),
                    ),
                  )
                else
                  const SizedBox(height: 24),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class VerifiedMark extends StatelessWidget {
  const VerifiedMark({super.key});

  @override
  Widget build(BuildContext context) => Icon(
    Icons.verified_user,
    size: 16,
    color: context.hues.verified,
    semanticLabel: 'Verified',
  );
}
