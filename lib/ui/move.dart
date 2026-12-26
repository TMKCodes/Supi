import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../core/move.dart';
import '../lock.dart';
import '../platform.dart';
import 'common.dart';
import 'lock.dart';
import 'scanner.dart';
import 'theme.dart';

/// Explains what moving means, and asks for the passphrase if there is one.
class LeavePage extends StatefulWidget {
  const LeavePage(this.onLeave, {super.key});

  final void Function(String? passphrase) onLeave;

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
    appBar: AppBar(title: const Text('Move to another device')),
    body: ListView(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
      children: [
        Text(
          'Your account, contacts and chats go to the other device. Your '
          'contacts notice nothing.',
          style: context.type.bodyLarge,
        ),
        const SizedBox(height: 12),
        Text(
          'They are then erased from this $device, because Supi can only be on '
          'one device at a time.',
          style: context.type.bodyLarge,
        ),
        const SizedBox(height: 24),
        const _Step(
          Icons.install_mobile_outlined,
          'Install Supi on the other device and choose “Move from another '
          'device”.',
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
          title: 'Stop moving?',
          body: 'Nothing changes. Your chats stay on the old device.',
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
            move.leaves ? 'Move to another device' : 'Move from another device',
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
      move.leaves ? 'You have moved' : 'Welcome to your new device',
      move.leaves
          ? 'Everything is on the other device now, and erased from this one.'
          : 'Your chats are here, and the old device is no longer used.',
      [FilledButton(onPressed: widget.onClose, child: const Text('Done'))],
    ),
    MoveStage.failed => _say(
      context,
      Icons.error_outline,
      'Not moved',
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
        child: const Text('Yes, move everything'),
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
          : 'Scan this with the old device',
      style: context.type.headlineSmall,
    ),
    const SizedBox(height: 8),
    Text(
      move.leaves
          ? 'There, choose “Move from another device”, then “Scan or paste a '
                'code instead”.'
          : 'There, open Settings and choose “Move to another device”.',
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
