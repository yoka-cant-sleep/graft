const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const model = @import("../model.zig");
const planner = @import("../planner.zig");
const deployer = @import("../deployer.zig");
const steam = @import("../steam.zig");
const steam_launch = @import("../steam_launch.zig");
const setup = @import("../setup.zig");
const store_mod = @import("../store.zig");
const term_mod = @import("term.zig");

const Screen = enum {
    game_menu,
    game_detail,
};

const Tab = enum(u8) {
    files = 0,
    conflicts = 1,
    diff = 2,
};

const ConfirmAction = enum {
    none,
    deploy,
    purge,
    bootstrap,
    apply_steam_launch,
};

const CardRect = struct {
    game_idx: usize,
    x1: usize,
    y1: usize,
    x2: usize,
    y2: usize,

    fn contains(self: CardRect, col: usize, row: usize) bool {
        return col >= self.x1 and col <= self.x2 and row >= self.y1 and row <= self.y2;
    }
};

const GameCardInfo = struct {
    slug: []u8,
    name: []u8,
    engine: []u8,
    strategy: []u8,
    mod_count: usize,
    enabled_count: usize,

    fn deinit(self: *GameCardInfo, allocator: Allocator) void {
        allocator.free(self.slug);
        allocator.free(self.name);
        allocator.free(self.engine);
        allocator.free(self.strategy);
        self.* = undefined;
    }
};

pub fn run(
    io: Io,
    allocator: Allocator,
    environ: *const std.process.Environ.Map,
    store: store_mod.Store,
    initial_game_slug: ?[]const u8,
) !void {
    var game_slugs = try store.listGameSlugs(allocator);
    defer store_mod.freeStringSlice(allocator, game_slugs);

    var status_msg_buf: [256]u8 = undefined;
    var status_msg: []const u8 = "Click a game card or press Enter to open | s: scan Steam | ?: help | q: quit";

    // Auto-scan & import Steam games on first launch when no games are registered yet!
    if (game_slugs.len == 0) {
        if (steam.scanAndImportSteam(io, allocator, environ, store, false)) |imported| {
            defer {
                for (imported) |*g| g.deinit(allocator);
                allocator.free(imported);
            }
            var added: usize = 0;
            for (imported) |g| {
                if (g.newly_added) added += 1;
            }
            if (added > 0) {
                store_mod.freeStringSlice(allocator, game_slugs);
                game_slugs = try store.listGameSlugs(allocator);
                status_msg = std.fmt.bufPrint(&status_msg_buf, "Auto-imported {d} Steam game(s)! Click any game card or press Enter to open.", .{added}) catch "Auto-imported Steam games!";
            }
        } else |_| {}
    }

    var term = try term_mod.Terminal.enterRaw(io);
    defer term.deinit();

    // Start in the Game Icon Menu by default, unless user explicitly passed `--game <slug>`
    var screen: Screen = .game_menu;
    var game_idx: usize = 0;
    if (initial_game_slug) |want| {
        for (game_slugs, 0..) |s, i| {
            if (std.mem.eql(u8, s, want)) {
                game_idx = i;
                screen = .game_detail;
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

    var frame: Io.Writer.Allocating = .init(allocator);
    defer frame.deinit();

    var card_rects: std.ArrayList(CardRect) = .empty;
    defer card_rects.deinit(allocator);

    while (true) {
        frame.clearRetainingCapacity();
        card_rects.clearRetainingCapacity();
        const size = term.getSize();

        if (game_slugs.len == 0) {
            try renderEmptyState(&frame.writer, size, status_msg);
            term.flush(frame.written());

            const key = (try term.readKey(200)) orelse continue;
            switch (key) {
                .ctrl_c, .esc => break,
                .char => |c| {
                    if (c == 'q') break;
                    if (c == 's' or c == 'r') {
                        const imported = steam.scanAndImportSteam(io, allocator, environ, store, false) catch |err| {
                            status_msg = std.fmt.bufPrint(&status_msg_buf, "Steam scan failed: {s}", .{@errorName(err)}) catch "Scan failed";
                            continue;
                        };
                        defer {
                            for (imported) |*g| g.deinit(allocator);
                            allocator.free(imported);
                        }
                        store_mod.freeStringSlice(allocator, game_slugs);
                        game_slugs = try store.listGameSlugs(allocator);
                        var added: usize = 0;
                        for (imported) |g| if (g.newly_added) {
                            added += 1;
                        };
                        status_msg = std.fmt.bufPrint(&status_msg_buf, "Steam scan: +{d} new game(s) added ({d} total).", .{ added, game_slugs.len }) catch "Steam scan complete.";
                    }
                },
                else => {},
            }
            continue;
        }

        if (game_idx >= game_slugs.len) game_idx = 0;

        // ============================================================
        // SCREEN 1: VISUAL GAME ICON LAUNCHER MENU (Clickable Grid!)
        // ============================================================
        if (screen == .game_menu) {
            const cards = try loadGameCards(allocator, store, game_slugs);
            defer {
                for (cards) |*c| c.deinit(allocator);
                allocator.free(cards);
            }

            const grid_cols = computeGridCols(size.cols);
            try renderGameMenu(&frame.writer, allocator, size, cards, game_idx, grid_cols, show_help, status_msg, &card_rects);
            term.flush(frame.written());

            const key = (try term.readKey(200)) orelse continue;
            if (show_help) {
                show_help = false;
                continue;
            }

            switch (key) {
                .ctrl_c => break,
                .enter => {
                    screen = .game_detail;
                    selected_mod = 0;
                    filter_buf.clearRetainingCapacity();
                    status_msg = "Click [< Games] or press Esc to switch games | Space toggle | d deploy | ? help";
                },
                .left => {
                    if (game_idx > 0) game_idx -= 1;
                },
                .right => {
                    if (game_idx + 1 < cards.len) game_idx += 1;
                },
                .up, .scroll_up => {
                    if (game_idx >= grid_cols) game_idx -= grid_cols else if (game_idx > 0) game_idx -= 1;
                },
                .down, .scroll_down => {
                    if (game_idx + grid_cols < cards.len) game_idx += grid_cols else if (game_idx + 1 < cards.len) game_idx += 1;
                },
                .mouse_click => |pos| {
                    // Check if user clicked the top-right [Scan Steam] button (row 1)
                    if (pos.row == 1 and pos.col >= @as(u16, @intCast(@max(size.cols, 20) - 16))) {
                        const imported = steam.scanAndImportSteam(io, allocator, environ, store, false) catch continue;
                        defer {
                            for (imported) |*g| g.deinit(allocator);
                            allocator.free(imported);
                        }
                        store_mod.freeStringSlice(allocator, game_slugs);
                        game_slugs = try store.listGameSlugs(allocator);
                        var added: usize = 0;
                        for (imported) |g| if (g.newly_added) {
                            added += 1;
                        };
                        status_msg = std.fmt.bufPrint(&status_msg_buf, "Steam scan: +{d} new game(s) ({d} total).", .{ added, game_slugs.len }) catch "Scanned.";
                        continue;
                    }
                    // Check if user clicked any Game Card -> select & enter it!
                    for (card_rects.items) |rect| {
                        if (rect.contains(pos.col, pos.row)) {
                            game_idx = rect.game_idx;
                            screen = .game_detail;
                            selected_mod = 0;
                            filter_buf.clearRetainingCapacity();
                            status_msg = "Click [< Games] or press Esc to switch games | Space toggle | d deploy | ? help";
                            break;
                        }
                    }
                },
                .char => |c| switch (c) {
                    'q' => break,
                    '?' => show_help = true,
                    'h' => if (game_idx > 0) {
                        game_idx -= 1;
                    },
                    'l' => if (game_idx + 1 < cards.len) {
                        game_idx += 1;
                    },
                    'k' => if (game_idx >= grid_cols) {
                        game_idx -= grid_cols;
                    } else if (game_idx > 0) {
                        game_idx -= 1;
                    },
                    'j' => if (game_idx + grid_cols < cards.len) {
                        game_idx += grid_cols;
                    } else if (game_idx + 1 < cards.len) {
                        game_idx += 1;
                    },
                    's', 'r' => {
                        const imported = steam.scanAndImportSteam(io, allocator, environ, store, false) catch |err| {
                            status_msg = std.fmt.bufPrint(&status_msg_buf, "Steam scan failed: {s}", .{@errorName(err)}) catch "Scan failed";
                            continue;
                        };
                        defer {
                            for (imported) |*g| g.deinit(allocator);
                            allocator.free(imported);
                        }
                        store_mod.freeStringSlice(allocator, game_slugs);
                        game_slugs = try store.listGameSlugs(allocator);
                        var added: usize = 0;
                        for (imported) |g| if (g.newly_added) {
                            added += 1;
                        };
                        status_msg = std.fmt.bufPrint(&status_msg_buf, "Steam scan: +{d} new game(s) imported ({d} total).", .{ added, game_slugs.len }) catch "Steam scan complete.";
                    },
                    else => {},
                },
                else => {},
            }
            continue;
        }

        // ============================================================
        // SCREEN 2: SELECTED GAME MOD MANAGER VIEW
        // ============================================================
        const active_slug = game_slugs[game_idx];

        const parsed_game = try store.loadGame(allocator, active_slug);
        defer parsed_game.deinit();
        const game = parsed_game.value;

        const parsed_prof = try store.loadProfile(allocator, active_slug, game.active_profile);
        defer parsed_prof.deinit();
        var prof_entries: std.ArrayList(model.ProfileEntry) = .empty;
        defer prof_entries.deinit(allocator);
        try prof_entries.appendSlice(allocator, parsed_prof.value.mods);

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

        const cols: usize = @max(size.cols, 40);
        const left_w: usize = @max((cols * 45) / 100, 22);
        const setup_status = setup.inspectSetupStatus(io, allocator, game);

        try renderMain(
            &frame.writer,
            size,
            game,
            setup_status,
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
                        } else if (confirm == .bootstrap) {
                            var outcome = setup.bootstrapGame(io, allocator, store, game, null) catch |err| {
                                status_msg = std.fmt.bufPrint(&status_msg_buf, "Setup failed: {s}", .{@errorName(err)}) catch "Setup failed";
                                confirm = .none;
                                continue;
                            };
                            defer outcome.deinit(allocator);
                            status_msg = std.fmt.bufPrint(&status_msg_buf, "{s}", .{outcome.message}) catch "Setup complete!";
                        } else if (confirm == .apply_steam_launch) {
                            var dll_scan = steam_launch.detectRequiredDllOverrides(io, allocator, game, current_profile, &mods_map, &.{}) catch |err| {
                                status_msg = std.fmt.bufPrint(&status_msg_buf, "DLL scan failed: {s}", .{@errorName(err)}) catch "Scan failed";
                                confirm = .none;
                                continue;
                            };
                            defer dll_scan.deinit(allocator);

                            if (dll_scan.dlls.len == 0) {
                                status_msg = "No proxy/injection DLL mods detected for this game.";
                            } else if (game.steam_app_id) |aid| {
                                var patch_res = steam_launch.applyToSteamLocalConfig(io, allocator, environ, aid, dll_scan.dlls) catch |err| {
                                    status_msg = std.fmt.bufPrint(&status_msg_buf, "Steam update failed: {s}", .{@errorName(err)}) catch "Steam update failed";
                                    confirm = .none;
                                    continue;
                                };
                                defer patch_res.deinit(allocator);

                                var updated_g = game;
                                updated_g.launch_hint = patch_res.final_launch_options;
                                store.saveGame(allocator, updated_g) catch {};

                                status_msg = if (patch_res.steam_running)
                                    std.fmt.bufPrint(&status_msg_buf, "Wrote Steam Launch Options (close Steam & press L again if Steam resets it): {s}", .{patch_res.final_launch_options}) catch "Updated Steam Launch Options."
                                else
                                    std.fmt.bufPrint(&status_msg_buf, "Updated Steam Launch Options: {s}", .{patch_res.final_launch_options}) catch "Updated Steam Launch Options.";
                            } else {
                                status_msg = "Non-Steam game: copy Launch hint from Files tab manually.";
                            }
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
                .esc, .enter => filter_mode = false,
                .backspace => _ = filter_buf.pop(),
                .ctrl_c => break,
                .char => |c| {
                    if (filter_buf.items.len < 64) try filter_buf.append(allocator, c);
                },
                else => {},
            }
            continue;
        }

        switch (key) {
            .ctrl_c => break,
            .esc => {
                screen = .game_menu;
                status_msg = "Click a game card or press Enter to open | s: scan Steam | ?: help | q: quit";
            },
            .up, .scroll_up => {
                if (selected_mod > 0) selected_mod -= 1;
            },
            .down, .scroll_down => {
                if (selected_mod + 1 < visible_indices.items.len) selected_mod += 1;
            },
            .tab => {
                active_tab = @enumFromInt((@intFromEnum(active_tab) + 1) % 3);
            },
            .mouse_click => |pos| {
                // Click "[< Games]" button on top-left of row 1
                if (pos.row == 1 and pos.col <= 12) {
                    screen = .game_menu;
                    status_msg = "Click a game card or press Enter to open | s: scan Steam | ?: help | q: quit";
                    continue;
                }
                // Click "[B: Install BepInEx / Create Paks Dir]" button on top-right of row 1
                if (pos.row == 1 and pos.col >= @as(u16, @intCast(cols -| (setup_status.action_label.len + 7)))) {
                    confirm = .bootstrap;
                    continue;
                }
                // Click inspector tabs on row 2 (right pane)
                if (pos.row == 2 and pos.col > left_w + 1) {
                    const rel_x = pos.col - (left_w + 1);
                    if (rel_x <= 11) {
                        active_tab = .files;
                    } else if (rel_x <= 28) {
                        active_tab = .conflicts;
                    } else {
                        active_tab = .diff;
                    }
                    continue;
                }
                // Click a mod row in the left pane (rows 3+)
                if (pos.row >= 3 and pos.col <= left_w) {
                    const row_idx = pos.row - 3;
                    if (row_idx < visible_indices.items.len) {
                        if (selected_mod == row_idx and pos.col <= 5) {
                            // Clicking the checkbox toggles mod enable/disable
                            const real_idx = visible_indices.items[selected_mod];
                            prof_entries.items[real_idx].enabled = !prof_entries.items[real_idx].enabled;
                            try store.saveProfile(allocator, active_slug, .{
                                .name = game.active_profile,
                                .mods = prof_entries.items,
                            });
                            status_msg = "Toggled mod state. Press 'd' to deploy.";
                        } else {
                            selected_mod = row_idx;
                        }
                    }
                }
            },
            .char => |c| switch (c) {
                'q' => break,
                'b', 'g' => {
                    screen = .game_menu;
                    status_msg = "Click a game card or press Enter to open | s: scan Steam | ?: help | q: quit";
                },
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
                'd' => confirm = .deploy,
                'u' => confirm = .purge,
                'B' => confirm = .bootstrap,
                'L' => confirm = .apply_steam_launch,
                's' => {
                    const imported = steam.scanAndImportSteam(io, allocator, environ, store, false) catch |err| {
                        status_msg = std.fmt.bufPrint(&status_msg_buf, "Steam scan failed: {s}", .{@errorName(err)}) catch "Scan failed";
                        continue;
                    };
                    defer {
                        for (imported) |*g| g.deinit(allocator);
                        allocator.free(imported);
                    }
                    store_mod.freeStringSlice(allocator, game_slugs);
                    game_slugs = try store.listGameSlugs(allocator);
                    var added: usize = 0;
                    for (imported) |g| if (g.newly_added) {
                        added += 1;
                    };
                    status_msg = std.fmt.bufPrint(&status_msg_buf, "Steam scan: +{d} new game(s) imported ({d} total).", .{ added, game_slugs.len }) catch "Steam scan complete.";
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

fn loadGameCards(allocator: Allocator, store: store_mod.Store, slugs: []const []u8) ![]GameCardInfo {
    var out: std.ArrayList(GameCardInfo) = .empty;
    errdefer {
        for (out.items) |*c| c.deinit(allocator);
        out.deinit(allocator);
    }

    for (slugs) |slug| {
        const pg = store.loadGame(allocator, slug) catch continue;
        defer pg.deinit();
        const g = pg.value;

        var total_mods: usize = 0;
        var enabled_mods: usize = 0;
        if (store.loadProfile(allocator, slug, g.active_profile)) |pp| {
            defer pp.deinit();
            total_mods = pp.value.mods.len;
            for (pp.value.mods) |e| {
                if (e.enabled) enabled_mods += 1;
            }
        } else |_| {}

        try out.append(allocator, .{
            .slug = try allocator.dupe(u8, g.slug),
            .name = try allocator.dupe(u8, g.name),
            .engine = try allocator.dupe(u8, g.engine),
            .strategy = try allocator.dupe(u8, g.mod_strategy),
            .mod_count = total_mods,
            .enabled_count = enabled_mods,
        });
    }
    return out.toOwnedSlice(allocator);
}

const card_w: usize = 28;
const card_h: usize = 9;
const card_gap_x: usize = 2;
const card_gap_y: usize = 1;

fn computeGridCols(term_cols: u16) usize {
    const usable: usize = if (term_cols > 4) term_cols - 4 else 28;
    const per_row = (usable + card_gap_x) / (card_w + card_gap_x);
    return @max(per_row, 1);
}

const EngineArt = struct {
    color: []const u8,
    line1: []const u8,
    line2: []const u8,
    line3: []const u8,
    badge: []const u8,
};

fn engineIconArt(eng: []const u8) EngineArt {
    if (std.mem.eql(u8, eng, "unreal4")) return .{
        .color = "\x1b[1;36m",
        .line1 = "  ╔═══╗  ",
        .line2 = "  ║ U4║  ",
        .line3 = "  ╚═╦═╝  ",
        .badge = "Unreal Engine 4",
    };
    if (std.mem.eql(u8, eng, "unreal5")) return .{
        .color = "\x1b[1;96m",
        .line1 = "  ╔═══╗  ",
        .line2 = "  ║ U5║  ",
        .line3 = "  ╚═╦═╝  ",
        .badge = "Unreal Engine 5",
    };
    if (std.mem.startsWith(u8, eng, "unity")) return .{
        .color = "\x1b[1;35m",
        .line1 = "   ╱▲╲   ",
        .line2 = "  ◀ █ ▶  ",
        .line3 = "   ╲▼╱   ",
        .badge = if (std.mem.eql(u8, eng, "unity-il2cpp")) "Unity IL2CPP" else "Unity Mono",
    };
    if (std.mem.eql(u8, eng, "rage-gtav")) return .{
        .color = "\x1b[1;33m",
        .line1 = "  ★ ★ ★  ",
        .line2 = "  [GTA]  ",
        .line3 = "  ═DLL═  ",
        .badge = "RAGE (GTA V)",
    };
    if (std.mem.eql(u8, eng, "creation")) return .{
        .color = "\x1b[1;32m",
        .line1 = "  ╭───╮  ",
        .line2 = "  │ ✦ │  ",
        .line3 = "  ╰─┬─╯  ",
        .badge = "Creation Engine",
    };
    if (std.mem.eql(u8, eng, "redengine4")) return .{
        .color = "\x1b[1;31m",
        .line1 = "  ▛▀▀▀▜  ",
        .line2 = "  ▌RED▐  ",
        .line3 = "  ▙▄▄▄▟  ",
        .badge = "REDengine 4",
    };
    if (std.mem.eql(u8, eng, "re-engine")) return .{
        .color = "\x1b[1;91m",
        .line1 = "  ╔═══╗  ",
        .line2 = "  ║RE ║  ",
        .line3 = "  ╚═══╝  ",
        .badge = "RE Engine",
    };
    if (std.mem.eql(u8, eng, "fromsoft")) return .{
        .color = "\x1b[1;33m",
        .line1 = "   ╭◯╮   ",
        .line2 = "  ─┼╬┼─  ",
        .line3 = "   ╰┴╯   ",
        .badge = "FromSoftware",
    };
    if (std.mem.eql(u8, eng, "divinity4")) return .{
        .color = "\x1b[1;95m",
        .line1 = "   ╱◆╲   ",
        .line2 = "  │BG3│  ",
        .line3 = "   ╲◆╱   ",
        .badge = "Divinity Engine",
    };
    if (std.mem.eql(u8, eng, "frostbite")) return .{
        .color = "\x1b[1;94m",
        .line1 = "  ✳───✳  ",
        .line2 = "  │ FB│  ",
        .line3 = "  ✳───✳  ",
        .badge = "Frostbite",
    };
    if (std.mem.eql(u8, eng, "cryengine")) return .{
        .color = "\x1b[1;36m",
        .line1 = "  ╱▀▀▀╲  ",
        .line2 = "  │CRY│  ",
        .line3 = "  ╲▄▄▄╱  ",
        .badge = "CryEngine",
    };
    if (std.mem.eql(u8, eng, "source2")) return .{
        .color = "\x1b[1;93m",
        .line1 = "  ╭───╮  ",
        .line2 = "  │λ 2│  ",
        .line3 = "  ╰───╯  ",
        .badge = "Source 2",
    };
    if (std.mem.eql(u8, eng, "source")) return .{
        .color = "\x1b[1;93m",
        .line1 = "  ╭───╮  ",
        .line2 = "  │ λ │  ",
        .line3 = "  ╰───╯  ",
        .badge = "Source Engine",
    };
    if (std.mem.eql(u8, eng, "monogame")) return .{
        .color = "\x1b[1;92m",
        .line1 = "  ┌───┐  ",
        .line2 = "  │M G│  ",
        .line3 = "  └───┘  ",
        .badge = "MonoGame / XNA",
    };
    if (std.mem.eql(u8, eng, "minecraft")) return .{
        .color = "\x1b[1;32m",
        .line1 = "  ▛▀▀▀▜  ",
        .line2 = "  ▌M C▐  ",
        .line3 = "  ▙▄▄▄▟  ",
        .badge = "Minecraft",
    };
    if (std.mem.eql(u8, eng, "rpgmaker")) return .{
        .color = "\x1b[1;35m",
        .line1 = "  ╔═══╗  ",
        .line2 = "  ║RPG║  ",
        .line3 = "  ╚═══╝  ",
        .badge = "RPG Maker",
    };
    if (std.mem.eql(u8, eng, "gamemaker")) return .{
        .color = "\x1b[1;92m",
        .line1 = "  ╱▲▲▲╲  ",
        .line2 = "  │G M│  ",
        .line3 = "  ╲▼▼▼╱  ",
        .badge = "GameMaker",
    };
    if (std.mem.eql(u8, eng, "idtech")) return .{
        .color = "\x1b[1;31m",
        .line1 = "  ▛▀▀▀▜  ",
        .line2 = "  ▌idT▐  ",
        .line3 = "  ▙▄▄▄▟  ",
        .badge = "id Tech",
    };
    if (std.mem.eql(u8, eng, "godot")) return .{
        .color = "\x1b[1;34m",
        .line1 = "  ▛▀▄▀▜  ",
        .line2 = "  ▌● ●▐  ",
        .line3 = "  ╰───╯  ",
        .badge = "Godot Engine",
    };
    return .{
        .color = "\x1b[1;37m",
        .line1 = "  ┌───┐  ",
        .line2 = "  │ ◈ │  ",
        .line3 = "  └───┘  ",
        .badge = "Generic Game",
    };
}

fn renderGameMenu(
    writer: *Io.Writer,
    allocator: Allocator,
    size: term_mod.Size,
    cards: []const GameCardInfo,
    selected_idx: usize,
    grid_cols: usize,
    show_help: bool,
    status_msg: []const u8,
    card_rects: *std.ArrayList(CardRect),
) !void {
    const cols: usize = @max(size.cols, 40);
    const rows: usize = @max(size.rows, 14);

    try writer.writeAll("\x1b[2J\x1b[H");

    // Row 1: Top Header Bar with clickable [Scan Steam] button on the right
    const btn = " [s: Scan Steam] ";
    const title_w = if (cols > btn.len) cols - btn.len else cols;
    var hdr_buf: [256]u8 = undefined;
    const hdr = std.fmt.bufPrint(&hdr_buf, " graft  |  Game Library ({d} game{s})  |  Click any game icon to open", .{
        cards.len,
        if (cards.len == 1) "" else "s",
    }) catch " graft | Game Library";

    try writer.writeAll("\x1b[1;30;46m");
    try term_mod.writeClipped(writer, hdr, title_w);
    if (cols > btn.len) {
        try writer.writeAll("\x1b[1;30;47m");
        try writer.writeAll(btn);
    }
    try writer.writeAll("\x1b[0m");

    if (show_help) {
        try term_mod.moveTo(writer, 4, 4);
        try writer.writeAll("\x1b[1;36mGame Library Menu Controls:\x1b[0m");
        const lines = [_][]const u8{
            "  Left-Click a game card     Open that game's mod manager",
            "  h/j/k/l or Arrow keys      Navigate game grid",
            "  Enter                      Open selected game",
            "  s (or click Scan Steam)    Scan Steam & auto-add new games",
            "  q / Ctrl-C                 Quit graft",
            "  (Press any key to close help)",
        };
        for (lines, 0..) |ln, i| {
            try term_mod.moveTo(writer, 6 + i, 4);
            try writer.writeAll(ln);
        }
    } else {
        const start_col: usize = 3;
        const start_row: usize = 3;

        for (cards, 0..) |card, idx| {
            const gcol = idx % grid_cols;
            const grow = idx / grid_cols;
            const x1 = start_col + gcol * (card_w + card_gap_x);
            const y1 = start_row + grow * (card_h + card_gap_y);
            const x2 = x1 + card_w - 1;
            const y2 = y1 + card_h - 1;

            if (y2 >= rows) break; // Keep footer unobstructed
            if (x2 > cols) continue;

            try card_rects.append(allocator, .{
                .game_idx = idx,
                .x1 = x1,
                .y1 = y1,
                .x2 = x2,
                .y2 = y2,
            });

            const is_sel = (idx == selected_idx);
            const art = engineIconArt(card.engine);
            const border_style = if (is_sel) "\x1b[1;36m" else "\x1b[2;37m";
            const inner_w = card_w - 2;

            // Top border
            try term_mod.moveTo(writer, y1, x1);
            try writer.writeAll(border_style);
            try writer.writeAll(if (is_sel) "┏" else "┌");
            var b: usize = 0;
            while (b < inner_w) : (b += 1) {
                try writer.writeAll(if (is_sel) "━" else "─");
            }
            try writer.writeAll(if (is_sel) "┓" else "┐");
            try writer.writeAll("\x1b[0m");

            // Icon rows (3 lines centered)
            const icon_lines = [_][]const u8{ art.line1, art.line2, art.line3 };
            for (icon_lines, 0..) |il, li| {
                try term_mod.moveTo(writer, y1 + 1 + li, x1);
                try writer.writeAll(border_style);
                try writer.writeAll(if (is_sel) "┃" else "│");
                try writer.writeAll("\x1b[0m");
                if (is_sel) try writer.writeAll("\x1b[48;5;236m");
                try writer.writeAll(art.color);
                // Center 9-col icon inside inner_w (26 cols) -> 8 spaces left, 9 icon, 9 spaces right
                try writer.splatByteAll(' ', 8);
                try writer.writeAll(il);
                try writer.splatByteAll(' ', inner_w - 17);
                try writer.writeAll("\x1b[0m");
                try writer.writeAll(border_style);
                try writer.writeAll(if (is_sel) "┃" else "│");
                try writer.writeAll("\x1b[0m");
            }

            // Divider inside card
            try term_mod.moveTo(writer, y1 + 4, x1);
            try writer.writeAll(border_style);
            try writer.writeAll(if (is_sel) "┣" else "├");
            b = 0;
            while (b < inner_w) : (b += 1) {
                try writer.writeAll("─");
            }
            try writer.writeAll(if (is_sel) "┫" else "┤");
            try writer.writeAll("\x1b[0m");

            // Row 5: Game Name
            try term_mod.moveTo(writer, y1 + 5, x1);
            try writer.writeAll(border_style);
            try writer.writeAll(if (is_sel) "┃" else "│");
            try writer.writeAll("\x1b[0m");
            if (is_sel) try writer.writeAll("\x1b[1;97;48;5;236m") else try writer.writeAll("\x1b[1m");
            try writer.writeByte(' ');
            try term_mod.writeClipped(writer, card.name, inner_w - 1);
            try writer.writeAll("\x1b[0m");
            try writer.writeAll(border_style);
            try writer.writeAll(if (is_sel) "┃" else "│");
            try writer.writeAll("\x1b[0m");

            // Row 6: Engine badge
            try term_mod.moveTo(writer, y1 + 6, x1);
            try writer.writeAll(border_style);
            try writer.writeAll(if (is_sel) "┃" else "│");
            try writer.writeAll("\x1b[0m");
            if (is_sel) try writer.writeAll("\x1b[48;5;236m");
            try writer.writeAll(art.color);
            try writer.writeByte(' ');
            try term_mod.writeClipped(writer, art.badge, inner_w - 1);
            try writer.writeAll("\x1b[0m");
            try writer.writeAll(border_style);
            try writer.writeAll(if (is_sel) "┃" else "│");
            try writer.writeAll("\x1b[0m");

            // Row 7: Mod count + strategy
            var meta_buf: [64]u8 = undefined;
            const meta_str = std.fmt.bufPrint(&meta_buf, "{d}/{d} mods | {s}", .{
                card.enabled_count, card.mod_count, card.strategy,
            }) catch "";
            try term_mod.moveTo(writer, y1 + 7, x1);
            try writer.writeAll(border_style);
            try writer.writeAll(if (is_sel) "┃" else "│");
            try writer.writeAll("\x1b[0m");
            if (is_sel) try writer.writeAll("\x1b[2;48;5;236m") else try writer.writeAll("\x1b[2m");
            try writer.writeByte(' ');
            try term_mod.writeClipped(writer, meta_str, inner_w - 1);
            try writer.writeAll("\x1b[0m");
            try writer.writeAll(border_style);
            try writer.writeAll(if (is_sel) "┃" else "│");
            try writer.writeAll("\x1b[0m");

            // Bottom border
            try term_mod.moveTo(writer, y2, x1);
            try writer.writeAll(border_style);
            try writer.writeAll(if (is_sel) "┗" else "└");
            b = 0;
            while (b < inner_w) : (b += 1) {
                try writer.writeAll(if (is_sel) "━" else "─");
            }
            try writer.writeAll(if (is_sel) "┛" else "┘");
            try writer.writeAll("\x1b[0m");
        }
    }

    // Footer bar
    try term_mod.moveTo(writer, rows, 1);
    try writer.writeAll("\x1b[7m");
    try term_mod.writeClipped(writer, status_msg, cols);
    try writer.writeAll("\x1b[0m");
}

fn renderEmptyState(writer: *Io.Writer, size: term_mod.Size, status_msg: []const u8) !void {
    try writer.writeAll("\x1b[2J\x1b[H");
    try writer.writeAll("\x1b[1;36m graft \x1b[0m\x1b[2m— Linux-Native Mod Manager (Zig)\x1b[0m\r\n\r\n");
    try writer.writeAll("  No Steam or custom games were found automatically.\r\n\r\n");
    try writer.writeAll("  Press 's' to scan Steam & auto-import games, or add one via CLI:\r\n");
    try writer.writeAll("    graft game scan\r\n");
    try writer.writeAll("    graft game add \"My Game\" --dir /path/to/game\r\n");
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
    setup_status: setup.SetupStatus,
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

    try writer.writeAll("\x1b[2J\x1b[H");

    // Row 1: Header Bar with clickable "[< Games]" on left and "[B: <Setup>]" on right
    const back_btn = " [< Games] ";
    var setup_btn_buf: [64]u8 = undefined;
    const setup_btn = std.fmt.bufPrint(&setup_btn_buf, " [B: {s}] ", .{setup_status.action_label}) catch " [B: Setup] ";
    const rem_w = if (cols > back_btn.len + setup_btn.len) cols - back_btn.len - setup_btn.len else 0;
    var hdr_buf: [256]u8 = undefined;
    const sync_str = if (plan.hasChanges()) "PENDING" else "SYNCED";
    const hdr = std.fmt.bufPrint(&hdr_buf, " {s} [{s}/{s}] | {s} | {s} ", .{
        game.name,
        game.engine,
        game.mod_strategy,
        profile.name,
        sync_str,
    }) catch " graft ";

    try writer.writeAll("\x1b[1;30;47m");
    try writer.writeAll(back_btn);
    try writer.writeAll("\x1b[1;30;46m");
    try term_mod.writeClipped(writer, hdr, rem_w);
    if (cols > back_btn.len + setup_btn.len) {
        if (setup_status.ready) {
            try writer.writeAll("\x1b[1;30;42m");
        } else {
            try writer.writeAll("\x1b[1;30;43m");
        }
        try writer.writeAll(setup_btn);
    }
    try writer.writeAll("\x1b[0m");

    const left_w: usize = @max((cols * 45) / 100, 22);
    const right_w: usize = cols - left_w - 1;
    const body_rows: usize = rows - 3;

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
    try writer.writeAll("\x1b[1;30;47m");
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
    try writer.writeAll("\x1b[1;30;47m");
    try term_mod.writeClipped(writer, right_hdr, right_w);
    try writer.writeAll("\x1b[0m");

    const sel_mod_id: ?[]const u8 = if (visible_indices.len > 0)
        profile.mods[visible_indices[selected_mod]].mod_id
    else
        null;

    var r: usize = 0;
    while (r < body_rows) : (r += 1) {
        try term_mod.moveTo(writer, 3 + r, 1);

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
            try term_mod.writeClipped(writer, " (no mods installed yet)", left_w);
            try writer.writeAll("\x1b[0m");
        } else {
            try writer.splatByteAll(' ', left_w);
        }

        try writer.writeAll("│");

        var rbuf: [256]u8 = undefined;
        var rline: []const u8 = "";
        var rstyle: []const u8 = "";

        if (show_help) {
            const help_lines = [_][]const u8{
                " Keybindings & Mouse:",
                "   Click [< Games] / Esc / g   Back to Game Icon Menu",
                "   j / k / Up / Down / Click   Select mod",
                "   J / K                       Move mod lower / higher priority",
                "   Space / Click [x]           Enable / disable selected mod",
                "   1 / 2 / 3 / Tab / Click     Switch Inspector tab",
                "   d                           Deploy active profile",
                "   u                           Purge game back to vanilla",
                "   B / Click top-right button  Install BepInEx or Create Unreal Paks/~mods",
                "   L                           Auto-write DLL WINEDLLOVERRIDES into Steam Launch Options",
                "   p                           Cycle active profile",
                "   s                           Scan Steam for new games",
                "   /                           Filter mods by name",
                "   q                           Quit",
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
                    } else if (r == 2) {
                        rline = std.fmt.bufPrint(&rbuf, " Loader     : {s}", .{setup_status.summary}) catch "";
                        rstyle = if (setup_status.ready) "\x1b[1;32m" else "\x1b[1;33m";
                    } else if (r == 3) {
                        rline = std.fmt.bufPrint(&rbuf, " Install dir: {s}", .{game.install_dir}) catch "";
                        rstyle = "\x1b[2m";
                    } else if (r == 4) {
                        rline = std.fmt.bufPrint(&rbuf, " Mod target : {s}", .{if (game.mod_subdir.len == 0) "." else game.mod_subdir}) catch "";
                        rstyle = "\x1b[2m";
                    } else if (r == 5) {
                        if (game.launch_hint) |hint| {
                            rline = std.fmt.bufPrint(&rbuf, " Launch hint: {s}", .{hint}) catch "";
                            rstyle = "\x1b[33m";
                        }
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
    var confirm_buf: [160]u8 = undefined;
    const footer = switch (confirm) {
        .deploy => " CONFIRM DEPLOY: Apply active profile to game directory? [y/N] ",
        .purge => " CONFIRM PURGE: Remove all deployed mods and restore vanilla backups? [y/N] ",
        .bootstrap => std.fmt.bufPrint(&confirm_buf, " CONFIRM SETUP: {s} for '{s}'? [y/N] ", .{ setup_status.action_label, game.name }) catch " CONFIRM SETUP? [y/N] ",
        .apply_steam_launch => std.fmt.bufPrint(&confirm_buf, " CONFIRM STEAM LAUNCH: Auto-detect DLL mods & write WINEDLLOVERRIDES into Steam for '{s}'? [y/N] ", .{game.name}) catch " CONFIRM STEAM LAUNCH? [y/N] ",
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
