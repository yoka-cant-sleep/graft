const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = std.Io.Dir;

pub const AppPaths = struct {
    config_dir: []u8,
    data_dir: []u8,

    pub fn deinit(self: *AppPaths, allocator: Allocator) void {
        allocator.free(self.config_dir);
        allocator.free(self.data_dir);
        self.* = undefined;
    }

    pub fn resolve(allocator: Allocator, environ: *const std.process.Environ.Map) !AppPaths {
        const data_dir = if (environ.get("GRAFT_DATA_DIR")) |override|
            try allocator.dupe(u8, override)
        else if (environ.get("XDG_DATA_HOME")) |xdg|
            try std.fs.path.join(allocator, &.{ xdg, "graft" })
        else if (environ.get("HOME")) |home|
            try std.fs.path.join(allocator, &.{ home, ".local", "share", "graft" })
        else
            try allocator.dupe(u8, ".graft-data");

        errdefer allocator.free(data_dir);

        const config_dir = if (environ.get("GRAFT_CONFIG_DIR")) |override|
            try allocator.dupe(u8, override)
        else if (environ.get("XDG_CONFIG_HOME")) |xdg|
            try std.fs.path.join(allocator, &.{ xdg, "graft" })
        else if (environ.get("HOME")) |home|
            try std.fs.path.join(allocator, &.{ home, ".config", "graft" })
        else
            try allocator.dupe(u8, ".graft-config");

        return .{
            .config_dir = config_dir,
            .data_dir = data_dir,
        };
    }

    pub fn gamesRoot(self: AppPaths, allocator: Allocator) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.data_dir, "games" });
    }

    pub fn gameDir(self: AppPaths, allocator: Allocator, slug: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.data_dir, "games", slug });
    }

    pub fn gameMetaPath(self: AppPaths, allocator: Allocator, slug: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.data_dir, "games", slug, "game.json" });
    }

    pub fn manifestPath(self: AppPaths, allocator: Allocator, slug: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.data_dir, "games", slug, "manifest.json" });
    }

    pub fn profilesDir(self: AppPaths, allocator: Allocator, slug: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.data_dir, "games", slug, "profiles" });
    }

    pub fn profilePath(self: AppPaths, allocator: Allocator, slug: []const u8, profile_name: []const u8) ![]u8 {
        const filename = try std.fmt.allocPrint(allocator, "{s}.json", .{profile_name});
        defer allocator.free(filename);
        return std.fs.path.join(allocator, &.{ self.data_dir, "games", slug, "profiles", filename });
    }

    pub fn modsDir(self: AppPaths, allocator: Allocator, slug: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.data_dir, "games", slug, "mods" });
    }

    pub fn modDir(self: AppPaths, allocator: Allocator, slug: []const u8, mod_id: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.data_dir, "games", slug, "mods", mod_id });
    }

    pub fn modMetaPath(self: AppPaths, allocator: Allocator, slug: []const u8, mod_id: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.data_dir, "games", slug, "mods", mod_id, "meta.json" });
    }

    pub fn modFilesDir(self: AppPaths, allocator: Allocator, slug: []const u8, mod_id: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.data_dir, "games", slug, "mods", mod_id, "files" });
    }

    pub fn backupsDir(self: AppPaths, allocator: Allocator, slug: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.data_dir, "games", slug, "backups" });
    }
};

pub fn ensureDirPath(io: Io, path: []const u8) !void {
    if (std.fs.path.isAbsolute(path)) {
        var root = try Dir.openDirAbsolute(io, "/", .{});
        defer root.close(io);
        const rel = std.mem.trimStart(u8, path, "/");
        if (rel.len > 0) {
            try root.createDirPath(io, rel);
        }
    } else {
        try Dir.cwd().createDirPath(io, path);
    }
}

pub fn slugify(allocator: Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var last_dash = true;
    for (input) |ch| {
        if (std.ascii.isAlphanumeric(ch)) {
            try out.append(allocator, std.ascii.toLower(ch));
            last_dash = false;
        } else if (!last_dash) {
            try out.append(allocator, '-');
            last_dash = true;
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '-') {
        _ = out.pop();
    }
    if (out.items.len == 0) {
        try out.appendSlice(allocator, "item");
    }
    return out.toOwnedSlice(allocator);
}

pub fn isValidSlug(s: []const u8) bool {
    if (s.len == 0 or s.len > 128) return false;
    for (s) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.';
        if (!ok) return false;
    }
    if (std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    return true;
}

test "slugify normalizes game names" {
    const gpa = std.testing.allocator;
    const s1 = try slugify(gpa, "The Elder Scrolls V: Skyrim Special Edition");
    defer gpa.free(s1);
    try std.testing.expectEqualStrings("the-elder-scrolls-v-skyrim-special-edition", s1);

    const s2 = try slugify(gpa, "  Cyberpunk 2077!!  ");
    defer gpa.free(s2);
    try std.testing.expectEqualStrings("cyberpunk-2077", s2);
}
