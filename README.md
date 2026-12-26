# Supi

Supi is a private messenger with no central server. You need no account, phone
number or email address, and it never asks for your address book.

You connect with someone by scanning their one-time invite. Messages are end-to-end
encrypted. They go straight to the other phone when both are online, and otherwise
wait on relays run by independent operators until it collects them. Calls go
directly from phone to phone whenever that is possible.

> **Supi is new, and nobody independent has audited its security.** Do not rely on
> it yet if your safety depends on it. [docs/SECURITY.md](docs/SECURITY.md)
> describes what is protected and what is not.

It runs on Android 8 and newer, and on Windows, macOS and Linux. The versions for
computers are new and hardly tested. The code also builds for iOS, but it has never
run there.

## Features

- One-to-one chats and groups of up to 50 people, with replies and reactions
- Voice and video calls between two people, and voice calls in a group of up to 8
- Photos, voice messages (up to 5 minutes), and videos and files of up to 50 MB.
  Longer videos are made smaller first, so about 15 minutes fit. Sending videos
  works only on Android
- Disappearing messages, and deleting a message for everyone
- Sent, delivered and read status, shown by message bubbles filling in
- Notifications while the app is closed, without Google's push service
- Sending while offline, and delivery when the phones are never online together
- Safety numbers, an encrypted database and screenshot blocking
- An app lock that encrypts your messages with a passphrase of their own. The PIN or
  password of the device does not open it, and calls and notifications still arrive
- One account on up to three phones and computers. Each has the same chats and works
  while the others are off
- Moving your account, contacts and chats to another phone or computer, or removing
  them from this one
- Profile pictures and a built-in emoji panel

## How it works

1. **Invite.** One person shows a QR code or sends it as text. It holds the keys
   and addresses the other phone needs, works once and expires in seven days.
2. **Encryption.** Every message is encrypted with the Signal protocol, then again
   with keys from ML-KEM-1024, which is designed to withstand quantum computers.
3. **Delivery.** The message is sealed in an envelope that names neither the sender
   nor the recipient. If the phones can connect to each other, it goes straight across.
   Otherwise, and in most group chats, it is left on several
   [Nostr](https://nostr.com) relays. Each contact writes to a different random address.
4. **Calls.** The phones exchange keys in encrypted messages, then connect directly
   over WebRTC. If no direct path exists, a Supi relay can pass the encrypted call on,
   provided one of the two uses a relay that is set up for it.

A new installation picks three out of five public relays at random. You can
change them in the settings or [run your own](docs/RELAY.md).

Two things to know before you use it:

- Relays cannot read messages, but they see your IP address and when you send and
  receive.
- People in your chat list can see your IP address, because the phones connect to each
  other. You can turn that off for messages in the settings. Everyone in a call with
  you can see it as well.

## Not there yet

- Calls between networks that block direct connections, unless one of the two uses a
  [relay of your own](docs/RELAY.md) that passes on calls. The public ones do not.
  Networks that block UDP altogether are not covered
- Video in group calls
- On computers: scanning invites with a camera (paste them instead), and on Linux
  playing videos and blocking screenshots
- Backups. Losing all of your devices loses the identity and all messages
- Notifications and incoming calls on iOS while the app is closed, which need
  Apple's push service
- Finding phones on the same Wi-Fi without internet

## Get it

Published versions are on the
[releases page](https://github.com/TMKCodes/Supi/releases): the app for Android,
Windows, macOS and Linux, and the relay.

## Build it

You need [Flutter](https://docs.flutter.dev/get-started/install) with Dart 3.13.4 or
newer, and the Android SDK.

    git clone https://github.com/TMKCodes/Supi.git
    cd Supi
    flutter pub get
    flutter run

To make an app file for most current phones:

    flutter build apk --release --split-per-abi --target-platform android-arm64

On a computer, run `flutter build windows`, `flutter build macos` or
`flutter build linux`. Windows needs Visual Studio with C++ and ATL. The packages for
Linux are listed in `.github/workflows/release.yml`.

An Android build made this way is signed with your computer's debug key and is only for
trying out. [docs/RELEASING.md](docs/RELEASING.md) explains how GitHub builds and
signs the files for a release.

## Test it

    flutter analyze
    flutter test

`flutter test --exclude-tags slow` leaves out the slowest ones, as GitHub does.
The tests start their own relay and send nothing to the public ones. To save a
picture of every screen, set the variable `SHOTS` to a folder and run
`flutter test test/ui_test.dart`.

## Run a relay

    dart run bin/relay.dart 7447 relay.db

This starts a relay for phones on your own network. [docs/RELAY.md](docs/RELAY.md)
explains how to use it in Supi and how to set one up on a server.

## Code

| Path | Purpose |
| --- | --- |
| `lib/core/engine.dart` | Contacts, groups, sending, receiving, retries |
| `lib/core/nostr.dart` | Outer envelope that hides who is talking |
| `lib/core/relay_pool.dart` | Connections to relays |
| `lib/core/engine_links.dart`, `lib/wire.dart` | Messages and files straight to the other phone |
| `lib/core/quantum.dart` | Quantum resistant layer |
| `lib/core/media.dart` | Splitting, sealing and checking attachments |
| `lib/core/large.dart`, `lib/core/engine_large.dart` | Videos and big files, sent piece by piece |
| `lib/film.dart`, `android/.../Film.kt` | Making videos smaller, and playing them |
| `lib/core/invite.dart` | One-time invites |
| `lib/core/store.dart` | Encrypted database and Signal protocol state |
| `lib/core/mini_relay.dart` | The relay |
| `lib/core/forwarder.dart` | The part of the relay that passes on calls |
| `lib/call.dart`, `lib/core/call_signal.dart` | Ringing, answering, reconnecting |
| `lib/line.dart` | The encrypted connection for sound and picture (WebRTC) |
| `android/.../CallPhone.kt` | Ringtone, lock screen and microphone service |
| `lib/scan.dart`, `lib/ui/scanner.dart` | Reading invite codes with the camera |
| `lib/core/safe.dart`, `android/.../Chip.kt` | Encryption of stored messages with the passphrase |
| `lib/core/engine_devices.dart` | Several devices for one account |
| `lib/core/move.dart`, `lib/move.dart`, `lib/ui/move.dart` | Linking and moving to another device |
| `lib/lock.dart`, `android/.../Lock.kt` | When the app locks |
| `lib/desk.dart`, `windows/runner/desk.cpp`, `linux/runner/desk.cc`, `macos/Runner/MainFlutterWindow.swift` | What computers need: ringing, notifications, going on when the window is closed |
| `lib/ui/` | Interface |
| `bin/relay.dart` | Starts the relay on a computer |
| `lib/notify.dart`, `android/.../Core.kt`, `MailService.kt` | Background connection and notifications |

Supi is named after the Finnish raccoon dog. It was first called Burrow, and the
Dart package, the app id and the protocol still use that name, because changing
them would cut off existing chats.

## Licence

Copyright (C) 2026 The Supi contributors

Supi is free software: you can redistribute it and/or modify it under the terms
of the GNU General Public License as published by the Free Software Foundation,
either version 3 of the License, or (at your option) any later version. It comes
with no warranty. See [LICENSE](LICENSE) for the full text.

The Signal protocol library Supi uses, `libsignal_protocol_dart`, is under
GPL-3.0, so apps built from this code have to stay under compatible terms.

Parts by others keep their own licences:

- The Schibsted Grotesk font: SIL Open Font License 1.1
  ([assets/fonts/OFL.txt](assets/fonts/OFL.txt))
- The emoji list in `lib/ui/emoji_data.dart`, made from Unicode's
  `emoji-test.txt`: Copyright © Unicode, Inc., under the
  [Unicode License](https://www.unicode.org/license.txt)
- The test values in `test/nip44.vectors.json`: from
  [paulmillr/nip44](https://github.com/paulmillr/nip44)
- The packages in `pubspec.yaml`: see each package
