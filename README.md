# MacRunner

Run ARM64 macOS `.app` bundles and command-line binaries natively on iOS and iPadOS — without booting a full macOS virtual machine.

## Features
- **Direct macOS ARM64 execution** via the `tl/` Mach-O loader, dyld/ObjC/AppKit translation layer, and DMG/APFS/HFS+ reader.
- **Broad archive & bundle support**: import `.dmg`, `.app`, `.zip`, `.tar`, `.tar.gz`/`.tgz`, `.tar.bz2`/`.tbz2`, or raw ARM64 binaries.
- **Per-app Launch Profiles**: configure RAM budget, CPU/GPU mode, display resolution, Retina `2×` scaling, isolated `HOME`, Xbox gamepad spoofing, custom CLI arguments, and custom environment variables per app.
- **GUI & File Picker support**: interactive Trackpad/Touch HUD, hardware mouse/keyboard support, Retina scaling, and `NSOpenPanel`/`NSSavePanel` bridged to the iOS Files picker (`UIDocumentPickerViewController`).
- **Built-in JIT & More RAM**: includes the on-device StikJIT helper extension and StosSign memory-quota unlock.

## Building
Builds automatically via GitHub Actions (`.github/workflows/build-macrunner.yml`) and produces a sideloadable `MacRunner.ipa` artifact.

To build locally on macOS with Xcode and `xcodegen`:
```sh
HUSK=/path/to/Husk ./ios/scripts/fetch_deps.sh
./ios/scripts/package_ipa.sh
```

## License & Attribution
Licensed under **GPL-3.0-or-later** (see [LICENSE](LICENSE)).

Derived from:
- **[iDream](https://github.com/JacobSalih/iDream)** by Jacob Salih
- **[Henge](https://github.com/Leviidev/Henge)** and **[Husk](https://github.com/Leviidev/Husk)** by Leviidev
