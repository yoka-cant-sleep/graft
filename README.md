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

<p align="center">
  <img src="assets/screenshots/2026-12-27_14-42-40.png" alt="graft clickable Game Library icon grid" width="90%"/>
  <br/>
  <em>Clickable Game Library — auto-discovered Steam games with engine emblems &amp; mouse support</em>
</p>

<p align="center">
  <img src="assets/screenshots/2026-12-27_15-02-45.png" alt="graft mod manager view with Unreal 4 Paks setup and live conflict inspector" width="90%"/>
  <br/>
  <em>Game Mod View — live conflict inspector, load-order controls, and one-click engine setup (<code>[B: Verify Paks Dir]</code>)</em>
</p>

<p align="center">
  <img src="assets/screenshots/2026-12-27_15-02-14.png" alt="graft fast CLI archive extraction with engine-aware hints" width="82%"/>
  <br/>
  <em>Fast pure-Zig CLI — extracting a 6,490-file mod archive with engine-aware strategy hints</em>
</p>

---

## Engine Auto-Detection & One-Click Bootstrap

Run `graft game detect <dir>`, `graft game setup <slug>`, or click the **`[B: Setup]`** button inside the TUI—`graft` identifies the engine, asks how you want to mod it, and automatically installs the loader or creates the exact directory hierarchy:

| Engine | Auto-Detected Signatures | Modding Strategies & One-Click Setup (`graft game setup`) | Proton / Wine Hint |
|---|---|---|---|
| **Unreal Engine 4 / 5** | `<Game>/Content/Paks`, `Engine/Binaries` + `<Game>/Content`, `*.uproject` | **Paks** (creates `Content/Paks/~mods`), **Native Mods/** (`<Game>/Mods`), or **UE4SS** (auto-installs UE4SS `v4.0.0`) | `WINEDLLOVERRIDES="dwmapi=n,b"` (UE4SS) |
| **Unity (Mono & IL2CPP)** | `UnityPlayer.dll/.so`, `*_Data/Managed`, `il2cpp_data` | **BepInEx** (auto-installs BepInEx `v5.4.23.6` Win64/Linux) or **MelonLoader** (auto-installs MelonLoader `v0.7.5`) | `WINEDLLOVERRIDES="winhttp=n,b"` / `version=n,b` |
| **RAGE (GTA V)** | `GTA5.exe`, `GTA5_Enhanced.exe`, `x64a.rpf` | **ASI / DLL Injection** (`dinput8.dll` + ScriptHookV detection) + creates `mods/`, `scripts/`, `plugins/` | `WINEDLLOVERRIDES="dinput8=n,b" %command%` |
| **Creation Engine** | `SkyrimSE.exe`, `Fallout4.exe`, `Starfield.exe`, `Data/*.esm` | **Data/** + auto-creates `Data/SKSE/Plugins`, `F4SE/Plugins`, or `SFSE/Plugins` | — |
| **REDengine 4** | `Cyberpunk2077.exe`, `archive/pc/content` | **RED4ext** (auto-installs RED4ext `v1.32.3` + `archive/pc/mod`, `r6/scripts`) or **Archive-only** | `WINEDLLOVERRIDES="winmm,version=n,b"` |
| **RE Engine (Capcom)** | `re_chunk_000.pak` (RE2/3/4, MH Rise/Wilds, DMC5, DD2) | Auto-creates `reframework/autorun`, `reframework/plugins`, and `natives/` | `WINEDLLOVERRIDES="dinput8=n,b"` |
| **FromSoftware Engine** | `eldenring.exe`, `sekiro.exe`, `DarkSoulsIII.exe`, `armoredcore6.exe`, `Data0.bdt` | **ModEngine2** (`ModEngine2/mod/` offline-safe) or **DLL Mod Loader** (`mods/`) | `WINEDLLOVERRIDES="dinput8=n,b"` |
| **Divinity Engine (Larian)** | `bin/bg3.exe`, `Data/Gustav.pak`, `EoCApp.exe` (BG3 / DOS2) | Auto-creates `Mods/`, `bin/NativeMods/`, `Data/Public/`, `Data/Generated/` | `WINEDLLOVERRIDES="DWrite=n,b"` |
| **Frostbite / CryEngine** | `Data/Win32` / `Patch/Win32`, `Engine/Engine.pak` (Battlefront, KCD) | Auto-creates `Mods/` and `ModData/` | — |
| **Source 1 & Source 2** | `hl2_linux`, `tf/`, `garrysmod/`, `game/*/gameinfo.gi` (HL: Alyx, CS2, Dota 2) | Auto-creates `tf/custom`, `garrysmod/addons`, or `game/<mod>/addons/` | — |
| **MonoGame / Minecraft / RPG Maker / GameMaker / id Tech / Godot** | `Stardew Valley.dll`, `launcher_profiles.json`, `rmmz_core.js`, `data.win`, `DOOMEternalx64vk.exe`, `*.pck` | Auto-creates `Mods/`, `mods/` + `resourcepacks/` + `shaderpacks/`, `js/plugins/` | — |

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
# 1. Auto-discover Steam games, detect engines, and register them automatically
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
| `s` | Scan Steam & auto-import newly installed games |
| `/` | Live filter mods |
| `?` / `q` | Toggle help / quit |

### CLI Commands (all support `--json`)
- `graft` / `graft tui [--game <slug>]`
- `graft game scan [--dry-run]` | `detect <dir>` | `add <name> --dir <path> [--strategy <id>]` | `list` | `remove <slug>`
- `graft mod install <archive> --game <s> [--enable]` | `list` | `enable` | `disable` | `move <id> --to <pos>` | `remove`
- `graft remote search|info|install --provider thunderstore|nexus ...`
- `graft profile list|create|switch|delete [name] --game <s>`
- `graft conflicts --game <s>` | `deploy --game <s> [--dry-run] [--apply-steam]` | `purge --game <s>` | `status --game <s>`
- `graft launch-options --game <s> [--apply] [--extra-dll <name>]` (auto-detects proxy/injection DLL mods and writes `WINEDLLOVERRIDES="...=n,b" %command%` directly into Steam's `localconfig.vdf` with backup & flag merging)
- `graft verify --game <s> [--repair]` (symlink & SHA-256 integrity audit)
- `graft pack export|import <file.graftpack.json> --game <s>` (shareable modpack load orders)
- `graft nxm install-handler|parse <nxm://...>` (Nexus Mods desktop URI handler)

</details>

---

## Companion Project

Check out **[`rig`](https://github.com/yoka-cant-sleep/rig)** — a zero-bloat, pure-Zig Unified Linux Peripheral Hub with live netlink hotplug and user-extensible JSON hardware drivers!

## License

MIT — see [LICENSE](LICENSE).

---

## Contact & Support

If you run into an issue or want to reach out directly (I don't check email), message me on Discord:

![Discord](https://img.shields.io/badge/Discord-Yoka__cant__sleep-5865F2?style=for-the-badge&logo=discord&logoColor=white) (`Yoka_cant_sleep`)

