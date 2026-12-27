const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = std.http;
const paths = @import("paths.zig");
const store_mod = @import("store.zig");

pub const ThunderstoreHit = struct {
    full_name: []u8,
    owner: []u8,
    name: []u8,
    latest_version: []u8,
    downloads: u64,
    download_url: []u8,
    description: []u8,

    pub fn deinit(self: *ThunderstoreHit, allocator: Allocator) void {
        allocator.free(self.full_name);
        allocator.free(self.owner);
        allocator.free(self.name);
        allocator.free(self.latest_version);
        allocator.free(self.download_url);
        allocator.free(self.description);
        self.* = undefined;
    }
};

const ThunderstoreVersionJson = struct {
    version_number: []const u8 = "",
    download_url: []const u8 = "",
    downloads: u64 = 0,
    description: []const u8 = "",
};

const ThunderstorePackageJson = struct {
    name: []const u8 = "",
    full_name: []const u8 = "",
    owner: []const u8 = "",
    versions: []const ThunderstoreVersionJson = &.{},
};

pub const NexusModInfo = struct {
    mod_id: u64 = 0,
    name: []const u8 = "",
    summary: []const u8 = "",
    version: []const u8 = "",
    author: []const u8 = "",
    domain_name: []const u8 = "",
};

pub const NexusFileInfo = struct {
    file_id: u64 = 0,
    name: []const u8 = "",
    version: []const u8 = "",
    file_name: []const u8 = "",
    size_kb: u64 = 0,
    is_primary: bool = false,
};

const NexusFilesResponse = struct {
    files: []const NexusFileInfo = &.{},
};

const NexusDownloadLink = struct {
    name: []const u8 = "",
    short_name: []const u8 = "",
    URI: []const u8 = "",
};

/// Resolves a user's Nexus Mods API key at runtime ONLY from:
///   1. `NEXUS_API_KEY` environment variable
///   2. `<config_dir>/nexus.key` (outside any git repository)
/// Never hardcoded or stored inside project source files.
pub fn resolveNexusApiKey(
    io: Io,
    allocator: Allocator,
    environ: *const std.process.Environ.Map,
    app_paths: paths.AppPaths,
) ![]u8 {
    if (environ.get("NEXUS_API_KEY")) |env_key| {
        const trimmed = std.mem.trim(u8, env_key, " \t\r\n");
        if (trimmed.len > 0) return allocator.dupe(u8, trimmed);
    }

    const key_file = try std.fs.path.join(allocator, &.{ app_paths.config_dir, "nexus.key" });
    defer allocator.free(key_file);

    const bytes = store_mod.readFilePathAlloc(io, allocator, key_file) catch return error.MissingNexusApiKey;
    defer allocator.free(bytes);

    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len == 0) return error.MissingNexusApiKey;
    return allocator.dupe(u8, trimmed);
}

pub fn searchThunderstore(
    io: Io,
    allocator: Allocator,
    community: []const u8,
    query: []const u8,
    limit: usize,
) ![]ThunderstoreHit {
    const url = try std.fmt.allocPrint(allocator, "https://thunderstore.io/c/{s}/api/v1/package/", .{community});
    defer allocator.free(url);

    const body = try httpGetAlloc(io, allocator, url, &.{});
    defer allocator.free(body);

    return filterThunderstoreJson(allocator, body, query, limit);
}

pub fn filterThunderstoreJson(
    allocator: Allocator,
    json_bytes: []const u8,
    query: []const u8,
    limit: usize,
) ![]ThunderstoreHit {
    const parsed = try std.json.parseFromSlice([]const ThunderstorePackageJson, allocator, json_bytes, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    var hits: std.ArrayList(ThunderstoreHit) = .empty;
    errdefer {
        for (hits.items) |*h| h.deinit(allocator);
        hits.deinit(allocator);
    }

    for (parsed.value) |pkg| {
        if (pkg.versions.len == 0) continue;
        const latest = pkg.versions[0];
        if (query.len > 0 and
            !containsIgnoreCase(pkg.full_name, query) and
            !containsIgnoreCase(pkg.name, query) and
            !containsIgnoreCase(latest.description, query))
        {
            continue;
        }

        var total_dl: u64 = 0;
        for (pkg.versions) |v| total_dl += v.downloads;

        try hits.append(allocator, .{
            .full_name = try allocator.dupe(u8, pkg.full_name),
            .owner = try allocator.dupe(u8, pkg.owner),
            .name = try allocator.dupe(u8, pkg.name),
            .latest_version = try allocator.dupe(u8, latest.version_number),
            .downloads = total_dl,
            .download_url = try allocator.dupe(u8, latest.download_url),
            .description = try allocator.dupe(u8, latest.description),
        });
    }

    std.mem.sort(ThunderstoreHit, hits.items, {}, moreDownloads);
    if (hits.items.len > limit) {
        for (hits.items[limit..]) |*h| h.deinit(allocator);
        hits.shrinkRetainingCapacity(limit);
    }

    return hits.toOwnedSlice(allocator);
}

pub fn fetchNexusModInfo(
    io: Io,
    allocator: Allocator,
    api_key: []const u8,
    domain: []const u8,
    mod_id: u64,
) !std.json.Parsed(NexusModInfo) {
    const url = try std.fmt.allocPrint(allocator, "https://api.nexusmods.com/v1/games/{s}/mods/{d}.json", .{ domain, mod_id });
    defer allocator.free(url);

    const priv = [_]http.Header{
        .{ .name = "apikey", .value = api_key },
    };
    const body = try httpGetAlloc(io, allocator, url, &priv);
    defer allocator.free(body);

    return parseNexusModInfo(allocator, body);
}

pub fn parseNexusModInfo(allocator: Allocator, json_bytes: []const u8) !std.json.Parsed(NexusModInfo) {
    return std.json.parseFromSlice(NexusModInfo, allocator, json_bytes, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
}

pub fn fetchNexusModFiles(
    io: Io,
    allocator: Allocator,
    api_key: []const u8,
    domain: []const u8,
    mod_id: u64,
) !std.json.Parsed(NexusFilesResponse) {
    const url = try std.fmt.allocPrint(allocator, "https://api.nexusmods.com/v1/games/{s}/mods/{d}/files.json", .{ domain, mod_id });
    defer allocator.free(url);

    const priv = [_]http.Header{
        .{ .name = "apikey", .value = api_key },
    };
    const body = try httpGetAlloc(io, allocator, url, &priv);
    defer allocator.free(body);

    return std.json.parseFromSlice(NexusFilesResponse, allocator, body, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
}

pub fn fetchNexusDownloadUrl(
    io: Io,
    allocator: Allocator,
    api_key: []const u8,
    domain: []const u8,
    mod_id: u64,
    file_id: u64,
) ![]u8 {
    const url = try std.fmt.allocPrint(
        allocator,
        "https://api.nexusmods.com/v1/games/{s}/mods/{d}/files/{d}/download_link.json",
        .{ domain, mod_id, file_id },
    );
    defer allocator.free(url);

    const priv = [_]http.Header{
        .{ .name = "apikey", .value = api_key },
    };

    var client: http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    var resp_buf: Io.Writer.Allocating = .init(allocator);
    defer resp_buf.deinit();

    const res = try client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &resp_buf.writer,
        .extra_headers = &.{
            .{ .name = "Accept", .value = "application/json" },
            .{ .name = "User-Agent", .value = "graft/0.1.0 (Linux; Zig)" },
        },
        .privileged_headers = &priv,
    });

    if (res.status == .forbidden) return error.NexusPremiumRequired;
    if (res.status == .unauthorized) return error.NexusUnauthorized;
    if (res.status != .ok) return error.HttpRequestFailed;

    const parsed = try std.json.parseFromSlice([]const NexusDownloadLink, allocator, resp_buf.written(), .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    if (parsed.value.len == 0 or parsed.value[0].URI.len == 0) return error.NoDownloadMirror;
    return allocator.dupe(u8, parsed.value[0].URI);
}

pub fn downloadFile(
    io: Io,
    allocator: Allocator,
    url: []const u8,
    dest_path: []const u8,
) !void {
    var client: http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    if (std.fs.path.dirname(dest_path)) |parent| {
        try paths.ensureDirPath(io, parent);
    }

    var file = if (std.fs.path.isAbsolute(dest_path))
        try Io.Dir.createFileAbsolute(io, dest_path, .{ .truncate = true })
    else
        try Io.Dir.cwd().createFile(io, dest_path, .{ .truncate = true });
    defer file.close(io);

    var write_buf: [16 * 1024]u8 = undefined;
    var fw = file.writer(io, &write_buf);

    const res = try client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &fw.interface,
        .extra_headers = &.{
            .{ .name = "User-Agent", .value = "graft/0.1.0 (Linux; Zig)" },
        },
    });
    try fw.interface.flush();

    if (res.status != .ok) return error.HttpRequestFailed;
}

fn httpGetAlloc(
    io: Io,
    allocator: Allocator,
    url: []const u8,
    privileged_headers: []const http.Header,
) ![]u8 {
    var client: http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    var resp_buf: Io.Writer.Allocating = .init(allocator);
    errdefer resp_buf.deinit();

    const res = try client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &resp_buf.writer,
        .extra_headers = &.{
            .{ .name = "Accept", .value = "application/json" },
            .{ .name = "User-Agent", .value = "graft/0.1.0 (Linux; Zig)" },
        },
        .privileged_headers = privileged_headers,
    });

    if (res.status == .unauthorized) return error.NexusUnauthorized;
    if (res.status == .forbidden) return error.NexusForbidden;
    if (res.status == .not_found) return error.RemoteNotFound;
    if (res.status != .ok) return error.HttpRequestFailed;

    return resp_buf.toOwnedSlice();
}

fn moreDownloads(_: void, a: ThunderstoreHit, b: ThunderstoreHit) bool {
    return a.downloads > b.downloads;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

test "parse Thunderstore search results and Nexus mod metadata offline" {
    const gpa = std.testing.allocator;

    const ts_json =
        \\[
        \\  {
        \\    "name": "BepInExPack",
        \\    "full_name": "BepInEx-BepInExPack",
        \\    "owner": "BepInEx",
        \\    "versions": [
        \\      {
        \\        "version_number": "5.4.2100",
        \\        "download_url": "https://thunderstore.io/package/download/BepInEx/BepInExPack/5.4.2100/",
        \\        "downloads": 500000,
        \\        "description": "BepInEx pack for Unity games"
        \\      }
        \\    ]
        \\  },
        \\  {
        \\    "name": "UnrelatedMod",
        \\    "full_name": "Someone-UnrelatedMod",
        \\    "owner": "Someone",
        \\    "versions": [
        \\      {
        \\        "version_number": "1.0.0",
        \\        "download_url": "https://example.invalid/u.zip",
        \\        "downloads": 10,
        \\        "description": "Other"
        \\      }
        \\    ]
        \\  }
        \\]
    ;

    const hits = try filterThunderstoreJson(gpa, ts_json, "bepinex", 10);
    defer {
        for (hits) |*h| h.deinit(gpa);
        gpa.free(hits);
    }
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqualStrings("BepInEx-BepInExPack", hits[0].full_name);
    try std.testing.expectEqual(@as(u64, 500000), hits[0].downloads);

    const nexus_json =
        \\{
        \\  "mod_id": 12604,
        \\  "name": "SkyUI",
        \\  "summary": "PC-friendly UI mod",
        \\  "version": "5.2SE",
        \\  "author": "schlangster",
        \\  "domain_name": "skyrimspecialedition"
        \\}
    ;
    const mod_info = try parseNexusModInfo(gpa, nexus_json);
    defer mod_info.deinit();
    try std.testing.expectEqual(@as(u64, 12604), mod_info.value.mod_id);
    try std.testing.expectEqualStrings("SkyUI", mod_info.value.name);
}
