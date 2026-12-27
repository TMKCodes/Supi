import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../core/engine.dart';
import '../core/move.dart';
import '../lock.dart';
import '../platform.dart';
import 'common.dart';
import 'lock.dart';
import 'scanner.dart';
import 'theme.dart';

/// Explains what moving or linking means, and asks for the passphrase if there is one.
class LeavePage extends StatefulWidget {
  const LeavePage(this.onLeave, {super.key, this.links = false});

  final void Function(String? passphrase) onLeave;

  /// Whether the account stays here too.
  final bool links;

  @override
  State<LeavePage> createState() => _LeavePageState();
}

class _LeavePageState extends State<LeavePage> {
  final field = TextEditingController();
  String? problem;
  bool busy = false;

  @override
  void dispose() {
    field.dispose();
    super.dispose();
  }

  Future<void> _go() async {
    if (busy) return;
    if (!lock.on) return widget.onLeave(null);
    setState(() => busy = true);
    final ok = await lock.unlock(field.text);
    if (!mounted) return;
    if (ok) return widget.onLeave(field.text);
    setState(() {
      busy = false;
      problem = 'That is not the passphrase.';
      field.clear();
    });
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(widget.links ? 'Link a device' : 'Move to another device'),
    ),
    body: ListView(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
      children: [
        Text(
          widget.links
              ? 'The other device gets a copy of your contacts and chats. After '
                    'that, both show the same messages, and each works while the '
                    'other one is off.'
              : 'Your account, contacts and chats go to the other device. Your '
                    'contacts notice nothing.',
          style: context.type.bodyLarge,
        ),
        const SizedBox(height: 12),
        Text(
          widget.links
              ? 'Your contacts can tell how many devices you use. This $device '
                    'stays the main one: only here you can link and remove '
                    'devices.'
              : 'They are then erased from this $device. To use Supi on both, '
                    'choose “Linked devices” instead.',
          style: context.type.bodyLarge,
        ),
        const SizedBox(height: 24),
        _Step(
          Icons.install_mobile_outlined,
          'Install Supi on the other device and choose '
          '${widget.links ? _linkButton : _moveButton}.',
        ),
        const _Step(
          Icons.wifi,
          'Connect both to the same Wi-Fi if you can, and keep Supi open on '
          'both.',
        ),
        const _Step(
          Icons.warning_amber_outlined,
          'Only do this with a device of your own. Whoever has the other one '
          'gets everything.',
        ),
        const SizedBox(height: 16),
        if (lock.on) ...[
          SecretField(field, 'Your passphrase', error: problem, onDone: _go),
          const SizedBox(height: 16),
        ],
        FilledButton(
          onPressed: busy ? null : _go,
          child: Text(busy ? 'Checking…' : 'Continue'),
        ),
      ],
    ),
  );
}

// As the start screen says it.
const _linkButton = '“Link and use both devices”';
const _moveButton = '“Move my account here”';

class _Step extends StatelessWidget {
  const _Step(this.icon, this.text);

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, color: context.hues.quiet),
        const SizedBox(width: 16),
        Expanded(child: Text(text, style: context.type.bodyMedium)),
      ],
    ),
  );
}

/// Follows a move from the code to the end, on either device.
class MovePage extends StatefulWidget {
  const MovePage(this.move, {super.key, required this.onClose});

  final Mover move;
  final VoidCallback onClose;

  @override
  State<MovePage> createState() => _MovePageState();
}

class _MovePageState extends State<MovePage> {
  Mover get move => widget.move;
  final field = TextEditingController();
  String? problem;

  /// The new device shows the code and the old one scans it. Computers have no
  /// scanner, so they show one in any case.
  late bool showing = !move.leaves || onDesktop;

  @override
  void initState() {
    super.initState();
    move.onChange = _changed;
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    // Another page may follow it already.
    if (move.onChange == _changed) move.onChange = null;
    field.dispose();
    super.dispose();
  }

  void _use(String text) {
    try {
      move.use(text);
    } on FormatException catch (e) {
      setState(() => problem = e.message);
    }
  }

  Future<void> _close() async {
    if (move.stage == MoveStage.sending &&
        !await confirm(
          context,
          title: move.links ? 'Stop linking?' : 'Stop moving?',
          body: move.links
              ? 'The new device does not get your account.'
              : 'Nothing changes. Your chats stay on the old device.',
          action: 'Stop',
        )) {
      return;
    }
    widget.onClose();
  }

  @override
  Widget build(BuildContext context) {
    final ends = switch (move.stage) {
      MoveStage.finishing || MoveStage.unsure || MoveStage.done => false,
      _ => true,
    };
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (did, _) {
        if (!did && ends) _close();
      },
      child: Scaffold(
        appBar: AppBar(
          leading: ends
              ? IconButton(
                  tooltip: 'Cancel',
                  icon: const Icon(Icons.close),
                  onPressed: _close,
                )
              : null,
          title: Text(
            !move.leaves
                ? (move.links ? 'Link this $device' : 'Move to this $device')
                : move.links
                ? 'Link a device'
                : 'Move to another device',
          ),
        ),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
          children: _body(context),
        ),
      ),
    );
  }

  List<Widget> _body(BuildContext context) => switch (move.stage) {
    MoveStage.code => showing ? _show(context) : _scan(context),
    MoveStage.linking => _wait(context, 'Connecting the two devices', null),
    MoveStage.compare => _compare(context),
    MoveStage.sending => _wait(
      context,
      move.leaves ? 'Sending your chats' : 'Receiving your chats',
      move.progress,
    ),
    MoveStage.finishing => _wait(context, 'Almost done', null),
    MoveStage.done => _say(
      context,
      Icons.check_circle_outline,
      move.links
          ? 'Linked'
          : move.leaves
          ? 'You have moved'
          : 'Welcome to your new device',
      move.links
          ? 'Both devices now use your account. It can take a few minutes until '
                'every contact has met the new one.'
          : move.leaves
          ? 'Everything is on the other device now, and erased from this one.'
          : 'Your chats are here, and the old device is no longer used.',
      [FilledButton(onPressed: widget.onClose, child: const Text('Done'))],
    ),
    MoveStage.failed => _say(
      context,
      Icons.error_outline,
      move.links ? 'Not linked' : 'Not moved',
      move.problem ?? '',
      [FilledButton(onPressed: widget.onClose, child: const Text('Close'))],
    ),
    MoveStage.unsure when move.leaves => _say(
      context,
      Icons.help_outline,
      'Did it arrive?',
      'The other device has not answered yet. This one no longer uses your '
          'account. Look at the other device before you decide.',
      [FilledButton(onPressed: widget.onClose, child: const Text('Decide'))],
    ),
    MoveStage.unsure => _say(
      context,
      Icons.help_outline,
      'Look at the old device',
      'Everything has arrived, but the old device stopped answering. If it asks '
          '“Did it arrive?” or says that you have moved, use your account here. If '
          'it still shows your chats, do not. The account breaks when two devices '
          'use it.',
      [
        FilledButton(
          onPressed: move.takeOver,
          child: const Text('The old one gave it up, use it here'),
        ),
        const SizedBox(height: 12),
        OutlinedButton(
          onPressed: widget.onClose,
          child: const Text('Keep it on the old device'),
        ),
      ],
    ),
  };

  List<Widget> _say(
    BuildContext context,
    IconData icon,
    String title,
    String text,
    List<Widget> buttons,
  ) => [
    const SizedBox(height: 32),
    Icon(icon, size: 56, color: context.colors.primary),
    const SizedBox(height: 20),
    Text(title, style: context.type.headlineSmall, textAlign: TextAlign.center),
    const SizedBox(height: 8),
    Text(text, style: context.type.bodyLarge, textAlign: TextAlign.center),
    const SizedBox(height: 28),
    ...buttons,
  ];

  List<Widget> _wait(BuildContext context, String title, double? share) => [
    const SizedBox(height: 48),
    Text(title, style: context.type.headlineSmall, textAlign: TextAlign.center),
    const SizedBox(height: 24),
    LinearProgressIndicator(value: share),
    const SizedBox(height: 24),
    Text(
      share == null
          ? 'Keep Supi open on both devices.'
          : '${(share * 100).floor()} %. Keep Supi open on both devices.',
      style: context.type.bodyMedium,
      textAlign: TextAlign.center,
    ),
  ];

  List<Widget> _compare(BuildContext context) => [
    const SizedBox(height: 32),
    Text(
      move.leaves
          ? 'Does the other device show this number?'
          : 'Compare this number, then confirm on the old device',
      style: context.type.headlineSmall,
      textAlign: TextAlign.center,
    ),
    const SizedBox(height: 28),
    Text(
      move.digits!,
      semanticsLabel: move.digits!.split('').join(' '),
      style: context.type.displayMedium!.copyWith(
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
      textAlign: TextAlign.center,
    ),
    const SizedBox(height: 28),
    if (move.leaves) ...[
      FilledButton(
        onPressed: () => move.confirm(true),
        child: Text(move.links ? 'Yes, link it' : 'Yes, move everything'),
      ),
      const SizedBox(height: 12),
      OutlinedButton(
        onPressed: () => move.confirm(false),
        child: const Text('No, it is different'),
      ),
    ],
  ];

  Widget _other(String text) => TextButton(
    onPressed: () => setState(() {
      showing = !showing;
      problem = null;
    }),
    child: Text(text),
  );

  List<Widget> _show(BuildContext context) => [
    Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: AspectRatio(
          aspectRatio: 1,
          child: Container(
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(20),
            ),
            padding: const EdgeInsets.all(20),
            child: QrImageView(
              data: move.code,
              padding: EdgeInsets.zero,
              semanticsLabel: 'Code for moving',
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
      ),
    ),
    const SizedBox(height: 24),
    Text(
      move.leaves
          ? 'Scan this with the new device'
          : 'Scan this with your other device',
      style: context.type.headlineSmall,
    ),
    const SizedBox(height: 8),
    Text(
      move.leaves
          ? 'There, choose ${move.links ? _linkButton : _moveButton}, then '
                '“Scan or paste a code instead”.'
          : move.links
          ? 'There, open Settings, then “Linked devices” and “Link a device”. '
                'Both devices then have the same chats.'
          : 'There, open Settings and choose “Move to another device”. The '
                'account is then erased from it.',
      style: context.type.bodyLarge!.copyWith(color: context.hues.quiet),
    ),
    if (!move.online) ...[
      const SizedBox(height: 12),
      Text('Connecting…', style: context.type.bodyMedium),
    ],
    const SizedBox(height: 24),
    OutlinedButton(
      onPressed: () {
        Clipboard.setData(ClipboardData(text: move.code));
        toast(context, 'Code copied');
      },
      child: const Text('Copy code'),
    ),
    const SizedBox(height: 8),
    _other(onDesktop ? 'Paste a code instead' : 'Scan or paste a code instead'),
  ];

  List<Widget> _scan(BuildContext context) => [
    if (!onDesktop)
      AspectRatio(
        aspectRatio: 1,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(20),
          child: ColoredBox(
            color: const Color(0xff24142d),
            child: Scanner(_use),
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
        labelText: onDesktop ? 'Paste the code' : 'Or paste the code',
        errorText: problem,
        errorMaxLines: 3,
      ),
      onChanged: (_) => setState(() => problem = null),
    ),
    const SizedBox(height: 12),
    FilledButton(
      onPressed: field.text.trim().isEmpty ? null : () => _use(field.text),
      child: const Text('Continue'),
    ),
    const SizedBox(height: 8),
    _other('Show a code instead'),
  ];
}

/// This user's devices, and on the main one the way to change them.
class DevicesPage extends StatelessWidget {
  const DevicesPage(this.onLink, {super.key});

  final void Function(String? passphrase) onLink;

  @override
  Widget build(BuildContext context) => Live(
    builder: (context, engine) {
      final all = engine.ownDevices;
      return Scaffold(
        appBar: AppBar(title: const Text('Linked devices')),
        body: ListView(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
              child: Text(
                'Use your account on up to ${DeviceList.most} devices. Each has '
                'keys of its own and works while the others are off.',
                style: context.type.bodyMedium,
              ),
            ),
            for (final d in all)
              ListTile(
                leading: Icon(
                  d.name.contains('computer') || d.name == 'Mac'
                      ? Icons.computer
                      : Icons.smartphone,
                ),
                title: Text(d.name),
                subtitle: switch ((d.isThis, d.isMain)) {
                  (true, true) => const Text('This device, main'),
                  (true, false) => const Text('This device'),
                  (false, true) => const Text('Main'),
                  _ => null,
                },
                trailing: !engine.isMain || d.isMain
                    ? null
                    : IconButton(
                        tooltip: 'Remove ${d.name}',
                        icon: const Icon(Icons.close),
                        onPressed: () => _remove(context, engine, d),
                      ),
              ),
            Padding(
              padding: const EdgeInsets.all(20),
              child: engine.canLink
                  ? FilledButton(
                      onPressed: () =>
                          push(context, LeavePage(onLink, links: true)),
                      child: const Text('Link a device'),
                    )
                  : Text(
                      engine.isMain
                          ? 'Remove a device to link another one.'
                          : 'You can link and remove devices on the main one.',
                      style: context.type.bodySmall,
                    ),
            ),
          ],
        ),
      );
    },
  );

  Future<void> _remove(BuildContext context, Engine e, OwnDevice d) async {
    if (await confirm(
      context,
      title: 'Remove ${d.name}?',
      body:
          'It gets no more messages, and erases your account when it goes '
          'online. Until then, whoever has it can still read what is on it.',
      action: 'Remove',
    )) {
      await e.removeDevice(d.id);
    }
  }
}

/// Shown on a device that gave its account away without hearing the end of it.
class MovedAwayPage extends StatelessWidget {
  const MovedAwayPage({super.key, required this.onErase, required this.onStay});

  final VoidCallback onErase, onStay;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          const SizedBox(height: 32),
          Text('Did it arrive?', style: context.type.headlineMedium),
          const SizedBox(height: 12),
          Text(
            'This $device gave your account to another device, but never heard '
            'whether it took over. Open Supi there. If your chats are there, erase '
            'this one. If not, keep your account here.',
            style: context.type.bodyLarge,
          ),
          const SizedBox(height: 28),
          FilledButton(
            onPressed: () async {
              if (await confirm(
                context,
                title: 'Erase this $device?',
                body:
                    'If the chats are not on the other device, they are gone '
                    'for good.',
                action: 'Erase',
              )) {
                onErase();
              }
            },
            child: Text('Erase this $device'),
          ),
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: () async {
              if (await confirm(
                context,
                title: 'Use your account here again?',
                body:
                    'Only do this if the other device does not have it. When two '
                    'devices use the account, messages get lost.',
                action: 'Use it here',
              )) {
                onStay();
              }
            },
            child: const Text('Keep my account here'),
          ),
        ],
      ),
    ),
  );
}
