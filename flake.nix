{
  description = "k3-weather: weather + MBTA display for a jailbroken Kindle 3";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    # Nightly Zig builds. `nix flake update zig` moves to the newest master;
    # ziglang.org deletes old nightlies after a while, so an old lock may
    # eventually stop building and need that update.
    zig = {
      url = "github:mitchellh/zig-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    { self, nixpkgs, zig }:
    let
      forAllSystems = nixpkgs.lib.genAttrs [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];
    in
    {
      # `nix develop`, then `zig build --release=small` for the Kindle build
      # or `zig build preview -- --png out.png` for a desktop preview.
      devShells = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          default = pkgs.mkShell {
            packages = [
              zig.packages.${system}.master
            ]
            # qemu-arm runs the Kindle build for test/sim.sh.
            ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.qemu-user ];
          };
        }
      );
    };
}
