# Privacy

This describes what the MeshContinuum app (mecon-app) does with your data, as built from this repository. It describes the code as it is; if a change to the app changes any of this, this page changes in the same pull request.

**In short:** the app has no analytics, no tracking and no advertising. Your messages, contacts and settings are kept on your device. The app contacts the internet only for the features listed below. Using the app with your own radio needs no account. If you choose to sign in to a MECON Backend, that Backend receives your e-mail address, the messages you read and send through it, and your user ID (see "MECON Backend").

## What stays on your device

- **Messages, contacts, channels and devices** are kept in the app's own database on the device. The app does not sync them to iCloud, but the phone's own backups (iCloud Backup, or a backup to a computer) include this database, as they do most apps' data.
- **Settings** are kept in the app's preferences on the device.
- **Passwords** you enter for MeshCore nodes, and the session for a MECON Backend you sign in to, are kept in the iOS Keychain on this device only. If you leave a Deployment while one of its servers cannot be reached, that server's address and your session there stay in the Keychain until the app has signed you out of it; nothing else of the Deployment is kept.
- **Reception capture** (Settings › Reception Capture) is off unless you turn it on. When on, it records the packets your radio receives and their signal measurements, with no decrypted content and no location, in a bounded store on the device. It is not uploaded. You can clear it on its page.
- **Coverage** (Settings › Coverage) is off unless you choose Passive or Active, each with its own consent. With Passive, and location while the app is in use, each packet your radio hears from a repeater is stored with your phone's position at that moment in an encrypted outbox on the device. With Active, a test you start stores the answers to one discovery request with your position. Choosing Off or withdrawing consent deletes the outbox and its key. When you are signed in to a Backend that offers coverage sources, the outbox is uploaded to it under a credential issued for this app and revoked when you turn coverage off or sign out; otherwise nothing is uploaded.
- **Debug logs** are collected only while you turn them on (Settings › Feedback), with one exception: the app's own MECON Backend lines (sign-in and sync status changes, failed and slow requests, with no message content, names or keys) are kept for up to 7 days whether or not collection is on. Exporting them creates a text file that you share yourself through the share sheet. The export also lists the app's recent Reader API requests to a MECON Backend (path templates, statuses, durations, error kinds, request ids) and the steps of its synchronization with item counts, never their content; this list is held in memory only, whether or not collection is on.
- **Offline Backend store.** If you use a MECON Backend, the conversations last read are also kept in an encrypted store on the device (its key is in the Keychain on this device only) so they can be shown when the Backend cannot be reached. The app unlocks it with Face ID, Touch ID or your device passcode. The authentication happens on the device through iOS; the app never receives your face or fingerprint data. The store is deleted when you sign out or remove the Backend.
- **Backups** (the backup export in Settings) create a file of your app data that you save or share yourself. The app itself backs nothing up to a server; the phone's own backups are described above.

## What goes over the radio

The app talks to your own MeshCore radio (your Companion device) over Bluetooth, or over Wi-Fi on your local network if you connect it by address. Through it, your messages and your node's advertisement go out over the mesh radio network, where other people's radios can receive them. MeshCore encrypts direct messages, and channel messages with the channel's key; a public channel's key is widely known, so treat what you post there as public. Your node's name and public key are visible to the mesh.

**Your location** goes out over the radio only if you choose to: turning on "Share location publicly" adds your position to your node's advertisement, and the chat's share menu can insert your coordinates into a message you send. Both are off unless you use them.

## MECON Backend

A MECON Backend is an optional online service that the app can sign in to for online conversations. You enter its address yourself in Settings, or accept an invitation that names one. The app has no built-in Backend: each Backend is run by its own operator, who receives the data below. Standalone radio use never contacts a Backend.

Once you add a Backend and sign in, the app sends it:

- **Your e-mail address**, to receive the sign-in link, and the confirmation code that completes the sign-in.
- **Your messages and conversation activity**: the app reads your Backend conversations, contacts and channels, and sends the messages, contact and channel changes you make through it.
- **Your user ID and identities**: the Backend's identifiers for your account, which the app uses to sign requests and show your conversations.

This data is linked to your account, is used only to provide the service, and is not used for tracking or advertising by the app. How long the Backend operator keeps it, and what else the operator does with it, is governed by that operator's own policy. Sign out or remove the Backend in Settings to stop. The app keeps your Backend session in the iOS Keychain.

## What the app sends over the internet

| Feature | Contacted | What is sent | When |
|---|---|---|---|
| Maps | OpenFreeMap (`tiles.openfreemap.org`); for the satellite and topographic layers, Esri (`server.arcgisonline.com`) and OpenTopoMap (`a.`, `b.` and `c.tile.opentopomap.org`) | Requests for the map tiles of the area you view, which reveal that area, and your IP address | When you view a map or download an offline map |
| Line of sight | Open-Meteo (`api.open-meteo.com`) | The coordinates of the points you pick, to look up their elevation | When you use the line-of-sight tool |
| Radio preset suggestion | Apple's geocoding service | Your device's location, to find your region | When the app suggests a radio preset for your area |
| Link safety list | `malware-filter.gitlab.io` (fallback `curbengh.github.io`) | A plain download of a public list of malicious web domains; nothing about you | At most once every 7 days |
| Link previews | The website named in a message, and Giphy (`media.giphy.com`, `i.giphy.com`) for GIF messages | A normal web request for that page or image, and your IP address | Off unless you turn on link previews (Settings); then for links in messages you view |
| MECON Backend | The Backend address you enter, or one named in an invitation you accept | Your e-mail address, sign-in, user ID, the device's push token (if that Backend offers push), and the reads and sends you make in the app's Backend pages (see above) | Only after you add a Backend and sign in |

Each service's own privacy policy applies to what it receives. The app sends none of these services an identifier for you beyond what a web request carries. The app contains no analytics or crash-reporting service and no advertising or attribution code.

## Permissions

- **Bluetooth:** to connect to your MeshCore radio, also in the background, so messages arrive without opening the app.
- **Location (while using the app):** to suggest a radio preset, show your position on maps and sort contacts by distance, and, only if you turn it on, to share your location over the mesh as described above.
- **Local network:** only if you connect to a radio by its Wi-Fi address; iOS asks once. The app connects only to the address you enter.
- **Camera:** to scan QR codes for channels, contacts and MECON Deployment invitations.
- **Face ID:** only to unlock the offline Backend store on this device, as described above. The check is done by iOS; nothing about it leaves the device.
- **Background activity:** Bluetooth background mode keeps the connection to your radio. A periodic background refresh task reads your radio's battery level over that connection, so the app can warn you with a local notification when it is low; it contacts no server.
- **Notifications:** local notifications for new messages and low radio battery. If you are signed in to a MECON Backend that offers push to the app, the app registers with Apple's push service and sends that Backend the device's push token, the app's identifier and whether it is a sandbox or production token; it asks the Backend to remove the token when you sign out, remove the Backend or switch to another Backend address. The app keeps the token in memory only. Without such a Backend it does not register and no token is sent.

## Questions

Please open an issue at https://git.deimos.dk/hoejriis/mecon-app/issues.
