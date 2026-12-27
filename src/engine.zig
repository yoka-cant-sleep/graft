const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = std.Io.Dir;
const model = @import("model.zig");
const store_mod = @import("store.zig");

pub const EngineKind = enum {
    unreal4,
    unreal5,
    rage_gtav,
    unity_mono,
    unity_il2cpp,
    creation,
    redengine4,
    source,
    godot,
    unknown,

    pub fn id(self: EngineKind) []const u8 {
        return switch (self) {
            .unreal4 => "unreal4",
            .unreal5 => "unreal5",
            .rage_gtav => "rage-gtav",
            .unity_mono => "unity-mono",
            .unity_il2cpp => "unity-il2cpp",
            .creation => "creation",
            .redengine4 => "redengine4",
            .source => "source",
            .godot => "godot",
            .unknown => "unknown",
        };
    }

    pub fn label(self: EngineKind) []const u8 {
        return switch (self) {
            .unreal4 => "Unreal Engine 4",
            .unreal5 => "Unreal Engine 5",
            .rage_gtav => "RAGE Engine (GTA V)",
            .unity_mono => "Unity (Mono)",
            .unity_il2cpp => "Unity (IL2CPP)",
            .creation => "Creation Engine (Bethesda)",
            .redengine4 => "REDengine 4 (Cyberpunk 2077)",
            .source => "Source Engine",
            .godot => "Godot Engine",
            .unknown => "Unknown / Generic",
        };
    }
};

pub const ModStrategy = struct {
    id: []const u8,
    label: []const u8,
    description: []const u8,
    mod_subdir: []u8,
    deploy_method: model.DeployMethod,
    requires_dll_injection: bool = false,
    launch_hint: ?[]const u8 = null,

    pub fn deinit(self: *ModStrategy, allocator: Allocator) void {
        allocator.free(self.mod_subdir);
        self.* = undefined;
    }
};

pub const EngineDetection = struct {
    engine: EngineKind,
    evidence: []u8,
    strategies: []ModStrategy,

    pub fn deinit(self: *EngineDetection, allocator: Allocator) void {
        allocator.free(self.evidence);
        for (self.strategies) |*s| s.deinit(allocator);
        allocator.free(self.strategies);
        self.* = undefined;
    }
};

/// Inspects a game installation directory to identify its game engine and valid modding strategies.
pub fn detectGameEngine(io: Io, allocator: Allocator, install_dir: []const u8) !EngineDetection {
    // 1. RAGE Engine / GTA V (requires DLL/ASI injection via dinput8.dll + ScriptHookV)
    if (hasAnyFile(io, allocator, install_dir, &.{ "GTA5.exe", "GTA5_Enhanced.exe", "PlayGTAV.exe", "x64a.rpf" })) {
        return .{
            .engine = .rage_gtav,
            .evidence = try allocator.dupe(u8, "Detected GTA V RAGE executable / x64a.rpf"),
            .strategies = try allocator.dupe(ModStrategy, &.{
                .{
                    .id = "gtav-asi-dll",
                    .label = "ASI / DLL Injection (ScriptHookV + dinput8.dll)",
                    .description = "Deploys DLL/ASI mods to game root; requires Proton WINEDLLOVERRIDES for dinput8.dll injection.",
                    .mod_subdir = try allocator.dupe(u8, ""),
                    .deploy_method = .copy,
                    .requires_dll_injection = true,
                    .launch_hint = "WINEDLLOVERRIDES=\"dinput8=n,b\" %command%",
                },
                .{
                    .id = "gtav-rpf-mods",
                    .label = "OpenIV mods/ Folder (.rpf overrides)",
                    .description = "Deploys modified RPF/update archives inside the isolated mods/ directory.",
                    .mod_subdir = try allocator.dupe(u8, "mods"),
                    .deploy_method = .symlink,
                    .requires_dll_injection = false,
                    .launch_hint = "WINEDLLOVERRIDES=\"dinput8=n,b\" %command%",
                },
            }),
        };
    }

    // 2. REDengine 4 (Cyberpunk 2077)
    if (hasAnyFile(io, allocator, install_dir, &.{ "bin/x64/Cyberpunk2077.exe", "archive/pc/content" })) {
        return .{
            .engine = .redengine4,
            .evidence = try allocator.dupe(u8, "Detected Cyberpunk 2077 / REDengine 4 layout"),
            .strategies = try allocator.dupe(ModStrategy, &.{
                .{
                    .id = "redengine-full",
                    .label = "Archive + RED4ext / CET (game root)",
                    .description = "Supports archive/pc/mod, r6/scripts, and RED4ext/Cyber Engine Tweaks.",
                    .mod_subdir = try allocator.dupe(u8, ""),
                    .deploy_method = .symlink,
                    .launch_hint = "WINEDLLOVERRIDES=\"winmm,version=n,b\" %command%",
                },
                .{
                    .id = "redengine-archive-only",
                    .label = "Pure .archive Mods Only (archive/pc/mod)",
                    .description = "Lightweight archive-only modding without script extenders.",
                    .mod_subdir = try allocator.dupe(u8, "archive/pc/mod"),
                    .deploy_method = .symlink,
                },
            }),
        };
    }

    // 3. Unreal Engine 4 / 5: cooked Content/Paks OR loose Engine/Binaries + <Project>/Content (+ optional Mods/)
    if (try findUnrealProjectDir(io, allocator, install_dir)) |ue| {
        defer allocator.free(ue.project_name);

        var strats: std.ArrayList(ModStrategy) = .empty;
        errdefer {
            for (strats.items) |*s| s.deinit(allocator);
            strats.deinit(allocator);
        }

        if (ue.has_mods_dir) {
            try strats.append(allocator, .{
                .id = "unreal-mods",
                .label = "Native Unreal Mods/ Folder (Mod Kit / UGC plugins)",
                .description = "Deploys mod packages directly into the game's native Unreal Mods/ folder.",
                .mod_subdir = try std.fmt.allocPrint(allocator, "{s}/Mods", .{ue.project_name}),
                .deploy_method = .symlink,
            });
        }

        try strats.append(allocator, .{
            .id = "unreal-pak",
            .label = "Pak Modding (~mods folder, .pak/.ucas/.utoc only)",
            .description = "Clean Unreal pak mounting inside Content/Paks/~mods (no DLL injection needed).",
            .mod_subdir = try std.fmt.allocPrint(allocator, "{s}/Content/Paks/~mods", .{ue.project_name}),
            .deploy_method = .symlink,
        });

        try strats.append(allocator, .{
            .id = "ue4ss",
            .label = "UE4SS Lua / Blueprint Mod Loader",
            .description = "Deploys UE4SS script mods to Binaries/Win64/Mods (requires UE4SS installed).",
            .mod_subdir = try std.fmt.allocPrint(allocator, "{s}/Binaries/Win64/Mods", .{ue.project_name}),
            .deploy_method = .symlink,
            .launch_hint = "WINEDLLOVERRIDES=\"dwmapi=n,b\" %command%",
        });

        const evidence = if (ue.has_paks_dir)
            try std.fmt.allocPrint(allocator, "Detected {s}/Content/Paks ({s})", .{
                ue.project_name,
                if (ue.is_ue5) "IoStore .ucas/.utoc -> UE5" else "standard .pak -> UE4",
            })
        else if (ue.has_mods_dir)
            try std.fmt.allocPrint(allocator, "Detected Unreal Engine layout ({s}/Content + {s}/Mods)", .{
                ue.project_name, ue.project_name,
            })
        else
            try std.fmt.allocPrint(allocator, "Detected Unreal Engine layout (Engine/ + {s}/Content)", .{
                ue.project_name,
            });

        return .{
            .engine = if (ue.is_ue5) .unreal5 else .unreal4,
            .evidence = evidence,
            .strategies = try strats.toOwnedSlice(allocator),
        };
    }

    // 4. Unity (Mono vs IL2CPP)
    if (try detectUnity(io, allocator, install_dir)) |unity_kind| {
        return .{
            .engine = unity_kind,
            .evidence = try allocator.dupe(u8, if (unity_kind == .unity_il2cpp)
                "Detected UnityPlayer + GameAssembly/il2cpp_data (IL2CPP)"
            else
                "Detected UnityPlayer + *_Data/Managed (Mono)"),
            .strategies = try allocator.dupe(ModStrategy, &.{
                .{
                    .id = "bepinex",
                    .label = "BepInEx Plugins (BepInEx/plugins)",
                    .description = "Standard Unity mod loader for Mono & IL2CPP games (compatible with Thunderstore packs).",
                    .mod_subdir = try allocator.dupe(u8, "BepInEx/plugins"),
                    .deploy_method = .symlink,
                    .launch_hint = "WINEDLLOVERRIDES=\"winhttp=n,b\" %command%",
                },
                .{
                    .id = "melonloader",
                    .label = "MelonLoader (Mods/)",
                    .description = "Alternative Unity mod loader deploying DLL mods to Mods/.",
                    .mod_subdir = try allocator.dupe(u8, "Mods"),
                    .deploy_method = .symlink,
                    .launch_hint = "WINEDLLOVERRIDES=\"version=n,b\" %command%",
                },
            }),
        };
    }

    // 5. Creation Engine (Skyrim / Fallout / Starfield)
    if (hasAnyFile(io, allocator, install_dir, &.{
        "SkyrimSE.exe",
        "Fallout4.exe",
        "Starfield.exe",
        "Data/Skyrim.esm",
        "Data/Fallout4.esm",
        "Data/Starfield.esm",
    })) {
        return .{
            .engine = .creation,
            .evidence = try allocator.dupe(u8, "Detected Creation Engine executable / Data/*.esm"),
            .strategies = try allocator.dupe(ModStrategy, &.{
                .{
                    .id = "creation-data",
                    .label = "Standard Data/ Folder (ESP/ESM/BSA/Loose files)",
                    .description = "Deploys plugins, textures, meshes, and scripts into Data/.",
                    .mod_subdir = try allocator.dupe(u8, "Data"),
                    .deploy_method = .symlink,
                },
                .{
                    .id = "creation-root",
                    .label = "Game Root (SKSE/F4SE & ENB files)",
                    .description = "Deploys directly to game root for script extenders and root plugins.",
                    .mod_subdir = try allocator.dupe(u8, ""),
                    .deploy_method = .symlink,
                },
            }),
        };
    }

    // 6. Source Engine
    if (hasAnyFile(io, allocator, install_dir, &.{ "hl2_linux", "hl2.exe", "bin/engine.so", "game/bin" })) {
        return .{
            .engine = .source,
            .evidence = try allocator.dupe(u8, "Detected Source Engine binaries"),
            .strategies = try allocator.dupe(ModStrategy, &.{
                .{
                    .id = "source-custom",
                    .label = "Source custom/ VPK & Loose Files",
                    .description = "Deploys .vpk and override assets into custom/.",
                    .mod_subdir = try allocator.dupe(u8, "custom"),
                    .deploy_method = .symlink,
                },
            }),
        };
    }

    // 7. Godot Engine (*.pck at root)
    if (hasExtensionInDir(io, install_dir, ".pck")) {
        return .{
            .engine = .godot,
            .evidence = try allocator.dupe(u8, "Detected Godot .pck resource archive"),
            .strategies = try allocator.dupe(ModStrategy, &.{
                .{
                    .id = "godot-mods",
                    .label = "Godot mods/ Folder (.pck / zip mods)",
                    .description = "Deploys mod archives into mods/.",
                    .mod_subdir = try allocator.dupe(u8, "mods"),
                    .deploy_method = .symlink,
                },
            }),
        };
    }

    // Fallback: Generic
    return .{
        .engine = .unknown,
        .evidence = try allocator.dupe(u8, "No specific engine signature matched"),
        .strategies = try allocator.dupe(ModStrategy, &.{
            .{
                .id = "generic-root",
                .label = "Game Root Directory (symlink)",
                .description = "Deploys mod files directly relative to the game install root.",
                .mod_subdir = try allocator.dupe(u8, ""),
                .deploy_method = .symlink,
            },
            .{
                .id = "generic-mods",
                .label = "Mods/ Subdirectory (symlink)",
                .description = "Deploys mod files inside a Mods/ subfolder.",
                .mod_subdir = try allocator.dupe(u8, "Mods"),
                .deploy_method = .symlink,
            },
        }),
    };
}

const UnrealHit = struct {
    project_name: []u8,
    is_ue5: bool,
    has_paks_dir: bool,
    has_mods_dir: bool,
};

fn findUnrealProjectDir(io: Io, allocator: Allocator, install_dir: []const u8) !?UnrealHit {
    const has_engine_dir = hasAnyFile(io, allocator, install_dir, &.{
        "Engine/Binaries",
        "Engine/Content",
        "Engine/Config",
    });

    var dir = store_mod.openDirPath(io, install_dir, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var loose_candidate: ?UnrealHit = null;
    errdefer if (loose_candidate) |c| allocator.free(c.project_name);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (std.mem.eql(u8, entry.name, "Engine")) continue;

        const proj_dir = try std.fs.path.join(allocator, &.{ install_dir, entry.name });
        defer allocator.free(proj_dir);

        const paks_path = try std.fs.path.join(allocator, &.{ proj_dir, "Content", "Paks" });
        defer allocator.free(paks_path);

        const mods_path = try std.fs.path.join(allocator, &.{ proj_dir, "Mods" });
        defer allocator.free(mods_path);
        const has_mods = store_mod.pathExists(io, mods_path);

        if (store_mod.pathExists(io, paks_path)) {
            if (loose_candidate) |c| allocator.free(c.project_name);
            const has_iostore = hasExtensionInDir(io, paks_path, ".utoc") or hasExtensionInDir(io, paks_path, ".ucas");
            return .{
                .project_name = try allocator.dupe(u8, entry.name),
                .is_ue5 = has_iostore,
                .has_paks_dir = true,
                .has_mods_dir = has_mods,
            };
        }

        // Loose / unpacked Unreal Engine install (e.g. Engine/ + <Project>/Content + *.uproject or Mods/)
        const content_path = try std.fs.path.join(allocator, &.{ proj_dir, "Content" });
        defer allocator.free(content_path);
        const has_uproject = hasExtensionInDir(io, proj_dir, ".uproject");

        if (loose_candidate == null and store_mod.pathExists(io, content_path) and (has_engine_dir or has_uproject)) {
            const is_ue5 = hasAnyFile(io, allocator, install_dir, &.{"Engine/GlobalShaderCache-PCD3D_SM6.bin"});
            loose_candidate = .{
                .project_name = try allocator.dupe(u8, entry.name),
                .is_ue5 = is_ue5,
                .has_paks_dir = false,
                .has_mods_dir = has_mods,
            };
        }
    }
    return loose_candidate;
}

fn detectUnity(io: Io, allocator: Allocator, install_dir: []const u8) !?EngineKind {
    const has_player = hasAnyFile(io, allocator, install_dir, &.{
        "UnityPlayer.dll",
        "UnityPlayer.so",
        "UnityCrashHandler64.exe",
        "GameAssembly.dll",
    });

    var dir = store_mod.openDirPath(io, install_dir, .{ .iterate = true }) catch return null;
    defer dir.close(io);

    var found_data = false;
    var is_il2cpp = hasAnyFile(io, allocator, install_dir, &.{"GameAssembly.dll"});

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (std.mem.endsWith(u8, entry.name, "_Data")) {
            found_data = true;
            const il2cpp_path = try std.fs.path.join(allocator, &.{ install_dir, entry.name, "il2cpp_data" });
            defer allocator.free(il2cpp_path);
            if (store_mod.pathExists(io, il2cpp_path)) is_il2cpp = true;
        }
    }

    if (has_player or found_data) {
        return if (is_il2cpp) .unity_il2cpp else .unity_mono;
    }
    return null;
}

fn hasAnyFile(io: Io, allocator: Allocator, root: []const u8, candidates: []const []const u8) bool {
    for (candidates) |rel| {
        const full = std.fs.path.join(allocator, &.{ root, rel }) catch continue;
        defer allocator.free(full);
        if (store_mod.pathExists(io, full)) return true;
    }
    return false;
}

fn hasExtensionInDir(io: Io, dir_path: []const u8, ext: []const u8) bool {
    var dir = store_mod.openDirPath(io, dir_path, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.endsWith(u8, entry.name, ext)) return true;
    }
    return false;
}

test "detectGameEngine identifies Unreal 4, Unreal 5, GTA V DLL injection, and Unity" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &path_buf);
    const base = path_buf[0..base_len];

    // 1. Unreal Engine 4
    try tmp.dir.createDirPath(io, "ue4game/MyGame/Content/Paks");
    try tmp.dir.writeFile(io, .{ .sub_path = "ue4game/MyGame/Content/Paks/MyGame-WindowsNoEditor.pak", .data = "PAK" });
    const ue4_dir = try std.fs.path.join(gpa, &.{ base, "ue4game" });
    defer gpa.free(ue4_dir);
    var d_ue4 = try detectGameEngine(io, gpa, ue4_dir);
    defer d_ue4.deinit(gpa);
    try std.testing.expectEqual(EngineKind.unreal4, d_ue4.engine);
    try std.testing.expectEqualStrings("MyGame/Content/Paks/~mods", d_ue4.strategies[0].mod_subdir);

    // 2. Unreal Engine 5 (with .utoc IoStore)
    try tmp.dir.createDirPath(io, "ue5game/Pal/Content/Paks");
    try tmp.dir.writeFile(io, .{ .sub_path = "ue5game/Pal/Content/Paks/Pal-Windows.utoc", .data = "UTOC" });
    const ue5_dir = try std.fs.path.join(gpa, &.{ base, "ue5game" });
    defer gpa.free(ue5_dir);
    var d_ue5 = try detectGameEngine(io, gpa, ue5_dir);
    defer d_ue5.deinit(gpa);
    try std.testing.expectEqual(EngineKind.unreal5, d_ue5.engine);

    // 2b. Loose/unpacked Unreal Engine 4 install with native Mods/ folder (e.g. Hello Neighbor)
    try tmp.dir.createDirPath(io, "ue4loose/Engine/Binaries");
    try tmp.dir.createDirPath(io, "ue4loose/Neighbor/Content");
    try tmp.dir.createDirPath(io, "ue4loose/Neighbor/Mods");
    try tmp.dir.writeFile(io, .{ .sub_path = "ue4loose/Neighbor/Neighbor.uproject", .data = "{}" });
    const ue4_loose_dir = try std.fs.path.join(gpa, &.{ base, "ue4loose" });
    defer gpa.free(ue4_loose_dir);
    var d_ue4_loose = try detectGameEngine(io, gpa, ue4_loose_dir);
    defer d_ue4_loose.deinit(gpa);
    try std.testing.expectEqual(EngineKind.unreal4, d_ue4_loose.engine);
    try std.testing.expectEqualStrings("Neighbor/Mods", d_ue4_loose.strategies[0].mod_subdir);

    // 3. GTA V (DLL / ASI injection required!)
    try tmp.dir.createDirPath(io, "gtav");
    try tmp.dir.writeFile(io, .{ .sub_path = "gtav/GTA5.exe", .data = "MZ" });
    const gtav_dir = try std.fs.path.join(gpa, &.{ base, "gtav" });
    defer gpa.free(gtav_dir);
    var d_gta = try detectGameEngine(io, gpa, gtav_dir);
    defer d_gta.deinit(gpa);
    try std.testing.expectEqual(EngineKind.rage_gtav, d_gta.engine);
    try std.testing.expect(d_gta.strategies[0].requires_dll_injection);
    try std.testing.expect(std.mem.find(u8, d_gta.strategies[0].launch_hint.?, "dinput8") != null);

    // 4. Unity Mono
    try tmp.dir.createDirPath(io, "unitygame/Lethal Company_Data/Managed");
    try tmp.dir.writeFile(io, .{ .sub_path = "unitygame/UnityPlayer.dll", .data = "MZ" });
    const unity_dir = try std.fs.path.join(gpa, &.{ base, "unitygame" });
    defer gpa.free(unity_dir);
    var d_unity = try detectGameEngine(io, gpa, unity_dir);
    defer d_unity.deinit(gpa);
    try std.testing.expectEqual(EngineKind.unity_mono, d_unity.engine);
    try std.testing.expectEqualStrings("BepInEx/plugins", d_unity.strategies[0].mod_subdir);
}
