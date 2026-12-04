{
  description = "nixwalk — a terminal-native explorer for NixOS, written in Zig";

  # One input, no transitive flake inputs. The project's only runtime
  # dependency is the `nix` CLI itself; keep the build side just as thin.
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];

      # Avoid flake-utils: genAttrs is all this needs.
      forAllSystems =
        f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      packages = forAllSystems (pkgs: rec {
        nixwalk = pkgs.stdenv.mkDerivation {
          pname = "nixwalk";
          version = "0.1.0-dev";

          src = self;

          # zig.hook sets ZIG_GLOBAL_CACHE_DIR and wires up the standard
          # configure/build/install/check phases for `zig build`.
          nativeBuildInputs = [ pkgs.zig.hook ];

          # No linked libraries. tty.zig talks to the kernel directly and
          # the Nix backend is invoked as a subprocess, not linked.
          buildInputs = [ ];

          meta = {
            description = "A terminal-native explorer for NixOS";
            homepage = "https://github.com/keix/nixwalk";
            license = nixpkgs.lib.licenses.mit;
            mainProgram = "nixwalk";
            platforms = nixpkgs.lib.platforms.unix;
          };
        };

        default = nixwalk;
      });

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          name = "nixwalk";

          packages = [
            pkgs.zig
            pkgs.zls
          ];

          # `zig build` wants a writable cache. Without this it falls back to
          # $HOME, which is read-only in some sandboxes.
          shellHook = ''
            export ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-cache/global"
            echo "nixwalk devShell — zig $(zig version)"
          '';
        };
      });

      formatter = forAllSystems (pkgs: pkgs.nixfmt-rfc-style);
    };
}
