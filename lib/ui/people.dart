import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../call.dart';
import '../core/engine.dart';
import '../core/invite.dart';
import '../core/models.dart';
import '../platform.dart';
import 'chat.dart';
import 'call.dart';
import 'common.dart';
import 'scanner.dart';
import 'theme.dart';

class InvitePage extends StatefulWidget {
  const InvitePage({super.key});

  @override
  State<InvitePage> createState() => _InvitePageState();
}

class _InvitePageState extends State<InvitePage> {
  late final Future<String> code = EngineScope.of(context).createInvite();
  Set<String>? before;
  bool done = false;

  @override
  Widget build(BuildContext context) => Live(
    builder: (context, engine) {
      final now = {for (final c in engine.contacts) c.id};
      final added = now.difference(before ??= now);
      if (added.isNotEmpty && !done) {
        done = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          Navigator.of(context).pushReplacement(
            MaterialPageRoute<void>(builder: (_) => ChatPage(added.first)),
          );
        });
      }
      return Scaffold(
        appBar: AppBar(title: const Text('Invite someone')),
        body: FutureBuilder(
          future: code,
          builder: (context, snap) {
            final text = snap.data;
            return ListView(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
              children: [
                AspectRatio(
                  aspectRatio: 1,
                  child: Container(
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    padding: const EdgeInsets.all(20),
                    child: text == null
                        ? null
                        : QrImageView(
                            data: text,
                            padding: EdgeInsets.zero,
                            semanticsLabel: 'Invite code',
                            errorCorrectionLevel: QrErrorCorrectLevel.L,
                            eyeStyle: const QrEyeStyle(
                              eyeShape: QrEyeShape.square,
                              color: Color(0xff24142d),
                            ),
                            dataModuleStyle: const QrDataModuleStyle(
                              dataModuleShape: QrDataModuleShape.square,
                              color: Color(0xff24142d),
                            ),
                          ),
                  ),
                ),
                const SizedBox(height: 24),
                Text(
                  'Ask them to scan this',
                  style: context.type.headlineSmall,
                ),
                const SizedBox(height: 8),
                Text(
                  'It works for one person and expires in 7 days. This screen '
                  'changes to your chat when they join.',
                  style: context.type.bodyLarge!.copyWith(
                    color: context.hues.quiet,
                  ),
                ),
                const SizedBox(height: 24),
                OutlinedButton(
                  onPressed: text == null
                      ? null
                      : () {
                          Clipboard.setData(ClipboardData(text: text));
                          toast(context, 'Invite copied');
                        },
                  child: const Text('Copy invite'),
                ),
                const SizedBox(height: 12),
                Text(
                  'Not in the same place? Send the copied invite over a channel '
                  'you trust, then compare safety numbers in the chat.',
                  style: context.type.bodySmall,
                ),
              ],
            );
          },
        ),
      );
    },
  );
}

class AddPage extends StatefulWidget {
  const AddPage({super.key, this.camera = true});

  final bool camera;

  @override
  State<AddPage> createState() => _AddPageState();
}

class _AddPageState extends State<AddPage> {
  final field = TextEditingController();
  String? problem;
  bool busy = false;

  @override
  void dispose() {
    field.dispose();
    super.dispose();
  }

  Future<void> _use(String text, {bool scanned = false}) async {
    if (busy) return;
    final engine = EngineScope.of(context);
    String? wrong;
    Invite? invite;
    try {
      invite = Invite.parse(text);
      if (invite.id == engine.me) {
        wrong = 'This is your own invite. Ask the other person to use it.';
      } else if (invite.isExpired) {
        wrong = 'This invite has expired. Ask for a new one.';
      }
    } on FormatException {
      wrong = scanned
          ? 'That code is not a Supi invite.'
          : 'This invite is incomplete. Copy all of it and paste again.';
    }
    if (wrong != null) return setState(() => problem = wrong);

    setState(() {
      busy = true;
      problem = null;
    });
    final unknown = invite!.unknownRelays;
    final ok = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (c) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Avatar(invite!.id, size: 56),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Text(
                      'Add ${Engine.cleanName(invite.name)}?',
                      style: c.type.headlineSmall,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              if (unknown.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 16),
                  child: Text(
                    'Messages to them go through a relay that is not on the '
                    'usual list: ${unknown.map((u) => Uri.parse(u).host).join(', ')}. '
                    'Whoever runs it can see your IP address. Continue only if '
                    'you trust this person.',
                    style: c.type.bodyMedium,
                  ),
                ),
              FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: const Text('Add'),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted) return;
    if (ok != true) return setState(() => busy = false);
    final chat = await engine.acceptInvite(invite);
    if (!mounted) return;
    await Navigator.of(
      context,
    ).pushReplacement(MaterialPageRoute<void>(builder: (_) => ChatPage(chat)));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Use an invite')),
    body: ListView(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
      children: [
        // The camera library knows no computers.
        if (widget.camera && !onDesktop)
          AspectRatio(
            aspectRatio: 1,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(20),
              child: ColoredBox(
                color: const Color(0xff24142d),
                child: Scanner((code) => _use(code, scanned: true)),
              ),
            ),
          ),
        const SizedBox(height: 24),
        TextField(
          controller: field,
          minLines: 1,
          maxLines: 3,
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          decoration: InputDecoration(
            labelText: onDesktop ? 'Paste an invite' : 'Or paste an invite',
            errorText: problem,
            errorMaxLines: 3,
          ),
          onChanged: (_) => setState(() => problem = null),
        ),
        const SizedBox(height: 12),
        FilledButton(
          onPressed: field.text.trim().isEmpty || busy
              ? null
              : () => _use(field.text),
          child: const Text('Continue'),
        ),
      ],
    ),
  );
}

const _timers = [0, 30, 300, 3600, 86400, 604800, 2419200];

class TimerTile extends StatelessWidget {
  const TimerTile(this.chat, {super.key, this.enabled = true});

  final Chat chat;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final engine = EngineScope.of(context);
    return ListTile(
      enabled: enabled,
      leading: const Icon(Icons.timer_outlined),
      title: const Text('Disappearing messages'),
      subtitle: Text(
        chat.timer == 0
            ? 'Off'
            : '${Engine.describeTimer(chat.timer)} after being read',
      ),
      onTap: () => showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        builder: (c) => SafeArea(
          child: RadioGroup<int>(
            groupValue: chat.timer,
            onChanged: (v) {
              Navigator.pop(c);
              engine.setTimer(chat.id, v!);
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final s in _timers)
                  RadioListTile(value: s, title: Text(Engine.describeTimer(s))),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class ContactPage extends StatelessWidget {
  const ContactPage(this.id, {super.key});

  final String id;

  @override
  Widget build(BuildContext context) => Live(
    builder: (context, engine) {
      final c = engine.contact(id);
      final chat = engine.chat(id);
      if (c == null || chat == null) return const Scaffold();
      return Scaffold(
        appBar: AppBar(),
        body: ListView(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
              child: Row(
                children: [
                  Avatar(id, size: 72),
                  const SizedBox(width: 18),
                  Expanded(
                    child: Text(c.name, style: context.type.headlineMedium),
                  ),
                ],
              ),
            ),
            ListTile(
              leading: const Icon(Icons.call_outlined),
              title: const Text('Voice call'),
              onTap: () => startCall(context, id),
            ),
            ListTile(
              leading: const Icon(Icons.videocam_outlined),
              title: const Text('Video call'),
              onTap: () => startCall(context, id, video: true),
            ),
            ListTile(
              leading: Icon(
                c.verified ? Icons.verified_user : Icons.verified_user_outlined,
                color: c.verified ? context.hues.verified : null,
              ),
              title: const Text('Safety number'),
              subtitle: Text(
                c.verified
                    ? 'You have verified ${c.name}'
                    : 'Compare it to be sure nobody is in between',
              ),
              onTap: () => push(context, SafetyPage(id)),
            ),
            ListTile(
              leading: const Icon(Icons.lock_outline),
              title: const Text('Quantum-resistant encryption'),
              subtitle: Text(
                engine.isQuantumSafe(id)
                    ? 'On, in addition to the Signal protocol'
                    : 'Waiting for ${c.name}. Nothing you write is sent before',
              ),
            ),
            TimerTile(chat),
            ListTile(
              iconColor: context.colors.error,
              textColor: context.colors.error,
              leading: const Icon(Icons.person_remove_outlined),
              title: const Text('Remove'),
              onTap: () async {
                final nav = Navigator.of(context);
                if (await confirm(
                  context,
                  title: 'Remove ${c.name}?',
                  body:
                      'This deletes the chat on this $device and closes the '
                      'mailbox they write to, in shared groups too. You would '
                      'need a new invite to talk again.',
                  action: 'Remove',
                )) {
                  nav.popUntil((r) => r.isFirst);
                  await engine.removeContact(id);
                }
              },
            ),
          ],
        ),
      );
    },
  );
}

class SafetyPage extends StatefulWidget {
  const SafetyPage(this.id, {super.key});

  final String id;

  @override
  State<SafetyPage> createState() => _SafetyPageState();
}

class _SafetyPageState extends State<SafetyPage> {
  late final number = EngineScope.of(context).safetyNumber(widget.id);

  @override
  Widget build(BuildContext context) => Live(
    builder: (context, engine) {
      final c = engine.contact(widget.id);
      if (c == null) return const Scaffold();
      return Scaffold(
        appBar: AppBar(title: const Text('Safety number')),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
          children: [
            FutureBuilder(
              future: number,
              builder: (_, s) {
                final n = s.data ?? '0' * 60;
                return Opacity(
                  opacity: s.hasData ? 1 : 0,
                  child: Column(
                    children: [
                      for (var row = 0; row < 4; row++)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 5),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              for (var i = 0; i < 3; i++)
                                Text(
                                  n.substring(
                                    (row * 3 + i) * 5,
                                    (row * 3 + i + 1) * 5,
                                  ),
                                  style: context.type.headlineMedium!.copyWith(
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                        ),
                    ],
                  ),
                );
              },
            ),
            const SizedBox(height: 24),
            Text(
              'Open this screen on both phones, or read the numbers aloud on a '
              'call. If they match, only you and ${c.name} can read this chat. '
              'If they differ, someone may be in between.',
              style: context.type.bodyLarge,
            ),
            const SizedBox(height: 24),
            c.verified
                ? OutlinedButton(
                    onPressed: () => engine.setVerified(c.id, false),
                    child: const Text('Remove verification'),
                  )
                : FilledButton(
                    onPressed: () => engine.setVerified(c.id, true),
                    child: const Text('They match'),
                  ),
          ],
        ),
      );
    },
  );
}

class _Picker extends StatelessWidget {
  const _Picker(this.people, this.chosen, this.onChanged);

  final List<Contact> people;
  final Set<String> chosen;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      for (final c in people)
        CheckboxListTile(
          value: chosen.contains(c.id),
          secondary: Avatar(c.id, size: 40),
          title: Text(c.name),
          onChanged: (v) {
            v! ? chosen.add(c.id) : chosen.remove(c.id);
            onChanged();
          },
        ),
    ],
  );
}

class NewGroupPage extends StatefulWidget {
  const NewGroupPage({super.key});

  @override
  State<NewGroupPage> createState() => _NewGroupPageState();
}

class _NewGroupPageState extends State<NewGroupPage> {
  final name = TextEditingController();
  final chosen = <String>{};

  @override
  void dispose() {
    name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final engine = EngineScope.of(context);
    final ready = name.text.trim().isNotEmpty && chosen.isNotEmpty;
    return Scaffold(
      appBar: AppBar(title: const Text('New group')),
      body: ListView(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
            child: TextField(
              controller: name,
              textCapitalization: TextCapitalization.sentences,
              decoration: const InputDecoration(labelText: 'Group name'),
              onChanged: (_) => setState(() {}),
            ),
          ),
          _Picker(engine.contacts, chosen, () => setState(() {})),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
            child: Text(
              'Everyone in a group can see who else is in it. Only you will be '
              'able to change the members.',
              style: context.type.bodySmall,
            ),
          ),
        ],
      ),
      bottomNavigationBar: SafeArea(
        minimum: const EdgeInsets.all(20),
        child: FilledButton(
          onPressed: !ready
              ? null
              : () async {
                  final id = await engine.createGroup(
                    name.text,
                    chosen.toList(),
                  );
                  if (!context.mounted) return;
                  await Navigator.of(context).pushReplacement(
                    MaterialPageRoute<void>(builder: (_) => ChatPage(id)),
                  );
                },
          child: const Text('Create group'),
        ),
      ),
    );
  }
}

class GroupPage extends StatelessWidget {
  const GroupPage(this.id, {super.key});

  final String id;

  @override
  Widget build(BuildContext context) => Live(
    builder: (context, engine) {
      final chat = engine.chat(id);
      final g = chat?.group;
      if (chat == null || g == null) return const Scaffold();
      final admin = g.admin == engine.me && g.active;
      final others = [
        for (final c in engine.contacts)
          if (!g.members.containsKey(c.id)) c,
      ];
      return Scaffold(
        appBar: AppBar(),
        body: ListView(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
              child: Row(
                children: [
                  Avatar(id, size: 72),
                  const SizedBox(width: 18),
                  Expanded(
                    child: Text(g.name, style: context.type.headlineMedium),
                  ),
                  if (admin)
                    IconButton(
                      tooltip: 'Rename group',
                      icon: const Icon(Icons.edit_outlined),
                      onPressed: () async {
                        final n = await askText(
                          context,
                          title: 'Rename group',
                          initial: g.name,
                        );
                        if (n != null) await engine.updateGroup(id, name: n);
                      },
                    ),
                ],
              ),
            ),
            if (g.active)
              ListTile(
                leading: const Icon(Icons.call_outlined),
                title: const Text('Group call'),
                subtitle: const Text(
                  'Up to ${Calls.maxPeople} people. Everyone in the call can see '
                  'your IP address',
                ),
                onTap: () => startGroupCall(context, id),
              ),
            TimerTile(chat, enabled: admin),
            if (admin && others.isNotEmpty)
              ListTile(
                leading: const Icon(Icons.person_add_alt),
                title: const Text('Add people'),
                onTap: () => _add(context, engine, others),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 20, 20, 4),
              child: Text(
                '${g.members.length} people',
                style: context.type.titleSmall,
              ),
            ),
            for (final m in g.members.keys)
              ListTile(
                leading: Avatar(m, size: 40),
                title: Text(engine.nameOf(m, inGroup: g)),
                subtitle: m == g.admin ? const Text('Admin') : null,
                trailing: admin && m != engine.me
                    ? IconButton(
                        tooltip: 'Remove from group',
                        icon: const Icon(Icons.close),
                        onPressed: () async {
                          final who = engine.nameOf(m, inGroup: g);
                          if (await confirm(
                            context,
                            title: 'Remove $who?',
                            body:
                                'They keep what they have already received and '
                                'get nothing new.',
                            action: 'Remove',
                          )) {
                            await engine.updateGroup(id, remove: [m]);
                          }
                        },
                      )
                    : null,
              ),
            const SizedBox(height: 12),
            ListTile(
              iconColor: context.colors.error,
              textColor: context.colors.error,
              leading: const Icon(Icons.logout),
              title: Text(g.active ? 'Leave group' : 'Delete group'),
              onTap: () async {
                final nav = Navigator.of(context);
                if (await confirm(
                  context,
                  title: g.active ? 'Leave ${g.name}?' : 'Delete ${g.name}?',
                  body: admin
                      ? 'You are the admin, so the group closes for everyone. '
                            'The chat is deleted from this $device.'
                      : 'The chat is deleted from this $device.',
                  action: g.active ? 'Leave' : 'Delete',
                )) {
                  nav.popUntil((r) => r.isFirst);
                  await engine.leaveGroup(id);
                }
              },
            ),
          ],
        ),
      );
    },
  );

  void _add(BuildContext context, Engine engine, List<Contact> others) {
    final chosen = <String>{};
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (c) => StatefulBuilder(
        builder: (c, set) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: SingleChildScrollView(
                  child: _Picker(others, chosen, () => set(() {})),
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(20),
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: chosen.isEmpty
                        ? null
                        : () {
                            Navigator.pop(c);
                            engine.updateGroup(id, add: chosen.toList());
                          },
                    child: const Text('Add to group'),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Future<String?> askText(
  BuildContext context, {
  required String title,
  String initial = '',
  String? hint,
  String? Function(String)? check,
}) {
  final field = TextEditingController(text: initial);
  String? problem;
  return showDialog<String>(
    context: context,
    builder: (c) => StatefulBuilder(
      builder: (c, set) => AlertDialog(
        title: Text(title),
        titleTextStyle: c.type.titleLarge,
        content: TextField(
          controller: field,
          autofocus: true,
          decoration: InputDecoration(
            hintText: hint,
            errorText: problem,
            errorMaxLines: 3,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              final v = field.text.trim();
              if (v.isEmpty) return;
              final wrong = check?.call(v);
              if (wrong != null) return set(() => problem = wrong);
              Navigator.pop(c, v);
            },
            child: const Text('Save'),
          ),
        ],
      ),
    ),
  );
}
