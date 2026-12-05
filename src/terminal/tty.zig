//! The boundary between the OS and the terminal.
//!
//! This module knows Unix. It does not know VT escape sequences, what any key
//! means, how the screen is laid out, or that NixOS exists. Those live in
//! ansi.zig, input.zig, renderer.zig and app.zig respectively.
//!
//! The parts of the contract that are easy to get wrong, because they are
//! load-bearing:
//!
//!   - `read` returns 0 when no data is available. That is NOT end-of-file.
//!     Detect hangup from POLLHUP in the event loop instead.
//!   - `poll` is deliberately absent. The event loop waits on three
//!     descriptors (this tty, the worker self-pipe, SIGWINCH), so it owns the
//!     poll set; `fd` is public for exactly that reason.
//!   - `teardown` holds bytes written on restore. This module never interprets
//!     them, which is how the alternate screen gets exited without tty.zig
//!     learning what an alternate screen is.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

/// Registered by `enableRaw` so a signal or panic handler can put the terminal
/// back. A pointer rather than a copy, so that `teardown` can still be set
/// after raw mode is entered.
var registered: std.atomic.Value(?*Tty) = .init(null);

pub const Tty = struct {
    fd: posix.fd_t,

    /// The attributes as they were found. Null until `enableRaw` saves them.
    original: ?posix.termios = null,

    /// Bytes to write just before restoring attributes. Opaque here; set by
    /// ansi.zig / kitty.zig to undo whatever they turned on. Must outlive the
    /// Tty — a string literal or other static memory.
    teardown: []const u8 = &.{},

    /// Guards against restoring twice, since `restore` is reachable from both
    /// `defer close()` and a signal handler.
    restored: std.atomic.Value(bool) = .init(false),

    pub const Size = struct {
        rows: u16,
        cols: u16,

        /// Pixel dimensions of the whole window, window padding included, as
        /// reported by TIOCGWINSZ. Frequently 0: terminals are not required to
        /// fill these in.
        ///
        /// Do NOT derive the cell size by dividing these by cols/rows. The
        /// padding makes the result wrong, which matters for Kitty Graphics
        /// placements. Ask the terminal directly (CSI 16 t) — that is a
        /// conversation with the terminal, so it belongs to ansi.zig.
        pixel_width: u16,
        pixel_height: u16,
    };

    pub const OpenError = error{
        /// `/dev/tty` exists but the process has no controlling terminal.
        NoControllingTerminal,
        /// The controlling terminal opened but is not a terminal.
        NotATerminal,
    } || posix.OpenError;

    /// Opens the controlling terminal read-write.
    ///
    /// `/dev/tty` rather than stdin/stdout on purpose: it keeps working when
    /// the standard streams are redirected, which leaves stdout free for
    /// machine-readable output (`nixwalk > selected.txt`).
    ///
    /// O_CLOEXEC matters here — nixwalk spawns `nix` subprocesses, and without
    /// it this descriptor leaks into every child.
    pub fn open() OpenError!Tty {
        const fd = posix.openatZ(posix.AT.FDCWD, "/dev/tty", .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
        }, 0) catch |err| switch (err) {
            // ENXIO from /dev/tty means "no controlling terminal" in practice.
            error.NoDevice => return error.NoControllingTerminal,
            else => |e| return e,
        };

        if (!isTty(fd)) {
            closeFd(fd);
            return error.NotATerminal;
        }

        return .{ .fd = fd };
    }

    /// Restores the terminal, then closes the descriptor. Idempotent.
    pub fn close(self: *Tty) void {
        self.restore();
        _ = registered.cmpxchgStrong(self, null, .release, .acquire);
        closeFd(self.fd);
    }

    pub const RawError = posix.TermiosGetError || posix.TermiosSetError || error{
        /// `tcsetattr` reported success without applying every attribute.
        /// POSIX permits this, so the result is read back and compared.
        IncompleteTermiosUpdate,
    };

    /// Enters raw mode and arms the crash-restore path.
    ///
    /// The restore path is armed here rather than in a later commit on
    /// purpose: Zig does not unwind on panic, and the default disposition of
    /// SIGINT/SIGTERM/SIGHUP/SIGQUIT terminates the process. Either leaves the
    /// terminal in raw mode. The window where raw mode is on but restore is
    /// not armed must not exist.
    ///
    /// `self` must not be copied or moved afterwards; the handler holds this
    /// pointer.
    pub fn enableRaw(self: *Tty) RawError!void {
        const original = try posix.tcgetattr(self.fd);
        self.original = original;

        registered.store(self, .release);
        self.restored.store(false, .release);
        armFatalHandlers();

        // TCSAFLUSH discards whatever typeahead accumulated before we took
        // over, so stale keystrokes do not arrive as our first input.
        try self.setAttr(.FLUSH, rawFrom(original));
    }

    /// Writes `teardown`, then puts the original attributes back. Idempotent,
    /// never fails loudly, and safe to call from a signal or panic handler.
    pub fn restore(self: *Tty) void {
        if (self.restored.swap(true, .acq_rel)) return;

        const original = self.original orelse return;

        // Teardown bytes first: they have to reach the terminal while we still
        // have the attributes they were written for.
        if (self.teardown.len > 0) self.writeAll(self.teardown) catch {};

        // Draining rather than flushing, so those bytes are not discarded.
        self.setAttr(.DRAIN, original) catch {};
    }

    pub const SizeError = error{Unexpected} || posix.UnexpectedError;

    /// Whatever TIOCGWINSZ reported. Zeros are passed through unchanged; see
    /// the note on `Size.pixel_width`.
    pub fn size(self: *const Tty) SizeError!Size {
        var ws: posix.winsize = undefined;

        const rc = if (builtin.link_libc)
            @as(usize, @bitCast(@as(isize, std.c.ioctl(self.fd, @intCast(posix.T.IOCGWINSZ), &ws))))
        else switch (builtin.os.tag) {
            .linux => std.os.linux.ioctl(self.fd, posix.T.IOCGWINSZ, @intFromPtr(&ws)),
            else => @compileError("tty: TIOCGWINSZ needs libc on this target"),
        };

        switch (posix.errno(rc)) {
            .SUCCESS => {},
            else => |err| return posix.unexpectedErrno(err),
        }

        return .{
            .rows = ws.row,
            .cols = ws.col,
            .pixel_width = ws.xpixel,
            .pixel_height = ws.ypixel,
        };
    }

    /// Returns the number of bytes read.
    ///
    /// Raw mode is configured with VMIN=0/VTIME=0, so this returns 0 whenever
    /// no input is waiting. **That is "no data", not EOF.** The descriptor is
    /// left blocking (O_NONBLOCK would also make writes non-blocking, since
    /// `/dev/tty` is one descriptor for both directions, and partial writes
    /// would become routine). All waiting happens in the event loop's `poll`,
    /// and hangup comes from POLLHUP there.
    pub fn read(self: *const Tty, buf: []u8) posix.ReadError!usize {
        return posix.read(self.fd, buf);
    }

    pub const WriteError = error{
        WouldBlock,
        BrokenPipe,
        InputOutput,
        NoSpaceLeft,
        SystemResources,
        PermissionDenied,
    } || posix.UnexpectedError;

    /// Writes the entire buffer, looping over partial writes and retrying on
    /// EINTR. std.posix dropped its `write` in 0.17, so this goes to the
    /// syscall directly rather than through the Io interface.
    pub fn writeAll(self: *const Tty, bytes: []const u8) WriteError!void {
        var written: usize = 0;
        while (written < bytes.len) {
            written += try writeOnce(self.fd, bytes[written..]);
        }
    }

    fn setAttr(self: *const Tty, action: posix.TCSA, t: posix.termios) RawError!void {
        // Calling tcsetattr from a background process group raises SIGTTOU,
        // whose default action stops the process. `nixwalk &`, or `bg` after
        // C-z, would hang with no output. Block it across the call.
        const blocked = blockSigttou();
        defer restoreSigmask(blocked);

        try posix.tcsetattr(self.fd, action, t);

        // POSIX allows tcsetattr to report success having applied only some of
        // the attributes, so verify rather than trust.
        const applied = try posix.tcgetattr(self.fd);
        if (!sameTermios(applied, t)) return error.IncompleteTermiosUpdate;
    }
};

/// POSIX defines isatty() as "tcgetattr succeeds", and std has no isatty in
/// 0.17, so this is the definition rather than an approximation of it.
pub fn isTty(fd: posix.fd_t) bool {
    _ = posix.tcgetattr(fd) catch return false;
    return true;
}

/// The raw-mode transformation, kept pure so it can be tested without a
/// terminal.
pub fn rawFrom(original: posix.termios) posix.termios {
    var t = original;

    // No line buffering, no echo, signals and literal-next off: every byte
    // arrives as itself. With ISIG cleared, C-c and C-z come through as 0x03
    // and 0x1a — which is what the keybinding table wants, and why SIGINT and
    // SIGTERM still need handlers for the `kill` path.
    t.lflag.ICANON = false;
    t.lflag.ECHO = false;
    t.lflag.ECHONL = false;
    t.lflag.ISIG = false;
    t.lflag.IEXTEN = false;

    // C-s/C-q become ordinary keys; C-m stays 0x0d so it is distinguishable
    // from C-j.
    t.iflag.IXON = false;
    t.iflag.ICRNL = false;

    // No \n -> \r\n translation on the way out: the renderer positions the
    // cursor itself.
    t.oflag.OPOST = false;

    // Serial-line era, and effectively no-ops on a PTY. Kept because nixwalk
    // may run on a real serial console, where they are not no-ops.
    t.iflag.BRKINT = false;
    t.iflag.INPCK = false;
    t.iflag.ISTRIP = false;
    t.cflag.CSIZE = .CS8;
    t.cflag.PARENB = false;

    // Return immediately whether or not bytes are waiting. The event loop
    // blocks in poll instead; see the note on Tty.read.
    t.cc[@backingInt(posix.V.MIN)] = 0;
    t.cc[@backingInt(posix.V.TIME)] = 0;

    return t;
}

fn sameTermios(a: posix.termios, b: posix.termios) bool {
    const Flags = @TypeOf(a.iflag);
    const Bits = @typeInfo(Flags).@"struct".backing_integer.?;

    if (@as(Bits, @bitCast(a.iflag)) != @as(Bits, @bitCast(b.iflag))) return false;
    if (@as(Bits, @bitCast(a.oflag)) != @as(Bits, @bitCast(b.oflag))) return false;
    if (@as(Bits, @bitCast(a.cflag)) != @as(Bits, @bitCast(b.cflag))) return false;
    if (@as(Bits, @bitCast(a.lflag)) != @as(Bits, @bitCast(b.lflag))) return false;

    const min = @backingInt(posix.V.MIN);
    const time = @backingInt(posix.V.TIME);
    return a.cc[min] == b.cc[min] and a.cc[time] == b.cc[time];
}

/// std.posix dropped `close` in 0.17 along with `write`, so this goes through
/// the system layer. Not retried on EINTR: Linux releases the descriptor
/// regardless, and a second close would be closing someone else's fd.
///
/// Public because this is the module that knows Unix; the event loop has its
/// own descriptors to close and should not repeat the dance.
pub fn closeFd(fd: posix.fd_t) void {
    _ = posix.system.close(fd);
}

fn writeOnce(fd: posix.fd_t, bytes: []const u8) Tty.WriteError!usize {
    // Prevents EINVAL on the kernel's transfer limit.
    const max_count = switch (builtin.os.tag) {
        .linux => 0x7ffff000,
        else => std.math.maxInt(isize),
    };

    while (true) {
        const rc = posix.system.write(fd, bytes.ptr, @min(bytes.len, max_count));
        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            .PIPE => return error.BrokenPipe,
            .IO => return error.InputOutput,
            .NOSPC => return error.NoSpaceLeft,
            .NOMEM, .NOBUFS => return error.SystemResources,
            .PERM => return error.PermissionDenied,
            .BADF, .FAULT, .INVAL => return error.Unexpected,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

fn blockSigttou() posix.sigset_t {
    var block = posix.sigemptyset();
    posix.sigaddset(&block, .TTOU);

    var previous: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.BLOCK, &block, &previous);
    return previous;
}

fn restoreSigmask(previous: posix.sigset_t) void {
    var mask = previous;
    posix.sigprocmask(posix.SIG.SETMASK, &mask, null);
}

/// Signals whose default disposition would terminate us with the terminal
/// still in raw mode.
const fatal_signals = [_]posix.SIG{ .INT, .TERM, .HUP, .QUIT };

fn armFatalHandlers() void {
    const action: posix.Sigaction = .{
        .handler = .{ .handler = onFatalSignal },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };

    for (fatal_signals) |sig| posix.sigaction(sig, &action, null);
}

fn onFatalSignal(sig: posix.SIG) callconv(.c) void {
    if (registered.load(.acquire)) |tty| tty.restore();

    // Re-raise under the default disposition rather than exiting here, so the
    // exit status is the truth about how we died.
    const default: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(sig, &default, null);
    posix.raise(sig) catch {};
}

/// Install as the root panic handler: `pub const panic = tty.panic;`
///
/// Zig does not unwind, so `defer tty.close()` in a caller's frame never runs
/// on a panic. Without this, one panic leaves the terminal unusable.
pub const panic = std.debug.FullPanic(panicRestoringTty);

fn panicRestoringTty(msg: []const u8, first_trace_addr: ?usize) noreturn {
    // Restore before the trace is printed, so the trace is actually readable.
    if (registered.load(.acquire)) |tty| tty.restore();
    std.debug.defaultPanic(msg, first_trace_addr);
}

const testing = std.testing;

test "rawFrom clears the flags that make a terminal cooked" {
    var original: posix.termios = std.mem.zeroes(posix.termios);
    original.lflag.ICANON = true;
    original.lflag.ECHO = true;
    original.lflag.ISIG = true;
    original.lflag.IEXTEN = true;
    original.iflag.IXON = true;
    original.iflag.ICRNL = true;
    original.oflag.OPOST = true;

    const raw = rawFrom(original);

    try testing.expect(!raw.lflag.ICANON);
    try testing.expect(!raw.lflag.ECHO);
    try testing.expect(!raw.lflag.ISIG);
    try testing.expect(!raw.lflag.IEXTEN);
    try testing.expect(!raw.iflag.IXON);
    try testing.expect(!raw.iflag.ICRNL);
    try testing.expect(!raw.oflag.OPOST);
    try testing.expectEqual(.CS8, raw.cflag.CSIZE);
}

test "rawFrom makes reads return immediately" {
    var original: posix.termios = std.mem.zeroes(posix.termios);
    original.cc[@backingInt(posix.V.MIN)] = 1;
    original.cc[@backingInt(posix.V.TIME)] = 0;

    const raw = rawFrom(original);

    try testing.expectEqual(0, raw.cc[@backingInt(posix.V.MIN)]);
    try testing.expectEqual(0, raw.cc[@backingInt(posix.V.TIME)]);
}

test "rawFrom leaves unrelated settings alone" {
    var original: posix.termios = std.mem.zeroes(posix.termios);
    original.cc[@backingInt(posix.V.INTR)] = 3;
    original.iflag.IUTF8 = true;

    const raw = rawFrom(original);

    try testing.expectEqual(3, raw.cc[@backingInt(posix.V.INTR)]);
    try testing.expect(raw.iflag.IUTF8);
}

test "sameTermios compares the fields we set" {
    const a: posix.termios = std.mem.zeroes(posix.termios);
    var b = a;

    try testing.expect(sameTermios(a, b));

    b.lflag.ECHO = true;
    try testing.expect(!sameTermios(a, b));
}

test "isTty is false for something that is not a terminal" {
    const fd = try posix.openatZ(posix.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDONLY }, 0);
    defer closeFd(fd);

    try testing.expect(!isTty(fd));
}

test "open reports a missing controlling terminal rather than hanging" {
    // Under a test runner there may or may not be a controlling terminal;
    // either outcome is fine, but it must be one of these two and must not
    // leave a descriptor behind.
    var tty = Tty.open() catch |err| {
        try testing.expect(err == error.NoControllingTerminal or err == error.NotATerminal);
        return;
    };
    tty.close();
}
