const std = @import("std");
const Allocator = std.mem.Allocator;

pub const DeployMethod = enum {
    symlink,
    hardlink,
    copy,

    pub fn fromString(s: []const u8) ?DeployMethod {
        if (std.ascii.eqlIgnoreCase(s, "symlink")) return .symlink;
        if (std.ascii.eqlIgnoreCase(s, "hardlink")) return .hardlink;
        if (std.ascii.eqlIgnoreCase(s, "copy")) return .copy;
        return null;
    }

    pub fn toString(self: DeployMethod) []const u8 {
        return switch (self) {
            .symlink => "symlink",
            .hardlink => "hardlink",
            .copy => "copy",
        };
    }
};

pub const Game = struct {
    slug: []const u8,
    name: []const u8,
    install_dir: []const u8,
    mod_subdir: []const u8 = "",
    engine: []const u8 = "unknown",
    mod_strategy: []const u8 = "generic",
    launch_hint: ?[]const u8 = null,
    steam_app_id: ?u32 = null,
    proton_prefix: ?[]const u8 = null,
    deploy_method: DeployMethod = .symlink,
    active_profile: []const u8 = "default",

    pub fn targetRoot(self: Game, allocator: Allocator) ![]u8 {
        if (self.mod_subdir.len == 0 or std.mem.eql(u8, self.mod_subdir, ".")) {
            return allocator.dupe(u8, self.install_dir);
        }
        return std.fs.path.join(allocator, &.{ self.install_dir, self.mod_subdir });
    }
};

pub const ModFile = struct {
    rel_path: []const u8,
    size: u64,
    sha256: []const u8,
};

pub const ModMeta = struct {
    id: []const u8,
    name: []const u8,
    version: []const u8 = "1.0.0",
    source_archive: []const u8 = "",
    archive_sha256: []const u8 = "",
    files: []const ModFile = &.{},
};

pub const ProfileEntry = struct {
    mod_id: []const u8,
    enabled: bool = true,
};

pub const Profile = struct {
    name: []const u8,
    /// Ordered from lowest to highest priority (last enabled mod wins conflicts).
    mods: []const ProfileEntry = &.{},
};

pub const DeployedEntry = struct {
    rel_path: []const u8,
    mod_id: []const u8,
    method: DeployMethod,
    backup_rel_path: ?[]const u8 = null,
};

pub const DeploymentManifest = struct {
    profile_name: []const u8 = "",
    entries: []const DeployedEntry = &.{},
};

pub const ConflictEntry = struct {
    rel_path: []const u8,
    winner_mod_id: []const u8,
    loser_mod_ids: [][]const u8,

    pub fn deinit(self: *ConflictEntry, allocator: Allocator) void {
        allocator.free(self.loser_mod_ids);
    }
};
