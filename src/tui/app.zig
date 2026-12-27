const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const model = @import("../model.zig");
const planner = @import("../planner.zig");
const deployer = @import("../deployer.zig");
const store_mod = @import("../store.zig");
const term_mod = @import("term.zig");

const Tab = enum(u8) {
    files = 0,
    conflicts = 1,
    diff = 2,
};

const ConfirmAction = enum {
    none,
    deploy,
    purge,
};

pub fn run(
    io: Io,
    allocator: Allocator,
    store: store_mod.Store,
    initial_game_slug: ?[]const u8,
) !void {
    var game_slugs = try store.listGameSlugs(allocator);
    defer store_mod.freeStringSlice(allocator, game_slugs);

    var term = try term_mod.Terminal.enterRaw(io);
    defer term.deinit();

    var game_idx: usize = 0;
    if (initial_game_slug) |want| {
        for (game_slugs, 0..) |s, i| {
            if (std.mem.eql(u8, s, want)) {
                game_idx = i;
                break;
            }
        }
    }

    var selected_mod: usize = 0;
    var active_tab: Tab = .conflicts;
    var confirm: ConfirmAction = .none;
    var show_help = false;
    var filter_mode = false;
    var filter_buf: std.ArrayList(u8) = .empty;
    defer filter_buf.deinit(allocator);

    var status_msg_buf: [256]u8 = undefined;
    var status_msg: []const u8 = "Ready. Press '?' for help, 'q' to quit.";

    var frame: Io.Writer.Allocating = .init(allocator);
    defer frame.deinit();

    while (true) {
        frame.clearRetainingCapacity();
        const size = term.getSize();

        if (game_slugs.len == 0) {
            try renderEmptyState(&frame.writer, size, status_msg);
            term.flush(frame.written());

            const key = (try term.readKey(200)) orelse continue;
            switch (key) {
                .ctrl_c, .esc => break,
                .char => |c| {
                    if (c == 'q') break;
                    if (c == 'r') {
                        store_mod.freeStringSlice(allocator, game_slugs);
                        game_slugs = try store.listGameSlugs(allocator);
                        status_msg = "Rescanned games.";
                    }
                },
                else => {},
            }
            continue;
        }

        if (game_idx >= game_slugs.len) game_idx = 0;
        const active_slug = game_slugs[game_idx];

        const parsed_game = try store.loadGame(allocator, active_slug);
        defer parsed_game.deinit();
        const game = parsed_game.value;

        const parsed_prof = try store.loadProfile(allocator, active_slug, game.active_profile);
        defer parsed_prof.deinit();
        var prof_entries: std.ArrayList(model.ProfileEntry) = .empty;
        defer prof_entries.deinit(allocator);
        try prof_entries.appendSlice(allocator, parsed_prof.value.mods);

        // Load all ModMeta for active game
        const mod_ids = try store.listModIds(allocator, active_slug);
        defer store_mod.freeStringSlice(allocator, mod_ids);

        var parsed_mods: std.ArrayList(std.json.Parsed(model.ModMeta)) = .empty;
        defer {
            for (parsed_mods.items) |pm| pm.deinit();
            parsed_mods.deinit(allocator);
        }
        var mods_map: std.StringHashMapUnmanaged(model.ModMeta) = .empty;
        defer mods_map.deinit(allocator);

        for (mod_ids) |mid| {
            const pm = store.loadModMeta(allocator, active_slug, mid) catch continue;
            try parsed_mods.append(allocator, pm);
            try mods_map.put(allocator, pm.value.id, pm.value);
        }

        // Build filtered index view
        var visible_indices: std.ArrayList(usize) = .empty;
        defer visible_indices.deinit(allocator);
        for (prof_entries.items, 0..) |entry, idx| {
            if (filter_buf.items.len == 0) {
                try visible_indices.append(allocator, idx);
            } else {
                const mod_name = if (mods_map.get(entry.mod_id)) |m| m.name else entry.mod_id;
                if (containsIgnoreCase(mod_name, filter_buf.items) or containsIgnoreCase(entry.mod_id, filter_buf.items)) {
                    try visible_indices.append(allocator, idx);
                }
            }
        }
        if (visible_indices.items.len == 0) {
            selected_mod = 0;
        } else if (selected_mod >= visible_indices.items.len) {
            selected_mod = visible_indices.items.len - 1;
        }

        const current_profile: model.Profile = .{
            .name = game.active_profile,
            .mods = prof_entries.items,
        };

        const conflicts = try planner.analyzeConflicts(allocator, current_profile, &mods_map);
        defer {
            for (conflicts) |*c| c.deinit(allocator);
            allocator.free(conflicts);
        }

        const manifest_parsed = try store.loadManifest(allocator, active_slug);
        defer if (manifest_parsed) |mp| mp.deinit();
        const manifest_opt: ?model.DeploymentManifest = if (manifest_parsed) |mp| mp.value else null;

        var plan = try planner.computeDeployPlan(allocator, game.deploy_method, current_profile, &mods_map, manifest_opt);
        defer plan.deinit(allocator);

        try renderMain(
            &frame.writer,
            size,
            game,
            current_profile,
            visible_indices.items,
            selected_mod,
            &mods_map,
            conflicts,
            plan,
            active_tab,
            filter_mode,
            filter_buf.items,
            confirm,
            show_help,
            status_msg,
        );
        term.flush(frame.written());

        const key = (try term.readKey(200)) orelse continue;

        if (show_help) {
            show_help = false;
            continue;
        }

        if (confirm != .none) {
            switch (key) {
                .char => |c| {
                    if (c == 'y' or c == 'Y') {
                        if (confirm == .deploy) {
                            const sum = deployer.deployProfile(store, allocator, game, current_profile, &mods_map) catch |err| {
                                status_msg = std.fmt.bufPrint(&status_msg_buf, "Deploy failed: {s}", .{@errorName(err)}) catch "Deploy failed";
                                confirm = .none;
                                continue;
                            };
                            status_msg = std.fmt.bufPrint(&status_msg_buf, "Deployed {d} files ({d} unchanged, {d} removed, {d} backed up)", .{
                                sum.deployed, sum.unchanged, sum.removed, sum.backed_up,
                            }) catch "Deployed.";
                        } else if (confirm == .purge) {
                            const sum = deployer.purgeGame(store, allocator, game) catch |err| {
                                status_msg = std.fmt.bufPrint(&status_msg_buf, "Purge failed: {s}", .{@errorName(err)}) catch "Purge failed";
                                confirm = .none;
                                continue;
                            };
                            status_msg = std.fmt.bufPrint(&status_msg_buf, "Purged {d} managed files, restored {d} vanilla backups.", .{
                                sum.removed, sum.restored,
                            }) catch "Purged.";
                        }
                        confirm = .none;
                    } else {
                        confirm = .none;
                        status_msg = "Cancelled.";
                    }
                },
                .esc, .ctrl_c => {
                    confirm = .none;
                    status_msg = "Cancelled.";
                },
                else => {},
            }
            continue;
        }

        if (filter_mode) {
            switch (key) {
                .esc, .enter => {
                    filter_mode = false;
                },
                .backspace => {
                    _ = filter_buf.pop();
                },
                .ctrl_c => break,
                .char => |c| {
                    if (filter_buf.items.len < 64) {
                        try filter_buf.append(allocator, c);
                    }
                },
                else => {},
            }
            continue;
        }

        switch (key) {
            .ctrl_c => break,
            .up => {
                if (selected_mod > 0) selected_mod -= 1;
            },
            .down => {
                if (selected_mod + 1 < visible_indices.items.len) selected_mod += 1;
            },
            .tab => {
                active_tab = @enumFromInt((@intFromEnum(active_tab) + 1) % 3);
            },
            .char => |c| switch (c) {
                'q' => break,
                '?' => show_help = true,
                '/' => {
                    filter_mode = true;
                    status_msg = "Filter mods (Enter/Esc to finish)...";
                },
                '1' => active_tab = .files,
                '2' => active_tab = .conflicts,
                '3' => active_tab = .diff,
                'j' => {
                    if (selected_mod + 1 < visible_indices.items.len) selected_mod += 1;
                },
                'k' => {
                    if (selected_mod > 0) selected_mod -= 1;
                },
                ' ' => {
                    if (visible_indices.items.len > 0) {
                        const real_idx = visible_indices.items[selected_mod];
                        prof_entries.items[real_idx].enabled = !prof_entries.items[real_idx].enabled;
                        try store.saveProfile(allocator, active_slug, .{
                            .name = game.active_profile,
                            .mods = prof_entries.items,
                        });
                        status_msg = "Toggled mod state. Press 'd' to deploy.";
                    }
                },
                'K' => {
                    if (filter_buf.items.len == 0 and selected_mod > 0 and prof_entries.items.len > 1) {
                        std.mem.swap(model.ProfileEntry, &prof_entries.items[selected_mod], &prof_entries.items[selected_mod - 1]);
                        selected_mod -= 1;
                        try store.saveProfile(allocator, active_slug, .{
                            .name = game.active_profile,
                            .mods = prof_entries.items,
                        });
                        status_msg = "Moved mod earlier in load order.";
                    }
                },
                'J' => {
                    if (filter_buf.items.len == 0 and selected_mod + 1 < prof_entries.items.len) {
                        std.mem.swap(model.ProfileEntry, &prof_entries.items[selected_mod], &prof_entries.items[selected_mod + 1]);
                        selected_mod += 1;
                        try store.saveProfile(allocator, active_slug, .{
                            .name = game.active_profile,
                            .mods = prof_entries.items,
                        });
                        status_msg = "Moved mod later in load order (higher priority).";
                    }
                },
                'd' => {
                    confirm = .deploy;
                },
                'u' => {
                    confirm = .purge;
                },
                'g' => {
                    if (game_slugs.len > 1) {
                        game_idx = (game_idx + 1) % game_slugs.len;
                        selected_mod = 0;
                        filter_buf.clearRetainingCapacity();
                        status_msg = "Switched active game.";
                    } else {
                        status_msg = "Only one game registered. Add more via 'graft game add'.";
                    }
                },
                'p' => {
                    const profs = try store.listProfiles(allocator, active_slug);
                    defer store_mod.freeStringSlice(allocator, profs);
                    if (profs.len > 1) {
                        var cur_p: usize = 0;
                        for (profs, 0..) |pn, i| {
                            if (std.mem.eql(u8, pn, game.active_profile)) {
                                cur_p = i;
                                break;
                            }
                        }
                        const next_name = profs[(cur_p + 1) % profs.len];
                        var updated_game = game;
                        updated_game.active_profile = next_name;
                        try store.saveGame(allocator, updated_game);
                        selected_mod = 0;
                        status_msg = std.fmt.bufPrint(&status_msg_buf, "Switched profile to '{s}'. Press 'd' to deploy.", .{next_name}) catch "Switched profile.";
                    } else {
                        status_msg = "Only one profile exists. Create more via 'graft profile create'.";
                    }
                },
                else => {},
            },
            else => {},
        }
    }
}

fn renderEmptyState(writer: *Io.Writer, size: term_mod.Size, status_msg: []const u8) !void {
    try writer.writeAll("\x1b[2J\x1b[H");
    try writer.writeAll("\x1b[1;36m graft \x1b[0m\x1b[2m— Linux-Native Mod Manager (Zig)\x1b[0m\r\n\r\n");
    try writer.writeAll("  No games are registered yet.\r\n\r\n");
    try writer.writeAll("  Get started from the CLI:\r\n");
    try writer.writeAll("    graft game scan\r\n");
    try writer.writeAll("    graft game add \"My Game\" --dir /path/to/game --mod-subdir Data\r\n");
    try writer.writeAll("    graft mod install ./cool-mod.zip --game my-game --enable\r\n");
    try term_mod.moveTo(writer, size.rows, 1);
    try writer.writeAll("\x1b[7m");
    try term_mod.writeClipped(writer, status_msg, size.cols);
    try writer.writeAll("\x1b[0m");
}

fn renderMain(
    writer: *Io.Writer,
    size: term_mod.Size,
    game: model.Game,
    profile: model.Profile,
    visible_indices: []const usize,
    selected_mod: usize,
    mods_map: *const std.StringHashMapUnmanaged(model.ModMeta),
    conflicts: []const model.ConflictEntry,
    plan: planner.DeployPlan,
    active_tab: Tab,
    filter_mode: bool,
    filter_text: []const u8,
    confirm: ConfirmAction,
    show_help: bool,
    status_msg: []const u8,
) !void {
    const cols: usize = @max(size.cols, 40);
    const rows: usize = @max(size.rows, 12);

    try writer.writeAll("\x1b[H");

    // Row 1: Header Bar
    var hdr_buf: [256]u8 = undefined;
    const sync_str = if (plan.hasChanges()) "PENDING CHANGES" else "SYNCED";
    const hdr = std.fmt.bufPrint(&hdr_buf, " graft | {s} [{s}/{s}] | Profile: {s} | {s} ", .{
        game.name,
        game.engine,
        game.mod_strategy,
        profile.name,
        sync_str,
    }) catch " graft ";
    try writer.writeAll("\x1b[1;30;46m");
    try term_mod.writeClipped(writer, hdr, cols);
    try writer.writeAll("\x1b[0m");

    // Layout split: left 45%, divider 1 col, right remainder
    const left_w: usize = @max((cols * 45) / 100, 22);
    const right_w: usize = cols - left_w - 1;
    const body_rows: usize = rows - 3; // header + subheader + footer

    // Row 2: Column Headers
    try term_mod.moveTo(writer, 2, 1);
    var enabled_count: usize = 0;
    for (profile.mods) |m| {
        if (m.enabled) enabled_count += 1;
    }
    var left_hdr_buf: [128]u8 = undefined;
    const left_hdr = if (filter_mode or filter_text.len > 0)
        std.fmt.bufPrint(&left_hdr_buf, " Mods ({d}/{d})  /{s}", .{ enabled_count, profile.mods.len, filter_text }) catch " Mods"
    else
        std.fmt.bufPrint(&left_hdr_buf, " Mods ({d}/{d} enabled)", .{ enabled_count, profile.mods.len }) catch " Mods";
    try writer.writeAll("\x1b[1;37;44m");
    try term_mod.writeClipped(writer, left_hdr, left_w);
    try writer.writeAll("\x1b[0m│");

    var right_hdr_buf: [128]u8 = undefined;
    const right_hdr = std.fmt.bufPrint(&right_hdr_buf, " {s}1:Files{s}  {s}2:Conflicts({d}){s}  {s}3:Diff({d}){s}", .{
        if (active_tab == .files) "[" else " ",
        if (active_tab == .files) "]" else " ",
        if (active_tab == .conflicts) "[" else " ",
        conflicts.len,
        if (active_tab == .conflicts) "]" else " ",
        if (active_tab == .diff) "[" else " ",
        plan.deploy_files.len + plan.remove_managed.len,
        if (active_tab == .diff) "]" else " ",
    }) catch " Inspector";
    try writer.writeAll("\x1b[1;37;44m");
    try term_mod.writeClipped(writer, right_hdr, right_w);
    try writer.writeAll("\x1b[0m");

    // Determine currently selected mod metadata
    const sel_mod_id: ?[]const u8 = if (visible_indices.len > 0)
        profile.mods[visible_indices[selected_mod]].mod_id
    else
        null;

    // Body rows
    var r: usize = 0;
    while (r < body_rows) : (r += 1) {
        try term_mod.moveTo(writer, 3 + r, 1);

        // Left pane: mod entry
        if (r < visible_indices.len) {
            const real_idx = visible_indices[r];
            const entry = profile.mods[real_idx];
            const mod_name = if (mods_map.get(entry.mod_id)) |m| m.name else entry.mod_id;
            const c_count = countModConflicts(entry.mod_id, conflicts);

            var line_buf: [256]u8 = undefined;
            const line = if (c_count > 0)
                std.fmt.bufPrint(&line_buf, " {s} {d:0>2} {s} (!{d})", .{
                    if (entry.enabled) "[x]" else "[ ]",
                    real_idx + 1,
                    mod_name,
                    c_count,
                }) catch entry.mod_id
            else
                std.fmt.bufPrint(&line_buf, " {s} {d:0>2} {s}", .{
                    if (entry.enabled) "[x]" else "[ ]",
                    real_idx + 1,
                    mod_name,
                }) catch entry.mod_id;

            if (r == selected_mod) {
                try writer.writeAll("\x1b[1;30;47m");
                try term_mod.writeClipped(writer, line, left_w);
                try writer.writeAll("\x1b[0m");
            } else if (!entry.enabled) {
                try writer.writeAll("\x1b[2m");
                try term_mod.writeClipped(writer, line, left_w);
                try writer.writeAll("\x1b[0m");
            } else {
                try term_mod.writeClipped(writer, line, left_w);
            }
        } else if (r == 0 and visible_indices.len == 0) {
            try writer.writeAll("\x1b[2m");
            try term_mod.writeClipped(writer, " (no mods installed)", left_w);
            try writer.writeAll("\x1b[0m");
        } else {
            try writer.splatByteAll(' ', left_w);
        }

        try writer.writeAll("│");

        // Right pane: inspector content
        var rbuf: [256]u8 = undefined;
        var rline: []const u8 = "";
        var rstyle: []const u8 = "";

        if (show_help) {
            const help_lines = [_][]const u8{
                " Keybindings:",
                "   j / k, Up / Down  Navigate mods",
                "   J / K             Move mod lower / higher priority",
                "   Space             Enable / disable selected mod",
                "   1 / 2 / 3 / Tab   Switch Inspector tab",
                "   d                 Deploy active profile",
                "   u                 Purge game back to vanilla",
                "   g / p             Cycle active game / profile",
                "   /                 Filter mods by name",
                "   q                 Quit",
                "   (Press any key to close help)",
            };
            if (r < help_lines.len) rline = help_lines[r];
        } else {
            switch (active_tab) {
                .files => {
                    if (sel_mod_id) |mid| {
                        if (mods_map.get(mid)) |meta| {
                            if (r == 0) {
                                rline = std.fmt.bufPrint(&rbuf, " Mod: {s} ({d} files)", .{ meta.name, meta.files.len }) catch "";
                                rstyle = "\x1b[1;36m";
                            } else if (r - 1 < meta.files.len) {
                                const f = meta.files[r - 1];
                                rline = std.fmt.bufPrint(&rbuf, "  {s} ({d} B)", .{ f.rel_path, f.size }) catch f.rel_path;
                            }
                        }
                    } else if (r == 0) {
                        rline = " Select a mod to inspect staged files.";
                    }
                },
                .conflicts => {
                    if (conflicts.len == 0) {
                        if (r == 0) {
                            rline = " No file conflicts between enabled mods.";
                            rstyle = "\x1b[32m";
                        }
                    } else {
                        const idx = r / 2;
                        if (idx < conflicts.len) {
                            const c = conflicts[idx];
                            if (r % 2 == 0) {
                                rline = std.fmt.bufPrint(&rbuf, " ! {s}", .{c.rel_path}) catch c.rel_path;
                                rstyle = "\x1b[1;33m";
                            } else {
                                rline = std.fmt.bufPrint(&rbuf, "   winner: {s} (overrides {d} mod(s))", .{ c.winner_mod_id, c.loser_mod_ids.len }) catch "";
                                rstyle = "\x1b[2m";
                            }
                        }
                    }
                },
                .diff => {
                    if (!plan.hasChanges()) {
                        if (r == 0) {
                            rline = std.fmt.bufPrint(&rbuf, " Game directory is up to date ({d} files).", .{plan.unchanged_count}) catch "";
                            rstyle = "\x1b[32m";
                        }
                    } else if (r < plan.deploy_files.len) {
                        const item = plan.deploy_files[r];
                        rline = std.fmt.bufPrint(&rbuf, " + {s}  <- {s}", .{ item.rel_path, item.mod_id }) catch "";
                        rstyle = "\x1b[32m";
                    } else if (r - plan.deploy_files.len < plan.remove_managed.len) {
                        const rem = plan.remove_managed[r - plan.deploy_files.len];
                        rline = std.fmt.bufPrint(&rbuf, " - {s}", .{rem}) catch "";
                        rstyle = "\x1b[31m";
                    }
                },
            }
        }

        if (rstyle.len > 0) try writer.writeAll(rstyle);
        try term_mod.writeClipped(writer, rline, right_w);
        if (rstyle.len > 0) try writer.writeAll("\x1b[0m");
    }

    // Bottom status / confirmation bar
    try term_mod.moveTo(writer, rows, 1);
    const footer = switch (confirm) {
        .deploy => " CONFIRM DEPLOY: Apply active profile to game directory? [y/N] ",
        .purge => " CONFIRM PURGE: Remove all deployed mods and restore vanilla backups? [y/N] ",
        .none => status_msg,
    };
    if (confirm != .none) {
        try writer.writeAll("\x1b[1;30;43m");
    } else {
        try writer.writeAll("\x1b[7m");
    }
    try term_mod.writeClipped(writer, footer, cols);
    try writer.writeAll("\x1b[0m");
}

fn countModConflicts(mod_id: []const u8, conflicts: []const model.ConflictEntry) usize {
    var count: usize = 0;
    for (conflicts) |c| {
        if (std.mem.eql(u8, c.winner_mod_id, mod_id)) {
            count += 1;
            continue;
        }
        for (c.loser_mod_ids) |l| {
            if (std.mem.eql(u8, l, mod_id)) {
                count += 1;
                break;
            }
        }
    }
    return count;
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
