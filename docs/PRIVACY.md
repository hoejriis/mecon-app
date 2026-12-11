# Privacy

This describes what the MeshContinuum app (mecon-app) does with your data, as built from this repository. It applies to the TestFlight builds for internal testing. It describes the code as it is; if a change to the app changes any of this, this page changes in the same pull request.

**In short:** the app has no account with us, no analytics, no tracking and no advertising. Your messages, contacts and settings are kept on your device. The app contacts the internet only for the features listed below, and sends no personal data to its developers.

## What stays on your device

- **Messages, contacts, channels and devices** are kept in the app's own database on the device. They are not synced to iCloud.
- **Settings** are kept in the app's preferences on the device.
- **Passwords** you enter for MeshCore nodes, and the session for a MECON Backend you sign in to, are kept in the iOS Keychain on this device only.
- **Reception capture** (Settings › Reception Capture) is off unless you turn it on. When on, it records the packets your radio receives and their signal measurements, with no decrypted content and no location, in a bounded store on the device. It is not uploaded. You can clear it on its page.
- **Coverage** (Settings › Coverage) is off unless you choose Passive or Active, each with its own consent. With Passive, and location while the app is in use, each packet your radio hears from a repeater is stored with your phone's position at that moment in an encrypted outbox on the device. With Active, a test you start stores the answers to one discovery request with your position. Choosing Off or withdrawing consent deletes the outbox and its key. Nothing is uploaded today, because no upload credential can be issued yet.
- **Debug logs** are collected only while you turn them on (Settings › Feedback). Exporting them creates a text file that you share yourself through the share sheet.
- **Backups** (the backup export in Settings) create a file of your app data that you save or share yourself. Nothing is backed up anywhere automatically.

## What goes over the radio

The app talks to your own MeshCore radio (your Companion device) over Bluetooth. Through it, your messages and your node's advertisement go out over the mesh radio network, where other people's radios can receive them. MeshCore encrypts direct messages, and channel messages with the channel's key; a public channel's key is widely known, so treat what you post there as public. Your node's name and public key are visible to the mesh.

**Your location** goes out over the radio only if you choose to: turning on "Share location publicly" adds your position to your node's advertisement, and the chat's share menu can insert your coordinates into a message you send. Both are off unless you use them.

## What the app sends over the internet

| Feature | Contacted | What is sent | When |
|---|---|---|---|
| Maps | OpenFreeMap (`tiles.openfreemap.org`); for the satellite and topographic layers, Esri (`server.arcgisonline.com`) and OpenTopoMap (`tile.opentopomap.org`) | Requests for the map tiles of the area you view, which reveal that area, and your IP address | When you view a map or download an offline map |
| Line of sight | Open-Meteo (`api.open-meteo.com`) | The coordinates of the points you pick, to look up their elevation | When you use the line-of-sight tool |
| Radio preset suggestion | Apple's geocoding service | Your device's location, to find your region | When the app suggests a radio preset for your area |
| Link safety list | `malware-filter.gitlab.io` (fallback `curbengh.github.io`) | A plain download of a public list of malicious web domains; nothing about you | At most once every 7 days |
| Link previews | The website named in a message, and Giphy for GIF messages | A normal web request for that page or image, and your IP address | Off unless you turn on link previews (Settings); then for links in messages you view |
| MECON Backend | The Backend address you enter, or one named in an invitation you accept | Your sign-in, and the reads and sends you make in the app's Backend pages | Only after you add a Backend and sign in |

Each service's own privacy policy applies to what it receives. The app sends none of these services an identifier for you beyond what a web request carries.

## Permissions

- **Bluetooth:** to connect to your MeshCore radio, also in the background, so messages arrive without opening the app.
- **Location (while using the app):** to suggest a radio preset, show your position on maps and sort contacts by distance, and, only if you turn it on, to share your location over the mesh as described above.
- **Camera:** to scan QR codes for channels, contacts and MECON Deployment invitations.
- **Notifications:** local notifications for new messages. The app does not use remote push notifications.

## Questions

Please open an issue at https://github.com/hoejriis/mecon-app/issues.
