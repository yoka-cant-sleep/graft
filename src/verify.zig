const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = std.Io.Dir;
const model = @import("model.zig");
const store_mod = @import("store.zig");
const archive = @import("archive.zig");

pub const IssueKind = enum {
    missing,
    broken_symlink,
    wrong_target,
    hash_mismatch,

    pub fn label(self: IssueKind) []const u8 {
        return switch (self) {
            .missing => "MISSING",
            .broken_symlink => "BROKEN_SYMLINK",
            .wrong_target => "WRONG_TARGET",
            .hash_mismatch => "MODIFIED",
        };
    }
};

pub const VerifyIssue = struct {
    rel_path: []u8,
    mod_id: []u8,
    kind: IssueKind,

    pub fn deinit(self: *VerifyIssue, allocator: Allocator) void {
        allocator.free(self.rel_path);
        allocator.free(self.mod_id);
        self.* = undefined;
    }
};

pub const VerifyReport = struct {
    checked: usize = 0,
    ok: usize = 0,
    issues: []VerifyIssue = &.{},

    pub fn deinit(self: *VerifyReport, allocator: Allocator) void {
        for (self.issues) |*i| i.deinit(allocator);
        if (self.issues.len > 0) allocator.free(self.issues);
        self.* = undefined;
    }

    pub fn isHealthy(self: VerifyReport) bool {
        return self.issues.len == 0;
    }
};

/// Audits every file in the game's active `manifest.json` against the game directory on disk.
pub fn verifyDeployment(
    store: store_mod.Store,
    allocator: Allocator,
    game: model.Game,
) !VerifyReport {
    const io = store.io;
    const mp = (try store.loadManifest(allocator, game.slug)) orelse {
        return .{ .checked = 0, .ok = 0, .issues = &.{} };
    };
    defer mp.deinit();

    const target_root = try game.targetRoot(allocator);
    defer allocator.free(target_root);

    var issues: std.ArrayList(VerifyIssue) = .empty;
    errdefer {
        for (issues.items) |*i| i.deinit(allocator);
        issues.deinit(allocator);
    }

    var ok_count: usize = 0;

    for (mp.value.entries) |entry| {
        const dest_abs = try std.fs.path.join(allocator, &.{ target_root, entry.rel_path });
        defer allocator.free(dest_abs);

        const mod_files_root = try store.app_paths.modFilesDir(allocator, game.slug, entry.mod_id);
        defer allocator.free(mod_files_root);
        const expected_src = try std.fs.path.join(allocator, &.{ mod_files_root, entry.rel_path });
        defer allocator.free(expected_src);

        if (entry.method == .symlink) {
            var link_buf: [std.fs.max_path_bytes]u8 = undefined;
            const link_len = Dir.readLinkAbsolute(io, dest_abs, &link_buf) catch {
                try issues.append(allocator, .{
                    .rel_path = try allocator.dupe(u8, entry.rel_path),
                    .mod_id = try allocator.dupe(u8, entry.mod_id),
                    .kind = if (store_mod.pathExists(io, dest_abs)) .wrong_target else .missing,
                });
                continue;
            };
            const actual_target = link_buf[0..link_len];
            if (!std.mem.eql(u8, actual_target, expected_src)) {
                try issues.append(allocator, .{
                    .rel_path = try allocator.dupe(u8, entry.rel_path),
                    .mod_id = try allocator.dupe(u8, entry.mod_id),
                    .kind = .wrong_target,
                });
                continue;
            }
            if (!store_mod.pathExists(io, actual_target)) {
                try issues.append(allocator, .{
                    .rel_path = try allocator.dupe(u8, entry.rel_path),
                    .mod_id = try allocator.dupe(u8, entry.mod_id),
                    .kind = .broken_symlink,
                });
                continue;
            }
            ok_count += 1;
        } else {
            if (!store_mod.pathExists(io, dest_abs)) {
                try issues.append(allocator, .{
                    .rel_path = try allocator.dupe(u8, entry.rel_path),
                    .mod_id = try allocator.dupe(u8, entry.mod_id),
                    .kind = .missing,
                });
                continue;
            }
            const actual_sha = archive.sha256FileHex(io, dest_abs) catch {
                try issues.append(allocator, .{
                    .rel_path = try allocator.dupe(u8, entry.rel_path),
                    .mod_id = try allocator.dupe(u8, entry.mod_id),
                    .kind = .missing,
                });
                continue;
            };
            const expected_sha = archive.sha256FileHex(io, expected_src) catch {
                try issues.append(allocator, .{
                    .rel_path = try allocator.dupe(u8, entry.rel_path),
                    .mod_id = try allocator.dupe(u8, entry.mod_id),
                    .kind = .hash_mismatch,
                });
                continue;
            };
            if (!std.mem.eql(u8, &actual_sha, &expected_sha)) {
                try issues.append(allocator, .{
                    .rel_path = try allocator.dupe(u8, entry.rel_path),
                    .mod_id = try allocator.dupe(u8, entry.mod_id),
                    .kind = .hash_mismatch,
                });
                continue;
            }
            ok_count += 1;
        }
    }

    return .{
        .checked = mp.value.entries.len,
        .ok = ok_count,
        .issues = try issues.toOwnedSlice(allocator),
    };
}

test "verifyDeployment detects missing and tampered deployed files" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const paths = @import("paths.zig");
    const deployer = @import("deployer.zig");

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

    const game_dir = try std.fs.path.join(gpa, &.{ base, "game" });
    defer gpa.free(game_dir);
    try tmp.dir.createDirPath(io, "game/Data");

    const game: model.Game = .{
        .slug = "verify-test",
        .name = "Verify Test",
        .install_dir = game_dir,
        .mod_subdir = "Data",
        .deploy_method = .copy,
    };
    try store.saveGame(gpa, game);

    const zip_path = try std.fs.path.join(gpa, &.{ base, "m.zip" });
    defer gpa.free(zip_path);
    try archive.writeTestZip(io, gpa, zip_path, &.{
        .{ .name = "plugin.txt", .data = "ORIGINAL_MOD" },
    });

    const fdir = try app_paths.modFilesDir(gpa, "verify-test", "mod1");
    defer gpa.free(fdir);
    var res = try archive.extractAndIndex(io, gpa, zip_path, fdir, "Data");
    defer res.deinit(gpa);

    var mfiles: std.ArrayList(model.ModFile) = .empty;
    defer mfiles.deinit(gpa);
    for (res.files) |*f| try mfiles.append(gpa, .{ .rel_path = f.rel_path, .size = f.size, .sha256 = &f.sha256 });

    var mmap: std.StringHashMapUnmanaged(model.ModMeta) = .empty;
    defer mmap.deinit(gpa);
    try mmap.put(gpa, "mod1", .{ .id = "mod1", .name = "Mod 1", .files = mfiles.items });

    _ = try deployer.deployProfile(store, gpa, game, .{
        .name = "default",
        .mods = &.{.{ .mod_id = "mod1", .enabled = true }},
    }, &mmap);

    // 1. Healthy right after deploy
    var rep1 = try verifyDeployment(store, gpa, game);
    defer rep1.deinit(gpa);
    try std.testing.expect(rep1.isHealthy());
    try std.testing.expectEqual(@as(usize, 1), rep1.ok);

    // 2. Tamper with deployed file -> detects hash_mismatch
    const deployed_file = try std.fs.path.join(gpa, &.{ game_dir, "Data", "plugin.txt" });
    defer gpa.free(deployed_file);
    try store_mod.writeFilePath(io, deployed_file, "TAMPERED!");

    var rep2 = try verifyDeployment(store, gpa, game);
    defer rep2.deinit(gpa);
    try std.testing.expect(!rep2.isHealthy());
    try std.testing.expectEqual(IssueKind.hash_mismatch, rep2.issues[0].kind);
}
