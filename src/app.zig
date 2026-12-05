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
//!
//! The views decide what there is to show; this file decides what it looks
//! like.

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
const keymap = @import("keymap.zig");
const tree_mod = @import("views/tree.zig");
const inspector_mod = @import("views/inspector.zig");
const graph_view = @import("views/graph.zig");

const Renderer = renderer_mod.Renderer;
const Style = renderer_mod.Style;
const Tty = tty_mod.Tty;
const Store = store_mod.Store;
const Graph = graph_mod.Graph;
const PathId = graph_mod.PathId;
const Theme = theme_mod.Theme;
const Tree = tree_mod.Tree;
const Details = inspector_mod.Details;
const Tab = keymap.Tab;
const Action = keymap.Action;

pub const version = "0.1.0-dev";

/// How long to wait for the rest of an escape sequence before deciding the
/// user pressed Escape on its own. Long enough for a sequence to arrive split
/// across reads, short enough that Escape does not feel stuck.
const escape_timeout_ms = 25;

/// Columns a nesting level costs: two for the branch glyph, one to separate it
/// from the next.
const indent_width = 3;

pub const App = struct {
    gpa: std.mem.Allocator,
    tty: *Tty,
    renderer: Renderer,
    parser: input.Parser = .{},
    winch: Winch,
    theme: Theme,

    store: *const Store,
    graph: *const Graph,
    tree: Tree,
    /// What the store was loaded from, for the header.
    scope_label: []const u8,

    /// Header totals, over the paths the tree can actually reach. Derivations
    /// are excluded from the tree, so including them here would print a size
    /// for paths the header says are not there.
    scope_paths: usize,
    scope_bytes: u64,

    tab: Tab = .tree,
    selected: usize = 0,
    /// First visible tree row, so a list taller than the window can scroll.
    offset: usize = 0,
    /// First visible entry in the detail view's reference lists.
    detail_offset: usize = 0,

    /// The graph view's neighbourhood of the selected path. Rebuilt whenever
    /// the selection, the depth or the direction changes.
    layout: ?graph_view.Layout = null,
    graph_focus: ?PathId = null,
    graph_direction: graph_mod.Graph.Direction = .forward,
    graph_depth: u16 = 2,
    /// Which laid-out node the arrows are on, as an index into layout.nodes.
    graph_selected: usize = 0,

    /// Everything worth saying about the selected path. Recomputed when the
    /// selection moves, because it costs a traversal and two sorts.
    details: ?Details = null,

    /// Bytes the loop should hand to the terminal after the next frame.
    /// Filled by the copy key; kept here rather than written immediately so
    /// that nothing writes to the terminal in the middle of a frame, and so
    /// that a test can see what would have been sent.
    clipboard: [inspector_mod.max_clipboard_len]u8 = undefined,
    clipboard_len: usize = 0,

    /// One line of feedback in the footer, cleared by the next keystroke.
    status: ?[]const u8 = null,

    help_open: bool = false,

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

        var tree = try Tree.init(gpa, store, graph);
        errdefer tree.deinit();

        const winch = try Winch.init();

        var paths: usize = 0;
        var bytes: u64 = 0;
        for (store.paths) |p| {
            if (p.isDerivation()) continue;
            paths += 1;
            bytes += p.nar_size;
        }

        var app: App = .{
            .gpa = gpa,
            .tty = tty,
            .renderer = r,
            .winch = winch,
            .theme = Theme.forTerminal(color),
            .store = store,
            .graph = graph,
            .tree = tree,
            .scope_label = scope_label,
            .scope_paths = paths,
            .scope_bytes = bytes,
        };
        app.refreshSelection();
        return app;
    }

    pub fn deinit(self: *App) void {
        if (self.layout) |*l| l.deinit();
        if (self.details) |*d| d.deinit();
        self.winch.deinit();
        self.tree.deinit();
        self.renderer.deinit();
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

            // After the frame, never inside one.
            if (self.clipboard_len > 0) {
                try self.tty.writeAll(self.clipboard[0..self.clipboard_len]);
                self.clipboard_len = 0;
            }

            const timeout: i32 = if (self.parser.pending()) escape_timeout_ms else -1;
            const ready = try posix.poll(&fds, timeout);

            if (ready == 0) {
                self.parser.timeout();
                try self.drainKeys();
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
            try self.drainKeys();
            if (used == 0) break;
        }
    }

    fn drainKeys(self: *App) !void {
        while (self.parser.next()) |key| try self.handleKey(key);
    }

    fn handleKey(self: *App, key: input.Key) !void {
        // Any keystroke clears the last message, so feedback never outlives
        // the action it was about.
        if (self.status != null) {
            self.status = null;
            self.dirty = true;
        }

        // While the help is up it is the only thing listening: any key puts
        // it away, and none of them also do their usual job. A help overlay
        // that quietly scrolls the list behind it is worse than one that
        // takes a second keystroke to dismiss.
        if (self.help_open) {
            self.help_open = false;
            self.dirty = true;
            return;
        }

        try self.perform(keymap.lookup(key, self.tab) orelse return);
    }

    fn perform(self: *App, action: Action) !void {
        const half_page: isize = @intCast(@max(1, self.listHeight() / 2));

        switch (action) {
            .quit => self.quit = true,
            .help => {
                self.help_open = true;
                self.dirty = true;
            },
            .move_up => self.moveBy(-1),
            .move_down => self.moveBy(1),
            .half_page_up => self.moveBy(-half_page),
            .half_page_down => self.moveBy(half_page),
            .to_top => self.moveTo(0),
            .to_bottom => self.moveTo(self.rowCount() -| 1),
            .open => try self.openOrDescend(),
            .close => self.closeOrAscend(),
            .toggle => try self.toggleSelected(),
            .copy_path => self.copySelectedPath(),
            .deeper => try self.changeDepth(1),
            .shallower => try self.changeDepth(-1),
            .reverse => try self.reverseDirection(),
            .refocus => try self.refocusGraph(),
            .tab_tree => self.setTab(.tree),
            .tab_graph => self.setTab(.graph),
            .tab_detail => self.setTab(.detail),
        }
    }

    fn setTab(self: *App, tab: Tab) void {
        if (!tab.implemented()) {
            self.status = "that view is not built yet";
            self.dirty = true;
            return;
        }
        if (self.tab == tab) return;

        self.tab = tab;
        self.detail_offset = 0;
        self.dirty = true;

        if (tab == .graph) {
            // The graph is always about the path the tree had selected, so
            // entering it re-centres rather than resuming wherever it was.
            self.graph_focus = self.selectedPath();
            self.rebuildLayout() catch {};
        }
    }

    pub fn selectedPath(self: *const App) ?PathId {
        if (self.rowCount() == 0) return null;
        return self.tree.row(self.selected).id;
    }

    fn copySelectedPath(self: *App) void {
        const id = self.selectedPath() orelse return;
        const path = self.store.get(id).path;

        const sequence = inspector_mod.clipboardSequence(&self.clipboard, path) catch {
            self.status = "path too long to copy";
            self.dirty = true;
            return;
        };

        self.clipboard_len = sequence.len;

        // The terminal never replies to OSC 52, so this reports what was
        // asked for, not what happened. Terminals that refuse are silent.
        self.status = "store path sent to the clipboard";
        self.dirty = true;
    }

    /// Open a closed node, or step into an already-open one. The same
    /// behaviour a file browser has, so the key does something useful either
    /// way rather than nothing on the second press.
    fn openOrDescend(self: *App) !void {
        if (self.tab != .tree or self.rowCount() == 0) return;

        const row = self.tree.row(self.selected);
        if (row.expandable and !row.expanded) {
            try self.tree.expand(row.node);
            try self.tree.rebuild();
            self.dirty = true;
            return;
        }
        if (row.expanded) self.moveBy(1);
    }

    /// Close an open node, or step out to the parent of a closed one.
    fn closeOrAscend(self: *App) void {
        if (self.tab != .tree or self.rowCount() == 0) return;

        const row = self.tree.row(self.selected);
        if (row.expanded) {
            self.tree.collapse(row.node);
            self.tree.rebuild() catch return;
            self.dirty = true;
            return;
        }

        const parent = self.tree.parentOf(row.node) orelse return;
        const index = self.tree.indexOfNode(parent) orelse return;
        self.moveTo(index);
    }

    fn toggleSelected(self: *App) !void {
        if (self.tab != .tree or self.rowCount() == 0) return;

        const row = self.tree.row(self.selected);
        if (!row.expandable) return;

        try self.tree.toggle(row.node);
        try self.tree.rebuild();
        self.dirty = true;
    }

    fn rowCount(self: *const App) usize {
        return self.tree.rowCount();
    }

    // --- graph view ---------------------------------------------------

    /// Width of a node's label column, and of the gutter the edges route
    /// through. The gutter needs room for a vertical run plus a little
    /// horizontal on each side of it.
    const node_width = 20;
    const gutter_width = 6;
    const rank_stride = node_width + gutter_width;
    /// Blank rows between nodes, so edges have somewhere to turn.
    const slot_stride = 2;

    fn changeDepth(self: *App, delta: i16) !void {
        const wanted = std.math.clamp(
            @as(i32, self.graph_depth) + delta,
            graph_view.min_depth,
            graph_view.max_depth,
        );
        if (wanted == self.graph_depth) return;

        self.graph_depth = @intCast(wanted);
        try self.rebuildLayout();
        self.dirty = true;
    }

    fn reverseDirection(self: *App) !void {
        self.graph_direction = switch (self.graph_direction) {
            .forward => .reverse,
            .reverse => .forward,
        };
        self.status = switch (self.graph_direction) {
            .forward => "following references",
            .reverse => "following referrers",
        };
        try self.rebuildLayout();
        self.dirty = true;
    }

    /// Walks the graph by making the selected node the new centre, which is
    /// the only way to get further than `depth` hops from where you started.
    fn refocusGraph(self: *App) !void {
        const layout = self.layout orelse return;
        if (self.graph_selected >= layout.nodes.len) return;

        const id = layout.nodes[self.graph_selected].id;
        if (self.graph_focus != null and self.graph_focus.? == id) return;

        self.graph_focus = id;
        try self.rebuildLayout();
        self.dirty = true;
    }

    /// How many nodes a rank can show at the current window height.
    fn perRank(self: *const App) usize {
        const height = self.listHeight();
        if (height < slot_stride) return 1;
        return @max(1, height / slot_stride);
    }

    fn rebuildLayout(self: *App) !void {
        if (self.layout) |*l| {
            l.deinit();
            self.layout = null;
        }

        const focus = self.graph_focus orelse self.selectedPath() orelse return;
        self.graph_focus = focus;

        self.layout = graph_view.Layout.compute(
            self.gpa,
            self.store,
            self.graph,
            focus,
            self.graph_direction,
            self.graph_depth,
            self.perRank(),
        ) catch null;

        // Keep the cursor on the focus after a rebuild, since that is the
        // node the new picture is about.
        self.graph_selected = if (self.layout) |l| l.indexOf(focus) orelse 0 else 0;
    }

    fn moveGraphSelection(self: *App, delta: isize) void {
        const layout = self.layout orelse return;
        if (layout.nodes.len == 0) return;

        const last: isize = @intCast(layout.nodes.len - 1);
        const target = std.math.clamp(
            @as(isize, @intCast(self.graph_selected)) + delta,
            0,
            last,
        );
        const next: usize = @intCast(target);
        if (next == self.graph_selected) return;

        self.graph_selected = next;
        self.dirty = true;
    }

    /// In the detail view the arrows scroll the reference lists; in the tree
    /// they move the selection.
    fn moveBy(self: *App, delta: isize) void {
        if (self.tab == .graph) return self.moveGraphSelection(delta);

        if (self.tab == .detail) {
            const longest = self.detailListLength();
            if (longest == 0) return;

            const last: isize = @intCast(longest - 1);
            const target = std.math.clamp(
                @as(isize, @intCast(self.detail_offset)) + delta,
                0,
                last,
            );
            const next: usize = @intCast(target);
            if (next == self.detail_offset) return;

            self.detail_offset = next;
            self.dirty = true;
            return;
        }

        if (self.rowCount() == 0) return;

        const last: isize = @intCast(self.rowCount() - 1);
        const target = std.math.clamp(@as(isize, @intCast(self.selected)) + delta, 0, last);
        self.moveTo(@intCast(target));
    }

    fn moveTo(self: *App, index: usize) void {
        if (self.tab == .detail) {
            const longest = self.detailListLength();
            const target = @min(index, longest -| 1);
            if (target == self.detail_offset) return;
            self.detail_offset = target;
            self.dirty = true;
            return;
        }

        if (self.rowCount() == 0) return;

        const target = @min(index, self.rowCount() - 1);
        if (target == self.selected) return;

        self.selected = target;
        self.refreshSelection();
        self.dirty = true;
    }

    fn detailListLength(self: *const App) usize {
        const d = self.details orelse return 0;
        return @max(d.references.len, d.referrers.len);
    }

    /// Recomputes everything the inspector shows. A traversal and two sorts
    /// per keystroke, which at a few thousand nodes is well under a
    /// millisecond; if the whole store ever makes this noticeable it moves to
    /// the worker thread rather than getting cached, since the answer depends
    /// only on the selection.
    fn refreshSelection(self: *App) void {
        if (self.details) |*d| {
            d.deinit();
            self.details = null;
        }
        self.detail_offset = 0;

        const id = self.selectedPath() orelse return;
        self.details = Details.compute(self.gpa, self.store, self.graph, id) catch null;
    }

    /// Rows available to the body, between the header and the footer.
    fn listHeight(self: *const App) usize {
        const chrome = header_rows + footer_rows;
        if (self.renderer.rows <= chrome) return 0;
        return self.renderer.rows - chrome;
    }

    /// Where the tree stops and the inspector starts. Below a threshold there
    /// is no room for two panels, so the tree takes the whole width and the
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

        // Clamped here rather than on every key, because a resize can leave
        // the selection past the end without any key being pressed.
        if (self.rowCount() > 0 and self.selected >= self.rowCount()) {
            self.selected = self.rowCount() - 1;
        }

        self.drawHeader();

        switch (self.tab) {
            .graph => self.drawGraph(),
            .tree => {
                self.scrollToSelection();
                const split = self.splitColumn();
                self.drawTree(if (split) |s| s else r.cols);
                if (split) |s| {
                    self.drawDivider(s);
                    self.drawPanel(s + 2);
                }
            },
            .detail => self.drawDetail(),
        }

        self.drawFooter();
        if (self.help_open) self.drawHelp();
    }

    fn drawHeader(self: *App) void {
        const r = &self.renderer;

        var col = r.text(0, 0, "nixwalk", self.theme.title);
        _ = r.text(0, col + 1, version, self.theme.dim);

        self.drawTabs();

        var buf: [160]u8 = undefined;
        const subtitle = std.fmt.bufPrint(&buf, "{s} — {d} paths, {f}", .{
            self.scope_label,
            self.scope_paths,
            Bytes{ .value = self.scope_bytes },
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
            else if (tab.implemented())
                self.theme.dim
            else
                // Dim rather than hidden, so the shape of the program is
                // visible and the gaps are obvious.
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

    /// Size gutter, right-aligned, so a column of numbers reads as a column.
    const gutter = 12;

    fn drawTree(self: *App, width: u16) void {
        const r = &self.renderer;
        const height = self.listHeight();

        var i: usize = 0;
        while (i < height and self.offset + i < self.rowCount()) : (i += 1) {
            const index = self.offset + i;
            const screen_row: u16 = @intCast(header_rows + i);
            const node = self.tree.row(index);
            const p = self.store.get(node.id);
            const is_selected = index == self.selected;
            const style = if (is_selected) self.theme.selected else self.theme.text;

            self.drawSize(screen_row, p.nar_size, is_selected);

            const name_col = self.drawBranch(screen_row, node, is_selected);
            _ = r.text(screen_row, name_col, p.name, style);

            if (node.repeat) {
                // Already drawn somewhere above. The marker is the point of
                // the tree view: it says this library is shared, not that the
                // row is a duplicate to be ignored.
                const after = name_col + @as(u16, @intCast(p.name.len));
                _ = r.text(screen_row, after + 1, "↻", if (is_selected)
                    style
                else
                    self.theme.accent);
            }

            if (is_selected) {
                // Redrawn after the fill, so the glyphs keep their shape
                // while the whole row takes the selection background.
                r.fill(screen_row, 0, width, style);
            }
        }
    }

    fn drawSize(self: *App, screen_row: u16, value: u64, is_selected: bool) void {
        var buf: [16]u8 = undefined;
        const size = std.fmt.bufPrint(&buf, "{f}", .{Bytes{ .value = value }}) catch return;
        if (size.len >= gutter) return;

        _ = self.renderer.text(
            screen_row,
            @intCast(gutter - size.len),
            size,
            if (is_selected) self.theme.selected else self.theme.number,
        );
    }

    /// Draws the guides and the branch glyph, and returns the column the name
    /// starts at.
    fn drawBranch(self: *App, screen_row: u16, node: tree_mod.Row, is_selected: bool) u16 {
        const r = &self.renderer;
        const line_style = if (is_selected) self.theme.selected else self.theme.separator;
        const marker_style = if (is_selected) self.theme.selected else self.theme.accent;

        var col: u16 = gutter + 2;

        // Ancestor columns: a vertical line where that ancestor still has
        // siblings below it, blank where it was the last one.
        var depth: u16 = 0;
        while (depth + 1 < node.depth) : (depth += 1) {
            const clear = depth < tree_mod.max_guide_depth and
                (node.guides >> @intCast(depth)) & 1 != 0;
            if (!clear) _ = r.text(screen_row, col, "│", line_style);
            col += indent_width;
        }

        if (node.depth > 0) {
            _ = r.text(screen_row, col, if (node.last_sibling) "└─" else "├─", line_style);
            col += indent_width;
        }

        const marker = if (!node.expandable)
            "  "
        else if (node.expanded)
            "▼ "
        else
            "▶ ";
        _ = r.text(screen_row, col, marker, marker_style);

        return col + 2;
    }

    /// The panel beside the tree: the same facts as the detail tab, as many
    /// as fit.
    fn drawPanel(self: *App, col: u16) void {
        const r = &self.renderer;
        const id = self.selectedPath() orelse return;
        if (col >= r.cols) return;

        const p = self.store.get(id);
        const width = r.cols - col;

        var row: u16 = header_rows;
        _ = r.text(row, col, p.name, self.theme.title);
        row += 2;

        var buf: [160]u8 = undefined;
        row = self.field(row, col, width, "Store path", p.path);
        row = self.field(row, col, width, "NAR size", std.fmt.bufPrint(&buf, "{f}", .{
            Bytes{ .value = p.nar_size },
        }) catch "?");

        if (self.details) |d| {
            var closure_buf: [64]u8 = undefined;
            const closure = std.fmt.bufPrint(&closure_buf, "{f} over {d} paths", .{
                Bytes{ .value = d.closure_bytes },
                d.closure_paths,
            }) catch "?";
            row = self.field(row, col, width, "Closure", closure);

            row = self.field(row, col, width, "References", std.fmt.bufPrint(&buf, "{d}", .{
                d.references.len,
            }) catch "?");

            // Referrers are counted within what was loaded. Saying so is the
            // difference between a fact and a wrong number: in closure scope
            // this is not the store-wide count.
            row = self.field(row, col, width, "Referrers", std.fmt.bufPrint(
                &buf,
                "{d} (in scope)",
                .{d.referrers.len},
            ) catch "?");

            row = self.field(row, col, width, "Kind", d.kind.label());
        }

        if (p.deriver) |deriver| {
            row = self.field(row, col, width, "Deriver", basename(deriver));
        }
    }

    fn drawGraph(self: *App) void {
        const r = &self.renderer;

        const layout = self.layout orelse {
            _ = r.text(header_rows, 0, "nothing selected", self.theme.dim);
            return;
        };

        // Edges first, so a label always wins the cell it shares with a line.
        for (layout.edges) |edge| self.drawGraphEdge(layout, edge);

        for (layout.nodes, 0..) |node, i| {
            const origin = self.nodeOrigin(node);
            if (origin.row + footer_rows >= r.rows or origin.col >= r.cols) continue;

            const p = self.store.get(node.id);
            const is_focus = node.id == layout.focus;
            const is_selected = i == self.graph_selected;

            const style = if (is_selected)
                self.theme.selected
            else if (is_focus)
                self.theme.title
            else
                self.theme.text;

            const width = @min(node_width, r.cols - origin.col);
            r.fill(origin.row, origin.col, origin.col + width, style);

            // Clipped to the column, not to the screen. A name wider than
            // the column would otherwise run across the gutter and land on
            // top of the next rank — nixos-system's name is 43 characters.
            const room = width -| 1;
            _ = r.text(origin.row, origin.col, p.name[0..@min(p.name.len, room)], style);
        }

        self.drawGraphLegend(layout);
    }

    const Origin = struct { row: u16, col: u16 };

    fn nodeOrigin(self: *const App, node: graph_view.Node) Origin {
        _ = self;
        return .{
            .row = header_rows + node.slot * slot_stride,
            .col = node.rank * rank_stride,
        };
    }

    /// Orthogonal routing: out of the source's right edge, along to the
    /// middle of the gutter, down or up to the target's row, then in to its
    /// left edge. Simple enough to be obviously correct, and the gutter gives
    /// the vertical run somewhere to live.
    fn drawGraphEdge(self: *App, layout: graph_view.Layout, edge: graph_view.Edge) void {
        const r = &self.renderer;

        const from = self.nodeOrigin(layout.nodes[edge.from]);
        const to = self.nodeOrigin(layout.nodes[edge.to]);

        const start_col = from.col + node_width;
        const end_col = to.col;
        if (end_col <= start_col or end_col > r.cols) return;
        if (from.row + footer_rows >= r.rows or to.row + footer_rows >= r.rows) return;

        const turn = start_col + (end_col - start_col) / 2;

        const horizontal = line_left | line_right;

        var col = start_col;
        while (col < turn) : (col += 1) self.addLine(from.row, col, horizontal);

        col = turn + 1;
        while (col < end_col) : (col += 1) self.addLine(to.row, col, horizontal);

        if (from.row == to.row) {
            self.addLine(from.row, turn, horizontal);
            return;
        }

        const top = @min(from.row, to.row);
        const bottom = @max(from.row, to.row);

        var row = top + 1;
        while (row < bottom) : (row += 1) self.addLine(row, turn, line_up | line_down);

        // The corners: each end joins its horizontal run to the vertical.
        const from_turn: u4 = if (from.row == top) line_down else line_up;
        const to_turn: u4 = if (to.row == top) line_down else line_up;
        self.addLine(from.row, turn, line_left | from_turn);
        self.addLine(to.row, turn, line_right | to_turn);
    }

    const line_up: u4 = 1;
    const line_down: u4 = 2;
    const line_left: u4 = 4;
    const line_right: u4 = 8;

    /// Adds line segments to a cell, merging with whatever is already there.
    /// Two edges crossing in the gutter produce a junction rather than one
    /// overwriting the other.
    fn addLine(self: *App, row: u16, col: u16, directions: u4) void {
        const r = &self.renderer;
        if (row >= r.rows or col >= r.cols) return;

        const existing = r.back[@as(usize, row) * r.cols + col];
        const merged = directions | lineMask(existing.codepoint);

        r.put(row, col, .{
            .codepoint = lineGlyph(merged),
            .fg = self.theme.separator.fg,
            .bg = self.theme.separator.bg,
        });
    }

    fn drawGraphLegend(self: *App, layout: graph_view.Layout) void {
        const r = &self.renderer;
        if (r.rows < header_rows + 2) return;

        const row = r.rows - footer_rows;
        var buf: [160]u8 = undefined;

        const following = switch (layout.direction) {
            .forward => "references",
            .reverse => "referrers",
        };

        const dropped = layout.totalDropped();
        const text = std.fmt.bufPrint(
            &buf,
            "depth {d} · following {s} · {d} nodes{s}",
            .{ layout.depth, following, layout.nodes.len, "" },
        ) catch return;
        var col = r.text(row, 0, text, self.theme.dim);

        // What the picture is leaving out, said out loud. A graph that
        // silently drops nodes or edges is a graph you cannot trust.
        if (dropped > 0) {
            const note = std.fmt.bufPrint(&buf, " · {d} too many to draw", .{dropped}) catch return;
            col += r.text(row, col, note, self.theme.accent);
        }
        if (layout.undrawn_edges > 0) {
            const note = std.fmt.bufPrint(
                &buf,
                " · {d} edges not between ranks",
                .{layout.undrawn_edges},
            ) catch return;
            _ = r.text(row, col, note, self.theme.accent);
        }
    }

    /// Three columns: the facts, what points here, what this points at.
    fn drawDetail(self: *App) void {
        const r = &self.renderer;
        const id = self.selectedPath() orelse {
            _ = r.text(header_rows, 0, "nothing selected", self.theme.dim);
            return;
        };

        const p = self.store.get(id);
        _ = r.text(header_rows, 0, p.name, self.theme.title);

        // A third each, down to one column on a narrow window.
        const facts_width: u16 = @min(r.cols, 56);
        var row = self.drawDetailFacts(header_rows + 2, 0, facts_width, id);

        if (r.cols < facts_width + 24) return;

        const rest = r.cols - facts_width;
        const list_width = rest / 2;

        const d = self.details orelse return;
        _ = self.drawIdList(
            header_rows + 2,
            facts_width,
            list_width - 2,
            "Referrers",
            d.referrers,
            " (in scope)",
        );
        row = self.drawIdList(
            header_rows + 2,
            facts_width + list_width,
            list_width - 2,
            "References",
            d.references,
            "",
        );
    }

    fn drawDetailFacts(self: *App, start: u16, col: u16, width: u16, id: PathId) u16 {
        const p = self.store.get(id);
        var buf: [160]u8 = undefined;

        var row = self.field(start, col, width, "Store path", p.path);
        row = self.field(row, col, width, "Hash", p.hash());
        row = self.field(row, col, width, "NAR size", std.fmt.bufPrint(&buf, "{f}", .{
            Bytes{ .value = p.nar_size },
        }) catch "?");

        if (self.details) |d| {
            var closure_buf: [64]u8 = undefined;
            row = self.field(row, col, width, "Closure", std.fmt.bufPrint(
                &closure_buf,
                "{f} over {d} paths",
                .{ Bytes{ .value = d.closure_bytes }, d.closure_paths },
            ) catch "?");

            // Whether this path is itself heavy, or merely drags something
            // heavy along with it.
            row = self.field(row, col, width, "Own share", std.fmt.bufPrint(
                &buf,
                "{d:.0}% of its closure",
                .{d.selfShare(self.store) * 100},
            ) catch "?");

            row = self.field(row, col, width, "Kind", d.kind.label());
        }

        if (p.deriver) |deriver| {
            row = self.field(row, col, width, "Deriver", basename(deriver));
        }

        return row;
    }

    /// One titled column of path names, scrolled by `detail_offset`.
    fn drawIdList(
        self: *App,
        start: u16,
        col: u16,
        width: u16,
        title: []const u8,
        ids: []const PathId,
        qualifier: []const u8,
    ) u16 {
        const r = &self.renderer;
        if (col >= r.cols or width == 0) return start;

        var buf: [64]u8 = undefined;
        const heading = std.fmt.bufPrint(&buf, "{s} ({d}){s}", .{
            title,
            ids.len,
            qualifier,
        }) catch title;
        _ = r.text(start, col, heading, self.theme.dim);

        var row = start + 1;
        var i = self.detail_offset;
        while (i < ids.len) : (i += 1) {
            if (row + footer_rows >= r.rows) {
                // Say how much was cut rather than stopping silently.
                var more: [32]u8 = undefined;
                const note = std.fmt.bufPrint(&more, "… {d} more", .{ids.len - i}) catch break;
                _ = r.text(row, col, note, self.theme.dim);
                row += 1;
                break;
            }

            const name = self.store.get(ids[i]).name;
            const take = @min(name.len, width);
            _ = r.text(row, col, name[0..take], self.theme.text);
            row += 1;
        }

        if (ids.len == 0) {
            _ = r.text(row, col, "none", self.theme.inactive);
            row += 1;
        }

        return row;
    }

    /// One "label  value" line, wrapped onto continuation lines when the value
    /// is longer than the panel. Returns the next free row.
    fn field(self: *App, row: u16, col: u16, width: u16, label: []const u8, value: []const u8) u16 {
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

        // Built from the binding table rather than written out here, so the
        // hint cannot advertise a key that no longer exists.
        var key_buf: [256]u8 = undefined;
        const keys = keymap.footer(self.tab, &key_buf);
        _ = r.text(row, 0, keys, self.theme.dim);

        // Columns, not bytes. The hint is full of arrows, which are three
        // bytes each and one column each, so measuring it in bytes makes it
        // look wider than it is and pushes the right-hand text off.
        const used = columns(keys);

        // The status line wins the right-hand side when there is one, since
        // it is about something the user just did.
        if (self.status) |message| {
            self.drawRightOfFooter(row, used, message);
            return;
        }

        if (self.store.unresolved_references > 0) {
            var buf: [64]u8 = undefined;
            const warning = std.fmt.bufPrint(&buf, "{d} unresolved references", .{
                self.store.unresolved_references,
            }) catch return;
            self.drawRightOfFooter(row, used, warning);
        }
    }

    fn drawRightOfFooter(self: *App, row: u16, used: u16, text: []const u8) void {
        const r = &self.renderer;
        const width = columns(text);
        if (used + width + 2 > r.cols) return;
        _ = r.text(row, r.cols - width, text, self.theme.accent);
    }

    /// A box over the frame listing every binding that does something here,
    /// read from the same table the keys are dispatched through.
    fn drawHelp(self: *App) void {
        const r = &self.renderer;

        var rows: u16 = 2;
        var widest_keys: u16 = 0;
        var widest_label: u16 = 0;

        for (keymap.bindings) |binding| {
            if (!binding.appliesTo(self.tab)) continue;
            rows += 1;

            var buf: [64]u8 = undefined;
            widest_keys = @max(widest_keys, @as(u16, @intCast(keymap.keyNames(binding, &buf).len)));
            widest_label = @max(widest_label, @as(u16, @intCast(binding.label.len)));
        }

        const inner_width = widest_keys + 3 + widest_label;
        const box_width = inner_width + 4;
        const box_height = rows + 2;

        // A help box that does not fit would cover the thing it is helping
        // with. Better to say nothing than to draw over the screen.
        if (box_width > r.cols or box_height > r.rows) return;

        const left = (r.cols - box_width) / 2;
        const top = (r.rows - box_height) / 2;

        self.drawBox(left, top, box_width, box_height);

        var row = top + 1;
        _ = r.text(row, left + 2, "Keys", self.theme.title);
        row += 2;

        for (keymap.bindings) |binding| {
            if (!binding.appliesTo(self.tab)) continue;

            var buf: [64]u8 = undefined;
            _ = r.text(row, left + 2, keymap.keyNames(binding, &buf), self.theme.accent);
            _ = r.text(row, left + 2 + widest_keys + 3, binding.label, self.theme.text);
            row += 1;
        }
    }

    fn drawBox(self: *App, left: u16, top: u16, width: u16, height: u16) void {
        const r = &self.renderer;
        const edge = self.theme.separator;

        var row = top;
        while (row < top + height) : (row += 1) {
            var col = left;
            while (col < left + width) : (col += 1) {
                const vertical = col == left or col == left + width - 1;
                const horizontal = row == top or row == top + height - 1;

                // Every cell is written, interior included. Restyling would
                // leave whatever was underneath showing through — the tree's
                // divider was doing exactly that, drawing a line down the
                // middle of the help box.
                const glyph: u21 = if (horizontal and vertical) corner: {
                    if (row == top and col == left) break :corner '┌';
                    if (row == top) break :corner '┐';
                    if (col == left) break :corner '└';
                    break :corner '┘';
                } else if (horizontal) '─' else if (vertical) '│' else ' ';

                const style = if (vertical or horizontal) edge else self.theme.text;
                r.put(row, col, .{ .codepoint = glyph, .fg = style.fg, .bg = style.bg });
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

/// Box-drawing as a set of directions, so two lines meeting in one cell make
/// a junction instead of one replacing the other. Bits are up, down, left,
/// right.
fn lineGlyph(mask: u4) u21 {
    return switch (mask) {
        0 => ' ',
        1, 2, 3 => '│',
        4, 8, 12 => '─',
        6 => '┐',
        5 => '┘',
        10 => '┌',
        9 => '└',
        7 => '┤',
        11 => '├',
        13 => '┴',
        14 => '┬',
        15 => '┼',
    };
}

fn lineMask(glyph: u21) u4 {
    return switch (glyph) {
        '│' => 3,
        '─' => 12,
        '┐' => 6,
        '┘' => 5,
        '┌' => 10,
        '└' => 9,
        '┤' => 7,
        '├' => 11,
        '┴' => 13,
        '┬' => 14,
        '┼' => 15,
        // Anything else is not a line, so there is nothing to merge with.
        else => 0,
    };
}

/// Columns a string occupies, which is its codepoint count — the renderer
/// gives every codepoint one cell. Not its byte length, and not yet its true
/// display width, since wide characters are still out of scope.
fn columns(text: []const u8) u16 {
    var view = std.unicode.Utf8View.init(text) catch return @intCast(text.len);
    var it = view.iterator();

    var count: u16 = 0;
    while (it.nextCodepoint()) |_| count += 1;
    return count;
}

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

/// root -> {big, small}; both -> shared. The shape that makes the repeat
/// marker and per-occurrence expansion observable.
const test_json =
    \\{
    \\  "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-root-1.0": {
    \\    "narSize": 10,
    \\    "references": [
    \\      "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-big-1.0",
    \\      "/nix/store/cccccccccccccccccccccccccccccccc-small-1.0"
    \\    ]
    \\  },
    \\  "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-big-1.0": {
    \\    "narSize": 500,
    \\    "references": ["/nix/store/dddddddddddddddddddddddddddddddd-shared-1.0"]
    \\  },
    \\  "/nix/store/cccccccccccccccccccccccccccccccc-small-1.0": {
    \\    "narSize": 100,
    \\    "references": ["/nix/store/dddddddddddddddddddddddddddddddd-shared-1.0"]
    \\  },
    \\  "/nix/store/dddddddddddddddddddddddddddddddd-shared-1.0": {"narSize": 1, "references": []},
    \\  "/nix/store/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-root-1.0.drv": {"narSize": 999, "references": []}
    \\}
;

/// Builds an App with no terminal attached. The tty pointer is never
/// dereferenced by these tests, which only exercise state and layout.
const Fixture = struct {
    store: Store,
    graph: Graph,
    app: App,

    fn init(cols: u16, rows: u16, json: []const u8) !*Fixture {
        return initThemed(cols, rows, json, true);
    }

    fn initThemed(cols: u16, rows: u16, json: []const u8, color: bool) !*Fixture {
        const gpa = testing.allocator;
        const f = try gpa.create(Fixture);
        errdefer gpa.destroy(f);

        const owned = try gpa.dupe(u8, json);
        f.store = try Store.parse(gpa, owned);
        f.graph = try Graph.init(gpa, &f.store);

        var paths: usize = 0;
        var bytes: u64 = 0;
        for (f.store.paths) |p| {
            if (p.isDerivation()) continue;
            paths += 1;
            bytes += p.nar_size;
        }

        f.app = .{
            .gpa = gpa,
            .tty = undefined,
            .renderer = try Renderer.init(gpa, cols, rows),
            .winch = .{ .fd = -1, .previous_mask = posix.sigemptyset() },
            .theme = Theme.forTerminal(color),
            .store = &f.store,
            .graph = &f.graph,
            .tree = try Tree.init(gpa, &f.store, &f.graph),
            .scope_label = "/run/current-system",
            .scope_paths = paths,
            .scope_bytes = bytes,
        };
        f.app.refreshSelection();
        return f;
    }

    fn deinit(self: *Fixture) void {
        const gpa = testing.allocator;
        if (self.app.layout) |*l| l.deinit();
        if (self.app.details) |*d| d.deinit();
        self.app.tree.deinit();
        self.app.renderer.deinit();
        self.graph.deinit();
        self.store.deinit();
        gpa.destroy(self);
    }

    fn selectedName(self: *const Fixture) []const u8 {
        return self.store.get(self.app.tree.row(self.app.selected).id).name;
    }
};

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

/// True when any row of the frame contains `needle`.
fn screenContains(app: *const App, needle: []const u8) bool {
    var buf: [1024]u8 = undefined;
    var row: u16 = 0;
    while (row < app.renderer.rows) : (row += 1) {
        if (std.mem.indexOf(u8, rowText(app, row, &buf), needle) != null) return true;
    }
    return false;
}

test "the first frame shows the root opened" {
    const f = try Fixture.init(100, 20, test_json);
    defer f.deinit();

    try testing.expectEqual(@as(usize, 3), f.app.rowCount());
    try testing.expectEqualStrings("root-1.0", f.selectedName());
}

test "right opens, then steps into the subtree" {
    const f = try Fixture.init(100, 20, test_json);
    defer f.deinit();

    f.app.moveTo(1);
    try testing.expectEqualStrings("big-1.0", f.selectedName());

    try f.app.handleKey(.right);
    try testing.expectEqual(@as(usize, 4), f.app.rowCount());
    try testing.expectEqualStrings("big-1.0", f.selectedName());

    try f.app.handleKey(.right);
    try testing.expectEqualStrings("shared-1.0", f.selectedName());
}

test "left closes, then steps out to the parent" {
    const f = try Fixture.init(100, 20, test_json);
    defer f.deinit();

    f.app.moveTo(1);
    try f.app.handleKey(.right);
    try f.app.handleKey(.right);
    try testing.expectEqualStrings("shared-1.0", f.selectedName());

    try f.app.handleKey(.left);
    try testing.expectEqualStrings("big-1.0", f.selectedName());

    try f.app.handleKey(.left);
    try testing.expectEqual(@as(usize, 3), f.app.rowCount());

    try f.app.handleKey(.left);
    try testing.expectEqualStrings("root-1.0", f.selectedName());
}

test "enter toggles" {
    const f = try Fixture.init(100, 20, test_json);
    defer f.deinit();

    f.app.moveTo(1);
    try f.app.handleKey(.enter);
    try testing.expectEqual(@as(usize, 4), f.app.rowCount());

    try f.app.handleKey(.enter);
    try testing.expectEqual(@as(usize, 3), f.app.rowCount());
}

test "the branch glyphs describe the shape" {
    const f = try Fixture.init(100, 20, test_json);
    defer f.deinit();

    f.app.moveTo(1);
    try f.app.handleKey(.right);
    f.app.draw();

    var buf: [512]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, rowText(&f.app, 3, &buf), "▼ root-1.0") != null);
    try testing.expect(std.mem.indexOf(u8, rowText(&f.app, 4, &buf), "├─ ▼ big-1.0") != null);
    try testing.expect(std.mem.indexOf(u8, rowText(&f.app, 5, &buf), "│  └─   shared-1.0") != null);
    try testing.expect(std.mem.indexOf(u8, rowText(&f.app, 6, &buf), "└─ ▶ small-1.0") != null);
}

test "a shared path is marked the second time it appears" {
    const f = try Fixture.init(100, 20, test_json);
    defer f.deinit();

    f.app.moveTo(1);
    try f.app.handleKey(.right);
    f.app.moveTo(3);
    try f.app.handleKey(.right);
    f.app.draw();

    var buf: [512]u8 = undefined;
    const first = rowText(&f.app, 5, &buf);
    try testing.expect(std.mem.indexOf(u8, first, "shared-1.0") != null);
    try testing.expect(std.mem.indexOf(u8, first, "↻") == null);

    var buf2: [512]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, rowText(&f.app, 7, &buf2), "shared-1.0 ↻") != null);
}

test "movement and quit" {
    const f = try Fixture.init(100, 20, test_json);
    defer f.deinit();

    try f.app.handleKey(.{ .char = 'j' });
    try testing.expectEqual(@as(usize, 1), f.app.selected);
    try f.app.handleKey(.{ .char = 'G' });
    try testing.expectEqual(@as(usize, 2), f.app.selected);
    try f.app.handleKey(.{ .char = 'g' });
    try testing.expectEqual(@as(usize, 0), f.app.selected);

    try f.app.handleKey(.{ .char = 'q' });
    try testing.expect(f.app.quit);
}

test "the selection carries its details" {
    const f = try Fixture.init(100, 20, test_json);
    defer f.deinit();

    // root pulls in everything: 10 + 500 + 100 + 1.
    try testing.expectEqual(@as(usize, 4), f.app.details.?.closure_paths);
    try testing.expectEqual(@as(u64, 611), f.app.details.?.closure_bytes);
    try testing.expectEqual(@as(usize, 2), f.app.details.?.references.len);
    try testing.expectEqual(@as(usize, 0), f.app.details.?.referrers.len);

    f.app.moveTo(1);
    try testing.expectEqual(@as(usize, 2), f.app.details.?.closure_paths);
    try testing.expectEqual(@as(u64, 501), f.app.details.?.closure_bytes);
    try testing.expectEqual(@as(usize, 1), f.app.details.?.referrers.len);
}

test "the detail tab shows the facts and both reference lists" {
    const f = try Fixture.init(120, 24, test_json);
    defer f.deinit();

    // Select big, which has one referrer and one reference.
    f.app.moveTo(1);
    try f.app.handleKey(.{ .char = '3' });
    try testing.expectEqual(Tab.detail, f.app.tab);

    f.app.draw();

    try testing.expect(screenContains(&f.app, "big-1.0"));
    try testing.expect(screenContains(&f.app, "Hash"));
    try testing.expect(screenContains(&f.app, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"));
    try testing.expect(screenContains(&f.app, "Own share"));
    try testing.expect(screenContains(&f.app, "Kind"));
    try testing.expect(screenContains(&f.app, "Referrers (1) (in scope)"));
    try testing.expect(screenContains(&f.app, "References (1)"));
    try testing.expect(screenContains(&f.app, "root-1.0"));
    try testing.expect(screenContains(&f.app, "shared-1.0"));
}

test "an empty reference list says none rather than nothing" {
    const f = try Fixture.init(120, 24, test_json);
    defer f.deinit();

    // root has no referrers.
    try f.app.handleKey(.{ .char = '3' });
    f.app.draw();

    try testing.expect(screenContains(&f.app, "Referrers (0) (in scope)"));
    try testing.expect(screenContains(&f.app, "none"));
}

test "every tab is reachable now" {
    const f = try Fixture.init(100, 20, test_json);
    defer f.deinit();

    try f.app.handleKey(.{ .char = '2' });
    try testing.expectEqual(Tab.graph, f.app.tab);
    try testing.expect(f.app.status == null);

    try f.app.handleKey(.{ .char = '1' });
    try testing.expectEqual(Tab.tree, f.app.tab);

    try f.app.handleKey(.{ .char = '3' });
    try testing.expectEqual(Tab.detail, f.app.tab);
}

test "the status clears on the next keystroke" {
    const f = try Fixture.init(100, 20, test_json);
    defer f.deinit();

    // Reversing the graph direction reports what it is now following.
    try f.app.handleKey(.{ .char = '2' });
    try f.app.handleKey(.{ .char = 'r' });
    try testing.expect(f.app.status != null);

    try f.app.handleKey(.down);
    try testing.expect(f.app.status == null);
}

test "y queues the selected store path for the clipboard" {
    const f = try Fixture.init(100, 20, test_json);
    defer f.deinit();

    try f.app.handleKey(.{ .char = 'y' });

    const queued = f.app.clipboard[0..f.app.clipboard_len];
    try testing.expect(std.mem.startsWith(u8, queued, "\x1b]52;c;"));
    try testing.expect(std.mem.endsWith(u8, queued, "\x1b\\"));
    try testing.expect(f.app.status != null);

    // Decodes back to the path that was selected, not to its name.
    const body = queued["\x1b]52;c;".len .. queued.len - 2];
    var decoded: [256]u8 = undefined;
    const decoder = std.base64.standard.Decoder;
    const len = try decoder.calcSizeForSlice(body);
    try decoder.decode(decoded[0..len], body);
    try testing.expectEqualStrings(
        "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-root-1.0",
        decoded[0..len],
    );
}

test "y on an empty store does nothing" {
    const f = try Fixture.init(100, 20, "{}");
    defer f.deinit();

    try f.app.handleKey(.{ .char = 'y' });
    try testing.expectEqual(@as(usize, 0), f.app.clipboard_len);
}

test "arrows scroll the lists in the detail tab instead of moving the tree" {
    const f = try Fixture.init(120, 24, test_json);
    defer f.deinit();

    try f.app.handleKey(.{ .char = '3' });
    const before = f.app.selected;

    try f.app.handleKey(.down);
    try testing.expectEqual(before, f.app.selected);
    try testing.expectEqual(@as(usize, 1), f.app.detail_offset);

    try f.app.handleKey(.up);
    try testing.expectEqual(@as(usize, 0), f.app.detail_offset);
}

test "expansion keys do nothing outside the tree" {
    const f = try Fixture.init(120, 24, test_json);
    defer f.deinit();

    try f.app.handleKey(.{ .char = '3' });
    const rows = f.app.rowCount();

    try f.app.handleKey(.right);
    try f.app.handleKey(.enter);
    try testing.expectEqual(rows, f.app.rowCount());
}

test "switching tabs resets the list scroll" {
    const f = try Fixture.init(120, 24, test_json);
    defer f.deinit();

    try f.app.handleKey(.{ .char = '3' });
    try f.app.handleKey(.down);
    try testing.expectEqual(@as(usize, 1), f.app.detail_offset);

    try f.app.handleKey(.{ .char = '1' });
    try testing.expectEqual(@as(usize, 0), f.app.detail_offset);
}

test "the tab bar fits instead of being clipped at the right edge" {
    const f = try Fixture.init(120, 20, test_json);
    defer f.deinit();

    f.app.draw();

    var buf: [512]u8 = undefined;
    const header = rowText(&f.app, 0, &buf);

    try testing.expect(std.mem.indexOf(u8, header, "[1] Tree") != null);
    try testing.expect(std.mem.indexOf(u8, header, "[2] Graph") != null);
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

test "a narrow window drops the inspector rather than cramming it" {
    const wide = try Fixture.init(120, 20, test_json);
    defer wide.deinit();
    try testing.expect(wide.app.splitColumn() != null);

    const narrow = try Fixture.init(70, 20, test_json);
    defer narrow.deinit();
    try testing.expect(narrow.app.splitColumn() == null);
}

test "a narrow detail tab drops the lists rather than overlapping them" {
    const f = try Fixture.init(60, 24, test_json);
    defer f.deinit();

    try f.app.handleKey(.{ .char = '3' });
    f.app.draw();

    try testing.expect(screenContains(&f.app, "Store path"));
    try testing.expect(!screenContains(&f.app, "Referrers"));
}

test "drawing covers every cell so the panel has no seams" {
    const f = try Fixture.init(100, 20, test_json);
    defer f.deinit();

    for ([_]u21{ '1', '3' }) |tab| {
        try f.app.handleKey(.{ .char = tab });
        f.app.draw();

        const bg = f.app.theme.background;
        for (f.app.renderer.back) |cell| {
            const painted = renderer_mod.Color.eql(cell.bg, bg) or
                renderer_mod.Color.eql(cell.bg, f.app.theme.selected.bg);
            try testing.expect(painted);
        }
    }
}

test "the plain theme leaves the background to the terminal" {
    const f = try Fixture.initThemed(100, 20, test_json, false);
    defer f.deinit();

    f.app.draw();

    for (f.app.renderer.back) |cell| {
        try testing.expect(renderer_mod.Color.eql(cell.bg, .default));
    }
}

test "an empty store draws without a selection" {
    const f = try Fixture.init(100, 20, "{}");
    defer f.deinit();

    try testing.expectEqual(@as(usize, 0), f.app.rowCount());
    try f.app.handleKey(.down);
    try f.app.handleKey(.right);
    try f.app.handleKey(.left);
    try f.app.handleKey(.enter);
    f.app.draw();

    try f.app.handleKey(.{ .char = '3' });
    f.app.draw();
    try testing.expect(screenContains(&f.app, "nothing selected"));
}

test "a tiny window does not misbehave" {
    const f = try Fixture.init(10, 3, test_json);
    defer f.deinit();

    try testing.expectEqual(@as(usize, 0), f.app.listHeight());
    try f.app.handleKey(.end);
    f.app.draw();

    try f.app.handleKey(.{ .char = '3' });
    f.app.draw();
}

test "collapsing out from under the selection leaves it in range" {
    const f = try Fixture.init(100, 20, test_json);
    defer f.deinit();

    f.app.moveTo(1);
    try f.app.handleKey(.right);
    f.app.moveTo(3);
    try f.app.handleKey(.right);
    try testing.expectEqual(@as(usize, 5), f.app.rowCount());

    f.app.moveTo(4);
    f.app.moveTo(0);
    try f.app.handleKey(.left);
    try testing.expectEqual(@as(usize, 1), f.app.rowCount());

    f.app.draw();
    try testing.expect(f.app.selected < f.app.rowCount());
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

test "columns counts cells, not bytes" {
    try testing.expectEqual(@as(u16, 4), columns("Move"));
    // Each arrow is three bytes and one cell.
    try testing.expectEqual(@as(u16, 6), columns("↓ Move"));
    try testing.expectEqual(@as(u16, 1), columns("↻"));
}

test "the footer hint comes from the binding table" {
    const f = try Fixture.init(120, 24, test_json);
    defer f.deinit();

    f.app.draw();

    var buf: [512]u8 = undefined;
    const footer = rowText(&f.app, 23, &buf);
    try testing.expect(std.mem.indexOf(u8, footer, "↓ Move") != null);
    try testing.expect(std.mem.indexOf(u8, footer, "? Help") != null);
    try testing.expect(std.mem.indexOf(u8, footer, "q Quit") != null);

    // Switching tab switches the hint, without either being written out
    // beside the dispatch.
    try f.app.handleKey(.{ .char = '3' });
    f.app.draw();
    const detail = rowText(&f.app, 23, &buf);
    try testing.expect(std.mem.indexOf(u8, detail, "↓ Scroll") != null);
    try testing.expect(std.mem.indexOf(u8, detail, "1 Tree") != null);
    try testing.expect(std.mem.indexOf(u8, detail, "Open") == null);
}

test "the help overlay lists the bindings and any key dismisses it" {
    const f = try Fixture.init(100, 30, test_json);
    defer f.deinit();

    try f.app.handleKey(.{ .char = '?' });
    try testing.expect(f.app.help_open);

    f.app.draw();
    try testing.expect(screenContains(&f.app, "Keys"));
    try testing.expect(screenContains(&f.app, "↓ / j"));
    try testing.expect(screenContains(&f.app, "Copy path"));
    try testing.expect(screenContains(&f.app, "C-d"));

    // The next key closes it and does nothing else.
    const before = f.app.selected;
    try f.app.handleKey(.down);
    try testing.expect(!f.app.help_open);
    try testing.expectEqual(before, f.app.selected);
}

test "the help lists only what applies to the current tab" {
    const f = try Fixture.init(100, 30, test_json);
    defer f.deinit();

    try f.app.handleKey(.{ .char = '3' });
    try f.app.handleKey(.{ .char = '?' });
    f.app.draw();

    try testing.expect(screenContains(&f.app, "Keys"));
    try testing.expect(!screenContains(&f.app, "Toggle"));
}

test "a window too small for the help box leaves the frame alone" {
    const f = try Fixture.init(30, 10, test_json);
    defer f.deinit();

    try f.app.handleKey(.{ .char = '?' });
    f.app.draw();

    try testing.expect(!screenContains(&f.app, "Keys"));
}

test "the help box covers what is under it" {
    const f = try Fixture.init(110, 30, test_json);
    defer f.deinit();

    // The divider between tree and inspector runs down the middle, straight
    // through where the box lands.
    const divider = f.app.splitColumn().?;
    f.app.draw();
    try testing.expectEqual(
        @as(u21, '│'),
        f.app.renderer.back[@as(usize, 15) * 110 + divider].codepoint,
    );

    try f.app.handleKey(.{ .char = '?' });
    f.app.draw();

    // Inside the box, that column is now the box's own blank, not the
    // divider showing through.
    const covered = f.app.renderer.back[@as(usize, 15) * 110 + divider].codepoint;
    try testing.expect(covered != '│');
}

test "line glyphs round-trip through their direction mask" {
    const masks = [_]u4{ 0, 3, 12, 6, 5, 10, 9, 7, 11, 13, 14, 15 };
    for (masks) |mask| {
        try testing.expectEqual(mask, lineMask(lineGlyph(mask)));
    }

    // A single direction still draws a line, and reads back as the pair.
    try testing.expectEqual(@as(u21, '│'), lineGlyph(1));
    try testing.expectEqual(@as(u21, '─'), lineGlyph(8));

    // Anything that is not a line contributes nothing to a merge.
    try testing.expectEqual(@as(u4, 0), lineMask('x'));
    try testing.expectEqual(@as(u4, 0), lineMask(' '));
}

test "two lines crossing a cell make a junction" {
    const f = try Fixture.init(40, 10, test_json);
    defer f.deinit();

    f.app.addLine(5, 5, 12); // ─
    try testing.expectEqual(@as(u21, '─'), f.app.renderer.back[5 * 40 + 5].codepoint);

    f.app.addLine(5, 5, 3); // │ over the top
    try testing.expectEqual(@as(u21, '┼'), f.app.renderer.back[5 * 40 + 5].codepoint);
}

test "the graph tab centres on whatever the tree had selected" {
    const f = try Fixture.init(120, 24, test_json);
    defer f.deinit();

    f.app.moveTo(1);
    const selected = f.app.selectedPath().?;

    try f.app.handleKey(.{ .char = '2' });
    try testing.expectEqual(Tab.graph, f.app.tab);
    try testing.expectEqual(selected, f.app.graph_focus.?);
    try testing.expect(f.app.layout != null);
}

test "the graph draws the focus and its neighbours" {
    const f = try Fixture.init(120, 24, test_json);
    defer f.deinit();

    try f.app.handleKey(.{ .char = '2' });
    f.app.draw();

    // root at rank 0, its two children at rank 1, shared at rank 2.
    try testing.expect(screenContains(&f.app, "root-1.0"));
    try testing.expect(screenContains(&f.app, "big-1.0"));
    try testing.expect(screenContains(&f.app, "small-1.0"));
    try testing.expect(screenContains(&f.app, "shared-1.0"));

    // And says what it is showing.
    try testing.expect(screenContains(&f.app, "depth 2"));
    try testing.expect(screenContains(&f.app, "following references"));
}

test "edges are drawn between the ranks" {
    const f = try Fixture.init(120, 24, test_json);
    defer f.deinit();

    try f.app.handleKey(.{ .char = '2' });
    f.app.draw();

    // The gutter between rank 0 and rank 1 has to contain line glyphs.
    var found = false;
    var row: u16 = 0;
    while (row < 24) : (row += 1) {
        var col: u16 = App.node_width;
        while (col < App.node_width + App.gutter_width) : (col += 1) {
            if (lineMask(f.app.renderer.back[@as(usize, row) * 120 + col].codepoint) != 0) {
                found = true;
            }
        }
    }
    try testing.expect(found);
}

test "+ and - change the depth, within limits" {
    const f = try Fixture.init(120, 24, test_json);
    defer f.deinit();

    try f.app.handleKey(.{ .char = '2' });
    try testing.expectEqual(@as(u16, 2), f.app.graph_depth);

    try f.app.handleKey(.{ .char = '-' });
    try testing.expectEqual(@as(u16, 1), f.app.graph_depth);
    // shared is two hops away, so it drops out.
    f.app.draw();
    try testing.expect(!screenContains(&f.app, "shared-1.0"));

    // Clamped at the bottom.
    try f.app.handleKey(.{ .char = '-' });
    try testing.expectEqual(@as(u16, 1), f.app.graph_depth);

    var i: usize = 0;
    while (i < 10) : (i += 1) try f.app.handleKey(.{ .char = '+' });
    try testing.expectEqual(@as(u16, graph_view.max_depth), f.app.graph_depth);
}

test "r follows referrers instead, and says so" {
    const f = try Fixture.init(120, 24, test_json);
    defer f.deinit();

    // Focus on shared, which has two referrers and no references.
    f.app.moveTo(1);
    try f.app.handleKey(.right);
    f.app.moveTo(2);
    try testing.expectEqualStrings("shared-1.0", f.selectedName());

    try f.app.handleKey(.{ .char = '2' });
    f.app.draw();
    // Forwards there is nothing past shared.
    try testing.expect(!screenContains(&f.app, "big-1.0"));

    try f.app.handleKey(.{ .char = 'r' });
    f.app.draw();
    try testing.expect(screenContains(&f.app, "following referrers"));
    try testing.expect(screenContains(&f.app, "big-1.0"));
    try testing.expect(screenContains(&f.app, "small-1.0"));
}

test "Enter re-centres the graph on the selected node" {
    const f = try Fixture.init(120, 24, test_json);
    defer f.deinit();

    try f.app.handleKey(.{ .char = '2' });
    const started_on = f.app.graph_focus.?;

    try f.app.handleKey(.down);
    const moved_to = f.app.layout.?.nodes[f.app.graph_selected].id;
    try testing.expect(moved_to != started_on);

    try f.app.handleKey(.enter);
    try testing.expectEqual(moved_to, f.app.graph_focus.?);
    // The cursor follows the focus, since that is what the picture is about.
    try testing.expectEqual(moved_to, f.app.layout.?.nodes[f.app.graph_selected].id);
}

test "the graph says what it could not draw" {
    const f = try Fixture.init(120, 24, test_json);
    defer f.deinit();

    try f.app.handleKey(.{ .char = '2' });
    f.app.draw();

    // big->shared and small->shared both land inside rank 1 to rank 2, so
    // they are drawable; nothing should be reported here.
    try testing.expect(!screenContains(&f.app, "not between ranks"));

    // A one-deep view cuts the second rank off, and the edges with it.
    try f.app.handleKey(.{ .char = '-' });
    f.app.draw();
    try testing.expect(screenContains(&f.app, "depth 1"));
}

test "the graph tab with nothing selected says so" {
    const f = try Fixture.init(120, 24, "{}");
    defer f.deinit();

    try f.app.handleKey(.{ .char = '2' });
    f.app.draw();
    try testing.expect(screenContains(&f.app, "nothing selected"));
}

test "a tiny window does not break the graph" {
    const f = try Fixture.init(20, 6, test_json);
    defer f.deinit();

    try f.app.handleKey(.{ .char = '2' });
    f.app.draw();
    try f.app.handleKey(.{ .char = '+' });
    f.app.draw();
}

test "a long node name is clipped to its column, not to the screen" {
    const json =
        \\{
        \\  "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-a-name-far-too-long-to-fit-in-a-column-1.0": {
        \\    "narSize": 10,
        \\    "references": ["/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-child-1.0"]
        \\  },
        \\  "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-child-1.0": {"narSize": 1, "references": []}
        \\}
    ;

    const f = try Fixture.init(120, 24, json);
    defer f.deinit();

    try f.app.handleKey(.{ .char = '2' });
    f.app.draw();

    var buf: [512]u8 = undefined;
    const row = rowText(&f.app, App.header_rows, &buf);

    // The child is still where its own column puts it, rather than being
    // overwritten by the long name beside it.
    try testing.expect(std.mem.indexOf(u8, row, "child-1.0") != null);

    // Nothing of the long name reaches past its own column.
    const column_end = App.node_width;
    var col: u16 = column_end;
    while (col < column_end + App.gutter_width) : (col += 1) {
        const cell = f.app.renderer.back[@as(usize, App.header_rows) * 120 + col];
        const is_line_or_blank = lineMask(cell.codepoint) != 0 or cell.codepoint == ' ';
        try testing.expect(is_line_or_blank);
    }
}
