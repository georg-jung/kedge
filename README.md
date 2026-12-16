# Kedge

**Your passwords, at home on the Mac.**
Native to macOS, built for KeePass databases (KDBX).

- **Mac-native.** Swift, SwiftUI and AppKit. Apple silicon only, App Sandbox from day one, and no background polling.
- **KeePass-compatible.** Reads KDBX 3.1 and 4.x and writes exactly what KeePass 2.62 writes (KDBX 4.x), using the upstream **KeePassLib**, the same code Windows KeePass uses. It is compiled with .NET Native AOT into a small dylib. Round-trips must not lose data, and concurrent edits are merged with KeePassLib's own *Synchronize*.
- **Planned:** macOS AutoFill (credential provider), Touch ID and quick unlock, and direct OneDrive sync over Microsoft Graph.

## Documentation

| Document | What's in it |
|---|---|
| [docs/architecture.md](docs/architecture.md) | Process model, the .NET/Swift boundary, the C ABI, key handling, sync and merge, energy |
| [docs/milestones.md](docs/milestones.md) | Vertical-slice plan |
| [docs/upstream.md](docs/upstream.md) | How KeePassLib source drops and our patch commits are maintained |

## Repository layout

```
engine/                 .NET side (C#)
  upstream/KeePassLib/  KeePassLib source: pristine drop + small Kedge patch commits
  src/KeePassLib/       SDK-style project that compiles upstream/ for net10.0 (AOT/trim-safe)
  src/Kedge.Engine/     engine facade + C ABI exports (Native AOT -> libKedgeEngine.dylib)
  include/              kedge_engine.h, the C ABI contract shared with Swift
  native/argon2/        libargon2 (reference C), linked into the Native AOT builds
  tests/                TUnit tests (JIT and Native AOT): KeePassLib as the oracle, KeePassXC interop
apple/                  Swift side
  KedgeKit/             Swift package: C module for the engine + KedgeCore (Swift API, models)
  Kedge/                macOS app (SwiftUI, AppKit where needed)
  KedgeTests/           app tests: save/merge/lock state machine, browser and editor logic
  KedgeUITests/         end-to-end UI tests (XCUITest)
  KedgeAutoFill/        Password AutoFill extension (M2 spike)
  Shared/               code in both the app and the extension (AutoFill cache, entry list)
  Config/               xcconfigs, entitlements, Info.plists
  project.yml           XcodeGen spec; the .xcodeproj is generated, not committed
scripts/                build and maintenance scripts
```

## Building

Requirements: macOS 15+ on Apple silicon, Xcode 26+, the .NET 10 SDK, and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
make engine      # Native AOT build of libKedgeEngine.dylib into build/engine/
make xcode       # generate apple/Kedge.xcodeproj
open apple/Kedge.xcodeproj
```

A build with entitlements needs a development team, so running the app from Xcode does too: the app and the AutoFill extension both have the credential provider entitlement, which Xcode signs only with a development certificate. Put `DEVELOPMENT_TEAM = <your team ID>` into `apple/Config/Local.xcconfig`, which is not committed. Without a team, `make app` builds an ad-hoc signed app into `apple/build/Build/Products/Debug/` that runs without the sandbox, the app group and AutoFill. `make app-test`, `make ui-test` and CI need no team either.

To try AutoFill, copy a team-signed build to `/Applications`, open it once, and turn Kedge on in System Settings › General › AutoFill & Passwords.

The engine tests (TUnit) run on any OS with the .NET 10 SDK, either JIT or as a Native AOT binary:

```bash
dotnet run --project engine/tests/Kedge.Engine.Tests -c Release
```

The Swift wrapper is tested against the AOT library on macOS and Linux:

```bash
make kit-test
```

On a Mac, `make app-test` runs the app's unit tests and `make ui-test` the end-to-end UI tests, which take over mouse and keyboard. `make coverage` prints line coverage of the engine and KedgeKit. [AGENTS.md](AGENTS.md) lists every test layer and where new tests go.

## License

Kedge is free software under the **GNU General Public License, version 2 or later** (see [LICENSE](LICENSE)), the same terms as KeePassLib (© Dominik Reichl), which it embeds.

### Name and logo

The name "Kedge" and the Kedge logo and app icon identify this project. The GPL covers the code and grants no rights to them as marks. You may use them to refer to Kedge and to distribute unmodified builds. If you distribute a modified version, give it a different name and a different icon, so that nobody mistakes it for Kedge.
