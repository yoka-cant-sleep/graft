const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const paths = @import("paths.zig");
const store_mod = @import("store.zig");

pub const NxmLink = struct {
    domain: []u8,
    mod_id: u64,
    file_id: u64,
    key: ?[]u8 = null,
    expires: ?[]u8 = null,

    pub fn deinit(self: *NxmLink, allocator: Allocator) void {
        allocator.free(self.domain);
        if (self.key) |k| allocator.free(k);
        if (self.expires) |e| allocator.free(e);
        self.* = undefined;
    }
};

/// Parses a Nexus Mods `nxm://` URI, e.g.:
/// `nxm://skyrimspecialedition/mods/12604/files/35407?key=abc&expires=1799999999`
pub fn parseNxmUri(allocator: Allocator, uri: []const u8) !NxmLink {
    const prefix = "nxm://";
    if (!std.ascii.startsWithIgnoreCase(uri, prefix)) return error.InvalidNxmUri;

    const rest = uri[prefix.len..];
    const q_idx = std.mem.findScalar(u8, rest, '?');
    const path_part = if (q_idx) |i| rest[0..i] else rest;
    const query_part = if (q_idx) |i| rest[i + 1 ..] else "";

    var segs = std.mem.splitScalar(u8, path_part, '/');
    const domain = segs.next() orelse return error.InvalidNxmUri;
    const kw_mods = segs.next() orelse return error.InvalidNxmUri;
    const mod_id_s = segs.next() orelse return error.InvalidNxmUri;
    const kw_files = segs.next() orelse return error.InvalidNxmUri;
    const file_id_s = segs.next() orelse return error.InvalidNxmUri;

    if (domain.len == 0 or !std.ascii.eqlIgnoreCase(kw_mods, "mods") or !std.ascii.eqlIgnoreCase(kw_files, "files")) {
        return error.InvalidNxmUri;
    }

    const mod_id = std.fmt.parseInt(u64, mod_id_s, 10) catch return error.InvalidNxmUri;
    const file_id = std.fmt.parseInt(u64, file_id_s, 10) catch return error.InvalidNxmUri;

    var key: ?[]u8 = null;
    errdefer if (key) |k| allocator.free(k);
    var expires: ?[]u8 = null;
    errdefer if (expires) |e| allocator.free(e);

    if (query_part.len > 0) {
        var pairs = std.mem.splitScalar(u8, query_part, '&');
        while (pairs.next()) |pair| {
            const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
            const k = pair[0..eq];
            const v = pair[eq + 1 ..];
            if (std.mem.eql(u8, k, "key") and key == null) {
                key = try allocator.dupe(u8, v);
            } else if (std.mem.eql(u8, k, "expires") and expires == null) {
                expires = try allocator.dupe(u8, v);
            }
        }
    }

    return .{
        .domain = try allocator.dupe(u8, domain),
        .mod_id = mod_id,
        .file_id = file_id,
        .key = key,
        .expires = expires,
    };
}

/// Writes `~/.local/share/applications/graft-nxm.desktop` to register `nxm://` protocol links on Linux.
pub fn installDesktopHandler(
    io: Io,
    allocator: Allocator,
    environ: *const std.process.Environ.Map,
    graft_exec: []const u8,
) ![]u8 {
    const home = environ.get("HOME") orelse return error.HomeNotSet;
    const apps_dir = try std.fs.path.join(allocator, &.{ home, ".local", "share", "applications" });
    defer allocator.free(apps_dir);
    try paths.ensureDirPath(io, apps_dir);

    const desktop_path = try std.fs.path.join(allocator, &.{ apps_dir, "graft-nxm.desktop" });
    errdefer allocator.free(desktop_path);

    const body = try std.fmt.allocPrint(
        allocator,
        \\[Desktop Entry]
        \\Type=Application
        \\Name=graft (Nexus NXM Handler)
        \\Comment=Handle nxm:// mod download links with graft
        \\Exec={s} nxm open %u
        \\Terminal=true
        \\NoDisplay=true
        \\MimeType=x-scheme-handler/nxm;
        \\
    ,
        .{graft_exec},
    );
    defer allocator.free(body);

    try store_mod.writeFilePath(io, desktop_path, body);
    return desktop_path;
}

test "parseNxmUri extracts domain, mod_id, file_id, key, and expires" {
    const gpa = std.testing.allocator;
    var link = try parseNxmUri(gpa, "nxm://skyrimspecialedition/mods/12604/files/35407?key=abc123&expires=1799999999");
    defer link.deinit(gpa);

    try std.testing.expectEqualStrings("skyrimspecialedition", link.domain);
    try std.testing.expectEqual(@as(u64, 12604), link.mod_id);
    try std.testing.expectEqual(@as(u64, 35407), link.file_id);
    try std.testing.expectEqualStrings("abc123", link.key.?);
    try std.testing.expectEqualStrings("1799999999", link.expires.?);

    try std.testing.expectError(error.InvalidNxmUri, parseNxmUri(gpa, "https://example.com"));
}
