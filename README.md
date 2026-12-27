# graft

Zero-bloat, open-source, Linux-native Mod Manager written in pure **Zig** (zero third-party runtime dependencies).

## Highlights

- **Tiny footprint:** Static native Zig binary + portable Type 2 AppImage (~2.7 MB), instant startup, minimal RAM.
- **Game engine auto-detection & strategy prompts:** Scans game installs to detect **Unreal Engine 4/5** (`.pak`/IoStore `~mods` vs `UE4SS`), **Unity Mono/IL2CPP** (`BepInEx` vs `MelonLoader`), **Creation Engine** (`Data/` vs root), **REDengine 4**, **GTA V (RAGE Engine — ASI/DLL injection via `dinput8.dll` + Proton `WINEDLLOVERRIDES` or `mods/` RPF)**, **Source**, and **Godot**, prompting you to pick your preferred modding method.
- **Thunderstore & Nexus Mods API support:** Search and install Thunderstore packages directly (zero API key needed), or query/install Nexus Mods via `NEXUS_API_KEY` env var or `~/.config/graft/nexus.key` (API key is passed only in `privileged_headers`, stripped automatically on cross-domain redirects, and never stored in code).
- **Non-destructive staging & deployment:** Mods live isolated in `~/.local/share/graft/games/<slug>/mods/<mod-id>/` and deploy via **symlinks**, **hardlinks**, or **copies** with automatic vanilla file backup & clean `purge`.
- **Deterministic conflict resolution & safe archives:** Last-enabled-mod-wins priority ordering, live conflict inspection, native `.zip`/`.tar.gz`/`.tar` extraction with strict Zip-Slip protection.
- **Dual interface:** Vim-keybound TUI (`graft`) and scriptable CLI (`graft ... --json`).

## Building

### Nix Flake (Native, Static Musl, and Portable AppImage)
```bash
nix build               # Native Nix package (./result/bin/graft)
nix build .#static      # Static x86_64-linux-musl binary
nix build .#appimage    # Portable Type 2 AppImage (./result/graft-x86_64.AppImage)
nix develop             # Dev shell with Zig + squashfsTools
```

### Direct Zig Build & Tests
```bash
zig build -Doptimize=ReleaseSafe
zig build test
./scripts/build-appimage.sh
```

## Quick Start

```bash
# Detect a game's engine & recommended modding methods (e.g., Unreal 4/5 paks or GTA V DLL injection)
graft game detect /path/to/game

# Register a game (auto-detects engine and prompts for modding method in a terminal)
graft game add "GTA V" --dir /path/to/GrandTheftAutoV

# Search & install directly from Thunderstore (no API key required)
graft remote search bepinex --provider thunderstore --community lethal-company
graft remote install BepInEx-BepInExPack --game lethal-company --provider thunderstore --community lethal-company --enable

# Query or install from Nexus Mods (set NEXUS_API_KEY in your shell — never commit API keys)
export NEXUS_API_KEY="your-personal-key"
graft remote info 12604 --provider nexus --domain skyrimspecialedition

# Stage local archives, inspect conflicts, deploy, and purge cleanly
graft mod install ./mod.zip --game skyrim-se --enable
graft conflicts --game skyrim-se
graft deploy --game skyrim-se
graft purge --game skyrim-se
```
