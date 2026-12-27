const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = std.Io.Dir;
const File = std.Io.File;
const model = @import("model.zig");
const paths = @import("paths.zig");
const presets = @import("presets.zig");
const store_mod = @import("store.zig");

pub const ArchiveFormat = enum {
    zip,
    tar_gz,
    tar,

    pub fn detect(path: []const u8) ?ArchiveFormat {
        if (endsWithIgnoreCase(path, ".zip")) return .zip;
        if (endsWithIgnoreCase(path, ".tar.gz") or endsWithIgnoreCase(path, ".tgz")) return .tar_gz;
        if (endsWithIgnoreCase(path, ".tar")) return .tar;
        return null;
    }
};

pub const ExtractResult = struct {
    archive_sha256: [64]u8,
    files: []OwnedModFile,

    pub fn deinit(self: *ExtractResult, allocator: Allocator) void {
        for (self.files) |*f| {
            allocator.free(f.rel_path);
        }
        allocator.free(self.files);
        self.* = undefined;
    }
};

pub const OwnedModFile = struct {
    rel_path: []u8,
    size: u64,
    sha256: [64]u8,
};

/// Validates an archive entry path against Zip-Slip / traversal attacks.
pub fn validateArchiveEntryPath(raw_name: []const u8) !void {
    if (raw_name.len == 0) return error.UnsafeArchivePath;
    if (raw_name[0] == '/' or raw_name[0] == '\\') return error.UnsafeArchivePath;
    if (std.mem.findScalar(u8, raw_name, 0) != null) return error.UnsafeArchivePath;

    var it = std.mem.splitAny(u8, raw_name, "/\\");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return error.UnsafeArchivePath;
    }
}

/// Extracts a supported archive into `dest_files_dir`, normalizes redundant root folders,
/// and returns SHA-256 indexed metadata for every extracted file.
pub fn extractAndIndex(
    io: Io,
    allocator: Allocator,
    archive_path: []const u8,
    dest_files_dir: []const u8,
    game_mod_subdir: []const u8,
) !ExtractResult {
    const format = ArchiveFormat.detect(archive_path) orelse return error.UnsupportedArchiveFormat;

    const archive_sha = try sha256FileHex(io, archive_path);

    // Extract into a fresh sibling staging dir first, then normalize into dest_files_dir.
    const raw_dir_path = try std.fmt.allocPrint(allocator, "{s}.extracting", .{dest_files_dir});
    defer allocator.free(raw_dir_path);

    if (store_mod.pathExists(io, raw_dir_path)) {
        try store_mod.deleteTreePath(io, raw_dir_path);
    }
    try paths.ensureDirPath(io, raw_dir_path);
    errdefer store_mod.deleteTreePath(io, raw_dir_path) catch {};

    switch (format) {
        .zip => try extractZipSafe(io, archive_path, raw_dir_path),
        .tar_gz => try extractTarGzSafe(io, archive_path, raw_dir_path),
        .tar => try extractTarSafe(io, archive_path, raw_dir_path),
    }

    // Smart root normalization:
    // 1. If there is a single top-level directory and it is NOT a known mod root, unwrap it.
    // 2. If the game has a mod_subdir (e.g. "Data") and the archive itself starts with that exact folder, strip it.
    var effective_root = try allocator.dupe(u8, raw_dir_path);
    defer allocator.free(effective_root);

    while (true) {
        const single = try findSingleChildDir(io, allocator, effective_root);
        const child_name = single orelse break;
        defer allocator.free(child_name);

        const matches_mod_subdir = game_mod_subdir.len > 0 and blk: {
            const first_seg = if (std.mem.findScalar(u8, game_mod_subdir, '/')) |idx|
                game_mod_subdir[0..idx]
            else
                game_mod_subdir;
            break :blk std.ascii.eqlIgnoreCase(child_name, first_seg);
        };

        const should_unwrap = matches_mod_subdir or !presets.isKnownModRoot(child_name, game_mod_subdir);
        if (!should_unwrap) break;

        const next_root = try std.fs.path.join(allocator, &.{ effective_root, child_name });
        allocator.free(effective_root);
        effective_root = next_root;

        if (matches_mod_subdir) break;
    }

    // Move normalized root to dest_files_dir
    if (store_mod.pathExists(io, dest_files_dir)) {
        try store_mod.deleteTreePath(io, dest_files_dir);
    }
    if (std.fs.path.dirname(dest_files_dir)) |parent| {
        try paths.ensureDirPath(io, parent);
    }

    if (std.mem.eql(u8, effective_root, raw_dir_path)) {
        try store_mod.renamePath(io, raw_dir_path, dest_files_dir);
    } else {
        try store_mod.renamePath(io, effective_root, dest_files_dir);
        try store_mod.deleteTreePath(io, raw_dir_path);
    }

    const files = try indexDirectoryFiles(io, allocator, dest_files_dir);
    return .{
        .archive_sha256 = archive_sha,
        .files = files,
    };
}

fn extractZipSafe(io: Io, archive_path: []const u8, dest_path: []const u8) !void {
    var file = try openFilePath(io, archive_path);
    defer file.close(io);

    var read_buf: [16 * 1024]u8 = undefined;
    var fr = file.reader(io, &read_buf);

    // First pass: validate EVERY entry path before extracting anything (strict Zip-Slip guard).
    var check_iter = try std.zip.Iterator.init(&fr);
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    while (try check_iter.next()) |entry| {
        const name = entry.getFilename(&fr, &name_buf, .{ .allow_backslashes = true }) catch |err| switch (err) {
            error.ZipBadFilename => return error.UnsafeArchivePath,
            else => return err,
        };
        try validateArchiveEntryPath(name);
    }

    // Second pass: safe extraction via std.zip
    try fr.seekTo(0);
    var dest_dir = try store_mod.openDirPath(io, dest_path, .{});
    defer dest_dir.close(io);

    try std.zip.extract(dest_dir, &fr, .{
        .allow_backslashes = true,
    });
}

fn extractTarGzSafe(io: Io, archive_path: []const u8, dest_path: []const u8) !void {
    var file = try openFilePath(io, archive_path);
    defer file.close(io);

    var read_buf: [16 * 1024]u8 = undefined;
    var fr = file.reader(io, &read_buf);

    var window_buf: [std.compress.flate.max_window_len]u8 = undefined;
    var decomp = std.compress.flate.Decompress.init(&fr.interface, .gzip, &window_buf);

    try extractTarReaderSafe(io, &decomp.reader, dest_path);
}

fn extractTarSafe(io: Io, archive_path: []const u8, dest_path: []const u8) !void {
    var file = try openFilePath(io, archive_path);
    defer file.close(io);

    var read_buf: [16 * 1024]u8 = undefined;
    var fr = file.reader(io, &read_buf);

    try extractTarReaderSafe(io, &fr.interface, dest_path);
}

fn extractTarReaderSafe(io: Io, reader: *Io.Reader, dest_path: []const u8) !void {
    var dest_dir = try store_mod.openDirPath(io, dest_path, .{});
    defer dest_dir.close(io);

    var file_name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var link_name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var it = std.tar.Iterator.init(reader, .{
        .file_name_buffer = &file_name_buf,
        .link_name_buffer = &link_name_buf,
    });

    while (try it.next()) |entry| {
        const clean_name = std.mem.trimStart(u8, entry.name, "./");
        if (clean_name.len == 0) continue;
        try validateArchiveEntryPath(clean_name);

        switch (entry.kind) {
            .directory => {
                try dest_dir.createDirPath(io, clean_name);
            },
            .file => {
                if (std.fs.path.dirname(clean_name)) |parent| {
                    try dest_dir.createDirPath(io, parent);
                }
                var out_file = try dest_dir.createFile(io, clean_name, .{ .truncate = true });
                defer out_file.close(io);
                var write_buf: [16 * 1024]u8 = undefined;
                var fw = out_file.writer(io, &write_buf);
                try it.streamRemaining(entry, &fw.interface);
                try fw.interface.flush();
            },
            .sym_link => {
                // Disallow symlinks inside untrusted mod archives to prevent symlink escape attacks.
                return error.UnsafeArchiveSymlink;
            },
        }
    }
}

fn findSingleChildDir(io: Io, allocator: Allocator, dir_path: []const u8) !?[]u8 {
    var dir = try store_mod.openDirPath(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    var single_dir: ?[]u8 = null;
    errdefer if (single_dir) |s| allocator.free(s);

    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        count += 1;
        if (count > 1 or entry.kind != .directory) {
            if (single_dir) |s| allocator.free(s);
            return null;
        }
        single_dir = try allocator.dupe(u8, entry.name);
    }
    return single_dir;
}

pub fn indexDirectoryFiles(io: Io, allocator: Allocator, root_dir_path: []const u8) ![]OwnedModFile {
    var out: std.ArrayList(OwnedModFile) = .empty;
    errdefer {
        for (out.items) |f| allocator.free(f.rel_path);
        out.deinit(allocator);
    }

    var dir = try store_mod.openDirPath(io, root_dir_path, .{ .iterate = true });
    defer dir.close(io);

    var walker = try dir.walk(allocator);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const abs_file = try std.fs.path.join(allocator, &.{ root_dir_path, entry.path });
        defer allocator.free(abs_file);

        const stat = try dir.statFile(io, entry.path, .{});
        const hash = try sha256FileHex(io, abs_file);

        try out.append(allocator, .{
            .rel_path = try allocator.dupe(u8, entry.path),
            .size = stat.size,
            .sha256 = hash,
        });
    }

    std.mem.sort(OwnedModFile, out.items, {}, lessThanModFile);
    return out.toOwnedSlice(allocator);
}

fn lessThanModFile(_: void, a: OwnedModFile, b: OwnedModFile) bool {
    return std.mem.lessThan(u8, a.rel_path, b.rel_path);
}

pub fn sha256FileHex(io: Io, path: []const u8) ![64]u8 {
    var file = try openFilePath(io, path);
    defer file.close(io);

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [32 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = try file.readPositional(io, &.{&buf}, offset);
        if (n == 0) break;
        hasher.update(buf[0..n]);
        offset += n;
    }

    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn openFilePath(io: Io, path: []const u8) !File {
    if (std.fs.path.isAbsolute(path)) {
        return Dir.openFileAbsolute(io, path, .{});
    }
    return Dir.cwd().openFile(io, path, .{});
}

fn endsWithIgnoreCase(haystack: []const u8, suffix: []const u8) bool {
    if (haystack.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[haystack.len - suffix.len ..], suffix);
}

/// Helper for tests: creates a valid uncompressed (STORE) ZIP file from path/content pairs.
pub fn writeTestZip(
    io: Io,
    allocator: Allocator,
    zip_path: []const u8,
    entries: []const struct { name: []const u8, data: []const u8 },
) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    const CentralRec = struct {
        name: []const u8,
        crc: u32,
        size: u32,
        local_offset: u32,
    };
    var records: std.ArrayList(CentralRec) = .empty;
    defer records.deinit(allocator);

    for (entries) |entry| {
        const offset: u32 = @intCast(out.items.len);
        const crc = std.hash.Crc32.hash(entry.data);
        const size: u32 = @intCast(entry.data.len);
        const name_len: u16 = @intCast(entry.name.len);

        // Local file header
        try out.appendSlice(allocator, &.{ 'P', 'K', 3, 4 });
        try appendIntLe(allocator, &out, u16, 20); // version needed
        try appendIntLe(allocator, &out, u16, 0); // flags
        try appendIntLe(allocator, &out, u16, 0); // compression: store
        try appendIntLe(allocator, &out, u16, 0); // mod time
        try appendIntLe(allocator, &out, u16, 0); // mod date
        try appendIntLe(allocator, &out, u32, crc);
        try appendIntLe(allocator, &out, u32, size);
        try appendIntLe(allocator, &out, u32, size);
        try appendIntLe(allocator, &out, u16, name_len);
        try appendIntLe(allocator, &out, u16, 0); // extra len
        try out.appendSlice(allocator, entry.name);
        try out.appendSlice(allocator, entry.data);

        try records.append(allocator, .{
            .name = entry.name,
            .crc = crc,
            .size = size,
            .local_offset = offset,
        });
    }

    const cd_offset: u32 = @intCast(out.items.len);
    for (records.items) |rec| {
        const name_len: u16 = @intCast(rec.name.len);
        try out.appendSlice(allocator, &.{ 'P', 'K', 1, 2 });
        try appendIntLe(allocator, &out, u16, 20); // version made by
        try appendIntLe(allocator, &out, u16, 20); // version needed
        try appendIntLe(allocator, &out, u16, 0); // flags
        try appendIntLe(allocator, &out, u16, 0); // compression: store
        try appendIntLe(allocator, &out, u16, 0); // mod time
        try appendIntLe(allocator, &out, u16, 0); // mod date
        try appendIntLe(allocator, &out, u32, rec.crc);
        try appendIntLe(allocator, &out, u32, rec.size);
        try appendIntLe(allocator, &out, u32, rec.size);
        try appendIntLe(allocator, &out, u16, name_len);
        try appendIntLe(allocator, &out, u16, 0); // extra len
        try appendIntLe(allocator, &out, u16, 0); // comment len
        try appendIntLe(allocator, &out, u16, 0); // disk start
        try appendIntLe(allocator, &out, u16, 0); // internal attrs
        try appendIntLe(allocator, &out, u32, 0); // external attrs
        try appendIntLe(allocator, &out, u32, rec.local_offset);
        try out.appendSlice(allocator, rec.name);
    }

    const cd_size: u32 = @intCast(out.items.len - cd_offset);
    const count: u16 = @intCast(records.items.len);

    // End of central directory
    try out.appendSlice(allocator, &.{ 'P', 'K', 5, 6 });
    try appendIntLe(allocator, &out, u16, 0);
    try appendIntLe(allocator, &out, u16, 0);
    try appendIntLe(allocator, &out, u16, count);
    try appendIntLe(allocator, &out, u16, count);
    try appendIntLe(allocator, &out, u32, cd_size);
    try appendIntLe(allocator, &out, u32, cd_offset);
    try appendIntLe(allocator, &out, u16, 0);

    try store_mod.writeFilePath(io, zip_path, out.items);
}

fn appendIntLe(allocator: Allocator, list: *std.ArrayList(u8), comptime T: type, value: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try list.appendSlice(allocator, &bytes);
}

test "zip extraction strips wrapper folder and rejects zip-slip" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &path_buf);
    const base = path_buf[0..base_len];

    // 1. Valid archive with wrapper folder + duplicate Data/ prefix
    const good_zip = try std.fs.path.join(gpa, &.{ base, "good.zip" });
    defer gpa.free(good_zip);
    try writeTestZip(io, gpa, good_zip, &.{
        .{ .name = "CoolMod-v1.0/Data/textures/rock.dds", .data = "ROCK_DATA" },
        .{ .name = "CoolMod-v1.0/Data/mod.esp", .data = "ESP_DATA" },
    });

    const dest = try std.fs.path.join(gpa, &.{ base, "staged" });
    defer gpa.free(dest);

    var res = try extractAndIndex(io, gpa, good_zip, dest, "Data");
    defer res.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 2), res.files.len);
    try std.testing.expectEqualStrings("mod.esp", res.files[0].rel_path);
    try std.testing.expectEqualStrings("textures/rock.dds", res.files[1].rel_path);

    // 2. Malicious Zip-Slip archive must be rejected before extraction
    const evil_zip = try std.fs.path.join(gpa, &.{ base, "evil.zip" });
    defer gpa.free(evil_zip);
    try writeTestZip(io, gpa, evil_zip, &.{
        .{ .name = "../../escape.txt", .data = "NOPE" },
    });

    const evil_dest = try std.fs.path.join(gpa, &.{ base, "evil-staged" });
    defer gpa.free(evil_dest);
    try std.testing.expectError(error.UnsafeArchivePath, extractAndIndex(io, gpa, evil_zip, evil_dest, "Data"));
}
