import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../call.dart';
import '../lock.dart';
import '../core/engine.dart';
import '../core/media.dart';
import '../core/models.dart';
import '../platform.dart';
import 'call.dart';
import 'common.dart';
import 'emoji.dart';
import 'home.dart';
import 'film.dart';
import 'media.dart';
import 'people.dart';
import 'theme.dart';

class ChatPage extends StatefulWidget {
  const ChatPage(this.id, {super.key});

  final String id;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> with WidgetsBindingObserver {
  late final Engine engine = EngineScope.of(context);
  final input = TextEditingController();
  final focus = FocusNode();
  final scroll = ScrollController();
  final note = VoiceNote();
  StreamSubscription<void>? sub;
  int limit = 60;
  String? replyTo;
  bool visible = true;
  bool emoji = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    calls.addListener(_calling);
    lock.addListener(_read);
    // The keyboard and the emoji take turns in the same place.
    focus.addListener(() {
      if (focus.hasFocus && emoji) setState(() => emoji = false);
    });
    scroll.addListener(() {
      if (scroll.position.extentAfter < 400 &&
          engine.messages(widget.id, limit: limit).length == limit) {
        setState(() => limit += 60);
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      input.text = engine.draft(widget.id);
      sub = engine.changes.listen((_) => _read());
      engine.links.reach(widget.id);
      _read();
    });
  }

  /// A call needs the microphone. What was recorded is kept.
  void _calling() {
    if (calls.busy) unawaited(note.stop());
  }

  /// Only counts as read while the chat is actually on screen.
  void _read() {
    if (mounted &&
        visible &&
        !lock.closed &&
        (ModalRoute.of(context)?.isCurrent ?? false)) {
      unawaited(engine.markRead(widget.id));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    visible = state == AppLifecycleState.resumed;
    if (visible) {
      _read();
      engine.links.reach(widget.id);
    } else {
      unawaited(engine.setDraft(widget.id, input.text));
      if (state == AppLifecycleState.paused) {
        unawaited(note.stop());
        unawaited(VoicePlayer.instance.stop());
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    calls.removeListener(_calling);
    lock.removeListener(_read);
    unawaited(sub?.cancel());
    unawaited(engine.setDraft(widget.id, input.text).catchError((_) {}));
    unawaited(note.cancel());
    unawaited(VoicePlayer.instance.stop());
    input.dispose();
    focus.dispose();
    scroll.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final text = input.text;
    if (text.trim().isEmpty) return;
    if (utf8.encode(text.trim()).length > Engine.maxTextBytes) {
      return toast(context, 'That is too long. Split it into two messages.');
    }
    final re = replyTo;
    input.clear();
    setState(() => replyTo = null);
    await engine.sendText(widget.id, text, replyTo: re);
    if (scroll.hasClients) scroll.jumpTo(0);
  }

  Future<void> _sendMedia(Attachment a, String caption) async {
    final re = replyTo;
    if (mounted) setState(() => replyTo = null);
    try {
      await engine.sendMedia(
        widget.id,
        a.$1,
        a.$2,
        caption: caption,
        replyTo: re,
      );
      if (scroll.hasClients) scroll.jumpTo(0);
    } catch (_) {
      if (mounted) toast(context, 'That could not be sent. Try again.');
    }
  }

  Future<void> _sendLarge(
    Media media,
    Stream<List<int>> data,
    String caption,
  ) async {
    if (!mounted) return;
    final re = replyTo;
    setState(() => replyTo = null);
    try {
      await withProgress(
        context,
        'Encrypting',
        (report, stopped) => engine.sendLarge(
          widget.id,
          media,
          data,
          caption: caption,
          replyTo: re,
          onProgress: (p) {
            report(p);
            return !stopped();
          },
        ),
      );
      if (scroll.hasClients) scroll.jumpTo(0);
    } catch (_) {
      if (mounted) toast(context, 'That could not be sent. Try again.');
    }
  }

  /// On a computer Enter sends, and with Shift it starts a new line.
  KeyEventResult _typed(FocusNode _, KeyEvent e) {
    final enter =
        e.logicalKey == LogicalKeyboardKey.enter ||
        e.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (!onDesktop ||
        !enter ||
        e is KeyUpEvent ||
        HardwareKeyboard.instance.isShiftPressed ||
        // Enter then only picks a word, as in Japanese.
        input.value.isComposingRangeValid) {
      return KeyEventResult.ignored;
    }
    if (e is KeyDownEvent && input.text.trim().isNotEmpty) unawaited(_send());
    return KeyEventResult.handled;
  }

  Future<void> _record() async {
    if (calls.busy) {
      return toast(context, 'Voice messages have to wait until the call ends.');
    }
    unawaited(VoicePlayer.instance.stop());
    try {
      if (!await note.start() && mounted) {
        toast(
          context,
          'Allow microphone access for Supi in your $device settings.',
        );
      }
    } catch (_) {
      await note.cancel();
      if (mounted) toast(context, 'Recording could not start.');
    }
  }

  Future<void> _sendVoice() async {
    final a = await note.finish();
    if (a != null) {
      await _sendMedia(a, '');
    } else if (mounted) {
      toast(context, 'That recording was too short.');
    }
  }

  void _toggleEmoji() {
    if (emoji) return focus.requestFocus();
    focus.unfocus();
    setState(() => emoji = true);
  }

  void _reply(Message m) {
    setState(() => replyTo = m.id);
    focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) => Live(
    builder: (context, engine) {
      final chat = engine.chat(widget.id);
      if (chat == null) return const Scaffold();
      final messages = engine.messages(widget.id, limit: limit);
      final newestMine = messages
          .where((m) => m.sender == engine.me && m.isLive)
          .firstOrNull
          ?.id;
      final group = chat.group;
      final direct = engine.links.reaches(chat.id);
      return PopScope(
        canPop: !emoji,
        onPopInvokedWithResult: (popped, _) {
          if (!popped) setState(() => emoji = false);
        },
        child: Scaffold(
          appBar: AppBar(
            titleSpacing: 0,
            title: InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () => push(
                context,
                group == null ? ContactPage(chat.id) : GroupPage(chat.id),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
                child: Row(
                  children: [
                    Avatar(chat.id, size: 38),
                    const SizedBox(width: 12),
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
                          if (group != null || chat.timer > 0 || direct)
                            Text(
                              [
                                if (group != null)
                                  '${group.members.length} people',
                                if (chat.timer > 0)
                                  'disappears after ${Engine.describeTimer(chat.timer)}',
                                if (direct) 'connected directly',
                              ].join(', '),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: context.type.labelSmall,
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              if (group == null)
                IconButton(
                  tooltip: 'Video call',
                  onPressed: note.recording == true
                      ? null
                      : () => startCall(context, chat.id, video: true),
                  icon: const Icon(Icons.videocam_outlined),
                ),
              if (group?.active ?? true)
                IconButton(
                  tooltip: group == null ? 'Call' : 'Group call',
                  onPressed: note.recording == true
                      ? null
                      : () => group == null
                            ? startCall(context, chat.id)
                            : startGroupCall(context, chat.id),
                  icon: const Icon(Icons.call_outlined),
                ),
              const SizedBox(width: 8),
            ],
          ),
          body: SafeArea(
            child: Column(
              children: [
                const ConnectionNotice(),
                if (group?.active ?? false) OngoingCall(chat.id),
                if (chat.contact != null && !engine.isQuantumSafe(chat.id))
                  _KeyNotice(chat.title),
                Expanded(
                  child: ListView.builder(
                    controller: scroll,
                    reverse: true,
                    keyboardDismissBehavior:
                        ScrollViewKeyboardDismissBehavior.onDrag,
                    padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
                    itemCount: messages.length,
                    itemBuilder: (_, i) {
                      final m = messages[i];
                      final older = i + 1 < messages.length
                          ? messages[i + 1]
                          : null;
                      final newDay =
                          older == null ||
                          dayName(context, older.at) != dayName(context, m.at);
                      return Column(
                        key: ValueKey(m.id),
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (newDay)
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 14),
                              child: Text(
                                dayName(context, m.at),
                                textAlign: TextAlign.center,
                                style: context.type.labelSmall,
                              ),
                            ),
                          if (m.kind == 'note')
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                vertical: 6,
                                horizontal: 32,
                              ),
                              child: Text(
                                m.body,
                                textAlign: TextAlign.center,
                                style: context.type.bodySmall,
                              ),
                            )
                          else
                            Bubble(
                              message: m,
                              engine: engine,
                              group: group,
                              startsRun: newDay || older.sender != m.sender,
                              showStatus: m.id == newestMine,
                              onReply: () => _reply(m),
                              onHold: () => _actions(m),
                            ),
                        ],
                      );
                    },
                  ),
                ),
                if (group != null && !group.active)
                  Padding(
                    padding: const EdgeInsets.all(20),
                    child: Text(
                      'You can read this group but no longer write in it.',
                      style: context.type.bodySmall,
                    ),
                  )
                else
                  _composer(context),
              ],
            ),
          ),
        ),
      );
    },
  );

  Widget _composer(BuildContext context) {
    final quoted = replyTo == null ? null : engine.message(replyTo!);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 4, 8, 10),
      child: Column(
        children: [
          if (quoted != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 0, 4),
              child: Row(
                children: [
                  Icon(Icons.reply, size: 18, color: context.hues.quiet),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '${engine.nameOf(quoted.sender)}: ${quoted.summary}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.type.bodySmall,
                    ),
                  ),
                  IconButton(
                    tooltip: 'Cancel reply',
                    onPressed: () => setState(() => replyTo = null),
                    icon: const Icon(Icons.close, size: 18),
                  ),
                ],
              ),
            ),
          ListenableBuilder(
            listenable: note,
            builder: (context, field) => note.recording == null
                ? field!
                : RecordingBar(note, onSend: _sendVoice),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                IconButton(
                  tooltip: 'Attach',
                  constraints: const BoxConstraints.tightFor(
                    width: 48,
                    height: 48,
                  ),
                  onPressed: () => attach(context, _sendMedia, _sendLarge),
                  icon: const Icon(Icons.add),
                ),
                Expanded(
                  child: Focus(
                    canRequestFocus: false,
                    onKeyEvent: _typed,
                    child: TextField(
                      controller: input,
                      focusNode: focus,
                      minLines: 1,
                      maxLines: 6,
                      // Ask the keyboard not to learn from what is typed here.
                      enableIMEPersonalizedLearning: false,
                      textCapitalization: TextCapitalization.sentences,
                      style: context.type.bodyLarge,
                      decoration: InputDecoration(
                        hintText: 'Message',
                        isDense: true,
                        contentPadding: const EdgeInsets.fromLTRB(
                          16,
                          13,
                          0,
                          13,
                        ),
                        suffixIcon: IconButton(
                          tooltip: emoji ? 'Keyboard' : 'Emoji',
                          onPressed: _toggleEmoji,
                          icon: Icon(
                            emoji
                                ? Icons.keyboard_outlined
                                : Icons.emoji_emotions_outlined,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                ValueListenableBuilder(
                  valueListenable: input,
                  builder: (_, v, _) => IconButton.filled(
                    tooltip: v.text.trim().isEmpty
                        ? 'Record voice message'
                        : 'Send',
                    constraints: const BoxConstraints.tightFor(
                      width: 48,
                      height: 48,
                    ),
                    onPressed: v.text.trim().isEmpty ? _record : _send,
                    icon: Icon(
                      v.text.trim().isEmpty ? Icons.mic : Icons.arrow_upward,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (emoji)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: SizedBox(
                height: min(300, MediaQuery.sizeOf(context).height * 0.4),
                child: EmojiPanel(
                  engine: engine,
                  onPick: (e) => insertAtCursor(input, e),
                  onDelete: () => deleteAtCursor(input),
                ),
              ),
            ),
        ],
      ),
    );
  }

  void _actions(Message m) {
    final mine = m.sender == engine.me;
    final live = m.isLive;
    final active = engine.group(m.chat)?.active ?? true;
    final chosen = m.reactions[engine.me];
    HapticFeedback.selectionClick();
    showModalBottomSheet<void>(
      context: context,
      builder: (sheet) {
        void run(FutureOr<void> Function() f) {
          Navigator.pop(sheet);
          f();
        }

        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (live && active)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      for (final e in const [
                        '❤️',
                        '👍',
                        '😂',
                        '😮',
                        '😢',
                        '🙏',
                      ])
                        IconButton(
                          isSelected: chosen == e,
                          style: IconButton.styleFrom(
                            minimumSize: const Size(48, 48),
                            backgroundColor: chosen == e
                                ? context.hues.landed
                                : null,
                          ),
                          onPressed: () => run(
                            () => engine.react(m.id, chosen == e ? null : e),
                          ),
                          icon: Text(e, style: const TextStyle(fontSize: 26)),
                        ),
                      IconButton(
                        tooltip: 'More emoji',
                        onPressed: () => run(() async {
                          final e = await pickEmoji(context, engine);
                          if (e != null) await engine.react(m.id, e);
                        }),
                        icon: const Icon(Icons.add_reaction_outlined),
                      ),
                    ],
                  ),
                ),
              if (live && active)
                ListTile(
                  leading: const Icon(Icons.reply),
                  title: const Text('Reply'),
                  onTap: () => run(() => _reply(m)),
                ),
              if (m.media?.state == MediaState.ready)
                ListTile(
                  leading: const Icon(Icons.download_outlined),
                  title: Text('Save to $device'),
                  subtitle: const Text('The saved copy is not encrypted'),
                  onTap: () => run(() => saveAttachment(context, m)),
                ),
              if (live && m.body.isNotEmpty)
                ListTile(
                  leading: const Icon(Icons.copy),
                  title: const Text('Copy'),
                  onTap: () =>
                      run(() => Clipboard.setData(ClipboardData(text: m.body))),
                ),
              if (live && mine && active)
                ListTile(
                  leading: const Icon(Icons.delete_outline),
                  title: const Text('Delete for everyone'),
                  subtitle: const Text(
                    'They may already have read or saved it',
                  ),
                  onTap: () => run(() => engine.deleteForEveryone(m.id)),
                ),
              ListTile(
                leading: const Icon(Icons.phonelink_erase),
                title: Text('Delete on this $device'),
                onTap: () => run(() => engine.deleteHere(m.id)),
              ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
  }
}

/// Shown until both phones have exchanged keys for the quantum resistant layer.
class _KeyNotice extends StatelessWidget {
  const _KeyNotice(this.name);

  final String name;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    color: context.colors.surfaceContainerHighest,
    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
    child: Text(
      'Setting up encryption. What you write is sent once $name has been '
      'online with the latest version of Supi.',
      style: context.type.bodySmall!.copyWith(color: context.colors.onSurface),
    ),
  );
}

/// Outgoing messages fill in as they travel: a dashed outline while waiting, a
/// solid outline once sent, a tint when delivered, full colour when read.
class Bubble extends StatelessWidget {
  const Bubble({
    super.key,
    required this.message,
    required this.engine,
    required this.group,
    required this.startsRun,
    required this.showStatus,
    required this.onReply,
    required this.onHold,
  });

  final Message message;
  final Engine engine;
  final Group? group;
  final bool startsRun;
  final bool showStatus;
  final VoidCallback onReply;
  final VoidCallback onHold;

  @override
  Widget build(BuildContext context) {
    final m = message;
    final mine = m.sender == engine.me;
    final gone = m.kind == 'deleted';
    final currant = context.colors.primary;
    final (fill, text) = !mine
        ? (context.hues.theirs, context.colors.onSurface)
        : switch (m.status) {
            Delivery.waiting ||
            Delivery.sent => (context.colors.surface, context.colors.onSurface),
            Delivery.delivered => (
              context.hues.landed,
              context.colors.onSurface,
            ),
            Delivery.read => (currant, context.colors.onPrimary),
          };
    final quoted = m.replyTo == null ? null : engine.message(m.replyTo!);
    final soft = text.withValues(alpha: 0.78);
    final status = switch (m.status) {
      Delivery.waiting => m.media == null ? 'Waiting to send' : 'Sending',
      Delivery.sent => 'Sent',
      Delivery.delivered => 'Delivered',
      Delivery.read => group == null ? 'Read' : 'Read by everyone',
    };
    const round = Radius.circular(18), tight = Radius.circular(5);
    final radius = BorderRadius.only(
      topLeft: mine || startsRun ? round : tight,
      topRight: !mine || startsRun ? round : tight,
      bottomLeft: mine ? round : tight,
      bottomRight: mine ? tight : round,
    );
    final counts = <String, int>{};
    for (final e in m.reactions.values) {
      counts[e] = (counts[e] ?? 0) + 1;
    }
    final still = MediaQuery.disableAnimationsOf(context);

    final bubble = TweenAnimationBuilder<Color?>(
      tween: ColorTween(end: fill),
      duration: still ? Duration.zero : const Duration(milliseconds: 350),
      builder: (_, c, child) => CustomPaint(
        painter: _Shell(
          fill: c!,
          edge: mine && m.status != Delivery.read ? currant : null,
          dashed: mine && m.status == Delivery.waiting,
          radius: radius,
        ),
        child: child,
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 9, 14, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (group != null && !mine && startsRun)
              Text(
                engine.nameOf(m.sender, inGroup: group),
                style: context.type.labelMedium!.copyWith(color: currant),
              ),
            if (m.replyTo != null && !gone)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Text(
                  quoted == null || !quoted.isLive
                      ? 'Reply to a message that is gone'
                      : '${engine.nameOf(quoted.sender, inGroup: group)}: “${quoted.summary}”',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: context.type.bodySmall!.copyWith(color: soft),
                ),
              ),
            if (m.media != null) MediaView(m, engine, color: text),
            Wrap(
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.end,
              spacing: 10,
              children: [
                if (gone || m.body.isNotEmpty)
                  Text(
                    gone ? 'Message deleted' : m.body,
                    style: context.type.bodyLarge!.copyWith(
                      color: gone ? soft : text,
                    ),
                  ),
                Text(
                  clock(context, m.at),
                  style: context.type.labelSmall!.copyWith(color: soft),
                ),
              ],
            ),
          ],
        ),
      ),
    );

    return Semantics(
      label: mine ? status : null,
      child: Dismissible(
        key: ValueKey('swipe${m.id}'),
        direction: gone || !(group?.active ?? true)
            ? DismissDirection.none
            : DismissDirection.startToEnd,
        dismissThresholds: const {DismissDirection.startToEnd: 0.2},
        confirmDismiss: (_) async {
          onReply();
          return false;
        },
        background: Align(
          alignment: Alignment.centerLeft,
          child: Icon(Icons.reply, color: context.hues.quiet),
        ),
        child: Container(
          // Full width, so that outgoing messages can sit on the right.
          width: double.infinity,
          padding: EdgeInsets.only(top: startsRun ? 10 : 3),
          child: Column(
            crossAxisAlignment: mine
                ? CrossAxisAlignment.end
                : CrossAxisAlignment.start,
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: MediaQuery.sizeOf(context).width * 0.8,
                ),
                child: GestureDetector(
                  onLongPress: onHold,
                  onSecondaryTap: onHold,
                  child: bubble,
                ),
              ),
              if (counts.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Wrap(
                    spacing: 4,
                    children: [
                      for (final e in counts.entries)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: context.colors.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(
                            e.value > 1 ? '${e.key} ${e.value}' : e.key,
                            style: context.type.labelMedium,
                          ),
                        ),
                    ],
                  ),
                ),
              if (showStatus)
                ExcludeSemantics(
                  child: Padding(
                    padding: const EdgeInsets.only(top: 3, right: 4),
                    child: Text(status, style: context.type.labelSmall),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Shell extends CustomPainter {
  _Shell({
    required this.fill,
    required this.edge,
    required this.dashed,
    required this.radius,
  });

  final Color fill;
  final Color? edge;
  final bool dashed;
  final BorderRadius radius;

  @override
  void paint(Canvas canvas, Size size) {
    final shape = radius.toRRect((Offset.zero & size).deflate(0.75));
    canvas.drawRRect(shape, Paint()..color = fill);
    if (edge == null) return;
    final pen = Paint()
      ..color = edge!
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    if (!dashed) {
      canvas.drawRRect(shape, pen);
      return;
    }
    for (final m in (Path()..addRRect(shape)).computeMetrics()) {
      for (var d = 0.0; d < m.length; d += 9) {
        canvas.drawPath(m.extractPath(d, d + 5), pen);
      }
    }
  }

  @override
  bool shouldRepaint(_Shell o) =>
      o.fill != fill ||
      o.edge != edge ||
      o.dashed != dashed ||
      o.radius != radius;
}
