import 'package:flutter/material.dart';

import '../core/safe.dart';
import '../lock.dart';
import '../platform.dart';
import 'common.dart';
import 'theme.dart';

/// Hides every page while nobody is supposed to see them. Goes below the call
/// page, so that a call can be answered while Supi is locked.
class LockLayer extends StatelessWidget {
  const LockLayer({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: lock,
    // The app below stays the same widget, so that no page loses its state.
    builder: (context, _) {
      // Once locked, the page below is the one that asks for the passphrase.
      final hidden = lock.closed && !lock.locked;
      return Stack(
        fit: StackFit.expand,
        children: [
          ExcludeFocus(
            excluding: hidden,
            child: Offstage(
              offstage: hidden,
              child: TickerMode(enabled: !hidden, child: child),
            ),
          ),
          if (hidden) const Scaffold(body: Center(child: _Padlock())),
        ],
      );
    },
  );
}

class _Padlock extends StatelessWidget {
  const _Padlock();

  @override
  Widget build(BuildContext context) =>
      Icon(Icons.lock_outline, size: 56, color: context.colors.primary);
}

/// A field that no keyboard is supposed to learn from.
class SecretField extends StatefulWidget {
  const SecretField(
    this.controller,
    this.label, {
    super.key,
    this.error,
    this.onDone,
  });

  final TextEditingController controller;
  final String label;
  final String? error;
  final VoidCallback? onDone;

  @override
  State<SecretField> createState() => _SecretState();
}

class _SecretState extends State<SecretField> {
  bool shown = false;

  @override
  Widget build(BuildContext context) => TextField(
    controller: widget.controller,
    obscureText: !shown,
    autocorrect: false,
    enableSuggestions: false,
    enableIMEPersonalizedLearning: false,
    keyboardType: TextInputType.visiblePassword,
    onSubmitted: widget.onDone == null ? null : (_) => widget.onDone!(),
    decoration: InputDecoration(
      labelText: widget.label,
      errorText: widget.error,
      errorMaxLines: 3,
      suffixIcon: IconButton(
        tooltip: shown ? 'Hide' : 'Show',
        icon: Icon(
          shown ? Icons.visibility_off_outlined : Icons.visibility_outlined,
        ),
        onPressed: () => setState(() => shown = !shown),
      ),
    ),
  );
}

/// Shown instead of the chats until the passphrase has been given.
class UnlockPage extends StatefulWidget {
  const UnlockPage({super.key, required this.onErase});

  final VoidCallback onErase;

  @override
  State<UnlockPage> createState() => _UnlockPageState();
}

class _UnlockPageState extends State<UnlockPage> {
  final field = TextEditingController();
  String? problem;
  bool busy = false;

  @override
  void dispose() {
    field.dispose();
    super.dispose();
  }

  Future<void> _go() async {
    if (busy || field.text.isEmpty) return;
    setState(() {
      busy = true;
      problem = null;
    });
    final ok = await lock.unlock(field.text);
    if (!mounted) return;
    setState(() {
      busy = false;
      if (!ok) problem = 'That is not the passphrase.';
      field.clear();
    });
  }

  Future<void> _forgotten() async {
    final sure = await confirm(
      context,
      title: 'Erase everything?',
      body:
          'Without the passphrase nobody can open your messages. You can only '
          'start over, which deletes all chats, contacts and keys on this '
          '$device.',
      action: 'Erase',
    );
    if (sure) widget.onErase();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const _Padlock(),
              const SizedBox(height: 20),
              Text(
                'Supi is locked',
                textAlign: TextAlign.center,
                style: context.type.headlineSmall,
              ),
              const SizedBox(height: 8),
              Text(
                'Messages and calls still arrive.',
                textAlign: TextAlign.center,
                style: context.type.bodyMedium,
              ),
              const SizedBox(height: 28),
              SecretField(field, 'Passphrase', error: problem, onDone: _go),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: busy ? null : _go,
                child: Text(busy ? 'Unlocking…' : 'Unlock'),
              ),
              const SizedBox(height: 8),
              TextButton(
                onPressed: busy ? null : _forgotten,
                child: const Text('Forgot the passphrase?'),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

/// Sets or changes the passphrase, or with [remove] takes it away.
class PassphrasePage extends StatefulWidget {
  const PassphrasePage({super.key, this.remove = false});

  final bool remove;

  @override
  State<PassphrasePage> createState() => _PassphrasePageState();
}

class _PassphrasePageState extends State<PassphrasePage> {
  final had = lock.on;
  final current = TextEditingController();
  final first = TextEditingController();
  final second = TextEditingController();
  String? wrongCurrent, wrongFirst, wrongSecond;
  bool busy = false;

  @override
  void dispose() {
    current.dispose();
    first.dispose();
    second.dispose();
    super.dispose();
  }

  Future<void> _go() async {
    if (busy) return;
    setState(() {
      wrongCurrent = null;
      wrongFirst = !widget.remove && first.text.length < Safe.minLength
          ? 'Use at least ${Safe.minLength} characters.'
          : null;
      wrongSecond = !widget.remove && first.text != second.text
          ? 'These two are not the same.'
          : null;
    });
    if (wrongFirst != null || wrongSecond != null) return;
    setState(() => busy = true);
    var ok = true;
    try {
      ok = !had || await lock.unlock(current.text);
      if (ok) await lock.setPassphrase(widget.remove ? null : first.text);
    } catch (_) {
      if (!mounted) return;
      setState(() => busy = false);
      return toast(context, 'That did not work. Nothing was changed.');
    }
    if (!mounted) return;
    if (!ok) {
      return setState(() {
        busy = false;
        wrongCurrent = 'That is not the passphrase.';
      });
    }
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !busy,
    child: Scaffold(
      appBar: AppBar(
        title: Text(
          widget.remove
              ? 'Turn off app lock'
              : had
              ? 'Change passphrase'
              : 'Set a passphrase',
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
        children: [
          Text(
            widget.remove
                ? 'Your messages stay encrypted on this $device, but the key '
                      'will be on it too.'
                : 'Your messages are encrypted with it. Somebody who has this '
                      '$device cannot read them without it, even if they know '
                      'how to unlock the $device. A few random words are easier '
                      'to remember and harder to guess than a short password.',
            style: context.type.bodyLarge,
          ),
          if (!widget.remove) ...[
            const SizedBox(height: 12),
            Text(
              'If you forget it, your messages are gone. Nobody can reset it.',
              style: context.type.titleSmall,
            ),
          ],
          const SizedBox(height: 24),
          if (had) ...[
            SecretField(current, 'Current passphrase', error: wrongCurrent),
            const SizedBox(height: 16),
          ],
          if (!widget.remove) ...[
            SecretField(first, 'New passphrase', error: wrongFirst),
            const SizedBox(height: 16),
            SecretField(
              second,
              'The same again',
              error: wrongSecond,
              onDone: _go,
            ),
            const SizedBox(height: 16),
          ],
          FilledButton(
            onPressed: busy ? null : _go,
            child: Text(
              busy
                  ? 'Encrypting…'
                  : widget.remove
                  ? 'Turn off'
                  : 'Save',
            ),
          ),
        ],
      ),
    ),
  );
}

const _choices = [
  Duration(minutes: 1),
  Duration(minutes: 5),
  Duration(minutes: 30),
  Duration(hours: 4),
  null,
];

String _describe(Duration? d) => d == null
    ? 'Only when the $device or Supi restarts'
    : d.inHours > 0
    ? 'After ${d.inHours} hours away'
    : 'After ${d.inMinutes} minute${d.inMinutes == 1 ? '' : 's'} away';

class LockSettingsPage extends StatelessWidget {
  const LockSettingsPage({super.key});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: lock,
    builder: (context, _) => Scaffold(
      appBar: AppBar(title: const Text('App lock')),
      body: ListView(
        children: [
          ListTile(
            leading: const Icon(Icons.lock_outline),
            title: const Text('Lock now'),
            onTap: lock.now,
          ),
          ListTile(
            leading: const Icon(Icons.password_outlined),
            title: const Text('Change passphrase'),
            onTap: () => push(context, const PassphrasePage()),
          ),
          ListTile(
            leading: const Icon(Icons.lock_open_outlined),
            title: const Text('Turn off'),
            onTap: () => push(context, const PassphrasePage(remove: true)),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 20, 20, 4),
            child: Text('Lock by itself', style: context.type.titleSmall),
          ),
          // Compared as seconds, because "only when restarted" is a choice too.
          RadioGroup<int>(
            groupValue: lock.after?.inSeconds ?? -1,
            onChanged: (v) =>
                lock.setAfter(v! < 0 ? null : Duration(seconds: v)),
            child: Column(
              children: [
                for (final d in _choices)
                  RadioListTile(
                    value: d?.inSeconds ?? -1,
                    title: Text(_describe(d)),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(20),
            child: Text(
              'While locked, calls still ring and you still get notifications. '
              'New messages are encrypted at once and can only be read after '
              'unlocking.',
              style: context.type.bodySmall,
            ),
          ),
        ],
      ),
    ),
  );
}

class LockTile extends StatelessWidget {
  const LockTile({super.key});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: lock,
    builder: (context, _) => ListTile(
      leading: const Icon(Icons.lock_outline),
      title: const Text('App lock'),
      subtitle: Text(
        lock.on
            ? _describe(lock.after)
            : 'Off. Encrypt your messages with a passphrase',
      ),
      onTap: () => push(
        context,
        lock.on ? const LockSettingsPage() : const PassphrasePage(),
      ),
    ),
  );
}
