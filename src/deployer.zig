const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = std.Io.Dir;
const model = @import("model.zig");
const paths = @import("paths.zig");
const planner = @import("planner.zig");
const store_mod = @import("store.zig");

pub const DeploySummary = struct {
    deployed: usize = 0,
    removed: usize = 0,
    restored: usize = 0,
    backed_up: usize = 0,
    unchanged: usize = 0,
};

pub fn deployProfile(
    store: store_mod.Store,
    allocator: Allocator,
    game: model.Game,
    profile: model.Profile,
    mods_by_id: *const std.StringHashMapUnmanaged(model.ModMeta),
) !DeploySummary {
    const io = store.io;
    const prev_parsed = try store.loadManifest(allocator, game.slug);
    defer if (prev_parsed) |p| p.deinit();

    const prev_manifest: ?model.DeploymentManifest = if (prev_parsed) |p| p.value else null;

    var plan = try planner.computeDeployPlan(allocator, game.deploy_method, profile, mods_by_id, prev_manifest);
    defer plan.deinit(allocator);

    const target_root = try game.targetRoot(allocator);
    defer allocator.free(target_root);
    try paths.ensureDirPath(io, target_root);

    const backups_root = try store.app_paths.backupsDir(allocator, game.slug);
    defer allocator.free(backups_root);
    try paths.ensureDirPath(io, backups_root);

    // Track current manifest entries so we preserve existing backup_rel_path references.
    var prev_map: std.StringHashMapUnmanaged(model.DeployedEntry) = .empty;
    defer prev_map.deinit(allocator);
    if (prev_manifest) |m| {
        for (m.entries) |e| {
            try prev_map.put(allocator, e.rel_path, e);
        }
    }

    var summary: DeploySummary = .{
        .unchanged = plan.unchanged_count,
    };

    // 1. Remove stale managed files & prune empty parent dirs
    for (plan.remove_managed) |rel| {
        const dest = try std.fs.path.join(allocator, &.{ target_root, rel });
        defer allocator.free(dest);
        store_mod.deleteFilePath(io, dest) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        summary.removed += 1;
        pruneEmptyParents(io, target_root, rel);
    }

    // 2. Restore vanilla backups for removed files
    for (plan.restore_backups) |act| {
        const backup_abs = try std.fs.path.join(allocator, &.{ backups_root, act.backup_rel_path });
        defer allocator.free(backup_abs);
        const dest_abs = try std.fs.path.join(allocator, &.{ target_root, act.rel_path });
        defer allocator.free(dest_abs);

        if (store_mod.pathExists(io, backup_abs)) {
            if (std.fs.path.dirname(dest_abs)) |parent| {
                try paths.ensureDirPath(io, parent);
            }
            try moveOrCopyFile(io, backup_abs, dest_abs);
            pruneEmptyParents(io, backups_root, act.backup_rel_path);
            summary.restored += 1;
        }
    }

    // 3. Deploy new/updated winning mod files (backing up unmanaged vanilla files first)
    var new_backups: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer new_backups.deinit(allocator);

    for (plan.deploy_files) |item| {
        const dest_abs = try std.fs.path.join(allocator, &.{ target_root, item.rel_path });
        defer allocator.free(dest_abs);

        if (std.fs.path.dirname(dest_abs)) |parent| {
            try paths.ensureDirPath(io, parent);
        }

        const was_managed = prev_map.contains(item.rel_path);
        if (was_managed) {
            // Remove previous managed file/symlink before placing the new winner
            store_mod.deleteFilePath(io, dest_abs) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        } else if (pathExistsOrSymlink(io, dest_abs)) {
            // Unmanaged pre-existing vanilla file: back it up safely before overwriting!
            const backup_abs = try std.fs.path.join(allocator, &.{ backups_root, item.rel_path });
            defer allocator.free(backup_abs);
            if (!store_mod.pathExists(io, backup_abs)) {
                if (std.fs.path.dirname(backup_abs)) |bparent| {
                    try paths.ensureDirPath(io, bparent);
                }
                try moveOrCopyFile(io, dest_abs, backup_abs);
                summary.backed_up += 1;
            } else {
                store_mod.deleteFilePath(io, dest_abs) catch {};
            }
            try new_backups.put(allocator, item.rel_path, item.rel_path);
        }

        const mod_files_root = try store.app_paths.modFilesDir(allocator, game.slug, item.mod_id);
        defer allocator.free(mod_files_root);
        const src_abs = try std.fs.path.join(allocator, &.{ mod_files_root, item.rel_path });
        defer allocator.free(src_abs);

        try placeFile(io, src_abs, dest_abs, game.deploy_method);
        summary.deployed += 1;
    }

    // 4. Rebuild & atomically persist active manifest
    var desired: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    defer desired.deinit(allocator);
    for (profile.mods) |entry| {
        if (!entry.enabled) continue;
        const meta = mods_by_id.get(entry.mod_id) orelse continue;
        for (meta.files) |file| {
            try desired.put(allocator, file.rel_path, entry.mod_id);
        }
    }

    var manifest_entries: std.ArrayList(model.DeployedEntry) = .empty;
    defer manifest_entries.deinit(allocator);

    var dit = desired.iterator();
    while (dit.next()) |entry| {
        const rel = entry.key_ptr.*;
        const winner = entry.value_ptr.*;
        const backup_ref: ?[]const u8 = if (new_backups.get(rel)) |b|
            b
        else if (prev_map.get(rel)) |prev|
            prev.backup_rel_path
        else
            null;

        try manifest_entries.append(allocator, .{
            .rel_path = rel,
            .mod_id = winner,
            .method = game.deploy_method,
            .backup_rel_path = backup_ref,
        });
    }

    try store.saveManifest(allocator, game.slug, .{
        .profile_name = profile.name,
        .entries = manifest_entries.items,
    });

    return summary;
}

pub fn purgeGame(store: store_mod.Store, allocator: Allocator, game: model.Game) !DeploySummary {
    const empty_profile: model.Profile = .{
        .name = "",
        .mods = &.{},
    };
    var empty_mods: std.StringHashMapUnmanaged(model.ModMeta) = .empty;
    defer empty_mods.deinit(allocator);

    return deployProfile(store, allocator, game, empty_profile, &empty_mods);
}

fn placeFile(io: Io, src_abs: []const u8, dest_abs: []const u8, method: model.DeployMethod) !void {
    switch (method) {
        .symlink => {
            try Dir.symLinkAbsolute(io, src_abs, dest_abs, .{});
        },
        .hardlink => {
            var root = try Dir.openDirAbsolute(io, "/", .{});
            defer root.close(io);
            const src_rel = std.mem.trimStart(u8, src_abs, "/");
            const dest_rel = std.mem.trimStart(u8, dest_abs, "/");
            root.hardLink(src_rel, root, dest_rel, io, .{}) catch |err| switch (err) {
                error.CrossDevice => {
                    // Graceful fallback if staging and game library sit on different filesystems
                    try Dir.copyFileAbsolute(src_abs, dest_abs, io, .{});
                },
                else => return err,
            };
        },
        .copy => {
            try Dir.copyFileAbsolute(src_abs, dest_abs, io, .{});
        },
    }
}

fn moveOrCopyFile(io: Io, src_abs: []const u8, dest_abs: []const u8) !void {
    Dir.renameAbsolute(src_abs, dest_abs, io) catch |err| switch (err) {
        error.CrossDevice => {
            try Dir.copyFileAbsolute(src_abs, dest_abs, io, .{});
            try Dir.deleteFileAbsolute(io, src_abs);
        },
        else => return err,
    };
}

fn pathExistsOrSymlink(io: Io, abs_path: []const u8) bool {
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (Dir.readLinkAbsolute(io, abs_path, &link_buf)) |_| {
        return true;
    } else |_| {}
    return store_mod.pathExists(io, abs_path);
}

fn pruneEmptyParents(io: Io, stop_root: []const u8, rel_file_path: []const u8) void {
    var cur = std.fs.path.dirname(rel_file_path) orelse return;
    while (cur.len > 0) {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const full = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ stop_root, cur }) catch return;
        Dir.deleteDirAbsolute(io, full) catch return;
        cur = std.fs.path.dirname(cur) orelse return;
    }
}

test "end-to-end deploy, conflict reorder, vanilla backup, and purge" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const archive = @import("archive.zig");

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

    // Create mock game directory with a vanilla file that mods will override
    const game_dir = try std.fs.path.join(gpa, &.{ base, "mock-game" });
    defer gpa.free(game_dir);
    try tmp.dir.createDirPath(io, "mock-game/Data");
    try tmp.dir.writeFile(io, .{ .sub_path = "mock-game/Data/config.ini", .data = "VANILLA_CFG" });
    try tmp.dir.writeFile(io, .{ .sub_path = "mock-game/Data/vanilla.dat", .data = "UNTOUCHED" });

    const game: model.Game = .{
        .slug = "test-game",
        .name = "Test Game",
        .install_dir = game_dir,
        .mod_subdir = "Data",
        .deploy_method = .symlink,
        .active_profile = "default",
    };
    try store.saveGame(gpa, game);

    // Build two conflicting zip mods
    const zip_a = try std.fs.path.join(gpa, &.{ base, "mod-a.zip" });
    defer gpa.free(zip_a);
    try archive.writeTestZip(io, gpa, zip_a, &.{
        .{ .name = "config.ini", .data = "MOD_A_CFG" },
        .{ .name = "sub/a.txt", .data = "A_ONLY" },
    });

    const zip_b = try std.fs.path.join(gpa, &.{ base, "mod-b.zip" });
    defer gpa.free(zip_b);
    try archive.writeTestZip(io, gpa, zip_b, &.{
        .{ .name = "config.ini", .data = "MOD_B_CFG" },
        .{ .name = "sub/b.txt", .data = "B_ONLY" },
    });

    // Stage both mods
    const files_a_dir = try app_paths.modFilesDir(gpa, "test-game", "mod-a");
    defer gpa.free(files_a_dir);
    var res_a = try archive.extractAndIndex(io, gpa, zip_a, files_a_dir, "Data");
    defer res_a.deinit(gpa);

    const files_b_dir = try app_paths.modFilesDir(gpa, "test-game", "mod-b");
    defer gpa.free(files_b_dir);
    var res_b = try archive.extractAndIndex(io, gpa, zip_b, files_b_dir, "Data");
    defer res_b.deinit(gpa);

    var mod_a_files: std.ArrayList(model.ModFile) = .empty;
    defer mod_a_files.deinit(gpa);
    for (res_a.files) |*f| try mod_a_files.append(gpa, .{ .rel_path = f.rel_path, .size = f.size, .sha256 = &f.sha256 });

    var mod_b_files: std.ArrayList(model.ModFile) = .empty;
    defer mod_b_files.deinit(gpa);
    for (res_b.files) |*f| try mod_b_files.append(gpa, .{ .rel_path = f.rel_path, .size = f.size, .sha256 = &f.sha256 });

    var mods_map: std.StringHashMapUnmanaged(model.ModMeta) = .empty;
    defer mods_map.deinit(gpa);
    try mods_map.put(gpa, "mod-a", .{ .id = "mod-a", .name = "Mod A", .files = mod_a_files.items });
    try mods_map.put(gpa, "mod-b", .{ .id = "mod-b", .name = "Mod B", .files = mod_b_files.items });

    // Deploy with [mod-a, mod-b] -> mod-b wins config.ini
    const sum1 = try deployProfile(store, gpa, game, .{
        .name = "default",
        .mods = &.{
            .{ .mod_id = "mod-a", .enabled = true },
            .{ .mod_id = "mod-b", .enabled = true },
        },
    }, &mods_map);
    try std.testing.expectEqual(@as(usize, 3), sum1.deployed);
    try std.testing.expectEqual(@as(usize, 1), sum1.backed_up);

    const cfg_path = try std.fs.path.join(gpa, &.{ game_dir, "Data", "config.ini" });
    defer gpa.free(cfg_path);
    const content1 = try store_mod.readFilePathAlloc(io, gpa, cfg_path);
    defer gpa.free(content1);
    try std.testing.expectEqualStrings("MOD_B_CFG", content1);

    // Reorder to [mod-b, mod-a] -> mod-a wins config.ini
    const sum2 = try deployProfile(store, gpa, game, .{
        .name = "default",
        .mods = &.{
            .{ .mod_id = "mod-b", .enabled = true },
            .{ .mod_id = "mod-a", .enabled = true },
        },
    }, &mods_map);
    try std.testing.expectEqual(@as(usize, 1), sum2.deployed);
    try std.testing.expectEqual(@as(usize, 2), sum2.unchanged);

    const content2 = try store_mod.readFilePathAlloc(io, gpa, cfg_path);
    defer gpa.free(content2);
    try std.testing.expectEqualStrings("MOD_A_CFG", content2);

    // Purge -> vanilla config.ini restored byte-for-byte, mod dirs cleaned
    const sum3 = try purgeGame(store, gpa, game);
    try std.testing.expectEqual(@as(usize, 3), sum3.removed);
    try std.testing.expectEqual(@as(usize, 1), sum3.restored);

    const restored = try store_mod.readFilePathAlloc(io, gpa, cfg_path);
    defer gpa.free(restored);
    try std.testing.expectEqualStrings("VANILLA_CFG", restored);

    const sub_dir = try std.fs.path.join(gpa, &.{ game_dir, "Data", "sub" });
    defer gpa.free(sub_dir);
    try std.testing.expect(!store_mod.pathExists(io, sub_dir));
}
