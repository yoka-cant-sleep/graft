const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");

pub const ResolvedFile = struct {
    rel_path: []const u8,
    mod_id: []const u8,
};

pub const DeployPlan = struct {
    /// Previously deployed relative paths no longer claimed by any enabled mod.
    remove_managed: [][]const u8,
    /// Previously deployed relative paths that had a vanilla backup to restore.
    restore_backups: []RestoreAction,
    /// Relative paths to deploy (either new, switched to a different mod, or method changed).
    deploy_files: []ResolvedFile,
    /// Count of files already matching deployed manifest (no-op).
    unchanged_count: usize,
    /// Total desired files in this profile.
    desired_total: usize,

    pub fn deinit(self: *DeployPlan, allocator: Allocator) void {
        allocator.free(self.remove_managed);
        allocator.free(self.restore_backups);
        allocator.free(self.deploy_files);
        self.* = undefined;
    }

    pub fn hasChanges(self: DeployPlan) bool {
        return self.remove_managed.len > 0 or self.restore_backups.len > 0 or self.deploy_files.len > 0;
    }
};

pub const RestoreAction = struct {
    rel_path: []const u8,
    backup_rel_path: []const u8,
};

/// Pure deterministic conflict analyzer.
/// `mods_by_id` maps mod_id -> ModMeta. Returned strings borrow from inputs.
pub fn analyzeConflicts(
    allocator: Allocator,
    profile: model.Profile,
    mods_by_id: *const std.StringHashMapUnmanaged(model.ModMeta),
) ![]model.ConflictEntry {
    // Map rel_path -> list of claiming enabled mod_ids in load order
    var claims: std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)) = .empty;
    defer {
        var it = claims.iterator();
        while (it.next()) |e| {
            e.value_ptr.deinit(allocator);
        }
        claims.deinit(allocator);
    }

    for (profile.mods) |entry| {
        if (!entry.enabled) continue;
        const meta = mods_by_id.get(entry.mod_id) orelse continue;
        for (meta.files) |file| {
            const gop = try claims.getOrPut(allocator, file.rel_path);
            if (!gop.found_existing) {
                gop.value_ptr.* = .empty;
            }
            try gop.value_ptr.append(allocator, entry.mod_id);
        }
    }

    var conflicts: std.ArrayList(model.ConflictEntry) = .empty;
    errdefer {
        for (conflicts.items) |*c| c.deinit(allocator);
        conflicts.deinit(allocator);
    }

    var it = claims.iterator();
    while (it.next()) |entry| {
        const list = entry.value_ptr.items;
        if (list.len < 2) continue;

        const winner = list[list.len - 1];
        const losers = try allocator.alloc([]const u8, list.len - 1);
        @memcpy(losers, list[0 .. list.len - 1]);

        try conflicts.append(allocator, .{
            .rel_path = entry.key_ptr.*,
            .winner_mod_id = winner,
            .loser_mod_ids = losers,
        });
    }

    std.mem.sort(model.ConflictEntry, conflicts.items, {}, lessThanConflict);
    return conflicts.toOwnedSlice(allocator);
}

/// Pure incremental deployment planner.
pub fn computeDeployPlan(
    allocator: Allocator,
    desired_method: model.DeployMethod,
    profile: model.Profile,
    mods_by_id: *const std.StringHashMapUnmanaged(model.ModMeta),
    current_manifest: ?model.DeploymentManifest,
) !DeployPlan {
    // 1. Compute winning mod_id per rel_path (last enabled mod wins)
    var desired: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    defer desired.deinit(allocator);

    for (profile.mods) |entry| {
        if (!entry.enabled) continue;
        const meta = mods_by_id.get(entry.mod_id) orelse continue;
        for (meta.files) |file| {
            try desired.put(allocator, file.rel_path, entry.mod_id);
        }
    }

    // 2. Index current manifest
    var current_map: std.StringHashMapUnmanaged(model.DeployedEntry) = .empty;
    defer current_map.deinit(allocator);
    if (current_manifest) |m| {
        for (m.entries) |entry| {
            try current_map.put(allocator, entry.rel_path, entry);
        }
    }

    var remove_managed: std.ArrayList([]const u8) = .empty;
    errdefer remove_managed.deinit(allocator);

    var restore_backups: std.ArrayList(RestoreAction) = .empty;
    errdefer restore_backups.deinit(allocator);

    var deploy_files: std.ArrayList(ResolvedFile) = .empty;
    errdefer deploy_files.deinit(allocator);

    var unchanged_count: usize = 0;

    // 3. Files in current manifest no longer desired -> remove (and restore backup if any)
    if (current_manifest) |m| {
        for (m.entries) |entry| {
            if (!desired.contains(entry.rel_path)) {
                try remove_managed.append(allocator, entry.rel_path);
                if (entry.backup_rel_path) |b| {
                    try restore_backups.append(allocator, .{
                        .rel_path = entry.rel_path,
                        .backup_rel_path = b,
                    });
                }
            }
        }
    }

    // 4. Desired files -> deploy if absent, winner changed, or deploy method changed
    var it = desired.iterator();
    while (it.next()) |entry| {
        const rel_path = entry.key_ptr.*;
        const winner_mod = entry.value_ptr.*;
        if (current_map.get(rel_path)) |cur| {
            if (std.mem.eql(u8, cur.mod_id, winner_mod) and cur.method == desired_method) {
                unchanged_count += 1;
                continue;
            }
        }
        try deploy_files.append(allocator, .{
            .rel_path = rel_path,
            .mod_id = winner_mod,
        });
    }

    std.mem.sort([]const u8, remove_managed.items, {}, lessThanStr);
    std.mem.sort(ResolvedFile, deploy_files.items, {}, lessThanResolved);

    return .{
        .remove_managed = try remove_managed.toOwnedSlice(allocator),
        .restore_backups = try restore_backups.toOwnedSlice(allocator),
        .deploy_files = try deploy_files.toOwnedSlice(allocator),
        .unchanged_count = unchanged_count,
        .desired_total = desired.count(),
    };
}

fn lessThanConflict(_: void, a: model.ConflictEntry, b: model.ConflictEntry) bool {
    return std.mem.lessThan(u8, a.rel_path, b.rel_path);
}

fn lessThanStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn lessThanResolved(_: void, a: ResolvedFile, b: ResolvedFile) bool {
    return std.mem.lessThan(u8, a.rel_path, b.rel_path);
}

test "planner resolves conflicts with last-enabled-wins and computes minimal diff" {
    const gpa = std.testing.allocator;

    var mods: std.StringHashMapUnmanaged(model.ModMeta) = .empty;
    defer mods.deinit(gpa);

    try mods.put(gpa, "mod-a", .{
        .id = "mod-a",
        .name = "Mod A",
        .files = &.{
            .{ .rel_path = "shared.ini", .size = 10, .sha256 = "aaa" },
            .{ .rel_path = "only-a.txt", .size = 5, .sha256 = "bbb" },
        },
    });
    try mods.put(gpa, "mod-b", .{
        .id = "mod-b",
        .name = "Mod B",
        .files = &.{
            .{ .rel_path = "shared.ini", .size = 12, .sha256 = "ccc" },
            .{ .rel_path = "only-b.txt", .size = 6, .sha256 = "ddd" },
        },
    });

    const profile: model.Profile = .{
        .name = "default",
        .mods = &.{
            .{ .mod_id = "mod-a", .enabled = true },
            .{ .mod_id = "mod-b", .enabled = true },
        },
    };

    const conflicts = try analyzeConflicts(gpa, profile, &mods);
    defer {
        for (conflicts) |*c| c.deinit(gpa);
        gpa.free(conflicts);
    }

    try std.testing.expectEqual(@as(usize, 1), conflicts.len);
    try std.testing.expectEqualStrings("shared.ini", conflicts[0].rel_path);
    try std.testing.expectEqualStrings("mod-b", conflicts[0].winner_mod_id);
    try std.testing.expectEqualStrings("mod-a", conflicts[0].loser_mod_ids[0]);

    var plan = try computeDeployPlan(gpa, .symlink, profile, &mods, null);
    defer plan.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 3), plan.deploy_files.len);
    try std.testing.expectEqual(@as(usize, 0), plan.remove_managed.len);

    // Already deployed manifest -> no-op plan
    const manifest: model.DeploymentManifest = .{
        .profile_name = "default",
        .entries = &.{
            .{ .rel_path = "only-a.txt", .mod_id = "mod-a", .method = .symlink },
            .{ .rel_path = "only-b.txt", .mod_id = "mod-b", .method = .symlink },
            .{ .rel_path = "shared.ini", .mod_id = "mod-b", .method = .symlink },
        },
    };

    var noop = try computeDeployPlan(gpa, .symlink, profile, &mods, manifest);
    defer noop.deinit(gpa);
    try std.testing.expect(!noop.hasChanges());
    try std.testing.expectEqual(@as(usize, 3), noop.unchanged_count);
}
