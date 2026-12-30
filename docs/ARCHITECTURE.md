# Tether: architecture

Tether links one Mac and one Android phone (more later) for clipboard, files and folder browsing.

## How the devices talk

```
   Mac (listens)                                     Android (connects)
┌──────────────────┐   Wi-Fi, direct TCP     ┌──────────────────────┐
│ SwiftUI app      │◀═══════════════════════▶│ Compose app          │
│ menu bar item    │                         │ foreground service   │
│ TetherCore       │   Relay (opt-in)        │ core package         │
│                  │◀═══▶ Firebase RTDB ◀═══▶│                      │
└──────────────────┘   ciphertext only       └──────────────────────┘
        same Noise-encrypted channel on both paths
```

* The Mac listens on TCP 47110 and advertises `_tether._tcp` over Bonjour. The phone always dials.
  One long-lived connection carries everything in both directions, so only one side needs an open port.
* Every byte after the handshake is encrypted and authenticated end to end. The path (Wi-Fi or relay)
  is just a pipe for frames, so the relay cannot read or alter anything.
* Channel: `Noise_IKpsk2_25519_AESGCM_SHA256`. Gives mutual authentication, forward secrecy and an extra
  per-pair secret. It replaces TLS on the local link: TLS would need self-signed certificates and
  custom pinning on both platforms to reach the same guarantee. Traffic to Firebase is TLS *as well*.

## Which features need the cloud

| Feature | Needs Firebase? |
|---|---|
| Pairing, clipboard, transfers, browsing, offline queue on the same network | No |
| The same features when the devices are on different networks | Yes: the relay, off until you [set it up](FIREBASE.md) |

## Relay

Used only when the phone cannot reach the Mac directly. The phone returns to Wi-Fi by itself when the Mac is reachable again.

* Each connection gets two one-way mailboxes in your own Firebase Realtime Database. Entries are the same encrypted frames
  that travel over Wi-Fi and are deleted as soon as they are read.
* Uploads are paced below Firebase's limit of 64 MB of writes a minute, so expect about 0.6 MB/s.
* Files over the relay limit (100 MB unless changed) stay queued until both devices share a network.

Realtime Database is used instead of the suggested Firestore, WebRTC and Cloud Messaging: it streams changes over plain HTTPS,
so neither app needs the Firebase SDK, and one mechanism covers both signalling and data. The cost is speed: WebRTC could connect
directly on some networks. The phone's background service holds the connection, so no push message is needed.

## Pairing

1. The Mac shows a QR code: its public key, addresses, and a one-time 256-bit secret valid for 5 minutes.
2. The phone scans it and connects. Only a phone holding that secret can complete the handshake.
3. Both screens show the same 6-digit code, derived from the handshake. You confirm on both.
4. The Mac generates a new long-term pair secret and sends it over the encrypted channel.

Removing a device deletes its keys. Its next handshake is refused.

## Remote folder access

* Nothing is shared until you add a folder. Requests name a *shared folder ID* plus a relative path;
  absolute paths, `..` and symlinks that leave the folder are refused on the device that owns the files.
* macOS: the app is sandboxed. Folders are granted in the system open panel and kept as security-scoped bookmarks,
  so macOS itself blocks everything else.
* Android: custom folders use the Storage Access Framework. Android 11+ refuses to grant *Downloads* that way,
  so the standard folders (Downloads, Documents, Pictures…) need the optional "All files access" permission,
  and each one still has to be switched on.

## Transfers

Chunks of about 60 KB, a 4 MB window with acknowledgements, up to three at once. Data lands in a private partial file.
After an interruption the receiver reports how much it has and the sender continues from there. The file appears
in its destination only after its SHA-256 matches. Unfinished transfers are saved to disk and restart on reconnect.

## Clipboard: what the operating systems allow

| Direction | Behaviour |
|---|---|
| Mac → Android | Automatic, including in the background |
| Android → Mac, Tether open | Automatic when Tether comes to the front |
| Android → Mac, Tether in background | **Not automatic.** Since Android 10 only the focused app or keyboard may read the clipboard. Use the Quick Settings tile, the notification button, "Send to Mac" on selected text, or Share |
| macOS | Recent versions may ask before an app reads the clipboard. Choose Allow under Privacy & Security > Paste from Other Apps |

Items that password managers mark as concealed or transient are never read or sent.

## Other limits

* iOS-style instant wake is not possible: aggressive battery savers may stop the phone's service. Exempt Tether from battery optimisation.
* The Mac must be awake. Its display may be off or locked.
* Locking the Mac uses a private macOS call, because there is no public one. If Apple removes it, the phone shows an error and the rest keeps working.
* Locking the phone needs device admin with the single policy `force-lock`. Android then asks for the PIN, pattern or password, not a fingerprint.
* If the release key is lost, installed copies on both systems can no longer be updated from inside the app.
* Without a paid Apple Developer ID the Mac app is ad-hoc signed: it runs on your Mac but is not notarised.

## Roadmap

1 Architecture · 2 Mac app · 3 Android app · 4 Pairing · 5 Clipboard · 6 Transfers · 7 Browsing · 8 Relay and offline queue · 9 Testing · 10 Packaging

## Folders

```
Tether/
  docs/                      guides
  firebase/                  security rules for the relay
  macos/Sources/TetherCore/  protocol, crypto, transfers, files (no UI)
  macos/Sources/Tether/      SwiftUI app, menu bar, Services, shortcuts
  macos/Sources/tether-check/ automated end-to-end checks
  macos/scripts/build-app.sh builds Tether.app
  android/app/src/main/java/app/tether/core/  same protocol in Kotlin
  android/app/src/main/java/app/tether/       service, activities, Compose UI
```
