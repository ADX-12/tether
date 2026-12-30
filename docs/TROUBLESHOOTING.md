# Troubleshooting

| Problem | Try |
|---|---|
| "Could not reach the Mac" while pairing | Same Wi-Fi on both? Guest networks often block devices from each other. Check System Settings > Privacy & Security > Local Network, and the firewall. Turn off VPNs |
| Phone stays offline | Open Tether on the Mac, wake it, then tap refresh on the phone. Settings > Connect automatically must be on for both |
| Disconnects when the phone screen is off | Turn on Settings > Keep running in the background. Samsung, Xiaomi and OnePlus have their own battery lists too |
| Phone text does not reach the Mac by itself | Android forbids background clipboard reading. Use the tile, notification button or Send to Mac |
| Mac text does not reach the phone | Look for a banner on the Clipboard page. In Privacy & Security, allow Tether under Paste from Other Apps |
| No Downloads folder on the phone's list | Files > This phone > Open permission settings, allow, go back, switch Downloads on |
| "Send with Tether" is missing in Finder | Open Tether once from Applications, then check System Settings > Keyboard > Keyboard Shortcuts > Services |
| Keychain asks for a password after rebuilding the Mac app | Expected without a paid developer certificate. Choose Always Allow |
| APK will not update: signatures differ | It was built with another key. Uninstall first, then pair again |
| A folder download starts over after a break | Folder ZIPs are made fresh each time. Single files do resume |
| "Not enough free space on the phone" | The phone briefly needs twice the file's size while it checks and saves the file |
| Relay: "The database refused access" | Publish the rules from the setup screen. The user ID in them must match the account you signed in with |
| Relay: "Turn on Email/Password sign-in" | Firebase console > Authentication > Sign-in method |
| Relay works on Wi-Fi but not mobile data | Turn off Wi-Fi only in the phone's Settings |
| Phone has no relay setting | It receives the setup from the Mac. Connect once on the same Wi-Fi after turning the relay on |
| "Waiting for Wi-Fi: larger than the relay limit" | It sends itself on the same network, or raise the limit in the Mac's Settings |
| Mac missing in Quick Share | Same Wi-Fi on both, not a guest network. Allow Tether under System Settings > Privacy & Security > Local Network, and check that Quick Share is on in Tether's Settings |
| Tether missing in Finder's Share menu | Turn it on in System Settings > General > Login Items & Extensions. Keep Tether in Applications |
| Android blocks "Let the Mac lock this phone" | Newer Android versions restrict apps installed from a file. Open Settings > Apps > Tether, tap the three dots, choose Allow restricted settings, then try again |
| Android will not uninstall Tether | Turn off Let the Mac lock this phone first |
| Mac cannot turn on the phone's screen | Android Settings > Apps > Special app access > Turn screen on > allow Tether. Also turn on Keep running in the background |
| Phone cannot reach the Mac after a while | The Mac fell asleep. On a MacBook, turn on System Settings > Battery > Options > Prevent automatic sleeping on power adapter when the display is off, and keep it plugged in with the lid open |
| Mac update: "macOS did not let Tether replace itself" | System Settings > Privacy & Security > App Management > allow Tether, then try again. Or choose Download Instead |
| Mac update: "Move Tether to the Applications folder" | Tether was opened from Downloads. Quit it, move it to Applications and open it there |
| Phone update asks for a permission | Allow Tether under Install unknown apps, go back, and the update continues |
