const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const File = std.Io.File;
const model = @import("model.zig");
const paths = @import("paths.zig");
const presets = @import("presets.zig");
const store_mod = @import("store.zig");
const steam = @import("steam.zig");
const steam_launch = @import("steam_launch.zig");
const engine = @import("engine.zig");
const setup = @import("setup.zig");
const providers = @import("providers.zig");
const archive = @import("archive.zig");
const planner = @import("planner.zig");
const deployer = @import("deployer.zig");
const pack = @import("pack.zig");
const verify = @import("verify.zig");
const nxm = @import("nxm.zig");
const tui = @import("tui/app.zig");

pub const version = "0.3.0";

pub fn run(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var stdout_buf: [8192]u8 = undefined;
    var stdout_writer = File.stdout().writer(io, &stdout_buf);
    const out = &stdout_writer.interface;
    defer out.flush() catch {};

    var stderr_buf: [4096]u8 = undefined;
    var stderr_writer = File.stderr().writer(io, &stderr_buf);
    const err_out = &stderr_writer.interface;
    defer err_out.flush() catch {};

    var args_list: std.ArrayList([]const u8) = .empty;
    defer args_list.deinit(gpa);

    var arg_it = try init.minimal.args.iterateAllocator(gpa);
    defer arg_it.deinit();
    _ = arg_it.next();

    var json_mode = false;
    while (arg_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json_mode = true;
        } else {
            try args_list.append(gpa, arg);
        }
    }
    const args = args_list.items;

    var app_paths = try paths.AppPaths.resolve(gpa, init.environ_map);
    defer app_paths.deinit(gpa);
    const store = store_mod.Store.init(io, app_paths);

    if (args.len == 0) {
        try tui.run(io, gpa, init.environ_map, store, null);
        return;
    }

    const cmd = args[0];
    if (std.mem.eql(u8, cmd, "-h") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "help")) {
        try printHelp(out);
        return;
    }
    if (std.mem.eql(u8, cmd, "-V") or std.mem.eql(u8, cmd, "--version")) {
        try out.print("graft {s}\n", .{version});
        return;
    }
    if (std.mem.eql(u8, cmd, "tui")) {
        const game_opt = findFlagValue(args[1..], "--game");
        try tui.run(io, gpa, init.environ_map, store, game_opt);
        return;
    }

    if (std.mem.eql(u8, cmd, "game")) {
        try handleGame(io, gpa, init.environ_map, store, args[1..], json_mode, out, err_out);
    } else if (std.mem.eql(u8, cmd, "mod")) {
        try handleMod(io, gpa, store, args[1..], json_mode, out, err_out);
    } else if (std.mem.eql(u8, cmd, "remote")) {
        try handleRemote(io, gpa, init.environ_map, store, args[1..], json_mode, out, err_out);
    } else if (std.mem.eql(u8, cmd, "profile")) {
        try handleProfile(gpa, store, args[1..], json_mode, out, err_out);
    } else if (std.mem.eql(u8, cmd, "conflicts")) {
        try handleConflicts(gpa, store, args[1..], json_mode, out, err_out);
    } else if (std.mem.eql(u8, cmd, "deploy")) {
        try handleDeploy(io, gpa, init.environ_map, store, args[1..], json_mode, out, err_out);
    } else if (std.mem.eql(u8, cmd, "launch-options")) {
        try handleLaunchOptions(io, gpa, init.environ_map, store, args[1..], json_mode, out, err_out);
    } else if (std.mem.eql(u8, cmd, "purge")) {
        try handlePurge(gpa, store, args[1..], json_mode, out, err_out);
    } else if (std.mem.eql(u8, cmd, "status")) {
        try handleStatus(gpa, store, args[1..], json_mode, out, err_out);
    } else if (std.mem.eql(u8, cmd, "verify")) {
        try handleVerify(gpa, store, args[1..], json_mode, out, err_out);
    } else if (std.mem.eql(u8, cmd, "pack")) {
        try handlePack(gpa, store, args[1..], json_mode, out, err_out);
    } else if (std.mem.eql(u8, cmd, "nxm")) {
        try handleNxm(io, gpa, init.environ_map, args[1..], json_mode, out, err_out);
    } else {
        try err_out.print("error: unknown command '{s}' (run 'graft --help')\n", .{cmd});
        return error.InvalidArguments;
    }
}

fn handleGame(
    io: Io,
    gpa: Allocator,
    environ: *const std.process.Environ.Map,
    store: store_mod.Store,
    args: []const []const u8,
    json_mode: bool,
    out: *Io.Writer,
    err_out: *Io.Writer,
) !void {
    if (args.len == 0) {
        try err_out.writeAll("usage: graft game <scan|detect|setup|add|list|remove>\n");
        return error.InvalidArguments;
    }
    const sub = args[0];
    if (std.mem.eql(u8, sub, "setup")) {
        const slug = findFlagValue(args[1..], "--game") orelse (if (args.len >= 2 and !std.mem.startsWith(u8, args[1], "-")) args[1] else null) orelse {
            try err_out.writeAll("usage: graft game setup <slug> [--strategy unreal-pak|bepinex]\n");
            return error.InvalidArguments;
        };
        const override_strat = findFlagValue(args[1..], "--strategy");
        const parsed_game = try store.loadGame(gpa, slug);
        defer parsed_game.deinit();

        var outcome = try setup.bootstrapGame(io, gpa, store, parsed_game.value, override_strat);
        defer outcome.deinit(gpa);

        if (json_mode) {
            try std.json.Stringify.value(outcome, .{ .whitespace = .indent_2 }, out);
            try out.writeByte('\n');
        } else {
            try out.print("{s}\n  Path: {s}\n", .{ outcome.message, outcome.created_path });
            if (outcome.launch_hint) |hint| {
                try out.print("  Steam/Proton Launch Options: {s}\n", .{hint});
            }
        }
    } else if (std.mem.eql(u8, sub, "detect")) {
        if (args.len < 2) {
            try err_out.writeAll("usage: graft game detect <install-dir>\n");
            return error.InvalidArguments;
        }
        var det = try engine.detectGameEngine(io, gpa, args[1]);
        defer det.deinit(gpa);

        if (json_mode) {
            try std.json.Stringify.value(det, .{ .whitespace = .indent_2 }, out);
            try out.writeByte('\n');
        } else {
            try out.print("Engine   : {s} ({s})\n", .{ det.engine.label(), det.engine.id() });
            try out.print("Evidence : {s}\n", .{det.evidence});
            try out.writeAll("Supported modding strategies:\n");
            for (det.strategies, 0..) |s, idx| {
                const dll_tag = if (s.requires_dll_injection) " [DLL INJECTION]" else "";
                try out.print("  [{d}] {s} ({s}){s}\n", .{ idx + 1, s.label, s.id, dll_tag });
                try out.print("      subdir='{s}'  method={s}\n", .{
                    if (s.mod_subdir.len == 0) "." else s.mod_subdir,
                    s.deploy_method.toString(),
                });
                try out.print("      {s}\n", .{s.description});
                if (s.launch_hint) |hint| {
                    try out.print("      Steam/Proton Launch Options: {s}\n", .{hint});
                }
            }
        }
    } else if (std.mem.eql(u8, sub, "list")) {
        const slugs = try store.listGameSlugs(gpa);
        defer store_mod.freeStringSlice(gpa, slugs);

        var games_parsed: std.ArrayList(std.json.Parsed(model.Game)) = .empty;
        defer {
            for (games_parsed.items) |gp| gp.deinit();
            games_parsed.deinit(gpa);
        }
        var games: std.ArrayList(model.Game) = .empty;
        defer games.deinit(gpa);

        for (slugs) |slug| {
            const gp = try store.loadGame(gpa, slug);
            try games_parsed.append(gpa, gp);
            try games.append(gpa, gp.value);
        }

        if (json_mode) {
            try std.json.Stringify.value(games.items, .{ .whitespace = .indent_2 }, out);
            try out.writeByte('\n');
        } else if (games.items.len == 0) {
            try out.writeAll("No games registered.\n");
        } else {
            for (games.items) |g| {
                try out.print("{s:<24} {s}  (engine={s}, strategy={s}, method={s}, dir={s})\n", .{
                    g.slug, g.name, g.engine, g.mod_strategy, g.deploy_method.toString(), g.install_dir,
                });
            }
        }
    } else if (std.mem.eql(u8, sub, "add")) {
        if (args.len < 2) {
            try err_out.writeAll("usage: graft game add <name> --dir <path> [--slug <s>] [--strategy <id>] [--mod-subdir <rel>] [--method symlink|hardlink|copy]\n");
            return error.InvalidArguments;
        }
        const name = args[1];
        const dir = findFlagValue(args[2..], "--dir") orelse {
            try err_out.writeAll("error: --dir <path> is required\n");
            return error.InvalidArguments;
        };
        const slug_owned: ?[]u8 = if (findFlagValue(args[2..], "--slug") == null)
            try paths.slugify(gpa, name)
        else
            null;
        defer if (slug_owned) |s| gpa.free(s);
        const slug = findFlagValue(args[2..], "--slug") orelse slug_owned.?;

        // Auto-detect game engine and available modding strategies!
        var det = try engine.detectGameEngine(io, gpa, dir);
        defer det.deinit(gpa);

        const explicit_subdir = findFlagValue(args[2..], "--mod-subdir");
        const explicit_method = findFlagValue(args[2..], "--method");
        const explicit_strategy = findFlagValue(args[2..], "--strategy");

        var chosen_idx: usize = 0;
        if (explicit_strategy) |want_strat| {
            var matched = false;
            for (det.strategies, 0..) |s, idx| {
                if (std.ascii.eqlIgnoreCase(s.id, want_strat)) {
                    chosen_idx = idx;
                    matched = true;
                    break;
                }
            }
            if (!matched) {
                try err_out.print("error: unknown strategy '{s}' for detected engine '{s}'\n", .{ want_strat, det.engine.label() });
                return error.InvalidArguments;
            }
        } else if (explicit_subdir == null and !json_mode and det.strategies.len > 1 and (File.stdin().isTty(io) catch false)) {
            // Interactive TTY prompt asking the user how they want to mod this engine
            try out.print("Detected engine: {s} ({s})\n", .{ det.engine.label(), det.evidence });
            try out.writeAll("Choose how you would like to mod this game:\n");
            for (det.strategies, 0..) |s, idx| {
                const dll_tag = if (s.requires_dll_injection) " [DLL INJECTION]" else "";
                try out.print("  [{d}] {s}{s}\n      subdir='{s}', method={s} — {s}\n", .{
                    idx + 1,
                    s.label,
                    dll_tag,
                    if (s.mod_subdir.len == 0) "." else s.mod_subdir,
                    s.deploy_method.toString(),
                    s.description,
                });
            }
            try out.print("Select [1-{d}] (default 1): ", .{det.strategies.len});
            try out.flush();

            var line_buf: [64]u8 = undefined;
            const n = File.stdin().readStreaming(io, &.{&line_buf}) catch 0;
            const trimmed = std.mem.trim(u8, line_buf[0..n], " \t\r\n");
            if (trimmed.len > 0) {
                if (std.fmt.parseInt(usize, trimmed, 10)) |pick| {
                    if (pick >= 1 and pick <= det.strategies.len) {
                        chosen_idx = pick - 1;
                    }
                } else |_| {}
            }
        }

        const strat = det.strategies[chosen_idx];
        const mod_subdir = explicit_subdir orelse strat.mod_subdir;
        const method = if (explicit_method) |ms|
            model.DeployMethod.fromString(ms) orelse {
                try err_out.print("error: invalid --method '{s}' (expected symlink|hardlink|copy)\n", .{ms});
                return error.InvalidArguments;
            }
        else
            strat.deploy_method;

        const game: model.Game = .{
            .slug = slug,
            .name = name,
            .install_dir = dir,
            .mod_subdir = mod_subdir,
            .engine = det.engine.id(),
            .mod_strategy = strat.id,
            .launch_hint = strat.launch_hint,
            .deploy_method = method,
            .active_profile = "default",
        };
        try store.saveGame(gpa, game);

        if (json_mode) {
            try std.json.Stringify.value(game, .{ .whitespace = .indent_2 }, out);
            try out.writeByte('\n');
        } else {
            try out.print("Added game '{s}' (slug={s}, engine={s}, strategy={s}, subdir='{s}', method={s})\n", .{
                game.name,
                game.slug,
                det.engine.label(),
                game.mod_strategy,
                if (game.mod_subdir.len == 0) "." else game.mod_subdir,
                game.deploy_method.toString(),
            });
            if (game.launch_hint) |hint| {
                try out.print("Launch Hint (Steam/Proton): {s}\n", .{hint});
            }
        }
    } else if (std.mem.eql(u8, sub, "remove")) {
        if (args.len < 2) {
            try err_out.writeAll("usage: graft game remove <slug>\n");
            return error.InvalidArguments;
        }
        try store.removeGame(gpa, args[1]);
        try out.print("Removed game '{s}' from graft store.\n", .{args[1]});
    } else if (std.mem.eql(u8, sub, "scan")) {
        const dry_run = hasFlag(args[1..], "--dry-run");
        const imported = try steam.scanAndImportSteam(io, gpa, environ, store, dry_run);
        defer {
            for (imported) |*g| g.deinit(gpa);
            gpa.free(imported);
        }

        if (json_mode) {
            try std.json.Stringify.value(imported, .{ .whitespace = .indent_2 }, out);
            try out.writeByte('\n');
        } else if (imported.len == 0) {
            try out.writeAll("No Steam games detected in standard Linux Steam library paths.\n");
        } else {
            var added: usize = 0;
            for (imported) |g| {
                if (g.newly_added) added += 1;
                const tag = if (dry_run)
                    (if (g.newly_added) "[NEW]" else "[EXISTS]")
                else
                    (if (g.newly_added) "[ADDED]" else "[EXISTS]");
                try out.print("{s:<8} [{d}] {s} (slug={s})  engine={s}  dir={s}\n", .{
                    tag, g.app_id, g.name, g.slug, g.engine_label, g.install_dir,
                });
            }
            if (dry_run) {
                try out.print("Dry-run: {d} new game(s) would be added ({d} total scanned).\n", .{ added, imported.len });
            } else {
                try out.print("Auto-added {d} new game(s) ({d} total scanned). Run 'graft' to open the TUI!\n", .{ added, imported.len });
            }
        }
    } else {
        try err_out.print("error: unknown game subcommand '{s}'\n", .{sub});
        return error.InvalidArguments;
    }
}

fn handleRemote(
    io: Io,
    gpa: Allocator,
    environ: *const std.process.Environ.Map,
    store: store_mod.Store,
    args: []const []const u8,
    json_mode: bool,
    out: *Io.Writer,
    err_out: *Io.Writer,
) !void {
    if (args.len == 0) {
        try err_out.writeAll("usage: graft remote <search|info|install> --provider thunderstore|nexus ...\n");
        return error.InvalidArguments;
    }
    const sub = args[0];
    const provider = findFlagValue(args[1..], "--provider") orelse {
        try err_out.writeAll("error: --provider <thunderstore|nexus> is required\n");
        return error.InvalidArguments;
    };

    if (std.mem.eql(u8, sub, "search")) {
        if (!std.ascii.eqlIgnoreCase(provider, "thunderstore")) {
            try err_out.writeAll("error: live keyword search is supported for --provider thunderstore (Nexus Mods API uses mod IDs via 'graft remote info <mod-id> --provider nexus --domain <game>')\n");
            return error.InvalidArguments;
        }
        if (args.len < 2) {
            try err_out.writeAll("usage: graft remote search <query> --provider thunderstore --community <slug>\n");
            return error.InvalidArguments;
        }
        const query = args[1];
        const community = findFlagValue(args[2..], "--community") orelse {
            try err_out.writeAll("error: --community <slug> is required (e.g. lethal-company, valheim, riskofrain2)\n");
            return error.InvalidArguments;
        };

        const hits = try providers.searchThunderstore(io, gpa, community, query, 15);
        defer {
            for (hits) |*h| h.deinit(gpa);
            gpa.free(hits);
        }

        if (json_mode) {
            try std.json.Stringify.value(hits, .{ .whitespace = .indent_2 }, out);
            try out.writeByte('\n');
        } else if (hits.len == 0) {
            try out.print("No Thunderstore packages matching '{s}' in '{s}'.\n", .{ query, community });
        } else {
            for (hits) |h| {
                try out.print("{s:<36} v{s:<10} ({d} dl)  {s}\n", .{
                    h.full_name, h.latest_version, h.downloads, h.description,
                });
            }
        }
    } else if (std.mem.eql(u8, sub, "info")) {
        if (!std.ascii.eqlIgnoreCase(provider, "nexus")) {
            try err_out.writeAll("error: 'remote info' is for --provider nexus\n");
            return error.InvalidArguments;
        }
        if (args.len < 2) {
            try err_out.writeAll("usage: graft remote info <mod-id> --provider nexus --domain <nexus-game-domain>\n");
            return error.InvalidArguments;
        }
        const mod_id = try std.fmt.parseInt(u64, args[1], 10);
        const domain = findFlagValue(args[2..], "--domain") orelse {
            try err_out.writeAll("error: --domain <nexus-game> is required (e.g. skyrimspecialedition, cyberpunk2077, gta5)\n");
            return error.InvalidArguments;
        };

        const api_key = providers.resolveNexusApiKey(io, gpa, environ, store.app_paths) catch {
            try err_out.writeAll("error: Nexus API key not set. Export NEXUS_API_KEY in your shell or save it to ~/.config/graft/nexus.key (never commit keys to git).\n");
            return error.MissingNexusApiKey;
        };
        defer gpa.free(api_key);

        const info = try providers.fetchNexusModInfo(io, gpa, api_key, domain, mod_id);
        defer info.deinit();
        const files = try providers.fetchNexusModFiles(io, gpa, api_key, domain, mod_id);
        defer files.deinit();

        if (json_mode) {
            const Combined = struct {
                mod: providers.NexusModInfo,
                files: []const providers.NexusFileInfo,
            };
            try std.json.Stringify.value(Combined{ .mod = info.value, .files = files.value.files }, .{ .whitespace = .indent_2 }, out);
            try out.writeByte('\n');
        } else {
            try out.print("Nexus Mod #{d}: {s} v{s} by {s}\n", .{ info.value.mod_id, info.value.name, info.value.version, info.value.author });
            try out.print("  Summary: {s}\n", .{info.value.summary});
            try out.print("  Files ({d}):\n", .{files.value.files.len});
            for (files.value.files) |f| {
                try out.print("    [{d}] {s} v{s} ({d} KB) {s}\n", .{
                    f.file_id, f.name, f.version, f.size_kb, if (f.is_primary) "[PRIMARY]" else "",
                });
            }
        }
    } else if (std.mem.eql(u8, sub, "install")) {
        if (args.len < 2) {
            try err_out.writeAll("usage: graft remote install <package-or-mod-id> --game <slug> --provider thunderstore|nexus ...\n");
            return error.InvalidArguments;
        }
        const target = args[1];
        const game_slug = findFlagValue(args[2..], "--game") orelse {
            try err_out.writeAll("error: --game <slug> is required\n");
            return error.InvalidArguments;
        };
        const enable = hasFlag(args[2..], "--enable");

        const parsed_game = try store.loadGame(gpa, game_slug);
        defer parsed_game.deinit();
        const game = parsed_game.value;

        var download_url: []u8 = undefined;
        var mod_name: []u8 = undefined;
        var mod_ver: []u8 = undefined;

        if (std.ascii.eqlIgnoreCase(provider, "thunderstore")) {
            const community = findFlagValue(args[2..], "--community") orelse {
                try err_out.writeAll("error: --community <slug> is required for Thunderstore\n");
                return error.InvalidArguments;
            };
            const hits = try providers.searchThunderstore(io, gpa, community, target, 10);
            defer {
                for (hits) |*h| h.deinit(gpa);
                gpa.free(hits);
            }
            if (hits.len == 0) {
                try err_out.print("error: package '{s}' not found on Thunderstore '{s}'\n", .{ target, community });
                return error.RemoteNotFound;
            }
            var chosen = hits[0];
            for (hits) |h| {
                if (std.ascii.eqlIgnoreCase(h.full_name, target) or std.ascii.eqlIgnoreCase(h.name, target)) {
                    chosen = h;
                    break;
                }
            }
            download_url = try gpa.dupe(u8, chosen.download_url);
            mod_name = try gpa.dupe(u8, chosen.full_name);
            mod_ver = try gpa.dupe(u8, chosen.latest_version);
        } else if (std.ascii.eqlIgnoreCase(provider, "nexus")) {
            const domain = findFlagValue(args[2..], "--domain") orelse {
                try err_out.writeAll("error: --domain <nexus-game> is required for Nexus Mods\n");
                return error.InvalidArguments;
            };
            const nexus_mod_id = try std.fmt.parseInt(u64, target, 10);
            const api_key = providers.resolveNexusApiKey(io, gpa, environ, store.app_paths) catch {
                try err_out.writeAll("error: Nexus API key not set. Export NEXUS_API_KEY or save it to ~/.config/graft/nexus.key.\n");
                return error.MissingNexusApiKey;
            };
            defer gpa.free(api_key);

            const info = try providers.fetchNexusModInfo(io, gpa, api_key, domain, nexus_mod_id);
            defer info.deinit();
            const files = try providers.fetchNexusModFiles(io, gpa, api_key, domain, nexus_mod_id);
            defer files.deinit();
            if (files.value.files.len == 0) return error.RemoteNotFound;

            const file_id: u64 = if (findFlagValue(args[2..], "--file-id")) |fid_str|
                try std.fmt.parseInt(u64, fid_str, 10)
            else blk: {
                for (files.value.files) |f| {
                    if (f.is_primary) break :blk f.file_id;
                }
                break :blk files.value.files[files.value.files.len - 1].file_id;
            };

            download_url = providers.fetchNexusDownloadUrl(io, gpa, api_key, domain, nexus_mod_id, file_id) catch |err| {
                if (err == error.NexusPremiumRequired) {
                    try err_out.print(
                        "Nexus direct API downloads require Nexus Premium. Download manually from:\n  https://www.nexusmods.com/{s}/mods/{d}?tab=files&file_id={d}\nThen run: graft mod install <downloaded.zip> --game {s} --enable\n",
                        .{ domain, nexus_mod_id, file_id, game_slug },
                    );
                }
                return err;
            };
            mod_name = try gpa.dupe(u8, info.value.name);
            mod_ver = try gpa.dupe(u8, info.value.version);
        } else {
            try err_out.print("error: unknown provider '{s}' (expected thunderstore|nexus)\n", .{provider});
            return error.InvalidArguments;
        }
        defer gpa.free(download_url);
        defer gpa.free(mod_name);
        defer gpa.free(mod_ver);

        const mod_id = try paths.slugify(gpa, mod_name);
        defer gpa.free(mod_id);

        const dl_path = try std.fmt.allocPrint(gpa, "{s}/downloads/{s}.zip", .{ store.app_paths.data_dir, mod_id });
        defer gpa.free(dl_path);

        try out.print("Downloading {s} v{s}...\n", .{ mod_name, mod_ver });
        try out.flush();
        try providers.downloadFile(io, gpa, download_url, dl_path);

        try stageArchiveIntoGame(io, gpa, store, game, dl_path, mod_name, mod_ver, enable, json_mode, out);
    } else {
        try err_out.print("error: unknown remote subcommand '{s}'\n", .{sub});
        return error.InvalidArguments;
    }
}

fn handleMod(
    io: Io,
    gpa: Allocator,
    store: store_mod.Store,
    args: []const []const u8,
    json_mode: bool,
    out: *Io.Writer,
    err_out: *Io.Writer,
) !void {
    if (args.len == 0) {
        try err_out.writeAll("usage: graft mod <install|list|enable|disable|move|remove> --game <slug>\n");
        return error.InvalidArguments;
    }
    const sub = args[0];
    const slug = findFlagValue(args[1..], "--game") orelse {
        try err_out.writeAll("error: --game <slug> is required\n");
        return error.InvalidArguments;
    };

    const parsed_game = try store.loadGame(gpa, slug);
    defer parsed_game.deinit();
    const game = parsed_game.value;

    if (std.mem.eql(u8, sub, "install")) {
        if (args.len < 2) {
            try err_out.writeAll("usage: graft mod install <archive> --game <slug> [--name <name>] [--version <ver>] [--enable]\n");
            return error.InvalidArguments;
        }
        const archive_path = args[1];
        const base_name = std.fs.path.stem(archive_path);
        const mod_name = findFlagValue(args[2..], "--name") orelse base_name;
        const mod_ver = findFlagValue(args[2..], "--version") orelse "1.0.0";
        const enable = hasFlag(args[2..], "--enable");

        try stageArchiveIntoGame(io, gpa, store, game, archive_path, mod_name, mod_ver, enable, json_mode, out);
    } else if (std.mem.eql(u8, sub, "list")) {
        const parsed_prof = try store.loadProfile(gpa, slug, game.active_profile);
        defer parsed_prof.deinit();

        if (json_mode) {
            try std.json.Stringify.value(parsed_prof.value, .{ .whitespace = .indent_2 }, out);
            try out.writeByte('\n');
        } else if (parsed_prof.value.mods.len == 0) {
            try out.writeAll("No mods installed in active profile.\n");
        } else {
            for (parsed_prof.value.mods, 0..) |e, idx| {
                const pm = store.loadModMeta(gpa, slug, e.mod_id) catch null;
                defer if (pm) |p| p.deinit();
                const label = if (pm) |p| p.value.name else e.mod_id;
                const fcount: usize = if (pm) |p| p.value.files.len else 0;
                try out.print("{d:0>2} [{s}] {s:<24} ({s}, {d} files)\n", .{
                    idx + 1, if (e.enabled) "x" else " ", e.mod_id, label, fcount,
                });
            }
        }
    } else if (std.mem.eql(u8, sub, "enable") or std.mem.eql(u8, sub, "disable")) {
        if (args.len < 2) {
            try err_out.print("usage: graft mod {s} <mod-id> --game <slug>\n", .{sub});
            return error.InvalidArguments;
        }
        const mod_id = args[1];
        const want_enabled = std.mem.eql(u8, sub, "enable");

        const parsed_prof = try store.loadProfile(gpa, slug, game.active_profile);
        defer parsed_prof.deinit();
        var entries: std.ArrayList(model.ProfileEntry) = .empty;
        defer entries.deinit(gpa);
        var updated = false;
        for (parsed_prof.value.mods) |e| {
            if (std.mem.eql(u8, e.mod_id, mod_id)) {
                updated = true;
                try entries.append(gpa, .{ .mod_id = e.mod_id, .enabled = want_enabled });
            } else {
                try entries.append(gpa, e);
            }
        }
        if (!updated) {
            try err_out.print("error: mod '{s}' not found in profile '{s}'\n", .{ mod_id, game.active_profile });
            return error.ModNotFound;
        }
        try store.saveProfile(gpa, slug, .{ .name = game.active_profile, .mods = entries.items });
        try out.print("Mod '{s}' {s}.\n", .{ mod_id, if (want_enabled) "enabled" else "disabled" });
    } else if (std.mem.eql(u8, sub, "move")) {
        if (args.len < 2) {
            try err_out.writeAll("usage: graft mod move <mod-id> --to <1-based-index> --game <slug>\n");
            return error.InvalidArguments;
        }
        const mod_id = args[1];
        const to_str = findFlagValue(args[2..], "--to") orelse {
            try err_out.writeAll("error: --to <index> is required\n");
            return error.InvalidArguments;
        };
        const target_1based = try std.fmt.parseInt(usize, to_str, 10);

        const parsed_prof = try store.loadProfile(gpa, slug, game.active_profile);
        defer parsed_prof.deinit();
        var entries: std.ArrayList(model.ProfileEntry) = .empty;
        defer entries.deinit(gpa);
        try entries.appendSlice(gpa, parsed_prof.value.mods);

        var cur_idx: ?usize = null;
        for (entries.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.mod_id, mod_id)) {
                cur_idx = i;
                break;
            }
        }
        const from = cur_idx orelse return error.ModNotFound;
        const item = entries.orderedRemove(from);
        const dest = if (target_1based == 0) 0 else @min(target_1based - 1, entries.items.len);
        try entries.insert(gpa, dest, item);

        try store.saveProfile(gpa, slug, .{ .name = game.active_profile, .mods = entries.items });
        try out.print("Moved '{s}' to position {d}.\n", .{ mod_id, dest + 1 });
    } else if (std.mem.eql(u8, sub, "remove")) {
        if (args.len < 2) {
            try err_out.writeAll("usage: graft mod remove <mod-id> --game <slug>\n");
            return error.InvalidArguments;
        }
        const mod_id = args[1];
        const parsed_prof = try store.loadProfile(gpa, slug, game.active_profile);
        defer parsed_prof.deinit();
        var entries: std.ArrayList(model.ProfileEntry) = .empty;
        defer entries.deinit(gpa);
        for (parsed_prof.value.mods) |e| {
            if (!std.mem.eql(u8, e.mod_id, mod_id)) try entries.append(gpa, e);
        }
        try store.saveProfile(gpa, slug, .{ .name = game.active_profile, .mods = entries.items });
        try store.removeModFiles(gpa, slug, mod_id);
        try out.print("Removed mod '{s}'. Run 'graft deploy --game {s}' to sync game dir.\n", .{ mod_id, slug });
    } else {
        try err_out.print("error: unknown mod subcommand '{s}'\n", .{sub});
        return error.InvalidArguments;
    }
}

fn stageArchiveIntoGame(
    io: Io,
    gpa: Allocator,
    store: store_mod.Store,
    game: model.Game,
    archive_path: []const u8,
    mod_name: []const u8,
    mod_ver: []const u8,
    enable: bool,
    json_mode: bool,
    out: *Io.Writer,
) !void {
    const mod_id = try paths.slugify(gpa, mod_name);
    defer gpa.free(mod_id);

    const files_dir = try store.app_paths.modFilesDir(gpa, game.slug, mod_id);
    defer gpa.free(files_dir);

    var extracted = try archive.extractAndIndex(io, gpa, archive_path, files_dir, game.mod_subdir);
    defer extracted.deinit(gpa);

    var mod_files: std.ArrayList(model.ModFile) = .empty;
    defer mod_files.deinit(gpa);
    for (extracted.files) |*f| {
        try mod_files.append(gpa, .{
            .rel_path = f.rel_path,
            .size = f.size,
            .sha256 = &f.sha256,
        });
    }

    const meta: model.ModMeta = .{
        .id = mod_id,
        .name = mod_name,
        .version = mod_ver,
        .source_archive = std.fs.path.basename(archive_path),
        .archive_sha256 = &extracted.archive_sha256,
        .files = mod_files.items,
    };
    try store.saveModMeta(gpa, game.slug, meta);

    const parsed_prof = try store.loadProfile(gpa, game.slug, game.active_profile);
    defer parsed_prof.deinit();
    var entries: std.ArrayList(model.ProfileEntry) = .empty;
    defer entries.deinit(gpa);
    var found = false;
    for (parsed_prof.value.mods) |e| {
        if (std.mem.eql(u8, e.mod_id, mod_id)) {
            found = true;
            try entries.append(gpa, .{ .mod_id = e.mod_id, .enabled = if (enable) true else e.enabled });
        } else {
            try entries.append(gpa, e);
        }
    }
    if (!found) {
        try entries.append(gpa, .{ .mod_id = mod_id, .enabled = enable });
    }
    try store.saveProfile(gpa, game.slug, .{ .name = game.active_profile, .mods = entries.items });

    if (json_mode) {
        try std.json.Stringify.value(meta, .{ .whitespace = .indent_2 }, out);
        try out.writeByte('\n');
    } else {
        try out.print("Installed mod '{s}' (id: {s}, {d} files, enabled={})\n", .{
            meta.name, meta.id, meta.files.len, enable,
        });
        // Friendly engine-specific safety hints
        if (std.mem.eql(u8, game.mod_strategy, "unreal-pak")) {
            var has_pak = false;
            for (meta.files) |f| {
                if (std.mem.endsWith(u8, f.rel_path, ".pak") or std.mem.endsWith(u8, f.rel_path, ".utoc")) {
                    has_pak = true;
                    break;
                }
            }
            if (!has_pak) {
                try out.writeAll("Note: Unreal Pak strategy expects .pak/.ucas/.utoc files; if this is a Lua/BP mod, consider the 'ue4ss' strategy.\n");
            }
        }
    }
}

fn handleProfile(
    gpa: Allocator,
    store: store_mod.Store,
    args: []const []const u8,
    json_mode: bool,
    out: *Io.Writer,
    err_out: *Io.Writer,
) !void {
    if (args.len == 0) {
        try err_out.writeAll("usage: graft profile <list|create|switch|delete> [name] --game <slug>\n");
        return error.InvalidArguments;
    }
    const sub = args[0];
    const slug = findFlagValue(args[1..], "--game") orelse {
        try err_out.writeAll("error: --game <slug> is required\n");
        return error.InvalidArguments;
    };

    const parsed_game = try store.loadGame(gpa, slug);
    defer parsed_game.deinit();
    const game = parsed_game.value;

    if (std.mem.eql(u8, sub, "list")) {
        const names = try store.listProfiles(gpa, slug);
        defer store_mod.freeStringSlice(gpa, names);
        if (json_mode) {
            try std.json.Stringify.value(names, .{ .whitespace = .indent_2 }, out);
            try out.writeByte('\n');
        } else {
            for (names) |n| {
                const marker = if (std.mem.eql(u8, n, game.active_profile)) "*" else " ";
                try out.print("{s} {s}\n", .{ marker, n });
            }
        }
    } else if (std.mem.eql(u8, sub, "create")) {
        if (args.len < 2) {
            try err_out.writeAll("usage: graft profile create <name> --game <slug>\n");
            return error.InvalidArguments;
        }
        const pname = args[1];
        try store.saveProfile(gpa, slug, .{ .name = pname, .mods = &.{} });
        try out.print("Created profile '{s}' for game '{s}'.\n", .{ pname, slug });
    } else if (std.mem.eql(u8, sub, "switch")) {
        if (args.len < 2) {
            try err_out.writeAll("usage: graft profile switch <name> --game <slug>\n");
            return error.InvalidArguments;
        }
        const pname = args[1];
        const check = try store.loadProfile(gpa, slug, pname);
        check.deinit();
        var updated = game;
        updated.active_profile = pname;
        try store.saveGame(gpa, updated);
        try out.print("Switched active profile to '{s}'. Run 'graft deploy --game {s}' to apply.\n", .{ pname, slug });
    } else if (std.mem.eql(u8, sub, "delete")) {
        if (args.len < 2) {
            try err_out.writeAll("usage: graft profile delete <name> --game <slug>\n");
            return error.InvalidArguments;
        }
        const pname = args[1];
        if (std.mem.eql(u8, pname, game.active_profile)) {
            try err_out.writeAll("error: cannot delete the currently active profile\n");
            return error.InvalidArguments;
        }
        try store.deleteProfile(gpa, slug, pname);
        try out.print("Deleted profile '{s}'.\n", .{pname});
    } else {
        try err_out.print("error: unknown profile subcommand '{s}'\n", .{sub});
        return error.InvalidArguments;
    }
}

fn handleConflicts(
    gpa: Allocator,
    store: store_mod.Store,
    args: []const []const u8,
    json_mode: bool,
    out: *Io.Writer,
    err_out: *Io.Writer,
) !void {
    const slug = findFlagValue(args, "--game") orelse {
        try err_out.writeAll("error: --game <slug> is required\n");
        return error.InvalidArguments;
    };

    const parsed_game = try store.loadGame(gpa, slug);
    defer parsed_game.deinit();
    const parsed_prof = try store.loadProfile(gpa, slug, parsed_game.value.active_profile);
    defer parsed_prof.deinit();

    var loaded = try loadAllMods(gpa, store, slug);
    defer loaded.deinit(gpa);

    const conflicts = try planner.analyzeConflicts(gpa, parsed_prof.value, &loaded.map);
    defer {
        for (conflicts) |*c| c.deinit(gpa);
        gpa.free(conflicts);
    }

    if (json_mode) {
        try std.json.Stringify.value(conflicts, .{ .whitespace = .indent_2 }, out);
        try out.writeByte('\n');
    } else if (conflicts.len == 0) {
        try out.writeAll("No file conflicts detected.\n");
    } else {
        for (conflicts) |c| {
            try out.print("{s}\n  winner: {s}\n  losers:", .{ c.rel_path, c.winner_mod_id });
            for (c.loser_mod_ids) |l| try out.print(" {s}", .{l});
            try out.writeByte('\n');
        }
    }
}

fn handleDeploy(
    io: Io,
    gpa: Allocator,
    environ: *const std.process.Environ.Map,
    store: store_mod.Store,
    args: []const []const u8,
    json_mode: bool,
    out: *Io.Writer,
    err_out: *Io.Writer,
) !void {
    const slug = findFlagValue(args, "--game") orelse {
        try err_out.writeAll("error: --game <slug> is required\n");
        return error.InvalidArguments;
    };
    const dry_run = hasFlag(args, "--dry-run");
    const apply_steam = hasFlag(args, "--apply-steam");

    const parsed_game = try store.loadGame(gpa, slug);
    defer parsed_game.deinit();
    const game = parsed_game.value;

    const parsed_prof = try store.loadProfile(gpa, slug, game.active_profile);
    defer parsed_prof.deinit();

    var loaded = try loadAllMods(gpa, store, slug);
    defer loaded.deinit(gpa);

    if (dry_run) {
        const mp = try store.loadManifest(gpa, slug);
        defer if (mp) |p| p.deinit();
        var plan = try planner.computeDeployPlan(gpa, game.deploy_method, parsed_prof.value, &loaded.map, if (mp) |p| p.value else null);
        defer plan.deinit(gpa);

        if (json_mode) {
            try std.json.Stringify.value(plan, .{ .whitespace = .indent_2 }, out);
            try out.writeByte('\n');
        } else {
            try out.print("Dry-run for '{s}' (profile={s}): +{d} deploy, -{d} remove, {d} unchanged\n", .{
                game.slug, game.active_profile, plan.deploy_files.len, plan.remove_managed.len, plan.unchanged_count,
            });
            for (plan.deploy_files) |d| try out.print("  + {s} <- {s}\n", .{ d.rel_path, d.mod_id });
            for (plan.remove_managed) |r| try out.print("  - {s}\n", .{r});
        }
        return;
    }

    const summary = try deployer.deployProfile(store, gpa, game, parsed_prof.value, &loaded.map);

    // Auto-detect any DLL mods & update launch_hint (and Steam localconfig.vdf if --apply-steam)
    var dll_scan = try steam_launch.detectRequiredDllOverrides(io, gpa, game, parsed_prof.value, &loaded.map, &.{});
    defer dll_scan.deinit(gpa);

    if (dll_scan.dlls.len > 0) {
        var updated_game = game;
        updated_game.launch_hint = dll_scan.launch_options;
        try store.saveGame(gpa, updated_game);
    }

    if (json_mode) {
        try std.json.Stringify.value(summary, .{ .whitespace = .indent_2 }, out);
        try out.writeByte('\n');
    } else {
        try out.print("Deployed '{s}' (profile={s}): deployed={d}, unchanged={d}, removed={d}, backed_up={d}, restored={d}\n", .{
            game.slug, game.active_profile, summary.deployed, summary.unchanged, summary.removed, summary.backed_up, summary.restored,
        });
        if (dll_scan.dlls.len > 0) {
            try out.print("Detected DLL override(s) needed: {s}\n", .{dll_scan.launch_options});
            if (apply_steam) {
                if (game.steam_app_id) |aid| {
                    var patch_res = try steam_launch.applyToSteamLocalConfig(io, gpa, environ, aid, dll_scan.dlls);
                    defer patch_res.deinit(gpa);
                    try out.print("Updated Steam Launch Options ({d} localconfig.vdf file(s)): {s}\n", .{
                        patch_res.files_updated, patch_res.final_launch_options,
                    });
                    if (patch_res.steam_running) {
                        try out.writeAll("Warning: Steam is currently running — close Steam and re-run '--apply-steam' if Steam overwrites localconfig.vdf on exit.\n");
                    }
                } else {
                    try out.writeAll("Note: Game has no Steam AppID; copy the Launch Options above manually.\n");
                }
            } else {
                try out.print("Tip: Run 'graft launch-options --game {s} --apply' (or press 'L' in TUI) to write this directly into Steam!\n", .{game.slug});
            }
        } else if (game.launch_hint) |hint| {
            try out.print("Launch Hint: {s}\n", .{hint});
        }
    }
}

fn handleLaunchOptions(
    io: Io,
    gpa: Allocator,
    environ: *const std.process.Environ.Map,
    store: store_mod.Store,
    args: []const []const u8,
    json_mode: bool,
    out: *Io.Writer,
    err_out: *Io.Writer,
) !void {
    const slug = findFlagValue(args, "--game") orelse (if (args.len >= 1 and !std.mem.startsWith(u8, args[0], "-")) args[0] else null) orelse {
        try err_out.writeAll("usage: graft launch-options --game <slug> [--apply] [--extra-dll <name>]\n");
        return error.InvalidArguments;
    };
    const do_apply = hasFlag(args, "--apply");

    var extra_dlls: std.ArrayList([]const u8) = .empty;
    defer extra_dlls.deinit(gpa);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--extra-dll") and i + 1 < args.len) {
            try extra_dlls.append(gpa, args[i + 1]);
            i += 1;
        }
    }

    const parsed_game = try store.loadGame(gpa, slug);
    defer parsed_game.deinit();
    const game = parsed_game.value;

    const parsed_prof = try store.loadProfile(gpa, slug, game.active_profile);
    defer parsed_prof.deinit();

    var loaded = try loadAllMods(gpa, store, slug);
    defer loaded.deinit(gpa);

    var scan = try steam_launch.detectRequiredDllOverrides(io, gpa, game, parsed_prof.value, &loaded.map, extra_dlls.items);
    defer scan.deinit(gpa);

    if (scan.dlls.len == 0) {
        if (json_mode) {
            try out.writeAll("{\"dlls\":[],\"launch_options\":\"\"}\n");
        } else {
            try out.print("No proxy/injection DLL mods detected for '{s}'. Pass --extra-dll <name> to add one manually.\n", .{slug});
        }
        return;
    }

    // Keep game.launch_hint updated with the computed DLL overrides
    var updated = game;
    updated.launch_hint = scan.launch_options;
    try store.saveGame(gpa, updated);

    if (do_apply) {
        const app_id = game.steam_app_id orelse {
            try err_out.print("error: '{s}' does not have a Steam AppID (non-Steam game). Set this manually:\n  {s}\n", .{ slug, scan.launch_options });
            return error.NoSteamAppId;
        };
        var patch_res = try steam_launch.applyToSteamLocalConfig(io, gpa, environ, app_id, scan.dlls);
        defer patch_res.deinit(gpa);

        if (json_mode) {
            try std.json.Stringify.value(patch_res, .{ .whitespace = .indent_2 }, out);
            try out.writeByte('\n');
        } else {
            try out.print("Applied Steam Launch Options for '{s}' (AppID {d}) in {d} localconfig.vdf file(s)!\n", .{
                game.name, app_id, patch_res.files_updated,
            });
            try out.print("  DLLs detected : ", .{});
            for (scan.dlls, 0..) |d, idx| {
                if (idx > 0) try out.writeAll(", ");
                try out.writeAll(d);
            }
            try out.print("\n  LaunchOptions : {s}\n", .{patch_res.final_launch_options});
            try out.writeAll("  Backup saved  : localconfig.vdf.graft.bak\n");
            if (patch_res.steam_running) {
                try out.writeAll("  Warning: Steam is currently running — close Steam first and re-run if Steam resets Launch Options on exit.\n");
            }
        }
        return;
    }

    if (json_mode) {
        try std.json.Stringify.value(scan, .{ .whitespace = .indent_2 }, out);
        try out.writeByte('\n');
    } else {
        try out.print("Detected DLL override(s) for '{s}': ", .{game.name});
        for (scan.dlls, 0..) |d, idx| {
            if (idx > 0) try out.writeAll(", ");
            try out.writeAll(d);
        }
        try out.print("\n  Launch Options: {s}\n", .{scan.launch_options});
        if (game.steam_app_id != null) {
            try out.print("Run 'graft launch-options --game {s} --apply' to write this straight into Steam!\n", .{slug});
        }
    }
}

fn handlePurge(
    gpa: Allocator,
    store: store_mod.Store,
    args: []const []const u8,
    json_mode: bool,
    out: *Io.Writer,
    err_out: *Io.Writer,
) !void {
    const slug = findFlagValue(args, "--game") orelse {
        try err_out.writeAll("error: --game <slug> is required\n");
        return error.InvalidArguments;
    };
    const parsed_game = try store.loadGame(gpa, slug);
    defer parsed_game.deinit();

    const summary = try deployer.purgeGame(store, gpa, parsed_game.value);
    if (json_mode) {
        try std.json.Stringify.value(summary, .{ .whitespace = .indent_2 }, out);
        try out.writeByte('\n');
    } else {
        try out.print("Purged '{s}': removed={d} managed files, restored={d} vanilla backups.\n", .{
            slug, summary.removed, summary.restored,
        });
    }
}

fn handleStatus(
    gpa: Allocator,
    store: store_mod.Store,
    args: []const []const u8,
    json_mode: bool,
    out: *Io.Writer,
    err_out: *Io.Writer,
) !void {
    const slug = findFlagValue(args, "--game") orelse {
        try err_out.writeAll("error: --game <slug> is required\n");
        return error.InvalidArguments;
    };

    const parsed_game = try store.loadGame(gpa, slug);
    defer parsed_game.deinit();
    const game = parsed_game.value;

    const parsed_prof = try store.loadProfile(gpa, slug, game.active_profile);
    defer parsed_prof.deinit();

    var loaded = try loadAllMods(gpa, store, slug);
    defer loaded.deinit(gpa);

    const mp = try store.loadManifest(gpa, slug);
    defer if (mp) |p| p.deinit();

    var plan = try planner.computeDeployPlan(gpa, game.deploy_method, parsed_prof.value, &loaded.map, if (mp) |p| p.value else null);
    defer plan.deinit(gpa);

    const StatusJson = struct {
        game: []const u8,
        engine: []const u8,
        strategy: []const u8,
        launch_hint: ?[]const u8,
        profile: []const u8,
        synced: bool,
        pending_deploy: usize,
        pending_remove: usize,
        unchanged: usize,
        desired_total: usize,
    };
    const st: StatusJson = .{
        .game = game.slug,
        .engine = game.engine,
        .strategy = game.mod_strategy,
        .launch_hint = game.launch_hint,
        .profile = game.active_profile,
        .synced = !plan.hasChanges(),
        .pending_deploy = plan.deploy_files.len,
        .pending_remove = plan.remove_managed.len,
        .unchanged = plan.unchanged_count,
        .desired_total = plan.desired_total,
    };

    if (json_mode) {
        try std.json.Stringify.value(st, .{ .whitespace = .indent_2 }, out);
        try out.writeByte('\n');
    } else {
        try out.print("Game: {s} | Engine: {s} ({s}) | Profile: {s} | Status: {s} (+{d}/-{d}, {d} synced)\n", .{
            st.game,
            st.engine,
            st.strategy,
            st.profile,
            if (st.synced) "SYNCED" else "PENDING",
            st.pending_deploy,
            st.pending_remove,
            st.unchanged,
        });
        if (st.launch_hint) |hint| {
            try out.print("Launch Hint: {s}\n", .{hint});
        }
    }
}

fn handleVerify(
    gpa: Allocator,
    store: store_mod.Store,
    args: []const []const u8,
    json_mode: bool,
    out: *Io.Writer,
    err_out: *Io.Writer,
) !void {
    const slug = findFlagValue(args, "--game") orelse {
        try err_out.writeAll("error: --game <slug> is required\n");
        return error.InvalidArguments;
    };
    const do_repair = hasFlag(args, "--repair");

    const parsed_game = try store.loadGame(gpa, slug);
    defer parsed_game.deinit();
    const game = parsed_game.value;

    var report = try verify.verifyDeployment(store, gpa, game);
    defer report.deinit(gpa);

    if (do_repair and !report.isHealthy()) {
        const parsed_prof = try store.loadProfile(gpa, slug, game.active_profile);
        defer parsed_prof.deinit();
        var loaded = try loadAllMods(gpa, store, slug);
        defer loaded.deinit(gpa);

        // Force clean re-deploy by purging and re-applying active profile
        _ = try deployer.purgeGame(store, gpa, game);
        const sum = try deployer.deployProfile(store, gpa, game, parsed_prof.value, &loaded.map);
        try out.print("Repaired '{s}': re-deployed {d} file(s).\n", .{ slug, sum.deployed });
        return;
    }

    if (json_mode) {
        try std.json.Stringify.value(report, .{ .whitespace = .indent_2 }, out);
        try out.writeByte('\n');
    } else if (report.isHealthy()) {
        try out.print("OK: Verified {d}/{d} deployed file(s) for '{s}' — zero issues.\n", .{ report.ok, report.checked, slug });
    } else {
        try out.print("Found {d} integrity issue(s) out of {d} deployed file(s) for '{s}':\n", .{ report.issues.len, report.checked, slug });
        for (report.issues) |iss| {
            try out.print("  [{s}] {s} (mod={s})\n", .{ iss.kind.label(), iss.rel_path, iss.mod_id });
        }
        try out.print("Run 'graft verify --game {s} --repair' to restore missing/modified files.\n", .{slug});
    }
}

fn handlePack(
    gpa: Allocator,
    store: store_mod.Store,
    args: []const []const u8,
    json_mode: bool,
    out: *Io.Writer,
    err_out: *Io.Writer,
) !void {
    if (args.len < 2) {
        try err_out.writeAll("usage: graft pack <export|import> <file.graftpack.json> --game <slug>\n");
        return error.InvalidArguments;
    }
    const sub = args[0];
    const pack_path = args[1];
    const slug = findFlagValue(args[2..], "--game") orelse {
        try err_out.writeAll("error: --game <slug> is required\n");
        return error.InvalidArguments;
    };

    if (std.mem.eql(u8, sub, "export")) {
        const count = try pack.exportModpack(store, gpa, slug, pack_path);
        try out.print("Exported modpack ({d} mods) to '{s}'.\n", .{ count, pack_path });
    } else if (std.mem.eql(u8, sub, "import")) {
        var rep = try pack.importModpack(store, gpa, slug, pack_path);
        defer rep.deinit(gpa);
        if (json_mode) {
            try std.json.Stringify.value(rep, .{ .whitespace = .indent_2 }, out);
            try out.writeByte('\n');
        } else {
            try out.print("Imported modpack into '{s}': matched {d} installed mod(s), {d} missing.\n", .{
                slug, rep.matched, rep.missing.len,
            });
            for (rep.missing) |m| try out.print("  missing: {s}\n", .{m});
            try out.print("Run 'graft deploy --game {s}' to apply the imported load order.\n", .{slug});
        }
    } else {
        try err_out.print("error: unknown pack subcommand '{s}' (expected export|import)\n", .{sub});
        return error.InvalidArguments;
    }
}

fn handleNxm(
    io: Io,
    gpa: Allocator,
    environ: *const std.process.Environ.Map,
    args: []const []const u8,
    json_mode: bool,
    out: *Io.Writer,
    err_out: *Io.Writer,
) !void {
    if (args.len == 0) {
        try err_out.writeAll("usage: graft nxm <parse|open|install-handler> [nxm://...]\n");
        return error.InvalidArguments;
    }
    const sub = args[0];
    if (std.mem.eql(u8, sub, "install-handler")) {
        const exec_cmd = findFlagValue(args[1..], "--exec") orelse "graft";
        const desktop = try nxm.installDesktopHandler(io, gpa, environ, exec_cmd);
        defer gpa.free(desktop);
        try out.print("Installed nxm:// desktop handler at:\n  {s}\n", .{desktop});
        try out.writeAll("Activate it with: xdg-mime default graft-nxm.desktop x-scheme-handler/nxm\n");
    } else if (std.mem.eql(u8, sub, "parse") or std.mem.eql(u8, sub, "open")) {
        if (args.len < 2) {
            try err_out.writeAll("usage: graft nxm parse <nxm://domain/mods/<id>/files/<id>>\n");
            return error.InvalidArguments;
        }
        var link = try nxm.parseNxmUri(gpa, args[1]);
        defer link.deinit(gpa);
        if (json_mode) {
            try std.json.Stringify.value(link, .{ .whitespace = .indent_2 }, out);
            try out.writeByte('\n');
        } else {
            try out.print("NXM Link:\n  Domain  : {s}\n  Mod ID  : {d}\n  File ID : {d}\n", .{
                link.domain, link.mod_id, link.file_id,
            });
            try out.print("Install via: graft remote install {d} --game <slug> --provider nexus --domain {s} --file-id {d} --enable\n", .{
                link.mod_id, link.domain, link.file_id,
            });
        }
    } else {
        try err_out.print("error: unknown nxm subcommand '{s}'\n", .{sub});
        return error.InvalidArguments;
    }
}

const LoadedMods = struct {
    parsed: std.ArrayList(std.json.Parsed(model.ModMeta)),
    map: std.StringHashMapUnmanaged(model.ModMeta),

    fn deinit(self: *LoadedMods, allocator: Allocator) void {
        for (self.parsed.items) |pm| pm.deinit();
        self.parsed.deinit(allocator);
        self.map.deinit(allocator);
    }
};

fn loadAllMods(gpa: Allocator, store: store_mod.Store, slug: []const u8) !LoadedMods {
    const ids = try store.listModIds(gpa, slug);
    defer store_mod.freeStringSlice(gpa, ids);

    var res: LoadedMods = .{
        .parsed = .empty,
        .map = .empty,
    };
    errdefer res.deinit(gpa);

    for (ids) |mid| {
        const pm = store.loadModMeta(gpa, slug, mid) catch continue;
        try res.parsed.append(gpa, pm);
        try res.map.put(gpa, pm.value.id, pm.value);
    }
    return res;
}

fn findFlagValue(args: []const []const u8, flag: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], flag) and i + 1 < args.len) return args[i + 1];
    }
    return null;
}

fn hasFlag(args: []const []const u8, flag: []const u8) bool {
    for (args) |a| {
        if (std.mem.eql(u8, a, flag)) return true;
    }
    return false;
}

fn printHelp(out: *Io.Writer) !void {
    try out.writeAll(
        \\graft - Zero-bloat Linux-native Mod Manager (Zig)
        \\
        \\USAGE:
        \\  graft                                   Launch interactive TUI
        \\  graft tui [--game <slug>]               Launch TUI for a specific game
        \\  graft game scan [--dry-run]             Scan Steam & auto-add detected games
        \\  graft game detect <install-dir>         Scan engine & recommended mod strategies
        \\  graft game setup <slug> [--strategy <s>] Bootstrap loader/dirs for any engine (BepInEx, MelonLoader, UE4SS, Paks, RED4ext, GTA V, SKSE/F4SE, Source, Godot)
        \\  graft game add <name> --dir <path>      Register game (auto-detects engine & prompts)
        \\             [--slug <s>] [--strategy <id>] [--mod-subdir <rel>] [--method symlink|hardlink|copy]
        \\  graft game list | remove <slug>         Manage registered games
        \\  graft mod install <archive> --game <s>  Stage a .zip/.tar.gz/.tar mod
        \\             [--name <n>] [--version <v>] [--enable]
        \\  graft mod list|enable|disable|move|remove --game <s>
        \\  graft remote search <q> --provider thunderstore --community <slug>
        \\  graft remote info <id> --provider nexus --domain <nexus-game>
        \\  graft remote install <id|pkg> --game <s> --provider thunderstore|nexus ... [--enable]
        \\  graft profile list|create|switch|delete [name] --game <s>
        \\  graft conflicts --game <s>              Inspect file conflicts & winners
        \\  graft deploy --game <s> [--dry-run] [--apply-steam]  Deploy active profile (auto-detects DLL overrides)
        \\  graft launch-options --game <s> [--apply] [--extra-dll <d>]  Detect & write Steam WINEDLLOVERRIDES
        \\  graft purge --game <s>                  Unlink mods & restore vanilla backups
        \\  graft status --game <s>                 Show deployed vs pending status
        \\  graft verify --game <s> [--repair]      Verify deployed symlinks & SHA-256 integrity
        \\  graft pack export|import <file> --game <s>  Share or import modpack load orders
        \\  graft nxm install-handler|parse <uri>   Register or parse Nexus nxm:// links
        \\
        \\GLOBAL FLAGS:
        \\  --json                                  Emit machine-readable JSON output
        \\  -h, --help                              Show this help
        \\  -V, --version                           Show version
        \\
    );
}
