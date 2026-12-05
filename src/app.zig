//! Application state and the event loop.
//!
//! The loop waits on two descriptors today — the terminal and SIGWINCH — and
//! will gain the worker self-pipe when loading moves off the startup path.
//! That is why the poll set lives here rather than in tty.zig.
//!
//! SIGWINCH arrives through a signalfd rather than a handler plus self-pipe:
//! it joins the poll set as an ordinary readable descriptor, so there is no
//! EINTR path to get right and no handler writing to global state. This is
//! Linux-only, as is the TIOCGWINSZ path in tty.zig.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const linux = std.os.linux;

const ansi = @import("terminal/ansi.zig");
const input = @import("terminal/input.zig");
const renderer_mod = @import("terminal/renderer.zig");
const tty_mod = @import("terminal/tty.zig");
const store_mod = @import("nix/store.zig");
const graph_mod = @import("nix/graph.zig");
const theme_mod = @import("theme.zig");

const Renderer = renderer_mod.Renderer;
const Style = renderer_mod.Style;
const Tty = tty_mod.Tty;
const Store = store_mod.Store;
const Graph = graph_mod.Graph;
const PathId = graph_mod.PathId;
const Theme = theme_mod.Theme;

pub const version = "0.1.0-dev";

/// How long to wait for the rest of an escape sequence before deciding the
/// user pressed Escape on its own. Long enough for a sequence to arrive split
/// across reads, short enough that Escape does not feel stuck.
const escape_timeout_ms = 25;

const Tab = enum {
    tree,
    graph,
    detail,

    fn label(self: Tab) []const u8 {
        return switch (self) {
            .tree => "Tree",
            .graph => "Graph",
            .detail => "Detail",
        };
    }
};

pub const App = struct {
    gpa: std.mem.Allocator,
    tty: *Tty,
    renderer: Renderer,
    parser: input.Parser = .{},
    winch: Winch,
    theme: Theme,

    store: *const Store,
    graph: *const Graph,
    /// What the store was loaded from, for the header.
    scope_label: []const u8,

    /// Paths in display order. The store's own order is by digest, which is
    /// effectively random; largest first puts something worth reading at the
    /// top.
    order: []PathId,
    /// NAR total over `order`, not over the whole store. Derivations are
    /// filtered out of the list, so summing the store would print a size for
    /// paths the header says are not there.
    order_bytes: u64,

    tab: Tab = .tree,
    selected: usize = 0,
    /// First visible row, so a list taller than the window can scroll.
    offset: usize = 0,

    /// Recomputed when the selection moves, because it costs a traversal.
    selection_closure_paths: usize = 0,
    selection_closure_bytes: u64 = 0,

    dirty: bool = true,
    quit: bool = false,

    const header_rows = 3;
    const footer_rows = 2;

    pub fn init(
        gpa: std.mem.Allocator,
        tty: *Tty,
        store: *const Store,
        graph: *const Graph,
        scope_label: []const u8,
        color: bool,
    ) !App {
        const size = try tty.size();

        var r = try Renderer.init(gpa, size.cols, size.rows);
        errdefer r.deinit();

        const order = try sortedBySize(gpa, store);
        errdefer gpa.free(order);

        const winch = try Winch.init();

        var app: App = .{
            .gpa = gpa,
            .tty = tty,
            .renderer = r,
            .winch = winch,
            .theme = Theme.forTerminal(color),
            .store = store,
            .graph = graph,
            .scope_label = scope_label,
            .order = order,
            .order_bytes = totalOf(store, order),
        };
        app.refreshSelection();
        return app;
    }

    pub fn deinit(self: *App) void {
        self.winch.deinit();
        self.gpa.free(self.order);
        self.renderer.deinit();
    }

    /// Derivations are build recipes rather than build results, and they are
    /// three quarters of a full store. Leaving them out by default is the
    /// difference between a list of packages and a list of mostly noise.
    fn sortedBySize(gpa: std.mem.Allocator, store: *const Store) ![]PathId {
        var ids: std.ArrayList(PathId) = .empty;
        defer ids.deinit(gpa);
        try ids.ensureTotalCapacity(gpa, store.paths.len);

        for (store.paths, 0..) |p, i| {
            if (p.isDerivation()) continue;
            ids.appendAssumeCapacity(@intCast(i));
        }

        const order = try ids.toOwnedSlice(gpa);
        std.mem.sort(PathId, order, store, struct {
            fn larger(s: *const Store, a: PathId, b: PathId) bool {
                if (s.paths[a].nar_size != s.paths[b].nar_size) {
                    return s.paths[a].nar_size > s.paths[b].nar_size;
                }
                // Ties broken by name so the order does not wobble between
                // runs on a store where many paths share a size.
                return std.mem.lessThan(u8, s.paths[a].name, s.paths[b].name);
            }
        }.larger);

        return order;
    }

    fn totalOf(store: *const Store, order: []const PathId) u64 {
        var total: u64 = 0;
        for (order) |id| total += store.paths[id].nar_size;
        return total;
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
        const half_page: isize = @intCast(@max(1, self.listHeight() / 2));

        switch (key) {
            .ctrl_c => self.quit = true,
            .up => self.moveBy(-1),
            .down => self.moveBy(1),
            .home => self.moveTo(0),
            .end => self.moveTo(self.rowCount() -| 1),
            .page_up => self.moveBy(-half_page),
            .page_down => self.moveBy(half_page),
            .char => |c| switch (c) {
                'q' => self.quit = true,
                'j' => self.moveBy(1),
                'k' => self.moveBy(-1),
                'g' => self.moveTo(0),
                'G' => self.moveTo(self.rowCount() -| 1),
                '1' => self.setTab(.tree),
                '2' => self.setTab(.graph),
                '3' => self.setTab(.detail),
                // C-d and C-u, which arrive as their control codepoints.
                0x04 => self.moveBy(half_page),
                0x15 => self.moveBy(-half_page),
                else => {},
            },
            else => {},
        }
    }

    fn setTab(self: *App, tab: Tab) void {
        // Only the first view exists so far. Switching to one that does not
        // would show an empty panel and look like a bug, so it is refused
        // until there is something behind it.
        if (tab != .tree) return;
        if (self.tab == tab) return;
        self.tab = tab;
        self.dirty = true;
    }

    fn rowCount(self: *const App) usize {
        return self.order.len;
    }

    fn moveBy(self: *App, delta: isize) void {
        if (self.rowCount() == 0) return;

        const last: isize = @intCast(self.rowCount() - 1);
        const target = std.math.clamp(@as(isize, @intCast(self.selected)) + delta, 0, last);
        self.moveTo(@intCast(target));
    }

    fn moveTo(self: *App, index: usize) void {
        if (self.rowCount() == 0) return;

        const target = @min(index, self.rowCount() - 1);
        if (target == self.selected) return;

        self.selected = target;
        self.refreshSelection();
        self.dirty = true;
    }

    /// The closure of the selected path. A traversal per keystroke, which at
    /// a few thousand nodes is well under a millisecond; if the whole store
    /// ever makes this noticeable it moves to the worker thread rather than
    /// getting cached, since the answer depends only on the selection.
    fn refreshSelection(self: *App) void {
        if (self.rowCount() == 0) {
            self.selection_closure_paths = 0;
            self.selection_closure_bytes = 0;
            return;
        }

        const id = self.order[self.selected];
        var set = self.graph.closure(self.gpa, &.{id}, .forward) catch {
            // Out of memory for a 2 KB bit set means the machine is in
            // trouble; showing nothing is better than refusing to draw.
            self.selection_closure_paths = 0;
            self.selection_closure_bytes = 0;
            return;
        };
        defer set.deinit(self.gpa);

        self.selection_closure_paths = set.count();
        self.selection_closure_bytes = self.graph.setNarSize(set);
    }

    /// Rows available to the list, between the header and the footer.
    fn listHeight(self: *const App) usize {
        const chrome = header_rows + footer_rows;
        if (self.renderer.rows <= chrome) return 0;
        return self.renderer.rows - chrome;
    }

    /// Where the list stops and the inspector starts. Below a threshold there
    /// is no room for two panels, so the list takes the whole width and the
    /// inspector waits for a wider window.
    fn splitColumn(self: *const App) ?u16 {
        const minimum_for_two_panes = 80;
        if (self.renderer.cols < minimum_for_two_panes) return null;
        return @intCast(self.renderer.cols * 3 / 5);
    }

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
        if (self.rowCount() > height and self.offset + height > self.rowCount()) {
            self.offset = self.rowCount() - height;
        }
        if (self.rowCount() <= height) self.offset = 0;
    }

    fn draw(self: *App) void {
        const r = &self.renderer;
        r.clear();

        if (r.rows == 0 or r.cols == 0) return;

        // The theme paints its own background, so every cell has to be
        // covered or the panel shows through in the terminal's colour.
        var row: u16 = 0;
        while (row < r.rows) : (row += 1) r.fill(row, 0, r.cols, self.theme.text);

        self.scrollToSelection();

        self.drawHeader();
        const split = self.splitColumn();
        self.drawList(if (split) |s| s else r.cols);
        if (split) |s| {
            self.drawDivider(s);
            self.drawInspector(s + 2);
        }
        self.drawFooter();
    }

    fn drawHeader(self: *App) void {
        const r = &self.renderer;

        var col = r.text(0, 0, "nixwalk", self.theme.title);
        _ = r.text(0, col + 1, version, self.theme.dim);

        self.drawTabs();

        var buf: [160]u8 = undefined;
        const subtitle = std.fmt.bufPrint(&buf, "{s} — {d} paths, {f}", .{
            self.scope_label,
            self.rowCount(),
            Bytes{ .value = self.order_bytes },
        }) catch self.scope_label;
        _ = r.text(1, 0, subtitle, self.theme.dim);

        col = 0;
        while (col < r.cols) : (col += 1) r.put(2, col, .{
            .codepoint = '─',
            .fg = self.theme.separator.fg,
            .bg = self.theme.separator.bg,
        });
    }

    fn drawTabs(self: *App) void {
        const r = &self.renderer;

        // Right-aligned, so the tab bar does not move as the title changes.
        // Each entry renders as "[N] Label" — four characters plus the label
        // — and entries are separated by two spaces.
        const tabs = std.enums.values(Tab);
        var width: u16 = 2 * @as(u16, @intCast(tabs.len - 1));
        for (tabs) |tab| width += @intCast(4 + tab.label().len);

        // Leave room for the title, rather than overlapping it.
        if (width + 16 > r.cols) return;

        var col: u16 = r.cols - width;
        for (tabs) |tab| {
            var buf: [24]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "[{d}] {s}", .{
                @backingInt(tab) + 1,
                tab.label(),
            }) catch continue;

            const style = if (tab == self.tab)
                self.theme.accent
            else if (tab == .tree)
                self.theme.dim
            else
                // Not implemented yet. Dim rather than hidden, so the shape
                // of the program is visible and the gaps are obvious.
                self.theme.inactive;

            col += r.text(0, col, text, style) + 2;
        }
    }

    fn drawDivider(self: *App, col: u16) void {
        const r = &self.renderer;
        var row: u16 = header_rows;
        while (row + footer_rows <= r.rows) : (row += 1) {
            r.put(row, col, .{
                .codepoint = '│',
                .fg = self.theme.separator.fg,
                .bg = self.theme.separator.bg,
            });
        }
    }

    fn drawList(self: *App, width: u16) void {
        const r = &self.renderer;
        const height = self.listHeight();

        var i: usize = 0;
        while (i < height and self.offset + i < self.rowCount()) : (i += 1) {
            const index = self.offset + i;
            const row: u16 = @intCast(header_rows + i);
            const p = self.store.get(self.order[index]);
            const is_selected = index == self.selected;
            const style = if (is_selected) self.theme.selected else self.theme.text;

            var size_buf: [16]u8 = undefined;
            const size = std.fmt.bufPrint(&size_buf, "{f}", .{
                Bytes{ .value = p.nar_size },
            }) catch "?";

            // Sizes right-aligned in a fixed gutter, so the digits line up and
            // the column reads as a column.
            const gutter = 12;
            if (size.len < gutter) {
                _ = r.text(row, @intCast(gutter - size.len), size, if (is_selected)
                    style
                else
                    self.theme.number);
            }

            _ = r.text(row, gutter + 2, p.name, style);
            if (is_selected) {
                _ = r.text(row, 0, "›", self.theme.accent);
                r.fill(row, 0, width, style);
                _ = r.text(row, 0, "›", style);
            }
        }
    }

    fn drawInspector(self: *App, col: u16) void {
        const r = &self.renderer;
        if (self.rowCount() == 0 or col >= r.cols) return;

        const id = self.order[self.selected];
        const p = self.store.get(id);
        const width = r.cols - col;

        var row: u16 = header_rows;
        _ = r.text(row, col, p.name, self.theme.title);
        row += 2;

        var buf: [160]u8 = undefined;

        row = self.field(row, col, width, "Store path", p.path, &buf);
        row = self.field(row, col, width, "NAR size", std.fmt.bufPrint(&buf, "{f}", .{
            Bytes{ .value = p.nar_size },
        }) catch "?", &buf);

        var closure_buf: [64]u8 = undefined;
        const closure = std.fmt.bufPrint(&closure_buf, "{f} over {d} paths", .{
            Bytes{ .value = self.selection_closure_bytes },
            self.selection_closure_paths,
        }) catch "?";
        row = self.field(row, col, width, "Closure", closure, &buf);

        row = self.field(row, col, width, "References", std.fmt.bufPrint(&buf, "{d}", .{
            self.graph.references(id).len,
        }) catch "?", &buf);

        // Referrers are counted within what was loaded. Saying so is the
        // difference between a fact and a wrong number: in closure scope this
        // is not the store-wide count.
        row = self.field(row, col, width, "Referrers", std.fmt.bufPrint(&buf, "{d} (in scope)", .{
            self.graph.referrers(id).len,
        }) catch "?", &buf);

        if (p.deriver) |d| {
            row = self.field(row, col, width, "Deriver", basename(d), &buf);
        }
    }

    /// One "label  value" line, wrapped onto continuation lines when the value
    /// is longer than the panel. Returns the next free row.
    fn field(
        self: *App,
        row: u16,
        col: u16,
        width: u16,
        label: []const u8,
        value: []const u8,
        scratch: []u8,
    ) u16 {
        _ = scratch;
        const r = &self.renderer;
        if (row + footer_rows >= r.rows) return row;

        const label_width = 12;
        _ = r.text(row, col, label, self.theme.dim);

        if (width <= label_width) return row + 1;
        const value_width = width - label_width;

        var line = row;
        var rest = value;
        while (rest.len > 0) {
            if (line + footer_rows >= r.rows) break;
            const take = @min(rest.len, value_width);
            _ = r.text(line, col + label_width, rest[0..take], self.theme.text);
            rest = rest[take..];
            line += 1;
        }

        return @max(line, row + 1);
    }

    fn drawFooter(self: *App) void {
        const r = &self.renderer;
        if (r.rows < footer_rows) return;

        const row = r.rows - 1;
        _ = r.text(row, 0, "↑↓ Move   g/G Top/Bottom   q Quit", self.theme.dim);

        if (self.store.unresolved_references > 0) {
            var buf: [64]u8 = undefined;
            const warning = std.fmt.bufPrint(&buf, "{d} unresolved references", .{
                self.store.unresolved_references,
            }) catch return;
            if (warning.len + 40 < r.cols) {
                _ = r.text(row, @intCast(r.cols - warning.len), warning, self.theme.accent);
            }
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

fn basename(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

/// Binary units, because that is what Nix reports and what a store is measured
/// in. One decimal place: enough to tell 1.2 GiB from 1.9 GiB, not so much
/// that the column becomes noise.
pub const Bytes = struct {
    value: u64,

    pub fn format(self: Bytes, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const units = [_][]const u8{ "B", "KiB", "MiB", "GiB", "TiB" };

        var size: f64 = @floatFromInt(self.value);
        var unit: usize = 0;
        while (size >= 1024.0 and unit + 1 < units.len) : (unit += 1) size /= 1024.0;

        if (unit == 0) {
            return writer.print("{d} B", .{self.value});
        }
        return writer.print("{d:.1} {s}", .{ size, units[unit] });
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

const test_json =
    \\{
    \\  "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-app-1.0": {
    \\    "narSize": 300,
    \\    "references": ["/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-libc-2.40"]
    \\  },
    \\  "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-libc-2.40": {
    \\    "narSize": 200,
    \\    "references": []
    \\  },
    \\  "/nix/store/cccccccccccccccccccccccccccccccc-tiny-0.1": {
    \\    "narSize": 100,
    \\    "references": []
    \\  },
    \\  "/nix/store/dddddddddddddddddddddddddddddddd-app-1.0.drv": {
    \\    "narSize": 999,
    \\    "references": []
    \\  }
    \\}
;

/// Builds an App with no terminal attached. The tty pointer is never
/// dereferenced by these tests, which only exercise state and layout.
const Fixture = struct {
    store: Store,
    graph: Graph,
    app: App,

    fn init(cols: u16, rows: u16, json: []const u8) !*Fixture {
        const gpa = testing.allocator;
        const f = try gpa.create(Fixture);
        errdefer gpa.destroy(f);

        const owned = try gpa.dupe(u8, json);
        f.store = try Store.parse(gpa, owned);
        f.graph = try Graph.init(gpa, &f.store);

        f.app = .{
            .gpa = gpa,
            .tty = undefined,
            .renderer = try Renderer.init(gpa, cols, rows),
            .winch = .{ .fd = -1, .previous_mask = posix.sigemptyset() },
            .theme = Theme.forTerminal(true),
            .store = &f.store,
            .graph = &f.graph,
            .scope_label = "/run/current-system",
            .order = try App.sortedBySize(gpa, &f.store),
            .order_bytes = 0,
        };
        f.app.order_bytes = App.totalOf(&f.store, f.app.order);
        f.app.refreshSelection();
        return f;
    }

    fn deinit(self: *Fixture) void {
        const gpa = testing.allocator;
        gpa.free(self.app.order);
        self.app.renderer.deinit();
        self.graph.deinit();
        self.store.deinit();
        gpa.destroy(self);
    }
};

test "derivations are left out and the rest is largest first" {
    const f = try Fixture.init(100, 20, test_json);
    defer f.deinit();

    try testing.expectEqual(@as(usize, 3), f.app.rowCount());
    try testing.expectEqualStrings("app-1.0", f.store.get(f.app.order[0]).name);
    try testing.expectEqualStrings("libc-2.40", f.store.get(f.app.order[1]).name);
    try testing.expectEqualStrings("tiny-0.1", f.store.get(f.app.order[2]).name);
}

test "the selection carries its closure" {
    const f = try Fixture.init(100, 20, test_json);
    defer f.deinit();

    // app pulls in libc: two paths, 300 + 200.
    try testing.expectEqual(@as(usize, 2), f.app.selection_closure_paths);
    try testing.expectEqual(@as(u64, 500), f.app.selection_closure_bytes);

    f.app.handleKey(.down);
    try testing.expectEqual(@as(usize, 1), f.app.selection_closure_paths);
    try testing.expectEqual(@as(u64, 200), f.app.selection_closure_bytes);
}

test "movement and quit" {
    const f = try Fixture.init(100, 20, test_json);
    defer f.deinit();

    f.app.handleKey(.{ .char = 'j' });
    try testing.expectEqual(@as(usize, 1), f.app.selected);
    f.app.handleKey(.{ .char = 'G' });
    try testing.expectEqual(@as(usize, 2), f.app.selected);
    f.app.handleKey(.down);
    try testing.expectEqual(@as(usize, 2), f.app.selected);
    f.app.handleKey(.{ .char = 'g' });
    try testing.expectEqual(@as(usize, 0), f.app.selected);

    f.app.handleKey(.{ .char = 'q' });
    try testing.expect(f.app.quit);
}

test "tabs that are not implemented refuse to activate" {
    const f = try Fixture.init(100, 20, test_json);
    defer f.deinit();

    f.app.handleKey(.{ .char = '2' });
    try testing.expectEqual(Tab.tree, f.app.tab);

    f.app.handleKey(.{ .char = '3' });
    try testing.expectEqual(Tab.tree, f.app.tab);
}

test "a narrow window drops the inspector rather than cramming it" {
    const wide = try Fixture.init(120, 20, test_json);
    defer wide.deinit();
    try testing.expect(wide.app.splitColumn() != null);

    const narrow = try Fixture.init(70, 20, test_json);
    defer narrow.deinit();
    try testing.expect(narrow.app.splitColumn() == null);
}

test "drawing covers every cell so the panel has no seams" {
    const f = try Fixture.init(100, 20, test_json);
    defer f.deinit();

    f.app.draw();

    const bg = f.app.theme.background;
    for (f.app.renderer.back) |cell| {
        // Either the panel background or the selection bar; nothing left at
        // the terminal's own colour.
        const painted = renderer_mod.Color.eql(cell.bg, bg) or
            renderer_mod.Color.eql(cell.bg, f.app.theme.selected.bg);
        try testing.expect(painted);
    }
}

test "the plain theme leaves the background to the terminal" {
    const gpa = testing.allocator;
    const owned = try gpa.dupe(u8, test_json);
    var store = try Store.parse(gpa, owned);
    defer store.deinit();
    var graph = try Graph.init(gpa, &store);
    defer graph.deinit();

    var app: App = .{
        .gpa = gpa,
        .tty = undefined,
        .renderer = try Renderer.init(gpa, 100, 20),
        .winch = .{ .fd = -1, .previous_mask = posix.sigemptyset() },
        .theme = Theme.forTerminal(false),
        .store = &store,
        .graph = &graph,
        .scope_label = "/run/current-system",
        .order = try App.sortedBySize(gpa, &store),
        .order_bytes = 0,
    };
    defer gpa.free(app.order);
    defer app.renderer.deinit();

    app.draw();

    for (app.renderer.back) |cell| {
        try testing.expect(renderer_mod.Color.eql(cell.bg, .default));
    }
}

test "an empty store draws without a selection" {
    const f = try Fixture.init(100, 20, "{}");
    defer f.deinit();

    try testing.expectEqual(@as(usize, 0), f.app.rowCount());
    f.app.handleKey(.down);
    f.app.handleKey(.end);
    f.app.draw();

    try testing.expectEqual(@as(usize, 0), f.app.selected);
}

test "a tiny window does not misbehave" {
    const f = try Fixture.init(10, 3, test_json);
    defer f.deinit();

    try testing.expectEqual(@as(usize, 0), f.app.listHeight());
    f.app.handleKey(.end);
    f.app.draw();
}

test "byte formatting" {
    var buf: [32]u8 = undefined;

    try testing.expectEqualStrings("512 B", try std.fmt.bufPrint(&buf, "{f}", .{Bytes{ .value = 512 }}));
    try testing.expectEqualStrings("1.0 KiB", try std.fmt.bufPrint(&buf, "{f}", .{Bytes{ .value = 1024 }}));
    try testing.expectEqualStrings("1.5 MiB", try std.fmt.bufPrint(&buf, "{f}", .{
        Bytes{ .value = 1024 * 1024 * 3 / 2 },
    }));
    try testing.expectEqualStrings("13.1 GiB", try std.fmt.bufPrint(&buf, "{f}", .{
        Bytes{ .value = 14053999906 },
    }));
}

test "the header total covers only what the list shows" {
    const f = try Fixture.init(100, 20, test_json);
    defer f.deinit();

    // The .drv is excluded from the list, so its 999 bytes must not be in
    // the total either: 300 + 200 + 100.
    try testing.expectEqual(@as(u64, 600), f.app.order_bytes);
    try testing.expectEqual(@as(u64, 1599), f.store.totalNarSize());
}

/// Reads a row of the back buffer back out as text, so layout can be asserted
/// on rather than eyeballed in an escape-sequence dump.
fn rowText(app: *const App, row: u16, buf: []u8) []const u8 {
    var len: usize = 0;
    var col: u16 = 0;
    while (col < app.renderer.cols) : (col += 1) {
        const cell = app.renderer.back[@as(usize, row) * app.renderer.cols + col];
        len += std.unicode.utf8Encode(cell.codepoint, buf[len..]) catch 0;
    }
    return buf[0..len];
}

test "the tab bar fits instead of being clipped at the right edge" {
    const f = try Fixture.init(120, 20, test_json);
    defer f.deinit();

    f.app.draw();

    var buf: [512]u8 = undefined;
    const header = rowText(&f.app, 0, &buf);

    try testing.expect(std.mem.indexOf(u8, header, "[1] Tree") != null);
    try testing.expect(std.mem.indexOf(u8, header, "[2] Graph") != null);
    // The one that used to be cut to "[3] Detai".
    const trimmed = std.mem.trimEnd(u8, header, " ");
    try testing.expect(std.mem.endsWith(u8, trimmed, "[3] Detail"));
}

test "the tab bar is dropped rather than overlapping a cramped title" {
    const f = try Fixture.init(40, 20, test_json);
    defer f.deinit();

    f.app.draw();

    var buf: [512]u8 = undefined;
    const header = rowText(&f.app, 0, &buf);

    try testing.expect(std.mem.indexOf(u8, header, "nixwalk") != null);
    try testing.expect(std.mem.indexOf(u8, header, "[1] Tree") == null);
}
