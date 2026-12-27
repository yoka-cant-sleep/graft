const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = std.Io.Dir;
const model = @import("model.zig");
const paths = @import("paths.zig");

pub const Store = struct {
    io: Io,
    app_paths: paths.AppPaths,

    pub fn init(io: Io, app_paths: paths.AppPaths) Store {
        return .{ .io = io, .app_paths = app_paths };
    }

    /// Atomically writes JSON to `abs_or_rel_path` via temp file + rename in the same directory.
    pub fn writeJsonAtomic(self: Store, allocator: Allocator, target_path: []const u8, value: anytype) !void {
        if (std.fs.path.dirname(target_path)) |parent| {
            try paths.ensureDirPath(self.io, parent);
        }

        var alloc_writer: Io.Writer.Allocating = .init(allocator);
        defer alloc_writer.deinit();

        try std.json.Stringify.value(value, .{ .whitespace = .indent_2 }, &alloc_writer.writer);
        try alloc_writer.writer.writeByte('\n');

        const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{target_path});
        defer allocator.free(tmp_path);

        try writeFilePath(self.io, tmp_path, alloc_writer.written());
        try renamePath(self.io, tmp_path, target_path);
    }

    pub fn readJsonAlloc(self: Store, comptime T: type, allocator: Allocator, target_path: []const u8) !std.json.Parsed(T) {
        const bytes = try readFilePathAlloc(self.io, allocator, target_path);
        defer allocator.free(bytes);
        return std.json.parseFromSlice(T, allocator, bytes, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        });
    }

    pub fn saveGame(self: Store, allocator: Allocator, game: model.Game) !void {
        if (!paths.isValidSlug(game.slug)) return error.InvalidSlug;
        const gdir = try self.app_paths.gameDir(allocator, game.slug);
        defer allocator.free(gdir);
        try paths.ensureDirPath(self.io, gdir);

        const pdir = try self.app_paths.profilesDir(allocator, game.slug);
        defer allocator.free(pdir);
        try paths.ensureDirPath(self.io, pdir);

        const mdir = try self.app_paths.modsDir(allocator, game.slug);
        defer allocator.free(mdir);
        try paths.ensureDirPath(self.io, mdir);

        const bdir = try self.app_paths.backupsDir(allocator, game.slug);
        defer allocator.free(bdir);
        try paths.ensureDirPath(self.io, bdir);

        const meta_path = try self.app_paths.gameMetaPath(allocator, game.slug);
        defer allocator.free(meta_path);
        try self.writeJsonAtomic(allocator, meta_path, game);

        // Ensure default/active profile exists
        const prof_path = try self.app_paths.profilePath(allocator, game.slug, game.active_profile);
        defer allocator.free(prof_path);
        if (!pathExists(self.io, prof_path)) {
            const empty_profile: model.Profile = .{
                .name = game.active_profile,
                .mods = &.{},
            };
            try self.writeJsonAtomic(allocator, prof_path, empty_profile);
        }
    }

    pub fn loadGame(self: Store, allocator: Allocator, slug: []const u8) !std.json.Parsed(model.Game) {
        if (!paths.isValidSlug(slug)) return error.InvalidSlug;
        const meta_path = try self.app_paths.gameMetaPath(allocator, slug);
        defer allocator.free(meta_path);
        return self.readJsonAlloc(model.Game, allocator, meta_path);
    }

    pub fn removeGame(self: Store, allocator: Allocator, slug: []const u8) !void {
        if (!paths.isValidSlug(slug)) return error.InvalidSlug;
        const gdir = try self.app_paths.gameDir(allocator, slug);
        defer allocator.free(gdir);
        try deleteTreePath(self.io, gdir);
    }

    pub fn listGameSlugs(self: Store, allocator: Allocator) ![][]u8 {
        const root = try self.app_paths.gamesRoot(allocator);
        defer allocator.free(root);

        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |s| allocator.free(s);
            out.deinit(allocator);
        }

        var dir = openDirPath(self.io, root, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return out.toOwnedSlice(allocator),
            else => return err,
        };
        defer dir.close(self.io);

        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .directory) continue;
            const meta_path = try self.app_paths.gameMetaPath(allocator, entry.name);
            defer allocator.free(meta_path);
            if (pathExists(self.io, meta_path)) {
                try out.append(allocator, try allocator.dupe(u8, entry.name));
            }
        }

        std.mem.sort([]u8, out.items, {}, lessThanString);
        return out.toOwnedSlice(allocator);
    }

    pub fn saveProfile(self: Store, allocator: Allocator, slug: []const u8, profile: model.Profile) !void {
        if (!paths.isValidSlug(slug) or !paths.isValidSlug(profile.name)) return error.InvalidSlug;
        const ppath = try self.app_paths.profilePath(allocator, slug, profile.name);
        defer allocator.free(ppath);
        try self.writeJsonAtomic(allocator, ppath, profile);
    }

    pub fn loadProfile(self: Store, allocator: Allocator, slug: []const u8, profile_name: []const u8) !std.json.Parsed(model.Profile) {
        if (!paths.isValidSlug(slug) or !paths.isValidSlug(profile_name)) return error.InvalidSlug;
        const ppath = try self.app_paths.profilePath(allocator, slug, profile_name);
        defer allocator.free(ppath);
        return self.readJsonAlloc(model.Profile, allocator, ppath);
    }

    pub fn deleteProfile(self: Store, allocator: Allocator, slug: []const u8, profile_name: []const u8) !void {
        if (!paths.isValidSlug(slug) or !paths.isValidSlug(profile_name)) return error.InvalidSlug;
        const ppath = try self.app_paths.profilePath(allocator, slug, profile_name);
        defer allocator.free(ppath);
        try deleteFilePath(self.io, ppath);
    }

    pub fn listProfiles(self: Store, allocator: Allocator, slug: []const u8) ![][]u8 {
        const pdir = try self.app_paths.profilesDir(allocator, slug);
        defer allocator.free(pdir);

        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |s| allocator.free(s);
            out.deinit(allocator);
        }

        var dir = openDirPath(self.io, pdir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return out.toOwnedSlice(allocator),
            else => return err,
        };
        defer dir.close(self.io);

        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
            const stem = entry.name[0 .. entry.name.len - ".json".len];
            try out.append(allocator, try allocator.dupe(u8, stem));
        }

        std.mem.sort([]u8, out.items, {}, lessThanString);
        return out.toOwnedSlice(allocator);
    }

    pub fn saveModMeta(self: Store, allocator: Allocator, slug: []const u8, meta: model.ModMeta) !void {
        if (!paths.isValidSlug(slug) or !paths.isValidSlug(meta.id)) return error.InvalidSlug;
        const mpath = try self.app_paths.modMetaPath(allocator, slug, meta.id);
        defer allocator.free(mpath);
        try self.writeJsonAtomic(allocator, mpath, meta);
    }

    pub fn loadModMeta(self: Store, allocator: Allocator, slug: []const u8, mod_id: []const u8) !std.json.Parsed(model.ModMeta) {
        if (!paths.isValidSlug(slug) or !paths.isValidSlug(mod_id)) return error.InvalidSlug;
        const mpath = try self.app_paths.modMetaPath(allocator, slug, mod_id);
        defer allocator.free(mpath);
        return self.readJsonAlloc(model.ModMeta, allocator, mpath);
    }

    pub fn listModIds(self: Store, allocator: Allocator, slug: []const u8) ![][]u8 {
        const mdir = try self.app_paths.modsDir(allocator, slug);
        defer allocator.free(mdir);

        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |s| allocator.free(s);
            out.deinit(allocator);
        }

        var dir = openDirPath(self.io, mdir, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return out.toOwnedSlice(allocator),
            else => return err,
        };
        defer dir.close(self.io);

        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .directory) continue;
            const meta_path = try self.app_paths.modMetaPath(allocator, slug, entry.name);
            defer allocator.free(meta_path);
            if (pathExists(self.io, meta_path)) {
                try out.append(allocator, try allocator.dupe(u8, entry.name));
            }
        }

        std.mem.sort([]u8, out.items, {}, lessThanString);
        return out.toOwnedSlice(allocator);
    }

    pub fn removeModFiles(self: Store, allocator: Allocator, slug: []const u8, mod_id: []const u8) !void {
        if (!paths.isValidSlug(slug) or !paths.isValidSlug(mod_id)) return error.InvalidSlug;
        const mdir = try self.app_paths.modDir(allocator, slug, mod_id);
        defer allocator.free(mdir);
        try deleteTreePath(self.io, mdir);
    }

    pub fn saveManifest(self: Store, allocator: Allocator, slug: []const u8, manifest: model.DeploymentManifest) !void {
        const mpath = try self.app_paths.manifestPath(allocator, slug);
        defer allocator.free(mpath);
        try self.writeJsonAtomic(allocator, mpath, manifest);
    }

    pub fn loadManifest(self: Store, allocator: Allocator, slug: []const u8) !?std.json.Parsed(model.DeploymentManifest) {
        const mpath = try self.app_paths.manifestPath(allocator, slug);
        defer allocator.free(mpath);
        if (!pathExists(self.io, mpath)) return null;
        return try self.readJsonAlloc(model.DeploymentManifest, allocator, mpath);
    }
};

pub fn openDirPath(io: Io, path: []const u8, opts: Dir.OpenOptions) !Dir {
    if (std.fs.path.isAbsolute(path)) {
        return Dir.openDirAbsolute(io, path, opts);
    }
    return Dir.cwd().openDir(io, path, opts);
}

pub fn readFilePathAlloc(io: Io, allocator: Allocator, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) {
        var root = try Dir.openDirAbsolute(io, "/", .{});
        defer root.close(io);
        const rel = std.mem.trimStart(u8, path, "/");
        return root.readFileAlloc(io, rel, allocator, .limited(64 * 1024 * 1024));
    }
    return Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024));
}

pub fn writeFilePath(io: Io, path: []const u8, data: []const u8) !void {
    if (std.fs.path.isAbsolute(path)) {
        var file = try Dir.createFileAbsolute(io, path, .{ .truncate = true });
        defer file.close(io);
        try file.writeStreamingAll(io, data);
    } else {
        try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
    }
}

pub fn renamePath(io: Io, old_path: []const u8, new_path: []const u8) !void {
    if (std.fs.path.isAbsolute(old_path) and std.fs.path.isAbsolute(new_path)) {
        try Dir.renameAbsolute(old_path, new_path, io);
    } else {
        try Dir.cwd().rename(old_path, Dir.cwd(), new_path, io);
    }
}

pub fn deleteFilePath(io: Io, path: []const u8) !void {
    if (std.fs.path.isAbsolute(path)) {
        try Dir.deleteFileAbsolute(io, path);
    } else {
        try Dir.cwd().deleteFile(io, path);
    }
}

pub fn deleteTreePath(io: Io, path: []const u8) !void {
    if (std.fs.path.isAbsolute(path)) {
        const parent = std.fs.path.dirname(path) orelse return error.InvalidPath;
        const base = std.fs.path.basename(path);
        var dir = try Dir.openDirAbsolute(io, parent, .{});
        defer dir.close(io);
        try dir.deleteTree(io, base);
    } else {
        try Dir.cwd().deleteTree(io, path);
    }
}

pub fn pathExists(io: Io, path: []const u8) bool {
    if (std.fs.path.isAbsolute(path)) {
        Dir.accessAbsolute(io, path, .{}) catch return false;
        return true;
    }
    Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

pub fn freeStringSlice(allocator: Allocator, slice: [][]u8) void {
    for (slice) |s| allocator.free(s);
    allocator.free(slice);
}

fn lessThanString(_: void, a: []u8, b: []u8) bool {
    return std.mem.lessThan(u8, a, b);
}

test "store round-trip game and profile" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_len = try tmp.dir.realPath(io, &path_buf);
    const tmp_abs = path_buf[0..tmp_len];

    const app_paths: paths.AppPaths = .{
        .config_dir = try std.fs.path.join(gpa, &.{ tmp_abs, "cfg" }),
        .data_dir = try std.fs.path.join(gpa, &.{ tmp_abs, "data" }),
    };
    var mutable_paths = app_paths;
    defer mutable_paths.deinit(gpa);

    const store = Store.init(io, mutable_paths);

    try store.saveGame(gpa, .{
        .slug = "skyrim-se",
        .name = "Skyrim SE",
        .install_dir = "/games/skyrim",
        .mod_subdir = "Data",
        .steam_app_id = 489830,
        .deploy_method = .symlink,
        .active_profile = "default",
    });

    const loaded = try store.loadGame(gpa, "skyrim-se");
    defer loaded.deinit();
    try std.testing.expectEqualStrings("Skyrim SE", loaded.value.name);
    try std.testing.expectEqual(@as(?u32, 489830), loaded.value.steam_app_id);

    const slugs = try store.listGameSlugs(gpa);
    defer freeStringSlice(gpa, slugs);
    try std.testing.expectEqual(@as(usize, 1), slugs.len);
    try std.testing.expectEqualStrings("skyrim-se", slugs[0]);

    const prof = try store.loadProfile(gpa, "skyrim-se", "default");
    defer prof.deinit();
    try std.testing.expectEqualStrings("default", prof.value.name);
}
