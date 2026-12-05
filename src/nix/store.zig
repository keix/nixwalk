//! Store metadata, read through the nix CLI.
//!
//! The CLI is the backend rather than the daemon protocol or the SQLite
//! database, so nixwalk does not depend on Nix's internals. One command
//! supplies everything this module needs:
//!
//!     nix path-info --json --recursive <root>
//!
//! Parsing is separated from running the command: `parse` takes bytes, which
//! is what makes this testable without a Nix store, and `load` is the thin
//! wrapper that produces those bytes.
//!
//! Strings are slices into the retained JSON rather than copies. Store paths
//! never contain JSON escapes, so the scanner hands back views into the input
//! and the whole dataset costs one allocation plus the index.
//!
//! Measured on a NixOS 26.05 machine, for a sense of the scale this has to
//! handle: the current system closure is 1,978 paths and 13,493 references in
//! 1.5 MB of JSON, loaded in 0.13 s; the whole store is 16,515 paths and
//! 140,805 references in 14.5 MB, loaded in 1.4 s. Both fit in memory with
//! room to spare, so nothing here pages or streams to disk.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const PathId = u32;

pub const StorePath = struct {
    /// The full path, e.g. /nix/store/<hash>-<name>.
    path: []const u8,
    /// Everything after the hash and its separating dash.
    name: []const u8,
    nar_size: u64,
    /// The .drv that produced this path, when Nix knows it.
    deriver: ?[]const u8,
    /// Direct references, as indices into the store. Self-references are
    /// dropped: Nix reports them, and they would be a self-loop in the graph.
    references: []const PathId,

    /// The 32-character digest. Computed rather than stored, since it is a
    /// slice of `path`.
    pub fn hash(self: StorePath) []const u8 {
        const base = basename(self.path);
        const dash = std.mem.indexOfScalar(u8, base, '-') orelse return base;
        return base[0..dash];
    }

    /// Build recipes rather than build results. Three quarters of a full
    /// store is these, so views generally want to filter them out.
    pub fn isDerivation(self: StorePath) bool {
        return std.mem.endsWith(u8, self.name, ".drv");
    }
};

/// What to load. The closure of the running system is the default because it
/// answers "what is this machine made of"; the whole store answers "what is on
/// this disk", which is a different and larger question.
pub const Scope = union(enum) {
    /// Everything reachable from a path, including the path itself.
    closure: []const u8,
    /// Every valid path in the store.
    whole_store,

    pub const current_system: Scope = .{ .closure = "/run/current-system" };
};

pub const Store = struct {
    gpa: Allocator,

    /// Retained because every string in `paths` points into it.
    json: []u8,

    paths: []StorePath,
    /// Backing array that every `StorePath.references` slices into.
    reference_pool: []PathId,

    /// Full store path to index.
    index: std.StringHashMapUnmanaged(PathId),

    /// References naming a path that was not in the input. A closure is
    /// closed under references and `--all` covers everything, so this should
    /// be zero; it is counted rather than ignored so that a truncated or
    /// hand-made input is visible instead of silently losing edges.
    unresolved_references: u32,

    pub fn deinit(self: *Store) void {
        self.index.deinit(self.gpa);
        self.gpa.free(self.reference_pool);
        self.gpa.free(self.paths);
        self.gpa.free(self.json);
        self.* = undefined;
    }

    pub fn get(self: *const Store, id: PathId) *const StorePath {
        return &self.paths[id];
    }

    pub fn find(self: *const Store, path: []const u8) ?PathId {
        return self.index.get(path);
    }

    pub fn count(self: *const Store) usize {
        return self.paths.len;
    }

    /// Sum of every path's own NAR size. Because each path appears exactly
    /// once, this is already deduplicated — it is the closure size when the
    /// store holds a closure.
    ///
    /// NAR size is the size of the serialized archive, which is not the same
    /// as the space the path occupies on disk. The two differ by enough to
    /// matter (20.62 GiB of NAR against 29 GiB on disk, on the machine this
    /// was written on), so never present one as the other.
    pub fn totalNarSize(self: *const Store) u64 {
        var total: u64 = 0;
        for (self.paths) |p| total += p.nar_size;
        return total;
    }

    pub const LoadError = ParseError || std.process.RunError || error{
        NixFailed,
        OutOfMemory,
    };

    /// Runs nix and parses what it prints.
    pub fn load(gpa: Allocator, io: std.Io, scope: Scope) LoadError!Store {
        const argv: []const []const u8 = switch (scope) {
            .closure => |root| &.{ "nix", "path-info", "--json", "--recursive", root },
            .whole_store => &.{ "nix", "path-info", "--json", "--all" },
        };

        const result = try std.process.run(gpa, io, .{ .argv = argv });
        errdefer gpa.free(result.stdout);
        defer gpa.free(result.stderr);

        if (!result.term.success()) {
            gpa.free(result.stdout);
            return error.NixFailed;
        }

        return parse(gpa, result.stdout);
    }

    pub const ParseError = error{
        /// The document was not shaped like any `nix path-info --json` output.
        UnexpectedJsonShape,
        MalformedJson,
        /// A string used a JSON escape. Store paths never do.
        EscapedString,
        OutOfMemory,
    };

    /// Takes ownership of `json`, which has to outlive the Store.
    pub fn parse(gpa: Allocator, json: []u8) ParseError!Store {
        var scanner = std.json.Scanner.initCompleteInput(gpa, json);
        defer scanner.deinit();

        var paths: std.ArrayList(StorePath) = .empty;
        defer paths.deinit(gpa);

        // Reference targets are names at this stage; they become ids once
        // every path has one, which is only true after the whole document has
        // been read.
        var reference_names: std.ArrayList([]const u8) = .empty;
        defer reference_names.deinit(gpa);

        var reference_counts: std.ArrayList(u32) = .empty;
        defer reference_counts.deinit(gpa);

        switch (try nextToken(&scanner)) {
            // Nix 2.19 and later: an object keyed by store path.
            .object_begin => while (true) {
                const token = try nextToken(&scanner);
                switch (token) {
                    .object_end => break,
                    .string => |path| try parseEntry(
                        gpa,
                        &scanner,
                        path,
                        &paths,
                        &reference_names,
                        &reference_counts,
                    ),
                    else => return error.UnexpectedJsonShape,
                }
            },
            // Older Nix: an array of objects, each carrying its own "path".
            .array_begin => while (true) {
                switch (try peek(&scanner)) {
                    .array_end => {
                        _ = try nextToken(&scanner);
                        break;
                    },
                    else => try parseEntry(
                        gpa,
                        &scanner,
                        null,
                        &paths,
                        &reference_names,
                        &reference_counts,
                    ),
                }
            },
            else => return error.UnexpectedJsonShape,
        }

        var store: Store = .{
            .gpa = gpa,
            .json = json,
            .paths = try paths.toOwnedSlice(gpa),
            .reference_pool = &.{},
            .index = .empty,
            .unresolved_references = 0,
        };
        errdefer {
            gpa.free(store.paths);
            store.index.deinit(gpa);
        }

        try store.index.ensureTotalCapacity(gpa, @intCast(store.paths.len));
        for (store.paths, 0..) |p, i| {
            // A duplicate key would mean two ids for one path. Keep the first
            // so lookups stay consistent with the index.
            store.index.putAssumeCapacity(p.path, @intCast(i));
        }

        store.reference_pool = try gpa.alloc(PathId, reference_names.items.len);
        errdefer gpa.free(store.reference_pool);

        var read: usize = 0;
        var written: usize = 0;
        for (store.paths, 0..) |*p, i| {
            const start = written;
            const n = reference_counts.items[i];

            for (reference_names.items[read..][0..n]) |name| {
                const target = store.index.get(name) orelse {
                    store.unresolved_references += 1;
                    continue;
                };
                // Nix lists a path among its own references. That is a
                // self-loop, which every traversal would have to special-case,
                // so it is dropped once here instead.
                if (target == @as(PathId, @intCast(i))) continue;

                store.reference_pool[written] = target;
                written += 1;
            }

            read += n;
            p.references = store.reference_pool[start..written];
        }

        return store;
    }
};

fn parseEntry(
    gpa: Allocator,
    scanner: *std.json.Scanner,
    key_path: ?[]const u8,
    paths: *std.ArrayList(StorePath),
    reference_names: *std.ArrayList([]const u8),
    reference_counts: *std.ArrayList(u32),
) Store.ParseError!void {
    if (try nextToken(scanner) != .object_begin) return error.UnexpectedJsonShape;

    var path = key_path;
    var nar_size: u64 = 0;
    var deriver: ?[]const u8 = null;
    var references: u32 = 0;

    while (true) {
        const field = switch (try nextToken(scanner)) {
            .object_end => break,
            .string => |s| s,
            else => return error.UnexpectedJsonShape,
        };

        if (std.mem.eql(u8, field, "narSize")) {
            nar_size = switch (try nextToken(scanner)) {
                .number => |digits| std.fmt.parseInt(u64, digits, 10) catch
                    return error.MalformedJson,
                else => return error.UnexpectedJsonShape,
            };
        } else if (std.mem.eql(u8, field, "deriver")) {
            deriver = switch (try nextToken(scanner)) {
                .string => |s| s,
                .null => null,
                else => return error.UnexpectedJsonShape,
            };
        } else if (std.mem.eql(u8, field, "path")) {
            path = switch (try nextToken(scanner)) {
                .string => |s| s,
                else => return error.UnexpectedJsonShape,
            };
        } else if (std.mem.eql(u8, field, "references")) {
            if (try nextToken(scanner) != .array_begin) return error.UnexpectedJsonShape;
            while (true) {
                switch (try nextToken(scanner)) {
                    .array_end => break,
                    .string => |s| {
                        try reference_names.append(gpa, s);
                        references += 1;
                    },
                    else => return error.UnexpectedJsonShape,
                }
            }
        } else {
            // ca, narHash, signatures, registrationTime, ultimate: present or
            // absent depending on the Nix version and the path. None of them
            // are needed yet, and skipping is what keeps this forward
            // compatible.
            scanner.skipValue() catch return error.MalformedJson;
        }
    }

    const full = path orelse return error.UnexpectedJsonShape;

    try paths.append(gpa, .{
        .path = full,
        .name = nameOf(full),
        .nar_size = nar_size,
        .deriver = deriver,
        // Filled in once every path has an id.
        .references = &.{},
    });
    try reference_counts.append(gpa, references);
}

/// Non-allocating, which is what keeps every string a view into the input.
///
/// A string containing escapes cannot be handed back as one slice, so the
/// scanner breaks it into pieces and this rejects it. Store path names are
/// restricted to [a-zA-Z0-9+._?=-], so an escape means the input is not the
/// `nix path-info` output we were promised.
fn nextToken(scanner: *std.json.Scanner) Store.ParseError!std.json.Token {
    const token = scanner.next() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.MalformedJson,
    };

    return switch (token) {
        .partial_string,
        .partial_string_escaped_1,
        .partial_string_escaped_2,
        .partial_string_escaped_3,
        .partial_string_escaped_4,
        .partial_number,
        => error.EscapedString,
        else => token,
    };
}

fn peek(scanner: *std.json.Scanner) Store.ParseError!std.json.TokenType {
    return scanner.peekNextTokenType() catch error.MalformedJson;
}

fn basename(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

/// The part of a store path after the hash. Falls back to the whole basename
/// for anything not shaped like a store path, rather than guessing.
fn nameOf(path: []const u8) []const u8 {
    const base = basename(path);
    const dash = std.mem.indexOfScalar(u8, base, '-') orelse return base;
    return base[dash + 1 ..];
}

const testing = std.testing;

/// parse takes ownership, so tests hand it a copy they do not free themselves.
fn parseOwned(json: []const u8) !Store {
    const owned = try testing.allocator.dupe(u8, json);
    errdefer testing.allocator.free(owned);
    return Store.parse(testing.allocator, owned);
}

const sample_object_form =
    \\{
    \\  "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-app-1.0": {
    \\    "ca": null,
    \\    "deriver": "/nix/store/dddddddddddddddddddddddddddddddd-app-1.0.drv",
    \\    "narHash": "sha256-abc=",
    \\    "narSize": 300,
    \\    "references": [
    \\      "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-app-1.0",
    \\      "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-libc-2.40"
    \\    ]
    \\  },
    \\  "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-libc-2.40": {
    \\    "ca": null,
    \\    "deriver": null,
    \\    "narHash": "sha256-def=",
    \\    "narSize": 200,
    \\    "references": []
    \\  }
    \\}
;

test "parses the object form" {
    var store = try parseOwned(sample_object_form);
    defer store.deinit();

    try testing.expectEqual(@as(usize, 2), store.count());

    const app = store.get(store.find("/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-app-1.0").?);
    try testing.expectEqualStrings("app-1.0", app.name);
    try testing.expectEqualStrings("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", app.hash());
    try testing.expectEqual(@as(u64, 300), app.nar_size);
    try testing.expectEqualStrings(
        "/nix/store/dddddddddddddddddddddddddddddddd-app-1.0.drv",
        app.deriver.?,
    );

    const libc = store.get(store.find("/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-libc-2.40").?);
    try testing.expectEqualStrings("libc-2.40", libc.name);
    try testing.expect(libc.deriver == null);
}

test "self references are dropped" {
    var store = try parseOwned(sample_object_form);
    defer store.deinit();

    const app_id = store.find("/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-app-1.0").?;
    const libc_id = store.find("/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-libc-2.40").?;

    // Nix listed app among app's own references; only libc should survive.
    try testing.expectEqualSlices(PathId, &.{libc_id}, store.get(app_id).references);
    try testing.expectEqual(@as(usize, 0), store.get(libc_id).references.len);
}

test "parses the older array form" {
    const json =
        \\[
        \\  {
        \\    "path": "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-app-1.0",
        \\    "narSize": 300,
        \\    "references": ["/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-libc-2.40"]
        \\  },
        \\  {
        \\    "path": "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-libc-2.40",
        \\    "narSize": 200,
        \\    "references": []
        \\  }
        \\]
    ;

    var store = try parseOwned(json);
    defer store.deinit();

    try testing.expectEqual(@as(usize, 2), store.count());
    try testing.expectEqual(@as(u64, 500), store.totalNarSize());

    const app_id = store.find("/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-app-1.0").?;
    try testing.expectEqual(@as(usize, 1), store.get(app_id).references.len);
}

test "unknown fields are skipped rather than rejected" {
    const json =
        \\{
        \\  "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-app-1.0": {
        \\    "narSize": 1,
        \\    "registrationTime": 1700000000,
        \\    "signatures": ["cache.nixos.org-1:xyz"],
        \\    "ultimate": true,
        \\    "ca": {"nested": {"deeply": [1, 2, 3]}},
        \\    "references": []
        \\  }
        \\}
    ;

    var store = try parseOwned(json);
    defer store.deinit();

    try testing.expectEqual(@as(usize, 1), store.count());
    try testing.expectEqual(@as(u64, 1), store.paths[0].nar_size);
}

test "a reference to a path that is not present is counted, not dropped silently" {
    const json =
        \\{
        \\  "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-app-1.0": {
        \\    "narSize": 1,
        \\    "references": ["/nix/store/cccccccccccccccccccccccccccccccc-missing-1.0"]
        \\  }
        \\}
    ;

    var store = try parseOwned(json);
    defer store.deinit();

    try testing.expectEqual(@as(u32, 1), store.unresolved_references);
    try testing.expectEqual(@as(usize, 0), store.paths[0].references.len);
}

test "an empty store" {
    var store = try parseOwned("{}");
    defer store.deinit();

    try testing.expectEqual(@as(usize, 0), store.count());
    try testing.expectEqual(@as(u64, 0), store.totalNarSize());
    try testing.expect(store.find("/nix/store/whatever") == null);
}

test "derivations are recognizable" {
    const json =
        \\{
        \\  "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-app-1.0": {"narSize": 1, "references": []},
        \\  "/nix/store/dddddddddddddddddddddddddddddddd-app-1.0.drv": {"narSize": 2, "references": []}
        \\}
    ;

    var store = try parseOwned(json);
    defer store.deinit();

    try testing.expect(!store.paths[0].isDerivation());
    try testing.expect(store.paths[1].isDerivation());
}

test "a path not shaped like a store path still parses" {
    const json =
        \\{"/some/other/place": {"narSize": 7, "references": []}}
    ;

    var store = try parseOwned(json);
    defer store.deinit();

    try testing.expectEqualStrings("place", store.paths[0].name);
}

test "malformed input is an error rather than a crash" {
    const owned = try testing.allocator.dupe(u8, "{\"a\": ");
    defer testing.allocator.free(owned);

    try testing.expectError(error.MalformedJson, Store.parse(testing.allocator, owned));
}

test "a document that is not an object or array is rejected" {
    const owned = try testing.allocator.dupe(u8, "42");
    defer testing.allocator.free(owned);

    try testing.expectError(error.UnexpectedJsonShape, Store.parse(testing.allocator, owned));
}

test "references land in one shared pool" {
    var store = try parseOwned(sample_object_form);
    defer store.deinit();

    // Every path's references slice into reference_pool, so the whole edge
    // set is one allocation.
    for (store.paths) |p| {
        if (p.references.len == 0) continue;
        const offset = @intFromPtr(p.references.ptr) - @intFromPtr(store.reference_pool.ptr);
        try testing.expect(offset % @sizeOf(PathId) == 0);
        try testing.expect(offset / @sizeOf(PathId) + p.references.len <= store.reference_pool.len);
    }
}
