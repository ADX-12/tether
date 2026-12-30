# Security

| Topic | How it works |
|---|---|
| Encryption | Noise `IKpsk2` with X25519, AES-256-GCM and SHA-256. New keys per connection, renewed at least daily |
| Why not TLS on Wi-Fi | Noise gives the same protections (encryption, authentication of both sides, forward secrecy) without certificates |
| Pairing | One-time 256-bit secret in the QR code, valid 5 minutes, plus a 6-digit comparison confirmed on both devices |
| Unknown devices | Refused during the handshake, before any request is read |
| Mac keys | Keychain. Peers, clipboard history and the transfer list are AES-256-GCM encrypted on disk |
| Phone keys | Stored encrypted by a key in Android Keystore. Excluded from backups |
| Mac files | App Sandbox plus security-scoped bookmarks: macOS itself blocks folders you did not choose |
| Phone files | Only switched-on folders are served. `..`, absolute paths and escaping symlinks are refused |
| Relay | Same end-to-end encryption, plus HTTPS. Firebase sees when data moves, how much, and your devices' IP addresses, never content or file names |
| Relay access | Rules admit one account only. The Mac stores a refresh token, not the password, and gives it to paired phones over the encrypted channel |
| Integrity | SHA-256 checked before a received file appears in its folder |
| Logs | No file contents, names, clipboard text or keys are logged |
| Quick Share | Separate from pairing. While on, anyone on the same network can see this Mac's name and ask to send. Nothing is saved until you accept; the four-digit code shows whether you are connected to the right phone. Encrypted in transit. It cannot browse folders, read the clipboard or reach paired devices. Turn it off in Settings on networks you do not trust |
| Lock and wake | Only paired devices, over the same encrypted channel. There is no unlock request. Each device can refuse in Settings. On Android, Tether asks for the lock ability only: it cannot erase the phone or change its PIN |
| Finder extensions | Sandboxed. They see only the files you choose, and hand them to Tether |
| Updates | Checked only when you press the button, and installed only when you approve. Asks GitHub and sends nothing about you or your devices. The Mac app checks an RSA signature that covers the file and its version; Android checks that the key matches the installed app. A changed, older or foreign package is refused, even if the GitHub account were taken over |
| Mac updater | A small service inside the app that is not sandboxed, because a sandboxed app cannot replace itself. Only Tether can reach it. It checks the signature itself and only replaces the app it sits in. As the signature is checked, macOS does not ask about the unnotarised update again |

## Know the limits

* A paired device is trusted: it can read, change and delete files in shared folders, and send files, without asking each time.
  If you lose the phone, remove it on the Mac at once.
* The permission for standard phone folders is broad (All files access). Tether limits itself to the folders you switch on,
  but Android does not enforce that. Use "Add another folder" instead if you prefer Android to enforce it.
* Deleting a phone file from the Mac is permanent. Deleting a Mac file from the phone moves it to the Trash.
* With the relay on, a removed phone could still hold the Firebase token. It cannot decrypt anything or connect to the Mac, but it could
  disturb or fill the relay. If a phone is lost, change the relay account's password in Firebase and set up the relay again.
* Clipboard items marked private by password managers are skipped. An app that does not mark them cannot be recognised.
* Partial and queued files wait unencrypted in the app's private storage until sent or finished.
* The Mac announces a random-looking device tag on the local network. It does not contain your name.
* This protocol implementation is new and has not been independently audited.
