const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const store_mod = @import("store.zig");
const model = @import("model.zig");

pub const EngineKind = enum {
    unreal4,
    unreal5,
    rage_gtav,
    unity_mono,
    unity_il2cpp,
    creation,
    redengine4,
    re_engine,
    fromsoft,
    divinity4,
    frostbite,
    cryengine,
    source,
    source2,
    godot,
    monogame,
    minecraft,
    rpgmaker,
    gamemaker,
    idtech,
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
            .re_engine => "re-engine",
            .fromsoft => "fromsoft",
            .divinity4 => "divinity4",
            .frostbite => "frostbite",
            .cryengine => "cryengine",
            .source => "source",
            .source2 => "source2",
            .godot => "godot",
            .monogame => "monogame",
            .minecraft => "minecraft",
            .rpgmaker => "rpgmaker",
            .gamemaker => "gamemaker",
            .idtech => "idtech",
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
            .re_engine => "RE Engine (Capcom)",
            .fromsoft => "FromSoftware Engine",
            .divinity4 => "Divinity Engine (Larian)",
            .frostbite => "Frostbite Engine (EA)",
            .cryengine => "CryEngine",
            .source => "Source Engine",
            .source2 => "Source 2 Engine",
            .godot => "Godot Engine",
            .monogame => "MonoGame / XNA",
            .minecraft => "Minecraft (Java)",
            .rpgmaker => "RPG Maker (MV/MZ)",
            .gamemaker => "GameMaker",
            .idtech => "id Tech (DOOM)",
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

    // 3. RE Engine (Capcom: RE2/3/4, MH Rise/Wilds, DMC5, DD2, SF6)
    if (hasAnyFile(io, allocator, install_dir, &.{ "re_chunk_000.pak", "re_chunk_000.pak.patch_001.pak", "reframework" })) {
        return .{
            .engine = .re_engine,
            .evidence = try allocator.dupe(u8, "Detected Capcom RE Engine (re_chunk_000.pak)"),
            .strategies = try allocator.dupe(ModStrategy, &.{
                .{
                    .id = "reframework",
                    .label = "REFramework Scripts & Loose Natives (game root)",
                    .description = "Supports REFramework Lua scripts (reframework/autorun) and loose natives/ overrides.",
                    .mod_subdir = try allocator.dupe(u8, ""),
                    .deploy_method = .symlink,
                    .launch_hint = "WINEDLLOVERRIDES=\"dinput8=n,b\" %command%",
                },
                .{
                    .id = "re-natives",
                    .label = "Loose natives/ Asset Mods Only",
                    .description = "Deploys mesh/texture overrides inside natives/ without script hooks.",
                    .mod_subdir = try allocator.dupe(u8, "natives"),
                    .deploy_method = .symlink,
                },
            }),
        };
    }

    // 4. FromSoftware Engine (Elden Ring, Dark Souls III, Sekiro, Armored Core VI)
    if (hasAnyFile(io, allocator, install_dir, &.{
        "eldenring.exe", "Game/eldenring.exe", "sekiro.exe", "DarkSoulsIII.exe", "Game/DarkSoulsIII.exe", "armoredcore6.exe", "Game/armoredcore6.exe", "Data0.bdt", "Game/Data0.bdt",
    })) {
        const prefix: []const u8 = if (hasAnyFile(io, allocator, install_dir, &.{"Game/Data0.bdt"}) or hasAnyFile(io, allocator, install_dir, &.{"Game/eldenring.exe"})) "Game/" else "";
        const me2_sub = try std.fmt.allocPrint(allocator, "{s}ModEngine2/mod", .{prefix});
        errdefer allocator.free(me2_sub);
        const dll_sub = try std.fmt.allocPrint(allocator, "{s}mods", .{prefix});
        errdefer allocator.free(dll_sub);

        return .{
            .engine = .fromsoft,
            .evidence = try allocator.dupe(u8, "Detected FromSoftware executable / Data0.bdt archive"),
            .strategies = try allocator.dupe(ModStrategy, &.{
                .{
                    .id = "modengine2",
                    .label = "ModEngine2 Asset Overrides (offline safe)",
                    .description = "Deploys regulation.bin and loose asset overrides into ModEngine2/mod/ without modifying vanilla .bdt files.",
                    .mod_subdir = me2_sub,
                    .deploy_method = .symlink,
                },
                .{
                    .id = "fromsoft-dll",
                    .label = "DLL Mod Loader (mods/)",
                    .description = "Deploys .dll plugins for Elden Mod Loader / dinput8 hooks.",
                    .mod_subdir = dll_sub,
                    .deploy_method = .copy,
                    .launch_hint = "WINEDLLOVERRIDES=\"dinput8=n,b\" %command%",
                },
            }),
        };
    }

    // 5. Divinity Engine 4 (Baldur's Gate 3, Divinity: Original Sin 2)
    if (hasAnyFile(io, allocator, install_dir, &.{ "bin/bg3.exe", "bin/bg3_dx11.exe", "Data/Gustav.pak", "DefEd/bin/EoCApp.exe" })) {
        return .{
            .engine = .divinity4,
            .evidence = try allocator.dupe(u8, "Detected Larian Divinity Engine (BG3 / DOS2)"),
            .strategies = try allocator.dupe(ModStrategy, &.{
                .{
                    .id = "larian-paks",
                    .label = "Larian .pak Mods & NativeMods",
                    .description = "Stages .pak mods and optional BG3 Script Extender / NativeMods plugins.",
                    .mod_subdir = try allocator.dupe(u8, "Mods"),
                    .deploy_method = .symlink,
                    .launch_hint = "WINEDLLOVERRIDES=\"DWrite=n,b\" %command%",
                },
                .{
                    .id = "larian-data",
                    .label = "Loose Data/ Overrides (Public / Generated)",
                    .description = "Deploys loose texture/UI/script overrides into Data/.",
                    .mod_subdir = try allocator.dupe(u8, "Data"),
                    .deploy_method = .symlink,
                },
            }),
        };
    }

    // 6. Frostbite Engine (EA: Battlefront II, Battlefield, Mass Effect, NFS, Dragon Age)
    if (hasAnyFile(io, allocator, install_dir, &.{ "Data/Win32", "Patch/Win32", "Engine.BuildInfo_Win64_retail" })) {
        return .{
            .engine = .frostbite,
            .evidence = try allocator.dupe(u8, "Detected EA Frostbite Engine (Data/Win32 / Patch/Win32)"),
            .strategies = try allocator.dupe(ModStrategy, &.{
                .{
                    .id = "frostbite-mods",
                    .label = "Frostbite ModData / Mods Folder",
                    .description = "Deploys Frosty .fbmod packages and ModData overrides.",
                    .mod_subdir = try allocator.dupe(u8, "Mods"),
                    .deploy_method = .symlink,
                },
            }),
        };
    }

    // 7. CryEngine (Kingdom Come: Deliverance I/II, Crysis)
    if (hasAnyFile(io, allocator, install_dir, &.{ "Engine/Engine.pak", "Data/GameData.pak", "Bin/Win64/KingdomCome.exe", "Bin/Win64MasterMasterSteamPGO/KingdomCome.exe" })) {
        return .{
            .engine = .cryengine,
            .evidence = try allocator.dupe(u8, "Detected CryEngine (Engine.pak / GameData.pak)"),
            .strategies = try allocator.dupe(ModStrategy, &.{
                .{
                    .id = "cryengine-mods",
                    .label = "CryEngine Mods/ Folder (.pak mods)",
                    .description = "Deploys mod folders and .pak archives into Mods/.",
                    .mod_subdir = try allocator.dupe(u8, "Mods"),
                    .deploy_method = .symlink,
                },
            }),
        };
    }

    // 8. id Tech 6 / 7 (DOOM 2016, DOOM Eternal, Wolfenstein)
    if (hasAnyFile(io, allocator, install_dir, &.{ "DOOMEternalx64vk.exe", "DOOMx64vk.exe", "base/gameresources.resources", "base/packagemapspec.json" })) {
        return .{
            .engine = .idtech,
            .evidence = try allocator.dupe(u8, "Detected id Tech Engine (DOOM / base/gameresources)"),
            .strategies = try allocator.dupe(ModStrategy, &.{
                .{
                    .id = "idtech-mods",
                    .label = "id Tech Mods/ Folder (Mod Injector zips)",
                    .description = "Deploys DOOM / id Tech mod packages into Mods/.",
                    .mod_subdir = try allocator.dupe(u8, "Mods"),
                    .deploy_method = .symlink,
                },
            }),
        };
    }

    // 9. Unreal Engine 4 / 5: cooked Content/Paks OR loose Engine/Binaries + <Project>/Content (+ optional Mods/)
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

    // 10. Unity (Mono vs IL2CPP)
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

    // 11. Creation Engine (Skyrim / Fallout / Starfield)
    if (hasAnyFile(io, allocator, install_dir, &.{
        "SkyrimSE.exe", "Fallout4.exe", "Starfield.exe", "Data/Skyrim.esm", "Data/Fallout4.esm", "Data/Starfield.esm",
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

    // 12. Source 2 Engine (CS2, Half-Life: Alyx, Dota 2, Deadlock)
    if (hasAnyFile(io, allocator, install_dir, &.{
        "game/bin/win64/engine2.dll", "game/bin/linuxsteamrt64/libengine2.so", "game/hlvr/gameinfo.gi", "game/csgo/gameinfo.gi", "game/dota/gameinfo.gi", "game/citadel/gameinfo.gi",
    })) {
        const s2_sub = detectSource2AddonsSubdir(io, allocator, install_dir);
        return .{
            .engine = .source2,
            .evidence = try allocator.dupe(u8, "Detected Valve Source 2 Engine (engine2 / gameinfo.gi)"),
            .strategies = try allocator.dupe(ModStrategy, &.{
                .{
                    .id = "source2-addons",
                    .label = "Source 2 Addons Folder (VPK / Addons)",
                    .description = "Deploys Source 2 addon packs into game/<mod>/addons/.",
                    .mod_subdir = s2_sub,
                    .deploy_method = .symlink,
                },
            }),
        };
    }

    // 13. Source 1 Engine (TF2, GMod, HL2, L4D2, Portal 2)
    if (hasAnyFile(io, allocator, install_dir, &.{ "hl2_linux", "hl2.exe", "bin/engine.so", "gmod.exe", "tf_win64.exe", "left4dead2.exe" })) {
        return .{
            .engine = .source,
            .evidence = try allocator.dupe(u8, "Detected Source Engine binaries"),
            .strategies = try allocator.dupe(ModStrategy, &.{
                .{
                    .id = "source-custom",
                    .label = "Source custom/ or addons/ VPK & Loose Files",
                    .description = "Deploys .vpk and override assets into custom/ or addons/.",
                    .mod_subdir = try allocator.dupe(u8, "custom"),
                    .deploy_method = .symlink,
                },
            }),
        };
    }

    // 14. MonoGame / XNA (Stardew Valley SMAPI, Terraria, Celeste)
    if (hasAnyFile(io, allocator, install_dir, &.{
        "Stardew Valley.dll", "StardewModdingAPI.exe", "StardewModdingAPI", "MonoGame.Framework.dll", "Terraria.exe", "Celeste.exe",
    })) {
        return .{
            .engine = .monogame,
            .evidence = try allocator.dupe(u8, "Detected MonoGame / XNA game (Stardew Valley / Celeste / Terraria)"),
            .strategies = try allocator.dupe(ModStrategy, &.{
                .{
                    .id = "smapi-mods",
                    .label = "Mods/ Folder (SMAPI / Everest / MonoGame Loader)",
                    .description = "Deploys mod folders cleanly into Mods/.",
                    .mod_subdir = try allocator.dupe(u8, "Mods"),
                    .deploy_method = .symlink,
                },
            }),
        };
    }

    // 15. Minecraft (Java / Prism / MultiMC instance)
    if (hasAnyFile(io, allocator, install_dir, &.{ "launcher_profiles.json", "instance.cfg", "mmc-pack.json", "versions" })) {
        return .{
            .engine = .minecraft,
            .evidence = try allocator.dupe(u8, "Detected Minecraft Java instance layout"),
            .strategies = try allocator.dupe(ModStrategy, &.{
                .{
                    .id = "minecraft-mods",
                    .label = "Minecraft mods/ Folder (Fabric / Forge / NeoForge)",
                    .description = "Deploys .jar mods cleanly into mods/.",
                    .mod_subdir = try allocator.dupe(u8, "mods"),
                    .deploy_method = .symlink,
                },
            }),
        };
    }

    // 16. RPG Maker MV / MZ
    if (hasAnyFile(io, allocator, install_dir, &.{ "www/js/rpg_core.js", "js/rmmz_core.js", "www/js/plugins.js", "js/plugins.js" })) {
        const is_mv = hasAnyFile(io, allocator, install_dir, &.{ "www/js/rpg_core.js", "www/js/plugins.js" });
        return .{
            .engine = .rpgmaker,
            .evidence = try allocator.dupe(u8, if (is_mv) "Detected RPG Maker MV (www/js/)" else "Detected RPG Maker MZ (js/)"),
            .strategies = try allocator.dupe(ModStrategy, &.{
                .{
                    .id = "rpgmaker-plugins",
                    .label = "RPG Maker JS Plugins Folder",
                    .description = "Deploys .js plugins into www/js/plugins (MV) or js/plugins (MZ).",
                    .mod_subdir = try allocator.dupe(u8, if (is_mv) "www/js/plugins" else "js/plugins"),
                    .deploy_method = .symlink,
                },
            }),
        };
    }

    // 17. GameMaker (Undertale, Deltarune, Pizza Tower, RoR Returns)
    if (hasAnyFile(io, allocator, install_dir, &.{ "data.win", "game.unx", "assets/game.unx" })) {
        return .{
            .engine = .gamemaker,
            .evidence = try allocator.dupe(u8, "Detected GameMaker data bundle (data.win / game.unx)"),
            .strategies = try allocator.dupe(ModStrategy, &.{
                .{
                    .id = "gamemaker-mods",
                    .label = "GameMaker mods/ Folder (GMML / Patch Mods)",
                    .description = "Deploys mod patches and asset folders into mods/.",
                    .mod_subdir = try allocator.dupe(u8, "mods"),
                    .deploy_method = .symlink,
                },
            }),
        };
    }

    // 18. Godot Engine (*.pck at root)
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

fn detectSource2AddonsSubdir(io: Io, allocator: Allocator, install_dir: []const u8) []u8 {
    const subs = [_][]const u8{ "hlvr", "dota", "csgo", "citadel" };
    for (subs) |s| {
        const probe = std.fs.path.join(allocator, &.{ install_dir, "game", s }) catch continue;
        defer allocator.free(probe);
        if (store_mod.pathExists(io, probe)) {
            return std.fmt.allocPrint(allocator, "game/{s}/addons", .{s}) catch unreachable;
        }
    }
    return allocator.dupe(u8, "game/addons") catch unreachable;
}

const UnrealHit = struct {
    project_name: []u8,
    is_ue5: bool,
    has_paks_dir: bool,
    has_mods_dir: bool,
};

fn findUnrealProjectDir(io: Io, allocator: Allocator, install_dir: []const u8) !?UnrealHit {
    const has_engine_dir = hasAnyFile(io, allocator, install_dir, &.{
        "Engine/Binaries", "Engine/Content", "Engine/Config",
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
        "UnityPlayer.dll", "UnityPlayer.so", "UnityCrashHandler64.exe", "GameAssembly.dll",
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

test "detectGameEngine identifies 12+ engines accurately" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &path_buf);
    const base = path_buf[0..base_len];

    const Case = struct { dir: []const u8, file: []const u8, expected: EngineKind };
    const cases = [_]Case{
        .{ .dir = "ue4", .file = "ue4/Shooter/Content/Paks/base.pak", .expected = .unreal4 },
        .{ .dir = "ue5", .file = "ue5/Pal/Content/Paks/base.utoc", .expected = .unreal5 },
        .{ .dir = "gtav", .file = "gtav/GTA5.exe", .expected = .rage_gtav },
        .{ .dir = "unity", .file = "unity/UnityPlayer.dll", .expected = .unity_mono },
        .{ .dir = "re4", .file = "re4/re_chunk_000.pak", .expected = .re_engine },
        .{ .dir = "elden", .file = "elden/Game/eldenring.exe", .expected = .fromsoft },
        .{ .dir = "bg3", .file = "bg3/bin/bg3.exe", .expected = .divinity4 },
        .{ .dir = "bf2", .file = "bf2/Data/Win32/init.sb", .expected = .frostbite },
        .{ .dir = "kcd", .file = "kcd/Engine/Engine.pak", .expected = .cryengine },
        .{ .dir = "hlvr", .file = "hlvr/game/hlvr/gameinfo.gi", .expected = .source2 },
        .{ .dir = "stardew", .file = "stardew/Stardew Valley.dll", .expected = .monogame },
        .{ .dir = "mc", .file = "mc/launcher_profiles.json", .expected = .minecraft },
        .{ .dir = "rmmz", .file = "rmmz/js/rmmz_core.js", .expected = .rpgmaker },
        .{ .dir = "undertale", .file = "undertale/data.win", .expected = .gamemaker },
        .{ .dir = "doom", .file = "doom/DOOMEternalx64vk.exe", .expected = .idtech },
    };

    for (cases) |c| {
        if (std.fs.path.dirname(c.file)) |parent| try tmp.dir.createDirPath(io, parent);
        try tmp.dir.writeFile(io, .{ .sub_path = c.file, .data = "X" });

        const abs = try std.fs.path.join(gpa, &.{ base, c.dir });
        defer gpa.free(abs);
        var det = try detectGameEngine(io, gpa, abs);
        defer det.deinit(gpa);
        try std.testing.expectEqual(c.expected, det.engine);
    }
}
