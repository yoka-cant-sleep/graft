const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = std.Io.Dir;
const model = @import("model.zig");
const store_mod = @import("store.zig");

/// Standard Windows proxy / injection DLLs that Wine/Proton loads as builtin by default
/// unless explicitly overridden with `WINEDLLOVERRIDES="<dll>=n,b"`.
pub const known_proxy_dlls = [_][]const u8{
    "winhttp",
    "dinput8",
    "version",
    "dwmapi",
    "dwrite",
    "winmm",
    "dxgi",
    "d3d8",
    "d3d9",
    "d3d10",
    "d3d11",
    "d3d12",
    "ddraw",
    "dsound",
    "xinput1_3",
    "xinput1_4",
    "xinput9_1_0",
    "bink2w64",
    "binkw64",
    "binkw32",
    "dbghelp",
    "iphlpapi",
    "msimg32",
    "wsock32",
    "ws2_32",
    "opengl32",
    "uxtheme",
    "propsys",
    "cryptsp",
    "hid",
    "nvapi64",
    "vorbisfile",
    "wininet",
    "msacm32",
    "shlwapi",
    "ole32",
    "oleaut32",
};

pub const DllScanResult = struct {
    dlls: [][]u8,
    launch_options: []u8,

    pub fn deinit(self: *DllScanResult, allocator: Allocator) void {
        store_mod.freeStringSlice(allocator, self.dlls);
        allocator.free(self.launch_options);
        self.* = undefined;
    }
};

pub const SteamPatchResult = struct {
    files_updated: usize = 0,
    steam_running: bool = false,
    final_launch_options: []u8,

    pub fn deinit(self: *SteamPatchResult, allocator: Allocator) void {
        allocator.free(self.final_launch_options);
        self.* = undefined;
    }
};

pub fn isKnownProxyDll(stem_lower: []const u8) bool {
    for (known_proxy_dlls) |k| {
        if (std.mem.eql(u8, stem_lower, k)) return true;
    }
    return false;
}

/// Scans enabled mods, the game install root (and Unreal Binaries/Win64), plus any `extra_dlls`
/// to build the deduplicated list of DLLs needing `WINEDLLOVERRIDES="...=n,b"`.
pub fn detectRequiredDllOverrides(
    io: Io,
    allocator: Allocator,
    game: model.Game,
    profile: model.Profile,
    mods_by_id: *const std.StringHashMapUnmanaged(model.ModMeta),
    extra_dlls: []const []const u8,
) !DllScanResult {
    var dlls: std.ArrayList([]u8) = .empty;
    errdefer {
        for (dlls.items) |d| allocator.free(d);
        dlls.deinit(allocator);
    }

    // 1. Scan enabled mods' staged files
    const target_is_root = game.mod_subdir.len == 0 or std.mem.eql(u8, game.mod_subdir, ".");
    for (profile.mods) |entry| {
        if (!entry.enabled) continue;
        const meta = mods_by_id.get(entry.mod_id) orelse continue;
        for (meta.files) |f| {
            if (!endsWithIgnoreCase(f.rel_path, ".dll")) continue;
            const base = std.fs.path.basename(f.rel_path);
            const stem = base[0 .. base.len - 4];
            if (stem.len == 0) continue;

            const lower = try allocLower(allocator, stem);
            defer allocator.free(lower);

            const is_top_level = std.mem.findAny(u8, f.rel_path, "/\\") == null;
            // Include every known Windows proxy DLL anywhere in a mod, PLUS any root-level DLL deployed into game root
            if (isKnownProxyDll(lower) or (target_is_root and is_top_level)) {
                try appendUnique(allocator, &dlls, lower);
            }
        }
    }

    // 2. Scan the game's install root for already-installed proxy DLLs (e.g. BepInEx winhttp.dll, MelonLoader version.dll, ScriptHookV dinput8.dll)
    try scanDirForProxyDlls(io, allocator, game.install_dir, &dlls);

    // 3. For Unreal games, also check <Project>/Binaries/Win64 for UE4SS dwmapi.dll / proxy DLLs
    if (std.mem.startsWith(u8, game.engine, "unreal")) {
        if (std.mem.findScalar(u8, game.mod_subdir, '/')) |idx| {
            if (idx > 0) {
                const win64 = try std.fs.path.join(allocator, &.{ game.install_dir, game.mod_subdir[0..idx], "Binaries", "Win64" });
                defer allocator.free(win64);
                try scanDirForProxyDlls(io, allocator, win64, &dlls);
            }
        }
    }

    // 4. Add any explicit user-supplied extra DLL names
    for (extra_dlls) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t");
        if (trimmed.len == 0) continue;
        const without_ext = if (endsWithIgnoreCase(trimmed, ".dll")) trimmed[0 .. trimmed.len - 4] else trimmed;
        if (without_ext.len == 0) continue;
        const lower = try allocLower(allocator, without_ext);
        defer allocator.free(lower);
        try appendUnique(allocator, &dlls, lower);
    }

    std.mem.sort([]u8, dlls.items, {}, lessThanStr);

    const launch_options = try formatLaunchOptions(allocator, dlls.items);
    return .{
        .dlls = try dlls.toOwnedSlice(allocator),
        .launch_options = launch_options,
    };
}

fn scanDirForProxyDlls(io: Io, allocator: Allocator, dir_path: []const u8, out: *std.ArrayList([]u8)) !void {
    var dir = store_mod.openDirPath(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!endsWithIgnoreCase(entry.name, ".dll")) continue;
        const stem = entry.name[0 .. entry.name.len - 4];
        if (stem.len == 0) continue;
        const lower = try allocLower(allocator, stem);
        defer allocator.free(lower);
        if (isKnownProxyDll(lower)) {
            try appendUnique(allocator, out, lower);
        }
    }
}

pub fn formatLaunchOptions(allocator: Allocator, dlls: []const []const u8) ![]u8 {
    if (dlls.len == 0) return allocator.dupe(u8, "");

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "WINEDLLOVERRIDES=\"");
    for (dlls, 0..) |d, i| {
        if (i > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, d);
    }
    try out.appendSlice(allocator, "=n,b\" %command%");
    return out.toOwnedSlice(allocator);
}

/// Merges `dlls` into an existing Steam LaunchOptions string without clobbering
/// user prefixes/flags like `gamemoderun`, `mangohud`, or trailing game flags (`-dx11`).
pub fn mergeLaunchOptions(allocator: Allocator, existing: []const u8, dlls: []const []const u8) ![]u8 {
    if (dlls.len == 0) return allocator.dupe(u8, existing);

    // Collect merged DLL set (existing WINEDLLOVERRIDES + new dlls)
    var merged_dlls: std.ArrayList([]u8) = .empty;
    defer {
        for (merged_dlls.items) |d| allocator.free(d);
        merged_dlls.deinit(allocator);
    }
    for (dlls) |d| try appendUnique(allocator, &merged_dlls, d);

    // Strip any existing WINEDLLOVERRIDES=... token (keeping any DLLs listed inside it)
    var rest: std.ArrayList(u8) = .empty;
    defer rest.deinit(allocator);

    var i: usize = 0;
    const prefix = "WINEDLLOVERRIDES=";
    while (i < existing.len) {
        if (std.mem.startsWith(u8, existing[i..], prefix)) {
            i += prefix.len;
            var val_start = i;
            var val_end = i;
            if (i < existing.len and (existing[i] == '"' or existing[i] == '\'')) {
                const quote = existing[i];
                i += 1;
                val_start = i;
                while (i < existing.len and existing[i] != quote) : (i += 1) {}
                val_end = i;
                if (i < existing.len) i += 1;
            } else {
                while (i < existing.len and existing[i] != ' ' and existing[i] != '\t') : (i += 1) {}
                val_end = i;
            }
            // Extract existing DLL names from semicolon-separated rules like "foo,bar=n,b;baz=n,b"
            const old_val = existing[val_start..val_end];
            var semi_it = std.mem.splitScalar(u8, old_val, ';');
            while (semi_it.next()) |chunk| {
                const eq = std.mem.findScalar(u8, chunk, '=') orelse chunk.len;
                var comma_it = std.mem.splitScalar(u8, chunk[0..eq], ',');
                while (comma_it.next()) |name| {
                    const clean = std.mem.trim(u8, name, " \t");
                    if (clean.len > 0) {
                        const lower = try allocLower(allocator, clean);
                        defer allocator.free(lower);
                        try appendUnique(allocator, &merged_dlls, lower);
                    }
                }
            }
            while (i < existing.len and (existing[i] == ' ' or existing[i] == '\t')) : (i += 1) {}
        } else {
            try rest.append(allocator, existing[i]);
            i += 1;
        }
    }

    std.mem.sort([]u8, merged_dlls.items, {}, lessThanStr);

    var override_buf: std.ArrayList(u8) = .empty;
    defer override_buf.deinit(allocator);
    try override_buf.appendSlice(allocator, "WINEDLLOVERRIDES=\"");
    for (merged_dlls.items, 0..) |d, idx| {
        if (idx > 0) try override_buf.append(allocator, ',');
        try override_buf.appendSlice(allocator, d);
    }
    try override_buf.appendSlice(allocator, "=n,b\"");

    const trimmed_rest = std.mem.trim(u8, rest.items, " \t");
    if (trimmed_rest.len == 0) {
        return std.fmt.allocPrint(allocator, "{s} %command%", .{override_buf.items});
    }
    if (std.mem.find(u8, trimmed_rest, "%command%") != null) {
        return std.fmt.allocPrint(allocator, "{s} {s}", .{ override_buf.items, trimmed_rest });
    }
    return std.fmt.allocPrint(allocator, "{s} %command% {s}", .{ override_buf.items, trimmed_rest });
}

/// Surgically updates or inserts `"LaunchOptions"` for `app_id` strictly inside Steam's `"apps"` block.
/// Preserves every other line, tab indentation, and section of `localconfig.vdf` untouched.
pub fn patchLocalConfigVdf(
    allocator: Allocator,
    vdf_content: []const u8,
    app_id: u32,
    dlls: []const []const u8,
) !struct { patched: []u8, final_options: []u8 } {
    var app_id_buf: [32]u8 = undefined;
    const app_id_str = try std.fmt.bufPrint(&app_id_buf, "{d}", .{app_id});

    var depth: usize = 0;
    var apps_depth: ?usize = null;
    var in_target_app_depth: ?usize = null;

    var target_app_open_brace_end: ?usize = null;
    var apps_close_brace_pos: ?usize = null;
    var existing_lo_line_start: ?usize = null;
    var existing_lo_line_end: ?usize = null;
    var existing_lo_val: ?[]u8 = null;
    defer if (existing_lo_val) |v| allocator.free(v);

    var last_key: ?[]const u8 = null;
    var line_start: usize = 0;
    var pos: usize = 0;

    while (pos < vdf_content.len) {
        const nl = std.mem.findScalarPos(u8, vdf_content, pos, '\n') orelse vdf_content.len;
        const line = vdf_content[pos..nl];
        const line_end = if (nl < vdf_content.len) nl + 1 else nl;
        line_start = pos;

        const trimmed = std.mem.trim(u8, line, " \t\r");

        if (std.mem.eql(u8, trimmed, "{")) {
            depth += 1;
            if (apps_depth == null and last_key != null and std.ascii.eqlIgnoreCase(last_key.?, "apps")) {
                apps_depth = depth;
            } else if (apps_depth != null and depth == apps_depth.? + 1 and last_key != null and std.mem.eql(u8, last_key.?, app_id_str)) {
                in_target_app_depth = depth;
                target_app_open_brace_end = line_end;
            }
            last_key = null;
        } else if (std.mem.eql(u8, trimmed, "}")) {
            if (in_target_app_depth != null and depth == in_target_app_depth.?) {
                in_target_app_depth = null;
            }
            if (apps_depth != null and depth == apps_depth.?) {
                apps_close_brace_pos = line_start;
                apps_depth = null;
            }
            if (depth > 0) depth -= 1;
            last_key = null;
        } else if (parseVdfLine(trimmed)) |kv| {
            if (kv.val == null) {
                last_key = kv.key;
            } else {
                last_key = null;
                if (in_target_app_depth != null and depth == in_target_app_depth.? and std.ascii.eqlIgnoreCase(kv.key, "LaunchOptions")) {
                    existing_lo_line_start = line_start;
                    existing_lo_line_end = line_end;
                    if (existing_lo_val) |prev| allocator.free(prev);
                    existing_lo_val = try unescapeVdfString(allocator, kv.val.?);
                }
            }
        }

        pos = line_end;
    }

    const final_options = try mergeLaunchOptions(allocator, existing_lo_val orelse "", dlls);
    errdefer allocator.free(final_options);

    const escaped = try escapeVdfString(allocator, final_options);
    defer allocator.free(escaped);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (existing_lo_line_start != null and existing_lo_line_end != null) {
        // Case A: Replace existing LaunchOptions line in-place
        try out.appendSlice(allocator, vdf_content[0..existing_lo_line_start.?]);
        try out.appendSlice(allocator, "\t\t\t\t\t\t\"LaunchOptions\"\t\t\"");
        try out.appendSlice(allocator, escaped);
        try out.appendSlice(allocator, "\"\n");
        try out.appendSlice(allocator, vdf_content[existing_lo_line_end.?..]);
    } else if (target_app_open_brace_end) |insert_at| {
        // Case B: Insert LaunchOptions right inside existing "<appid>" { ... }
        try out.appendSlice(allocator, vdf_content[0..insert_at]);
        try out.appendSlice(allocator, "\t\t\t\t\t\t\"LaunchOptions\"\t\t\"");
        try out.appendSlice(allocator, escaped);
        try out.appendSlice(allocator, "\"\n");
        try out.appendSlice(allocator, vdf_content[insert_at..]);
    } else if (apps_close_brace_pos) |close_at| {
        // Case C: App block doesn't exist yet inside "apps" -> add clean block before closing brace
        try out.appendSlice(allocator, vdf_content[0..close_at]);
        try out.appendSlice(allocator, "\t\t\t\t\t\"");
        try out.appendSlice(allocator, app_id_str);
        try out.appendSlice(allocator, "\"\n\t\t\t\t\t{\n\t\t\t\t\t\t\"LaunchOptions\"\t\t\"");
        try out.appendSlice(allocator, escaped);
        try out.appendSlice(allocator, "\"\n\t\t\t\t\t}\n");
        try out.appendSlice(allocator, vdf_content[close_at..]);
    } else {
        return error.SteamAppsSectionNotFound;
    }

    return .{
        .patched = try out.toOwnedSlice(allocator),
        .final_options = final_options,
    };
}

/// Applies DLL overrides directly into every Steam user's `localconfig.vdf` on Linux.
/// Saves an automatic `.graft.bak` backup before modifying any file.
pub fn applyToSteamLocalConfig(
    io: Io,
    allocator: Allocator,
    environ: *const std.process.Environ.Map,
    app_id: u32,
    dlls: []const []const u8,
) !SteamPatchResult {
    const home = environ.get("HOME") orelse return error.HomeNotSet;
    const steam_running = isSteamRunning(io, allocator, home);

    const roots = [_][]const u8{
        ".local/share/Steam/userdata",
        ".steam/steam/userdata",
        ".var/app/com.valvesoftware.Steam/.local/share/Steam/userdata",
    };

    var updated_paths: std.ArrayList([]u8) = .empty;
    defer {
        for (updated_paths.items) |p| allocator.free(p);
        updated_paths.deinit(allocator);
    }

    var last_final: ?[]u8 = null;
    errdefer if (last_final) |f| allocator.free(f);

    for (roots) |rel| {
        const udata = try std.fs.path.join(allocator, &.{ home, rel });
        defer allocator.free(udata);

        var dir = store_mod.openDirPath(io, udata, .{ .iterate = true }) catch continue;
        defer dir.close(io);

        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            const cfg_path = try std.fs.path.join(allocator, &.{ udata, entry.name, "config", "localconfig.vdf" });
            defer allocator.free(cfg_path);
            if (!store_mod.pathExists(io, cfg_path)) continue;

            // Resolve canonical realpath so `.local/share/Steam` and `.steam/steam` symlink don't patch twice
            var rbuf: [std.fs.max_path_bytes]u8 = undefined;
            const rlen = Dir.realPathFileAbsolute(io, cfg_path, &rbuf) catch continue;
            const real_cfg = rbuf[0..rlen];

            var seen = false;
            for (updated_paths.items) |prev| {
                if (std.mem.eql(u8, prev, real_cfg)) {
                    seen = true;
                    break;
                }
            }
            if (seen) continue;

            const original = try store_mod.readFilePathAlloc(io, allocator, real_cfg);
            defer allocator.free(original);

            const res = try patchLocalConfigVdf(allocator, original, app_id, dlls);
            defer allocator.free(res.patched);

            // Preserve original pre-graft backup once
            const bak_path = try std.fmt.allocPrint(allocator, "{s}.graft.bak", .{real_cfg});
            defer allocator.free(bak_path);
            if (!store_mod.pathExists(io, bak_path)) {
                try store_mod.writeFilePath(io, bak_path, original);
            }

            // Atomic write: temp + rename
            const tmp_path = try std.fmt.allocPrint(allocator, "{s}.graft.tmp", .{real_cfg});
            defer allocator.free(tmp_path);
            try store_mod.writeFilePath(io, tmp_path, res.patched);
            try store_mod.renamePath(io, tmp_path, real_cfg);

            try updated_paths.append(allocator, try allocator.dupe(u8, real_cfg));
            if (last_final) |prev| allocator.free(prev);
            last_final = res.final_options;
        }
    }

    if (updated_paths.items.len == 0) return error.SteamLocalConfigNotFound;

    return .{
        .files_updated = updated_paths.items.len,
        .steam_running = steam_running,
        .final_launch_options = last_final orelse try formatLaunchOptions(allocator, dlls),
    };
}

fn isSteamRunning(io: Io, allocator: Allocator, home: []const u8) bool {
    const pid_path = std.fs.path.join(allocator, &.{ home, ".steam", "steam.pid" }) catch return false;
    defer allocator.free(pid_path);
    const pid_bytes = store_mod.readFilePathAlloc(io, allocator, pid_path) catch return false;
    defer allocator.free(pid_bytes);
    const pid_str = std.mem.trim(u8, pid_bytes, " \t\r\n");
    if (pid_str.len == 0) return false;

    const proc_path = std.fmt.allocPrint(allocator, "/proc/{s}", .{pid_str}) catch return false;
    defer allocator.free(proc_path);
    return store_mod.pathExists(io, proc_path);
}

const VdfLine = struct {
    key: []const u8,
    val: ?[]const u8,
};

fn parseVdfLine(trimmed: []const u8) ?VdfLine {
    if (trimmed.len < 2 or trimmed[0] != '"') return null;
    const key_end = findClosingQuote(trimmed, 1) orelse return null;
    const key = trimmed[1..key_end];

    var i = key_end + 1;
    while (i < trimmed.len and (trimmed[i] == ' ' or trimmed[i] == '\t')) : (i += 1) {}
    if (i >= trimmed.len) return .{ .key = key, .val = null };
    if (trimmed[i] != '"') return null;
    const val_end = findClosingQuote(trimmed, i + 1) orelse return null;
    return .{ .key = key, .val = trimmed[i + 1 .. val_end] };
}

fn findClosingQuote(s: []const u8, start: usize) ?usize {
    var i = start;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len) {
            i += 1;
            continue;
        }
        if (s[i] == '"') return i;
    }
    return null;
}

fn escapeVdfString(allocator: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (raw) |c| {
        if (c == '"' or c == '\\') try out.append(allocator, '\\');
        try out.append(allocator, c);
    }
    return out.toOwnedSlice(allocator);
}

fn unescapeVdfString(allocator: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            i += 1;
            try out.append(allocator, raw[i]);
        } else {
            try out.append(allocator, raw[i]);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn allocLower(allocator: Allocator, s: []const u8) ![]u8 {
    const buf = try allocator.alloc(u8, s.len);
    for (s, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return buf;
}

fn appendUnique(allocator: Allocator, list: *std.ArrayList([]u8), value: []const u8) !void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, value)) return;
    }
    try list.append(allocator, try allocator.dupe(u8, value));
}

fn endsWithIgnoreCase(haystack: []const u8, suffix: []const u8) bool {
    if (haystack.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[haystack.len - suffix.len ..], suffix);
}

fn lessThanStr(_: void, a: []u8, b: []u8) bool {
    return std.mem.lessThan(u8, a, b);
}

test "mergeLaunchOptions preserves existing flags and deduplicates DLL overrides" {
    const gpa = std.testing.allocator;

    const m1 = try mergeLaunchOptions(gpa, "gamemoderun mangohud %command% -dx11", &.{ "dinput8", "winhttp" });
    defer gpa.free(m1);
    try std.testing.expectEqualStrings("WINEDLLOVERRIDES=\"dinput8,winhttp=n,b\" gamemoderun mangohud %command% -dx11", m1);

    const m2 = try mergeLaunchOptions(gpa, "WINEDLLOVERRIDES=\"winhttp=n,b\" mangohud %command%", &.{ "dinput8", "winhttp" });
    defer gpa.free(m2);
    try std.testing.expectEqualStrings("WINEDLLOVERRIDES=\"dinput8,winhttp=n,b\" mangohud %command%", m2);
}

test "patchLocalConfigVdf surgically inserts and updates LaunchOptions strictly inside apps block" {
    const gpa = std.testing.allocator;
    const sample_vdf =
        \\"UserLocalConfigStore"
        \\{
        \\    "Software"
        \\    {
        \\        "Valve"
        \\        {
        \\            "Steam"
        \\            {
        \\                "apps"
        \\                {
        \\                    "2881650"
        \\                    {
        \\                        "LastPlayed"        "1790277625"
        \\                    }
        \\                }
        \\            }
        \\        }
        \\    }
        \\    "OtherSection"
        \\    {
        \\        "2881650"        "unrelated-blob"
        \\    }
        \\}
        \\
    ;

    // 1. Insert fresh LaunchOptions into existing 2881650 block
    const res1 = try patchLocalConfigVdf(gpa, sample_vdf, 2881650, &.{"winhttp"});
    defer gpa.free(res1.patched);
    defer gpa.free(res1.final_options);
    try std.testing.expectEqualStrings("WINEDLLOVERRIDES=\"winhttp=n,b\" %command%", res1.final_options);
    try std.testing.expect(std.mem.find(u8, res1.patched, "\"LaunchOptions\"\t\t\"WINEDLLOVERRIDES=\\\"winhttp=n,b\\\" %command%\"") != null);
    try std.testing.expect(std.mem.find(u8, res1.patched, "\"2881650\"        \"unrelated-blob\"") != null);

    // 2. Update existing LaunchOptions by merging a second DLL (dinput8)
    const res2 = try patchLocalConfigVdf(gpa, res1.patched, 2881650, &.{"dinput8"});
    defer gpa.free(res2.patched);
    defer gpa.free(res2.final_options);
    try std.testing.expectEqualStrings("WINEDLLOVERRIDES=\"dinput8,winhttp=n,b\" %command%", res2.final_options);
    try std.testing.expect(std.mem.find(u8, res2.patched, "WINEDLLOVERRIDES=\\\"dinput8,winhttp=n,b\\\" %command%") != null);
}
