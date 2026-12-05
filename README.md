# nixwalk

*Walk your system.*

A terminal-native explorer for NixOS, written in Zig.

A Nix store is a directed acyclic graph, not a list of packages. The same glibc
is referenced by hundreds of things, and that sharing is what makes a closure
smaller than the sum of its parts. nixwalk keeps the graph a graph and lets you
walk it: what a path pulls in, what pulls it in, and how much of the disk any
of it actually accounts for.

Read-only. nixwalk never changes the state of your store.

## Running

```
nixwalk                 the closure of /run/current-system
nixwalk <path>          the closure of any store path
nixwalk --store         every path in the store
```

| Option | |
|---|---|
| `--no-color` | leave colours to the terminal; `NO_COLOR` does the same |
| `-h`, `--help` | usage |

Derivations (`.drv`) are left out. They are build recipes rather than build
results, and three quarters of a full store is them.

## Keys

Press `?` in the app for the same list, filtered to the view you are in.

| Key | |
|---|---|
| `↓` `j` / `↑` `k` | move the selection, or scroll the lists in Detail |
| `→` `l` | open a node, or step into an open one |
| `←` `h` | close a node, or step out to its parent |
| `Enter` | toggle a tree node, or re-centre the graph on the selected one |
| `+` `-` | how far out the graph reaches |
| `r` | turn the graph round: referrers instead of references |
| `Home` `g` / `End` `G` | first / last |
| `PgDn` `C-d` / `PgUp` `C-u` | half a page |
| `y` | copy the selected store path (OSC 52) |
| `1` `2` `3` | Tree, Graph, Detail |
| `?` | these keys |
| `q` `C-c` | quit |

The bindings, the hint along the bottom and the `?` overlay all come from one
table in `src/keymap.zig`, so they cannot disagree.

## What it shows

**Tree** walks the references from the roots — the paths nothing in scope
refers to, which for a closure is the single path you asked about. Expansion is
lazy, because the fully expanded tree is not a tree: glibc appears 1,090 times
in a typical system closure. A path that has already been drawn is marked `↻`
rather than hidden, since the sharing is the interesting part.

**Detail** shows one path in full: its hash, its size, the size of its closure,
how much of that closure is the path itself, and both reference lists.

Referrer counts are labelled *(in scope)*. With a closure loaded, a count is
within that closure and is not the store-wide number.

Sizes are NAR sizes — the size of the serialized archive, which is not the same
as the space a path occupies on disk. On the machine this was written on the
whole store is 20.6 GiB of NAR against 29 GiB on disk.

**Graph** draws the neighbourhood of one path in ranks by distance, so a
shared library appears once however many ways there are to reach it. `+` and
`-` change how far out it goes, `r` turns it round to follow referrers, and
Enter re-centres on the selected node, which is how you get further out than
the depth allows.

It says what it could not draw: nodes that did not fit in a rank, and edges
that do not run between consecutive ranks and so have nowhere to be drawn.

## Building

```
nix develop        zig 0.17.1 and zls
zig build          ./zig-out/bin/nixwalk
zig build test
nix build          ./result/bin/nixwalk
```

The only runtime dependency is the `nix` CLI. Nothing is linked; the store is
read by running `nix path-info --json`, so nixwalk does not depend on Nix's
internals.

Linux only for now: the window size and resize notification go through
`TIOCGWINSZ` and `signalfd`.

## Layout

```
src/
├── main.zig          arguments, loading, terminal setup and teardown
├── app.zig           state and the event loop
├── keymap.zig        every binding, in one table
├── theme.zig         the palette
├── nix/
│   ├── store.zig     store metadata, via the nix CLI
│   └── graph.zig     references, referrers, closures, paths, diffs
├── terminal/
│   ├── tty.zig       termios, raw mode, window size
│   ├── ansi.zig      VT sequences
│   ├── input.zig     bytes to key events
│   └── renderer.zig  cell grid and diff painting
└── views/
    ├── tree.zig      the tree projection
    └── inspector.zig what there is to say about one path
```

Each layer knows less than the one above it. `nix/` does not know there is a
terminal; `terminal/` does not know there is a Nix store.

## License

MIT.
