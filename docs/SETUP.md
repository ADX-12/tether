# Setup

## Mac

1. Download and unzip `Tether-mac.zip` from the [latest release](https://github.com/ADX-12/tether/releases/latest). Move `Tether.app` to Applications and open it. It is not notarised, so if macOS blocks a copy that was downloaded or
   sent to you, use System Settings > Privacy & Security > Open Anyway.
2. Allow what macOS asks for:

| Prompt | Why |
|---|---|
| Local network | To talk to the phone |
| Notifications | Optional |
| Incoming connections (only if the firewall is on) | The phone connects to the Mac |
| Paste from other apps | To notice what you copy. Choose Allow for quiet syncing |

3. Shared Folders > Add Folder. Choose Downloads and anything else the phone may use. Nothing is shared by default.

Closing the window leaves Tether in the menu bar. Turn on Settings > Open at login to keep it available.

## Phone

1. Download `Tether.apk` from the [latest release](https://github.com/ADX-12/tether/releases/latest) on the phone and open it. Allow installing from that source.
   With USB debugging on: `adb install dist/Tether.apk`.
2. Open Tether and tap **Scan pairing code**.

## Pairing

1. Join both devices to the same Wi-Fi.
2. Mac: Dashboard > Show Pairing Code. Phone: scan it. Without a camera, use Copy as Text and Paste code as text.
3. Check that both screens show the same six digits, then confirm **on both**.

To revoke access, use Devices > Remove on the Mac or Settings > Remove on the phone. To pair again, repeat the steps.

## On the phone, recommended

| Setting | Why |
|---|---|
| Settings > Keep running in the background | Stops Android's battery saver from cutting the connection |
| Files > This phone > permission, then switch on folders | Lets the Mac browse Downloads, Pictures and so on. Optional |
| Quick Settings > edit > add **Clipboard to Mac** | One-tap clipboard from any app |

## Everyday use

| To do this | Mac | Phone |
|---|---|---|
| Send files | Menu bar drop area, Quick Send, ⌃⌥⌘S, Dock icon, or right-click in Finder > Services > Send with Tether | Share > Tether, or Home > Upload to Mac |
| Send clipboard | Automatic, or ⌃⌥⌘C | Tile, notification button, or select text > Send to Mac |
| Browse the other device | File Explorer | Files |

Received files go to `Downloads/Tether` on the Mac and `Download/Tether` on the phone. Both can be changed in Settings.

## Finder sharing

1. Open Tether once from Applications.
2. Go to System Settings > General > Login Items & Extensions. Under Extensions, turn on Tether for **Sharing** and Send with Tether for **Finder** or **Actions**. Wording varies by macOS version.
3. Right-click a file: Share > Tether, or Quick Actions > Send with Tether. It goes to your paired phone, or waits until the phone is back.

## Quick Share

On by default in the Mac's Settings. The phone needs no setup: both devices on the same Wi-Fi, then Share > Quick Share > your Mac, and Accept on the Mac.
Check that the four-digit code matches the one on the phone.
