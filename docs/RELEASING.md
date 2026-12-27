# Make a release

GitHub builds the files when a version tag appears, and puts them in the release of
that tag. This takes about 20 minutes. There are two ways:

- **Make the release on GitHub.** It keeps your title and text, and gets the files and
  the instructions for installing them. It is public at once, and has no files until
  the build is done.
- **Push only the tag.** GitHub then makes a draft that only maintainers can see.
  Nothing is public until you publish it, so you can try the files first.

| Part | Systems |
| --- | --- |
| App | Android: `arm64-v8a`, `armeabi-v7a`, `x86_64` |
| App | Linux `x64` and `arm64`, Windows `x64`, and macOS (one app for both kinds) |
| Relay | Linux and macOS, each `x64` and `arm64`, and Windows `x64` |

GitHub starts each computer version once and checks that it makes its encrypted
database. It also tries to build the app for iOS, without publishing the result.

The Windows and macOS apps are not signed with a paid certificate, so both systems
warn before the first start. The release notes tell people what to do.

## Once: make the signing key

Android installs an update only if it is signed with the same key as before.

- **If you lose the key, nobody can update.** Everyone has to remove Supi and lose
  their chats.
- **Whoever gets the key can make fake updates** that phones accept.

Make the key on your own computer, outside the project folder. `keytool` comes with
Java. It asks for a new password. Use a long one from a password manager.

    keytool -genkeypair -keystore supi-release.jks -storetype PKCS12 -alias supi -keyalg RSA -keysize 4096 -validity 20000 -dname "CN=Supi"

Keep a copy of the file and the password in two safe places. Then give both to
GitHub, which stores them encrypted. In PowerShell, in the folder with the key:

    [Convert]::ToBase64String([IO.File]::ReadAllBytes("$PWD\supi-release.jks")) | gh secret set SUPI_KEYSTORE --repo TMKCodes/Supi
    gh secret set SUPI_KEYSTORE_PASSWORD --repo TMKCodes/Supi

The second command asks for the password. On Linux or macOS, replace the first with
`base64 < supi-release.jks | gh secret set SUPI_KEYSTORE --repo TMKCodes/Supi`.

Anyone who can push to the repository can use these secrets in a workflow, so be
careful about whom you let in.

Phones that have a test version signed with another key cannot update to a release.
Supi has to be removed from them first, which erases its chats.

## Each time

1. In `pubspec.yaml`, raise both parts of the version, for example from `1.0.0+1`
   to `1.0.1+2`. Android refuses an update unless the number after `+` has grown.
2. Run `flutter test` on your own computer. GitHub leaves out the slow tests. Then
   commit and push to `main`.
3. Tag it with the same version and push the tag:

       git tag v1.0.1
       git push origin v1.0.1

   Or make a new release on the Releases page, with the new tag `v1.0.1` on `main`.
4. Wait for **Release** to finish on the repository's Actions page. Do not publish a
   second release for the tag meanwhile.
5. Open the release or draft on the Releases page. Install the app on a phone from there, over
   the previous version, and check that it opens and the chats are still there. Do
   the same on a computer.
6. Write what changed at the top of the text, then publish if it is a draft.

If the build fails, no files were added. Fix it on `main` and move the tag:

    git tag -f v1.0.1
    git push -f origin v1.0.1

Never move the tag of a release that people can already download. Make a new version
instead.

## Try it without releasing

On the Actions page, open **Release** and press **Run workflow**. The files appear at
the bottom of the finished run. Without the signing key, the app is signed with a
temporary one and is good only for testing.

## Update the tools

`.github/workflows/release.yml` names an exact version and commit of Flutter and of
each GitHub action. Change both together.
