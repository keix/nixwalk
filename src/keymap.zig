//! What every key does, in one table.
//!
//! The dispatch, the footer hint and the help overlay all read from
//! `bindings`. Written out separately they drift: the footer ends up
//! advertising a key that was renamed, or omitting one that was added, and
//! nothing fails to make that visible. Here, adding a row adds the behaviour
//! and the documentation at once.
//!
//! This module knows what the keys mean, not what they do — app.zig turns an
//! `Action` into a change of state.

const std = @import("std");
const input = @import("terminal/input.zig");

const Key = input.Key;

pub const Tab = enum {
    tree,
    graph,
    detail,

    pub fn label(self: Tab) []const u8 {
        return switch (self) {
            .tree => "Tree",
            .graph => "Graph",
            .detail => "Detail",
        };
    }

    /// Every tab is built now. Kept because a half-finished view should
    /// refuse rather than show an empty panel, and the next one will want it.
    pub fn implemented(self: Tab) bool {
        _ = self;
        return true;
    }
};

pub const Action = enum {
    quit,
    help,

    move_up,
    move_down,
    half_page_up,
    half_page_down,
    to_top,
    to_bottom,

    open,
    close,
    toggle,

    copy_path,

    /// Graph view: how many hops out from the focus to draw.
    deeper,
    shallower,
    /// Graph view: follow referrers instead of references.
    reverse,
    /// Graph view: make the selected node the focus.
    refocus,

    tab_tree,
    tab_graph,
    tab_detail,
};

pub const Binding = struct {
    /// Every key that triggers this. The first is the one shown in the
    /// footer, where there is only room for one.
    keys: []const Key,
    action: Action,
    label: []const u8,
    /// Where it does something. Empty means everywhere.
    tabs: []const Tab = &.{},
    /// Whether it earns a place in the one-line footer, as opposed to
    /// appearing only in the help.
    in_footer: bool = false,

    pub fn appliesTo(self: Binding, tab: Tab) bool {
        if (self.tabs.len == 0) return true;
        for (self.tabs) |t| {
            if (t == tab) return true;
        }
        return false;
    }
};

const tree_only: []const Tab = &.{.tree};
const graph_only: []const Tab = &.{.graph};
const detail_only: []const Tab = &.{.detail};

pub const bindings = [_]Binding{
    .{
        .keys = &.{ .down, .{ .char = 'j' } },
        .action = .move_down,
        .label = "Move",
        .in_footer = true,
        .tabs = tree_only,
    },
    .{
        .keys = &.{ .down, .{ .char = 'j' } },
        .action = .move_down,
        .label = "Scroll",
        .in_footer = true,
        .tabs = detail_only,
    },
    .{ .keys = &.{ .up, .{ .char = 'k' } }, .action = .move_up, .label = "Up" },
    .{
        .keys = &.{ .right, .{ .char = 'l' } },
        .action = .open,
        .label = "Open",
        .tabs = tree_only,
        .in_footer = true,
    },
    .{
        .keys = &.{ .left, .{ .char = 'h' } },
        .action = .close,
        .label = "Close",
        .tabs = tree_only,
        .in_footer = true,
    },
    .{ .keys = &.{.enter}, .action = .toggle, .label = "Toggle", .tabs = tree_only },
    .{
        .keys = &.{ .down, .{ .char = 'j' } },
        .action = .move_down,
        .label = "Select",
        .tabs = graph_only,
        .in_footer = true,
    },
    .{
        .keys = &.{.enter},
        .action = .refocus,
        .label = "Focus here",
        .tabs = graph_only,
        .in_footer = true,
    },
    .{
        .keys = &.{ .{ .char = '+' }, .{ .char = '=' } },
        .action = .deeper,
        .label = "Deeper",
        .tabs = graph_only,
        .in_footer = true,
    },
    .{
        .keys = &.{.{ .char = '-' }},
        .action = .shallower,
        .label = "Shallower",
        .tabs = graph_only,
    },
    .{
        .keys = &.{.{ .char = 'r' }},
        .action = .reverse,
        .label = "Reverse",
        .tabs = graph_only,
        .in_footer = true,
    },
    .{ .keys = &.{ .home, .{ .char = 'g' } }, .action = .to_top, .label = "Top" },
    .{ .keys = &.{ .end, .{ .char = 'G' } }, .action = .to_bottom, .label = "Bottom" },
    .{
        .keys = &.{ .page_down, .{ .char = 0x04 } },
        .action = .half_page_down,
        .label = "Half page down",
    },
    .{
        .keys = &.{ .page_up, .{ .char = 0x15 } },
        .action = .half_page_up,
        .label = "Half page up",
    },
    .{ .keys = &.{.{ .char = 'y' }}, .action = .copy_path, .label = "Copy path", .in_footer = true },
    .{
        .keys = &.{.{ .char = '1' }},
        .action = .tab_tree,
        .label = "Tree",
        .tabs = &.{ .graph, .detail },
        .in_footer = true,
    },
    .{
        .keys = &.{.{ .char = '2' }},
        .action = .tab_graph,
        .label = "Graph",
        .tabs = &.{ .tree, .detail },
    },
    .{
        .keys = &.{.{ .char = '3' }},
        .action = .tab_detail,
        .label = "Detail",
        .tabs = tree_only,
        .in_footer = true,
    },
    .{ .keys = &.{.{ .char = '?' }}, .action = .help, .label = "Help", .in_footer = true },
    .{ .keys = &.{ .{ .char = 'q' }, .ctrl_c }, .action = .quit, .label = "Quit", .in_footer = true },
};

pub fn lookup(key: Key, tab: Tab) ?Action {
    for (bindings) |binding| {
        if (!binding.appliesTo(tab)) continue;
        for (binding.keys) |candidate| {
            if (matches(candidate, key)) return binding.action;
        }
    }
    return null;
}

fn matches(a: Key, b: Key) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .char => |c| c == b.char,
        else => true,
    };
}

/// Longest name `keyName` can produce, so callers can size a buffer.
pub const max_key_name = 8;

/// How a key is written for a human. Control bytes come back as C-x, since
/// that is how they were typed and how the rest of the world writes them.
pub fn keyName(key: Key, buf: []u8) []const u8 {
    return switch (key) {
        .up => "↑",
        .down => "↓",
        .left => "←",
        .right => "→",
        .enter => "Enter",
        .escape => "Esc",
        .backspace => "Bksp",
        .tab => "Tab",
        .home => "Home",
        .end => "End",
        .page_up => "PgUp",
        .page_down => "PgDn",
        .ctrl_c => "C-c",
        .char => |c| blk: {
            if (c < 0x20) {
                // 0x01 is C-a, so the letter is the offset from there.
                const letter: u8 = @intCast('a' + c - 1);
                break :blk std.fmt.bufPrint(buf, "C-{c}", .{letter}) catch "?";
            }
            const len = std.unicode.utf8Encode(c, buf) catch break :blk "?";
            break :blk buf[0..len];
        },
    };
}

/// Every key for a binding, written out as "↓ / j".
pub fn keyNames(binding: Binding, buf: []u8) []const u8 {
    var written: usize = 0;
    for (binding.keys, 0..) |key, i| {
        if (i > 0) {
            const separator = " / ";
            if (written + separator.len > buf.len) break;
            @memcpy(buf[written..][0..separator.len], separator);
            written += separator.len;
        }

        var scratch: [max_key_name]u8 = undefined;
        const name = keyName(key, &scratch);
        if (written + name.len > buf.len) break;
        @memcpy(buf[written..][0..name.len], name);
        written += name.len;
    }
    return buf[0..written];
}

/// The one-line hint, built from whichever bindings claim a place in it and
/// apply to the current tab.
pub fn footer(tab: Tab, buf: []u8) []const u8 {
    var written: usize = 0;

    for (bindings) |binding| {
        if (!binding.in_footer or !binding.appliesTo(tab)) continue;

        var scratch: [max_key_name]u8 = undefined;
        const name = keyName(binding.keys[0], &scratch);

        const separator: []const u8 = if (written == 0) "" else "   ";
        const needed = separator.len + name.len + 1 + binding.label.len;
        if (written + needed > buf.len) break;

        @memcpy(buf[written..][0..separator.len], separator);
        written += separator.len;
        @memcpy(buf[written..][0..name.len], name);
        written += name.len;
        buf[written] = ' ';
        written += 1;
        @memcpy(buf[written..][0..binding.label.len], binding.label);
        written += binding.label.len;
    }

    return buf[0..written];
}

const testing = std.testing;

test "every binding is reachable by every key it claims" {
    for (bindings) |binding| {
        const tab: Tab = if (binding.tabs.len == 0) .tree else binding.tabs[0];
        for (binding.keys) |key| {
            try testing.expectEqual(binding.action, lookup(key, tab).?);
        }
    }
}

test "a key bound only to one tab does nothing in another" {
    try testing.expectEqual(Action.open, lookup(.right, .tree).?);
    try testing.expect(lookup(.right, .detail) == null);

    try testing.expectEqual(Action.toggle, lookup(.enter, .tree).?);
    try testing.expect(lookup(.enter, .detail) == null);
}

test "arrows and letters reach the same action" {
    try testing.expectEqual(lookup(.down, .tree).?, lookup(.{ .char = 'j' }, .tree).?);
    try testing.expectEqual(lookup(.up, .tree).?, lookup(.{ .char = 'k' }, .tree).?);
    try testing.expectEqual(lookup(.left, .tree).?, lookup(.{ .char = 'h' }, .tree).?);
    try testing.expectEqual(lookup(.right, .tree).?, lookup(.{ .char = 'l' }, .tree).?);
}

test "an unbound key is not an action" {
    try testing.expect(lookup(.{ .char = 'z' }, .tree) == null);
    try testing.expect(lookup(.escape, .tree) == null);
}

test "control bytes are named the way they were typed" {
    var buf: [max_key_name]u8 = undefined;
    try testing.expectEqualStrings("C-d", keyName(.{ .char = 0x04 }, &buf));
    try testing.expectEqualStrings("C-u", keyName(.{ .char = 0x15 }, &buf));
    try testing.expectEqualStrings("C-c", keyName(.ctrl_c, &buf));
}

test "ordinary and named keys" {
    var buf: [max_key_name]u8 = undefined;
    try testing.expectEqualStrings("j", keyName(.{ .char = 'j' }, &buf));
    try testing.expectEqualStrings("↓", keyName(.down, &buf));
    try testing.expectEqualStrings("Enter", keyName(.enter, &buf));
    try testing.expectEqualStrings("PgDn", keyName(.page_down, &buf));
}

test "every key name fits the advertised buffer" {
    var buf: [max_key_name]u8 = undefined;
    for (bindings) |binding| {
        for (binding.keys) |key| {
            const name = keyName(key, &buf);
            try testing.expect(name.len <= max_key_name);
            try testing.expect(name.len > 0);
        }
    }
}

test "alternatives are listed together" {
    var buf: [64]u8 = undefined;
    const binding: Binding = .{
        .keys = &.{ .down, .{ .char = 'j' } },
        .action = .move_down,
        .label = "Move",
    };
    try testing.expectEqualStrings("↓ / j", keyNames(binding, &buf));
}

test "the footer is built from the table, not written out beside it" {
    var buf: [256]u8 = undefined;

    const tree = footer(.tree, &buf);
    try testing.expect(std.mem.indexOf(u8, tree, "↓ Move") != null);
    try testing.expect(std.mem.indexOf(u8, tree, "→ Open") != null);
    try testing.expect(std.mem.indexOf(u8, tree, "3 Detail") != null);
    try testing.expect(std.mem.indexOf(u8, tree, "q Quit") != null);
    // Not in the tree tab: there is nowhere to go back to.
    try testing.expect(std.mem.indexOf(u8, tree, "1 Tree") == null);

    var buf2: [256]u8 = undefined;
    const detail = footer(.detail, &buf2);
    try testing.expect(std.mem.indexOf(u8, detail, "↓ Scroll") != null);
    try testing.expect(std.mem.indexOf(u8, detail, "1 Tree") != null);
    // Expansion means nothing here.
    try testing.expect(std.mem.indexOf(u8, detail, "Open") == null);
}

test "a short buffer truncates the footer rather than overrunning it" {
    var buf: [12]u8 = undefined;
    const text = footer(.tree, &buf);
    try testing.expect(text.len <= buf.len);
}

test "no two bindings in the same tab claim the same key" {
    for (std.enums.values(Tab)) |tab| {
        for (bindings, 0..) |a, i| {
            if (!a.appliesTo(tab)) continue;
            for (bindings[i + 1 ..]) |b| {
                if (!b.appliesTo(tab)) continue;
                for (a.keys) |ka| {
                    for (b.keys) |kb| {
                        if (matches(ka, kb)) {
                            std.debug.print(
                                "\n{s} and {s} both claim a key in the {s} tab\n",
                                .{ a.label, b.label, tab.label() },
                            );
                            return error.DuplicateBinding;
                        }
                    }
                }
            }
        }
    }
}
