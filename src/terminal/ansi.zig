//! VT control sequences.
//!
//! Pure: this module never touches a file descriptor. It produces bytes and
//! leaves writing them to whoever owns the terminal. That is what lets the
//! renderer batch a whole frame into one write, and what lets tty.zig take
//! `teardown` as bytes it does not have to understand.

const std = @import("std");

pub const clear_screen = "\x1b[2J";
pub const clear_to_eol = "\x1b[K";
pub const cursor_home = "\x1b[H";

pub const hide_cursor = "\x1b[?25l";
pub const show_cursor = "\x1b[?25h";

pub const enter_alt_screen = "\x1b[?1049h";
pub const leave_alt_screen = "\x1b[?1049l";

/// Synchronized Output. A terminal that understands this will not repaint
/// between the two, so a frame is never shown half-drawn. Terminals that do
/// not understand it ignore both, which is why it is safe to send
/// unconditionally.
pub const begin_sync = "\x1b[?2026h";
pub const end_sync = "\x1b[?2026l";

pub const reset = "\x1b[0m";

/// Autowrap off while painting. With it on, writing the bottom-right cell
/// leaves the cursor in the pending-wrap state, and the terminal scrolls the
/// whole screen up by a line — the frame would crawl upward as it is drawn.
pub const disable_autowrap = "\x1b[?7l";
pub const enable_autowrap = "\x1b[?7h";

/// Bytes that put the terminal into the state the renderer draws into.
pub const setup = enter_alt_screen ++ hide_cursor ++ disable_autowrap;

/// Everything above, undone, in the order that leaves a usable terminal
/// whenever it is written — including from a signal or panic handler, which is
/// why it has to be one static string with no formatting.
///
/// end_sync comes first: if we die mid-frame the terminal may still be holding
/// its repaint, and leaving the alternate screen while synchronized output is
/// on can leave the primary screen stale.
pub const teardown = end_sync ++ reset ++ enable_autowrap ++ show_cursor ++ leave_alt_screen;

pub const Color = union(enum) {
    default,
    /// The terminal's 256-color palette. 0-7 are the ANSI colors, 8-15 their
    /// bright variants, both of which follow the user's theme.
    indexed: u8,
    rgb: Rgb,

    pub const Rgb = struct { r: u8, g: u8, b: u8 };

    pub fn eql(a: Color, b: Color) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .default => true,
            .indexed => |v| v == b.indexed,
            .rgb => |v| v.r == b.rgb.r and v.g == b.rgb.g and v.b == b.rgb.b,
        };
    }
};

pub const Attributes = packed struct {
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    reverse: bool = false,

    pub fn eql(a: Attributes, b: Attributes) bool {
        return @as(u5, @bitCast(a)) == @as(u5, @bitCast(b));
    }
};

/// Longest byte sequence any function here can produce, so callers can size a
/// stack buffer without guessing.
pub const max_sequence_len = 64;

/// Moves the cursor. Rows and columns are 1-based, as VT counts them; callers
/// working in 0-based grid coordinates add one at the boundary.
pub fn moveTo(buf: []u8, row: u16, col: u16) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, "\x1b[{d};{d}H", .{ row, col });
}

/// A full style, reset first.
///
/// Resetting rather than computing the difference from the previous style is a
/// deliberate trade: a few more bytes per style change, in exchange for no
/// state to get out of sync with what the terminal actually has. Style changes
/// are rare compared to cells.
pub fn style(buf: []u8, fg: Color, bg: Color, attrs: Attributes) error{NoSpaceLeft}![]const u8 {
    var w: usize = 0;

    w += (try copy(buf[w..], "\x1b[0")).len;

    if (attrs.bold) w += (try copy(buf[w..], ";1")).len;
    if (attrs.dim) w += (try copy(buf[w..], ";2")).len;
    if (attrs.italic) w += (try copy(buf[w..], ";3")).len;
    if (attrs.underline) w += (try copy(buf[w..], ";4")).len;
    if (attrs.reverse) w += (try copy(buf[w..], ";7")).len;

    w += (try colorParams(buf[w..], fg, .foreground)).len;
    w += (try colorParams(buf[w..], bg, .background)).len;

    w += (try copy(buf[w..], "m")).len;
    return buf[0..w];
}

const Plane = enum { foreground, background };

fn colorParams(buf: []u8, color: Color, plane: Plane) error{NoSpaceLeft}![]const u8 {
    // 38/48 select the extended-color forms; 39/49 are "back to default",
    // which the leading reset already did.
    const base: u8 = switch (plane) {
        .foreground => 38,
        .background => 48,
    };

    return switch (color) {
        .default => buf[0..0],
        .indexed => |index| std.fmt.bufPrint(buf, ";{d};5;{d}", .{ base, index }),
        .rgb => |c| std.fmt.bufPrint(buf, ";{d};2;{d};{d};{d}", .{ base, c.r, c.g, c.b }),
    };
}

fn copy(buf: []u8, bytes: []const u8) error{NoSpaceLeft}![]const u8 {
    if (buf.len < bytes.len) return error.NoSpaceLeft;
    @memcpy(buf[0..bytes.len], bytes);
    return buf[0..bytes.len];
}

const testing = std.testing;

test "moveTo is 1-based" {
    var buf: [max_sequence_len]u8 = undefined;
    try testing.expectEqualStrings("\x1b[1;1H", try moveTo(&buf, 1, 1));
    try testing.expectEqualStrings("\x1b[24;80H", try moveTo(&buf, 24, 80));
}

test "the default style is a bare reset" {
    var buf: [max_sequence_len]u8 = undefined;
    try testing.expectEqualStrings("\x1b[0m", try style(&buf, .default, .default, .{}));
}

test "attributes" {
    var buf: [max_sequence_len]u8 = undefined;
    try testing.expectEqualStrings(
        "\x1b[0;1;4m",
        try style(&buf, .default, .default, .{ .bold = true, .underline = true }),
    );
}

test "indexed colors" {
    var buf: [max_sequence_len]u8 = undefined;
    try testing.expectEqualStrings(
        "\x1b[0;38;5;4;48;5;0m",
        try style(&buf, .{ .indexed = 4 }, .{ .indexed = 0 }, .{}),
    );
}

test "rgb colors" {
    var buf: [max_sequence_len]u8 = undefined;
    try testing.expectEqualStrings(
        "\x1b[0;38;2;255;128;0m",
        try style(&buf, .{ .rgb = .{ .r = 255, .g = 128, .b = 0 } }, .default, .{}),
    );
}

test "the widest style fits in max_sequence_len" {
    var buf: [max_sequence_len]u8 = undefined;
    const widest = try style(
        &buf,
        .{ .rgb = .{ .r = 255, .g = 255, .b = 255 } },
        .{ .rgb = .{ .r = 255, .g = 255, .b = 255 } },
        .{ .bold = true, .dim = true, .italic = true, .underline = true, .reverse = true },
    );
    try testing.expect(widest.len <= max_sequence_len);
}

test "color equality distinguishes the variants" {
    try testing.expect(Color.eql(.default, .default));
    try testing.expect(!Color.eql(.default, .{ .indexed = 0 }));
    try testing.expect(Color.eql(.{ .indexed = 7 }, .{ .indexed = 7 }));
    try testing.expect(!Color.eql(.{ .indexed = 7 }, .{ .indexed = 8 }));
    try testing.expect(Color.eql(
        .{ .rgb = .{ .r = 1, .g = 2, .b = 3 } },
        .{ .rgb = .{ .r = 1, .g = 2, .b = 3 } },
    ));
    try testing.expect(!Color.eql(
        .{ .rgb = .{ .r = 1, .g = 2, .b = 3 } },
        .{ .rgb = .{ .r = 1, .g = 2, .b = 4 } },
    ));
}

test "teardown ends on the primary screen" {
    try testing.expect(std.mem.endsWith(u8, teardown, leave_alt_screen));
    try testing.expect(std.mem.startsWith(u8, teardown, end_sync));
    try testing.expect(std.mem.indexOf(u8, teardown, show_cursor) != null);
}
