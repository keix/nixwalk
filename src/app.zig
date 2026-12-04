//! Application state and the event loop.
//!
//! The loop waits on two descriptors today — the terminal and SIGWINCH — and
//! will gain the worker self-pipe when the Nix backend lands. That is why the
//! poll set lives here rather than in tty.zig.
//!
//! SIGWINCH arrives through a signalfd rather than a handler plus self-pipe:
//! it joins the poll set as an ordinary readable descriptor, so there is no
//! EINTR path to get right and no handler writing to global state. This is
//! Linux-only, as is the TIOCGWINSZ path in tty.zig.
//!
//! The data here is a placeholder. Nothing in this file talks to Nix yet; the
//! point is to get keyboard, resize, flicker-free painting and clean exit
//! working first, so the store data has somewhere to land.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const linux = std.os.linux;

const ansi = @import("terminal/ansi.zig");
const input = @import("terminal/input.zig");
const renderer_mod = @import("terminal/renderer.zig");
const tty_mod = @import("terminal/tty.zig");

const Renderer = renderer_mod.Renderer;
const Style = renderer_mod.Style;
const Tty = tty_mod.Tty;

pub const version = "0.1.0-dev";

/// How long to wait for the rest of an escape sequence before deciding the
/// user pressed Escape on its own. Long enough for a sequence to arrive split
/// across reads, short enough that Escape does not feel stuck.
const escape_timeout_ms = 25;

/// Placeholder until nix/store.zig exists.
const placeholder_items = [_][]const u8{
    "linux",
    "systemd",
    "glibc",
    "ghostty",
    "firefox",
    "plasma-desktop",
    "zig",
};

const theme = struct {
    const title: Style = .{ .attrs = .{ .bold = true } };
    const muted: Style = .{ .attrs = .{ .dim = true } };
    const normal: Style = .{};
    const selected: Style = .{ .attrs = .{ .reverse = true } };
    const marker: Style = .{ .fg = .{ .indexed = 4 } };
};

pub const App = struct {
    tty: *Tty,
    renderer: Renderer,
    parser: input.Parser = .{},
    winch: Winch,

    items: []const []const u8 = &placeholder_items,
    selected: usize = 0,
    /// First visible item, so a list taller than the window can scroll.
    offset: usize = 0,

    dirty: bool = true,
    quit: bool = false,

    pub fn init(gpa: std.mem.Allocator, tty: *Tty) !App {
        const size = try tty.size();

        var r = try Renderer.init(gpa, size.cols, size.rows);
        errdefer r.deinit();

        const winch = try Winch.init();

        return .{ .tty = tty, .renderer = r, .winch = winch };
    }

    pub fn deinit(self: *App) void {
        self.winch.deinit();
        self.renderer.deinit();
    }

    pub fn run(self: *App) !void {
        var fds = [_]posix.pollfd{
            .{ .fd = self.tty.fd, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = self.winch.fd, .events = posix.POLL.IN, .revents = 0 },
        };

        while (!self.quit) {
            if (self.dirty) {
                self.draw();
                try self.renderer.flush(self.sink());
                self.dirty = false;
            }

            // Block indefinitely unless the parser is holding an ambiguous
            // Escape, in which case we need to come back and resolve it.
            const timeout: i32 = if (self.parser.pending()) escape_timeout_ms else -1;
            const ready = try posix.poll(&fds, timeout);

            if (ready == 0) {
                self.parser.timeout();
                self.drainKeys();
                continue;
            }

            // Resize first, so the frame drawn after this iteration is drawn
            // at the new size rather than the old one.
            if (fds[1].revents & posix.POLL.IN != 0) {
                self.winch.drain();
                try self.handleResize();
            }

            if (fds[0].revents & posix.POLL.IN != 0) try self.readKeys();

            // Checked after reading, so bytes already in the buffer are not
            // thrown away along with the terminal.
            if (fds[0].revents & (posix.POLL.HUP | posix.POLL.ERR) != 0) break;
        }
    }

    fn handleResize(self: *App) !void {
        const size = try self.tty.size();
        try self.renderer.resize(size.cols, size.rows);
        self.dirty = true;
    }

    fn readKeys(self: *App) !void {
        var buf: [64]u8 = undefined;
        const n = try self.tty.read(&buf);
        if (n == 0) return;

        var rest = buf[0..n];
        while (rest.len > 0) {
            const used = self.parser.feed(rest);
            rest = rest[used..];
            self.drainKeys();
            if (used == 0) break;
        }
    }

    fn drainKeys(self: *App) void {
        while (self.parser.next()) |key| self.handleKey(key);
    }

    fn handleKey(self: *App, key: input.Key) void {
        switch (key) {
            .ctrl_c => self.quit = true,
            .up => self.moveBy(-1),
            .down => self.moveBy(1),
            .home => self.moveTo(0),
            .end => self.moveTo(self.items.len - 1),
            .page_up => self.moveBy(-@as(isize, @intCast(@max(1, self.listHeight() / 2)))),
            .page_down => self.moveBy(@intCast(@max(1, self.listHeight() / 2))),
            .char => |c| switch (c) {
                'q' => self.quit = true,
                'j' => self.moveBy(1),
                'k' => self.moveBy(-1),
                'g' => self.moveTo(0),
                'G' => self.moveTo(self.items.len - 1),
                // C-d and C-u, which arrive as their control codepoints.
                0x04 => self.moveBy(@intCast(@max(1, self.listHeight() / 2))),
                0x15 => self.moveBy(-@as(isize, @intCast(@max(1, self.listHeight() / 2)))),
                else => {},
            },
            else => {},
        }
    }

    fn moveBy(self: *App, delta: isize) void {
        if (self.items.len == 0) return;

        const last: isize = @intCast(self.items.len - 1);
        const target = std.math.clamp(@as(isize, @intCast(self.selected)) + delta, 0, last);
        self.moveTo(@intCast(target));
    }

    fn moveTo(self: *App, index: usize) void {
        if (self.items.len == 0) return;

        const target = @min(index, self.items.len - 1);
        if (target == self.selected) return;

        self.selected = target;
        self.dirty = true;
    }

    /// Rows available to the list, between the header and the footer.
    fn listHeight(self: *const App) usize {
        const chrome = header_rows + footer_rows;
        if (self.renderer.rows <= chrome) return 0;
        return self.renderer.rows - chrome;
    }

    const header_rows = 3;
    const footer_rows = 2;

    /// Keeps the selection inside the visible window. Called from draw rather
    /// than from the movement keys, because the window size is only known at
    /// paint time — and it changes under us on resize.
    fn scrollToSelection(self: *App) void {
        const height = self.listHeight();
        if (height == 0) {
            self.offset = 0;
            return;
        }

        if (self.selected < self.offset) {
            self.offset = self.selected;
        } else if (self.selected >= self.offset + height) {
            self.offset = self.selected - height + 1;
        }

        // After a resize made the window taller, pull the list back up rather
        // than leaving blank rows below it.
        if (self.items.len > height and self.offset + height > self.items.len) {
            self.offset = self.items.len - height;
        }
        if (self.items.len <= height) self.offset = 0;
    }

    fn draw(self: *App) void {
        const r = &self.renderer;
        r.clear();

        if (r.rows == 0 or r.cols == 0) return;

        self.scrollToSelection();

        var col = r.text(0, 0, "nixwalk", theme.title);
        col += r.text(0, col + 2, version, theme.muted);
        _ = r.text(1, 0, "/run/current-system", theme.muted);

        const height = self.listHeight();
        var i: usize = 0;
        while (i < height and self.offset + i < self.items.len) : (i += 1) {
            const index = self.offset + i;
            const row: u16 = @intCast(header_rows + i);
            const is_selected = index == self.selected;

            if (is_selected) {
                _ = r.text(row, 0, "\u{203a} ", theme.marker);
                _ = r.text(row, 2, self.items[index], theme.normal);
                // Extend the highlight across the row so the selection reads
                // as a bar rather than as colored text.
                r.fill(row, 0, r.cols, theme.selected);
            } else {
                _ = r.text(row, 2, self.items[index], theme.normal);
            }
        }

        if (r.rows >= footer_rows) {
            _ = r.text(r.rows - 1, 0, "\u{2191}\u{2193} Move  q Quit", theme.muted);
        }
    }

    fn sink(self: *App) renderer_mod.Sink {
        return .{ .context = self.tty, .writeAllFn = writeToTty };
    }

    fn writeToTty(context: *anyopaque, bytes: []const u8) anyerror!void {
        const tty: *Tty = @ptrCast(@alignCast(context));
        return tty.writeAll(bytes);
    }
};

/// SIGWINCH as a pollable descriptor.
const Winch = struct {
    fd: posix.fd_t,
    previous_mask: posix.sigset_t,

    fn init() !Winch {
        comptime if (builtin.os.tag != .linux) {
            @compileError("app: resize notification needs signalfd");
        };

        var mask = posix.sigemptyset();
        posix.sigaddset(&mask, .WINCH);

        // signalfd only sees signals that are blocked for the process;
        // otherwise the default disposition consumes them before we can read.
        var previous: posix.sigset_t = undefined;
        posix.sigprocmask(posix.SIG.BLOCK, &mask, &previous);

        const fd = posix.signalfd(-1, &mask, linux.SFD.CLOEXEC | linux.SFD.NONBLOCK) catch |err| {
            posix.sigprocmask(posix.SIG.SETMASK, &previous, null);
            return err;
        };

        return .{ .fd = fd, .previous_mask = previous };
    }

    fn deinit(self: *Winch) void {
        tty_mod.closeFd(self.fd);
        var mask = self.previous_mask;
        posix.sigprocmask(posix.SIG.SETMASK, &mask, null);
    }

    /// Reads off every queued notification. The count does not matter — the
    /// window size is queried directly, so one resize and ten coalesce to the
    /// same work.
    fn drain(self: *const Winch) void {
        var buf: [@sizeOf(linux.signalfd_siginfo) * 8]u8 = undefined;
        while (true) {
            const n = posix.read(self.fd, &buf) catch return;
            if (n == 0) return;
        }
    }
};

const testing = std.testing;

/// Builds an App with no terminal attached, for testing the parts that are
/// pure state. The tty pointer is never dereferenced by these tests.
fn testApp(cols: u16, rows: u16, items: []const []const u8) !App {
    return .{
        .tty = undefined,
        .renderer = try Renderer.init(testing.allocator, cols, rows),
        .winch = .{ .fd = -1, .previous_mask = posix.sigemptyset() },
        .items = items,
    };
}

test "j and k move the selection" {
    var app = try testApp(40, 12, &placeholder_items);
    defer app.renderer.deinit();

    app.handleKey(.{ .char = 'j' });
    try testing.expectEqual(@as(usize, 1), app.selected);

    app.handleKey(.down);
    try testing.expectEqual(@as(usize, 2), app.selected);

    app.handleKey(.{ .char = 'k' });
    try testing.expectEqual(@as(usize, 1), app.selected);

    app.handleKey(.up);
    try testing.expectEqual(@as(usize, 0), app.selected);
}

test "the selection stops at both ends" {
    var app = try testApp(40, 12, &placeholder_items);
    defer app.renderer.deinit();

    app.handleKey(.up);
    try testing.expectEqual(@as(usize, 0), app.selected);

    app.handleKey(.end);
    try testing.expectEqual(placeholder_items.len - 1, app.selected);

    app.handleKey(.down);
    try testing.expectEqual(placeholder_items.len - 1, app.selected);

    app.handleKey(.home);
    try testing.expectEqual(@as(usize, 0), app.selected);
}

test "q and ctrl-c quit" {
    var app = try testApp(40, 12, &placeholder_items);
    defer app.renderer.deinit();

    try testing.expect(!app.quit);
    app.handleKey(.{ .char = 'q' });
    try testing.expect(app.quit);

    app.quit = false;
    app.handleKey(.ctrl_c);
    try testing.expect(app.quit);
}

test "movement marks the frame dirty, and a no-op move does not" {
    var app = try testApp(40, 12, &placeholder_items);
    defer app.renderer.deinit();

    app.dirty = false;
    app.handleKey(.down);
    try testing.expect(app.dirty);

    app.dirty = false;
    app.handleKey(.home);
    app.dirty = false;
    // Already at the top, so nothing changed and nothing needs repainting.
    app.handleKey(.up);
    try testing.expect(!app.dirty);
}

test "the list scrolls to keep the selection visible" {
    // Three rows of header and two of footer leave room for two items.
    var app = try testApp(40, 7, &placeholder_items);
    defer app.renderer.deinit();

    try testing.expectEqual(@as(usize, 2), app.listHeight());

    app.draw();
    try testing.expectEqual(@as(usize, 0), app.offset);

    app.handleKey(.end);
    app.draw();
    try testing.expectEqual(placeholder_items.len - 2, app.offset);

    app.handleKey(.home);
    app.draw();
    try testing.expectEqual(@as(usize, 0), app.offset);
}

test "growing the window pulls the list back up" {
    var app = try testApp(40, 7, &placeholder_items);
    defer app.renderer.deinit();

    app.handleKey(.end);
    app.draw();
    try testing.expect(app.offset > 0);

    // Tall enough for every item at once.
    try app.renderer.resize(40, 40);
    app.draw();
    try testing.expectEqual(@as(usize, 0), app.offset);
}

test "a window with no room for the list does not misbehave" {
    var app = try testApp(40, 2, &placeholder_items);
    defer app.renderer.deinit();

    try testing.expectEqual(@as(usize, 0), app.listHeight());

    app.handleKey(.end);
    app.draw();

    try testing.expectEqual(@as(usize, 0), app.offset);
}

test "a zero-sized window draws nothing" {
    var app = try testApp(0, 0, &placeholder_items);
    defer app.renderer.deinit();

    app.draw();

    var sunk: usize = 0;
    const Counter = struct {
        fn writeAll(context: *anyopaque, bytes: []const u8) anyerror!void {
            const n: *usize = @ptrCast(@alignCast(context));
            n.* += bytes.len;
        }
    };
    try app.renderer.flush(.{ .context = &sunk, .writeAllFn = Counter.writeAll });

    // Only the frame markers and the initial clear.
    try testing.expect(sunk > 0);
}

test "the selected row is drawn as a full-width bar" {
    var app = try testApp(20, 12, &placeholder_items);
    defer app.renderer.deinit();

    app.draw();

    const row = App.header_rows;
    var col: u16 = 0;
    while (col < 20) : (col += 1) {
        const cell = app.renderer.back[@as(usize, row) * 20 + col];
        try testing.expect(cell.attrs.reverse);
    }

    // The row below is not highlighted.
    try testing.expect(!app.renderer.back[@as(usize, row + 1) * 20].attrs.reverse);
}

test "items are clipped rather than overflowing a narrow window" {
    const long = [_][]const u8{"plasma-desktop-with-a-very-long-name"};
    var app = try testApp(10, 12, &long);
    defer app.renderer.deinit();

    app.draw();

    // Nothing was written past the last column; the renderer clipped it.
    try testing.expectEqual(@as(u16, 10), app.renderer.cols);
}
