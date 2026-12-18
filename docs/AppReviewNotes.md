# App Review notes (draft)

Draft text for the App Store Connect "Notes" field. Plain English, for Apple's reviewers. Not yet submitted.

## What the app is

MeshContinuum is a companion app for MeshCore LoRa radios. It talks to the radio over Bluetooth (or Wi-Fi) and lets people send text messages through a community-built, off-grid mesh network. Without a MeshCore radio the app has nothing to connect to, so a reviewer without one cannot use the normal flow.

To let you review the whole app without hardware, it has a demo mode with a simulated radio and made-up data.

## How to unlock demo mode

1. Launch the app on a fresh install. On the welcome screen tap **Pair a radio**.
2. On the "A couple of permissions" screen tap **Continue**. Both permissions are optional and you can decline them.
3. You are now on the **Pair your device** screen. Tap the large title "Pair your device" three times in quick succession.
4. An alert titled **Demo Mode Unlocked** appears. Tap **OK**.
5. The main button now reads **Continue in Demo Mode**. Tap it. The app connects to the simulated radio.
6. On the region screen tap **Skip for now**.

You land on the Chats tab with the demo conversations. Demo mode can be switched off again under Settings, in the Demo Mode section.

## What you can try in the demo

All names, messages, positions and radio details in the demo are invented. Nothing is sent over the air and nothing leaves the device.

- **Chats:** direct conversations with several demo contacts (for example Alice Chen and Bob Martinez) and group channels (for example Public, Bay Area, Trail Crew and Mesh HQ), with unread counts, pinned and muted channels, and message history. You can open a conversation and use the composer.
- **Nodes (contacts):** demo people, a room server, repeaters and a sensor, including a blocked contact.
- **Map:** the demo nodes shown at their made-up positions.
- **Tools:** Live Map, Trace Path, Line of Sight, RX Log, Noise Floor, Discover Nodes and CLI. These work against the simulated radio, so some show limited or sample data.
- **Report and Block:** **Report** is offered on a received message (press and hold it) and on a contact. In a radio conversation there is no server to send a report to, so Report and Block blocks the sender on the device and confirms it. A sender can also be blocked directly, from a message's actions or a contact.
- **Settings:** app preferences and the Demo Mode switch.

## The optional MECON Backend

The app can also sign in to a MECON Backend, an optional service run by a community operator. Signing in needs an invitation from a Backend operator, or the address of a self-hosted Backend, so it is not available in the demo and not needed to review the app. Everything described above works without it.

## Screen recording

A screen recording of the app working with a real MeshCore radio is attached to this submission: [recording link]
