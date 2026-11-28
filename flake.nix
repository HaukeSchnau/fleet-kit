{
  description = "fleet-kit: a fleet of machines as a TypeScript model, with checks, diagrams and an explorer";

  inputs.nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forAll = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      example = builtins.fromJSON (builtins.readFile ./example/fleet.json);
      src = lib.fileset.toSource {
        root = ./.;
        fileset = lib.fileset.unions [
          ./model
          ./generators
          ./explorer
          ./example
          ./node.d.ts
          ./package.json
          ./tsconfig.json
        ];
      };
      inSource =
        pkgs: name: inputs: script:
        pkgs.runCommand name { nativeBuildInputs = inputs; } ''
          cp -r ${src} source
          chmod -R u+w source
          cd source
          ${script}
        '';
    in
    {
      packages = forAll (pkgs: {
        # Every view of the example as D2 and SVG. d2 lays out with ELK, which gives the same bytes
        # for the same input, so `nix build .#diagrams --rebuild` checks the output is deterministic.
        diagrams = inSource pkgs "example-diagrams" [ pkgs.nodejs pkgs.d2 ] ''
          node generators/diagrams.ts example/fleet.json $out
          for f in $out/*.d2; do
            d2 --layout=elk --pad 10 "$f" "''${f%.d2}.svg" 2>/dev/null
          done
        '';

        # The explorer, a static page that renders the example's fleet.json.
        explorer = inSource pkgs "example-explorer" [ pkgs.typescript ] ''
          tsc --ignoreConfig generators/views.ts generators/d2.ts --outDir $out/lib --rootDir . \
            --target es2022 --module es2022 --moduleResolution bundler --strict --types "" \
            --allowImportingTsExtensions --rewriteRelativeImportExtensions
          cp explorer/index.html explorer/explorer.js example/fleet.json $out/
        '';
      });

      checks = forAll (pkgs: {
        # Types, and an example/fleet.json that is fresh and has no errors.
        lint = inSource pkgs "fleet-kit-lint" [ pkgs.nodejs pkgs.typescript ] ''
          tsc -p .
          node example/build.ts --check
          touch $out
        '';

        # The realizers' model module gives every example host its entry of fleet.json.
        realizers = pkgs.writeText "example-realizers.json" (
          builtins.toJSON (
            lib.mapAttrs (
              name: _:
              (lib.evalModules {
                modules = [
                  ./realizers/model.nix
                  {
                    fleetModel = {
                      resolved = example;
                      host = name;
                    };
                  }
                ];
              }).config.fleetModel.self.platform
            ) example.hosts
          )
        );

        # The NixOS realizer gives each class desk budgets a slice, the batch's members below the
        # batch's, that a later switch may drop without stopping it, and keeps a batch member there
        # when a module points it elsewhere.
        realizer-slices =
          let
            eval =
              extra:
              (lib.evalModules {
                modules = [
                  ./realizers/model.nix
                  ./realizers/nixos
                  {
                    fleetModel = {
                      resolved = example;
                      host = "desk";
                    };
                  }
                  # The NixOS options the realizer sets.
                  {
                    options.systemd.slices = lib.mkOption {
                      type = lib.types.attrsOf (
                        lib.types.submodule {
                          options.sliceConfig = lib.mkOption { type = lib.types.attrs; };
                          options.unitConfig = lib.mkOption { type = lib.types.attrs; };
                        }
                      );
                    };
                    options.assertions = lib.mkOption { type = lib.types.listOf lib.types.attrs; };
                  }
                  extra
                ];
              }).config;
            desk = eval { };
            slices = lib.mapAttrs (_: s: s.sliceConfig) desk.systemd.slices;
            stoppable = lib.attrNames (
              lib.filterAttrs (_: s: s.unitConfig.X-StopOnRemoval or true) desk.systemd.slices
            );
            failed = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);
            moved = eval { fleetModel.slices.agents.unit = "user"; };
            strayed = eval { fleetModel.slices.ci.unit = "elsewhere"; };
            problems =
              lib.optional (
                lib.attrNames slices != [
                  "fleet-agents"
                  "fleet-batch"
                  "fleet-batch-builds"
                  "fleet-batch-ci"
                  "fleet-services"
                ]
              ) "slices are ${toString (lib.attrNames slices)}"
              ++ lib.optional (
                (slices.fleet-batch-builds or { }) ? MemoryHigh || (slices.fleet-batch or { }) ? MemoryHigh
              ) "an unthrottled class has a MemoryHigh"
              ++ lib.optional (
                (slices.fleet-agents.MemoryMax or null) != "17179869184"
              ) "agents' MemoryMax isn't 16G"
              ++ lib.optional (
                desk.fleetModel.slices.ci.slots != 3
              ) "ci has ${toString desk.fleetModel.slices.ci.slots} slots, not 6G / 2G"
              ++ lib.optional (failed desk != [ ]) "desk fails ${toString (failed desk)}"
              ++ lib.optional (stoppable != [ ]) "a later switch that drops ${toString stoppable} would stop it"
              ++ lib.optional (
                !(moved.systemd.slices ? user) || moved.systemd.slices ? fleet-agents
              ) "agents didn't move to user.slice"
              ++ lib.optional (failed strayed == [ ]) "a batch member left the batch unnoticed";
          in
          pkgs.runCommand "realizer-slices" { problems = lib.concatStringsSep "\n" problems; } ''
            if [[ -n "$problems" ]]; then
              printf '%s\n' "$problems" >&2
              exit 1
            fi
            touch $out
          '';

        inherit (self.packages.${pkgs.stdenv.hostPlatform.system}) diagrams explorer;
      });

      devShells = forAll (pkgs: {
        default = pkgs.mkShellNoCC {
          packages = [
            pkgs.nodejs
            pkgs.typescript
            pkgs.d2
          ];
        };
      });
    };
}
