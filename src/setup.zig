const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = std.Io.Dir;
const model = @import("model.zig");
const paths = @import("paths.zig");
const store_mod = @import("store.zig");
const archive = @import("archive.zig");
const providers = @import("providers.zig");

pub const bepinex_version = "5.4.23.6";
pub const bepinex_win_x64_url = "https://github.com/BepInEx/BepInEx/releases/download/v" ++ bepinex_version ++ "/BepInEx_win_x64_" ++ bepinex_version ++ ".zip";
pub const bepinex_linux_x64_url = "https://github.com/BepInEx/BepInEx/releases/download/v" ++ bepinex_version ++ "/BepInEx_linux_x64_" ++ bepinex_version ++ ".zip";

pub const melonloader_version = "0.7.5";
pub const melonloader_win_x64_url = "https://github.com/LavaGang/MelonLoader/releases/download/v" ++ melonloader_version ++ "/MelonLoader.x64.zip";
pub const melonloader_linux_x64_url = "https://github.com/LavaGang/MelonLoader/releases/download/v" ++ melonloader_version ++ "/MelonLoader.Linux.x64.zip";

pub const ue4ss_version = "4.0.0";
pub const ue4ss_url = "https://github.com/UE4SS-RE/RE-UE4SS/releases/download/v" ++ ue4ss_version ++ "/UE4SS_v" ++ ue4ss_version ++ ".zip";

pub const red4ext_version = "1.32.3";
pub const red4ext_url = "https://github.com/wopss/RED4ext/releases/download/v" ++ red4ext_version ++ "/red4ext-" ++ red4ext_version ++ ".zip";

pub const SetupStatus = struct {
    ready: bool,
    summary: []const u8,
    action_label: []const u8,
};

pub const SetupOutcome = struct {
    message: []u8,
    created_path: []u8,
    launch_hint: ?[]const u8 = null,

    pub fn deinit(self: *SetupOutcome, allocator: Allocator) void {
        allocator.free(self.message);
        allocator.free(self.created_path);
        self.* = undefined;
    }
};

/// Inspects whether a game's mod loader / directory layout is ready for ANY supported engine.
pub fn inspectSetupStatus(io: Io, allocator: Allocator, game: model.Game) SetupStatus {
    // 1. Unity (BepInEx or MelonLoader)
    if (std.mem.startsWith(u8, game.engine, "unity")) {
        if (std.mem.eql(u8, game.mod_strategy, "melonloader")) {
            const ml_dir = std.fs.path.join(allocator, &.{ game.install_dir, "MelonLoader" }) catch null;
            defer if (ml_dir) |p| allocator.free(p);
            const installed = ml_dir != null and store_mod.pathExists(io, ml_dir.?);
            return if (installed)
                .{ .ready = true, .summary = "MelonLoader installed", .action_label = "Reinstall MelonLoader" }
            else
                .{ .ready = false, .summary = "MelonLoader not installed", .action_label = "Install MelonLoader" };
        }

        const core_v5 = std.fs.path.join(allocator, &.{ game.install_dir, "BepInEx", "core", "BepInEx.dll" }) catch null;
        defer if (core_v5) |p| allocator.free(p);
        const core_v6 = std.fs.path.join(allocator, &.{ game.install_dir, "BepInEx", "core", "BepInEx.Core.dll" }) catch null;
        defer if (core_v6) |p| allocator.free(p);
        const installed = (core_v5 != null and store_mod.pathExists(io, core_v5.?)) or
            (core_v6 != null and store_mod.pathExists(io, core_v6.?));
        return if (installed)
            .{ .ready = true, .summary = "BepInEx installed", .action_label = "Reinstall BepInEx" }
        else
            .{ .ready = false, .summary = "BepInEx not installed", .action_label = "Install BepInEx" };
    }

    // 2. Unreal Engine 4 / 5 (Paks/~mods, native Mods/, or UE4SS)
    if (std.mem.startsWith(u8, game.engine, "unreal")) {
        const proj = detectUnrealProjectName(io, allocator, game) catch null;
        defer if (proj) |p| allocator.free(p);

        if (std.mem.eql(u8, game.mod_strategy, "ue4ss")) {
            if (proj) |proj_name| {
                const ue4ss_dll = std.fs.path.join(allocator, &.{ game.install_dir, proj_name, "Binaries", "Win64", "UE4SS.dll" }) catch null;
                defer if (ue4ss_dll) |p| allocator.free(p);
                if (ue4ss_dll != null and store_mod.pathExists(io, ue4ss_dll.?)) {
                    return .{ .ready = true, .summary = "UE4SS installed", .action_label = "Reinstall UE4SS" };
                }
            }
            return .{ .ready = false, .summary = "UE4SS not installed", .action_label = "Install UE4SS" };
        }

        if (proj) |proj_name| {
            const paks_mods = std.fs.path.join(allocator, &.{ game.install_dir, proj_name, "Content", "Paks", "~mods" }) catch null;
            defer if (paks_mods) |p| allocator.free(p);
            if (paks_mods != null and store_mod.pathExists(io, paks_mods.?)) {
                return .{ .ready = true, .summary = "Unreal Paks/~mods ready", .action_label = "Verify Paks Dir" };
            }
        }
        return .{ .ready = false, .summary = "Unreal Paks folder missing", .action_label = "Create Paks Dir" };
    }

    // 3. RAGE Engine / GTA V (ASI/DLL injection + mods/ + scripts/)
    if (std.mem.eql(u8, game.engine, "rage-gtav")) {
        const dinput = std.fs.path.join(allocator, &.{ game.install_dir, "dinput8.dll" }) catch null;
        defer if (dinput) |p| allocator.free(p);
        const shv = std.fs.path.join(allocator, &.{ game.install_dir, "ScriptHookV.dll" }) catch null;
        defer if (shv) |p| allocator.free(p);
        const mods_dir = std.fs.path.join(allocator, &.{ game.install_dir, "mods" }) catch null;
        defer if (mods_dir) |p| allocator.free(p);

        const has_asi = dinput != null and shv != null and store_mod.pathExists(io, dinput.?) and store_mod.pathExists(io, shv.?);
        const has_mods = mods_dir != null and store_mod.pathExists(io, mods_dir.?);
        if (has_asi and has_mods) {
            return .{ .ready = true, .summary = "GTA V ScriptHookV + mods/ ready", .action_label = "Verify GTA V Dirs" };
        }
        if (has_mods) {
            return .{ .ready = false, .summary = "mods/ ready (drop dinput8.dll + ScriptHookV.dll)", .action_label = "Setup GTA V Dirs" };
        }
        return .{ .ready = false, .summary = "GTA V mod dirs not set up", .action_label = "Setup GTA V Dirs" };
    }

    // 4. Creation Engine (Skyrim / Fallout / Starfield)
    if (std.mem.eql(u8, game.engine, "creation")) {
        const se_sub = creationScriptExtenderDir(io, allocator, game.install_dir);
        const se_path = std.fs.path.join(allocator, &.{ game.install_dir, "Data", se_sub, "Plugins" }) catch null;
        defer if (se_path) |p| allocator.free(p);
        if (se_path != null and store_mod.pathExists(io, se_path.?)) {
            return .{ .ready = true, .summary = "Data/ & Script Extender Plugins ready", .action_label = "Verify Data Dirs" };
        }
        return .{ .ready = false, .summary = "Script Extender Plugins folder missing", .action_label = "Setup Creation Dirs" };
    }

    // 5. REDengine 4 (Cyberpunk 2077)
    if (std.mem.eql(u8, game.engine, "redengine4")) {
        const arch = std.fs.path.join(allocator, &.{ game.install_dir, "archive", "pc", "mod" }) catch null;
        defer if (arch) |p| allocator.free(p);
        const r4e = std.fs.path.join(allocator, &.{ game.install_dir, "red4ext", "RED4ext.dll" }) catch null;
        defer if (r4e) |p| allocator.free(p);

        if (std.mem.eql(u8, game.mod_strategy, "redengine-archive-only")) {
            return if (arch != null and store_mod.pathExists(io, arch.?))
                .{ .ready = true, .summary = "archive/pc/mod ready", .action_label = "Verify Archive Dir" }
            else
                .{ .ready = false, .summary = "archive/pc/mod missing", .action_label = "Create Archive Dir" };
        }
        if (arch != null and r4e != null and store_mod.pathExists(io, arch.?) and store_mod.pathExists(io, r4e.?)) {
            return .{ .ready = true, .summary = "RED4ext + archive/pc/mod ready", .action_label = "Reinstall RED4ext" };
        }
        return .{ .ready = false, .summary = "RED4ext / mod folders not set up", .action_label = "Install RED4ext" };
    }

    // 6. Source Engine
    if (std.mem.eql(u8, game.engine, "source")) {
        const sub = detectSourceCustomSubdir(io, allocator, game);
        defer allocator.free(sub);
        const full = std.fs.path.join(allocator, &.{ game.install_dir, sub }) catch null;
        defer if (full) |p| allocator.free(p);
        if (full != null and store_mod.pathExists(io, full.?)) {
            return .{ .ready = true, .summary = "Source custom/addons dir ready", .action_label = "Verify Source Dir" };
        }
        return .{ .ready = false, .summary = "Source custom/ folder missing", .action_label = "Create Custom Dir" };
    }

    // 7. Godot Engine
    if (std.mem.eql(u8, game.engine, "godot")) {
        const mdir = std.fs.path.join(allocator, &.{ game.install_dir, "mods" }) catch null;
        defer if (mdir) |p| allocator.free(p);
        if (mdir != null and store_mod.pathExists(io, mdir.?)) {
            return .{ .ready = true, .summary = "Godot mods/ folder ready", .action_label = "Verify Mods Dir" };
        }
        return .{ .ready = false, .summary = "Godot mods/ folder missing", .action_label = "Create Mods Dir" };
    }

    // 8. RE Engine (Capcom)
    if (std.mem.eql(u8, game.engine, "re-engine")) {
        const rf = std.fs.path.join(allocator, &.{ game.install_dir, "reframework", "autorun" }) catch null;
        defer if (rf) |p| allocator.free(p);
        if (rf != null and store_mod.pathExists(io, rf.?)) {
            return .{ .ready = true, .summary = "RE Engine reframework/ & natives/ ready", .action_label = "Verify RE Dirs" };
        }
        return .{ .ready = false, .summary = "RE Engine mod dirs missing", .action_label = "Setup RE Engine" };
    }

    // 9. FromSoftware Engine (Elden Ring / DS3 / Sekiro / AC6)
    if (std.mem.eql(u8, game.engine, "fromsoft")) {
        const target = game.targetRoot(allocator) catch null;
        defer if (target) |p| allocator.free(p);
        if (target != null and store_mod.pathExists(io, target.?)) {
            return .{ .ready = true, .summary = "FromSoft ModEngine2/mods dir ready", .action_label = "Verify FromSoft Dirs" };
        }
        return .{ .ready = false, .summary = "FromSoft mod folder missing", .action_label = "Setup FromSoft Dirs" };
    }

    // 10. Divinity Engine (BG3 / DOS2)
    if (std.mem.eql(u8, game.engine, "divinity4")) {
        const nm = std.fs.path.join(allocator, &.{ game.install_dir, "bin", "NativeMods" }) catch null;
        defer if (nm) |p| allocator.free(p);
        if (nm != null and store_mod.pathExists(io, nm.?)) {
            return .{ .ready = true, .summary = "Larian Mods/ & NativeMods ready", .action_label = "Verify Larian Dirs" };
        }
        return .{ .ready = false, .summary = "Larian mod dirs missing", .action_label = "Setup BG3/DOS2 Dirs" };
    }

    // 11. Frostbite / CryEngine / Source 2 / MonoGame / Minecraft / RPG Maker / GameMaker / id Tech
    if (std.mem.eql(u8, game.engine, "frostbite") or
        std.mem.eql(u8, game.engine, "cryengine") or
        std.mem.eql(u8, game.engine, "source2") or
        std.mem.eql(u8, game.engine, "monogame") or
        std.mem.eql(u8, game.engine, "minecraft") or
        std.mem.eql(u8, game.engine, "rpgmaker") or
        std.mem.eql(u8, game.engine, "gamemaker") or
        std.mem.eql(u8, game.engine, "idtech"))
    {
        const target = game.targetRoot(allocator) catch null;
        defer if (target) |t| allocator.free(t);
        if (target != null and store_mod.pathExists(io, target.?)) {
            return .{ .ready = true, .summary = "Engine mod folders ready", .action_label = "Verify Engine Dirs" };
        }
        return .{ .ready = false, .summary = "Engine mod folders missing", .action_label = "Setup Engine Dirs" };
    }

    // Fallback: Generic / Unknown
    const target = game.targetRoot(allocator) catch null;
    defer if (target) |t| allocator.free(t);
    if (target != null and store_mod.pathExists(io, target.?)) {
        return .{ .ready = true, .summary = "Mod directory ready", .action_label = "Verify Mod Dir" };
    }
    return .{ .ready = false, .summary = "Mod directory missing", .action_label = "Create Mod Dir" };
}

/// Bootstraps ANY supported game engine for modding (installing official open-source loaders
/// where available and creating the exact engine-specific mod folder hierarchy).
pub fn bootstrapGame(
    io: Io,
    allocator: Allocator,
    store: store_mod.Store,
    game: model.Game,
    override_strategy: ?[]const u8,
) !SetupOutcome {
    const strat = override_strategy orelse game.mod_strategy;

    // 1. Unity (BepInEx or MelonLoader)
    if (std.mem.startsWith(u8, game.engine, "unity")) {
        if (std.ascii.eqlIgnoreCase(strat, "melonloader")) {
            return installMelonLoader(io, allocator, store, game);
        }
        return installBepInEx(io, allocator, store, game);
    }

    // 2. Unreal Engine 4 / 5 (Paks/~mods, Mods/, or UE4SS)
    if (std.mem.startsWith(u8, game.engine, "unreal")) {
        if (std.ascii.eqlIgnoreCase(strat, "ue4ss")) {
            return installUe4ss(io, allocator, store, game);
        }
        return setupUnrealPaks(io, allocator, store, game, override_strategy);
    }

    // 3. RAGE Engine / GTA V
    if (std.mem.eql(u8, game.engine, "rage-gtav")) {
        return setupGtaV(io, allocator, store, game, override_strategy);
    }

    // 4. Creation Engine (Skyrim / Fallout / Starfield)
    if (std.mem.eql(u8, game.engine, "creation")) {
        return setupCreationEngine(io, allocator, store, game);
    }

    // 5. REDengine 4 (Cyberpunk 2077)
    if (std.mem.eql(u8, game.engine, "redengine4")) {
        if (std.ascii.eqlIgnoreCase(strat, "redengine-archive-only")) {
            return setupRedEngineFoldersOnly(io, allocator, store, game);
        }
        return installRed4ext(io, allocator, store, game);
    }

    // 6. Source Engine
    if (std.mem.eql(u8, game.engine, "source")) {
        return setupSourceEngine(io, allocator, store, game);
    }

    // 7. Godot Engine
    if (std.mem.eql(u8, game.engine, "godot")) {
        return setupGodot(io, allocator, store, game);
    }

    // 8. RE Engine (Capcom)
    if (std.mem.eql(u8, game.engine, "re-engine")) {
        for ([_][]const u8{ "reframework/autorun", "reframework/plugins", "natives" }) |sub| {
            const p = try std.fs.path.join(allocator, &.{ game.install_dir, sub });
            defer allocator.free(p);
            try paths.ensureDirPath(io, p);
        }
        const rf = try std.fs.path.join(allocator, &.{ game.install_dir, "reframework", "autorun" });
        return .{
            .message = try allocator.dupe(u8, "Created RE Engine reframework/autorun, reframework/plugins, and natives/!"),
            .created_path = rf,
            .launch_hint = "WINEDLLOVERRIDES=\"dinput8=n,b\" %command%",
        };
    }

    // 9. Divinity Engine (BG3 / DOS2)
    if (std.mem.eql(u8, game.engine, "divinity4")) {
        for ([_][]const u8{ "Mods", "bin/NativeMods", "Data/Public", "Data/Generated" }) |sub| {
            const p = try std.fs.path.join(allocator, &.{ game.install_dir, sub });
            defer allocator.free(p);
            try paths.ensureDirPath(io, p);
        }
        const mods = try std.fs.path.join(allocator, &.{ game.install_dir, "Mods" });
        return .{
            .message = try allocator.dupe(u8, "Created Larian Mods/, bin/NativeMods/, Data/Public/, and Data/Generated/!"),
            .created_path = mods,
            .launch_hint = "WINEDLLOVERRIDES=\"DWrite=n,b\" %command%",
        };
    }

    // 10. Frostbite Engine (EA)
    if (std.mem.eql(u8, game.engine, "frostbite")) {
        for ([_][]const u8{ "Mods", "ModData" }) |sub| {
            const p = try std.fs.path.join(allocator, &.{ game.install_dir, sub });
            defer allocator.free(p);
            try paths.ensureDirPath(io, p);
        }
        const mods = try std.fs.path.join(allocator, &.{ game.install_dir, "Mods" });
        return .{
            .message = try allocator.dupe(u8, "Created Frostbite Mods/ and ModData/ directories!"),
            .created_path = mods,
            .launch_hint = game.launch_hint,
        };
    }

    // 11. Minecraft Java
    if (std.mem.eql(u8, game.engine, "minecraft")) {
        for ([_][]const u8{ "mods", "resourcepacks", "shaderpacks" }) |sub| {
            const p = try std.fs.path.join(allocator, &.{ game.install_dir, sub });
            defer allocator.free(p);
            try paths.ensureDirPath(io, p);
        }
        const mods = try std.fs.path.join(allocator, &.{ game.install_dir, "mods" });
        return .{
            .message = try allocator.dupe(u8, "Created Minecraft mods/, resourcepacks/, and shaderpacks/!"),
            .created_path = mods,
            .launch_hint = game.launch_hint,
        };
    }

    // 12. FromSoftware, CryEngine, Source 2, MonoGame, RPG Maker, GameMaker, id Tech, Generic
    const target = try game.targetRoot(allocator);
    errdefer allocator.free(target);
    try paths.ensureDirPath(io, target);

    return .{
        .message = try std.fmt.allocPrint(allocator, "Created/verified mod directory for '{s}' ({s}).", .{ game.name, game.engine }),
        .created_path = target,
        .launch_hint = game.launch_hint,
    };
}

// ============================================================================
// Engine-Specific Bootstrappers
// ============================================================================

pub fn setupUnrealPaks(
    io: Io,
    allocator: Allocator,
    store: store_mod.Store,
    game: model.Game,
    override_strategy: ?[]const u8,
) !SetupOutcome {
    const proj_name = (try detectUnrealProjectName(io, allocator, game)) orelse try allocator.dupe(u8, "Game");
    defer allocator.free(proj_name);

    const paks_dir = try std.fs.path.join(allocator, &.{ game.install_dir, proj_name, "Content", "Paks" });
    defer allocator.free(paks_dir);
    const tilde_mods = try std.fs.path.join(allocator, &.{ paks_dir, "~mods" });
    errdefer allocator.free(tilde_mods);

    try paths.ensureDirPath(io, paks_dir);
    try paths.ensureDirPath(io, tilde_mods);

    const current_target = try game.targetRoot(allocator);
    defer allocator.free(current_target);
    try paths.ensureDirPath(io, current_target);

    const switch_to_pak = if (override_strategy) |st|
        std.ascii.eqlIgnoreCase(st, "unreal-pak")
    else
        true;

    if (switch_to_pak) {
        const new_subdir = try std.fmt.allocPrint(allocator, "{s}/Content/Paks/~mods", .{proj_name});
        defer allocator.free(new_subdir);
        var updated = game;
        updated.mod_strategy = "unreal-pak";
        updated.mod_subdir = new_subdir;
        try store.saveGame(allocator, updated);
    }

    return .{
        .message = try std.fmt.allocPrint(allocator, "Created Unreal Paks folder: {s}/Content/Paks/~mods", .{proj_name}),
        .created_path = tilde_mods,
        .launch_hint = game.launch_hint,
    };
}

fn installUe4ss(
    io: Io,
    allocator: Allocator,
    store: store_mod.Store,
    game: model.Game,
) !SetupOutcome {
    const proj_name = (try detectUnrealProjectName(io, allocator, game)) orelse try allocator.dupe(u8, "Game");
    defer allocator.free(proj_name);

    const win64_dir = try std.fs.path.join(allocator, &.{ game.install_dir, proj_name, "Binaries", "Win64" });
    defer allocator.free(win64_dir);
    try paths.ensureDirPath(io, win64_dir);

    const zip_path = try ensureCachedDownload(io, allocator, store, ue4ss_url, "UE4SS_v" ++ ue4ss_version ++ ".zip");
    defer allocator.free(zip_path);

    try extractZipSafeIntoDir(io, zip_path, win64_dir);

    const mods_dir = try std.fs.path.join(allocator, &.{ win64_dir, "Mods" });
    errdefer allocator.free(mods_dir);
    try paths.ensureDirPath(io, mods_dir);

    const new_subdir = try std.fmt.allocPrint(allocator, "{s}/Binaries/Win64/Mods", .{proj_name});
    defer allocator.free(new_subdir);
    const hint = "WINEDLLOVERRIDES=\"dwmapi=n,b\" %command%";

    var updated = game;
    updated.mod_strategy = "ue4ss";
    updated.mod_subdir = new_subdir;
    updated.launch_hint = hint;
    try store.saveGame(allocator, updated);

    return .{
        .message = try std.fmt.allocPrint(allocator, "Installed UE4SS v{s} into {s}/Binaries/Win64!", .{ ue4ss_version, proj_name }),
        .created_path = mods_dir,
        .launch_hint = hint,
    };
}

fn installBepInEx(
    io: Io,
    allocator: Allocator,
    store: store_mod.Store,
    game: model.Game,
) !SetupOutcome {
    const is_native_linux = isUnityNativeLinux(io, allocator, game.install_dir);
    const url = if (is_native_linux) bepinex_linux_x64_url else bepinex_win_x64_url;
    const filename = if (is_native_linux)
        "BepInEx_linux_x64_" ++ bepinex_version ++ ".zip"
    else
        "BepInEx_win_x64_" ++ bepinex_version ++ ".zip";

    const zip_path = try ensureCachedDownload(io, allocator, store, url, filename);
    defer allocator.free(zip_path);

    try extractBepInExZipIntoGame(io, allocator, zip_path, game.install_dir, is_native_linux);

    const plugins_dir = try std.fs.path.join(allocator, &.{ game.install_dir, "BepInEx", "plugins" });
    errdefer allocator.free(plugins_dir);

    const hint: []const u8 = if (is_native_linux)
        "./run_bepinex.sh %command%"
    else
        "WINEDLLOVERRIDES=\"winhttp=n,b\" %command%";

    var updated = game;
    updated.mod_strategy = "bepinex";
    updated.mod_subdir = "BepInEx/plugins";
    updated.launch_hint = hint;
    try store.saveGame(allocator, updated);

    return .{
        .message = try std.fmt.allocPrint(allocator, "Installed BepInEx v{s} ({s}) into '{s}'!", .{
            bepinex_version,
            if (is_native_linux) "Linux x64" else "Win64/Proton",
            game.name,
        }),
        .created_path = plugins_dir,
        .launch_hint = hint,
    };
}

fn installMelonLoader(
    io: Io,
    allocator: Allocator,
    store: store_mod.Store,
    game: model.Game,
) !SetupOutcome {
    const is_native_linux = isUnityNativeLinux(io, allocator, game.install_dir);
    const url = if (is_native_linux) melonloader_linux_x64_url else melonloader_win_x64_url;
    const filename = if (is_native_linux)
        "MelonLoader.Linux.x64_" ++ melonloader_version ++ ".zip"
    else
        "MelonLoader.x64_" ++ melonloader_version ++ ".zip";

    const zip_path = try ensureCachedDownload(io, allocator, store, url, filename);
    defer allocator.free(zip_path);

    try extractZipSafeIntoDir(io, zip_path, game.install_dir);

    const mods_dir = try std.fs.path.join(allocator, &.{ game.install_dir, "Mods" });
    errdefer allocator.free(mods_dir);
    try paths.ensureDirPath(io, mods_dir);

    const hint = "WINEDLLOVERRIDES=\"version=n,b\" %command%";
    var updated = game;
    updated.mod_strategy = "melonloader";
    updated.mod_subdir = "Mods";
    updated.launch_hint = hint;
    try store.saveGame(allocator, updated);

    return .{
        .message = try std.fmt.allocPrint(allocator, "Installed MelonLoader v{s} ({s}) into '{s}'!", .{
            melonloader_version,
            if (is_native_linux) "Linux x64" else "Win64/Proton",
            game.name,
        }),
        .created_path = mods_dir,
        .launch_hint = hint,
    };
}

pub fn setupGtaV(
    io: Io,
    allocator: Allocator,
    store: store_mod.Store,
    game: model.Game,
    override_strategy: ?[]const u8,
) !SetupOutcome {
    const mods_dir = try std.fs.path.join(allocator, &.{ game.install_dir, "mods" });
    errdefer allocator.free(mods_dir);
    const scripts_dir = try std.fs.path.join(allocator, &.{ game.install_dir, "scripts" });
    defer allocator.free(scripts_dir);
    const plugins_dir = try std.fs.path.join(allocator, &.{ game.install_dir, "plugins" });
    defer allocator.free(plugins_dir);

    try paths.ensureDirPath(io, mods_dir);
    try paths.ensureDirPath(io, scripts_dir);
    try paths.ensureDirPath(io, plugins_dir);

    const hint = "WINEDLLOVERRIDES=\"dinput8=n,b\" %command%";
    var updated = game;
    if (override_strategy) |st| {
        if (std.ascii.eqlIgnoreCase(st, "gtav-rpf-mods")) {
            updated.mod_strategy = "gtav-rpf-mods";
            updated.mod_subdir = "mods";
        } else if (std.ascii.eqlIgnoreCase(st, "gtav-asi-dll")) {
            updated.mod_strategy = "gtav-asi-dll";
            updated.mod_subdir = "";
            updated.deploy_method = .copy;
        }
    }
    updated.launch_hint = hint;
    try store.saveGame(allocator, updated);

    const dinput = try std.fs.path.join(allocator, &.{ game.install_dir, "dinput8.dll" });
    defer allocator.free(dinput);
    const shv = try std.fs.path.join(allocator, &.{ game.install_dir, "ScriptHookV.dll" });
    defer allocator.free(shv);
    const has_asi = store_mod.pathExists(io, dinput) and store_mod.pathExists(io, shv);

    const msg = if (has_asi)
        try std.fmt.allocPrint(allocator, "GTA V ready: mods/, scripts/, plugins/ verified & ScriptHookV + dinput8.dll detected!", .{})
    else
        try std.fmt.allocPrint(allocator, "Created GTA V mods/, scripts/, plugins/. Drop dinput8.dll + ScriptHookV.dll in root for ASI injection.", .{});

    return .{
        .message = msg,
        .created_path = mods_dir,
        .launch_hint = hint,
    };
}

pub fn setupCreationEngine(
    io: Io,
    allocator: Allocator,
    store: store_mod.Store,
    game: model.Game,
) !SetupOutcome {
    const se_name = creationScriptExtenderDir(io, allocator, game.install_dir);
    const data_dir = try std.fs.path.join(allocator, &.{ game.install_dir, "Data" });
    defer allocator.free(data_dir);
    const plugins_dir = try std.fs.path.join(allocator, &.{ data_dir, se_name, "Plugins" });
    errdefer allocator.free(plugins_dir);

    try paths.ensureDirPath(io, data_dir);
    try paths.ensureDirPath(io, plugins_dir);

    if (game.mod_subdir.len == 0) {
        var updated = game;
        updated.mod_subdir = "Data";
        try store.saveGame(allocator, updated);
    }

    return .{
        .message = try std.fmt.allocPrint(allocator, "Created Creation Engine Data/ and Data/{s}/Plugins/", .{se_name}),
        .created_path = plugins_dir,
        .launch_hint = game.launch_hint,
    };
}

pub fn setupRedEngineFoldersOnly(
    io: Io,
    allocator: Allocator,
    store: store_mod.Store,
    game: model.Game,
) !SetupOutcome {
    const arch_dir = try std.fs.path.join(allocator, &.{ game.install_dir, "archive", "pc", "mod" });
    errdefer allocator.free(arch_dir);
    const r6_scripts = try std.fs.path.join(allocator, &.{ game.install_dir, "r6", "scripts" });
    defer allocator.free(r6_scripts);
    const r6_tweaks = try std.fs.path.join(allocator, &.{ game.install_dir, "r6", "tweaks" });
    defer allocator.free(r6_tweaks);

    try paths.ensureDirPath(io, arch_dir);
    try paths.ensureDirPath(io, r6_scripts);
    try paths.ensureDirPath(io, r6_tweaks);

    var updated = game;
    updated.mod_strategy = "redengine-archive-only";
    updated.mod_subdir = "archive/pc/mod";
    try store.saveGame(allocator, updated);

    return .{
        .message = try std.fmt.allocPrint(allocator, "Created Cyberpunk 2077 archive/pc/mod, r6/scripts, and r6/tweaks!", .{}),
        .created_path = arch_dir,
        .launch_hint = game.launch_hint,
    };
}

fn installRed4ext(
    io: Io,
    allocator: Allocator,
    store: store_mod.Store,
    game: model.Game,
) !SetupOutcome {
    const zip_path = try ensureCachedDownload(io, allocator, store, red4ext_url, "red4ext-" ++ red4ext_version ++ ".zip");
    defer allocator.free(zip_path);

    try extractZipSafeIntoDir(io, zip_path, game.install_dir);

    const arch_dir = try std.fs.path.join(allocator, &.{ game.install_dir, "archive", "pc", "mod" });
    errdefer allocator.free(arch_dir);
    const r6_scripts = try std.fs.path.join(allocator, &.{ game.install_dir, "r6", "scripts" });
    defer allocator.free(r6_scripts);
    const r4e_plugins = try std.fs.path.join(allocator, &.{ game.install_dir, "red4ext", "plugins" });
    defer allocator.free(r4e_plugins);

    try paths.ensureDirPath(io, arch_dir);
    try paths.ensureDirPath(io, r6_scripts);
    try paths.ensureDirPath(io, r4e_plugins);

    const hint = "WINEDLLOVERRIDES=\"winmm,version=n,b\" %command%";
    var updated = game;
    updated.mod_strategy = "redengine-full";
    updated.mod_subdir = "";
    updated.launch_hint = hint;
    try store.saveGame(allocator, updated);

    return .{
        .message = try std.fmt.allocPrint(allocator, "Installed RED4ext v{s} and created archive/pc/mod, r6/scripts, red4ext/plugins!", .{red4ext_version}),
        .created_path = arch_dir,
        .launch_hint = hint,
    };
}

pub fn setupSourceEngine(
    io: Io,
    allocator: Allocator,
    store: store_mod.Store,
    game: model.Game,
) !SetupOutcome {
    const sub = detectSourceCustomSubdir(io, allocator, game);
    defer allocator.free(sub);

    const target = try std.fs.path.join(allocator, &.{ game.install_dir, sub });
    errdefer allocator.free(target);
    try paths.ensureDirPath(io, target);

    var updated = game;
    updated.mod_subdir = sub;
    try store.saveGame(allocator, updated);

    return .{
        .message = try std.fmt.allocPrint(allocator, "Created Source Engine mod folder: {s}", .{sub}),
        .created_path = target,
        .launch_hint = game.launch_hint,
    };
}

pub fn setupGodot(
    io: Io,
    allocator: Allocator,
    store: store_mod.Store,
    game: model.Game,
) !SetupOutcome {
    const mods_dir = try std.fs.path.join(allocator, &.{ game.install_dir, "mods" });
    errdefer allocator.free(mods_dir);
    try paths.ensureDirPath(io, mods_dir);

    var updated = game;
    updated.mod_subdir = "mods";
    try store.saveGame(allocator, updated);

    return .{
        .message = try std.fmt.allocPrint(allocator, "Created Godot mods/ directory for '{s}'!", .{game.name}),
        .created_path = mods_dir,
        .launch_hint = game.launch_hint,
    };
}

// ============================================================================
// Helpers
// ============================================================================

fn ensureCachedDownload(
    io: Io,
    allocator: Allocator,
    store: store_mod.Store,
    url: []const u8,
    filename: []const u8,
) ![]u8 {
    const cache_dir = try std.fs.path.join(allocator, &.{ store.app_paths.data_dir, "cache" });
    defer allocator.free(cache_dir);
    try paths.ensureDirPath(io, cache_dir);

    const zip_path = try std.fs.path.join(allocator, &.{ cache_dir, filename });
    errdefer allocator.free(zip_path);

    if (!store_mod.pathExists(io, zip_path)) {
        try providers.downloadFile(io, allocator, url, zip_path);
    }
    return zip_path;
}

pub fn extractZipSafeIntoDir(io: Io, zip_path: []const u8, dest_dir_path: []const u8) !void {
    try paths.ensureDirPath(io, dest_dir_path);

    var file = if (std.fs.path.isAbsolute(zip_path))
        try Dir.openFileAbsolute(io, zip_path, .{})
    else
        try Dir.cwd().openFile(io, zip_path, .{});
    defer file.close(io);

    var read_buf: [16 * 1024]u8 = undefined;
    var fr = file.reader(io, &read_buf);

    // Strict Zip-Slip validation pass before extracting anything into the game folder
    var check_iter = try std.zip.Iterator.init(&fr);
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    while (try check_iter.next()) |entry| {
        const name = entry.getFilename(&fr, &name_buf, .{ .allow_backslashes = true }) catch |err| switch (err) {
            error.ZipBadFilename => return error.UnsafeArchivePath,
            else => return err,
        };
        try archive.validateArchiveEntryPath(name);
    }

    try fr.seekTo(0);
    var dest_dir = try store_mod.openDirPath(io, dest_dir_path, .{});
    defer dest_dir.close(io);

    try std.zip.extract(dest_dir, &fr, .{
        .allow_backslashes = true,
    });
}

pub fn extractBepInExZipIntoGame(
    io: Io,
    allocator: Allocator,
    zip_path: []const u8,
    game_install_dir: []const u8,
    is_native_linux: bool,
) !void {
    try extractZipSafeIntoDir(io, zip_path, game_install_dir);

    const plugins_dir = try std.fs.path.join(allocator, &.{ game_install_dir, "BepInEx", "plugins" });
    defer allocator.free(plugins_dir);
    try paths.ensureDirPath(io, plugins_dir);

    if (is_native_linux) {
        var dest_dir = try store_mod.openDirPath(io, game_install_dir, .{});
        defer dest_dir.close(io);
        dest_dir.setFilePermissions(io, "run_bepinex.sh", .fromMode(0o755), .{}) catch {};
    }
}

fn isUnityNativeLinux(io: Io, allocator: Allocator, install_dir: []const u8) bool {
    const dll_path = std.fs.path.join(allocator, &.{ install_dir, "UnityPlayer.dll" }) catch return false;
    defer allocator.free(dll_path);
    const so_path = std.fs.path.join(allocator, &.{ install_dir, "UnityPlayer.so" }) catch return false;
    defer allocator.free(so_path);
    return store_mod.pathExists(io, so_path) and !store_mod.pathExists(io, dll_path);
}

fn creationScriptExtenderDir(io: Io, allocator: Allocator, install_dir: []const u8) []const u8 {
    const fo4 = std.fs.path.join(allocator, &.{ install_dir, "Fallout4.exe" }) catch null;
    defer if (fo4) |p| allocator.free(p);
    if (fo4 != null and store_mod.pathExists(io, fo4.?)) return "F4SE";

    const sf = std.fs.path.join(allocator, &.{ install_dir, "Starfield.exe" }) catch null;
    defer if (sf) |p| allocator.free(p);
    if (sf != null and store_mod.pathExists(io, sf.?)) return "SFSE";

    return "SKSE";
}

fn detectSourceCustomSubdir(io: Io, allocator: Allocator, game: model.Game) []u8 {
    const known_games = [_]struct { dir: []const u8, sub: []const u8 }{
        .{ .dir = "garrysmod", .sub = "garrysmod/addons" },
        .{ .dir = "tf", .sub = "tf/custom" },
        .{ .dir = "left4dead2", .sub = "left4dead2/addons" },
        .{ .dir = "cstrike", .sub = "cstrike/custom" },
        .{ .dir = "hl2", .sub = "hl2/custom" },
        .{ .dir = "portal2", .sub = "portal2/addons" },
    };
    for (known_games) |kg| {
        const probe = std.fs.path.join(allocator, &.{ game.install_dir, kg.dir }) catch continue;
        defer allocator.free(probe);
        if (store_mod.pathExists(io, probe)) {
            return allocator.dupe(u8, kg.sub) catch return allocator.dupe(u8, "custom") catch unreachable;
        }
    }
    if (game.mod_subdir.len > 0) {
        return allocator.dupe(u8, game.mod_subdir) catch unreachable;
    }
    return allocator.dupe(u8, "custom") catch unreachable;
}

fn detectUnrealProjectName(io: Io, allocator: Allocator, game: model.Game) !?[]u8 {
    if (game.mod_subdir.len > 0) {
        if (std.mem.findScalar(u8, game.mod_subdir, '/')) |idx| {
            if (idx > 0) return try allocator.dupe(u8, game.mod_subdir[0..idx]);
        }
    }

    var dir = store_mod.openDirPath(io, game.install_dir, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (std.mem.eql(u8, entry.name, "Engine")) continue;
        const content_dir = try std.fs.path.join(allocator, &.{ game.install_dir, entry.name, "Content" });
        defer allocator.free(content_dir);
        if (store_mod.pathExists(io, content_dir)) {
            return try allocator.dupe(u8, entry.name);
        }
    }
    return null;
}

test "all-engine bootstrappers create exact folders and detect readiness" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &path_buf);
    const base = path_buf[0..base_len];

    var app_paths: paths.AppPaths = .{
        .config_dir = try std.fs.path.join(gpa, &.{ base, "cfg" }),
        .data_dir = try std.fs.path.join(gpa, &.{ base, "data" }),
    };
    defer app_paths.deinit(gpa);
    const store = store_mod.Store.init(io, app_paths);

    // 1. Unreal Engine 4
    try tmp.dir.createDirPath(io, "ue4/HelloNeighbor/Content");
    const ue4_dir = try std.fs.path.join(gpa, &.{ base, "ue4" });
    defer gpa.free(ue4_dir);
    const ue_game: model.Game = .{ .slug = "ue4", .name = "UE4", .install_dir = ue4_dir, .mod_subdir = "HelloNeighbor/Mods", .engine = "unreal4", .mod_strategy = "unreal-mods" };
    try store.saveGame(gpa, ue_game);
    var ue_res = try setupUnrealPaks(io, gpa, store, ue_game, "unreal-pak");
    defer ue_res.deinit(gpa);
    try std.testing.expect(inspectSetupStatus(io, gpa, ue_game).ready);

    // 2. Unity BepInEx (offline zip extraction)
    try tmp.dir.createDirPath(io, "unity");
    const unity_dir = try std.fs.path.join(gpa, &.{ base, "unity" });
    defer gpa.free(unity_dir);
    const mock_bep = try std.fs.path.join(gpa, &.{ base, "bep.zip" });
    defer gpa.free(mock_bep);
    try archive.writeTestZip(io, gpa, mock_bep, &.{
        .{ .name = "winhttp.dll", .data = "DLL" },
        .{ .name = "BepInEx/core/BepInEx.dll", .data = "CORE" },
    });
    try extractBepInExZipIntoGame(io, gpa, mock_bep, unity_dir, false);
    const unity_game: model.Game = .{ .slug = "unity", .name = "Unity", .install_dir = unity_dir, .mod_subdir = "BepInEx/plugins", .engine = "unity-mono", .mod_strategy = "bepinex" };
    try std.testing.expect(inspectSetupStatus(io, gpa, unity_game).ready);

    // 3. GTA V (RAGE)
    try tmp.dir.createDirPath(io, "gtav");
    try tmp.dir.writeFile(io, .{ .sub_path = "gtav/GTA5.exe", .data = "MZ" });
    const gta_dir = try std.fs.path.join(gpa, &.{ base, "gtav" });
    defer gpa.free(gta_dir);
    const gta_game: model.Game = .{ .slug = "gtav", .name = "GTA V", .install_dir = gta_dir, .engine = "rage-gtav", .mod_strategy = "gtav-asi-dll" };
    try store.saveGame(gpa, gta_game);
    var gta_res = try setupGtaV(io, gpa, store, gta_game, null);
    defer gta_res.deinit(gpa);
    const gta_scripts = try std.fs.path.join(gpa, &.{ gta_dir, "scripts" });
    defer gpa.free(gta_scripts);
    try std.testing.expect(store_mod.pathExists(io, gta_scripts));

    // 4. Creation Engine (Fallout 4 -> F4SE/Plugins)
    try tmp.dir.createDirPath(io, "fo4/Data");
    try tmp.dir.writeFile(io, .{ .sub_path = "fo4/Fallout4.exe", .data = "MZ" });
    const fo4_dir = try std.fs.path.join(gpa, &.{ base, "fo4" });
    defer gpa.free(fo4_dir);
    const fo4_game: model.Game = .{ .slug = "fo4", .name = "Fallout 4", .install_dir = fo4_dir, .mod_subdir = "Data", .engine = "creation", .mod_strategy = "creation-data" };
    try store.saveGame(gpa, fo4_game);
    var fo4_res = try setupCreationEngine(io, gpa, store, fo4_game);
    defer fo4_res.deinit(gpa);
    try std.testing.expect(inspectSetupStatus(io, gpa, fo4_game).ready);

    // 5. REDengine 4 (archive-only)
    try tmp.dir.createDirPath(io, "cp77");
    const cp_dir = try std.fs.path.join(gpa, &.{ base, "cp77" });
    defer gpa.free(cp_dir);
    const cp_game: model.Game = .{ .slug = "cp77", .name = "Cyberpunk 2077", .install_dir = cp_dir, .mod_subdir = "archive/pc/mod", .engine = "redengine4", .mod_strategy = "redengine-archive-only" };
    try store.saveGame(gpa, cp_game);
    var cp_res = try setupRedEngineFoldersOnly(io, gpa, store, cp_game);
    defer cp_res.deinit(gpa);
    try std.testing.expect(inspectSetupStatus(io, gpa, cp_game).ready);

    // 6. Source Engine (TF2 -> tf/custom)
    try tmp.dir.createDirPath(io, "tf2/tf");
    const tf2_dir = try std.fs.path.join(gpa, &.{ base, "tf2" });
    defer gpa.free(tf2_dir);
    const tf2_game: model.Game = .{ .slug = "tf2", .name = "TF2", .install_dir = tf2_dir, .mod_subdir = "custom", .engine = "source", .mod_strategy = "source-custom" };
    try store.saveGame(gpa, tf2_game);
    var tf2_res = try setupSourceEngine(io, gpa, store, tf2_game);
    defer tf2_res.deinit(gpa);
    try std.testing.expect(inspectSetupStatus(io, gpa, tf2_game).ready);

    // 7. Godot
    try tmp.dir.createDirPath(io, "godot");
    const gd_dir = try std.fs.path.join(gpa, &.{ base, "godot" });
    defer gpa.free(gd_dir);
    const gd_game: model.Game = .{ .slug = "godot", .name = "Godot Game", .install_dir = gd_dir, .mod_subdir = "mods", .engine = "godot", .mod_strategy = "godot-mods" };
    try store.saveGame(gpa, gd_game);
    var gd_res = try setupGodot(io, gpa, store, gd_game);
    defer gd_res.deinit(gpa);
    try std.testing.expect(inspectSetupStatus(io, gpa, gd_game).ready);
}
