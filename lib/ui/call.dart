import 'dart:async';

import 'package:flutter/material.dart';

import '../call.dart';
import '../core/engine.dart';
import '../platform.dart';
import 'common.dart';
import 'media.dart';
import 'home.dart';
import 'theme.dart';

/// Calls [contact], or explains why that is not possible yet.
void startCall(BuildContext context, String contact, {bool video = false}) {
  final engine = EngineScope.of(context);
  if (calls.busy) return toast(context, 'You are already in a call.');
  if (!engine.isQuantumSafe(contact)) {
    return toast(
      context,
      'Encryption with ${engine.nameOf(contact)} is still being set up.',
    );
  }
  unawaited(VoicePlayer.instance.stop());
  FocusManager.instance.primaryFocus?.unfocus();
  unawaited(calls.start(contact, video: video));
}

/// Rings the whole group, or joins the call that is on in it.
void startGroupCall(BuildContext context, String group) {
  if (calls.busy) return toast(context, 'You are already in a call.');
  unawaited(VoicePlayer.instance.stop());
  FocusManager.instance.primaryFocus?.unfocus();
  unawaited(calls.startGroup(group));
}

/// Shown in a group's chat while others are in a call.
class OngoingCall extends StatelessWidget {
  const OngoingCall(this.group, {super.key});

  final String group;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: calls,
    builder: (context, _) {
      final n = calls.inCall(group);
      if (n == 0 || calls.current?.chat == group) return const SizedBox();
      return Container(
        color: context.hues.landed,
        padding: const EdgeInsets.fromLTRB(20, 6, 12, 6),
        child: Row(
          children: [
            const Icon(Icons.groups_outlined),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                n == 1 ? '1 person in a call' : '$n people in a call',
                style: context.type.titleSmall,
              ),
            ),
            TextButton(
              onPressed: () => startGroupCall(context, group),
              child: const Text('Join'),
            ),
          ],
        ),
      );
    },
  );
}

String _clock(Duration d) {
  final s = d.inSeconds, h = s ~/ 3600;
  String two(int n) => '$n'.padLeft(2, '0');
  return '${h > 0 ? '$h:${two(s ~/ 60 % 60)}' : '${s ~/ 60}'}:${two(s % 60)}';
}

String _status(Call c) => switch (c.stage) {
  CallStage.calling => c.isGroup ? 'Waiting for others…' : 'Calling…',
  CallStage.ringing => 'Ringing…',
  CallStage.incoming =>
    c.isGroup
        ? 'Group call from ${calls.callerName(c)}'
        : c.isVideo
        ? 'Incoming video call'
        : 'Incoming voice call',
  CallStage.connecting => 'Connecting…',
  CallStage.talking => _clock(c.length),
  CallStage.lost => 'Reconnecting…',
  CallStage.over => c.ending ?? 'Call ended',
};

/// Keeps a call above every page of the app.
class CallLayer extends StatelessWidget {
  const CallLayer({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: calls,
    // The app below stays the same widget, so that no page loses its state.
    builder: (context, _) {
      final call = calls.current;
      final covers = call != null && calls.shown;
      final aside = call != null && !calls.shown;
      return Column(
        children: [
          if (aside) _Aside(call),
          Expanded(
            key: const ValueKey('app'),
            child: MediaQuery.removePadding(
              context: context,
              removeTop: aside,
              child: Stack(
                children: [
                  ExcludeFocus(
                    excluding: covers,
                    child: ExcludeSemantics(excluding: covers, child: child),
                  ),
                  if (covers)
                    Positioned.fill(child: CallPage(call, key: ValueKey(call))),
                ],
              ),
            ),
          ),
        ],
      );
    },
  );
}

/// Redraws every second, for the length of the call.
class _Ticking extends StatefulWidget {
  const _Ticking(this.builder);

  final WidgetBuilder builder;

  @override
  State<_Ticking> createState() => _TickingState();
}

class _TickingState extends State<_Ticking> {
  late final Timer _timer = Timer.periodic(
    const Duration(seconds: 1),
    (_) => setState(() {}),
  );

  @override
  void initState() {
    super.initState();
    _timer;
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context);
}

class _Aside extends StatelessWidget {
  const _Aside(this.call);

  final Call call;

  @override
  Widget build(BuildContext context) => Material(
    color: context.colors.primary,
    child: InkWell(
      onTap: () => calls.show(true),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          child: _Ticking(
            (context) => Row(
              children: [
                Icon(Icons.call, size: 18, color: context.colors.onPrimary),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Return to call with ${call.name}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.type.labelLarge!.copyWith(
                      color: context.colors.onPrimary,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Text(
                  _status(call),
                  style: context.type.labelLarge!.copyWith(
                    color: context.colors.onPrimary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

class CallPage extends StatelessWidget {
  const CallPage(this.call, {super.key});

  final Call call;

  @override
  Widget build(BuildContext context) {
    final Engine engine = EngineScope.of(context);
    final verified = engine.contact(call.chat)?.verified ?? false;
    if (call.hasPicture) return _Seen(call, verified: verified);
    return Scaffold(
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, box) => SingleChildScrollView(
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: box.maxHeight),
              child: IntrinsicHeight(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(24, 8, 24, 32),
                  child: Column(
                    children: [
                      Align(
                        alignment: Alignment.centerLeft,
                        child: call.isOver || call.stage == CallStage.incoming
                            ? const SizedBox(height: 48)
                            : TextButton.icon(
                                onPressed: () => calls.show(false),
                                icon: const Icon(Icons.expand_more),
                                label: const Text('Back to chats'),
                              ),
                      ),
                      const Spacer(),
                      Avatar(call.chat, size: call.peers.length > 1 ? 88 : 144),
                      const SizedBox(height: 24),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              call.name,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                              style: context.type.headlineMedium,
                            ),
                          ),
                          if (verified) ...[
                            const SizedBox(width: 6),
                            const VerifiedMark(),
                          ],
                        ],
                      ),
                      const SizedBox(height: 8),
                      _Ticking(
                        (context) => Semantics(
                          liveRegion: call.stage != CallStage.talking,
                          child: Text(
                            _status(call),
                            textAlign: TextAlign.center,
                            style: context.type.bodyLarge!.copyWith(
                              color: context.hues.quiet,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                      ),
                      if (call.hint != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Semantics(
                            liveRegion: true,
                            child: Text(
                              call.hint!,
                              textAlign: TextAlign.center,
                              style: context.type.bodyMedium,
                            ),
                          ),
                        ),
                      if (call.isGroup && call.peers.isNotEmpty) _People(call),
                      const Spacer(flex: 2),
                      const SizedBox(height: 24),
                      CallButtons(call),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The other person over the whole page, and oneself in a corner.
class _Seen extends StatelessWidget {
  const _Seen(this.call, {required this.verified});

  final Call call;
  final bool verified;

  @override
  Widget build(BuildContext context) {
    final line = call.line!;
    const white = Colors.white;
    return Theme(
      data: burrowTheme(Brightness.dark),
      child: Builder(
        builder: (context) => Scaffold(
          backgroundColor: Colors.black,
          body: Stack(
            fit: StackFit.expand,
            children: [
              if (call.theirCamera && call.stage != CallStage.connecting)
                Semantics(
                  container: true,
                  label: 'Video of ${call.name}',
                  child: line.picture(mine: false),
                )
              else
                Center(child: Avatar(call.chat, size: 144)),
              // Keeps the words readable on any picture.
              const IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      stops: [0, 0.2, 0.7, 1],
                      colors: [
                        Color(0xa6000000),
                        Color(0x00000000),
                        Color(0x00000000),
                        Color(0xa6000000),
                      ],
                    ),
                  ),
                ),
              ),
              SafeArea(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                  child: Column(
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          IconButton(
                            color: white,
                            onPressed: () => calls.show(false),
                            // A tooltip cannot be shown above the app's pages.
                            icon: const Icon(
                              Icons.expand_more,
                              semanticLabel: 'Back to chats',
                            ),
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Flexible(
                                      child: Text(
                                        call.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: context.type.titleLarge!
                                            .copyWith(color: white),
                                      ),
                                    ),
                                    if (verified) ...[
                                      const SizedBox(width: 6),
                                      const VerifiedMark(),
                                    ],
                                  ],
                                ),
                                _Ticking(
                                  (context) => Text(
                                    call.hint ?? _status(call),
                                    style: context.type.bodyMedium!.copyWith(
                                      color: white,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (call.showsMe)
                            Semantics(
                              container: true,
                              label: 'Your own video',
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(12),
                                child: SizedBox(
                                  width: 96,
                                  height: 136,
                                  child: line.picture(mine: true),
                                ),
                              ),
                            ),
                        ],
                      ),
                      const Spacer(),
                      CallButtons(call),
                    ],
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

class CallButtons extends StatelessWidget {
  const CallButtons(this.call, {super.key});

  final Call call;

  @override
  Widget build(BuildContext context) {
    final red = context.colors.error, onRed = context.colors.onError;
    if (call.isOver) return const SizedBox(height: 104);
    if (call.stage == CallStage.incoming) {
      return Row(
        mainAxisAlignment: MainAxisAlignment.spaceAround,
        children: [
          _Round('Decline', Icons.call_end, calls.hangUp, red, onRed),
          if (call.isVideo)
            _Round(
              'Camera off',
              Icons.videocam_off,
              () => calls.answer(camera: false),
              context.colors.surfaceContainerHighest,
              context.colors.onSurface,
            ),
          _Round(
            'Answer',
            call.isVideo ? Icons.videocam : Icons.call,
            calls.answer,
            context.hues.verified,
            context.colors.surface,
          ),
        ],
      );
    }
    Widget toggle(String label, IconData icon, bool on, VoidCallback act) =>
        _Round(
          label,
          icon,
          act,
          on ? context.colors.primary : context.colors.surfaceContainerHighest,
          on ? context.colors.onPrimary : context.colors.onSurface,
          on: on,
        );
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceAround,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!onDesktop)
          toggle('Speaker', Icons.volume_up, call.speaker, calls.speaker),
        if (!call.isGroup)
          toggle('Camera', Icons.videocam, call.camera, calls.camera),
        if (call.showsMe && !onDesktop)
          _Round(
            'Turn',
            Icons.cameraswitch_outlined,
            calls.flip,
            context.colors.surfaceContainerHighest,
            context.colors.onSurface,
          ),
        toggle('Mute', Icons.mic_off, call.muted, calls.mute),
        _Round('Hang up', Icons.call_end, calls.hangUp, red, onRed),
      ],
    );
  }
}

class _Round extends StatelessWidget {
  const _Round(
    this.label,
    this.icon,
    this.act,
    this.color,
    this.onColor, {
    this.on,
  });

  final String label;
  final IconData icon;
  final VoidCallback act;
  final Color color, onColor;
  final bool? on;

  @override
  Widget build(BuildContext context) => Expanded(
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Semantics(
        button: true,
        toggled: on,
        label: label,
        onTap: act,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: act,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Material(
                color: color,
                shape: const CircleBorder(),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: act,
                  // Up to five fit next to each other.
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 72),
                    child: AspectRatio(
                      aspectRatio: 1,
                      child: Icon(icon, size: 28, color: onColor),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              FittedBox(
                fit: BoxFit.scaleDown,
                // Else short words would end up larger than long ones.
                child: MediaQuery.withClampedTextScaling(
                  maxScaleFactor: 1.2,
                  child: Text(
                    label,
                    maxLines: 1,
                    style: context.type.labelLarge,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

/// Who else is in the group call.
class _People extends StatelessWidget {
  const _People(this.call);

  final Call call;

  @override
  Widget build(BuildContext context) {
    final engine = EngineScope.of(context);
    final group = engine.group(call.chat);
    return Padding(
      padding: const EdgeInsets.only(top: 28),
      child: Wrap(
        alignment: WrapAlignment.center,
        spacing: 12,
        runSpacing: 16,
        children: [
          for (final p in call.peers.values)
            SizedBox(
              width: 92,
              child: MergeSemantics(
                child: Column(
                  children: [
                    Opacity(
                      opacity: p.state == PeerState.on ? 1 : 0.45,
                      child: Avatar(p.contact, size: 60),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      engine.nameOf(p.contact, inGroup: group),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: context.type.labelMedium,
                    ),
                    if (p.state != PeerState.on)
                      Text(
                        switch (p.state) {
                          PeerState.lost => 'Reconnecting…',
                          PeerState.failed => 'No connection',
                          _ => 'Connecting…',
                        },
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.type.labelSmall,
                      ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}
