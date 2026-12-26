import 'package:flutter/material.dart';

import '../core/engine.dart';
import '../core/invite.dart';
import '../core/relay_pool.dart';
import '../core/store.dart';
import '../lock.dart';
import '../notify.dart';
import '../platform.dart';
import 'common.dart';
import 'lock.dart';
import 'media.dart';
import 'move.dart';
import 'people.dart';
import 'theme.dart';

/// Needs two answers from the user: showing notifications, and staying
/// connected while the phone sleeps.
Future<void> turnOnNotifications(BuildContext context, Notifier n) async {
  await n.enable();
  if (!n.on) {
    if (context.mounted) {
      toast(context, 'Allow notifications for Supi in your $device settings.');
    }
  } else if (!n.unrestricted) {
    await n.openBatterySettings();
  }
}

class SettingsPage extends StatelessWidget {
  const SettingsPage({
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
    builder: (context, engine) => Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        children: [
          _Me(engine),
          if (notifier?.supported ?? false) _NotificationTiles(notifier!),
          SwitchListTile(
            secondary: const Icon(Icons.visibility_outlined),
            title: const Text('Read receipts'),
            subtitle: const Text('Let people see when you have read a message'),
            value: engine.sendsReadReceipts,
            onChanged: engine.setReadReceipts,
          ),
          SwitchListTile(
            secondary: const Icon(Icons.swap_horiz),
            title: const Text('Send directly when possible'),
            subtitle: const Text(
              'Messages and files go straight to the other person when both are '
              'online. Your contacts can then see your IP address, also when you '
              'do nothing. When off, only relays carry them',
            ),
            isThreeLine: true,
            value: engine.sendsDirectly,
            onChanged: engine.setSendsDirectly,
          ),
          if (lock.supported) const LockTile(),
          if (canBlockScreenshots)
            SwitchListTile(
              secondary: const Icon(Icons.screenshot_outlined),
              title: const Text('Block screenshots'),
              subtitle: Text(
                onDesktop
                    ? 'Supi looks empty in screenshots and shared screens'
                    : 'Also hides chats in recent apps',
              ),
              value: engine.db.get('secure') != '0',
              onChanged: (v) async {
                engine.db.put('secure', v ? '1' : '0');
                await setSecureScreen(v);
                (context as Element).markNeedsBuild();
              },
            ),
          ListTile(
            leading: const Icon(Icons.hub_outlined),
            title: const Text('Relays'),
            subtitle: Text(
              '${engine.relays.where(engine.pool.isConnected).length} of '
              '${engine.relays.length} connected',
            ),
            onTap: () => push(context, const RelaysPage()),
          ),
          if (onLink != null)
            ListTile(
              leading: const Icon(Icons.devices_outlined),
              title: const Text('Linked devices'),
              subtitle: Text(switch (engine.ownDevices.length) {
                1 => 'Use your account on up to ${DeviceList.most} devices',
                final n => '$n of ${DeviceList.most} devices',
              }),
              onTap: () => push(context, DevicesPage(onLink!)),
            ),
          if (onLeave != null)
            ListTile(
              leading: const Icon(Icons.move_up),
              title: const Text('Move to another device'),
              subtitle: const Text(
                'Takes your account, contacts and chats along',
              ),
              onTap: () => push(context, LeavePage(onLeave!)),
            ),
          ListTile(
            leading: const Icon(Icons.description_outlined),
            title: const Text('Open source licences'),
            onTap: () =>
                showLicensePage(context: context, applicationName: 'Supi'),
          ),
          if (onDesktop)
            ListTile(
              leading: const Icon(Icons.power_settings_new),
              title: const Text('Quit Supi'),
              subtitle: const Text(
                'No messages or calls arrive until you open it',
              ),
              onTap: notifier?.quit,
            ),
          if (onErase != null)
            ListTile(
              leading: const Icon(Icons.delete_forever_outlined),
              iconColor: context.colors.error,
              textColor: context.colors.error,
              title: const Text('Remove account'),
              onTap: () async {
                if (await confirm(
                  context,
                  title: 'Remove your account?',
                  body:
                      'This erases your account, contacts, chats and keys from '
                      'this $device. Nobody can restore them.\n\n'
                      'Your contacts are not told, and they keep the messages '
                      'they have. Leave your groups first if the others should '
                      'know.'
                      '${engine.ownDevices.length == 1
                          ? ''
                          : engine.isMain
                          ? '\n\nThis is your main device. The other ones go on, '
                                'but you can never link or remove any again. Move '
                                'to another device instead to keep that.'
                          : '\n\nYour other devices keep everything.'}',
                  action: 'Remove',
                )) {
                  onErase!();
                }
              },
            ),
          Padding(
            padding: const EdgeInsets.all(20),
            child: Text(
              engine.ownDevices.length > 1
                  ? 'Your messages and keys exist only on your own devices. '
                        'If you lose all of them, nobody can restore anything.'
                  : 'Your messages and keys exist only on this $device. If you '
                        'lose it or delete the app, they are gone and nobody '
                        'can restore them.',
              style: context.type.bodySmall,
            ),
          ),
        ],
      ),
    ),
  );
}

/// This user as others see them. Tapping the picture or the name changes it.
class _Me extends StatelessWidget {
  const _Me(this.engine);

  final Engine engine;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
    child: Column(
      children: [
        Tooltip(
          message: 'Change profile picture',
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: () => changePicture(context, engine),
            child: Padding(
              padding: const EdgeInsets.all(4),
              child: Stack(
                children: [
                  Avatar(engine.me, size: 112),
                  Positioned(
                    right: 0,
                    bottom: 0,
                    child: Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: context.colors.primary,
                        border: Border.all(
                          color: context.colors.surface,
                          width: 3,
                        ),
                      ),
                      child: Icon(
                        Icons.photo_camera,
                        size: 18,
                        color: context.colors.onPrimary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(height: 4),
        Tooltip(
          message: 'Change your name',
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () async {
              final n = await askText(
                context,
                title: 'Your name',
                initial: engine.name,
              );
              if (n != null) await engine.setName(n);
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      engine.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: context.type.headlineSmall,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Icon(
                    Icons.edit_outlined,
                    size: 20,
                    color: context.hues.quiet,
                  ),
                ],
              ),
            ),
          ),
        ),
        Text(
          'Your contacts and people in your groups see these',
          textAlign: TextAlign.center,
          style: context.type.bodySmall,
        ),
      ],
    ),
  );
}

class _NotificationTiles extends StatelessWidget {
  const _NotificationTiles(this.notifier);

  final Notifier notifier;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: notifier,
    builder: (context, _) => Column(
      children: [
        SwitchListTile(
          secondary: const Icon(Icons.notifications_outlined),
          title: const Text('Notifications'),
          subtitle: Text(
            onDesktop
                ? 'Stay connected when you close the window. Shows who wrote, '
                      'never what'
                : 'Stay connected while Supi is closed. Uses some battery. '
                      'Shows who wrote, never what',
          ),
          value: notifier.on,
          onChanged: (v) =>
              v ? turnOnNotifications(context, notifier) : notifier.disable(),
        ),
        if (notifier.on && !notifier.unrestricted)
          ListTile(
            leading: Icon(
              Icons.battery_alert_outlined,
              color: context.colors.error,
            ),
            title: const Text('Allow background use'),
            subtitle: const Text(
              'Without this, messages can be late while the phone sleeps',
            ),
            onTap: notifier.openBatterySettings,
          ),
        if (notifier.on && notifier.noticed)
          ListTile(
            leading: const Icon(Icons.visibility_off_outlined),
            title: const Text('Hide “Waiting for messages”'),
            subtitle: const Text(
              'Android shows this notice while Supi stays connected. Switch it '
              'off on the next page. Messages and calls still arrive',
            ),
            onTap: notifier.openNoticeSettings,
          ),
        if (notifier.on && !onDesktop)
          ListTile(
            leading: const Icon(Icons.help_outline),
            title: const Text('Notifications stop coming?'),
            subtitle: const Text(
              'Some phones close apps to save power. Open the phone settings '
              'for Supi and allow it to start by itself and run in the '
              'background',
            ),
            onTap: notifier.openAppSettings,
          ),
      ],
    ),
  );
}

class RelaysPage extends StatelessWidget {
  const RelaysPage({super.key});

  @override
  Widget build(BuildContext context) => Live(
    builder: (context, engine) {
      final relays = engine.relays;
      final unused = publicRelays.where((r) => !relays.contains(r)).toList();
      return Scaffold(
        appBar: AppBar(title: const Text('Relays')),
        body: ListView(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
              child: Text(
                'Relays hold sealed messages until your $device collects them. '
                'They cannot read them or see who wrote them, but they do see '
                'your IP address. Use two or three, so one can fail. You can '
                'also run your own.',
                style: context.type.bodyMedium,
              ),
            ),
            for (final r in relays)
              ListTile(
                title: Text(r.replaceFirst('wss://', '')),
                subtitle: Text(
                  !engine.pool.isConnected(r)
                      ? 'Connecting'
                      : engine.pool.refusal(r) == null
                      ? 'Connected'
                      : 'Connected, but refused a message: '
                            '${Engine.cleanName(engine.pool.refusal(r)!)}',
                ),
                trailing: relays.length == 1
                    ? null
                    : IconButton(
                        tooltip: 'Remove relay',
                        icon: const Icon(Icons.close),
                        onPressed: () => engine.setRelays([
                          for (final x in relays)
                            if (x != r) x,
                        ]),
                      ),
              ),
            if (relays.length < Invite.maxRelays) ...[
              ListTile(
                leading: const Icon(Icons.add),
                title: const Text('Add your own'),
                onTap: () async {
                  final url = await askText(
                    context,
                    title: 'Add relay',
                    hint: 'wss://relay.example.org',
                    check: (v) => normalizeRelay(v) == null
                        ? 'Enter an address that starts with wss://'
                        : null,
                  );
                  if (url != null) await engine.setRelays([...relays, url]);
                },
              ),
              if (unused.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 20, 20, 4),
                  child: Text(
                    'Public relays you can add',
                    style: context.type.titleSmall,
                  ),
                ),
              for (final r in unused)
                ListTile(
                  title: Text(r.replaceFirst('wss://', '')),
                  trailing: const Icon(Icons.add),
                  onTap: () => engine.setRelays([...relays, r]),
                ),
            ],
          ],
        ),
      );
    },
  );
}
