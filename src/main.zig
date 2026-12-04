//! Entry point: terminal setup and teardown, and the event loop.
//!
//! The poll set lives here rather than in tty.zig, because the loop waits on
//! more than the terminal — the worker self-pipe and SIGWINCH join it as they
//! land.
//!
//! Note the line endings below. Raw mode clears OPOST, so the kernel no longer
//! turns "\n" into "\r\n" on the way out; a bare "\n" moves down a line
//! without returning the carriage, and the output walks off to the right. Once
//! renderer.zig exists it will position the cursor explicitly and this stops
//! being a concern, but anything written by hand before then has to carry its
//! own "\r".

const std = @import("std");
const posix = std.posix;
const tty_mod = @import("terminal/tty.zig");

/// Restores the terminal before the trace is printed. Zig does not unwind, so
/// without this a panic leaves the terminal in raw mode.
pub const panic = tty_mod.panic;

pub fn main() !void {
    var tty = tty_mod.Tty.open() catch |err| switch (err) {
        // Expected when run without a terminal (a cron job, a pipeline).
        // Exit rather than returning the error, so there is no stack trace
        // for a condition that is not a bug.
        error.NoControllingTerminal, error.NotATerminal => {
            std.debug.print("nixwalk: no controlling terminal\n", .{});
            std.process.exit(1);
        },
        else => |e| return e,
    };
    defer tty.close();

    const size = try tty.size();

    // `teardown` stays empty for now: nothing has been switched on that needs
    // undoing. ansi.zig will register the alternate-screen exit and cursor
    // show here, as opaque bytes.

    try tty.enableRaw();

    // Through the tty rather than stderr: this reports on the terminal it just
    // opened, and stderr may be pointed somewhere else entirely.
    try report(&tty, size);
    try loop(&tty);
}

fn report(tty: *tty_mod.Tty, size: tty_mod.Tty.Size) !void {
    var buf: [512]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf,
        \\nixwalk — tty probe
        \\  rows         {d}
        \\  cols         {d}
        \\  pixel_width  {d}{s}
        \\  pixel_height {d}
        \\
        \\raw mode on. keys arrive as bytes; q quits.
        \\
    , .{
        size.rows,
        size.cols,
        size.pixel_width,
        if (size.pixel_width == 0) "  (not reported)" else "",
        size.pixel_height,
    });

    try writeLines(tty, text);
}

/// Writes text whose lines are separated by "\n", supplying the "\r" that
/// OPOST would have added for us.
fn writeLines(tty: *tty_mod.Tty, text: []const u8) !void {
    var rest = text;
    while (std.mem.indexOfScalar(u8, rest, '\n')) |i| {
        try tty.writeAll(rest[0..i]);
        try tty.writeAll("\r\n");
        rest = rest[i + 1 ..];
    }
    try tty.writeAll(rest);
}

fn loop(tty: *tty_mod.Tty) !void {
    var fds = [_]posix.pollfd{
        .{ .fd = tty.fd, .events = posix.POLL.IN, .revents = 0 },
    };

    var buf: [64]u8 = undefined;
    var column: usize = 0;

    while (true) {
        _ = try posix.poll(&fds, -1);

        // Hangup comes from here, not from read() returning 0 — with
        // VMIN=0/VTIME=0 a 0-byte read only means "nothing waiting".
        if (fds[0].revents & (posix.POLL.HUP | posix.POLL.ERR) != 0) break;
        if (fds[0].revents & posix.POLL.IN == 0) continue;

        const n = try tty.read(&buf);
        if (n == 0) continue;

        for (buf[0..n]) |byte| {
            if (byte == 'q') {
                // Leave the cursor at column 0 so the shell prompt that
                // follows starts where it expects to.
                try tty.writeAll("\r\n");
                return;
            }

            var hex: [3]u8 = undefined;
            try tty.writeAll(try std.fmt.bufPrint(&hex, "{x:0>2} ", .{byte}));

            column += 1;
            if (column == 16) {
                try tty.writeAll("\r\n");
                column = 0;
            }
        }
    }

    try tty.writeAll("\r\n");
}

// Zig collects test blocks only from files the test root actually references,
// and an ordinary `@import` at the top of a file is not enough. Without this
// list `zig build test` reports success having run nothing, so every module
// has to be named here explicitly.
test {
    _ = @import("terminal/ansi.zig");
    _ = @import("terminal/input.zig");
    _ = @import("terminal/renderer.zig");
    _ = @import("terminal/tty.zig");
}
