//! The palette.
//!
//! Colours are stated outright rather than inherited from the terminal, so
//! that the three views look like one program whatever theme is behind them.
//! The cost is that a light terminal gets a dark panel, which is why
//! `--no-color` and `NO_COLOR` exist: they fall everything back to `.default`
//! and let the terminal decide, including the background.

const std = @import("std");
const renderer = @import("terminal/renderer.zig");

const Color = renderer.Color;
const Style = renderer.Style;

fn rgb(r: u8, g: u8, b: u8) Color {
    return .{ .rgb = .{ .r = r, .g = g, .b = b } };
}

pub const Theme = struct {
    background: Color,
    text: Style,
    dim: Style,
    title: Style,
    /// NixOS blue, used for anything that is a handle onto something else.
    accent: Style,
    selected: Style,
    /// Sizes and counts, kept distinguishable from names so a column of
    /// numbers reads as a column.
    number: Style,
    separator: Style,
    /// A tab that exists in the design but is not implemented yet. Dimmed
    /// rather than hidden, so the shape of the program is visible and the
    /// unfinished parts are obviously unfinished.
    inactive: Style,

    pub fn forTerminal(color: bool) Theme {
        return if (color) full else plain;
    }
};

/// Near-black with NixOS blue, as designed.
const full: Theme = .{
    .background = rgb(0x0d, 0x11, 0x17),
    .text = .{ .fg = rgb(0xc9, 0xd1, 0xd9), .bg = rgb(0x0d, 0x11, 0x17) },
    .dim = .{ .fg = rgb(0x6e, 0x76, 0x81), .bg = rgb(0x0d, 0x11, 0x17) },
    .title = .{
        .fg = rgb(0x7e, 0xba, 0xe4),
        .bg = rgb(0x0d, 0x11, 0x17),
        .attrs = .{ .bold = true },
    },
    .accent = .{ .fg = rgb(0x7e, 0xba, 0xe4), .bg = rgb(0x0d, 0x11, 0x17) },
    .selected = .{ .fg = rgb(0xf0, 0xf6, 0xfc), .bg = rgb(0x1f, 0x3b, 0x66) },
    .number = .{ .fg = rgb(0x8b, 0x94, 0x9e), .bg = rgb(0x0d, 0x11, 0x17) },
    .separator = .{ .fg = rgb(0x30, 0x36, 0x3d), .bg = rgb(0x0d, 0x11, 0x17) },
    .inactive = .{ .fg = rgb(0x4b, 0x52, 0x59), .bg = rgb(0x0d, 0x11, 0x17) },
};

/// Everything deferred to the terminal. Selection still has to be visible, so
/// it uses reverse video, which works on any theme.
const plain: Theme = .{
    .background = .default,
    .text = .{},
    .dim = .{ .attrs = .{ .dim = true } },
    .title = .{ .attrs = .{ .bold = true } },
    .accent = .{},
    .selected = .{ .attrs = .{ .reverse = true } },
    .number = .{},
    .separator = .{ .attrs = .{ .dim = true } },
    .inactive = .{ .attrs = .{ .dim = true } },
};

const testing = std.testing;

test "the plain theme never names a colour" {
    const t = Theme.forTerminal(false);
    try testing.expect(Color.eql(t.background, .default));
    try testing.expect(Color.eql(t.text.fg, .default));
    try testing.expect(Color.eql(t.text.bg, .default));
    try testing.expect(Color.eql(t.title.fg, .default));
    try testing.expect(Color.eql(t.accent.fg, .default));

    // The selection still has to be visible without colour.
    try testing.expect(t.selected.attrs.reverse);
}

test "the full theme paints its own background everywhere" {
    const t = Theme.forTerminal(true);

    // Any cell left at the panel background has to match it, or the panel
    // shows seams where a style forgot to set bg.
    for ([_]Style{ t.text, t.dim, t.title, t.accent, t.number, t.separator, t.inactive }) |s| {
        try testing.expect(Color.eql(s.bg, t.background));
    }

    // The selection is the one thing allowed to differ.
    try testing.expect(!Color.eql(t.selected.bg, t.background));
}
