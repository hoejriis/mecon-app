# mecon-app

Experimental native Apple client for [MeshContinuum (MECON)](https://github.com/hoejriis/MeshContinuum), based on [MeshCore One](https://github.com/Avi0n/MeshCoreOne).

The project aims to retain ordinary MeshCore communication while adding optional online messaging and mobile observation through a compatible MECON Backend.

## Target capabilities

- Native direct and channel messaging through a nearby MeshCore Companion over Bluetooth.
- Authorized online messaging and synchronized history through a configured Backend, even without a carried Companion.
- Mobile packet observation: relay eligible receptions from a connected Companion to the Backend using the phone's Internet connection.
- Optional location-correlated coverage contribution and simple active coverage tests, complementing rather than replacing dedicated mapping applications.
- Capability-aware device settings and clear connectivity, identity and transmission status.

Standalone MeshCore operation does not require a MECON account or Backend. Fleet and Deployment administration remain in the web Reader.

## Status

Initial development. The MeshCore One baseline is imported; its build and tests run in CI on GitHub-hosted macOS runners. Native integration, hardware interoperability and distribution have not yet been verified in this repository. No supported build or release is announced.

## Documentation

- [Architecture and integration boundaries](docs/ARCHITECTURE.md)
- [Development roadmap and acceptance](docs/ROADMAP.md)
- [Upstream baseline, merge procedure and license inventory](docs/UPSTREAM.md)
- [Public Backend contracts](https://github.com/hoejriis/mecon-backend/tree/main/contracts)
- [Public firmware and device contracts](https://github.com/hoejriis/mecon-firmware/tree/main/docs/contract)

## Licensing

This repository contains MeshCore One v1.8.0, imported with its full history, and is licensed under the GNU General Public License v3 (`LICENSE`). Its Swift MeshCore library is under MIT. [docs/UPSTREAM.md](docs/UPSTREAM.md) records the pinned upstream revision, how upstream releases are merged, local changes, and the license inventory, including the assets still to be reviewed before any distribution. The separate MECON Backend and web Reader retain their own licenses.
