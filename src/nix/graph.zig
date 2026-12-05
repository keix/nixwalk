//! The reference graph, and the questions you can ask of it.
//!
//! A Nix store is a directed acyclic graph, not a tree. The same glibc is
//! referenced by hundreds of packages, and that sharing is the interesting
//! part — it is what makes a closure smaller than the sum of its parts. A tree
//! is one way to *display* this graph; it is not what the data is. Keeping the
//! graph as a graph here means the tree view, the graph view and the storage
//! view can each project it differently without any of them being privileged.
//!
//! Adjacency is stored in compressed-sparse-row form rather than as a list of
//! `Edge` records. An edge list would mean a scan or a sort for every
//! question; CSR answers "what does this reference" and "what references this"
//! by slicing. Forward adjacency already exists in the Store, where each
//! path's `references` slices one shared pool, so this module only builds the
//! reverse direction. `Edge` survives as the shape an iterator yields, which
//! is the one place a flat view of the edges is actually useful.
//!
//! Referrers are the transpose of references, computed here rather than asked
//! of `nix-store --query --referrers`: that command searches the whole store,
//! which is both slower and a different question when the Store holds a
//! closure.

const std = @import("std");
const Allocator = std.mem.Allocator;
const store_mod = @import("store.zig");

const Store = store_mod.Store;
const StorePath = store_mod.StorePath;

pub const PathId = store_mod.PathId;

pub const Edge = struct {
    from: PathId,
    to: PathId,
};

/// A set of paths, one bit each. Closures and reachability are set operations,
/// and at 16,515 paths a whole-store set is about 2 KB.
pub const PathSet = std.DynamicBitSetUnmanaged;

pub const Graph = struct {
    gpa: Allocator,
    store: *const Store,

    /// Reverse adjacency in CSR form: the referrers of `id` are
    /// `referrer_edges[referrer_offsets[id]..referrer_offsets[id + 1]]`.
    referrer_offsets: []u32,
    referrer_edges: []PathId,

    pub fn init(gpa: Allocator, store: *const Store) Allocator.Error!Graph {
        const n = store.paths.len;

        const offsets = try gpa.alloc(u32, n + 1);
        errdefer gpa.free(offsets);
        @memset(offsets, 0);

        var total: usize = 0;
        for (store.paths) |p| total += p.references.len;

        const reverse = try gpa.alloc(PathId, total);
        errdefer gpa.free(reverse);

        // Counting sort over the transposed edges: count how many referrers
        // each path has, turn those counts into offsets, then place. Two
        // passes and no per-node allocation.
        for (store.paths) |p| {
            for (p.references) |target| offsets[target] += 1;
        }

        var running: u32 = 0;
        for (offsets[0..n]) |*slot| {
            const degree = slot.*;
            slot.* = running;
            running += degree;
        }
        offsets[n] = running;

        // `cursor` walks each path's region as edges are placed; afterwards it
        // has advanced to exactly the next path's offset, which is why the
        // offsets array can be reused rather than copied.
        const cursor = try gpa.alloc(u32, n);
        defer gpa.free(cursor);
        @memcpy(cursor, offsets[0..n]);

        for (store.paths, 0..) |p, from| {
            for (p.references) |target| {
                reverse[cursor[target]] = @intCast(from);
                cursor[target] += 1;
            }
        }

        return .{
            .gpa = gpa,
            .store = store,
            .referrer_offsets = offsets,
            .referrer_edges = reverse,
        };
    }

    pub fn deinit(self: *Graph) void {
        self.gpa.free(self.referrer_offsets);
        self.gpa.free(self.referrer_edges);
        self.* = undefined;
    }

    pub fn nodeCount(self: *const Graph) usize {
        return self.store.paths.len;
    }

    pub fn edgeCount(self: *const Graph) usize {
        return self.referrer_edges.len;
    }

    pub fn path(self: *const Graph, id: PathId) *const StorePath {
        return self.store.get(id);
    }

    /// What this path refers to, directly.
    pub fn references(self: *const Graph, id: PathId) []const PathId {
        return self.store.paths[id].references;
    }

    /// What refers to this path, directly. Within the loaded set only — if the
    /// Store holds a closure, this answers "within this closure", which is a
    /// narrower claim than the store-wide truth and has to be labelled as such
    /// wherever it is shown.
    pub fn referrers(self: *const Graph, id: PathId) []const PathId {
        const from = self.referrer_offsets[id];
        const to = self.referrer_offsets[id + 1];
        return self.referrer_edges[from..to];
    }

    pub const Direction = enum {
        /// Follow references: what this depends on.
        forward,
        /// Follow referrers: what depends on this.
        reverse,

        pub fn neighbors(self: Direction, graph: *const Graph, id: PathId) []const PathId {
            return switch (self) {
                .forward => graph.references(id),
                .reverse => graph.referrers(id),
            };
        }
    };

    /// Everything reachable from `roots`, including the roots themselves. That
    /// is Nix's definition of a closure, and in the reverse direction it is
    /// the set of paths that would lose a dependency if these went away.
    pub fn closure(
        self: *const Graph,
        gpa: Allocator,
        roots: []const PathId,
        direction: Direction,
    ) Allocator.Error!PathSet {
        var seen = try PathSet.initEmpty(gpa, self.nodeCount());
        errdefer seen.deinit(gpa);

        var queue = try gpa.alloc(PathId, self.nodeCount());
        defer gpa.free(queue);

        var tail: usize = 0;
        for (roots) |root| {
            if (seen.isSet(root)) continue;
            seen.set(root);
            queue[tail] = root;
            tail += 1;
        }

        var head: usize = 0;
        while (head < tail) : (head += 1) {
            for (direction.neighbors(self, queue[head])) |next| {
                if (seen.isSet(next)) continue;
                seen.set(next);
                queue[tail] = next;
                tail += 1;
            }
        }

        return seen;
    }

    /// Total NAR size of a set. Each path is counted once however many things
    /// reference it, which is the whole point of measuring a closure rather
    /// than summing dependencies.
    pub fn setNarSize(self: *const Graph, set: PathSet) u64 {
        var total: u64 = 0;
        var id: PathId = 0;
        while (id < self.nodeCount()) : (id += 1) {
            if (set.isSet(id)) total += self.store.paths[id].nar_size;
        }
        return total;
    }

    /// Whether `to` is reachable from `from`. A path always reaches itself.
    pub fn reaches(
        self: *const Graph,
        gpa: Allocator,
        from: PathId,
        to: PathId,
        direction: Direction,
    ) Allocator.Error!bool {
        if (from == to) return true;

        var seen = try self.closure(gpa, &.{from}, direction);
        defer seen.deinit(gpa);
        return seen.isSet(to);
    }

    /// The shortest reference chain from `from` to `to`, inclusive of both, or
    /// null when there is none.
    ///
    /// This is the "why is this here" question: given a GC root and a library,
    /// the chain is the reason the library cannot be collected. Breadth-first,
    /// so the answer is the shortest explanation rather than the first one
    /// found.
    ///
    /// The caller owns the returned slice.
    pub fn shortestPath(
        self: *const Graph,
        gpa: Allocator,
        from: PathId,
        to: PathId,
        direction: Direction,
    ) Allocator.Error!?[]PathId {
        if (from == to) {
            const single = try gpa.alloc(PathId, 1);
            single[0] = from;
            return single;
        }

        const n = self.nodeCount();

        var seen = try PathSet.initEmpty(gpa, n);
        defer seen.deinit(gpa);

        // Predecessor per node, so the chain can be walked back once the
        // target is found. `from` is its own predecessor, which terminates
        // the walk without a sentinel value.
        const came_from = try gpa.alloc(PathId, n);
        defer gpa.free(came_from);

        const queue = try gpa.alloc(PathId, n);
        defer gpa.free(queue);

        seen.set(from);
        came_from[from] = from;
        queue[0] = from;

        var head: usize = 0;
        var tail: usize = 1;
        var found = false;

        outer: while (head < tail) : (head += 1) {
            for (direction.neighbors(self, queue[head])) |next| {
                if (seen.isSet(next)) continue;
                seen.set(next);
                came_from[next] = queue[head];
                if (next == to) {
                    found = true;
                    break :outer;
                }
                queue[tail] = next;
                tail += 1;
            }
        }

        if (!found) return null;

        var length: usize = 1;
        var walk = to;
        while (walk != from) : (length += 1) walk = came_from[walk];

        const result = try gpa.alloc(PathId, length);
        var i = length;
        walk = to;
        while (true) {
            i -= 1;
            result[i] = walk;
            if (walk == from) break;
            walk = came_from[walk];
        }

        return result;
    }

    /// Iterates every edge, for the cases that genuinely want a flat view --
    /// laying out the graph view, or exporting. Everything else should slice
    /// `references` or `referrers` instead.
    pub fn edges(self: *const Graph) EdgeIterator {
        return .{ .graph = self };
    }

    pub const EdgeIterator = struct {
        graph: *const Graph,
        from: PathId = 0,
        index: usize = 0,

        pub fn next(self: *EdgeIterator) ?Edge {
            while (self.from < self.graph.nodeCount()) {
                const refs = self.graph.references(self.from);
                if (self.index < refs.len) {
                    const edge: Edge = .{ .from = self.from, .to = refs[self.index] };
                    self.index += 1;
                    return edge;
                }
                self.from += 1;
                self.index = 0;
            }
            return null;
        }
    };
};

/// A store path name split the way nixpkgs builds it: everything up to the
/// first dash that introduces a digit is the package, the rest is the version.
/// `builtins.parseDrvName` uses the same rule.
pub const Name = struct {
    package: []const u8,
    version: ?[]const u8,

    pub fn parse(name: []const u8) Name {
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, name, i, '-')) |dash| {
            const after = dash + 1;
            if (after < name.len and std.ascii.isDigit(name[after])) {
                return .{ .package = name[0..dash], .version = name[after..] };
            }
            i = after;
        }
        return .{ .package = name, .version = null };
    }
};

/// What changed between two loaded stores -- two generations, usually.
pub const Diff = struct {
    gpa: Allocator,

    /// Ids into the newer store.
    added: []PathId,
    /// Ids into the older store.
    removed: []PathId,
    changed: []Change,

    pub const Change = struct {
        /// Id into the older store.
        before: PathId,
        /// Id into the newer store.
        after: PathId,
    };

    pub fn deinit(self: *Diff) void {
        self.gpa.free(self.added);
        self.gpa.free(self.removed);
        self.gpa.free(self.changed);
        self.* = undefined;
    }

    /// Compares by store path first: identical paths are identical content, so
    /// anything present in both is unchanged and never reported.
    ///
    /// What remains is matched by package name. A package that appears exactly
    /// once on each side is an update; anything else is reported as an
    /// addition and a removal rather than guessed at, because a closure can
    /// legitimately hold several versions of the same package at once and
    /// pairing them up would be invention.
    pub fn compute(gpa: Allocator, old: *const Store, new: *const Store) Allocator.Error!Diff {
        var removed_ids: std.ArrayList(PathId) = .empty;
        defer removed_ids.deinit(gpa);
        var added_ids: std.ArrayList(PathId) = .empty;
        defer added_ids.deinit(gpa);

        for (old.paths, 0..) |p, i| {
            if (new.find(p.path) == null) try removed_ids.append(gpa, @intCast(i));
        }
        for (new.paths, 0..) |p, i| {
            if (old.find(p.path) == null) try added_ids.append(gpa, @intCast(i));
        }

        // Package name to its single unmatched id, or `ambiguous` once a
        // second one shows up.
        const ambiguous = std.math.maxInt(PathId);

        var old_by_package: std.StringHashMapUnmanaged(PathId) = .empty;
        defer old_by_package.deinit(gpa);
        for (removed_ids.items) |id| {
            const key = Name.parse(old.paths[id].name).package;
            const slot = try old_by_package.getOrPut(gpa, key);
            slot.value_ptr.* = if (slot.found_existing) ambiguous else id;
        }

        var new_by_package: std.StringHashMapUnmanaged(PathId) = .empty;
        defer new_by_package.deinit(gpa);
        for (added_ids.items) |id| {
            const key = Name.parse(new.paths[id].name).package;
            const slot = try new_by_package.getOrPut(gpa, key);
            slot.value_ptr.* = if (slot.found_existing) ambiguous else id;
        }

        var changed: std.ArrayList(Change) = .empty;
        defer changed.deinit(gpa);

        var paired_old: std.AutoHashMapUnmanaged(PathId, void) = .empty;
        defer paired_old.deinit(gpa);
        var paired_new: std.AutoHashMapUnmanaged(PathId, void) = .empty;
        defer paired_new.deinit(gpa);

        var it = old_by_package.iterator();
        while (it.next()) |entry| {
            const before = entry.value_ptr.*;
            if (before == ambiguous) continue;

            const after = new_by_package.get(entry.key_ptr.*) orelse continue;
            if (after == ambiguous) continue;

            try changed.append(gpa, .{ .before = before, .after = after });
            try paired_old.put(gpa, before, {});
            try paired_new.put(gpa, after, {});
        }

        var removed_final: std.ArrayList(PathId) = .empty;
        defer removed_final.deinit(gpa);
        for (removed_ids.items) |id| {
            if (!paired_old.contains(id)) try removed_final.append(gpa, id);
        }

        var added_final: std.ArrayList(PathId) = .empty;
        defer added_final.deinit(gpa);
        for (added_ids.items) |id| {
            if (!paired_new.contains(id)) try added_final.append(gpa, id);
        }

        return .{
            .gpa = gpa,
            .added = try added_final.toOwnedSlice(gpa),
            .removed = try removed_final.toOwnedSlice(gpa),
            .changed = try changed.toOwnedSlice(gpa),
        };
    }
};

const testing = std.testing;

/// app -> lib -> libc, and app -> libc directly, so there is both a short and
/// a long route to libc.
const diamond_json =
    \\{
    \\  "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-app-1.0": {
    \\    "narSize": 100,
    \\    "references": [
    \\      "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-app-1.0",
    \\      "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-lib-2.0",
    \\      "/nix/store/cccccccccccccccccccccccccccccccc-libc-2.40"
    \\    ]
    \\  },
    \\  "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-lib-2.0": {
    \\    "narSize": 10,
    \\    "references": ["/nix/store/cccccccccccccccccccccccccccccccc-libc-2.40"]
    \\  },
    \\  "/nix/store/cccccccccccccccccccccccccccccccc-libc-2.40": {
    \\    "narSize": 1,
    \\    "references": []
    \\  },
    \\  "/nix/store/dddddddddddddddddddddddddddddddd-orphan-1.0": {
    \\    "narSize": 1000,
    \\    "references": []
    \\  }
    \\}
;

const app_path = "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-app-1.0";
const lib_path = "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-lib-2.0";
const libc_path = "/nix/store/cccccccccccccccccccccccccccccccc-libc-2.40";
const orphan_path = "/nix/store/dddddddddddddddddddddddddddddddd-orphan-1.0";

fn loadStore(json: []const u8) !Store {
    const owned = try testing.allocator.dupe(u8, json);
    errdefer testing.allocator.free(owned);
    return Store.parse(testing.allocator, owned);
}

test "references come straight from the store" {
    var store = try loadStore(diamond_json);
    defer store.deinit();
    var graph = try Graph.init(testing.allocator, &store);
    defer graph.deinit();

    const app = store.find(app_path).?;
    const lib = store.find(lib_path).?;
    const libc = store.find(libc_path).?;

    // The self-reference was dropped by the store, so app has two.
    try testing.expectEqual(@as(usize, 2), graph.references(app).len);
    try testing.expectEqualSlices(PathId, &.{libc}, graph.references(lib));
    try testing.expectEqual(@as(usize, 0), graph.references(libc).len);
}

test "referrers are the transpose" {
    var store = try loadStore(diamond_json);
    defer store.deinit();
    var graph = try Graph.init(testing.allocator, &store);
    defer graph.deinit();

    const app = store.find(app_path).?;
    const lib = store.find(lib_path).?;
    const libc = store.find(libc_path).?;
    const orphan = store.find(orphan_path).?;

    try testing.expectEqual(@as(usize, 0), graph.referrers(app).len);
    try testing.expectEqualSlices(PathId, &.{app}, graph.referrers(lib));

    // Shared: both app and lib reference libc. That sharing is the thing a
    // tree view cannot show.
    try testing.expectEqual(@as(usize, 2), graph.referrers(libc).len);
    try testing.expectEqual(@as(usize, 0), graph.referrers(orphan).len);
}

test "every edge appears exactly once in each direction" {
    var store = try loadStore(diamond_json);
    defer store.deinit();
    var graph = try Graph.init(testing.allocator, &store);
    defer graph.deinit();

    var forward: usize = 0;
    var it = graph.edges();
    while (it.next()) |_| forward += 1;

    var reverse: usize = 0;
    var id: PathId = 0;
    while (id < graph.nodeCount()) : (id += 1) reverse += graph.referrers(id).len;

    try testing.expectEqual(forward, reverse);
    try testing.expectEqual(forward, graph.edgeCount());
    try testing.expectEqual(@as(usize, 3), forward);
}

test "closure includes the root and deduplicates the shared dependency" {
    var store = try loadStore(diamond_json);
    defer store.deinit();
    var graph = try Graph.init(testing.allocator, &store);
    defer graph.deinit();

    const app = store.find(app_path).?;

    var set = try graph.closure(testing.allocator, &.{app}, .forward);
    defer set.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 3), set.count());
    try testing.expect(!set.isSet(store.find(orphan_path).?));

    // libc is reached twice but counted once: 100 + 10 + 1, not 100 + 10 + 2.
    try testing.expectEqual(@as(u64, 111), graph.setNarSize(set));
}

test "the reverse closure is what depends on a path" {
    var store = try loadStore(diamond_json);
    defer store.deinit();
    var graph = try Graph.init(testing.allocator, &store);
    defer graph.deinit();

    var set = try graph.closure(testing.allocator, &.{store.find(libc_path).?}, .reverse);
    defer set.deinit(testing.allocator);

    // libc itself, lib, and app.
    try testing.expectEqual(@as(usize, 3), set.count());
}

test "reachability" {
    var store = try loadStore(diamond_json);
    defer store.deinit();
    var graph = try Graph.init(testing.allocator, &store);
    defer graph.deinit();

    const app = store.find(app_path).?;
    const libc = store.find(libc_path).?;
    const orphan = store.find(orphan_path).?;
    const gpa = testing.allocator;

    try testing.expect(try graph.reaches(gpa, app, libc, .forward));
    try testing.expect(!try graph.reaches(gpa, libc, app, .forward));
    try testing.expect(try graph.reaches(gpa, libc, app, .reverse));
    try testing.expect(!try graph.reaches(gpa, app, orphan, .forward));
    try testing.expect(try graph.reaches(gpa, app, app, .forward));
}

test "shortest path takes the direct route, not the long one" {
    var store = try loadStore(diamond_json);
    defer store.deinit();
    var graph = try Graph.init(testing.allocator, &store);
    defer graph.deinit();

    const app = store.find(app_path).?;
    const libc = store.find(libc_path).?;

    const chain = (try graph.shortestPath(testing.allocator, app, libc, .forward)).?;
    defer testing.allocator.free(chain);

    // app -> libc, not app -> lib -> libc.
    try testing.expectEqualSlices(PathId, &.{ app, libc }, chain);
}

test "shortest path through an intermediate" {
    const json =
        \\{
        \\  "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-app-1.0": {
        \\    "narSize": 1,
        \\    "references": ["/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-lib-2.0"]
        \\  },
        \\  "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-lib-2.0": {
        \\    "narSize": 1,
        \\    "references": ["/nix/store/cccccccccccccccccccccccccccccccc-libc-2.40"]
        \\  },
        \\  "/nix/store/cccccccccccccccccccccccccccccccc-libc-2.40": {"narSize": 1, "references": []}
        \\}
    ;

    var store = try loadStore(json);
    defer store.deinit();
    var graph = try Graph.init(testing.allocator, &store);
    defer graph.deinit();

    const app = store.find(app_path).?;
    const lib = store.find(lib_path).?;
    const libc = store.find(libc_path).?;

    const chain = (try graph.shortestPath(testing.allocator, app, libc, .forward)).?;
    defer testing.allocator.free(chain);

    try testing.expectEqualSlices(PathId, &.{ app, lib, libc }, chain);
}

test "shortest path to itself, and to something unreachable" {
    var store = try loadStore(diamond_json);
    defer store.deinit();
    var graph = try Graph.init(testing.allocator, &store);
    defer graph.deinit();

    const app = store.find(app_path).?;
    const orphan = store.find(orphan_path).?;

    const self_chain = (try graph.shortestPath(testing.allocator, app, app, .forward)).?;
    defer testing.allocator.free(self_chain);
    try testing.expectEqualSlices(PathId, &.{app}, self_chain);

    try testing.expect(try graph.shortestPath(testing.allocator, app, orphan, .forward) == null);
}

test "an empty graph is not a special case" {
    var store = try loadStore("{}");
    defer store.deinit();
    var graph = try Graph.init(testing.allocator, &store);
    defer graph.deinit();

    try testing.expectEqual(@as(usize, 0), graph.nodeCount());
    try testing.expectEqual(@as(usize, 0), graph.edgeCount());

    var set = try graph.closure(testing.allocator, &.{}, .forward);
    defer set.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), set.count());
}

test "names split the way nixpkgs builds them" {
    try testing.expectEqualStrings("glibc", Name.parse("glibc-2.40").package);
    try testing.expectEqualStrings("2.40", Name.parse("glibc-2.40").version.?);

    // The dash before a non-digit is part of the package name.
    try testing.expectEqualStrings("linux-firmware", Name.parse("linux-firmware-20261019-zstd").package);
    try testing.expectEqualStrings("20261019-zstd", Name.parse("linux-firmware-20261019-zstd").version.?);

    try testing.expectEqualStrings("bash-interactive", Name.parse("bash-interactive-5.3p9").package);
    try testing.expectEqualStrings("rustc", Name.parse("rustc-1.95.0-doc").package);

    // No version at all.
    try testing.expectEqualStrings("etc", Name.parse("etc").package);
    try testing.expect(Name.parse("etc").version == null);
    try testing.expectEqualStrings("local-cmds", Name.parse("local-cmds").package);
    try testing.expect(Name.parse("local-cmds").version == null);
}

test "diff reports updates, additions and removals" {
    const before =
        \\{
        \\  "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-glibc-2.40": {"narSize": 1, "references": []},
        \\  "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-firefox-134.0": {"narSize": 1, "references": []},
        \\  "/nix/store/cccccccccccccccccccccccccccccccc-old-kernel-6.11": {"narSize": 1, "references": []}
        \\}
    ;
    const after =
        \\{
        \\  "/nix/store/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-glibc-2.41": {"narSize": 1, "references": []},
        \\  "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-firefox-134.0": {"narSize": 1, "references": []},
        \\  "/nix/store/ffffffffffffffffffffffffffffffff-zig-0.17.1": {"narSize": 1, "references": []}
        \\}
    ;

    var old = try loadStore(before);
    defer old.deinit();
    var new = try loadStore(after);
    defer new.deinit();

    var diff = try Diff.compute(testing.allocator, &old, &new);
    defer diff.deinit();

    // firefox is byte-identical in both, so it is not reported at all.
    try testing.expectEqual(@as(usize, 1), diff.changed.len);
    try testing.expectEqualStrings("glibc-2.40", old.paths[diff.changed[0].before].name);
    try testing.expectEqualStrings("glibc-2.41", new.paths[diff.changed[0].after].name);

    try testing.expectEqual(@as(usize, 1), diff.added.len);
    try testing.expectEqualStrings("zig-0.17.1", new.paths[diff.added[0]].name);

    try testing.expectEqual(@as(usize, 1), diff.removed.len);
    try testing.expectEqualStrings("old-kernel-6.11", old.paths[diff.removed[0]].name);
}

test "diff does not invent pairings when a package appears more than once" {
    const before =
        \\{
        \\  "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-openssl-3.0.1": {"narSize": 1, "references": []},
        \\  "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-openssl-1.1.1": {"narSize": 1, "references": []}
        \\}
    ;
    const after =
        \\{
        \\  "/nix/store/cccccccccccccccccccccccccccccccc-openssl-3.0.2": {"narSize": 1, "references": []}
        \\}
    ;

    var old = try loadStore(before);
    defer old.deinit();
    var new = try loadStore(after);
    defer new.deinit();

    var diff = try Diff.compute(testing.allocator, &old, &new);
    defer diff.deinit();

    // Two candidates on the old side; pairing one of them would be a guess.
    try testing.expectEqual(@as(usize, 0), diff.changed.len);
    try testing.expectEqual(@as(usize, 2), diff.removed.len);
    try testing.expectEqual(@as(usize, 1), diff.added.len);
}

test "diff of a store against itself is empty" {
    var old = try loadStore(diamond_json);
    defer old.deinit();
    var new = try loadStore(diamond_json);
    defer new.deinit();

    var diff = try Diff.compute(testing.allocator, &old, &new);
    defer diff.deinit();

    try testing.expectEqual(@as(usize, 0), diff.added.len);
    try testing.expectEqual(@as(usize, 0), diff.removed.len);
    try testing.expectEqual(@as(usize, 0), diff.changed.len);
}
