# Roadmap

mecon-app is a native client for MeshContinuum on iPhone and iPad. It is a MeshCore client for a nearby Companion radio, and with a MECON Backend it adds online messaging, history and coverage contribution. The radio side works without any Backend.

**Shipped** (in the internal TestFlight builds; the [README](../README.md#status) says how each part has been checked):

- The MeshCore One baseline with the app's own identity.
- Sign-in to a Backend, its conversations in Chats, sending, and contact and channel changes for each identity.
- Joining a Deployment from an invitation, with failover between its endpoints.
- Offline mode, and push registration.
- Reception capture on the device, and coverage contribution.

**Planned** work is in the tracker, as [milestones](https://git.deimos.dk/hoejriis/mecon-app/milestones) and [issues](https://git.deimos.dk/hoejriis/mecon-app/issues), and nowhere else. Builds are on the [releases page](https://git.deimos.dk/hoejriis/mecon-app/releases).

## Principles

- Native standalone communication stays independent of any Backend; Backend online messaging is an additional, authorized path.
- Local sending is scoped to the identities and paths the user is authorized for; an uncertain send is never retried silently.
- Credentials and keys use secure platform storage.
- Mobile packet observation is independent of the opt-in location-correlated coverage contribution. The app has no access to internal raw-capture interfaces.
- Fleet and Instance administration are web-only; the app does not offer them.

Public contracts: [Backend](https://github.com/hoejriis/mecon-backend/tree/main/contracts), [firmware](https://github.com/hoejriis/mecon-firmware/tree/main/docs/contract).
