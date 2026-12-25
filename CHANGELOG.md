# What's new in MacRunner

<!--
Add a section at the top for each change people will notice, before pushing to main.
The build puts every section that is new since the last release on the release page and in
SideStore. If there is none, it lists the commit titles instead.
-->

## 25 December 2026: StikDebug, TrollStore and LiveContainer

- **Use StikDebug** and **Use TrollStore** now turn JIT on. Before, they only saved the choice and closed the menu ([#3](https://github.com/lunarduststudiodev-rgb/MacRunner/issues/3)).
- Starting an app without JIT now turns JIT on first. If that fails, the setup page opens and shows why.
- In LiveContainer, MacRunner now waits for StikDebug to really connect, and tries again if JIT failed at launch.
- If StikDebug cannot be opened, you see an error straight away.

These JIT changes have not been tested with every setup yet. Please report problems in [Issues](https://github.com/lunarduststudiodev-rgb/MacRunner/issues).

## 24 December 2026: Networking and browsers

- Apps that use the system's `libcurl` now get the real one where iPadOS has it, instead of an offline stand-in.
- Chrome, Brave and Edge now keep the large memory reservation that Chromium browsers need.

## 24 December 2026: Blender EEVEE

- Fixed a crash in Blender when opening Material Preview or Rendered view with EEVEE.
- Shaders that fail to compile are tried again with a newer Metal version, and the log keeps the original error.
