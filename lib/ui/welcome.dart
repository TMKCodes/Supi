import '../platform.dart';

import 'package:flutter/material.dart';

import 'common.dart';
import 'theme.dart';

class WelcomePage extends StatefulWidget {
  const WelcomePage({
    super.key,
    required this.onCreate,
    this.onArrive,
    this.notice,
  });

  final void Function(String name) onCreate;

  /// For somebody who has an account on another device. True links the two, false
  /// moves it here.
  final void Function(bool link)? onArrive;

  /// Why there is no account here any more.
  final String? notice;

  @override
  State<WelcomePage> createState() => _WelcomePageState();
}

class _WelcomePageState extends State<WelcomePage> {
  final name = TextEditingController();

  @override
  void dispose() {
    name.dispose();
    super.dispose();
  }

  void _go() {
    if (name.text.trim().isNotEmpty) widget.onCreate(name.text);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: LayoutBuilder(
        builder: (context, box) => SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 32, 24, 24),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: box.maxHeight - 56),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Align(
                  alignment: Alignment.centerLeft,
                  child: ValueListenableBuilder(
                    valueListenable: name,
                    // Redraws as you type. The real pattern comes from your key.
                    builder: (_, v, _) =>
                        Avatar('welcome${v.text.trim()}', size: 112),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 32),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Chat with nobody in the middle',
                        style: context.type.displaySmall,
                      ),
                      const SizedBox(height: 14),
                      if (widget.notice case final n?) ...[
                        Text(n, style: context.type.titleMedium),
                        const SizedBox(height: 14),
                      ],
                      Text(
                        'No phone number, email or account. Your keys are made '
                        'on this $device, and only you decide where they go.',
                        style: context.type.bodyLarge,
                      ),
                    ],
                  ),
                ),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextField(
                      controller: name,
                      textCapitalization: TextCapitalization.words,
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => _go(),
                      decoration: const InputDecoration(
                        labelText: 'Your name',
                        helperText: 'Shown to the people you chat with',
                      ),
                    ),
                    const SizedBox(height: 16),
                    ValueListenableBuilder(
                      valueListenable: name,
                      builder: (_, v, _) => FilledButton(
                        onPressed: v.text.trim().isEmpty ? null : _go,
                        child: const Text('Start'),
                      ),
                    ),
                    if (widget.onArrive != null) ...[
                      const SizedBox(height: 24),
                      Text(
                        'Already have Supi on another device?',
                        style: context.type.titleMedium,
                      ),
                      const SizedBox(height: 12),
                      OutlinedButton(
                        onPressed: () => widget.onArrive!(true),
                        child: const Text('Link and use both devices'),
                      ),
                      const SizedBox(height: 8),
                      OutlinedButton(
                        onPressed: () => widget.onArrive!(false),
                        child: const Text('Move my account here'),
                      ),
                    ],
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

class TroublePage extends StatelessWidget {
  const TroublePage({
    super.key,
    required this.keyMissing,
    required this.onRetry,
    required this.onErase,
  });

  final bool keyMissing;
  final VoidCallback onRetry;
  final VoidCallback onErase;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.end,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Your chats could not be opened',
              style: context.type.headlineMedium,
            ),
            const SizedBox(height: 12),
            Text(
              keyMissing
                  ? 'The key that unlocks them is no longer on this $device. '
                        'Without it they cannot be recovered.'
                  : 'Nothing has been deleted. Restart your $device and try '
                        'again before starting over.',
              style: context.type.bodyLarge,
            ),
            const SizedBox(height: 28),
            FilledButton(onPressed: onRetry, child: const Text('Try again')),
            const SizedBox(height: 12),
            OutlinedButton(
              onPressed: () async {
                if (await confirm(
                  context,
                  title: 'Erase everything?',
                  body:
                      'This deletes all chats, contacts and keys on this $device.',
                  action: 'Erase',
                )) {
                  onErase();
                }
              },
              child: const Text('Start over'),
            ),
          ],
        ),
      ),
    ),
  );
}
