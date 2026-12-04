//! The cell grid and diff painter.
//!
//! Two buffers of cells. Views draw into the back buffer every frame without
//! worrying about what was there before; `flush` compares it against what the
//! terminal is already showing and emits only the difference, wrapped in
//! Synchronized Output so a frame is never seen half-drawn.
//!
//! Output goes through a `Sink` rather than straight to a descriptor, so this
//! module stays above the OS: it knows the screen, not the terminal device.
//! That also means a test can capture the exact bytes a frame produces.
//!
//! Every cell is one column wide. Wide characters (CJK) and combining marks
//! need a width table and a notion of continuation cells; that is deliberately
//! out of scope here, so stick to narrow glyphs until it lands.

const std = @import("std");
const ansi = @import("ansi.zig");

pub const Color = ansi.Color;
pub const Attributes = ansi.Attributes;

pub const Cell = struct {
    codepoint: u21 = ' ',
    fg: Color = .default,
    bg: Color = .default,
    attrs: Attributes = .{},

    pub const blank: Cell = .{};

    pub fn eql(a: Cell, b: Cell) bool {
        return a.codepoint == b.codepoint and
            Color.eql(a.fg, b.fg) and
            Color.eql(a.bg, b.bg) and
            Attributes.eql(a.attrs, b.attrs);
    }
};

/// Where a frame's bytes go. The caller supplies the implementation, which is
/// how the renderer avoids depending on tty.zig.
pub const Sink = struct {
    context: *anyopaque,
    writeAllFn: *const fn (context: *anyopaque, bytes: []const u8) anyerror!void,

    pub fn writeAll(self: Sink, bytes: []const u8) anyerror!void {
        return self.writeAllFn(self.context, bytes);
    }
};

pub const Style = struct {
    fg: Color = .default,
    bg: Color = .default,
    attrs: Attributes = .{},
};

pub const Renderer = struct {
    /// Frames are batched into this before being handed to the sink, so a
    /// repaint is one write rather than one per cell. Drained and reused when
    /// it fills, so the size does not depend on the terminal's.
    const out_capacity = 64 * 1024;

    gpa: std.mem.Allocator,

    cols: u16,
    rows: u16,

    /// What the terminal is currently showing.
    front: []Cell,
    /// What the next frame should show.
    back: []Cell,

    out: []u8,
    out_len: usize = 0,

    /// Set when the terminal's contents are unknown — at startup, and after a
    /// resize moved every cell.
    full_repaint: bool = true,

    pub fn init(gpa: std.mem.Allocator, cols: u16, rows: u16) !Renderer {
        const count = @as(usize, cols) * @as(usize, rows);

        const front = try gpa.alloc(Cell, count);
        errdefer gpa.free(front);
        const back = try gpa.alloc(Cell, count);
        errdefer gpa.free(back);
        const out = try gpa.alloc(u8, out_capacity);

        @memset(front, .blank);
        @memset(back, .blank);

        return .{
            .gpa = gpa,
            .cols = cols,
            .rows = rows,
            .front = front,
            .back = back,
            .out = out,
        };
    }

    pub fn deinit(self: *Renderer) void {
        self.gpa.free(self.front);
        self.gpa.free(self.back);
        self.gpa.free(self.out);
        self.* = undefined;
    }

    /// Reallocates the grid. Everything moves when the width changes, so the
    /// previous contents tell us nothing about what is on screen: the next
    /// frame is a full repaint.
    pub fn resize(self: *Renderer, cols: u16, rows: u16) !void {
        if (cols == self.cols and rows == self.rows) return;

        const count = @as(usize, cols) * @as(usize, rows);

        const front = try self.gpa.alloc(Cell, count);
        errdefer self.gpa.free(front);
        const back = try self.gpa.alloc(Cell, count);

        self.gpa.free(self.front);
        self.gpa.free(self.back);

        @memset(front, .blank);
        @memset(back, .blank);

        self.front = front;
        self.back = back;
        self.cols = cols;
        self.rows = rows;
        self.full_repaint = true;
    }

    /// Blanks the back buffer. Views call this at the top of every frame; the
    /// diff means doing so costs nothing on screen.
    pub fn clear(self: *Renderer) void {
        @memset(self.back, .blank);
    }

    pub fn put(self: *Renderer, row: u16, col: u16, cell: Cell) void {
        if (row >= self.rows or col >= self.cols) return;
        self.back[@as(usize, row) * self.cols + col] = cell;
    }

    /// Writes text left to right, clipped at the right edge. Returns the
    /// number of columns written, so callers can lay out by composition
    /// instead of counting characters themselves.
    pub fn text(self: *Renderer, row: u16, col: u16, s: []const u8, st: Style) u16 {
        if (row >= self.rows or col >= self.cols) return 0;

        var written: u16 = 0;
        var view = std.unicode.Utf8View.init(s) catch return 0;
        var it = view.iterator();

        while (it.nextCodepoint()) |codepoint| {
            const target = col + written;
            if (target >= self.cols) break;

            self.put(row, target, .{
                .codepoint = codepoint,
                .fg = st.fg,
                .bg = st.bg,
                .attrs = st.attrs,
            });
            written += 1;
        }

        return written;
    }

    /// Paints a background across a span of a row, leaving the glyphs alone.
    /// Used for selection bars, where the text was already written.
    pub fn fill(self: *Renderer, row: u16, from: u16, to: u16, st: Style) void {
        if (row >= self.rows) return;

        var col = from;
        while (col < to and col < self.cols) : (col += 1) {
            const cell = &self.back[@as(usize, row) * self.cols + col];
            cell.fg = st.fg;
            cell.bg = st.bg;
            cell.attrs = st.attrs;
        }
    }

    /// Emits the difference between the two buffers and swaps them.
    pub fn flush(self: *Renderer, sink: Sink) !void {
        self.out_len = 0;

        try self.emit(sink, ansi.begin_sync);

        if (self.full_repaint) {
            // Clearing gets the terminal into a state we can describe: every
            // cell blank, default colors. Then the ordinary diff below emits
            // just the non-blank cells, so this costs no extra code path.
            try self.emit(sink, ansi.reset);
            try self.emit(sink, ansi.clear_screen);
            @memset(self.front, .blank);
            self.full_repaint = false;
        }

        var scratch: [ansi.max_sequence_len]u8 = undefined;

        // Tracks what the terminal's cursor and pen are, so runs of changed
        // cells cost one move and one style change rather than one per cell.
        var cursor_known = false;
        var cursor_row: u16 = 0;
        var cursor_col: u16 = 0;
        var pen: ?Style = null;

        var row: u16 = 0;
        while (row < self.rows) : (row += 1) {
            var col: u16 = 0;
            while (col < self.cols) : (col += 1) {
                const i = @as(usize, row) * self.cols + col;
                const cell = self.back[i];
                if (Cell.eql(cell, self.front[i])) continue;

                if (!cursor_known or cursor_row != row or cursor_col != col) {
                    try self.emit(sink, try ansi.moveTo(&scratch, row + 1, col + 1));
                    cursor_known = true;
                    cursor_row = row;
                    cursor_col = col;
                }

                const want: Style = .{ .fg = cell.fg, .bg = cell.bg, .attrs = cell.attrs };
                if (pen == null or !styleEql(pen.?, want)) {
                    try self.emit(sink, try ansi.style(&scratch, want.fg, want.bg, want.attrs));
                    pen = want;
                }

                var utf8: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cell.codepoint, &utf8) catch blk: {
                    utf8[0] = ' ';
                    break :blk 1;
                };
                try self.emit(sink, utf8[0..len]);

                self.front[i] = cell;
                cursor_col = col + 1;
            }
        }

        try self.emit(sink, ansi.end_sync);
        try self.drain(sink);

        // front now describes the screen. back is stale and will be cleared
        // before the next frame is drawn, so the buffers can simply trade
        // places instead of being copied.
        std.mem.swap([]Cell, &self.front, &self.back);
    }

    fn emit(self: *Renderer, sink: Sink, bytes: []const u8) !void {
        if (bytes.len > self.out.len) {
            try self.drain(sink);
            return sink.writeAll(bytes);
        }
        if (self.out_len + bytes.len > self.out.len) try self.drain(sink);

        @memcpy(self.out[self.out_len..][0..bytes.len], bytes);
        self.out_len += bytes.len;
    }

    fn drain(self: *Renderer, sink: Sink) !void {
        if (self.out_len == 0) return;
        try sink.writeAll(self.out[0..self.out_len]);
        self.out_len = 0;
    }
};

fn styleEql(a: Style, b: Style) bool {
    return Color.eql(a.fg, b.fg) and Color.eql(a.bg, b.bg) and Attributes.eql(a.attrs, b.attrs);
}

const testing = std.testing;

/// A sink that keeps the bytes, so a test can assert on exactly what a frame
/// put on the wire.
const Capture = struct {
    buf: [8192]u8 = undefined,
    len: usize = 0,
    overflow: bool = false,

    fn writeAll(context: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *Capture = @ptrCast(@alignCast(context));
        if (self.len + bytes.len > self.buf.len) {
            self.overflow = true;
            return;
        }
        @memcpy(self.buf[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    fn sink(self: *Capture) Sink {
        return .{ .context = self, .writeAllFn = writeAll };
    }

    fn captured(self: *const Capture) []const u8 {
        return self.buf[0..self.len];
    }

    fn take(self: *Capture) []const u8 {
        const out = self.captured();
        return out;
    }

    fn rewind(self: *Capture) void {
        self.len = 0;
        self.overflow = false;
    }
};

test "the first frame clears and then writes only what is not blank" {
    var r = try Renderer.init(testing.allocator, 4, 2);
    defer r.deinit();

    var cap: Capture = .{};
    r.clear();
    _ = r.text(0, 0, "hi", .{});
    try r.flush(cap.sink());

    try testing.expectEqualStrings(
        ansi.begin_sync ++ ansi.reset ++ ansi.clear_screen ++
            "\x1b[1;1H" ++ "\x1b[0m" ++ "hi" ++
            ansi.end_sync,
        cap.take(),
    );
}

test "an unchanged frame emits no cells" {
    var r = try Renderer.init(testing.allocator, 4, 2);
    defer r.deinit();

    var cap: Capture = .{};
    r.clear();
    _ = r.text(0, 0, "hi", .{});
    try r.flush(cap.sink());

    cap.rewind();
    r.clear();
    _ = r.text(0, 0, "hi", .{});
    try r.flush(cap.sink());

    try testing.expectEqualStrings(ansi.begin_sync ++ ansi.end_sync, cap.take());
}

test "only the cells that changed are emitted" {
    var r = try Renderer.init(testing.allocator, 4, 2);
    defer r.deinit();

    var cap: Capture = .{};
    r.clear();
    _ = r.text(0, 0, "abcd", .{});
    try r.flush(cap.sink());

    cap.rewind();
    r.clear();
    _ = r.text(0, 0, "abXd", .{});
    try r.flush(cap.sink());

    // One move to the third column, one style, one glyph.
    try testing.expectEqualStrings(
        ansi.begin_sync ++ "\x1b[1;3H" ++ "\x1b[0m" ++ "X" ++ ansi.end_sync,
        cap.take(),
    );
}

test "a run of changed cells costs one move and one style" {
    var r = try Renderer.init(testing.allocator, 8, 1);
    defer r.deinit();

    var cap: Capture = .{};
    r.clear();
    _ = r.text(0, 2, "xyz", .{ .fg = .{ .indexed = 4 } });
    try r.flush(cap.sink());
    cap.rewind();

    // Same text, moved one column over: the diff touches columns 2..5.
    r.clear();
    _ = r.text(0, 3, "xyz", .{ .fg = .{ .indexed = 4 } });
    try r.flush(cap.sink());

    try testing.expectEqualStrings(
        ansi.begin_sync ++ "\x1b[1;3H" ++ "\x1b[0m" ++ " " ++
            "\x1b[0;38;5;4m" ++ "xyz" ++ ansi.end_sync,
        cap.take(),
    );
}

test "rows are addressed separately" {
    var r = try Renderer.init(testing.allocator, 3, 3);
    defer r.deinit();

    var cap: Capture = .{};
    r.clear();
    _ = r.text(0, 0, "a", .{});
    _ = r.text(2, 2, "b", .{});
    try r.flush(cap.sink());

    try testing.expectEqualStrings(
        ansi.begin_sync ++ ansi.reset ++ ansi.clear_screen ++
            "\x1b[1;1H" ++ "\x1b[0m" ++ "a" ++
            "\x1b[3;3H" ++ "b" ++
            ansi.end_sync,
        cap.take(),
    );
}

test "resize repaints everything" {
    var r = try Renderer.init(testing.allocator, 4, 2);
    defer r.deinit();

    var cap: Capture = .{};
    r.clear();
    _ = r.text(0, 0, "hi", .{});
    try r.flush(cap.sink());

    try r.resize(6, 3);
    try testing.expect(r.full_repaint);
    try testing.expectEqual(@as(u16, 6), r.cols);
    try testing.expectEqual(@as(u16, 3), r.rows);

    cap.rewind();
    r.clear();
    _ = r.text(0, 0, "hi", .{});
    try r.flush(cap.sink());

    try testing.expectEqualStrings(
        ansi.begin_sync ++ ansi.reset ++ ansi.clear_screen ++
            "\x1b[1;1H" ++ "\x1b[0m" ++ "hi" ++
            ansi.end_sync,
        cap.take(),
    );
}

test "resizing to the same dimensions is not a repaint" {
    var r = try Renderer.init(testing.allocator, 4, 2);
    defer r.deinit();

    var cap: Capture = .{};
    r.clear();
    try r.flush(cap.sink());
    try testing.expect(!r.full_repaint);

    try r.resize(4, 2);
    try testing.expect(!r.full_repaint);
}

test "writes are clipped to the grid" {
    var r = try Renderer.init(testing.allocator, 3, 2);
    defer r.deinit();

    r.clear();
    try testing.expectEqual(@as(u16, 2), r.text(0, 1, "abcd", .{}));
    try testing.expectEqual(@as(u16, 0), r.text(9, 0, "off the bottom", .{}));
    try testing.expectEqual(@as(u16, 0), r.text(0, 9, "off the right", .{}));

    r.put(50, 50, .{ .codepoint = 'z' });

    var cap: Capture = .{};
    try r.flush(cap.sink());

    try testing.expectEqualStrings(
        ansi.begin_sync ++ ansi.reset ++ ansi.clear_screen ++
            "\x1b[1;2H" ++ "\x1b[0m" ++ "ab" ++ ansi.end_sync,
        cap.take(),
    );
}

test "a zero-sized grid draws nothing instead of crashing" {
    // A pty with no size reports 0x0, which really happens.
    var r = try Renderer.init(testing.allocator, 0, 0);
    defer r.deinit();

    r.clear();
    _ = r.text(0, 0, "invisible", .{});
    r.fill(0, 0, 10, .{});

    var cap: Capture = .{};
    try r.flush(cap.sink());

    try testing.expectEqualStrings(
        ansi.begin_sync ++ ansi.reset ++ ansi.clear_screen ++ ansi.end_sync,
        cap.take(),
    );
}

test "fill restyles without disturbing the glyphs" {
    var r = try Renderer.init(testing.allocator, 4, 1);
    defer r.deinit();

    r.clear();
    _ = r.text(0, 0, "abcd", .{});
    r.fill(0, 0, 2, .{ .attrs = .{ .reverse = true } });

    try testing.expectEqual(@as(u21, 'a'), r.back[0].codepoint);
    try testing.expect(r.back[0].attrs.reverse);
    try testing.expect(!r.back[2].attrs.reverse);
}

test "flushing more bytes than the output buffer holds still produces them all" {
    // A grid big enough that one frame exceeds out_capacity, which exercises
    // the mid-frame drain.
    var r = try Renderer.init(testing.allocator, 200, 50);
    defer r.deinit();

    var total: usize = 0;
    const Counter = struct {
        fn writeAll(context: *anyopaque, bytes: []const u8) anyerror!void {
            const n: *usize = @ptrCast(@alignCast(context));
            n.* += bytes.len;
        }
    };
    const sink: Sink = .{ .context = &total, .writeAllFn = Counter.writeAll };

    r.clear();
    var row: u16 = 0;
    while (row < 50) : (row += 1) {
        // A distinct style per cell defeats the run optimization, so the frame
        // is as large as it can get.
        var col: u16 = 0;
        while (col < 200) : (col += 1) {
            r.put(row, col, .{
                .codepoint = 'x',
                .fg = .{ .rgb = .{ .r = @truncate(col), .g = @truncate(row), .b = 0 } },
            });
        }
    }
    try r.flush(sink);

    try testing.expect(total > Renderer.out_capacity);
}
