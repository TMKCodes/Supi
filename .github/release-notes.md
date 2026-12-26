**Supi is new, and nobody independent has audited its security.** Do not rely on it yet if your safety depends on it.

## The app, for Android 8 and newer

| File | For |
| --- | --- |
| `supi-{version}-android-arm64-v8a.apk` | Almost all phones. Try this one first |
| `supi-{version}-android-armeabi-v7a.apk` | Old or very cheap phones, if the first one does not install |
| `supi-{version}-android-x86_64.apk` | Emulators and some Chromebooks |

Open the file on the phone. Android asks you to allow installing apps from this source.

There is no version for iPhones or computers.

## The relay

Only needed if you want to [run your own relay](https://github.com/TMKCodes/Supi/blob/v{version}/docs/RELAY.md). Pick `supi-relay-{version}-` followed by your system: `linux-x64`, `linux-arm64`, `macos-x64` (Intel), `macos-arm64` (Apple silicon) or `windows-x64`.

## Check a download

`SHA256SUMS.txt` lists the checksums. With the [GitHub CLI](https://cli.github.com) you can also check that GitHub built a file from this source code:

    gh attestation verify <file> --repo TMKCodes/Supi
