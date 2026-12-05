//! Entry point: terminal setup and teardown.
//!
//! Everything here is about getting into, and reliably back out of, the state
//! the renderer draws into. The event loop itself lives in app.zig.

const std = @import("std");
const app_mod = @import("app.zig");
const ansi = @import("terminal/ansi.zig");
const tty_mod = @import("terminal/tty.zig");

/// Restores the terminal before the trace is printed. Zig does not unwind, so
/// without this a panic leaves the terminal in raw mode on the alternate
/// screen, with the trace painted over the frame.
pub const panic = tty_mod.panic;

pub fn main() !void {
    var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
    defer _ = debug_allocator.deinit();
    const gpa = debug_allocator.allocator();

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

    try tty.enableRaw();

    // Registered before the setup bytes are written, not after. The teardown
    // has to already be armed by the time the alternate screen is entered, or
    // a crash in between would leave the terminal there. Writing it when
    // nothing was set up yet is harmless.
    tty.teardown = ansi.teardown;
    try tty.writeAll(ansi.setup);

    var app = try app_mod.App.init(gpa, &tty);
    defer app.deinit();

    try app.run();
}

// Zig collects test blocks only from files the test root actually references,
// and an ordinary `@import` at the top of a file is not enough. Without this
// list `zig build test` reports success having run nothing, so every module
// has to be named here explicitly.
test {
    _ = @import("app.zig");
    _ = @import("nix/graph.zig");
    _ = @import("nix/store.zig");
    _ = @import("terminal/ansi.zig");
    _ = @import("terminal/input.zig");
    _ = @import("terminal/renderer.zig");
    _ = @import("terminal/tty.zig");
}
