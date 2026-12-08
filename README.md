# mecon-app

Experimental native Apple client for [MeshContinuum (MECON)](https://github.com/hoejriis/MeshContinuum), based on [MeshCore One](https://github.com/Avi0n/MeshCoreOne).

The target capabilities below are goals, not shipped features. The project aims to retain ordinary MeshCore communication while adding optional online messaging and mobile observation through a compatible MECON Backend.

## Target capabilities

- Native direct and channel messaging through a nearby MeshCore Companion over Bluetooth.
- Authorized online messaging and synchronized history through a configured Backend, even without a carried Companion.
- Mobile packet observation: relay eligible receptions from a connected Companion to the Backend using the phone's Internet connection.
- Optional location-correlated coverage contribution and simple active coverage tests, complementing rather than replacing dedicated mapping applications.
- Capability-aware device settings and clear connectivity, identity and transmission status.

Standalone MeshCore operation does not require a MECON account or Backend. Fleet and Deployment administration remain in the web Reader.

## Status

Experimental, in initial development. There is no published app release and no supported build; nothing here is distributed.

| Area | State |
| --- | --- |
| MeshCore One baseline (v1.8.0) | Imported with its history. Still carries upstream's app identity and in-app purchases; a change to the MeshContinuum identity, bundle identifiers and URL scheme, and the removal of purchases, is in progress and not merged. |
| CI | On GitHub-hosted `xcode-27` runners (Xcode 27, iOS 27 simulator, iPhone 17e). Every pull request runs lint, format and code-generation checks, the package tests and an unsigned simulator build. The full app test suite runs only by hand or weekly on `main` and is not green yet; a baseline is being recorded. |
| `MECONReaderAPI` | A standalone Swift package for the Backend Reader API, tested against mock HTTP and event-stream transports with synthetic data only. See its [README](MECONReaderAPI/README.md) for what it implements and does not, and [PIN.md](MECONReaderAPI/Contract/PIN.md) for the pinned contract version. |
| Not yet done | The package is not wired into the app interface. There is no real Backend login, no test against a real Backend, no real Bluetooth interoperability test and no release. |

## Documentation

- [Architecture and integration boundaries](docs/ARCHITECTURE.md)
- [Development roadmap and acceptance](docs/ROADMAP.md)
- [Contributing](CONTRIBUTING.md), [development](docs/Development.md) and [testing](docs/Testing.md)
- [Upstream baseline, merge procedure and license inventory](docs/UPSTREAM.md); upstream's original README is kept as [historical reference](docs/UPSTREAM_README.md)
- [Reader API package](MECONReaderAPI/README.md)
- [Proposed interface references](docs/interface-references.md) (not approved or implemented)
- [Documentation inventory](docs/DOCS_INVENTORY.md)
- [Public Backend contracts](https://github.com/hoejriis/mecon-backend/tree/main/contracts)
- [Public firmware and device contracts](https://github.com/hoejriis/mecon-firmware/tree/main/docs/contract)

## Licensing

This repository contains MeshCore One v1.8.0, imported with its full history, and is licensed under the GNU General Public License v3 (`LICENSE`). Its Swift MeshCore library is under MIT. [docs/UPSTREAM.md](docs/UPSTREAM.md) records the pinned upstream revision, how upstream releases are merged, local changes, and the license inventory, including the assets still to be reviewed before any distribution. The separate MECON Backend and web Reader retain their own licenses.
