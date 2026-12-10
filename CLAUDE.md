# Ambra

Non-custodial dual-chain mobile wallet for Bitcoin (testnet4) and Sequentia: a Flutter UI
over a shared Rust core. Android-first; `app/ios/` is a scaffold only.

Everything here is testnet. Node and consensus conventions live in the
[`Sequentia`](https://github.com/ConcatenaLabs/Sequentia) repo, not here.

## Layout

| Path | What it is |
|---|---|
| `ambra_core/` | The Rust crate (`ambra_core`), `crate-type = ["cdylib", "staticlib", "lib"]`. FFI surface is `ambra_core/src/api/mod.rs` and `src/api/signer.rs`. |
| `app/` | The Flutter app. **`pubspec.yaml` lives at `app/pubspec.yaml`, not at the repo root.** |
| `app/lib/src/rust/` | Generated flutter_rust_bridge bindings. Committed, but never hand-edited. |
| `docs/SPEC.md` | Product and design spec, including the finality-UX rules. |

## It does not build standalone

`ambra_core/Cargo.toml` takes a `path` dependency on `../../seqln/contrib/seqln-signer` and
carries a `[patch.crates-io]` block redirecting `lwk_common`, `lwk_signer`, `lwk_wollet` and
`elements` to `../../SWK/`. The leaf wallet (`src/leaves.rs`) is `arca-wallet` from
ConcatenaLabs/arca as a git dependency at a pinned revision; a second patch block points the
kit crates it names from SWK's repository at the same `../../SWK/` checkout. Building it
needs `protoc`. **SWK and seqln must be checked out as siblings of `ambra/`**, on
the branches the README names:

```sh
git clone https://github.com/ConcatenaLabs/ambra.git
git clone -b sequentia https://github.com/ConcatenaLabs/SWK.git
git clone -b sequentia-stable https://github.com/ConcatenaLabs/seqln.git
```

## Build and test

Toolchain per the README: Linux host, Rust stable, Flutter with Dart SDK >= 3.12, Android SDK
with NDK `29.0.14206865` (pinned in `app/android/app/build.gradle.kts`), `cargo-ndk`, and
`flutter_rust_bridge_codegen` 2.12.0.

```sh
# Rust core (host build; also produces the cdylib the Flutter host tests load)
cd ambra_core && cargo build

# Cross-compile for Android
rustup target add aarch64-linux-android
cargo install cargo-ndk
cargo ndk -t arm64-v8a -o ../app/android/app/src/main/jniLibs build --release

# App
cd ../app && flutter pub get
flutter build apk --release        # or: flutter run
```

Tests, from `ambra_core/`:

```sh
cargo test --test smoke --test signer_conformance --test payment_limit --test seqob_relay_offer
cargo test --test sync -- --nocapture
SEQUENTIAD_EXEC=/path/to/sequentiad cargo test --test stake_records -- --nocapture
SEQUENTIAD_EXEC=/path/to/sequentiad cargo test --test contracts -- --nocapture
SEQUENTIAD_EXEC=/path/to/sequentiad cargo test --test issuance -- --nocapture
AMBRA_LEAVES_HARNESS=http://127.0.0.1:18640 cargo test --test leaves -- --nocapture
AMBRA_LEAVES_NO_SWEEP_HARNESS=http://127.0.0.1:18641 cargo test --test leaves a_vesting_claim -- --nocapture
```

The `leaves` test drives the leaf service against arca's long-running operator harness
(`bark-cli/tests/arca_operator_for_browsers.rs` in the arca repo); without the variable it
passes without running. Its vesting case needs a harness started with
`ARCA_OPERATOR_NO_SWEEP=2592000` and is named by its own variable.

A bare `cargo test` runs the network tests too, and fails `stake_records`, `contracts` and `issuance` unless
`SEQUENTIAD_EXEC` points at a `sequentiad` (it starts one on a private
`elementsregtest` chain), so prefer the explicit forms.

From `app/`:

```sh
flutter test test/lsp_client_test.dart   # pure-Dart, mocked HTTP, runs anywhere
flutter test                             # host tests load the cdylib
```

The host tests resolve the core library from `$AMBRA_CORE_LIB`, defaulting to
`../ambra_core/target/debug/libambra_core.so` (`app/test/widget_test.dart`), so build the host
crate first or set that variable.

`flutter analyze` is the standing gate; commit bodies record it.

A node of your own (More > Change node) has no Lightning: `Backend.applyLnForOrigin` turns it off
there. A build for a local stack, an emulator against the regtest harness, names that stack's
hosted-node service at build time and keeps Lightning on for a custom origin:

```sh
flutter build apk --debug --target-platform android-x64 \
  --dart-define=AMBRA_STACK_LN_WS=ws://127.0.0.1:9/none \
  --dart-define=AMBRA_STACK_LN_HOST_PUBKEY=<33-byte hex> --dart-define=AMBRA_STACK_LN_TOKEN=<token>
```

The service is then the origin's `/lsp`, and the wallet's own nodes are reached through its
websocket router (`/lsp-ws-node/…`). A release build names none of these.

CI (`.github/workflows/tests.yml`) runs the core's offline tests, `flutter analyze` and the
host tests on every pull request and on `main`. The tests that need a `sequentiad`, the live
testnet, an operator harness or a device are not run there; run them yourself before a merge.

## Leaf commands a person starts go through one path

Every leaf command a screen starts on someone's tap goes through `LeafService.pay`
(`app/lib/src/data/leaf_service.dart`), never `LeafService.run`: the Leaves screen's actions,
the faucet's leaf request, the developer-mode leaf panel and the user-mode Swap tab's engine
(wired in `appTradeEngine`, `app/lib/src/screens/user_composer.dart`). On a refusal of kind
`planned` it gives up the planned coins the library names in the next round
(`plan_release`), syncs until that round is final, and asks again (`payThroughRelease`).
`care` plans a leaf of a round once its refresh could run within ten days (`careArgs`), so
without this path a payment out of such a planned coin is refused. Reads (`coins`, quotes shown before signing,
`refusals`) may use `run`. Keep that one path.

## Every secure store is `kSecureStorage`

Every secure store is `kSecureStorage` (`app/lib/src/data/secure_store.dart`), and nothing else in
the app, Dart or native, names the plugin, its channel or its options, not even in a per-call
override. On Android the plugin keeps both of its modes in one file and moves the other mode's entries
away whenever the encrypted mode is used, so a store in another mode loses what it saves (#295).
`app/test/secure_store_test.dart` fails on any of it.

`kSecureStorage` writes nothing in a session where no value proved its encrypted store open (a value
read back under a key with no entry in the plugin's plain store) unless nothing at all is kept, and
there the first write is the check value, never the phrase: `persistNewWallet` writes the phrase only
once the check value has reached the disk in the encrypted store, and reports a wallet saved only once
the phrase's write is durable (no backup left beside the plugin's file). Nor does it write from the
background job's engine (`SecureSession`, decided once at start by `WalletRepository.load`), and never
writes or deletes a value whose read was refused in the session (`SecureSession.unreadable`). A resume
takes `byPerson` and `onlyId`: an automatic one stays off in a degraded session, the person's own runs
wherever the store can be written and drives only the record opened.

Everything Ambra keeps in its secure store and in its preferences is declared once in
`app/lib/src/data/stored_registry.dart`: what it is, its states, how its owner is proved, whether it has
a file copy, whether coins depend on it. The start's check of whether the store opened, the stamping of
owners, the found-again lists and the lists set aside at "Set up again" all read it. One file touches
each plugin, `secure_store.dart` for the secure store and `prefs.dart` for the preferences, and each
takes a key only the registry can make (`SecureKey`, `PrefKey`): an exact key is a constant there, and a
family (`SecureKeys`, `PrefKeys`) gives a key through `of(suffix)`, so a key the registry does not name,
or a suffix on an exact key, does not compile. A store of records has a `RecordsKey`, the only kind with
a found-again list beside it (`foundAgainOf`). A key found in a store rather than named in code is read
or removed through `readBack`, which never writes. `app/test/stored_registry_guard_test.dart` checks
that no other file imports either plugin or names its class, and that every key of the registry is used
by code; `app/test/keys_written_test.dart` holds the set of keys the start and the services write. A
new key starts with its constant and entry in the registry. A new kind of record starts with its entry there, and its rows
in `app/test/owners_by_state_test.dart`. The record stores themselves refuse to change or remove another
wallet's record.

Every preference the secure layer keeps outside the store starts with a prefix in
`kSecureLayerPrefixes`, and `clearSecureLayerPrefs` clears them all when the wallet is set up again;
`app/test/secure_layer_prefs_guard_test.dart` reads every preference write of the layer's modules from
the source, resolves each key through the registry, and fails on a key outside them. Whose a kept trade record is, is written in the record
(`wfp`); no other state may decide it, every resume skips another wallet's records
(`onlyThisWallets`), every action on a stored record checks it first (`requireThisWallets`), and
`test/owners_by_state_test.dart` holds, for every record type in every state, the field that proves whose
it is, and a test writes its records as an open wallet's (`test/flutter_test_config.dart`
opens the test wallet before every test; a test that means "no wallet" says so). The way out counts
restarts by Android's boot count and the install time (`FailureLedger`, the `ambra/boot` channel in
`MainActivity.kt`). The proof and the verdict read the plugin's own file
(`StoreFile`): `app/test/store_file_test.dart` fails when a plugin upgrade changes the file name or the
key prefix, so recheck `StoreFile` against the new plugin source before upgrading it.

Every start state and what the app does in it is walked by `app/test/start_states_test.dart`. A change
to the start path, the upgrade or a store changes a cell there first. In particular:
- A store that reads a list and writes it back, and has no file copy, goes through
  `guardedSecureRead` / `guardedSecureWrite`, or `TradeListStore` with `marked: true`.
- A store whose records the app acts on without a tap goes through found-again at the upgrade, and its
  resume checks `SecureSession.degraded` first. A new trade list gets a line in `kTradeLists`
  (`trade_slots.dart`).
- A flow that moves coins writes its record first and reads it back (`PlacedOrders.putBeforeFunding`,
  the Move to Lightning in `shell.dart`).
- Nothing of the app's data is backed up or transferred to another phone
  (`android/app/src/main/res/xml/data_extraction_rules.xml`, `backup_rules.xml`); `no_backup_test.dart`
  fails otherwise.

## Three things that get forgotten

1. **Touching `ambra_core` means rebuilding the Android `.so`.**
   `app/android/app/src/main/jniLibs/` is gitignored and never committed, so a stale `.so`
   survives a `git pull` and the app silently runs old Rust. The tree carries three ABIs
   (`arm64-v8a`, `armeabi-v7a`, `x86_64`); the README documents only the `arm64-v8a` command.
   History records this going wrong ("x86_64 was stale"), which is why commit bodies state
   whether Rust was touched.
2. **Changing `ambra_core::api` means regenerating the bridge.** Run
   `flutter_rust_bridge_codegen generate` from `app/` (config: `app/flutter_rust_bridge.yaml`).
   The `flutter_rust_bridge` version is pinned to exactly 2.12.0 on both sides and the codegen
   binary must match. The codegen reads the crate's metadata from `app/`, so whatever makes
   the sibling checkouts resolvable must be visible from there too: a local
   `.cargo/config.toml` override of the `SWK`/`seqln` paths belongs at the repository root,
   not in `ambra_core/`. When the metadata cannot be read the codegen still succeeds but
   writes `stem: 'UNKNOWN'` into `app/lib/src/rust/frb_generated.dart`, host tests (which load
   the library from `$AMBRA_CORE_LIB`) still pass, and the app dies at start looking for
   `libUNKNOWN.so`. Check that line reads `stem: 'ambra_core'` before committing.
3. **Never claim a change works until it has been exercised on-device.** Analyzer-clean plus
   green Dart tests does not cover the FFI boundary or the native libs. Several commits exist
   solely to fix things that passed everything except a real device.

## Version

`app/pubspec.yaml` carries the version (`0.x` = pre-mainnet, minor tracks the milestone, bump
the build number every release, `1.0.0` at mainnet). Release commits are titled
`ambra 0.X.Y: <summary>` and touch `app/pubspec.yaml` alone.

`kAppVersion` in `app/lib/src/data/config.dart` is a *separate* constant, and it is what the UI
footer renders (`app/lib/src/screens/shell.dart`). Bump both in the same commit. It matches
pubspec now; it has drifted twice before (fixed in `1e839c9` and again at 0.16.4).

## Release signing

`app/android/app/build.gradle.kts` loads `key.properties` from the Android root project and
uses it for the `release` signing config. If that file is absent it falls back to the **debug**
signing config without failing the build, so an unsigned-for-distribution APK looks like a
successful release build. Release APKs signed with a machine-local debug key install as
"package appears to be invalid" (fixed in `a85a9e9`); switching an already-installed app from
debug to release signing requires one uninstall, after which updates apply cleanly.

`key.properties`, `**/*.keystore` and `**/*.jks` are gitignored. Keep it that way.

Release builds are shrunk by R8 (the Flutter Gradle plugin turns it on), debug builds are
not. Whatever Android code reaches by reflection needs a keep rule in
`app/android/app/proguard-rules.pro`: WorkManager's Room database and its workers are kept
there, and without them a release APK dies at start-up while every debug build runs. Start a
release build on a device before a release.

## Working in this repo

- **Repository is public.** Never commit seeds, private keys, keystores, credentials, RPC
  auth, `.env` files or tokens. Test fixtures use only the well-known all-zero BIP39 vector.
- **Commit author:**
  `GracedEternalKingCabbageMan <151803062+GracedEternalKingCabbageMan@users.noreply.github.com>`
- **Always open a pull request, then merge it yourself immediately.** The PR exists so the
  change and its reasoning are recorded, not because anyone is waiting to review it. There is
  no review process. If you are ever told to leave one specific PR open, that applies to that
  PR only and never becomes the default.
- **The Swap tab in user mode is a port.** `app/lib/src/data/user_trade.dart` is the web
  wallet's `user-trade.js` in Dart (its single-step book, ticket, word list and trade records),
  `user_trade_btc.dart` its `user-trade-btc.js` (BTC in one hash-lock), `btc_lightning.dart`
  its `btc-lightning.js` (the wallet's own hosted Bitcoin node), and `user_composer.dart` its
  screen. Change the two together with the web wallet's, keep every
  string it shows in `UserWords` and none in `kUserModeForbiddenWords` (its test checks both), and
  let a pair reach user mode only through the web wallet's `user-mode/pairs.json`.
- The remote default branch is `main` and all development lands there. `terminal-rebuild`
  is fully merged into `main` and is no longer a base for anything.

## README drift

The top-level `README.md` documents only the `arm64-v8a` cross-compile, while the tree
carries three ABIs (see above). Verify against the code before repeating anything from it.

<!-- BEGIN SHARED AGENT CONVENTIONS: identical in every Sequentia repo. Change it in all of them together. -->
## Working with git and GitHub here

These rules are the same in every Sequentia repository. They are repeated in each
one because this file is the only thing an agent is guaranteed to read, whatever
machine it is working from.

**Nothing pushed to GitHub credits Claude, Anthropic, or any AI tool.** No
`Co-Authored-By: Claude` trailer, no `Claude-Session:` trailer or `claude.ai`
link, no "Generated with Claude Code" in a commit message or a pull request body,
no `claude/*` branch names or session ids, and no mention in source, comments,
docs or issue text. Agent tooling offers several of these by default; compose the
message without them rather than stripping them afterwards.

**Author every commit as the person the session is working for.** Several people
commit in these repositories and an agent always runs on behalf of one of them,
so derive the author from the authenticated GitHub account rather than from a
list of names that goes stale the moment somebody new arrives:

    git -c user.name="$(gh api user --jq '.name // .login')" \
        -c user.email="$(gh api user --jq '"\(.id)+\(.login)@users.noreply.github.com"')" \
        commit ...

That address is the GitHub `noreply` form, which is what links a commit to its
account and keeps private addresses out of a public history. When `gh` is not
authenticated as the person the work belongs to, ask them instead of guessing.

**Never infer the author from `git log`.** The clones carry no `user.name` or
`user.email`, so `git commit` stops with "Author identity unknown" and the
nearest answer to hand is the author of the last commit — which is whoever
pushed last and says nothing about who is working now. Attributing a commit to
someone who did not write it puts their name on code they never reviewed, and
taking it back costs a history rewrite and a force-push over commits other
machines have already pulled.

**Every change lands through a pull request that you merge yourself, at once.**
There is no reviewer on this project; the pull request exists so the reasoning is
recorded beside the diff. Branch, push, open it, merge it, delete the branch, all
in one sitting. Pushing straight to the default branch is the rule most often
broken here, and it is the one that costs the record. A pull request stays open
only when the repository owner asks for that specific one, and that never carries
over to the next.

**Name branches `area/short-description`**: `fix/`, `doc/`, `feature/`, `test/`,
`build/`, or the component being changed. Never a tool name, a session id, or
`worktree-*`.

**Write the subject as `area: what changed`**, one line, 72 characters at the
outside and 50 where you can manage it. Put the reasoning in the body, and
explain why rather than what.

**These repositories are public and world-readable.** Never commit private keys,
seeds, `wallet.dat`, RPC credentials, `.env` files or API tokens. Read the diff
before every commit. Secrets belong on the server and in offline backups.

**A file belongs to the repository whose code it describes.** Decide which repo
owns it before writing it; if it landed in the wrong one, move it rather than
deleting it.

**Documentation is part of the change, not a follow-up.** A change that makes a
README, a doc page, a runbook or a code comment wrong is not finished until that
text is right again, in the same pull request as the code. Before you open the
pull request, search the repository for whatever you renamed, moved or removed —
the old binary name, the old path, the old flag, the old command — and fix every
hit. If the change falsifies another repository's documentation, that repository
gets its own pull request in the same sitting. A stale instruction costs a new
user more than a missing one: they trust it, run it, it fails, and the failure
reads as broken software rather than as an out-of-date sentence.

**Write documentation to be timeless.** Assume the reader is new, arrived today,
and wants to know what the software is and how to use it right now. They do not
care what changed, what it used to be called, or which version added what. So
write in the present tense about current behaviour, and leave the history out:
no changelogs, no "new in", no "recently", no "coming soon", no status or
progress sections, no roadmaps, no dated notes. Quote a version number only where
the reader cannot act without it, and prefer pointing at the file that carries it
over copying the digits. Timeless does not mean thin — what the product is, who
it is for, and how to install, configure and use it all still belong there, in
full. Documentation written this way survives a release without an edit, which is
what keeps it true; the history already has homes in the git log, the tags and
the release notes.

**Push the same day you commit.** The testnet server pulls only from GitHub, so a
branch left on one laptop is invisible to every other machine and to the box.
<!-- END SHARED AGENT CONVENTIONS -->
