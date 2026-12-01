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
        # Types, the build's tests, and an example/fleet.json that is fresh and has no errors.
        lint = inSource pkgs "fleet-kit-lint" [ pkgs.nodejs pkgs.typescript ] ''
          tsc -p .
          node model/build-test.ts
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
        # when a module points it elsewhere. It refuses a unit that keeps running below a class's
        # MemoryHigh, such as a CI agent beside its jobs.
        realizer-slices =
          let
            eval =
              extra:
              (lib.evalModules {
                modules = [
                  ./realizers/model.nix
                  ./realizers/nixos/slices.nix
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
                          options.sliceConfig = lib.mkOption {
                            type = lib.types.attrs;
                            default = { };
                          };
                          options.unitConfig = lib.mkOption {
                            type = lib.types.attrs;
                            default = { };
                          };
                        }
                      );
                    };
                    options.systemd.services = lib.mkOption {
                      default = { };
                      type = lib.types.attrsOf (
                        lib.types.submodule {
                          options = {
                            enable = lib.mkOption { default = true; };
                            wantedBy = lib.mkOption { default = [ ]; };
                            requiredBy = lib.mkOption { default = [ ]; };
                            serviceConfig = lib.mkOption {
                              type = lib.types.attrs;
                              default = { };
                            };
                          };
                        }
                      );
                    };
                    options.assertions = lib.mkOption { type = lib.types.listOf lib.types.attrs; };
                  }
                  extra
                ];
              }).config;
            desk = eval { };
            # A unit that keeps running, such as a CI agent, and a job of its in a slice of their own.
            agent = slice: {
              wantedBy = [ "multi-user.target" ];
              serviceConfig = {
                Restart = "always";
                Slice = slice;
              };
            };
            job.serviceConfig.Slice = "fleet-batch-ci-jobs.slice";
            jobsHigh.systemd.slices.fleet-batch-ci-jobs.sliceConfig.MemoryHigh = "4G";
            # The agent beside its jobs, below the class's MemoryHigh; systemd takes the last Slice=.
            together = eval {
              systemd.services = {
                agent = agent [
                  "system.slice"
                  "fleet-batch-ci.slice"
                ];
                "job@" = job;
              };
            };
            apart = eval {
              systemd.services = {
                agent = agent "system.slice";
                "job@" = job;
              };
            };
            # Only the jobs' slice takes the class's MemoryHigh, so a unit that keeps running may stay
            # in the class, but not below the jobs'.
            jobsThrottled =
              slice:
              eval {
                imports = [ jobsHigh ];
                fleetModel.slices.ci.high = null;
                systemd.services = {
                  agent = agent slice;
                  "job@" = job;
                };
              };
            inClass = jobsThrottled "fleet-batch-ci.slice";
            inJobs = jobsThrottled "fleet-batch-ci-jobs.slice";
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
              ++ lib.optional (failed strayed == [ ]) "a batch member left the batch unnoticed"
              ++ lib.optional (failed together == [ ]) "an agent below ci's MemoryHigh passed"
              ++ lib.optional (failed apart != [ ]) "an agent outside the class fails ${toString (failed apart)}"
              ++ lib.optional (
                inClass.systemd.slices.fleet-batch-ci.sliceConfig ? MemoryHigh
              ) "ci's slice kept its MemoryHigh with high = null"
              ++ lib.optional (
                failed inClass != [ ]
              ) "an agent in an unthrottled ci slice fails ${toString (failed inClass)}"
              ++ lib.optional (failed inJobs == [ ]) "an agent below the jobs' MemoryHigh passed";
          in
          pkgs.runCommand "realizer-slices" { problems = lib.concatStringsSep "\n" problems; } ''
            if [[ -n "$problems" ]]; then
              printf '%s\n' "$problems" >&2
              exit 1
            fi
            touch $out
          '';

        # The NixOS realizer refuses a host whose deploy probes a unit it doesn't have, or has disabled.
        realizer-health =
          let
            eval =
              units:
              (lib.evalModules {
                modules = [
                  ./realizers/model.nix
                  ./realizers/nixos/health.nix
                  {
                    fleetModel = {
                      resolved = example;
                      host = "core";
                    };
                  }
                  # The NixOS options the realizer reads and sets.
                  {
                    options.systemd.units = lib.mkOption {
                      type = lib.types.attrsOf (
                        lib.types.submodule { options.enable = lib.mkOption { default = true; }; }
                      );
                      default = { };
                    };
                    options.assertions = lib.mkOption { type = lib.types.listOf lib.types.attrs; };
                    config.systemd.units = units;
                  }
                ];
              }).config;
            failed = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);
            both = {
              "forge.service" = { };
              "sshd.service" = { };
            };
            problems =
              lib.optional (failed (eval both) != [ ]) "core fails ${toString (failed (eval both))}"
              ++ lib.optional (
                failed (eval { "sshd.service" = { }; }) != [
                  "fleet.json: forge@core probes forge.service, which core doesn't have"
                ]
              ) "a missing unit of forge@core passed or reads ${toString (failed (eval { "sshd.service" = { }; }))}"
              ++ lib.optional (
                failed (eval (both // { "sshd.service".enable = false; })) == [ ]
              ) "a disabled unit passed";
          in
          pkgs.runCommand "realizer-health" { problems = lib.concatStringsSep "\n" problems; } ''
            if [[ -n "$problems" ]]; then
              printf '%s\n' "$problems" >&2
              exit 1
            fi
            touch $out
          '';

        # The routes realizer gives edge's plain route a Caddy site, and refuses edge when its Caddy
        # serves a site nothing declares, misses a declared one, or is off.
        realizer-routes =
          let
            eval =
              {
                resolved ? example,
                sites ? [ "www.example.net" ],
                raw ? [ "*.example.net" ],
                on ? true,
              }:
              (lib.evalModules {
                modules = [
                  ./realizers/model.nix
                  ./realizers/nixos/routes.nix
                  {
                    fleetModel = {
                      inherit resolved;
                      host = "edge";
                    };
                  }
                  # The Projects SDK's contract and Caddy, as far as the realizer uses them. The website
                  # serves its files from a site of its own, and the host's wildcard is a raw site.
                  (
                    { config, ... }:
                    {
                      options.fleet.services.caddy.virtualHosts = lib.mkOption { type = lib.types.attrsOf lib.types.attrs; };
                      options.fleet.services.caddy.rawSites = lib.mkOption { };
                      options.services.caddy = lib.mkOption { };
                      options.assertions = lib.mkOption { type = lib.types.listOf lib.types.attrs; };
                      config.fleet.services.caddy.virtualHosts = lib.genAttrs sites (_: { });
                      config.fleet.services.caddy.rawSites = lib.genAttrs raw (siteLabel: { inherit siteLabel; });
                      config.services.caddy = {
                        enable = on;
                        virtualHosts = lib.mapAttrs (hostName: _: {
                          inherit hostName;
                          serverAliases = [ ];
                        }) config.fleet.services.caddy.virtualHosts;
                      };
                    }
                  )
                ];
              }).config;
            failed = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);
            # ci's route with other fields.
            ci = fields: {
              resolved = lib.recursiveUpdate example {
                hosts.edge.routes = map (r: if r.fqdn == "ci.example.net" then r // fields else r) example.hosts.edge.routes;
              };
            };
            site = c: c.fleet.services.caddy.virtualHosts."ci.example.net" or null;
            expect = name: got: want: lib.optional (got != want) "${name}: got ${builtins.toJSON got}, expected ${builtins.toJSON want}";
            problems =
              expect "the plain route's site" (site (eval { })) {
                backend.port = 8080;
                tailscaleOnly = true;
              }
              ++ expect "edge as declared" (failed (eval { })) [ ]
              ++ expect "a public route" (site (eval (ci { visibility = "public"; }))).tailscaleOnly false
              ++ expect "a local route" (site (eval (ci { visibility = "local"; }))).sourceRanges [
                "127.0.0.1/32"
                "::1/128"
              ]
              ++ expect "a custom route" (failed (eval (ci { custom = "signs in first"; }))) [
                "fleet.json: ci@edge declares ci.example.net, which edge's Caddy doesn't serve"
              ]
              ++ expect "a site nothing declares" (failed (eval { sites = [ "www.example.net" "old.example.net" ]; })) [
                "fleet.json: edge's Caddy serves old.example.net, which nothing on edge declares"
              ]
              ++ expect "the host's wildcard missing" (failed (eval { raw = [ ]; })) [
                "fleet.json: host:edge declares *.example.net, which edge's Caddy doesn't serve"
              ]
              ++ expect "Caddy off" (failed (eval { on = false; })) [
                "fleet.json: edge declares ci.example.net www.example.net *.example.net, but its Caddy is off"
              ];
          in
          pkgs.runCommand "realizer-routes" { problems = lib.concatStringsSep "\n" problems; } ''
            if [[ -n "$problems" ]]; then
              printf '%s\n' "$problems" >&2
              exit 1
            fi
            touch $out
          '';

        # The backup's scripts: staging copies, the walk leaves out what restic leaves out, and the
        # check finds live databases that nothing declares.
        realizer-backup-scripts =
          pkgs.runCommand "realizer-backup-scripts"
            {
              nativeBuildInputs = [
                pkgs.python3
                pkgs.restic
              ];
            }
            ''
              cp ${./realizers/nixos}/*.py .
              python3 sqlite-backup-test.py
              python3 backup-databases-test.py
              touch $out
            '';

        # The NixOS realizer fills a host's restic job from its share of fleet.json: paths, exclusions,
        # SQLite staging and the check after the job's own preparation, and PostgreSQL dumps before it.
        realizer-backup =
          let
            eval =
              host: extra:
              (lib.evalModules {
                modules = [
                  ./realizers/model.nix
                  ./realizers/nixos/backup.nix
                  {
                    _module.args.pkgs = pkgs;
                    fleetModel = {
                      resolved = example;
                      inherit host;
                    };
                  }
                  # The NixOS options the realizer sets.
                  (
                    { lib, ... }:
                    let
                      inherit (lib) mkOption types;
                      strings = mkOption {
                        type = types.listOf types.str;
                        default = [ ];
                      };
                    in
                    {
                      options = {
                        services.restic.backups = mkOption {
                          type = types.attrsOf (
                            types.submodule {
                              options = {
                                paths = strings;
                                exclude = strings;
                                extraBackupArgs = strings;
                              };
                            }
                          );
                          default = { };
                        };
                        systemd.services = mkOption {
                          type = types.attrsOf (
                            types.submodule {
                              options = {
                                serviceConfig.ExecStartPre = mkOption {
                                  type = types.listOf types.package;
                                  default = [ ];
                                };
                              };
                            }
                          );
                          default = { };
                        };
                        services.postgresql.enable = mkOption { default = true; };
                        systemd.package = mkOption { default = pkgs.systemd; };
                        services.postgresqlBackup = {
                          enable = mkOption { default = false; };
                          databases = strings;
                          location = mkOption { default = "/var/backup/postgresql"; };
                          compression = mkOption { default = "gzip"; };
                        };
                        assertions = mkOption {
                          type = types.listOf types.attrs;
                          default = [ ];
                        };
                      };
                    }
                  )
                  { fleetModel.backup.job = host; }
                  extra
                ];
              }).config;
            failed = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);
            edge = eval "edge" { };
            core = eval "core" { };
            job = edge.services.restic.backups.edge;
            steps = map (p: p.name) edge.systemd.services.restic-backups-edge.serviceConfig.ExecStartPre;
            hourly = eval "edge" {
              fleetModel.resolved = lib.mkForce (
                lib.recursiveUpdate example {
                  hosts.edge.state = [
                    {
                      name = "often";
                      kind = "files";
                      path = "/srv/often";
                      backup = "hourly";
                    }
                  ];
                }
              );
            };
            unset = eval "edge" { fleetModel.backup.job = lib.mkForce null; };
            problems =
              lib.optional (
                lib.sort lib.lessThan job.paths != [
                  "/etc/ssh"
                  "/var/backup/sqlite"
                  "/var/lib/ci"
                ]
              ) "edge reads ${toString job.paths}"
              ++ lib.optional (
                !lib.elem "/var/lib/ci/queue.db-wal" job.exclude || !lib.elem "/var/lib/ci/workspaces" job.exclude
              ) "edge reads its live queue or its workspaces"
              ++ lib.optional (
                steps != [
                  "restic-backups-edge-stage-databases"
                  "restic-backups-edge-check-databases"
                ]
              ) "edge's job prepares with ${toString steps}"
              ++ lib.optional (
                !lib.elem "/run/restic-backups-edge/undeclared-databases" job.extraBackupArgs
              ) "edge's job doesn't leave out undeclared databases"
              ++ lib.optional (
                core.services.postgresqlBackup.databases != [ "forge" ]
              ) "core dumps ${toString core.services.postgresqlBackup.databases}"
              ++ lib.optional (
                map (p: p.name) core.systemd.services.restic-backups-core.serviceConfig.ExecStartPre != [
                  "restic-backups-core-stage-databases"
                  "restic-backups-core-check-databases"
                ]
              ) "core's job doesn't dump before it reads"
              ++ lib.optional (
                !lib.elem "/var/backup/postgresql/forge.sql.gz" core.services.restic.backups.core.paths
              ) "core leaves out its dump"
              ++ lib.optional (
                core.services.restic.backups.core.exclude != [
                  "/root/.cache"
                  "/var/lib/postgresql"
                ]
              ) "core reads ${toString core.services.restic.backups.core.exclude}"
              ++
                lib.optional (failed edge != [ ] || failed core != [ ])
                  "fails ${toString (failed edge ++ failed core)}"
              ++ lib.optional (failed hourly == [ ]) "hourly state passed unnoticed"
              ++ lib.optional (
                unset.services.restic.backups != { } || unset.systemd.services != { }
              ) "a host without a job got a backup";
          in
          pkgs.runCommand "realizer-backup" { problems = lib.concatStringsSep "\n" problems; } ''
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
