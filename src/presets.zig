const std = @import("std");
const model = @import("model.zig");

pub const GamePreset = struct {
    steam_app_id: u32,
    slug: []const u8,
    name: []const u8,
    mod_subdir: []const u8,
    deploy_method: model.DeployMethod = .symlink,
    known_roots: []const []const u8 = &.{},
};

pub const presets = [_]GamePreset{
    .{
        .steam_app_id = 489830,
        .slug = "skyrim-se",
        .name = "Skyrim Special Edition",
        .mod_subdir = "Data",
        .deploy_method = .symlink,
        .known_roots = &.{ "Data", "textures", "meshes", "scripts", "sound", "interface", "SKSE" },
    },
    .{
        .steam_app_id = 377160,
        .slug = "fallout-4",
        .name = "Fallout 4",
        .mod_subdir = "Data",
        .deploy_method = .symlink,
        .known_roots = &.{ "Data", "textures", "meshes", "scripts", "F4SE" },
    },
    .{
        .steam_app_id = 1091500,
        .slug = "cyberpunk-2077",
        .name = "Cyberpunk 2077",
        .mod_subdir = "",
        .deploy_method = .symlink,
        .known_roots = &.{ "archive", "bin", "r6", "red4ext", "mods" },
    },
    .{
        .steam_app_id = 1086940,
        .slug = "baldurs-gate-3",
        .name = "Baldur's Gate 3",
        .mod_subdir = "Data",
        .deploy_method = .symlink,
        .known_roots = &.{ "Data", "Public", "Generated", "Mods" },
    },
    .{
        .steam_app_id = 413150,
        .slug = "stardew-valley",
        .name = "Stardew Valley",
        .mod_subdir = "Mods",
        .deploy_method = .symlink,
        .known_roots = &.{"Mods"},
    },
    .{
        .steam_app_id = 1966720,
        .slug = "lethal-company",
        .name = "Lethal Company",
        .mod_subdir = "BepInEx/plugins",
        .deploy_method = .symlink,
        .known_roots = &.{ "BepInEx", "plugins" },
    },
    .{
        .steam_app_id = 892970,
        .slug = "valheim",
        .name = "Valheim",
        .mod_subdir = "BepInEx/plugins",
        .deploy_method = .symlink,
        .known_roots = &.{ "BepInEx", "plugins" },
    },
};

pub const default_known_roots = [_][]const u8{
    "Data",
    "Mods",
    "mods",
    "BepInEx",
    "plugins",
    "textures",
    "meshes",
    "scripts",
    "archive",
    "r6",
    "bin",
};

pub fn findBySteamAppId(app_id: u32) ?GamePreset {
    for (presets) |preset| {
        if (preset.steam_app_id == app_id) return preset;
    }
    return null;
}

pub fn isKnownModRoot(name: []const u8, mod_subdir: []const u8) bool {
    if (mod_subdir.len > 0) {
        const first_seg = if (std.mem.findScalar(u8, mod_subdir, '/')) |idx|
            mod_subdir[0..idx]
        else
            mod_subdir;
        if (std.ascii.eqlIgnoreCase(name, first_seg)) return true;
    }
    for (default_known_roots) |root| {
        if (std.ascii.eqlIgnoreCase(name, root)) return true;
    }
    return false;
}
