//! What there is to say about one store path.
//!
//! Both presentations of a path go through here: the panel beside the tree,
//! and the full detail tab. They differ in how much room they have, not in
//! what they know, so the answers are computed once in one place and the
//! drawing code decides how much of it fits.
//!
//! Nothing here formats or draws. It produces numbers and sorted id lists;
//! app.zig turns those into cells.

const std = @import("std");
const Allocator = std.mem.Allocator;

const store_mod = @import("../nix/store.zig");
const graph_mod = @import("../nix/graph.zig");

const Store = store_mod.Store;
const Graph = graph_mod.Graph;

pub const PathId = graph_mod.PathId;

pub const Kind = enum {
    /// A build result.
    package,
    /// A build recipe. Nothing reachable from a package points at one, so
    /// these only turn up when the whole store is loaded.
    derivation,

    pub fn label(self: Kind) []const u8 {
        return switch (self) {
            .package => "package",
            .derivation => "derivation",
        };
    }
};

pub const Details = struct {
    gpa: Allocator,
    id: PathId,
    kind: Kind,

    /// The closure reachable from this path, including itself.
    closure_paths: usize,
    closure_bytes: u64,

    /// What this path refers to, largest first.
    references: []PathId,
    /// What refers to it, largest first. Within the loaded scope only: when
    /// the store holds a closure this is not the store-wide count, and
    /// whatever shows it has to say so.
    referrers: []PathId,

    pub fn compute(
        gpa: Allocator,
        store: *const Store,
        graph: *const Graph,
        id: PathId,
    ) Allocator.Error!Details {
        const references = try sortedCopy(gpa, store, graph.references(id));
        errdefer gpa.free(references);

        const referrers = try sortedCopy(gpa, store, graph.referrers(id));
        errdefer gpa.free(referrers);

        var closure = try graph.closure(gpa, &.{id}, .forward);
        defer closure.deinit(gpa);

        return .{
            .gpa = gpa,
            .id = id,
            .kind = if (store.get(id).isDerivation()) .derivation else .package,
            .closure_paths = closure.count(),
            .closure_bytes = graph.setNarSize(closure),
            .references = references,
            .referrers = referrers,
        };
    }

    pub fn deinit(self: *Details) void {
        self.gpa.free(self.references);
        self.gpa.free(self.referrers);
        self.* = undefined;
    }

    /// How much of the closure is this path on its own. A number worth
    /// knowing when deciding whether something is big or merely drags
    /// something big along with it.
    pub fn selfShare(self: *const Details, store: *const Store) f64 {
        if (self.closure_bytes == 0) return 0;
        const own: f64 = @floatFromInt(store.get(self.id).nar_size);
        const total: f64 = @floatFromInt(self.closure_bytes);
        return own / total;
    }
};

fn sortedCopy(gpa: Allocator, store: *const Store, ids: []const PathId) Allocator.Error![]PathId {
    const copy = try gpa.dupe(PathId, ids);
    std.mem.sort(PathId, copy, store, struct {
        fn larger(s: *const Store, a: PathId, b: PathId) bool {
            if (s.paths[a].nar_size != s.paths[b].nar_size) {
                return s.paths[a].nar_size > s.paths[b].nar_size;
            }
            return std.mem.lessThan(u8, s.paths[a].name, s.paths[b].name);
        }
    }.larger);
    return copy;
}

/// Writes an OSC 52 clipboard sequence into `buf`.
///
/// The terminal is asked to set the clipboard; there is no reply and no way to
/// find out whether it agreed. Terminals that do not implement it, and those
/// that implement it but refuse without permission, both simply ignore the
/// sequence — which is why this is fire-and-forget rather than something with
/// an error to report.
pub fn clipboardSequence(buf: []u8, text: []const u8) error{NoSpaceLeft}![]const u8 {
    const prefix = "\x1b]52;c;";
    const terminator = "\x1b\\";

    const encoder = std.base64.standard.Encoder;
    const encoded_len = encoder.calcSize(text.len);
    if (prefix.len + encoded_len + terminator.len > buf.len) return error.NoSpaceLeft;

    @memcpy(buf[0..prefix.len], prefix);
    _ = encoder.encode(buf[prefix.len..][0..encoded_len], text);
    @memcpy(buf[prefix.len + encoded_len ..][0..terminator.len], terminator);

    return buf[0 .. prefix.len + encoded_len + terminator.len];
}

/// Enough for any store path plus the wrapper.
pub const max_clipboard_len = 512;

const testing = std.testing;

const sample =
    \\{
    \\  "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-app-1.0": {
    \\    "narSize": 100,
    \\    "deriver": "/nix/store/zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz-app-1.0.drv",
    \\    "references": [
    \\      "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-small-1.0",
    \\      "/nix/store/cccccccccccccccccccccccccccccccc-big-1.0"
    \\    ]
    \\  },
    \\  "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-small-1.0": {"narSize": 5, "references": []},
    \\  "/nix/store/cccccccccccccccccccccccccccccccc-big-1.0": {"narSize": 900, "references": []},
    \\  "/nix/store/dddddddddddddddddddddddddddddddd-other-1.0": {
    \\    "narSize": 1,
    \\    "references": ["/nix/store/cccccccccccccccccccccccccccccccc-big-1.0"]
    \\  },
    \\  "/nix/store/zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz-app-1.0.drv": {"narSize": 2, "references": []}
    \\}
;

const Fixture = struct {
    store: Store,
    graph: Graph,

    fn init() !*Fixture {
        const gpa = testing.allocator;
        const f = try gpa.create(Fixture);
        errdefer gpa.destroy(f);

        const owned = try gpa.dupe(u8, sample);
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

    fn id(self: *const Fixture, name: []const u8) PathId {
        for (self.store.paths, 0..) |p, i| {
            if (std.mem.eql(u8, p.name, name)) return @intCast(i);
        }
        unreachable;
    }
};

test "references and referrers come back largest first" {
    const f = try Fixture.init();
    defer f.deinit();

    var d = try Details.compute(testing.allocator, &f.store, &f.graph, f.id("app-1.0"));
    defer d.deinit();

    try testing.expectEqual(@as(usize, 2), d.references.len);
    try testing.expectEqualStrings("big-1.0", f.store.get(d.references[0]).name);
    try testing.expectEqualStrings("small-1.0", f.store.get(d.references[1]).name);

    try testing.expectEqual(@as(usize, 0), d.referrers.len);
}

test "a shared path knows what pulls it in" {
    const f = try Fixture.init();
    defer f.deinit();

    var d = try Details.compute(testing.allocator, &f.store, &f.graph, f.id("big-1.0"));
    defer d.deinit();

    try testing.expectEqual(@as(usize, 2), d.referrers.len);
    // app is 100, other is 1.
    try testing.expectEqualStrings("app-1.0", f.store.get(d.referrers[0]).name);
    try testing.expectEqualStrings("other-1.0", f.store.get(d.referrers[1]).name);
}

test "the closure counts each path once" {
    const f = try Fixture.init();
    defer f.deinit();

    var d = try Details.compute(testing.allocator, &f.store, &f.graph, f.id("app-1.0"));
    defer d.deinit();

    // app, small, big.
    try testing.expectEqual(@as(usize, 3), d.closure_paths);
    try testing.expectEqual(@as(u64, 1005), d.closure_bytes);
}

test "derivations are recognised" {
    const f = try Fixture.init();
    defer f.deinit();

    var package = try Details.compute(testing.allocator, &f.store, &f.graph, f.id("app-1.0"));
    defer package.deinit();
    try testing.expectEqual(Kind.package, package.kind);

    var drv = try Details.compute(testing.allocator, &f.store, &f.graph, f.id("app-1.0.drv"));
    defer drv.deinit();
    try testing.expectEqual(Kind.derivation, drv.kind);
    try testing.expectEqualStrings("derivation", drv.kind.label());
}

test "self share separates heavy paths from heavy closures" {
    const f = try Fixture.init();
    defer f.deinit();

    // app is 100 of a 1005 closure: it is not the big one, it drags one along.
    var app = try Details.compute(testing.allocator, &f.store, &f.graph, f.id("app-1.0"));
    defer app.deinit();
    try testing.expect(app.selfShare(&f.store) < 0.2);

    // big has no dependencies, so it is all of its own closure.
    var big = try Details.compute(testing.allocator, &f.store, &f.graph, f.id("big-1.0"));
    defer big.deinit();
    try testing.expectEqual(@as(f64, 1.0), big.selfShare(&f.store));
}

test "a leaf has an empty reference list rather than a missing one" {
    const f = try Fixture.init();
    defer f.deinit();

    var d = try Details.compute(testing.allocator, &f.store, &f.graph, f.id("small-1.0"));
    defer d.deinit();

    try testing.expectEqual(@as(usize, 0), d.references.len);
    try testing.expectEqual(@as(usize, 1), d.closure_paths);
    try testing.expectEqual(@as(u64, 5), d.closure_bytes);
}

test "the clipboard sequence is OSC 52 with base64 inside" {
    var buf: [max_clipboard_len]u8 = undefined;

    try testing.expectEqualStrings(
        "\x1b]52;c;aGVsbG8=\x1b\\",
        try clipboardSequence(&buf, "hello"),
    );
}

test "a real store path fits in the clipboard buffer" {
    var buf: [max_clipboard_len]u8 = undefined;
    const path = "/nix/store/l9zrw3z83jasvycbvwj48hhqna6jxi4w-nixos-system-nixos-26.05.13627.c56a87d8e41c";

    const sequence = try clipboardSequence(&buf, path);
    try testing.expect(std.mem.startsWith(u8, sequence, "\x1b]52;c;"));
    try testing.expect(std.mem.endsWith(u8, sequence, "\x1b\\"));

    // Round-trip, so the encoding is actually the path and not a prefix of it.
    const body = sequence["\x1b]52;c;".len .. sequence.len - 2];
    var decoded: [256]u8 = undefined;
    const decoder = std.base64.standard.Decoder;
    const len = try decoder.calcSizeForSlice(body);
    try decoder.decode(decoded[0..len], body);
    try testing.expectEqualStrings(path, decoded[0..len]);
}

test "a buffer too small is an error rather than a truncated sequence" {
    var buf: [8]u8 = undefined;
    try testing.expectError(
        error.NoSpaceLeft,
        clipboardSequence(&buf, "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-app-1.0"),
    );
}
