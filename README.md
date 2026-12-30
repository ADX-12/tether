# Tether

Clipboard, files and folder browsing between one Mac and one Android phone, directly over your Wi-Fi.
No account and no cloud, unless you turn on the optional [relay](docs/FIREBASE.md) for when they are apart.

## Two more ways to share

* **Phone to Mac with Quick Share.** In any Android app choose Share > Quick Share and pick your Mac. Accept on the Mac. Files go to
  Downloads, text goes to the clipboard, and links open in the browser. This works without pairing and without the Tether app on the phone.
* **From Finder.** Right-click files, then Share > Tether, or Quick Actions > Send with Tether. macOS keeps new extensions off until you turn them on once
  in System Settings > General > Login Items & Extensions.

## Lock and wake

Lock the Mac from the phone or the phone from the Mac, or turn on the other device's screen. Works on the same Wi-Fi and through the relay.

* The phone needs one permission first: Tether on the phone > Settings > **Let the Mac lock this phone**.
* Waking turns the screen on. It never unlocks: you still need your password, PIN or fingerprint.
* A Mac that is asleep cannot be reached. To keep a plugged-in Mac reachable, see [Troubleshooting](docs/TROUBLESHOOTING.md).
* Either device can refuse these requests in its Settings.

## Updates

From version 1.4, Tether updates itself: check for updates in Settings, then install with one tap. Nothing to download or unzip, and pairing and settings stay.

* **Mac:** Tether replaces itself and reopens. macOS may ask you to allow Tether under App Management, or ask about the Keychain (choose Always Allow).
* **Android:** the first time, allow Tether to install apps. Android also asks you to confirm each update.
* Both only accept a newer version signed with the developer's key.
* Coming from 1.3 or older, install 1.4 by hand once.

## Download

| | |
|---|---|
| **Mac** (macOS 14 or later, Apple silicon or Intel) | [Tether-mac.zip](https://github.com/ADX-12/tether/releases/latest/download/Tether-mac.zip) |
| **Android** (11 or later) | [Tether.apk](https://github.com/ADX-12/tether/releases/latest/download/Tether.apk) |

**On the Mac**, unzip, move Tether to Applications and open it. It is not notarised by Apple, so macOS blocks it the first time:
go to System Settings > Privacy & Security and choose **Open Anyway**.
**On the phone**, open the APK and allow installing from your browser when asked.
Then open Tether on both and scan the Mac's pairing code.

Each person pairs their own Mac and phone. Nobody else can connect to yours.

Full guide: [docs/SETUP.md](docs/SETUP.md). See also [Architecture](docs/ARCHITECTURE.md), [Protocol](docs/PROTOCOL.md),
[Security](docs/SECURITY.md) and [Troubleshooting](docs/TROUBLESHOOTING.md).

## Status

Tested automatically (Mac engine to Mac engine) and with the Android app in an Android 14 emulator against the Mac code:
pairing, clipboard both ways, files both ways, folder ZIPs, folder upload, browse/search/rename/delete, name conflicts,
identical-file detection, resume after network loss and after the app is killed, offline queue on both sides, revoking.

The relay was tested the same way against a local stand-in for Firebase (`macos/scripts/relay-test-server.mjs`), including dropped
connections, expired sign-ins and server errors. It has not yet run against a real Firebase project.

Lock and wake were tested with the Android 14 emulator, on a direct connection, and through the relay stand-in with the phone on mobile data. Locking a real Mac
was tested once from a sandboxed test app; turning on a Mac display that is off has not been tested.

Built but not yet tested on real hardware: camera QR scanning, automatic discovery from a phone, Finder's
Services menu, global shortcuts, drag and drop, open at login, battery behaviour, files over 300 MB. 

Quick Share receiving was tested against a separate simulated phone (`macos/scripts/quick-share-check.mjs`), not yet a real one. Google does not
document the exchange, so a future Android update could break it. Finder's Share menu was tested with files and folders; the Quick Action
has not been tried from Finder itself.

Not built: WebRTC and push wake-up. The relay covers different networks without them.

## Build

Mac (Command Line Tools are enough):

    macos/scripts/build-app.sh      # writes dist/Tether.app and dist/Tether-mac.zip
    macos/scripts/check.sh          # runs the end-to-end checks

Android (JDK 17, Android SDK platform 37):

    export JAVA_HOME=/path/to/jdk17
    echo "sdk.dir=$HOME/Library/Android/sdk" > android/local.properties
    android/scripts/make-key.sh     # once; creates your private signing key
    cd android && ./gradlew :app:testDebugUnitTest :app:assembleRelease

**Back up `android/tether.keystore` and `android/keystore.properties`.** Without them you cannot update the installed app,
only uninstall and start again. Both are ignored by Git; keep them private.

### Publishing a new version

Edit `version.properties` (raise both `version` and `code`), build both apps, then:

    cp android/app/build/outputs/apk/release/app-release.apk dist/Tether.apk
    gh release create v1.5 dist/Tether-mac.zip dist/Tether-mac.zip.sig dist/Tether.apk --title "Tether 1.5" --notes "What changed"

Keep these file names, and include the `.sig` file: without it, Macs can only offer the download page. `build-app.sh` makes it with the
Android release key. Both apps then offer the new version under **Check for updates**.

Developed by Apurva Donde
