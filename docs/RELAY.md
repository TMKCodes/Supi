# Run your own relay

A relay holds sealed messages until the recipient's phone collects them. Supi
comes with a small one that you can run on a cheap server or a computer at home.
Your own relay can also pass on calls between phones that cannot reach each other
directly, which the public ones do not.

- [What changes when you run one](#what-changes-when-you-run-one)
- [Try it at home](#try-it-at-home)
- [Set it up on a server](#set-it-up-on-a-server)
- [Use it in Supi](#use-it-in-supi)
- [Look after it](#look-after-it)
- [If it does not connect](#if-it-does-not-connect)

## What changes when you run one

A relay cannot read messages, and it is never told who wrote them. It does see the
IP address of every phone that connects, and when messages arrive and are
collected.

With your own relay, you hold that information instead of a stranger. There are
two sides to that:

- **Your contacts connect to your relay to write to you**, so you can see their IP
  addresses. Supi warns people about this when they use an invite that names a
  relay it does not know.
- **A relay used by few people hides less.** On a big public relay your traffic
  mixes with everyone else's. On your own, anyone watching the server can tell
  that its few visitors probably know each other.

If it also passes on calls, it sees which two IP addresses call each other, when and
for how long. The calls themselves stay encrypted.

## Try it at home

This works only for phones on the same network, and is good for testing. You need
[Flutter](https://docs.flutter.dev/get-started/install) on the computer.

    git clone https://github.com/TMKCodes/Supi.git
    cd Supi
    flutter pub get
    dart run bin/relay.dart 7447 relay.db

The two values are the port and the file for waiting messages. It answers
`Relay listening on port 7447`. If the computer has a firewall, allow that port
from your own network.

Then [add it in Supi](#use-it-in-supi) as `ws://` and the computer's local
address, for example `ws://192.168.1.20:7447`. Supi accepts `ws://` only for local
addresses. Contacts elsewhere cannot reach this relay, so keep a public one too.

## Set it up on a server

You need:

- A server that is always on, with a public IP address. These steps are for Ubuntu
  or Debian on an ordinary 64-bit (x86-64) server.
- A domain name, such as `relay.example.org`, with a DNS record pointing to the
  server. Use your own name wherever the steps say `relay.example.org`.

Phones connect to [Caddy](https://caddyserver.com), which handles the encrypted
connection and its certificate. Caddy passes the traffic to the relay.

### 1. Get the relay

**Ready-made.** If the [releases page](https://github.com/TMKCodes/Supi/releases) has
a relay for your system, download it to the server and unpack it. For most servers
that is the file ending in `linux-x64.tar.gz`:

    tar -xzf supi-relay-*-linux-x64.tar.gz
    sudo mkdir -p /opt/supi-relay
    sudo cp -r supi-relay-*-linux-x64/. /opt/supi-relay/

Then go on to [step 2](#2-keep-it-running).

**Built by you.** Build on the server, or on another computer with the same system and type of
processor. Only the building needs Flutter.

    sudo apt update
    sudo apt install -y git curl unzip xz-utils
    git clone -b stable https://github.com/flutter/flutter.git ~/flutter
    export PATH="$HOME/flutter/bin:$PATH"

    git clone https://github.com/TMKCodes/Supi.git ~/Supi
    cd ~/Supi
    flutter pub get
    dart build cli -t bin/relay.dart -o ~/relay-build

Copy the result into place. The `bin` and `lib` folders have to stay together.

    sudo mkdir -p /opt/supi-relay
    sudo cp -r ~/relay-build/bundle/. /opt/supi-relay/

### 2. Keep it running

Create `/etc/systemd/system/supi-relay.service`:

    [Unit]
    Description=Supi relay
    After=network-online.target
    Wants=network-online.target

    [Service]
    ExecStart=/opt/supi-relay/bin/relay 7447 /var/lib/supi-relay/relay.db 3478
    DynamicUser=yes
    StateDirectory=supi-relay
    StateDirectoryMode=0700
    NoNewPrivileges=yes
    ProtectHome=yes
    LimitNOFILE=65536
    Restart=always
    RestartSec=5

    [Install]
    WantedBy=multi-user.target

This runs the relay under a user of its own, which can write only to
`/var/lib/supi-relay`. The last number is the port for passing on calls. Leave it out
if you do not want that. Start it, now and after every restart of the server:

    sudo systemctl daemon-reload
    sudo systemctl enable --now supi-relay
    curl http://127.0.0.1:7447

The last command should print a line that begins with `{"name":"burrow relay"`.

### 3. Close the other ports

The relay listens on all network addresses, so the firewall has to keep port 7447
private. Allow SSH first, or you lock yourself out. If your SSH uses a port other
than 22, allow that one instead.

    sudo apt install -y ufw
    sudo ufw allow 22/tcp
    sudo ufw allow 80/tcp
    sudo ufw allow 443/tcp
    sudo ufw allow 3478/udp
    sudo ufw enable

The last port is for calls. If your server company has a firewall of its own, open the
same ports there. A relay that offers calls while port 3478 is closed makes every call
start a few seconds later.

### 4. Add the encrypted connection

[Install Caddy](https://caddyserver.com/docs/install), then replace the contents of
`/etc/caddy/Caddyfile` with:

    relay.example.org {
    	reverse_proxy 127.0.0.1:7447
    }

If Caddy already serves other sites, add these lines to the file instead. Then:

    sudo systemctl reload caddy

Caddy gets a certificate by itself and renews it. As configured here, neither Caddy
nor the relay keeps a log of who visits. Your server company may.

Calls do not go through Caddy. Phones look for port 3478 at the same name, so the name
must point straight at the server and not at a proxy service such as Cloudflare's.

### 5. Check it

From another computer:

    curl https://relay.example.org
    curl -m 5 http://relay.example.org:7447

The first should print the same line as before. The second should fail, which
shows that port 7447 is closed.

## Use it in Supi

1. Open **Settings**, then **Relays**.
2. Tap **Add your own** and enter `wss://relay.example.org`.
3. Wait until it says **Connected**.

Your contacts are told about the change automatically and need to do nothing. New
invites include the relay as well.

Keep two or three relays in the list, so messages get through when one is down.
You can remove the public ones and use only yours, but then nothing reaches you
while it is offline. After you remove a relay, your phone keeps checking it for 14
days, in case something was still on its way.

Others can use your relay by adding the same address.

## Look after it

**Who can use it.** There is no list of allowed users. Anyone who knows the address
can leave sealed messages there. Only the owner of a mailbox can collect from it.

**Limits.** The relay accepts only sealed messages, up to 128 KB each and 5,000 per
mailbox, and deletes them after 14 days at the latest. A video or file of 50 MB takes
up about 70 MB until then. There is no limit on the
number of mailboxes or on total size, so somebody could fill the disk. Check now
and then:

    sudo du -sh /var/lib/supi-relay
    df -h /

**Calls.** Nobody has to do anything for a call to use the relay. Supi always tries the
direct path first. It is enough if one of the two people has this relay in their list,
but both need a version of Supi that knows this. A video call takes up to about 2.5
Mbit/s in each direction of the server's connection, a voice call about 0.1. At most
2,000 connections fit at a time.

**Backups.** None are needed. The relay holds only messages on their way. To empty
it, stop it, delete the files in `/var/lib/supi-relay` and start it again. Messages
that no other relay holds may be lost.

**Problems.** See what the relay last reported:

    sudo systemctl status supi-relay
    sudo journalctl -u supi-relay -n 50

**Updates.** With a ready-made relay, stop it, copy the new files as in
[step 1](#1-get-the-relay) and start it again. Otherwise build the new version, then swap it in. Phones reconnect by themselves.

    export PATH="$HOME/flutter/bin:$PATH"
    flutter upgrade
    cd ~/Supi
    git pull
    flutter pub get
    dart build cli -t bin/relay.dart -o ~/relay-build
    sudo systemctl stop supi-relay
    sudo cp -r ~/relay-build/bundle/. /opt/supi-relay/
    sudo systemctl start supi-relay

Keep the server itself updated too.

## If it does not connect

| What you see | What to check |
| --- | --- |
| Supi does not accept the address | It has to begin with `wss://`, or `ws://` for a local address. |
| Supi stays on "Connecting" | Run the first command in [step 5](#5-check-it). If it works, check the address for typing errors. |
| Calls still cannot connect | UDP port 3478 has to be open, also at your server company, and the service has to be started with that number. `sudo journalctl -u supi-relay` then says "Passing on calls". |
| `curl` cannot find the server | The DNS record is missing or new. It can take a few hours to work everywhere. |
| `curl` reports a certificate problem | Ports 80 and 443 have to be open and the domain has to point to this server. See `sudo journalctl -u caddy -n 50`. |
| `curl` shows error 502 | Caddy works but the relay does not. See `sudo systemctl status supi-relay`. |
| "Connected, but refused a message" | Supi shows the reason after these words. Also check that the server's clock is right and the disk is not full. |
