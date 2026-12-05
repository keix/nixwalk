//! The tree projection of the reference graph.
//!
//! The store is a DAG, so a tree is a choice about how to walk it rather than
//! a description of the data. Two consequences shape this module:
//!
//! Expansion is lazy. The whole expanded tree is not a tree at all — glibc is
//! referenced 1,090 times in this machine's system closure, and drawing every
//! route to it would be exponential. Children are materialised the first time
//! a node is opened and kept afterwards, so reopening is free.
//!
//! A node that has already appeared is marked as a repeat rather than hidden.
//! The sharing is the interesting part of a Nix store: seeing that the same
//! glibc hangs under systemd and under system-path is the point. Each
//! occurrence is its own node with its own expansion state, so opening one
//! does not open the rest.
//!
//! Nothing here draws. The view produces rows; app.zig turns rows into cells.

const std = @import("std");
const Allocator = std.mem.Allocator;

const store_mod = @import("../nix/store.zig");
const graph_mod = @import("../nix/graph.zig");

const Store = store_mod.Store;
const Graph = graph_mod.Graph;

pub const PathId = graph_mod.PathId;

/// Index into `Tree.nodes`.
pub const NodeId = u32;

/// How many levels of vertical guide get drawn. Reference chains are nowhere
/// near this deep; beyond it the guides are dropped rather than the row.
pub const max_guide_depth = 32;

pub const Row = struct {
    node: NodeId,
    id: PathId,
    depth: u16,
    expandable: bool,
    expanded: bool,
    /// This path was already drawn earlier in the tree. Still expandable —
    /// the marker says "you have seen this", not "you cannot look".
    repeat: bool,
    /// Last among its siblings, which selects └ over ├.
    last_sibling: bool,
    /// Bit d is set when the ancestor at depth d was its parent's last child,
    /// meaning that column needs a space rather than a continuing │.
    guides: u32,
};

pub const Tree = struct {
    gpa: Allocator,
    store: *const Store,
    graph: *const Graph,

    nodes: std.ArrayList(Node),
    /// Child index arrays point into here, so a node's children are one slice
    /// rather than one allocation each.
    child_pool: std.ArrayList(NodeId),
    roots: []NodeId,

    rows: std.ArrayList(Row),

    const Node = struct {
        id: PathId,
        depth: u16,
        last_sibling: bool,
        expanded: bool = false,
        /// Range in `child_pool`, or null until the node is first opened.
        children_start: u32 = 0,
        children_len: u32 = 0,
        materialised: bool = false,
    };

    /// Roots are the paths nothing in scope refers to. For a closure that is
    /// the single path it was loaded from; for the whole store it is every
    /// top-level thing, which is a list worth seeing on its own.
    ///
    /// Derivations are excluded: they are build recipes, three quarters of a
    /// full store, and nothing reachable from a build result ever points at
    /// one, so they only ever show up here as roots.
    pub fn init(gpa: Allocator, store: *const Store, graph: *const Graph) Allocator.Error!Tree {
        var tree: Tree = .{
            .gpa = gpa,
            .store = store,
            .graph = graph,
            .nodes = .empty,
            .child_pool = .empty,
            .roots = &.{},
            .rows = .empty,
        };
        errdefer tree.deinit();

        var root_ids: std.ArrayList(PathId) = .empty;
        defer root_ids.deinit(gpa);

        for (store.paths, 0..) |p, i| {
            const id: PathId = @intCast(i);
            if (p.isDerivation()) continue;
            if (graph.referrers(id).len != 0) continue;
            try root_ids.append(gpa, id);
        }

        sortBySize(store, root_ids.items);

        var roots: std.ArrayList(NodeId) = .empty;
        defer roots.deinit(gpa);

        for (root_ids.items, 0..) |id, i| {
            try tree.nodes.append(gpa, .{
                .id = id,
                .depth = 0,
                .last_sibling = i + 1 == root_ids.items.len,
            });
            try roots.append(gpa, @intCast(tree.nodes.items.len - 1));
        }

        tree.roots = try roots.toOwnedSlice(gpa);

        // A single root is the closure case, where the root itself is not
        // interesting — the user asked about that path. Open it so the first
        // frame shows the system's parts rather than one line.
        if (tree.roots.len == 1) try tree.expand(tree.roots[0]);

        try tree.rebuild();
        return tree;
    }

    pub fn deinit(self: *Tree) void {
        self.nodes.deinit(self.gpa);
        self.child_pool.deinit(self.gpa);
        self.gpa.free(self.roots);
        self.rows.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn rowCount(self: *const Tree) usize {
        return self.rows.items.len;
    }

    pub fn row(self: *const Tree, index: usize) Row {
        return self.rows.items[index];
    }

    pub fn isExpandable(self: *const Tree, node: NodeId) bool {
        return self.graph.references(self.nodes.items[node].id).len != 0;
    }

    /// Materialises children on first use and marks the node open. Safe to
    /// call on a leaf or on an already-open node.
    pub fn expand(self: *Tree, node: NodeId) Allocator.Error!void {
        if (!self.isExpandable(node)) return;

        if (!self.nodes.items[node].materialised) {
            const parent = self.nodes.items[node];
            const references = self.graph.references(parent.id);

            const ordered = try self.gpa.dupe(PathId, references);
            defer self.gpa.free(ordered);
            sortBySize(self.store, ordered);

            // Reserved before any node is appended, so the child indices are
            // contiguous even though appending may reallocate.
            const start: u32 = @intCast(self.child_pool.items.len);
            try self.child_pool.ensureUnusedCapacity(self.gpa, ordered.len);
            try self.nodes.ensureUnusedCapacity(self.gpa, ordered.len);

            for (ordered, 0..) |child_id, i| {
                self.nodes.appendAssumeCapacity(.{
                    .id = child_id,
                    .depth = parent.depth + 1,
                    .last_sibling = i + 1 == ordered.len,
                });
                self.child_pool.appendAssumeCapacity(@intCast(self.nodes.items.len - 1));
            }

            self.nodes.items[node].children_start = start;
            self.nodes.items[node].children_len = @intCast(ordered.len);
            self.nodes.items[node].materialised = true;
        }

        self.nodes.items[node].expanded = true;
    }

    /// Children are kept rather than freed, so reopening costs nothing and
    /// whatever was open underneath comes back as it was.
    pub fn collapse(self: *Tree, node: NodeId) void {
        self.nodes.items[node].expanded = false;
    }

    pub fn toggle(self: *Tree, node: NodeId) Allocator.Error!void {
        if (self.nodes.items[node].expanded) {
            self.collapse(node);
        } else {
            try self.expand(node);
        }
    }

    pub fn pathOf(self: *const Tree, node: NodeId) PathId {
        return self.nodes.items[node].id;
    }

    /// The node directly above this one in the tree, or null at a root. Used
    /// by "collapse" on an already-closed node, so that ← walks out of a
    /// subtree the way it does in a file browser.
    pub fn parentOf(self: *const Tree, node: NodeId) ?NodeId {
        const depth = self.nodes.items[node].depth;
        if (depth == 0) return null;

        // The flattened rows are a pre-order walk, so the nearest preceding
        // row at a shallower depth is the parent.
        var i = self.indexOfNode(node) orelse return null;
        while (i > 0) {
            i -= 1;
            const candidate = self.rows.items[i];
            if (candidate.depth < depth) return candidate.node;
        }
        return null;
    }

    pub fn indexOfNode(self: *const Tree, node: NodeId) ?usize {
        for (self.rows.items, 0..) |r, i| {
            if (r.node == node) return i;
        }
        return null;
    }

    /// Re-walks the tree into the flat row list. Called after any expansion
    /// change; the cost is proportional to what is visible, not to the store.
    pub fn rebuild(self: *Tree) Allocator.Error!void {
        self.rows.clearRetainingCapacity();

        var seen = try graph_mod.PathSet.initEmpty(self.gpa, self.store.paths.len);
        defer seen.deinit(self.gpa);

        for (self.roots) |root| try self.walk(root, 0, &seen);
    }

    fn walk(self: *Tree, node: NodeId, guides: u32, seen: *graph_mod.PathSet) Allocator.Error!void {
        const n = self.nodes.items[node];
        const repeat = seen.isSet(n.id);
        if (!repeat) seen.set(n.id);

        try self.rows.append(self.gpa, .{
            .node = node,
            .id = n.id,
            .depth = n.depth,
            .expandable = self.isExpandable(node),
            .expanded = n.expanded,
            .repeat = repeat,
            .last_sibling = n.last_sibling,
            .guides = guides,
        });

        if (!n.expanded) return;

        const start = n.children_start;
        const end = start + n.children_len;
        for (self.child_pool.items[start..end]) |child| {
            // Column `n.depth` is where this child's own connector sits, so
            // for everything *below* the child it becomes a guide: a
            // continuing line while the child still has siblings, blank once
            // it is the last one. The bit therefore comes from the child, not
            // from the parent — getting that wrong draws the line under the
            // last branch and omits it under the others.
            var child_guides = guides;
            if (n.depth < max_guide_depth) {
                const bit = @as(u32, 1) << @intCast(n.depth);
                if (self.nodes.items[child].last_sibling) {
                    child_guides |= bit;
                } else {
                    child_guides &= ~bit;
                }
            }
            try self.walk(child, child_guides, seen);
        }
    }
};

/// Largest first, ties broken by name so the order is stable between runs.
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

/// root -> {big, small}; big -> shared; small -> shared. The diamond is what
/// makes the repeat marker worth having.
const diamond =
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
    \\  "/nix/store/dddddddddddddddddddddddddddddddd-shared-1.0": {
    \\    "narSize": 1,
    \\    "references": []
    \\  }
    \\}
;

const Fixture = struct {
    store: Store,
    graph: Graph,
    tree: Tree,

    fn init(json: []const u8) !*Fixture {
        const gpa = testing.allocator;
        const f = try gpa.create(Fixture);
        errdefer gpa.destroy(f);

        const owned = try gpa.dupe(u8, json);
        f.store = try Store.parse(gpa, owned);
        f.graph = try Graph.init(gpa, &f.store);
        f.tree = try Tree.init(gpa, &f.store, &f.graph);
        return f;
    }

    fn deinit(self: *Fixture) void {
        const gpa = testing.allocator;
        self.tree.deinit();
        self.graph.deinit();
        self.store.deinit();
        gpa.destroy(self);
    }

    fn names(self: *const Fixture, buf: [][]const u8) [][]const u8 {
        for (self.tree.rows.items, 0..) |r, i| buf[i] = self.store.get(r.id).name;
        return buf[0..self.tree.rowCount()];
    }
};

test "a single root opens itself, since that is what the user asked about" {
    const f = try Fixture.init(diamond);
    defer f.deinit();

    var buf: [16][]const u8 = undefined;
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "root-1.0", "big-1.0", "small-1.0" }),
        f.names(&buf),
    );

    try testing.expect(f.tree.row(0).expanded);
    try testing.expect(!f.tree.row(1).expanded);
}

test "children are largest first" {
    const f = try Fixture.init(diamond);
    defer f.deinit();

    // big is 500, small is 100.
    try testing.expectEqualStrings("big-1.0", f.store.get(f.tree.row(1).id).name);
    try testing.expectEqualStrings("small-1.0", f.store.get(f.tree.row(2).id).name);
}

test "expanding inserts children below the node" {
    const f = try Fixture.init(diamond);
    defer f.deinit();

    try f.tree.expand(f.tree.row(1).node);
    try f.tree.rebuild();

    var buf: [16][]const u8 = undefined;
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "root-1.0", "big-1.0", "shared-1.0", "small-1.0" }),
        f.names(&buf),
    );
    try testing.expectEqual(@as(u16, 2), f.tree.row(2).depth);
}

test "the second occurrence of a shared path is marked as a repeat" {
    const f = try Fixture.init(diamond);
    defer f.deinit();

    // Open both branches, so shared appears twice.
    try f.tree.expand(f.tree.row(1).node);
    try f.tree.rebuild();
    try f.tree.expand(f.tree.row(3).node);
    try f.tree.rebuild();

    var buf: [16][]const u8 = undefined;
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "root-1.0", "big-1.0", "shared-1.0", "small-1.0", "shared-1.0" }),
        f.names(&buf),
    );

    try testing.expect(!f.tree.row(2).repeat);
    try testing.expect(f.tree.row(4).repeat);

    // A repeat is still a real node and can still be opened.
    try testing.expect(f.tree.row(2).node != f.tree.row(4).node);
}

test "expansion state is per occurrence, not per path" {
    // Same diamond, but the shared node has a child of its own, so that
    // "is it open" is observable on both of its occurrences.
    const json =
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
        \\  "/nix/store/dddddddddddddddddddddddddddddddd-shared-1.0": {
        \\    "narSize": 50,
        \\    "references": ["/nix/store/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-leaf-1.0"]
        \\  },
        \\  "/nix/store/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-leaf-1.0": {"narSize": 1, "references": []}
        \\}
    ;

    const f = try Fixture.init(json);
    defer f.deinit();

    // root, big, small -> open big -> root, big, shared, small
    try f.tree.expand(f.tree.row(1).node);
    try f.tree.rebuild();

    // Open the shared node under big.
    try f.tree.expand(f.tree.row(2).node);
    try f.tree.rebuild();

    var buf: [16][]const u8 = undefined;
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "root-1.0", "big-1.0", "shared-1.0", "leaf-1.0", "small-1.0" }),
        f.names(&buf),
    );

    // Now open small, which has the same shared path underneath it.
    try f.tree.expand(f.tree.row(4).node);
    try f.tree.rebuild();

    const under_big = f.tree.row(2);
    const under_small = f.tree.row(5);
    try testing.expectEqual(under_big.id, under_small.id);

    // Same path, different occurrence: one is open, the other is not.
    try testing.expect(under_big.expanded);
    try testing.expect(!under_small.expanded);
    try testing.expect(under_small.repeat);
}

test "collapsing removes the subtree but keeps it for next time" {
    const f = try Fixture.init(diamond);
    defer f.deinit();

    const big = f.tree.row(1).node;
    try f.tree.expand(big);
    try f.tree.rebuild();
    const expanded_nodes = f.tree.nodes.items.len;
    try testing.expectEqual(@as(usize, 4), f.tree.rowCount());

    f.tree.collapse(big);
    try f.tree.rebuild();
    try testing.expectEqual(@as(usize, 3), f.tree.rowCount());

    try f.tree.expand(big);
    try f.tree.rebuild();
    try testing.expectEqual(@as(usize, 4), f.tree.rowCount());
    // Reopening reused the nodes rather than making new ones.
    try testing.expectEqual(expanded_nodes, f.tree.nodes.items.len);
}

test "leaves are not expandable" {
    const f = try Fixture.init(diamond);
    defer f.deinit();

    try f.tree.expand(f.tree.row(1).node);
    try f.tree.rebuild();

    const shared = f.tree.row(2);
    try testing.expect(!shared.expandable);

    // Expanding a leaf is a no-op rather than an error.
    try f.tree.expand(shared.node);
    try f.tree.rebuild();
    try testing.expectEqual(@as(usize, 4), f.tree.rowCount());
}

test "guide bits follow the child whose column they occupy" {
    const f = try Fixture.init(diamond);
    defer f.deinit();

    try testing.expect(f.tree.row(0).last_sibling);
    try testing.expect(!f.tree.row(1).last_sibling);
    try testing.expect(f.tree.row(2).last_sibling);

    // Open big, which still has small below it:
    //   root
    //   ├─ big
    //   │  └─ shared     <- column 0 must keep a line, because big has a
    //   └─ small            sibling coming
    try f.tree.expand(f.tree.row(1).node);
    try f.tree.rebuild();

    const shared = f.tree.row(2);
    try testing.expectEqual(@as(u16, 2), shared.depth);
    // Bit clear means "draw the line".
    try testing.expectEqual(@as(u32, 0), shared.guides & 1);

    // Now open small instead, which is the last child:
    //   root
    //   └─ small
    //      └─ shared     <- column 0 blank, nothing follows small
    f.tree.collapse(f.tree.row(1).node);
    try f.tree.rebuild();
    try f.tree.expand(f.tree.row(2).node);
    try f.tree.rebuild();

    const under_small = f.tree.row(3);
    try testing.expectEqual(@as(u16, 2), under_small.depth);
    try testing.expectEqual(@as(u32, 1), under_small.guides & 1);
}

test "several roots are listed rather than opened" {
    const json =
        \\{
        \\  "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-one-1.0": {
        \\    "narSize": 10,
        \\    "references": ["/nix/store/cccccccccccccccccccccccccccccccc-leaf-1.0"]
        \\  },
        \\  "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-two-1.0": {"narSize": 20, "references": []},
        \\  "/nix/store/cccccccccccccccccccccccccccccccc-leaf-1.0": {"narSize": 1, "references": []}
        \\}
    ;

    const f = try Fixture.init(json);
    defer f.deinit();

    var buf: [16][]const u8 = undefined;
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "two-1.0", "one-1.0" }),
        f.names(&buf),
    );
    try testing.expect(!f.tree.row(0).expanded);
    try testing.expect(!f.tree.row(1).expanded);
}

test "derivations never appear as roots" {
    const json =
        \\{
        \\  "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-app-1.0": {"narSize": 10, "references": []},
        \\  "/nix/store/dddddddddddddddddddddddddddddddd-app-1.0.drv": {"narSize": 999, "references": []}
        \\}
    ;

    const f = try Fixture.init(json);
    defer f.deinit();

    try testing.expectEqual(@as(usize, 1), f.tree.rowCount());
    try testing.expectEqualStrings("app-1.0", f.store.get(f.tree.row(0).id).name);
}

test "an empty store produces no rows" {
    const f = try Fixture.init("{}");
    defer f.deinit();

    try testing.expectEqual(@as(usize, 0), f.tree.rowCount());
}

test "parentOf walks out of a subtree" {
    const f = try Fixture.init(diamond);
    defer f.deinit();

    try f.tree.expand(f.tree.row(1).node);
    try f.tree.rebuild();

    const root = f.tree.row(0).node;
    const big = f.tree.row(1).node;
    const shared = f.tree.row(2).node;

    try testing.expectEqual(big, f.tree.parentOf(shared).?);
    try testing.expectEqual(root, f.tree.parentOf(big).?);
    try testing.expect(f.tree.parentOf(root) == null);
}

test "a path that references itself through a cycle would not hang" {
    // Nix store paths cannot form a cycle, but the parser accepts whatever
    // it is given, and a hand-made input must not take the tree down with it.
    // Expansion is one level at a time, so a cycle costs rows, not a hang.
    const json =
        \\{
        \\  "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-a-1.0": {
        \\    "narSize": 1,
        \\    "references": ["/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-b-1.0"]
        \\  },
        \\  "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-b-1.0": {
        \\    "narSize": 1,
        \\    "references": ["/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-a-1.0"]
        \\  }
        \\}
    ;

    const f = try Fixture.init(json);
    defer f.deinit();

    // Everything refers to something, so there are no roots at all.
    try testing.expectEqual(@as(usize, 0), f.tree.rowCount());
}
