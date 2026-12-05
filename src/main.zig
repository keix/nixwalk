//! Entry point: argument handling, loading, and terminal setup and teardown.
//!
//! The store is loaded before the alternate screen is entered, so that a nix
//! failure prints like an ordinary command-line error instead of flashing past
//! inside a TUI that is about to tear itself down.

const std = @import("std");
const app_mod = @import("app.zig");
const ansi = @import("terminal/ansi.zig");
const graph_mod = @import("nix/graph.zig");
const store_mod = @import("nix/store.zig");
const tty_mod = @import("terminal/tty.zig");

/// Restores the terminal before the trace is printed. Zig does not unwind, so
/// without this a panic leaves the terminal in raw mode on the alternate
/// screen, with the trace painted over the frame.
pub const panic = tty_mod.panic;

const usage =
    \\nixwalk — walk your system.
    \\
    \\Usage:
    \\  nixwalk [path]      explore the closure of a path
    \\                      (default: /run/current-system)
    \\  nixwalk --store     explore every path in the store
    \\
    \\Options:
    \\  --no-color          leave colours to the terminal
    \\  -h, --help          this
    \\
;

const Options = struct {
    scope: store_mod.Scope = store_mod.Scope.current_system,
    label: []const u8 = "/run/current-system",
    color: bool = true,
    help: bool = false,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    const options = parseArgs(init) catch {
        std.debug.print("{s}", .{usage});
        std.process.exit(2);
    };

    if (options.help) {
        std.debug.print("{s}", .{usage});
        return;
    }

    // Loaded first: nix errors belong on an ordinary terminal, not on a
    // screen we are about to leave.
    var store = store_mod.Store.load(gpa, init.io, options.scope) catch |err| {
        std.debug.print("nixwalk: could not read the store: {t}\n", .{err});
        std.process.exit(1);
    };
    defer store.deinit();

    var graph = try graph_mod.Graph.init(gpa, &store);
    defer graph.deinit();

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

    var app = try app_mod.App.init(gpa, &tty, &store, &graph, options.label, options.color);
    defer app.deinit();

    try app.run();
}

fn parseArgs(init: std.process.Init) !Options {
    var options: Options = .{};

    // NO_COLOR is honoured whatever its value, which is what the convention
    // asks for.
    if (init.environ_map.get("NO_COLOR")) |_| options.color = false;

    var it = init.minimal.args.iterate();
    _ = it.next();

    var root: ?[]const u8 = null;
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--store")) {
            options.scope = .whole_store;
            options.label = "/nix/store";
        } else if (std.mem.eql(u8, arg, "--no-color")) {
            options.color = false;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            options.help = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownOption;
        } else if (root != null) {
            return error.TooManyPaths;
        } else {
            root = arg;
        }
    }

    if (root) |path| {
        if (options.scope == .whole_store) return error.ConflictingScope;
        options.scope = .{ .closure = path };
        options.label = path;
    }

    return options;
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
    _ = @import("theme.zig");
    _ = @import("keymap.zig");
    _ = @import("views/graph.zig");
    _ = @import("views/inspector.zig");
    _ = @import("views/tree.zig");
}
