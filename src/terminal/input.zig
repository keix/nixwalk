//! Turns the byte stream from tty.zig into key events.
//!
//! One read() is not one key. A single read can deliver half an escape
//! sequence, three whole keys, or the first two bytes of a UTF-8 codepoint, so
//! the parser state has to survive across reads. `feed` pushes bytes in and
//! `next` drains whatever became decodable.
//!
//! A lone Escape and the start of an escape sequence are the same byte, so the
//! parser cannot tell them apart on its own. It reports `pending` instead, and
//! the event loop resolves the ambiguity by calling `timeout` when no further
//! bytes arrive — the loop owns the clock, this module does not.
//!
//! Kitty's keyboard protocol is deliberately not handled yet; this is the
//! baseline VT decoding that every terminal agrees on.

const std = @import("std");

pub const Key = union(enum) {
    /// Printable characters, and also control bytes that have no named
    /// variant: C-d arrives as `.char = 0x04`. Keeping them as codepoints
    /// means the keybinding table can grow without this union growing.
    char: u21,

    up,
    down,
    left,
    right,
    enter,
    escape,
    backspace,
    tab,
    ctrl_c,
    home,
    end,
    page_up,
    page_down,
};

pub const Parser = struct {
    /// Longest sequence worth keeping. Real sequences are well under this;
    /// anything longer is a malformed stream and gets discarded.
    const max_seq = 32;
    const queue_cap = 64;

    const State = enum {
        ground,
        /// ESC seen, waiting to find out whether a sequence follows.
        esc,
        /// Inside CSI (ESC [), collecting parameters.
        csi,
        /// Inside SS3 (ESC O), used by terminals in application cursor mode.
        ss3,
        /// Mid UTF-8 codepoint.
        utf8,
    };

    state: State = .ground,

    seq: [max_seq]u8 = undefined,
    seq_len: usize = 0,

    /// Expected total length of the UTF-8 codepoint being assembled.
    utf8_need: usize = 0,

    queue: [queue_cap]Key = undefined,
    queue_head: usize = 0,
    queue_len: usize = 0,

    /// Consumes bytes and returns how many were taken. Stops early when the
    /// output queue fills, so the caller should drain with `next` and feed the
    /// remainder. Nothing is ever dropped silently.
    pub fn feed(self: *Parser, bytes: []const u8) usize {
        var i: usize = 0;
        while (i < bytes.len) {
            if (self.queue_len == queue_cap) break;
            if (self.step(bytes[i])) i += 1;
        }
        return i;
    }

    pub fn next(self: *Parser) ?Key {
        if (self.queue_len == 0) return null;
        const key = self.queue[self.queue_head];
        self.queue_head = (self.queue_head + 1) % queue_cap;
        self.queue_len -= 1;
        return key;
    }

    /// True when the parser is holding bytes it cannot yet interpret. The
    /// event loop should poll with a short timeout while this is set.
    pub fn pending(self: *const Parser) bool {
        return self.state != .ground;
    }

    /// Called by the event loop when no more bytes arrived in time. A bare ESC
    /// resolves to the Escape key; a truncated sequence is discarded rather
    /// than guessed at.
    pub fn timeout(self: *Parser) void {
        if (self.state == .esc) self.push(.escape);
        self.state = .ground;
        self.seq_len = 0;
        self.utf8_need = 0;
    }

    /// Returns true when the byte was consumed. A false return means the byte
    /// terminated the previous state and must be offered again in the new one.
    fn step(self: *Parser, byte: u8) bool {
        switch (self.state) {
            .ground => return self.stepGround(byte),
            .esc => return self.stepEsc(byte),
            .csi => return self.stepCsi(byte),
            .ss3 => return self.stepSs3(byte),
            .utf8 => return self.stepUtf8(byte),
        }
    }

    fn stepGround(self: *Parser, byte: u8) bool {
        switch (byte) {
            0x1b => {
                self.state = .esc;
                self.seq_len = 0;
            },
            0x03 => self.push(.ctrl_c),
            0x09 => self.push(.tab),
            // Both carriage return and line feed mean Enter: ICRNL is off, so
            // the key sends 0x0d untranslated, but a pasted newline is 0x0a.
            0x0d, 0x0a => self.push(.enter),
            // DEL is what the Backspace key sends on essentially every
            // terminal; 0x08 is the historical BS.
            0x7f, 0x08 => self.push(.backspace),
            else => {
                if (byte < 0x80) {
                    self.push(.{ .char = byte });
                } else {
                    const need = std.unicode.utf8ByteSequenceLength(byte) catch {
                        // Not a valid leading byte. Drop it rather than
                        // emitting a character the user did not type.
                        return true;
                    };
                    self.seq[0] = byte;
                    self.seq_len = 1;
                    self.utf8_need = need;
                    self.state = .utf8;
                }
            },
        }
        return true;
    }

    fn stepEsc(self: *Parser, byte: u8) bool {
        switch (byte) {
            '[' => {
                self.state = .csi;
                self.seq_len = 0;
            },
            'O' => {
                self.state = .ss3;
                self.seq_len = 0;
            },
            // ESC ESC: the first one was the Escape key, the second starts
            // over. Stay in this state for it.
            0x1b => self.push(.escape),
            // Alt+key, which has no variant yet. Report the Escape and let
            // the byte be decoded on its own rather than swallowing it.
            else => {
                self.push(.escape);
                self.state = .ground;
                return false;
            },
        }
        return true;
    }

    fn stepCsi(self: *Parser, byte: u8) bool {
        // Parameter and intermediate bytes accumulate; the first byte in
        // 0x40..0x7e ends the sequence.
        if (byte >= 0x20 and byte <= 0x3f) {
            if (self.seq_len == max_seq) {
                self.state = .ground;
                self.seq_len = 0;
                return true;
            }
            self.seq[self.seq_len] = byte;
            self.seq_len += 1;
            return true;
        }

        if (byte >= 0x40 and byte <= 0x7e) {
            self.decodeCsi(byte);
            self.state = .ground;
            self.seq_len = 0;
            return true;
        }

        // Not valid inside a CSI at all. Abandon the sequence and reconsider
        // the byte from the ground state.
        self.state = .ground;
        self.seq_len = 0;
        return false;
    }

    fn decodeCsi(self: *Parser, final: u8) void {
        switch (final) {
            'A' => self.push(.up),
            'B' => self.push(.down),
            'C' => self.push(.right),
            'D' => self.push(.left),
            'H' => self.push(.home),
            'F' => self.push(.end),
            '~' => switch (self.firstParam()) {
                1, 7 => self.push(.home),
                4, 8 => self.push(.end),
                5 => self.push(.page_up),
                6 => self.push(.page_down),
                // Delete, Insert and the function keys land here. Ignored
                // until something needs them.
                else => {},
            },
            else => {},
        }
    }

    /// The leading numeric parameter, or 0 when there is none. Modifier
    /// parameters (the ";5" in "1;5A") are ignored for now, so C-Up reads as
    /// Up rather than as nothing.
    fn firstParam(self: *const Parser) u32 {
        var value: u32 = 0;
        var seen = false;
        for (self.seq[0..self.seq_len]) |byte| {
            if (byte < '0' or byte > '9') break;
            value = value * 10 + (byte - '0');
            seen = true;
        }
        return if (seen) value else 0;
    }

    fn stepSs3(self: *Parser, byte: u8) bool {
        switch (byte) {
            'A' => self.push(.up),
            'B' => self.push(.down),
            'C' => self.push(.right),
            'D' => self.push(.left),
            'H' => self.push(.home),
            'F' => self.push(.end),
            else => {},
        }
        self.state = .ground;
        self.seq_len = 0;
        return true;
    }

    fn stepUtf8(self: *Parser, byte: u8) bool {
        // Continuation bytes are 0b10xxxxxx. Anything else means the codepoint
        // was truncated, so drop it and let the byte start fresh.
        if (byte & 0xc0 != 0x80) {
            self.state = .ground;
            self.seq_len = 0;
            self.utf8_need = 0;
            return false;
        }

        self.seq[self.seq_len] = byte;
        self.seq_len += 1;

        if (self.seq_len < self.utf8_need) return true;

        if (std.unicode.utf8Decode(self.seq[0..self.seq_len])) |codepoint| {
            self.push(.{ .char = codepoint });
        } else |_| {}

        self.state = .ground;
        self.seq_len = 0;
        self.utf8_need = 0;
        return true;
    }

    fn push(self: *Parser, key: Key) void {
        if (self.queue_len == queue_cap) return;
        self.queue[(self.queue_head + self.queue_len) % queue_cap] = key;
        self.queue_len += 1;
    }
};

const testing = std.testing;

/// Feeds everything, draining as it goes, and collects the keys.
fn decode(bytes: []const u8, out: []Key) []Key {
    var parser: Parser = .{};
    var count: usize = 0;
    var rest = bytes;

    while (rest.len > 0) {
        const used = parser.feed(rest);
        rest = rest[used..];
        while (parser.next()) |key| {
            out[count] = key;
            count += 1;
        }
        if (used == 0) break;
    }

    return out[0..count];
}

/// Feeds one byte per call, so any state that fails to survive across reads
/// shows up as a missing or wrong key.
fn decodeByteByByte(bytes: []const u8, out: []Key) []Key {
    var parser: Parser = .{};
    var count: usize = 0;

    for (bytes) |byte| {
        _ = parser.feed(&[_]u8{byte});
        while (parser.next()) |key| {
            out[count] = key;
            count += 1;
        }
    }

    return out[0..count];
}

test "printable characters" {
    var buf: [8]Key = undefined;
    const keys = decode("qa", &buf);

    try testing.expectEqualSlices(Key, &.{ .{ .char = 'q' }, .{ .char = 'a' } }, keys);
}

test "named control bytes" {
    var buf: [8]Key = undefined;
    const keys = decode("\x03\x09\x0d\x7f", &buf);

    try testing.expectEqualSlices(Key, &.{ .ctrl_c, .tab, .enter, .backspace }, keys);
}

test "unnamed control bytes keep their codepoint" {
    var buf: [8]Key = undefined;
    const keys = decode("\x04\x15", &buf);

    // C-d and C-u, which the keybinding table wants for half-page scrolling.
    try testing.expectEqualSlices(Key, &.{ .{ .char = 0x04 }, .{ .char = 0x15 } }, keys);
}

test "arrow keys" {
    var buf: [8]Key = undefined;
    const keys = decode("\x1b[A\x1b[B\x1b[C\x1b[D", &buf);

    try testing.expectEqualSlices(Key, &.{ .up, .down, .right, .left }, keys);
}

test "arrow keys in application cursor mode" {
    var buf: [8]Key = undefined;
    const keys = decode("\x1bOA\x1bOD", &buf);

    try testing.expectEqualSlices(Key, &.{ .up, .left }, keys);
}

test "navigation keys" {
    var buf: [8]Key = undefined;
    const keys = decode("\x1b[H\x1b[F\x1b[5~\x1b[6~\x1b[1~\x1b[4~", &buf);

    try testing.expectEqualSlices(
        Key,
        &.{ .home, .end, .page_up, .page_down, .home, .end },
        keys,
    );
}

test "modifiers on arrows fall back to the unmodified key" {
    var buf: [8]Key = undefined;
    const keys = decode("\x1b[1;5A", &buf);

    try testing.expectEqualSlices(Key, &.{.up}, keys);
}

test "sequences survive being split across reads" {
    var buf: [8]Key = undefined;
    const keys = decodeByteByByte("\x1b[A\x1b[6~x", &buf);

    try testing.expectEqualSlices(Key, &.{ .up, .page_down, .{ .char = 'x' } }, keys);
}

test "a lone escape stays pending until the loop times out" {
    var parser: Parser = .{};
    _ = parser.feed("\x1b");

    try testing.expect(parser.pending());
    try testing.expect(parser.next() == null);

    parser.timeout();

    try testing.expectEqual(Key.escape, parser.next().?);
    try testing.expect(!parser.pending());
    try testing.expect(!parser.pending());
}

test "a truncated sequence is discarded rather than guessed" {
    var parser: Parser = .{};
    _ = parser.feed("\x1b[1");

    try testing.expect(parser.pending());
    parser.timeout();

    try testing.expect(parser.next() == null);
}

test "escape followed by a key reports both" {
    var buf: [8]Key = undefined;
    const keys = decode("\x1bq", &buf);

    try testing.expectEqualSlices(Key, &.{ .escape, .{ .char = 'q' } }, keys);
}

test "escape escape" {
    var parser: Parser = .{};
    _ = parser.feed("\x1b\x1b");

    try testing.expectEqual(Key.escape, parser.next().?);
    try testing.expect(parser.pending());

    parser.timeout();
    try testing.expectEqual(Key.escape, parser.next().?);
}

test "multibyte utf8" {
    var buf: [8]Key = undefined;
    const keys = decode("あ→", &buf);

    try testing.expectEqualSlices(Key, &.{ .{ .char = 'あ' }, .{ .char = '→' } }, keys);
}

test "multibyte utf8 split across reads" {
    var buf: [8]Key = undefined;
    const keys = decodeByteByByte("あq", &buf);

    try testing.expectEqualSlices(Key, &.{ .{ .char = 'あ' }, .{ .char = 'q' } }, keys);
}

test "invalid utf8 is dropped without eating the next key" {
    var buf: [8]Key = undefined;
    const keys = decode("\xffq", &buf);

    try testing.expectEqualSlices(Key, &.{.{ .char = 'q' }}, keys);
}

test "a truncated codepoint does not swallow the byte after it" {
    var buf: [8]Key = undefined;
    // Leading byte of a 3-byte codepoint, then a plain key instead of the
    // continuation bytes.
    const keys = decode("\xe3q", &buf);

    try testing.expectEqualSlices(Key, &.{.{ .char = 'q' }}, keys);
}

test "feed reports how much it consumed when the queue fills" {
    var parser: Parser = .{};
    var long: [Parser.queue_cap + 10]u8 = undefined;
    @memset(&long, 'x');

    const used = parser.feed(&long);

    try testing.expectEqual(Parser.queue_cap, used);
    try testing.expectEqual(Parser.queue_cap, parser.queue_len);

    // Draining makes room for the rest.
    while (parser.next()) |_| {}
    try testing.expectEqual(@as(usize, 10), parser.feed(long[used..]));
}
