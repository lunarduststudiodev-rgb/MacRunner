<p align="center"><img src="docs/branding/macrunner-icon.png" width="128" alt="MacRunner icon"></p>
<h1 align="center">MacRunner</h1>
<p align="center"><strong>Mac apps on your iPad</strong><br>Runs macOS apps directly on iPadOS and iOS. No virtual machine, no streaming.</p>
<p align="center"><a href="https://github.com/lunarduststudiodev-rgb/MacRunner/actions/workflows/build-macrunner.yml"><img src="https://github.com/lunarduststudiodev-rgb/MacRunner/actions/workflows/build-macrunner.yml/badge.svg?branch=main" alt="Build status"></a> <img src="docs/branding/platform-badge.svg" alt="iPadOS and iOS 17 or later"> <img src="docs/branding/apps-badge.svg" alt="Runs Apple Silicon Mac apps"> <img src="docs/branding/status-badge.svg" alt="Status: early experimental build"> <a href="LICENSE"><img src="docs/branding/license-badge.svg" alt="License: GPL-3.0-or-later"></a></p>

MacRunner opens Mac applications on an iPad without starting macOS. It loads the app's own Apple Silicon code into its process and supplies the parts of macOS the app expects, such as windows, menus, files, input and Metal graphics, on top of iPadOS.

Add an app from the built-in store or import a `.dmg`, `.pkg`, `.app` or archive, choose its launch settings, and tap **Launch**.

> **⚠️ Early experimental build:** everything in MacRunner is still experimental, including the apps listed as running. Expect bugs, crashes and missing features, and keep backups of important files. Compatibility varies by app, device and iPadOS version. See [Compatibility](#compatibility).

[Download the IPA](https://github.com/lunarduststudiodev-rgb/MacRunner/releases/latest/download/MacRunner.ipa) · [Getting started](#getting-started) · [Features](#features) · [Screenshots](#screenshots) · [Compatibility](#compatibility) · [How it works](#how-it-works) · [FAQ](#faq)

> **Official downloads only:** get MacRunner from [this repository's Releases page](https://github.com/lunarduststudiodev-rgb/MacRunner/releases).

## See it running

### Blender on iPad

![Blender 5.3.1 showing a lit room in EEVEE Material Preview on an iPad](docs/media/blender-eevee.jpg)

The official Apple Silicon build of Blender 5.3.1, with EEVEE lighting and materials in the viewport.

### Hades II on iPad

![Hades II gameplay on an iPad, with the frame counter showing 54 FPS](docs/media/hades2-gameplay.jpg)

The Mac version of Hades II in game, with MacRunner's frame counter showing 54 FPS.

## Features

- **Runs Mac apps directly**: Apple Silicon code runs on the device's own processor, with no macOS installation or disk image.
- **Mac Apps Store**: a small catalogue of apps, downloaded from each developer's official release.
- **Many import formats**: `.dmg`, `.pkg`, `.app`, `.tar`, `.tar.gz`, `.tar.bz2` and single ARM64 command-line programs.
- **Metal graphics**: adapts Mac shaders, pixel formats and storage modes to iPadOS.
- **Launch profile for each app**: memory, CPU cores, Retina 2× rendering, launch arguments and environment variables.
- **Separate home folders**: keep each app's data and preferences apart.
- **iPad folders in Mac apps**: link folders from On My iPad, iCloud Drive or a USB drive so apps can open and save there.
- **Apple Pencil**: works as a pressure-sensitive pen in Mac apps. See [Apple Pencil](#apple-pencil).
- **Touch, trackpad, mouse and keyboard**: on-screen controls plus hardware input and game controllers.
- **Install to an external drive**: keep large apps off internal storage.
- **Built-in JIT setup**: pairing and activation on the iPad itself with StikJIT, or through StikDebug.
- **Live status**: optional overlay with frame rate, memory use and temperature.
- **Diagnostics**: share or copy the runtime log from Settings.

### Apple Pencil

MacRunner presents Apple Pencil to Mac apps as a graphics tablet pen, so apps with tablet support can use it for drawing, sculpting and painting.

| Pencil input | What the Mac app receives |
| --- | --- |
| Pressure and tilt | Pen pressure and tilt |
| Hover | Pointer movement before the tip touches the screen |
| Barrel roll | Pen rotation |
| Double-tap or squeeze | Switches between pen and eraser, or right-clicks, depending on your Apple Pencil settings |

Hover, double-tap, squeeze and barrel roll need an iPad and Apple Pencil that support them. The Mac app decides which of these inputs it uses.

## Getting started

### Requirements

- An iPad or iPhone with iPadOS or iOS 17 or later. MacRunner is compiled for M1-class chips, so older devices may not run it.
- A sideloading tool such as [SideStore](https://sidestore.io).
- JIT, which MacRunner helps you turn on. The built-in method uses the LocalDevVPN app; pairing without a computer needs iPadOS or iOS 27 or later.
- Enough free storage and memory for the apps you want to run. 8 GB of RAM or more is recommended for large apps.

### Installation

1. Add this source in SideStore, or download [MacRunner.ipa](https://github.com/lunarduststudiodev-rgb/MacRunner/releases/latest/download/MacRunner.ipa) and sideload it:

   ```text
   https://github.com/lunarduststudiodev-rgb/MacRunner/releases/download/latest/source.json
   ```

2. Open MacRunner, go to **JIT › JIT Setup & Pairing**, and follow the steps until it says **JIT Enabled & Ready**.
3. For large apps, open **RAM › Manage Memory Entitlement** to raise the app memory limit.
4. Get an app from **Store**, or tap **+** to import one.
5. Select it in **Apps** and tap **Launch**.

To update, refresh the source in SideStore and install the new version over the old one.

## Screenshots

<table>
  <tr>
    <td width="50%"><img src="docs/media/library.jpg" alt="App library with Blender's launch profile"><br><strong>Library and launch profile</strong></td>
    <td width="50%"><img src="docs/media/store.jpg" alt="Mac Apps Store with Blender, GIMP, Audacity, IINA, KeePassXC and Obsidian"><br><strong>Mac Apps Store</strong></td>
  </tr>
  <tr>
    <td><img src="docs/media/blender-layout.jpg" alt="Blender's default scene in the Layout workspace"><br><strong>Blender: Layout workspace</strong></td>
    <td><img src="docs/media/hades2-title.jpg" alt="Hades II title screen at 60 FPS"><br><strong>Hades II: title screen</strong></td>
  </tr>
  <tr>
    <td><img src="docs/media/jit.jpg" alt="JIT page showing JIT enabled and ready"><br><strong>JIT setup</strong></td>
    <td><img src="docs/media/memory.jpg" alt="Memory page showing an unlocked limit of 8,186 MB"><br><strong>Memory limit</strong></td>
  </tr>
  <tr>
    <td><img src="docs/media/settings.jpg" alt="Settings with iPad folders, appearance, display and diagnostics"><br><strong>Settings and iPad folders</strong></td>
    <td><img src="docs/media/archives.jpg" alt="Archives page for importing tar files"><br><strong>Archive import</strong></td>
  </tr>
</table>

Screenshots were taken with MacRunner 0.0.122 on an M1 iPad Pro with 8 GB of RAM.

## Compatibility

MacRunner is an early experimental build. "Runs" means the app opens and has been used, not that every feature works. These results come from one M1 iPad Pro running iPadOS 27. They are observations, not guarantees for other devices or app versions.

| App | Result |
| --- | --- |
| Blender 5.3.1 | Runs, including the EEVEE viewport |
| Hades II | Runs; 60 FPS on the title screen and 54 FPS in the scene shown above |
| GridCraft by ArtCraft | Runs |
| WordCraft by ArtCraft | Runs |
| PDFCraft by ArtCraft | Runs |
| DBX database manager | Runs |

Being listed in the store does not mean an app has been fully tested.

**Known limits**

- **Intel (x86_64) apps** are interpreted rather than run natively, so expect them to be much slower and less complete.
- **Apps that depend on several processes**, such as Chromium-based browsers, are harder to support because iPadOS does not let an app start others.
- **Memory** is limited by iPadOS, so an app that fits on a Mac may be closed on an iPad.
- **Missing macOS features** are filled in as apps need them. An app can open and still have parts that do not work.

If an app fails, [open an issue](https://github.com/lunarduststudiodev-rgb/MacRunner/issues) with its name and version, your device, and the log from **Settings › Diagnostics › Share Log**. Check the log for personal details, such as file names, before posting it.

## How it works

MacRunner is a compatibility layer, not a virtual machine. Its loader maps the Mac app into memory and connects it to iPadOS frameworks. Where iPadOS has no equivalent, MacRunner's own replacements for AppKit and other macOS parts answer instead. JIT is what allows iPadOS to run the loaded code.

```text
Mac app (.app)
        ↓
Loader: maps and links the app's code
        ↓
macOS replacements: windows, menus, files, input, Metal
        ↓
iPadOS frameworks and Apple GPU
```

## Project structure

- `ios/MacRunner`: the iPad app, including library, store, JIT setup and settings.
- `ios/HengeJITHelper`: the helper extension that turns on JIT.
- `tl/loader`: the Mac app loader and the Intel interpreter.
- `tl/shim`: replacements for AppKit and other macOS parts.
- `tl/dmg`: disk image reading.
- `store.json`: the store catalogue.

## FAQ

### Do I need a Mac?

No. MacRunner does not need a Mac, a macOS installation or a disk image of macOS.

### Does it include any Mac apps?

No commercial apps are included. The store links to developers' own free downloads. For anything else, use a copy you are entitled to.

### Why does it need JIT?

iPadOS normally blocks an app from running code that was not part of it when it was installed. JIT lifts that restriction for MacRunner. It may need turning on again after the app closes; **Enable JIT automatically at launch** can do that for you.

### An app closes or shows a blank screen

Check that JIT is on, close other apps to free memory, and try again. If it still fails, share the log as described in [Compatibility](#compatibility).

### Can Mac apps open my iPad files?

Yes. Use **Settings › Link iPad Folder**, or put files in **On My iPad › MacRunner › Files**.

## Building from source

GitHub Actions builds the IPA on every push to `main`. To build it yourself you need a Mac with Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and a copy of Husk with its `rppairing` library built:

```sh
HUSK=/path/to/Husk ./ios/scripts/fetch_deps.sh
./ios/scripts/package_ipa.sh
```

## License and attribution

MacRunner is licensed under [GPL-3.0-or-later](LICENSE). It is derived from:

- [iDream](https://github.com/JacobSalih/iDream) by Jacob Salih
- [Henge](https://github.com/Leviidev/Henge) and [Husk](https://github.com/Leviidev/Husk) by Leviidev

MacRunner is an independent project and is not affiliated with Apple, the Blender Foundation, Supergiant Games or any other developer whose app appears here. App names, artwork and trademarks belong to their owners.
