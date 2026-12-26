**Supi is new, and nobody independent has audited its security.** Do not rely on it yet if your safety depends on it.

## The app, for Android 8 and newer

| File | For |
| --- | --- |
| `supi-{version}-android-arm64-v8a.apk` | Almost all phones. Try this one first |
| `supi-{version}-android-armeabi-v7a.apk` | Old or very cheap phones, if the first one does not install |
| `supi-{version}-android-x86_64.apk` | Emulators and some Chromebooks |

Open the file on the phone. Android asks you to allow installing apps from this source.

There is no version for iPhones.

## The app, for computers

| File | For |
| --- | --- |
| `supi-{version}-windows-x64.zip` | Windows 10 and 11 |
| `supi-{version}-macos.zip` | macOS 12 and newer, Intel and Apple silicon |
| `supi-{version}-linux-x64.tar.gz`, `supi-{version}-linux-arm64.tar.gz` | Linux, such as Ubuntu 22.04 and newer |

Unpack the whole file first and keep the folder together. To see the chats on your phone here too, choose **I have Supi on another device** and link it from **Settings > Linked devices** on the phone. Your contacts need this version as well before they get what you write on the computer.

- **Windows:** open `supi.exe`. If Windows says it protected your PC, choose **More info**, then **Run anyway**.
- **macOS:** move Supi to Applications and open it. When macOS refuses, open **System Settings > Privacy & Security** and choose **Open Anyway**.
- **Linux:** open `supi`, or run `install.sh` once to put it in your menu. It needs GTK 3, a password store such as GNOME Keyring, and GStreamer. Recording voice messages also needs `parecord` and `ffmpeg`.

These warnings appear because the files are not signed with a paid certificate. You can check them as described below.

## The relay

Only needed if you want to [run your own relay](https://github.com/TMKCodes/Supi/blob/v{version}/docs/RELAY.md). Pick `supi-relay-{version}-` followed by your system: `linux-x64`, `linux-arm64`, `macos-x64` (Intel), `macos-arm64` (Apple silicon) or `windows-x64`.

## Check a download

`SHA256SUMS.txt` lists the checksums. With the [GitHub CLI](https://cli.github.com) you can also check that GitHub built a file from this source code:

    gh attestation verify <file> --repo TMKCodes/Supi
