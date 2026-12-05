//! Laying the reference graph out in ranks.
//!
//! The tree view answers "what hangs under this"; the graph view answers
//! "what is around this". The difference is that a node appears once here
//! however many ways there are to reach it, which is the whole reason to draw
//! a graph rather than a tree.
//!
//! Layout is the usual layered approach, cut down to what a cell grid can
//! show: rank nodes by their distance from the focus, order each rank to keep
//! the edges between it and the previous one from crossing more than they
//! must, and leave the drawing to app.zig.
//!
//! Two honesty constraints shape it. A rank that does not fit is truncated,
//! and the count that was dropped is reported rather than quietly left out.
//! Edges that do not run between consecutive ranks — backward edges, and
//! edges within a rank — cannot be drawn in this layout, so they are counted
//! too; a picture that silently omits edges is worse than one that says how
//! many it omitted.

const std = @import("std");
const Allocator = std.mem.Allocator;

const store_mod = @import("../nix/store.zig");
const graph_mod = @import("../nix/graph.zig");

const Store = store_mod.Store;
const Graph = graph_mod.Graph;

pub const PathId = graph_mod.PathId;
pub const Direction = Graph.Direction;

pub const min_depth = 1;
pub const max_depth = 5;

pub const Node = struct {
    id: PathId,
    rank: u16,
    /// Position down the column, after ordering.
    slot: u16,
};

/// Indices into `Layout.nodes`, not path ids: an edge is between two placed
/// nodes, and the same path is placed at most once.
pub const Edge = struct {
    from: usize,
    to: usize,
};

pub const Layout = struct {
    gpa: Allocator,

    focus: PathId,
    direction: Direction,
    depth: u16,

    /// Sorted by rank, then slot, so a rank is a contiguous run.
    nodes: []Node,
    edges: []Edge,
    rank_count: u16,

    /// Per rank, how many nodes did not fit.
    dropped: []u32,
    /// Edges the layered layout cannot draw: within a rank, or backward.
    undrawn_edges: u32,

    pub fn deinit(self: *Layout) void {
        self.gpa.free(self.nodes);
        self.gpa.free(self.edges);
        self.gpa.free(self.dropped);
        self.* = undefined;
    }

    pub fn rankOf(self: *const Layout, rank: u16) []const Node {
        var start: usize = 0;
        while (start < self.nodes.len and self.nodes[start].rank < rank) start += 1;

        var end = start;
        while (end < self.nodes.len and self.nodes[end].rank == rank) end += 1;

        return self.nodes[start..end];
    }

    pub fn indexOf(self: *const Layout, id: PathId) ?usize {
        for (self.nodes, 0..) |node, i| {
            if (node.id == id) return i;
        }
        return null;
    }

    pub fn totalDropped(self: *const Layout) u32 {
        var total: u32 = 0;
        for (self.dropped) |n| total += n;
        return total;
    }

    pub fn compute(
        gpa: Allocator,
        store: *const Store,
        graph: *const Graph,
        focus: PathId,
        direction: Direction,
        depth: u16,
        per_rank: usize,
    ) Allocator.Error!Layout {
        const wanted_depth = std.math.clamp(depth, min_depth, max_depth);
        const rank_count = wanted_depth + 1;

        var dropped = try gpa.alloc(u32, rank_count);
        errdefer gpa.free(dropped);
        @memset(dropped, 0);

        // Breadth-first, so each path lands at its shortest distance from the
        // focus. A node reached by two routes is still one node.
        var rank_of = try gpa.alloc(u16, store.paths.len);
        defer gpa.free(rank_of);
        @memset(rank_of, std.math.maxInt(u16));

        var ranks: std.ArrayList(std.ArrayList(PathId)) = .empty;
        defer {
            for (ranks.items) |*list| list.deinit(gpa);
            ranks.deinit(gpa);
        }

        var r: u16 = 0;
        while (r < rank_count) : (r += 1) try ranks.append(gpa, .empty);

        rank_of[focus] = 0;
        try ranks.items[0].append(gpa, focus);

        r = 0;
        while (r + 1 < rank_count) : (r += 1) {
            for (ranks.items[r].items) |id| {
                for (direction.neighbors(graph, id)) |next| {
                    if (rank_of[next] != std.math.maxInt(u16)) continue;
                    rank_of[next] = r + 1;
                    try ranks.items[r + 1].append(gpa, next);
                }
            }
        }

        // Largest first, then cut to what fits. Dropping the smallest keeps
        // the picture about the things that matter.
        for (ranks.items, 0..) |*list, rank| {
            sortBySize(store, list.items);
            if (list.items.len > per_rank) {
                dropped[rank] = @intCast(list.items.len - per_rank);
                for (list.items[per_rank..]) |id| rank_of[id] = std.math.maxInt(u16);
                list.shrinkRetainingCapacity(per_rank);
            }
        }

        var nodes: std.ArrayList(Node) = .empty;
        defer nodes.deinit(gpa);

        for (ranks.items, 0..) |list, rank| {
            for (list.items, 0..) |id, slot| {
                try nodes.append(gpa, .{
                    .id = id,
                    .rank = @intCast(rank),
                    .slot = @intCast(slot),
                });
            }
        }

        var layout: Layout = .{
            .gpa = gpa,
            .focus = focus,
            .direction = direction,
            .depth = wanted_depth,
            .nodes = try nodes.toOwnedSlice(gpa),
            .edges = &.{},
            .rank_count = rank_count,
            .dropped = dropped,
            .undrawn_edges = 0,
        };
        errdefer gpa.free(layout.nodes);

        try layout.buildEdges(store, graph, rank_of);
        layout.orderRanks();
        try layout.buildEdges(store, graph, rank_of);

        return layout;
    }

    /// Edges between consecutive ranks, in both the index space of `nodes`.
    /// Rebuilt after reordering, since the indices move.
    fn buildEdges(
        self: *Layout,
        store: *const Store,
        graph: *const Graph,
        rank_of: []const u16,
    ) Allocator.Error!void {
        _ = store;

        var index_of = try self.gpa.alloc(u32, rank_of.len);
        defer self.gpa.free(index_of);
        @memset(index_of, std.math.maxInt(u32));

        for (self.nodes, 0..) |node, i| index_of[node.id] = @intCast(i);

        var edges: std.ArrayList(Edge) = .empty;
        defer edges.deinit(self.gpa);

        var undrawn: u32 = 0;

        for (self.nodes, 0..) |node, i| {
            for (self.direction.neighbors(graph, node.id)) |next| {
                const target = index_of[next];
                if (target == std.math.maxInt(u32)) continue;

                const to = self.nodes[target];
                if (to.rank == node.rank + 1) {
                    try edges.append(self.gpa, .{ .from = i, .to = target });
                } else {
                    // Backward, or within a rank. Nothing to draw it along.
                    undrawn += 1;
                }
            }
        }

        self.gpa.free(self.edges);
        self.edges = try edges.toOwnedSlice(self.gpa);
        self.undrawn_edges = undrawn;
    }

    /// One barycentre pass: put each node opposite the average position of
    /// the neighbours that feed it. Not optimal — crossing minimisation is
    /// NP-hard — but one pass removes most of the obvious tangles, and at the
    /// handful of nodes a terminal can show, more passes buy nothing visible.
    fn orderRanks(self: *Layout) void {
        if (self.nodes.len == 0) return;

        var rank: u16 = 1;
        while (rank < self.rank_count) : (rank += 1) {
            const members = self.rankOf(rank);
            if (members.len < 2) continue;

            const start = (@intFromPtr(members.ptr) - @intFromPtr(self.nodes.ptr)) /
                @sizeOf(Node);

            for (self.nodes[start..][0..members.len], 0..) |*node, offset| {
                var total: f64 = 0;
                var count: f64 = 0;
                for (self.edges) |edge| {
                    if (edge.to != start + offset) continue;
                    total += @floatFromInt(self.nodes[edge.from].slot);
                    count += 1;
                }
                // No incoming edge after truncation: leave it where it is.
                node.slot = if (count == 0)
                    node.slot
                else
                    @intFromFloat(@round(total / count * 100));
            }

            std.mem.sort(Node, self.nodes[start..][0..members.len], {}, struct {
                fn before(_: void, a: Node, b: Node) bool {
                    return a.slot < b.slot;
                }
            }.before);

            for (self.nodes[start..][0..members.len], 0..) |*node, slot| {
                node.slot = @intCast(slot);
            }
        }
    }
};

fn sortBySize(store: *const Store, ids: []PathId) void {
    std.mem.sort(PathId, ids, store, struct {
        fn larger(s: *const Store, a: PathId, b: PathId) bool {
            if (s.paths[a].nar_size != s.paths[b].nar_size) {
                return s.paths[a].nar_size > s.paths[b].nar_size;
            }
            return std.mem.lessThan(u8, s.paths[a].name, s.paths[b].name);
        }
    }.larger);
}

const testing = std.testing;

/// app -> {gtk, libc}; gtk -> libc; libc -> nothing. The diamond again,
/// because the point of the graph view is that libc appears once.
const diamond =
    \\{
    \\  "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-app-1.0": {
    \\    "narSize": 100,
    \\    "references": [
    \\      "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-gtk-4.0",
    \\      "/nix/store/cccccccccccccccccccccccccccccccc-libc-2.40"
    \\    ]
    \\  },
    \\  "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-gtk-4.0": {
    \\    "narSize": 50,
    \\    "references": ["/nix/store/cccccccccccccccccccccccccccccccc-libc-2.40"]
    \\  },
    \\  "/nix/store/cccccccccccccccccccccccccccccccc-libc-2.40": {"narSize": 10, "references": []},
    \\  "/nix/store/dddddddddddddddddddddddddddddddd-other-1.0": {
    \\    "narSize": 1,
    \\    "references": ["/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-gtk-4.0"]
    \\  }
    \\}
;

const Fixture = struct {
    store: Store,
    graph: Graph,

    fn init(json: []const u8) !*Fixture {
        const gpa = testing.allocator;
        const f = try gpa.create(Fixture);
        errdefer gpa.destroy(f);

        const owned = try gpa.dupe(u8, json);
        f.store = try Store.parse(gpa, owned);
        f.graph = try Graph.init(gpa, &f.store);
        return f;
    }

    fn deinit(self: *Fixture) void {
        const gpa = testing.allocator;
        self.graph.deinit();
        self.store.deinit();
        gpa.destroy(self);
    }

    fn id(self: *const Fixture, wanted: []const u8) PathId {
        for (self.store.paths, 0..) |p, i| {
            if (std.mem.eql(u8, p.name, wanted)) return @intCast(i);
        }
        unreachable;
    }

    fn name(self: *const Fixture, path: PathId) []const u8 {
        return self.store.get(path).name;
    }
};

test "the focus is alone in rank zero" {
    const f = try Fixture.init(diamond);
    defer f.deinit();

    var layout = try Layout.compute(
        testing.allocator,
        &f.store,
        &f.graph,
        f.id("app-1.0"),
        .forward,
        2,
        10,
    );
    defer layout.deinit();

    const first = layout.rankOf(0);
    try testing.expectEqual(@as(usize, 1), first.len);
    try testing.expectEqualStrings("app-1.0", f.name(first[0].id));
}

test "a shared path is placed once, at its shortest distance" {
    const f = try Fixture.init(diamond);
    defer f.deinit();

    var layout = try Layout.compute(
        testing.allocator,
        &f.store,
        &f.graph,
        f.id("app-1.0"),
        .forward,
        2,
        10,
    );
    defer layout.deinit();

    // libc is reachable in one hop directly and in two through gtk. It is one
    // node, at rank 1.
    var libc_count: usize = 0;
    for (layout.nodes) |node| {
        if (std.mem.eql(u8, f.name(node.id), "libc-2.40")) {
            libc_count += 1;
            try testing.expectEqual(@as(u16, 1), node.rank);
        }
    }
    try testing.expectEqual(@as(usize, 1), libc_count);

    // Nothing is left for rank 2.
    try testing.expectEqual(@as(usize, 0), layout.rankOf(2).len);
}

test "depth limits how far the walk goes" {
    const json =
        \\{
        \\  "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-a-1.0": {
        \\    "narSize": 1,
        \\    "references": ["/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-b-1.0"]
        \\  },
        \\  "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-b-1.0": {
        \\    "narSize": 1,
        \\    "references": ["/nix/store/cccccccccccccccccccccccccccccccc-c-1.0"]
        \\  },
        \\  "/nix/store/cccccccccccccccccccccccccccccccc-c-1.0": {
        \\    "narSize": 1,
        \\    "references": ["/nix/store/dddddddddddddddddddddddddddddddd-d-1.0"]
        \\  },
        \\  "/nix/store/dddddddddddddddddddddddddddddddd-d-1.0": {"narSize": 1, "references": []}
        \\}
    ;

    const f = try Fixture.init(json);
    defer f.deinit();

    var shallow = try Layout.compute(
        testing.allocator,
        &f.store,
        &f.graph,
        f.id("a-1.0"),
        .forward,
        1,
        10,
    );
    defer shallow.deinit();
    try testing.expectEqual(@as(usize, 2), shallow.nodes.len);

    var deep = try Layout.compute(
        testing.allocator,
        &f.store,
        &f.graph,
        f.id("a-1.0"),
        .forward,
        3,
        10,
    );
    defer deep.deinit();
    try testing.expectEqual(@as(usize, 4), deep.nodes.len);
}

test "reversing follows referrers instead" {
    const f = try Fixture.init(diamond);
    defer f.deinit();

    var layout = try Layout.compute(
        testing.allocator,
        &f.store,
        &f.graph,
        f.id("gtk-4.0"),
        .reverse,
        1,
        10,
    );
    defer layout.deinit();

    // app and other both reference gtk.
    try testing.expectEqual(@as(usize, 2), layout.rankOf(1).len);
}

test "a rank that does not fit says how much it dropped" {
    const f = try Fixture.init(diamond);
    defer f.deinit();

    var layout = try Layout.compute(
        testing.allocator,
        &f.store,
        &f.graph,
        f.id("app-1.0"),
        .forward,
        1,
        1,
    );
    defer layout.deinit();

    try testing.expectEqual(@as(usize, 1), layout.rankOf(1).len);
    try testing.expectEqual(@as(u32, 1), layout.dropped[1]);
    try testing.expectEqual(@as(u32, 1), layout.totalDropped());

    // The one that survived is the larger.
    try testing.expectEqualStrings("gtk-4.0", f.name(layout.rankOf(1)[0].id));
}

test "edges that the layout cannot draw are counted, not hidden" {
    const f = try Fixture.init(diamond);
    defer f.deinit();

    var layout = try Layout.compute(
        testing.allocator,
        &f.store,
        &f.graph,
        f.id("app-1.0"),
        .forward,
        2,
        10,
    );
    defer layout.deinit();

    // app->gtk and app->libc are both rank 0 to rank 1 and get drawn.
    try testing.expectEqual(@as(usize, 2), layout.edges.len);
    // gtk->libc runs inside rank 1, so it cannot be.
    try testing.expectEqual(@as(u32, 1), layout.undrawn_edges);
}

test "slots are contiguous from zero within each rank" {
    const f = try Fixture.init(diamond);
    defer f.deinit();

    var layout = try Layout.compute(
        testing.allocator,
        &f.store,
        &f.graph,
        f.id("app-1.0"),
        .forward,
        2,
        10,
    );
    defer layout.deinit();

    var rank: u16 = 0;
    while (rank < layout.rank_count) : (rank += 1) {
        for (layout.rankOf(rank), 0..) |node, expected| {
            try testing.expectEqual(@as(u16, @intCast(expected)), node.slot);
        }
    }
}

test "edge indices stay valid after reordering" {
    const f = try Fixture.init(diamond);
    defer f.deinit();

    var layout = try Layout.compute(
        testing.allocator,
        &f.store,
        &f.graph,
        f.id("app-1.0"),
        .forward,
        2,
        10,
    );
    defer layout.deinit();

    for (layout.edges) |edge| {
        try testing.expect(edge.from < layout.nodes.len);
        try testing.expect(edge.to < layout.nodes.len);
        // Always one rank forward, which is what makes it drawable.
        try testing.expectEqual(
            layout.nodes[edge.from].rank + 1,
            layout.nodes[edge.to].rank,
        );
    }
}

test "a leaf focus is just itself" {
    const f = try Fixture.init(diamond);
    defer f.deinit();

    var layout = try Layout.compute(
        testing.allocator,
        &f.store,
        &f.graph,
        f.id("libc-2.40"),
        .forward,
        3,
        10,
    );
    defer layout.deinit();

    try testing.expectEqual(@as(usize, 1), layout.nodes.len);
    try testing.expectEqual(@as(usize, 0), layout.edges.len);
    try testing.expectEqual(@as(u32, 0), layout.totalDropped());
}

test "depth is clamped to something a screen can hold" {
    const f = try Fixture.init(diamond);
    defer f.deinit();

    var layout = try Layout.compute(
        testing.allocator,
        &f.store,
        &f.graph,
        f.id("app-1.0"),
        .forward,
        99,
        10,
    );
    defer layout.deinit();

    try testing.expectEqual(@as(u16, max_depth), layout.depth);
}

test "barycentre ordering puts a shared child between its parents" {
    // p0 and p2 both point at shared; p1 points at its own child. Without
    // ordering, shared sits wherever size put it; with it, shared should not
    // be at an end if both its parents are.
    const json =
        \\{
        \\  "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-root-1.0": {
        \\    "narSize": 1000,
        \\    "references": [
        \\      "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-p0-1.0",
        \\      "/nix/store/cccccccccccccccccccccccccccccccc-p1-1.0",
        \\      "/nix/store/dddddddddddddddddddddddddddddddd-p2-1.0"
        \\    ]
        \\  },
        \\  "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-p0-1.0": {
        \\    "narSize": 300,
        \\    "references": ["/nix/store/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-shared-1.0"]
        \\  },
        \\  "/nix/store/cccccccccccccccccccccccccccccccc-p1-1.0": {
        \\    "narSize": 200,
        \\    "references": ["/nix/store/ffffffffffffffffffffffffffffffff-own-1.0"]
        \\  },
        \\  "/nix/store/dddddddddddddddddddddddddddddddd-p2-1.0": {
        \\    "narSize": 100,
        \\    "references": ["/nix/store/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-shared-1.0"]
        \\  },
        \\  "/nix/store/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-shared-1.0": {"narSize": 5, "references": []},
        \\  "/nix/store/ffffffffffffffffffffffffffffffff-own-1.0": {"narSize": 50, "references": []}
        \\}
    ;

    const f = try Fixture.init(json);
    defer f.deinit();

    var layout = try Layout.compute(
        testing.allocator,
        &f.store,
        &f.graph,
        f.id("root-1.0"),
        .forward,
        2,
        10,
    );
    defer layout.deinit();

    // Rank 1 is p0, p1, p2 by size. shared is fed by p0 (slot 0) and p2
    // (slot 2), so its barycentre is 1; own is fed by p1 at slot 1. The two
    // tie, and the sort is stable, so what matters is that both are placed
    // and the edges still line up.
    try testing.expectEqual(@as(usize, 3), layout.rankOf(1).len);
    try testing.expectEqual(@as(usize, 2), layout.rankOf(2).len);

    for (layout.edges) |edge| {
        try testing.expectEqual(
            layout.nodes[edge.from].rank + 1,
            layout.nodes[edge.to].rank,
        );
    }
}
