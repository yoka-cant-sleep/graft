const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const Io = std.Io;

pub const Size = struct {
    cols: u16,
    rows: u16,
};

pub const MousePos = struct {
    col: u16,
    row: u16,
};

pub const Key = union(enum) {
    char: u8,
    up,
    down,
    left,
    right,
    enter,
    esc,
    backspace,
    tab,
    ctrl_c,
    mouse_click: MousePos,
    scroll_up,
    scroll_down,
    unknown,
};

const Winsize = extern struct {
    ws_row: u16,
    ws_col: u16,
    ws_xpixel: u16,
    ws_ypixel: u16,
};

const TIOCGWINSZ: u32 = 0x5413;

pub const Terminal = struct {
    stdin_fd: posix.fd_t,
    stdout_fd: posix.fd_t,
    orig_termios: posix.termios,
    io: Io,

    pub fn enterRaw(io: Io) !Terminal {
        const stdin_fd = posix.STDIN_FILENO;
        const stdout_fd = posix.STDOUT_FILENO;

        const orig = try posix.tcgetattr(stdin_fd);
        var raw = orig;

        // Input flags: disable IXON, ICRNL, BRKINT, INPCK, ISTRIP
        raw.iflag.IXON = false;
        raw.iflag.ICRNL = false;
        raw.iflag.BRKINT = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;

        // Output flags: disable OPOST
        raw.oflag.OPOST = false;

        // Local flags: disable ECHO, ICANON, IEXTEN, ISIG
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;

        // Non-blocking / immediate reads with poll
        raw.cc[@intFromEnum(posix.V.MIN)] = 0;
        raw.cc[@intFromEnum(posix.V.TIME)] = 0;

        try posix.tcsetattr(stdin_fd, .FLUSH, raw);

        // Enter alternate screen buffer, hide cursor, enable SGR 1006 mouse click tracking, clear screen
        writeAllRaw(stdout_fd, "\x1b[?1049h\x1b[?25l\x1b[?1000h\x1b[?1006h\x1b[2J\x1b[H");

        return .{
            .stdin_fd = stdin_fd,
            .stdout_fd = stdout_fd,
            .orig_termios = orig,
            .io = io,
        };
    }

    pub fn deinit(self: *Terminal) void {
        // Disable mouse tracking, reset attributes, show cursor, leave alternate screen
        writeAllRaw(self.stdout_fd, "\x1b[?1006l\x1b[?1000l\x1b[0m\x1b[?25h\x1b[?1049l");
        posix.tcsetattr(self.stdin_fd, .FLUSH, self.orig_termios) catch {};
    }

    pub fn getSize(self: Terminal) Size {
        var ws: Winsize = .{ .ws_row = 24, .ws_col = 80, .ws_xpixel = 0, .ws_ypixel = 0 };
        const rc = linux.ioctl(self.stdout_fd, TIOCGWINSZ, @intFromPtr(&ws));
        if (rc == 0 and ws.ws_col > 0 and ws.ws_row > 0) {
            return .{ .cols = ws.ws_col, .rows = ws.ws_row };
        }
        return .{ .cols = 80, .rows = 24 };
    }

    pub fn flush(self: Terminal, bytes: []const u8) void {
        writeAllRaw(self.stdout_fd, bytes);
    }

    /// Waits up to `timeout_ms` for a key press or mouse event (returns null on timeout).
    pub fn readKey(self: Terminal, timeout_ms: i32) !?Key {
        var fds = [_]posix.pollfd{
            .{ .fd = self.stdin_fd, .events = posix.POLL.IN, .revents = 0 },
        };
        const ready = try posix.poll(&fds, timeout_ms);
        if (ready == 0) return null;

        var buf: [32]u8 = undefined;
        const n = readFd(self.stdin_fd, &buf);
        if (n == 0) return null;

        return parseInput(buf[0..n]);
    }
};

pub fn parseInput(buf: []const u8) Key {
    if (buf.len == 0) return .unknown;
    if (buf[0] == 3) return .ctrl_c;
    if (buf[0] == '\r' or buf[0] == '\n') return .enter;
    if (buf[0] == '\t') return .tab;
    if (buf[0] == 127 or buf[0] == 8) return .backspace;

    if (buf[0] == 0x1b) {
        if (buf.len >= 3 and buf[1] == '[') {
            // SGR 1006 Mouse sequence: ESC [ < btn ; col ; row M/m
            if (buf[2] == '<') {
                return parseSgrMouse(buf[3..]);
            }
            return switch (buf[2]) {
                'A' => .up,
                'B' => .down,
                'C' => .right,
                'D' => .left,
                else => .unknown,
            };
        }
        return .esc;
    }

    if (buf[0] >= 32 and buf[0] <= 126) {
        return .{ .char = buf[0] };
    }
    return .unknown;
}

fn parseSgrMouse(rest: []const u8) Key {
    // Expected format: "<btn>;<col>;<row>M" (press) or "...m" (release)
    var end_idx: ?usize = null;
    var is_press = false;
    for (rest, 0..) |ch, i| {
        if (ch == 'M') {
            end_idx = i;
            is_press = true;
            break;
        }
        if (ch == 'm') {
            end_idx = i;
            is_press = false;
            break;
        }
    }
    const end = end_idx orelse return .unknown;
    if (!is_press) return .unknown; // Ignore button release events

    var parts = std.mem.splitScalar(u8, rest[0..end], ';');
    const btn_s = parts.next() orelse return .unknown;
    const col_s = parts.next() orelse return .unknown;
    const row_s = parts.next() orelse return .unknown;

    const btn = std.fmt.parseInt(u16, btn_s, 10) catch return .unknown;
    const col = std.fmt.parseInt(u16, col_s, 10) catch return .unknown;
    const row = std.fmt.parseInt(u16, row_s, 10) catch return .unknown;

    if (btn == 64) return .scroll_up;
    if (btn == 65) return .scroll_down;
    // Left click (button 0)
    if ((btn & 0x03) == 0 and (btn & 0x40) == 0) {
        return .{ .mouse_click = .{ .col = col, .row = row } };
    }
    return .unknown;
}

fn readFd(fd: posix.fd_t, buf: []u8) usize {
    const rc = linux.read(fd, buf.ptr, buf.len);
    const signed: isize = @bitCast(rc);
    if (signed <= 0) return 0;
    return @intCast(signed);
}

fn writeAllRaw(fd: posix.fd_t, data: []const u8) void {
    var written: usize = 0;
    while (written < data.len) {
        const rc = linux.write(fd, data[written..].ptr, data.len - written);
        const signed: isize = @bitCast(rc);
        if (signed <= 0) break;
        written += @intCast(signed);
    }
}

pub fn moveTo(writer: *Io.Writer, row: usize, col: usize) !void {
    try writer.print("\x1b[{d};{d}H", .{ row, col });
}

pub fn writeClipped(writer: *Io.Writer, text: []const u8, max_cols: usize) !void {
    if (max_cols == 0) return;
    if (text.len <= max_cols) {
        try writer.writeAll(text);
        if (text.len < max_cols) {
            try writer.splatByteAll(' ', max_cols - text.len);
        }
    } else if (max_cols >= 2) {
        try writer.writeAll(text[0 .. max_cols - 1]);
        try writer.writeByte('~');
    } else {
        try writer.writeAll(text[0..max_cols]);
    }
}

test "parseInput decodes SGR 1006 mouse clicks and wheel events" {
    const click = parseInput("\x1b[<0;24;11M");
    switch (click) {
        .mouse_click => |pos| {
            try std.testing.expectEqual(@as(u16, 24), pos.col);
            try std.testing.expectEqual(@as(u16, 11), pos.row);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(Key.unknown, parseInput("\x1b[<0;24;11m"));
    try std.testing.expectEqual(Key.scroll_up, parseInput("\x1b[<64;10;5M"));
    try std.testing.expectEqual(Key.scroll_down, parseInput("\x1b[<65;10;5M"));
}
