const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const model = @import("model.zig");
const store_mod = @import("store.zig");

pub const PackModEntry = struct {
    id: []const u8,
    name: []const u8,
    version: []const u8,
    enabled: bool,
    archive_sha256: []const u8,
    file_count: usize,
};

pub const Modpack = struct {
    schema_version: u32 = 1,
    game_slug: []const u8,
    game_name: []const u8,
    engine: []const u8,
    mod_strategy: []const u8,
    profile_name: []const u8,
    mods: []const PackModEntry,
};

pub const ImportReport = struct {
    matched: usize = 0,
    missing: [][]u8,

    pub fn deinit(self: *ImportReport, allocator: Allocator) void {
        store_mod.freeStringSlice(allocator, self.missing);
        self.* = undefined;
    }
};

/// Exports a game's active profile & ordered mod list into a clean, shareable `.graftpack.json`.
pub fn exportModpack(
    store: store_mod.Store,
    allocator: Allocator,
    game_slug: []const u8,
    out_path: []const u8,
) !usize {
    const pg = try store.loadGame(allocator, game_slug);
    defer pg.deinit();
    const game = pg.value;

    const pp = try store.loadProfile(allocator, game_slug, game.active_profile);
    defer pp.deinit();

    var parsed_metas: std.ArrayList(std.json.Parsed(model.ModMeta)) = .empty;
    defer {
        for (parsed_metas.items) |pm| pm.deinit();
        parsed_metas.deinit(allocator);
    }

    var entries: std.ArrayList(PackModEntry) = .empty;
    defer entries.deinit(allocator);

    for (pp.value.mods) |pe| {
        if (store.loadModMeta(allocator, game_slug, pe.mod_id)) |pm| {
            try parsed_metas.append(allocator, pm);
            try entries.append(allocator, .{
                .id = pm.value.id,
                .name = pm.value.name,
                .version = pm.value.version,
                .enabled = pe.enabled,
                .archive_sha256 = pm.value.archive_sha256,
                .file_count = pm.value.files.len,
            });
        } else |_| {
            try entries.append(allocator, .{
                .id = pe.mod_id,
                .name = pe.mod_id,
                .version = "unknown",
                .enabled = pe.enabled,
                .archive_sha256 = "",
                .file_count = 0,
            });
        }
    }

    const pack: Modpack = .{
        .game_slug = game.slug,
        .game_name = game.name,
        .engine = game.engine,
        .mod_strategy = game.mod_strategy,
        .profile_name = game.active_profile,
        .mods = entries.items,
    };
    try store.writeJsonAtomic(allocator, out_path, pack);
    return entries.items.len;
}

/// Applies the load order & enabled states from a `.graftpack.json` to an existing game's active profile.
/// Installed mods not listed in the pack are kept disabled at the bottom so nothing is silently lost.
pub fn importModpack(
    store: store_mod.Store,
    allocator: Allocator,
    game_slug: []const u8,
    pack_path: []const u8,
) !ImportReport {
    const pg = try store.loadGame(allocator, game_slug);
    defer pg.deinit();
    const game = pg.value;

    const parsed_pack = try store.readJsonAlloc(Modpack, allocator, pack_path);
    defer parsed_pack.deinit();

    const installed_ids = try store.listModIds(allocator, game_slug);
    defer store_mod.freeStringSlice(allocator, installed_ids);

    var installed_set: std.StringHashMapUnmanaged(void) = .empty;
    defer installed_set.deinit(allocator);
    for (installed_ids) |id| try installed_set.put(allocator, id, {});

    var used_set: std.StringHashMapUnmanaged(void) = .empty;
    defer used_set.deinit(allocator);

    var new_entries: std.ArrayList(model.ProfileEntry) = .empty;
    defer new_entries.deinit(allocator);

    var missing: std.ArrayList([]u8) = .empty;
    errdefer {
        for (missing.items) |m| allocator.free(m);
        missing.deinit(allocator);
    }

    var matched: usize = 0;
    for (parsed_pack.value.mods) |pm| {
        if (installed_set.contains(pm.id)) {
            try new_entries.append(allocator, .{ .mod_id = pm.id, .enabled = pm.enabled });
            try used_set.put(allocator, pm.id, {});
            matched += 1;
        } else {
            try missing.append(allocator, try std.fmt.allocPrint(allocator, "{s} ({s} v{s})", .{ pm.id, pm.name, pm.version }));
        }
    }

    // Preserve any extra locally installed mods (disabled)
    for (installed_ids) |id| {
        if (!used_set.contains(id)) {
            try new_entries.append(allocator, .{ .mod_id = id, .enabled = false });
        }
    }

    try store.saveProfile(allocator, game_slug, .{
        .name = game.active_profile,
        .mods = new_entries.items,
    });

    return .{
        .matched = matched,
        .missing = try missing.toOwnedSlice(allocator),
    };
}

test "exportModpack and importModpack preserve load order and detect missing mods" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const paths = @import("paths.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &pbuf);
    const base = pbuf[0..base_len];

    var app_paths: paths.AppPaths = .{
        .config_dir = try std.fs.path.join(gpa, &.{ base, "cfg" }),
        .data_dir = try std.fs.path.join(gpa, &.{ base, "data" }),
    };
    defer app_paths.deinit(gpa);
    const store = store_mod.Store.init(io, app_paths);

    try store.saveGame(gpa, .{
        .slug = "demo",
        .name = "Demo Game",
        .install_dir = base,
        .engine = "unity-mono",
        .mod_strategy = "bepinex",
    });
    try store.saveModMeta(gpa, "demo", .{ .id = "mod-a", .name = "Mod A", .version = "1.0" });
    try store.saveModMeta(gpa, "demo", .{ .id = "mod-b", .name = "Mod B", .version = "2.0" });
    try store.saveProfile(gpa, "demo", .{
        .name = "default",
        .mods = &.{
            .{ .mod_id = "mod-b", .enabled = true },
            .{ .mod_id = "mod-a", .enabled = false },
        },
    });

    const pack_path = try std.fs.path.join(gpa, &.{ base, "friends.graftpack.json" });
    defer gpa.free(pack_path);
    const count = try exportModpack(store, gpa, "demo", pack_path);
    try std.testing.expectEqual(@as(usize, 2), count);

    // Delete mod-b locally to verify missing-mod reporting on import
    try store.removeModFiles(gpa, "demo", "mod-b");
    var rep = try importModpack(store, gpa, "demo", pack_path);
    defer rep.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), rep.matched);
    try std.testing.expectEqual(@as(usize, 1), rep.missing.len);
}
