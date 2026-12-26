# Security design

Status: tested, not independently audited. Get an audit before telling people to
rely on it for their safety.

## Layers

1. **Message encryption.** Signal protocol (X3DH and Double Ratchet) through
   `libsignal_protocol_dart`. Every message has its own key. Keys are deleted
   after use, so taking a phone later does not decrypt recorded traffic.
2. **Quantum resistant layer.** Each Signal message is encrypted once more with
   keys from ML-KEM-1024. See below.
3. **Envelope.** Signal messages reveal identity keys and counters in their
   headers. Each one is therefore sealed again with NIP-44 v2, padded, signed by
   a key used once, and dated up to two days back (NIP-59 style).
4. **Mailboxes.** Every contact writes to a different random address. Removing a
   contact deletes the address and its keys.
5. **Storage.** The database is encrypted with ChaCha20-Poly1305 (SQLite3
   Multiple Ciphers). The key is in the Android Keystore or iOS Keychain. For
   computers, see "On a computer". Cloud
   backup is turned off on Android. The app refuses to start without the cipher.
   With a passphrase, what people wrote is encrypted a second time. See "App lock".

## Invites replace the key server

An invite holds an identity key, one-time prekeys, a mailbox and relay addresses,
all signed. It works for one person for seven days, and its keys are destroyed on
first use. Whoever intercepts an unused invite can use it first or replace it, so
people who did not meet in person should compare safety numbers.

Invite codes are read on the phone with open source code (ZXing). Camera pictures
are not stored or sent anywhere.

## Groups

Each message is encrypted separately for each member, so removing someone takes
effect at once. Only the creator can change a group. Members who do not know each
other are introduced by the creator, who could substitute keys while doing so.
Safety numbers between two members can be compared only once they are contacts.

## Quantum resistant layer

Someone can record messages now and decrypt them once a quantum computer can
break elliptic curves. To prevent that, the first message to a new contact
carries an ML-KEM-1024 public key (FIPS 203). The other phone answers with a
secret that only the owner of that key can recover. Signal messages are then
encrypted with ChaCha20 and HMAC-SHA256 under keys derived from that secret, and
attachments under random keys sent inside those messages.

- Nothing the user writes is sent before this layer exists. Only the first
  greeting travels without it: name, mailbox address, relays and identity key.
  Acknowledgements, which hold random numbers, can too.
- Keys are replaced after a week or 500 messages. Each depends on the one before.
  Old ones are deleted 15 days after being replaced, so a stolen phone together
  with recorded traffic and a quantum computer exposes at most about that long.
- Chats from before this layer set it up by themselves once both phones have a
  version that knows it.
- `pqcrypto` is pinned to one version and tested against values from OpenSSL.

## Attachments

Each photo, voice message or file is split into pieces and sealed for a one-time
mailbox on the relays its recipients already use, so receiving one never contacts
a new server. The key and the hash of every piece travel inside the Signal
message. The recipient forgets the key after collecting.

- Photos are redrawn before sending, which removes location and camera details.
  Files are sent unchanged, including any hidden details.
- Recordings are held in memory, and playback is too.
- Photos and files that the user picks pass briefly through the app's private
  cache. A copy that the user saves to the phone is not encrypted.
- Profile pictures are redrawn the same way and sent as ordinary encrypted
  messages to contacts and fellow group members. Anyone can choose any picture,
  so it proves nothing about who they are. Safety numbers do.
- Attachments are stored inside the encrypted database and are deleted with
  their message. Sealed pieces stay on relays until they expire.
- The number of pieces tells a relay roughly how large an attachment is.
- Attachments over 2 MB, and all videos, are cut into pieces of 22 KB. Their message
  carries one random secret, from which the key and the mailboxes follow, and a
  hash that every piece is checked against. A mailbox holds at most 67 pieces.
  These envelopes skip the NIP-44 step, whose elliptic curve would add nothing to
  that secret. A relay can tell them from messages.
- The pieces go to at most two of each recipient's relays. Nothing over 10 MB is
  collected until the recipient taps it.
- Videos are recorded anew before sending, which removes location and camera
  details. The unencrypted copy made for this lies in the app's private cache until
  the video is stored.
- To play a video, Supi hands it to the phone's player over an address inside the
  phone, so it is never written to a file unencrypted. Other apps can reach that
  address, but not the video without its random path.
- Received photos must be JPEG and at most 4096 pixels a side. They are still
  decoded by the phone's own image code, as in other messengers. So are videos.

## Direct delivery

When both phones are online, messages and attachments between two people go straight
from phone to phone. They use the same sealed envelopes that relays get, so nothing
about the encryption changes. The connection is WebRTC, and the messages that set it up
are ordinary encrypted messages, which also carry the fingerprint of its certificate.

- **Everyone in your chat list can learn your IP address while your phone is online,
  without you doing anything**, because the phone answers when theirs wants to connect.
  "Send directly when possible" in the settings turns this off. It is on by default.
- People known only from a group are never connected to. Group messages use a direct
  connection only if one to that person is already open.
- Relays still see the short exchange that sets up a connection, and that both phones
  are online. They no longer see each message, its size or its time.
- The address servers named under "Calls" see your address each time a connection is
  set up. The network provider sees which address you exchange data with.
- An envelope counts as sent only once the other phone has stored it. Otherwise it goes
  through the relays. A phone hands out an attachment only to the people it was sent
  to, and not while locked.
- A connection closes after 2 minutes without use, or 30 seconds in the background.

## Calls

Sound and picture go directly from phone to phone over WebRTC whenever a direct path
exists. The
messages that set up a call are ordinary encrypted messages.

- **Whoever you call or answer learns your IP address**, which reveals your network
  provider and rough location. An incoming call by itself reveals nothing until it is
  answered, except that the phone is on. See also "Direct delivery". People known
  only from a group can ring you through that group, but not directly.
- To find a path, each phone asks `stun.nextcloud.com` and `stun.cloudflare.com`
  for its public address when it calls or answers. They see that address and the
  time, not who is called.
- **When there is no direct path**, a relay can pass the call on, if one of the two
  phones uses a relay that offers this. The public relays Supi starts with do not. The
  caller asks for a password that works for one connection and a day, and sends it
  inside the encrypted message that starts the call. Such a relay sees both IP
  addresses, the time and the amount of data, but only encrypted packets. Both phones
  register there at the start of each call, so it learns of calls that end up direct
  as well.
- A relay passes packets only between two phones that both signed in to it with such
  a password, so it cannot be used to reach other computers.
- WebRTC's own encryption (DTLS-SRTP) relies on elliptic curves. Each frame of
  sound and picture is therefore first encrypted with AES-GCM under a random key, one per direction,
  that travels inside a message with the quantum resistant layer. The fingerprint
  of the WebRTC certificate travels the same way, so nobody in between can take
  part without breaking those messages. Frames that fail are dropped, not played.
- A few bytes at the start of each picture frame, which hold its type and
  size, have only WebRTC's own encryption.
- The camera is off until the user starts or answers a call with it, or turns it on.
  It pauses while Supi is not on the screen. Each time it is first used in a call,
  black pictures without the extra encryption may be sent until that is set up.
- The network can see that two addresses exchange a steady stream, for how long,
  that it looks like a call, and from the amount, whether it has a picture.
- An incoming call shows the caller's name over the lock screen. Only the call page
  may appear there. The notification hides the name if the phone hides private
  content.
- In a group call, every phone has its own connection and its own keys with every
  other one. **Everyone in the call learns your IP address**, also people you know
  only from the group. The limit of 8 people comes from sending the sound to each
  of them separately.
- Everyone in a group is told who joins and leaves its call. Someone removed from
  the group is cut off from the call by each phone as soon as it learns of it.
- Calls are never recorded. The chat keeps a line with the outcome and length,
  which disappears under the same timer as messages.

## Notifications

When turned on, an Android foreground service keeps the app connected to its
relays, so no push company learns when messages arrive. The screen and the
service share one running messenger, because two would corrupt the ratchet state.

- A notification holds the name of the chat and a count, never the text. Android
  and apps allowed to read notifications can see that. The name is left out on
  lock screens set to hide sensitive content.
- While notifications are on, relays see the phone as connected around the clock.
- The database stays open in memory for as long as the service runs.

## App lock

The lock protects stored messages from someone who has the phone, even if they
know its PIN. It is off until the user sets a passphrase, and does not exist on iOS.
The phone's fingerprint, face or PIN do not open it.

**What it seals.** Messages, attachments, reactions, drafts and texts waiting to be
sent are encrypted a second time inside the database. Opening them takes a private
key that is itself encrypted with the passphrase. Locking wipes that key from the
app and closes the open pages.

**While locked.** Sealing takes only the public key (X25519 and ML-KEM-1024
together), so messages still arrive and are sealed at once. Calls ring and can be
answered. Notifications show the name of the chat. Texts waiting to be sent, and
attachments, wait until the app is unlocked. Nothing counts as read, and no
disappearing timer starts by reading.

**Guessing.** The passphrase goes through Argon2id (32 MB, 2 passes) and then for
about half a second through a key in the phone's security hardware that cannot be
copied out. Guessing therefore has to happen on that phone, one try at a time.
After five wrong tries the app also waits longer each time, but someone who
controls the phone can skip that wait. A short or common passphrase stays weak.
The app asks for at least 8 characters, and several random words are better.

**Changes.** Each sealed item is tied to its place, so altering one or swapping two
is noticed and shown as damaged.

**When it locks.** A freshly started app is always locked. After that it locks once
the user has been away for the chosen time, measured by a clock that ignores
changes to the time setting, or at once with the lock button. Changing or removing
the passphrase takes the current one. A change also replaces the keys, so an older
copy of the database with the old passphrase does not open newer messages.

What it cannot do:

- A phone that can receive while locked has to keep the keys for receiving. These
  are protected by the phone's own encryption, not by the passphrase. So are names,
  group members, profile pictures, and who wrote when.
- Someone who breaks the phone's own protection can therefore delete messages, add
  false ones, receive new ones in the user's place and write in the user's name.
  They cannot read what was already stored.
- Someone who changes the app or the system on the phone can wait for the passphrase
  to be typed. The keyboard app sees it too.
- While the app is unlocked, its memory holds the keys and open messages. Android
  gives no guarantee that memory is wiped completely after locking. For up to 30
  minutes after a message arrives while locked, memory also holds the key to the
  messages that arrived in that time.
- **A forgotten passphrase cannot be reset.** The only way on is to erase
  everything and start again.

## Linked devices

An account can be on up to three devices. They share no keys: each has its own
identity key, sessions and addresses, and a message is encrypted separately for every
device that gets it. There is no server that keeps them in step.

- The device that started the account is the main one, and its identity key is the
  account's. It signs a numbered list of the devices. Each linked device also signs
  that it belongs to the account, so nobody can put a stranger's device on their list.
- Contacts accept a device only if it is on that list, and never go back to a list with
  a lower number. A new device needs no new safety number, because the main key vouches
  for it. The chat says when somebody adds one.
- **Your contacts can tell how many devices you have**, and which one a message came
  from. Relays are not told, but see one more connection.
- Linking works like moving, described below, with the same six digits. **Whoever talks
  you into linking their device gets your chats and all that follow.** Look at "Linked
  devices" in the settings if you suspect that.
- The new device gets a copy of the database under a key of its own, without any key
  that the main device receives or signs with. The app lock starts with the same
  passphrase. After that, each device has its own.
- A device that you remove gets no more messages, and your contacts delete its keys as
  soon as they hear of it. It erases itself when it goes online. Somebody who keeps it
  offline, or changes the app, keeps what was on it.
- Only the main device can link and remove. If it is lost, the others go on, but **the
  lost one cannot be taken off the account**, and whoever can open it reads along.
  Start a new account in that case.
- When a contact does not know a new device yet, the ones that already got the message
  pass it on. If the main device is locked while the two still set up their keys, that
  message waits readable in its database, which the passphrase does not protect, until
  it is sent. This takes seconds, or longer if the other device is off.
- Contacts with a version from before linked devices reach only the main device, which
  passes on what they send. What you write to them on another device waits until they
  update.

## Moving to another device

Two devices that use the same keys would spoil the encryption of both, so moving hands
the keys over and erases the old device. Your other linked devices are not affected.

- One device shows a code with a random secret and a public key, and the other one
  reads it. The two agree on a key that takes both, so somebody who only sees the
  code cannot read what is sent.
- Somebody who sees the code could pretend to be the device that reads it. Both
  devices therefore show six digits, and nothing is sent until the user confirms on
  the old device that they match. With a passphrase, it is asked for first.
- **Whoever talks you into moving to their device gets everything.** Supi warns about
  this, but cannot prevent it.
- The database goes directly from device to device over WebRTC, or through a relay of
  your own that passes on calls. The public relays only see the exchange that sets up
  the connection. The file stays encrypted all the way, and its key travels
  separately, sealed with the key from above.
- The new device checks the whole database before it says that it has it. Only then
  does the old one write down that it gave the account away, and only after that does
  the new one use it. If the connection ends in between, each device asks the user.
  Nothing is erased before the new device has said that it runs, or the user says so.
- With a passphrase, the new device seals the key again with its own chip, if it has
  one. Until the move is complete, that key is only in its memory.
- Erasing cannot promise that nothing can be recovered from the old device's storage.
  What is left is encrypted with a key that was deleted from its key store.

## Removing the account

"Remove account" in the settings deletes the key of the database first, then the
database, the keys in the phone's chip and temporary files. There is no copy anywhere,
so it cannot be undone.

- Nobody is told. Contacts and groups keep what they received, and can go on writing to
  addresses that nobody reads any more. Relays delete those messages by their own rules.
- It does not ask for the passphrase, because the lock screen offers the same to anyone
  who holds the device. That destroys the chats but does not reveal them.

## On a computer

A computer protects Supi less than a phone does, because programs there are not kept
apart. **Any program you run can read what Supi stores and shows.** Setting a
passphrase helps, since a locked Supi has forgotten the key to stored messages.

- The database key is encrypted with your Windows account, or kept in the macOS
  Keychain or the Linux password store. Whoever is logged in as you can get it.
- No security chip slows down guessing the passphrase. Someone with a copy of the
  database and its key can guess on many computers at once. Supi therefore uses
  Argon2id with 64 MB and 3 passes here, but only a long passphrase is safe.
- The app lock counts the time since you last did something in Supi, whether or not
  its window is open. Time the computer slept counts, and setting its clock back
  locks too.
- Closing the window leaves Supi running while notifications are on. It ends with
  "Quit".
- Only one Supi runs per user, because two would damage the encryption state.
- Screenshots are blocked on Windows and macOS, but not on Linux.
- A file you pick is read where it is and never copied or deleted. Voice messages and
  videos are played from memory over an address inside the computer, with a random
  path.
- The Windows and macOS versions are not signed with a paid certificate. Check a
  download as the release page describes.

## Who can see what

| | Content | Your contacts | Your IP address | Timing and size |
| --- | --- | --- | --- | --- |
| Relay | No | No names or keys | **Yes** | **Yes**, size rounded up |
| Relay that passes on calls | No | Two IP addresses that call each other | **Yes** | **Yes** |
| Network provider | No | No | Yes | Yes, and which relays |
| Contact | Yes | No | **Yes**, unless direct delivery is off. Then in a call, or if they run a relay you use | Yes |
| Address lookup server | No | No | When a call or direct connection starts | Time of those |

## Known limits

- A relay sees one connection collect from all of your mailboxes and can group
  them. Relays working together could correlate senders and recipients by time and
  IP address. Use a VPN or Tor on the phone if that matters. Tor is not built in.
- A contact or a group member can name a relay they run, and learn your IP
  address when you write to them. You are warned about unusual relays when you use
  an invite, but not for group introductions or later relay changes.
- The quantum resistant layer is our own combination of standard parts and has
  not been reviewed. It lies around the Signal layer, so a flaw in it does not
  weaken that one. A quantum computer that exists while two people connect could
  still interfere, because signatures and invites use elliptic curves.
- The ML-KEM code is written in Dart, which cannot promise that its running time
  never depends on secrets.
- Relays can drop or delay messages. Several relays and repeated sending reduce
  this but cannot rule it out.
- Deleted and disappearing messages depend on the other app cooperating.
- A compromised phone exposes everything that is opened on it. Without a passphrase,
  anyone who can unlock the phone can read all messages. See "App lock".
- Losing all of your devices loses the identity and all messages. Moving and linking
  need both devices at hand.
