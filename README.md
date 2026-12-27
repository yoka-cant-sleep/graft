<div align="center">

<img src="assets/banner.svg" alt="graft — Zero-bloat Linux-native Mod Manager" width="100%"/>

<br/><br/>

[![CI & AppImage](https://github.com/yoka-cant-sleep/graft/actions/workflows/ci.yml/badge.svg)](https://github.com/yoka-cant-sleep/graft/actions/workflows/ci.yml)
[![Language: Zig](https://img.shields.io/badge/Zig-0.17+-f7a41d?logo=zig&logoColor=white)](https://ziglang.org/)
[![Platform: Linux](https://img.shields.io/badge/Linux-x86__64-0f172a?logo=linux&logoColor=white)](#installation)
[![Packaging: Nix & AppImage](https://img.shields.io/badge/Package-Nix%20%7C%20AppImage-38bdf8)](#installation)
[![Dependencies: Zero](https://img.shields.io/badge/Runtime%20Deps-Zero-22c55e)](#why-graft)
[![License: MIT](https://img.shields.io/badge/License-MIT-a855f7.svg)](LICENSE)

**A sub-5 MB, instant-startup, non-destructive Mod Manager built natively for Linux, Steam, and Proton.**

[Features](#why-graft) •
[Screenshots](#screenshots) •
[Supported Engines](#engine-auto-detection) •
[Installation](#installation) •
[Quick Start](#quick-start) •
[Remote APIs](#nexus-mods--thunderstore) •
[Contributing](CONTRIBUTING.md)

</div>

---

## Why `graft`?

Most mod managers force Linux gamers through Wine/Proton wrappers, Electron bloat, or fragile manual file copies that permanently overwrite vanilla files. **`graft`** is written in **100% pure Zig** with **zero runtime dependencies**:

| Feature | `graft` | Traditional Mod Managers on Linux |
|---|---|---|
| **Binary & RAM Footprint** | Single static binary / **~3.9 MB AppImage**, instant startup | Heavy Electron / .NET / Wine prefix overhead |
| **Non-Destructive Staging** | Symlink / hardlink / copy layers + automatic vanilla backups | Often mutates game files or requires fragile VFS shims |
| **Engine Auto-Detection** | Scans game dirs (UE4/5, Unity, GTA V DLL injection, Creation, REDengine 4) | Manual per-game setup |
| **Modding Platforms** | Built-in **Thunderstore** & **Nexus Mods** HTTPS client | Separate browser plugins / heavy extensions |
| **Interface** | Fast Vim-keybound **TUI** + scriptable **`--json` CLI** | GUI-only |
| **Distro Support** | Runs on **any Linux distro** via AppImage or Nix Flake | Distro-specific packaging headaches |

---

## Screenshots

> Add your screenshots to [`assets/screenshots/`](assets/screenshots/) (for example `tui-main.png` and `engine-detect.png`) and uncomment the lines below!

<!--
<p align="center">
  <img src="assets/screenshots/tui-main.png" alt="graft TUI showing mods and live conflict resolution" width="90%"/>
</p>
<p align="center">
  <img src="assets/screenshots/engine-detect.png" alt="graft game engine detection and GTA V / Unreal 4 strategies" width="90%"/>
</p>
-->

```text
 graft | Skyrim SE [creation/creation-data] | Profile: Overhaul | PENDING CHANGES
 Mods (3/4 enabled)                       │  1:Files  [2:Conflicts(1)]  3:Diff(3)
 [x] 01 SkyUI 5.2                         │ ! textures/clutter/barrel01.dds
 [x] 02 SMIM Meshes (!1)                  │   winner: noble-textures (overrides 1 mod(s))
 [x] 03 Noble Textures (!1)               │
 [ ] 04 Vanilla Tweaks                    │
──────────────────────────────────────────┴─────────────────────────────────────────
 Ready. j/k move | J/K reorder | Space toggle | d deploy | u purge | ? help | q quit
```

---

## Engine Auto-Detection

Run `graft game detect <dir>` or `graft game add` and `graft` inspects the game directory, identifies the engine, and **prompts you to pick how you want to mod it**:

| Engine | Auto-Detected Signatures | Modding Strategies Offered | Proton / Wine Hint |
|---|---|---|---|
| **Unreal Engine 4 / 5** | `<Game>/Content/Paks/*.pak` / `.utoc` IoStore | **Pak Modding** (`Content/Paks/~mods`, `.pak`/`.ucas`/`.utoc` only) or **UE4SS** (`Binaries/Win64/Mods`) | `WINEDLLOVERRIDES="dwmapi=n,b"` (UE4SS) |
| **RAGE (GTA V)** | `GTA5.exe`, `GTA5_Enhanced.exe`, `x64a.rpf` | **ASI / DLL Injection** (`dinput8.dll` + ScriptHookV at root) or **OpenIV `mods/`** (`.rpf` overrides) | `WINEDLLOVERRIDES="dinput8=n,b" %command%` |
| **Unity (Mono & IL2CPP)** | `UnityPlayer.dll/.so`, `*_Data/Managed`, `il2cpp_data` | **BepInEx** (`BepInEx/plugins`) or **MelonLoader** (`Mods/`) | `WINEDLLOVERRIDES="winhttp=n,b"` |
| **Creation Engine** | `SkyrimSE.exe`, `Fallout4.exe`, `Data/*.esm` | **Data/** (ESP/ESM/BSA/Loose) or **Game Root** (SKSE/F4SE) | — |
| **REDengine 4** | `Cyberpunk2077.exe`, `archive/pc/content` | **Archive + RED4ext / CET** or **Pure `.archive`** (`archive/pc/mod`) | `WINEDLLOVERRIDES="winmm,version=n,b"` |
| **Source / Godot / Generic** | `hl2_linux`, `*.pck`, or custom folder | `custom/`, `mods/`, or custom `--mod-subdir` | — |

Missing an engine? Open an **[Engine / Game Request](https://github.com/yoka-cant-sleep/graft/issues/new?template=engine-request.yml)**!

---

## Installation

### Portable AppImage (Any Linux Distro — FUSE 2 / FUSE 3 / Extract-and-Run)
Download `graft-x86_64.AppImage` from [**Releases**](https://github.com/yoka-cant-sleep/graft/releases) (or build it locally), then:
```bash
chmod +x graft-x86_64.AppImage
./graft-x86_64.AppImage
```

### Nix / NixOS (Flake)
```bash
# Run directly without installing
nix run github:yoka-cant-sleep/graft

# Build native package, static musl binary, or AppImage
nix build github:yoka-cant-sleep/graft
nix build github:yoka-cant-sleep/graft#static
nix build github:yoka-cant-sleep/graft#appimage
```

### Build from Source (Zig `0.17+`)
```bash
git clone https://github.com/yoka-cant-sleep/graft.git
cd graft
zig build -Doptimize=ReleaseSafe
zig build test
./scripts/build-appimage.sh   # Optional: build local AppImage
```

---

## Quick Start

```bash
# 1. Auto-discover Steam games & Proton prefixes (pass --import to register all)
graft game scan

# 2. Or register any game (auto-detects engine & asks which modding method you want)
graft game add "GTA V" --dir /path/to/GrandTheftAutoV

# 3. Install local .zip / .tar.gz / .tar mods (Zip-Slip protected + smart folder unwrapping)
graft mod install ./cool-mod.zip --game gta-v --enable

# 4. Inspect conflicts, preview changes, and deploy non-destructively
graft conflicts --game gta-v
graft deploy --game gta-v --dry-run
graft deploy --game gta-v

# 5. Launch the interactive TUI anytime
graft

# 6. Restore a 100% clean vanilla game directory anytime
graft purge --game gta-v
```

---

## Nexus Mods & Thunderstore

### Thunderstore (No API Key Required)
```bash
graft remote search bepinex --provider thunderstore --community lethal-company
graft remote install BepInEx-BepInExPack --game lethal-company --provider thunderstore --community lethal-company --enable
```

### Nexus Mods (Runtime API Key Only — Never Stored in Code)
Provide your personal Nexus API key via environment variable or `~/.config/graft/nexus.key` (never commit keys to git). `graft` sends it exclusively via Zig's `privileged_headers`, which automatically strips the key on any cross-domain redirect.
```bash
export NEXUS_API_KEY="your-personal-key"
graft remote info 12604 --provider nexus --domain skyrimspecialedition
graft remote install 12604 --game skyrim-se --provider nexus --domain skyrimspecialedition --enable
```

---

<details>
<summary><b>TUI Keybindings & Full CLI Reference</b></summary>

### TUI Controls
| Key | Action |
|---|---|
| `j` / `k` or `Up` / `Down` | Navigate mods |
| `J` / `K` | Reorder load priority (lower in list = higher priority, wins conflicts) |
| `Space` | Enable / disable selected mod |
| `1` / `2` / `3` or `Tab` | Switch inspector tab (`Files` / `Conflicts` / `Pending Diff`) |
| `d` | Deploy active profile (with confirmation) |
| `u` | Purge game back to vanilla (with confirmation) |
| `g` / `p` | Cycle active game / profile |
| `/` | Live filter mods |
| `?` / `q` | Toggle help / quit |

### CLI Commands (all support `--json`)
- `graft` / `graft tui [--game <slug>]`
- `graft game scan [--import]` | `detect <dir>` | `add <name> --dir <path> [--strategy <id>]` | `list` | `remove <slug>`
- `graft mod install <archive> --game <s> [--enable]` | `list` | `enable` | `disable` | `move <id> --to <pos>` | `remove`
- `graft remote search|info|install --provider thunderstore|nexus ...`
- `graft profile list|create|switch|delete [name] --game <s>`
- `graft conflicts --game <s>` | `deploy --game <s> [--dry-run]` | `purge --game <s>` | `status --game <s>`

</details>

---

## Companion Project

Check out **[`rig`](https://github.com/yoka-cant-sleep/rig)** — a zero-bloat, pure-Zig Unified Linux Peripheral Hub with live netlink hotplug and user-extensible JSON hardware drivers!

## License

MIT — see [LICENSE](LICENSE).
