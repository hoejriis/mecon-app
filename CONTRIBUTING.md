# Contributing to mecon-app

mecon-app is an experimental native Apple client for MeshContinuum, forked from the GPL-3.0 [MeshCore One](https://github.com/MeshCore-One/MeshCoreOne) app. Contributions are welcome through issues and pull requests on [hoejriis/mecon-app](https://git.deimos.dk/hoejriis/mecon-app).

The source, Issues, pull requests, CI and TestFlight builds are on the forge ([git.deimos.dk/hoejriis/mecon-app](https://git.deimos.dk/hoejriis/mecon-app)). GitHub holds a mirror of the source and documentation ([github.com/hoejriis/mecon-app](https://github.com/hoejriis/mecon-app), mirror). Please file Issues and open pull requests on the forge.

If you have no forge account, send problems and questions as a [GitHub Issue on the mirror](https://github.com/hoejriis/mecon-app/issues). The project refiles anything actionable on the forge and closes the GitHub Issue with a pointer. TestFlight is for internal testing only, so there is no external beta to join.

Changes to code that comes from upstream and is not specific to this project may also be worth offering to the upstream project, which has its own process (see [Upstream reference](#upstream-reference-meshcore-one-guidance)). Questions about this fork belong in this repository, not with upstream.

## Before starting work

Open an issue on this repository to discuss non-trivial changes first, so that effort is not spent on something that does not fit the project direction (see [docs/ROADMAP.md](docs/ROADMAP.md) and [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)). Typo fixes and small corrections do not need prior discussion.

## Pull requests

- Describe the change and why it is made.
- Keep a pull request to one logical change. Do not bundle unrelated commits or drive-by refactors.
- Stage your changes (`git add`), then run `make lint` and fix warnings and errors: SwiftLint (strict), SwiftFormat and the generated-code check, as CI's lint-linux and linting jobs do. It ends by failing on any unstaged change, which is how it catches generated code that was not regenerated.
- State how you tested it and on which simulator or device. CI runs lint and the package tests on every pull request, and the full app suite on an approved head (below; see [docs/Testing.md](docs/Testing.md)); while developing, run the relevant suites locally, or `make check` for the checks a Mac can run.
- Docs change in the pull request that ships the behaviour, and nowhere else. `docs/ARCHITECTURE.md` describes what is shipped; planned work is an Issue, not a sentence in `docs/`.
- Use only synthetic data in tests, fixtures, screenshots and examples: no real tokens, sessions, device keys, contacts, locations or message content.
- Do not edit the vendored contract files under `MECONReaderAPI/Contract/`; they are pinned and checksummed (see `MECONReaderAPI/Contract/PIN.md`).
- Merging upstream releases follows [docs/UPSTREAM.md](docs/UPSTREAM.md) and uses a merge commit, never a squash or rebase.

Every pull request gets an automated code review, posted as a comment on the pull request, before it is merged. On security, keychain, BLE pairing, authentication or release-gate code, every finding is addressed or answered before merge. A pull request is merged once its `ci / gate` check is green and it has an approving review from a maintainer other than its author, on its latest commit: `main` requires one approval, a request for changes blocks the merge, and a new push dismisses earlier approvals. A request that lacks a description, tests or a clear scope may be sent back for changes.

Push freely and ask for review: the slow app suite (`app-tests`) runs on a pull request only on a head that has an approving review from a maintainer other than the author. Once the head is approved, the author adds the `app-tests` label (or removes and adds it) to start that run. On a pull request from a fork only a maintainer can add labels, so ask for it in a comment. Until it has run, `ci / gate` is red. A new push needs a new approval. A pull request labelled `full-ci` runs the suite on every head. A change the suite does not check (only `docs/` or Markdown files) needs neither. A run that needs the Mac runner while it is offline waits for it, so app pull requests prepared overnight are best bundled for the morning.

### Pull requests from forks

CI runs on a self-hosted runner. Workflows for a pull request from a fork, opened by someone without write access, wait until a maintainer approves the run. A maintainer reads the change first, workflow files and scripts included, and then uses **Approve once**, which runs only the pending workflows. **Approve always** trusts that author on this repository from then on, so it is kept for people who are given write access anyway. Approving a run does not approve the pull request itself, which still needs its review.

### Merge rules

- Pull requests are squash-merged by default.
- Rebase only to resolve a conflict, and then once, at merge time.
- Upstream merges keep a merge commit (see [docs/UPSTREAM.md](docs/UPSTREAM.md)).
- A red `main` is fixed within the hour, or the change that broke it is reverted.
- A test that fails twice with no cause in the code moves to the advisory set, with an issue filed the same day. CI retries a failing test once; a run is not requeued again and again.
- Releases are tagged from a green `main`; the version change rides in the pull request that should ship. After `ci / gate` passes on `main`, the `release-candidate` job tags `v<version>` on that commit when the tag does not exist yet and the commit is still the newest on `main`, at most once every two hours; the tag, pushed with the repository's release deploy key, starts the TestFlight upload. A version change that lands inside the two-hour window is tagged by the next green push to `main` after it, on that newer commit; there is no timer. To tag it without waiting for a push, run the `release-candidate` workflow by hand on `main` once the window has passed and main's CI is green: the same checks apply, and the run fails with its reason when it tags nothing. Nobody creates a tag by hand.

Contributions are licensed under the repository's license (GPL-3.0; the MeshCore library is MIT).

### Owner steps and the sitting sheet

An Issue that waits for acceptance by the owner carries the `Awaiting UAT` label and states what to do in a comment whose first non-empty line is exactly `**Owner step**`. A line `Needs: first` (a step the others depend on, listed before every group), `Needs: none` (no radio), `Needs: radio` (a radio over BLE) or `Needs: device` (a paired Companion or another physical device) says what the step requires; without it, `device` is assumed. Write the step against "the current TestFlight build", not a version number. Only the latest such comment on an Issue counts, and only one written by the repository's owner or a collaborator: a step posted by anyone else is ignored. `scripts/sitting_sheet.py` collects these steps into one comment on the acceptance grouping Issue, filling in the build, and lists the Issues that have none. After each TestFlight upload, a job of `testflight.yml` rewrites that comment with the uploaded build's number; the `sitting sheet` workflow does the same by hand (its optional input is the build number). `FORGE_TOKEN=<token> python3 scripts/sitting_sheet.py --dry-run` prints it; the token lets it check who wrote each step.

## Getting started

### Prerequisites

- **Xcode 27** (`xcodeVersion` in `project.yml`), selected as the active developer directory, and [Homebrew](https://brew.sh).
- **Swift 6.2** language mode (`SWIFT_VERSION` in `project.yml`).
- **GNU Make 3.82 or newer** (`make`): the system make on macOS is older and the `Makefile` refuses it.
- **XcodeGen** (project generation) and **SwiftGen** (localization code).
- **SwiftLint** and **SwiftFormat**: needed by `make lint` and `make check`. CI uses the SwiftFormat version that `ci.yml` pins, so another version can format differently.
- **xcsift**: required by `make test-app` (and so by `make test` and `make check`), which pipes `xcodebuild` through it.

### Project setup

```bash
git clone https://git.deimos.dk/hoejriis/mecon-app.git
cd mecon-app
brew install make xcodegen swiftgen swiftlint swiftformat xcsift
# Homebrew installs GNU Make as gmake. This also makes plain `make` mean it, in this shell.
export PATH="$(brew --prefix make)/libexec/gnubin:$PATH"
gmake generate        # writes MC1.xcodeproj, and a gitignored dev.yml for your Apple team ID
gmake test-packages   # MeshCore and MC1Services package tests on the macOS host
```

The app suite defaults to the simulator `iPhone 17e` with `OS=27.2`. If you have another one, name it:

```bash
gmake test-app SIM="platform=iOS Simulator,name=<device>,OS=<version>"
```

The project is generated by XcodeGen from `project.yml`; never edit `MC1.xcodeproj` directly. Make configuration changes in `project.yml` and regenerate. Project and scheme names (`MC1`) are still upstream's. Then open `MC1.xcodeproj`.

Run `make help` for the developer shortcuts. See [docs/Development.md](docs/Development.md) and [docs/Testing.md](docs/Testing.md).

### Testing

```bash
make test-meshcore   # MeshCore package, macOS host
make test-services   # MC1Services package, macOS host
make test-app        # full app suite, iPhone 17e on an iOS 27 simulator
```

The full app suite runs on approved pull request heads but is slow (about 35 to 50 minutes); while developing, prefer the package suites and targeted `-only-testing` filters. The standalone `MECONReaderAPI` package is tested with `swift test --package-path MECONReaderAPI`.

### Branches

- `main` is the development branch of this repository.
- Create a branch from `main` named `{type}/short-descriptive-name`, where type is `feature`, `fix`, `refactor` or `chore`, and open the pull request against `main`.

### Using AI assistance

AI-assisted contributions are accepted on the same terms as any others: you are responsible for understanding, testing and explaining what you submit. Review generated changes critically, test them on a simulator or device, and keep the change small and focused.

## Upstream reference: MeshCore One guidance

The text below is the upstream project's own contribution guidance, kept for reference. It applies to contributions to upstream, not to this repository: its routes (Discord, Matrix), its `dev` branch, its pull request checklist and its closing rules do not apply here. It was written by upstream's maintainer; "I" and "me" refer to them.

> **Before starting work (upstream):** discuss the idea first, by GitHub issue, in the MeshCore Discord (a MeshCore One forum post), or by Matrix message to the maintainer. Upstream may close pull requests that skip this step.
>
> **Pull requests (upstream):** include a description, an overview of changes and the testing performed; keep to one logical change; run `swiftlint lint`; run the test suite. Upstream requires a checklist in the description (discussed with the maintainer, `CONTRIBUTING.md` read, testing documented, not low effort) and runs an automated check that closes pull requests without it. That check is not part of this repository.
>
> **AI-assisted contributions (upstream):** upstream's maintainer built the project with AI and recommends: plan with a strong reasoning model and research tools, write the plan to a file, review it in a fresh chat, refine, implement, review the changes in a new chat, test manually including edge cases, and describe the reason for the change in the pull request.
>
> **Branches (upstream):** development on `dev`, `main` reserved for releases, branches named `{type}/short-descriptive-name`.

Upstream repository: https://github.com/MeshCore-One/MeshCoreOne
