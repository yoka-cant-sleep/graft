# Contributing to `graft`

Contributions are welcome!

## Adding a Game Engine Detector
1. Add your engine signature and modding strategy options in `src/engine.zig`.
2. Add a unit test in `src/engine.zig` using `std.testing.tmpDir` verifying detection and recommended `mod_subdir` / `launch_hint`.
3. Run `zig build test` to verify all unit and deployment tests pass.

## Security & API Keys
- Never commit API keys, tokens, or local paths.
- Nexus Mods keys are read strictly at runtime from `NEXUS_API_KEY` or `~/.config/graft/nexus.key` and passed only in `std.http.Client`'s `privileged_headers`.
