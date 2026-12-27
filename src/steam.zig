const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = std.Io.Dir;
const store_mod = @import("store.zig");
const paths = @import("paths.zig");
const presets = @import("presets.zig");
const engine = @import("engine.zig");
const model = @import("model.zig");

pub const DiscoveredGame = struct {
    app_id: u32,
    name: []u8,
    install_dir: []u8,
    proton_prefix: ?[]u8,

    pub fn deinit(self: *DiscoveredGame, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.install_dir);
        if (self.proton_prefix) |p| allocator.free(p);
        self.* = undefined;
    }
};

pub const VdfNode = union(enum) {
    string: []u8,
    object: std.StringArrayHashMapUnmanaged(VdfNode),

    pub fn deinit(self: *VdfNode, allocator: Allocator) void {
        switch (self.*) {
            .string => |s| allocator.free(s),
            .object => |*obj| {
                var it = obj.iterator();
                while (it.next()) |entry| {
                    allocator.free(entry.key_ptr.*);
                    entry.value_ptr.deinit(allocator);
                }
                obj.deinit(allocator);
            },
        }
    }

    pub fn getIgnoreCase(self: *const VdfNode, key: []const u8) ?*const VdfNode {
        switch (self.*) {
            .string => return null,
            .object => |*obj| {
                var it = obj.iterator();
                while (it.next()) |entry| {
                    if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, key)) {
                        return entry.value_ptr;
                    }
                }
                return null;
            },
        }
    }

    pub fn getStringIgnoreCase(self: *const VdfNode, key: []const u8) ?[]const u8 {
        const node = self.getIgnoreCase(key) orelse return null;
        return switch (node.*) {
            .string => |s| s,
            .object => null,
        };
    }
};

const VdfParser = struct {
    src: []const u8,
    pos: usize = 0,

    fn skipWhitespaceAndComments(self: *VdfParser) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.pos += 1;
            } else if (c == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '/') {
                self.pos += 2;
                while (self.pos < self.src.len and self.src[self.pos] != '\n') {
                    self.pos += 1;
                }
            } else {
                break;
            }
        }
    }

    fn readToken(self: *VdfParser, allocator: Allocator) !?[]u8 {
        self.skipWhitespaceAndComments();
        if (self.pos >= self.src.len) return null;

        const c = self.src[self.pos];
        if (c == '{' or c == '}') {
            self.pos += 1;
            return try allocator.dupe(u8, self.src[self.pos - 1 .. self.pos]);
        }

        if (c == '"') {
            self.pos += 1;
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);

            while (self.pos < self.src.len) {
                const ch = self.src[self.pos];
                if (ch == '"') {
                    self.pos += 1;
                    return try out.toOwnedSlice(allocator);
                }
                if (ch == '\\' and self.pos + 1 < self.src.len) {
                    self.pos += 1;
                    const esc = self.src[self.pos];
                    self.pos += 1;
                    const mapped: u8 = switch (esc) {
                        'n' => '\n',
                        't' => '\t',
                        '\\' => '\\',
                        '"' => '"',
                        else => esc,
                    };
                    try out.append(allocator, mapped);
                } else {
                    try out.append(allocator, ch);
                    self.pos += 1;
                }
            }
            return error.UnterminatedVdfString;
        }

        const start = self.pos;
        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' or ch == '{' or ch == '}' or ch == '"') break;
            self.pos += 1;
        }
        return try allocator.dupe(u8, self.src[start..self.pos]);
    }

    fn parseObject(self: *VdfParser, allocator: Allocator, expect_closing_brace: bool) !VdfNode {
        var map: std.StringArrayHashMapUnmanaged(VdfNode) = .empty;
        errdefer {
            var it = map.iterator();
            while (it.next()) |e| {
                allocator.free(e.key_ptr.*);
                e.value_ptr.deinit(allocator);
            }
            map.deinit(allocator);
        }

        while (true) {
            const key_opt = try self.readToken(allocator);
            const key = key_opt orelse {
                if (expect_closing_brace) return error.UnexpectedVdfEof;
                break;
            };
            if (std.mem.eql(u8, key, "}")) {
                allocator.free(key);
                if (!expect_closing_brace) return error.UnexpectedVdfCloseBrace;
                break;
            }
            errdefer allocator.free(key);

            const next_tok = (try self.readToken(allocator)) orelse return error.UnexpectedVdfEof;
            if (std.mem.eql(u8, next_tok, "{")) {
                allocator.free(next_tok);
                var child = try self.parseObject(allocator, true);
                errdefer child.deinit(allocator);

                if (map.fetchSwapRemove(key)) |prev| {
                    allocator.free(prev.key);
                    var prev_val = prev.value;
                    prev_val.deinit(allocator);
                }
                try map.put(allocator, key, child);
            } else {
                const val: VdfNode = .{ .string = next_tok };
                if (map.fetchSwapRemove(key)) |prev| {
                    allocator.free(prev.key);
                    var prev_val = prev.value;
                    prev_val.deinit(allocator);
                }
                try map.put(allocator, key, val);
            }
        }

        return .{ .object = map };
    }
};

pub fn parseVdf(allocator: Allocator, content: []const u8) !VdfNode {
    var parser: VdfParser = .{ .src = content };
    return parser.parseObject(allocator, false);
}

/// Extracts all library root paths from a `libraryfolders.vdf` file body.
pub fn parseLibraryFolders(allocator: Allocator, vdf_content: []const u8) ![][]u8 {
    var root = try parseVdf(allocator, vdf_content);
    defer root.deinit(allocator);

    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }

    const lf = root.getIgnoreCase("libraryfolders") orelse return out.toOwnedSlice(allocator);
    switch (lf.*) {
        .string => return out.toOwnedSlice(allocator),
        .object => |*obj| {
            var it = obj.iterator();
            while (it.next()) |entry| {
                switch (entry.value_ptr.*) {
                    .string => |s| {
                        // Legacy Steam VDF format: "1" "/mnt/games/SteamLibrary"
                        if (std.fs.path.isAbsolute(s)) {
                            try appendUnique(allocator, &out, s);
                        }
                    },
                    .object => {
                        // Modern Steam VDF format: "0" { "path" "/home/.../Steam" ... }
                        if (entry.value_ptr.getStringIgnoreCase("path")) |p| {
                            try appendUnique(allocator, &out, p);
                        }
                    },
                }
            }
        },
    }

    return out.toOwnedSlice(allocator);
}

pub const AcfInfo = struct {
    app_id: u32,
    name: []u8,
    install_dir_name: []u8,

    pub fn deinit(self: *AcfInfo, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.install_dir_name);
        self.* = undefined;
    }
};

pub fn parseAppManifest(allocator: Allocator, acf_content: []const u8) !?AcfInfo {
    var root = try parseVdf(allocator, acf_content);
    defer root.deinit(allocator);

    const state = root.getIgnoreCase("AppState") orelse return null;
    const appid_str = state.getStringIgnoreCase("appid") orelse return null;
    const name = state.getStringIgnoreCase("name") orelse return null;
    const installdir = state.getStringIgnoreCase("installdir") orelse return null;

    const app_id = std.fmt.parseInt(u32, appid_str, 10) catch return null;
    return .{
        .app_id = app_id,
        .name = try allocator.dupe(u8, name),
        .install_dir_name = try allocator.dupe(u8, installdir),
    };
}

/// Scans standard Linux Steam locations for installed games and Proton prefixes.
pub fn scanSystemSteam(io: Io, allocator: Allocator, environ: *const std.process.Environ.Map) ![]DiscoveredGame {
    const home = environ.get("HOME") orelse return &.{};
    const candidates = [_][]const u8{
        ".local/share/Steam",
        ".steam/steam",
        ".var/app/com.valvesoftware.Steam/.local/share/Steam",
    };

    var library_roots: std.ArrayList([]u8) = .empty;
    defer {
        for (library_roots.items) |p| allocator.free(p);
        library_roots.deinit(allocator);
    }

    for (candidates) |rel| {
        const candidate = try std.fs.path.join(allocator, &.{ home, rel });
        defer allocator.free(candidate);
        if (!store_mod.pathExists(io, candidate)) continue;

        try appendUnique(allocator, &library_roots, candidate);

        const vdf_path = try std.fs.path.join(allocator, &.{ candidate, "steamapps", "libraryfolders.vdf" });
        defer allocator.free(vdf_path);

        if (store_mod.readFilePathAlloc(io, allocator, vdf_path)) |vdf_bytes| {
            defer allocator.free(vdf_bytes);
            if (parseLibraryFolders(allocator, vdf_bytes)) |parsed_libs| {
                defer store_mod.freeStringSlice(allocator, parsed_libs);
                for (parsed_libs) |lib| {
                    try appendUnique(allocator, &library_roots, lib);
                }
            } else |_| {}
        } else |_| {}
    }

    return scanLibraryRoots(io, allocator, library_roots.items);
}

pub fn scanLibraryRoots(io: Io, allocator: Allocator, library_roots: []const []const u8) ![]DiscoveredGame {
    var games: std.ArrayList(DiscoveredGame) = .empty;
    errdefer {
        for (games.items) |*g| g.deinit(allocator);
        games.deinit(allocator);
    }

    var seen_app_ids: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen_app_ids.deinit(allocator);

    for (library_roots) |lib_root| {
        const steamapps = try std.fs.path.join(allocator, &.{ lib_root, "steamapps" });
        defer allocator.free(steamapps);

        var dir = store_mod.openDirPath(io, steamapps, .{ .iterate = true }) catch continue;
        defer dir.close(io);

        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.startsWith(u8, entry.name, "appmanifest_") or !std.mem.endsWith(u8, entry.name, ".acf")) continue;

            const acf_path = try std.fs.path.join(allocator, &.{ steamapps, entry.name });
            defer allocator.free(acf_path);

            const content = store_mod.readFilePathAlloc(io, allocator, acf_path) catch continue;
            defer allocator.free(content);

            var info = (parseAppManifest(allocator, content) catch continue) orelse continue;
            defer info.deinit(allocator);

            // Skip Steamworks Common Redistributables and Proton runtime entries themselves
            if (info.app_id == 228980 or std.mem.startsWith(u8, info.name, "Proton ") or std.mem.startsWith(u8, info.name, "Steam Linux Runtime")) {
                continue;
            }
            if (seen_app_ids.contains(info.app_id)) continue;

            const install_dir = try std.fs.path.join(allocator, &.{ steamapps, "common", info.install_dir_name });
            errdefer allocator.free(install_dir);

            const app_id_str = try std.fmt.allocPrint(allocator, "{d}", .{info.app_id});
            defer allocator.free(app_id_str);
            const pfx_candidate = try std.fs.path.join(allocator, &.{ steamapps, "compatdata", app_id_str, "pfx" });
            const proton_prefix: ?[]u8 = if (store_mod.pathExists(io, pfx_candidate))
                pfx_candidate
            else blk: {
                allocator.free(pfx_candidate);
                break :blk null;
            };

            try seen_app_ids.put(allocator, info.app_id, {});
            try games.append(allocator, .{
                .app_id = info.app_id,
                .name = try allocator.dupe(u8, info.name),
                .install_dir = install_dir,
                .proton_prefix = proton_prefix,
            });
        }
    }

    return games.toOwnedSlice(allocator);
}

pub const ImportedSteamGame = struct {
    app_id: u32,
    slug: []u8,
    name: []u8,
    engine_label: []const u8,
    install_dir: []u8,
    newly_added: bool,

    pub fn deinit(self: *ImportedSteamGame, allocator: Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.name);
        allocator.free(self.install_dir);
        self.* = undefined;
    }
};

/// Scans Linux Steam libraries, detects each game's engine, and registers any games
/// not already present in `store` (unless `dry_run` is true). Existing games are preserved untouched.
pub fn scanAndImportSteam(
    io: Io,
    allocator: Allocator,
    environ: *const std.process.Environ.Map,
    store: store_mod.Store,
    dry_run: bool,
) ![]ImportedSteamGame {
    const found = try scanSystemSteam(io, allocator, environ);
    defer {
        for (found) |*g| g.deinit(allocator);
        allocator.free(found);
    }

    // Load existing game slugs & app IDs so we never clobber user settings/profiles.
    const existing_slugs = try store.listGameSlugs(allocator);
    defer store_mod.freeStringSlice(allocator, existing_slugs);

    var existing_app_ids: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer existing_app_ids.deinit(allocator);
    for (existing_slugs) |eslug| {
        if (store.loadGame(allocator, eslug)) |gp| {
            defer gp.deinit();
            if (gp.value.steam_app_id) |aid| {
                try existing_app_ids.put(allocator, aid, {});
            }
        } else |_| {}
    }

    var results: std.ArrayList(ImportedSteamGame) = .empty;
    errdefer {
        for (results.items) |*r| r.deinit(allocator);
        results.deinit(allocator);
    }

    for (found) |dg| {
        const preset = presets.findBySteamAppId(dg.app_id);
        var det = try engine.detectGameEngine(io, allocator, dg.install_dir);
        defer det.deinit(allocator);
        const strat = det.strategies[0];

        const slug = if (preset) |p| try allocator.dupe(u8, p.slug) else try paths.slugify(allocator, dg.name);
        errdefer allocator.free(slug);

        var already_exists = existing_app_ids.contains(dg.app_id);
        if (!already_exists) {
            for (existing_slugs) |es| {
                if (std.mem.eql(u8, es, slug)) {
                    already_exists = true;
                    break;
                }
            }
        }

        if (!already_exists and !dry_run) {
            try store.saveGame(allocator, .{
                .slug = slug,
                .name = dg.name,
                .install_dir = dg.install_dir,
                .mod_subdir = if (preset) |p| p.mod_subdir else strat.mod_subdir,
                .engine = det.engine.id(),
                .mod_strategy = strat.id,
                .launch_hint = strat.launch_hint,
                .steam_app_id = dg.app_id,
                .proton_prefix = dg.proton_prefix,
                .deploy_method = if (preset) |p| p.deploy_method else strat.deploy_method,
                .active_profile = "default",
            });
            try existing_app_ids.put(allocator, dg.app_id, {});
        }

        try results.append(allocator, .{
            .app_id = dg.app_id,
            .slug = slug,
            .name = try allocator.dupe(u8, dg.name),
            .engine_label = det.engine.label(),
            .install_dir = try allocator.dupe(u8, dg.install_dir),
            .newly_added = !already_exists,
        });
    }

    return results.toOwnedSlice(allocator);
}

fn appendUnique(allocator: Allocator, list: *std.ArrayList([]u8), value: []const u8) !void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, value)) return;
    }
    try list.append(allocator, try allocator.dupe(u8, value));
}

test "parse modern libraryfolders.vdf and appmanifest.acf" {
    const gpa = std.testing.allocator;
    const vdf =
        \\"libraryfolders"
        \\{
        \\    "0"
        \\    {
        \\        "path"        "/mnt/ssd/SteamLibrary"
        \\        "label"       "Main"
        \\    }
        \\    "1"
        \\    {
        \\        "path"        "/mnt/nvme/Games"
        \\    }
        \\}
    ;
    const libs = try parseLibraryFolders(gpa, vdf);
    defer store_mod.freeStringSlice(gpa, libs);
    try std.testing.expectEqual(@as(usize, 2), libs.len);
    try std.testing.expectEqualStrings("/mnt/ssd/SteamLibrary", libs[0]);
    try std.testing.expectEqualStrings("/mnt/nvme/Games", libs[1]);

    const acf =
        \\"AppState"
        \\{
        \\    "appid"        "489830"
        \\    "name"         "The Elder Scrolls V: Skyrim Special Edition"
        \\    "installdir"   "Skyrim Special Edition"
        \\}
    ;
    var info = (try parseAppManifest(gpa, acf)).?;
    defer info.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 489830), info.app_id);
    try std.testing.expectEqualStrings("Skyrim Special Edition", info.install_dir_name);
}

test "scanLibraryRoots discovers mock steam game and proton prefix" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "steamapps/common/Skyrim Special Edition/Data");
    try tmp.dir.createDirPath(io, "steamapps/compatdata/489830/pfx");
    try tmp.dir.writeFile(io, .{
        .sub_path = "steamapps/appmanifest_489830.acf",
        .data =
        \\"AppState"
        \\{
        \\    "appid" "489830"
        \\    "name" "Skyrim Special Edition"
        \\    "installdir" "Skyrim Special Edition"
        \\}
        ,
    });

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &buf);
    const root_abs = buf[0..root_len];

    const found = try scanLibraryRoots(io, gpa, &.{root_abs});
    defer {
        for (found) |*g| g.deinit(gpa);
        gpa.free(found);
    }

    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqual(@as(u32, 489830), found[0].app_id);
    try std.testing.expect(found[0].proton_prefix != null);
}
