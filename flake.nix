{
  description = "fleet-kit: a fleet of machines as a TypeScript model, with checks, diagrams and an explorer";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    # Only the checks of the Home Manager modules use it.
    home-manager = {
      url = "github:nix-community/home-manager/master";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      home-manager,
    }:
    let
      inherit (nixpkgs) lib;
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forAll = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      # Per system, the checks `f` gives, and on Linux the workspace checkouts' module's, which build homes.
      # The vms class's VM test needs KVM, which the x86_64 builders have.
      checksFor =
        f:
        forAll (
          pkgs:
          f pkgs
          // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux (
            import ./modules/home-manager/workspace-repos/checks.nix { inherit home-manager pkgs self; }
          )
          // lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
            realizer-vms = import ./realizers/nixos/vms-test.nix { inherit pkgs example; };
          }
        );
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
      tsrs = pkgs: pkgs.callPackage ./tsrs.nix { };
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
      # Nix modules beside the realizers that don't read fleet.json (modules/README.md).
      homeManagerModules.workspaceRepos = ./modules/home-manager/workspace-repos;
      darwinModules.wireguardProfiles = ./modules/darwin/wireguard-profiles.nix;
      nixosModules.vdoRoot = ./modules/nixos/vdo-root.nix;

      packages = forAll (pkgs: {
        tsrs = tsrs pkgs;
        # Every view of the example as D2 and SVG. d2 lays out with ELK, which gives the same bytes
        # for the same input, so `nix build .#diagrams --rebuild` checks the output is deterministic.
        diagrams = inSource pkgs "example-diagrams" [ pkgs.bun pkgs.d2 ] ''
          bun generators/diagrams.ts example/fleet.json $out
          for f in $out/*.d2; do
            d2 --layout=elk --pad 10 "$f" "''${f%.d2}.svg" 2>/dev/null
          done
        '';

        # The explorer, a static page that renders the example's fleet.json.
        explorer = inSource pkgs "example-explorer" [ (tsrs pkgs) ] ''
          tsrs --ignoreConfig generators/views.ts generators/d2.ts --outDir $out/lib --rootDir . \
            --target es2022 --module es2022 --moduleResolution bundler --strict --types "" \
            --allowImportingTsExtensions --rewriteRelativeImportExtensions
          cp explorer/index.html explorer/explorer.js example/fleet.json $out/
        '';
      });

      checks = checksFor (pkgs: {
        # Types, the build's tests, and an example/fleet.json that is fresh and has no errors, with
        # secrets files and copies that match it and a fresh tailnet policy.
        lint = inSource pkgs "fleet-kit-lint" [ pkgs.bun (tsrs pkgs) ] ''
          bun run check
          bun run test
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

        # The NixOS realizer gives each class desk budgets a slice that protects its floor and caps
        # nothing, the batch's members below the batch's, whose floor covers theirs, and lets a later
        # switch drop them without stopping them. It keeps a batch member there when a module points it
        # elsewhere, refuses a unit that keeps running below a MemoryHigh, such as a CI agent beside its
        # jobs, and a service in a class's slice without the class's OOM score.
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
            # A unit that keeps running, such as a CI agent, at the class's score, and a job of its in a
            # slice of their own.
            agent = slice: {
              wantedBy = [ "multi-user.target" ];
              serviceConfig = {
                Restart = "always";
                Slice = slice;
                OOMScoreAdjust = 1000;
              };
            };
            job = score: {
              serviceConfig = {
                Slice = "fleet-batch-ci-jobs.slice";
              }
              // lib.optionalAttrs (score != null) { OOMScoreAdjust = score; };
            };
            jobsHigh.systemd.slices.fleet-batch-ci-jobs.sliceConfig.MemoryHigh = "4G";
            # Only a slice of jobs may have a MemoryHigh, so a unit that keeps running may stay in the
            # class, but not below the jobs'.
            withJobsHigh =
              slice:
              eval {
                imports = [ jobsHigh ];
                systemd.services = {
                  agent = agent slice;
                  "job@" = job 1000;
                };
              };
            inClass = withJobsHigh "fleet-batch-ci.slice";
            inJobs = withJobsHigh "fleet-batch-ci-jobs.slice";
            scored = score: eval { systemd.services."job@" = job score; };
            slices = lib.mapAttrs (_: s: s.sliceConfig) desk.systemd.slices;
            stoppable = lib.attrNames (
              lib.filterAttrs (_: s: s.unitConfig.X-StopOnRemoval or true) desk.systemd.slices
            );
            failed = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);
            moved = eval { fleetModel.slices.agents.unit = "user"; };
            # Agents, services and VMs at the root, beside fleet.slice, as weights that rank the batch need them.
            ranked = eval {
              fleetModel = {
                resolved = lib.mkForce (
                  lib.recursiveUpdate example {
                    hosts.desk.slices = {
                      ci = {
                        cpuWeight = 10;
                        ioWeight = 10;
                      };
                      builds = {
                        cpuWeight = 20;
                        ioWeight = 1;
                      };
                    };
                  }
                );
                slices.agents.unit = "user";
                slices.services.unit = "services";
              };
            };
            weightOf = c: name: {
              cpu = c.systemd.slices.${name}.sliceConfig.CPUWeight or 100;
              io = c.systemd.slices.${name}.sliceConfig.IOWeight or 100;
            };
            strayed = eval { fleetModel.slices.ci.unit = "elsewhere"; };
            classes = lib.filterAttrs (name: _: name != "fleet-services") slices;
            problems =
              lib.optional (
                lib.attrNames slices != [
                  "fleet"
                  "fleet-agents"
                  "fleet-batch"
                  "fleet-batch-builds"
                  "fleet-batch-ci"
                  "fleet-services"
                ]
              ) "slices are ${toString (lib.attrNames slices)}"
              ++ lib.optional (lib.any (s: s ? MemoryMax || s ? MemoryHigh || s ? MemorySwapMax) (
                lib.attrValues classes
              )) "a class or the batch has a ceiling: ${builtins.toJSON classes}"
              ++ lib.optional (
                (slices.fleet-agents.MemoryLow or null) != "4294967296"
              ) "agents' MemoryLow isn't their 4G floor"
              ++ lib.optional (
                (slices.fleet-batch.MemoryLow or null) != "6442450944"
              ) "the batch's MemoryLow isn't its members' 4G and 2G together"
              # The kernel protects a slice only within its ancestors' memory.low.
              ++ lib.optional (
                (slices.fleet.MemoryLow or null) != "10737418240"
              ) "fleet.slice, which holds the classes' slices, doesn't protect their 10G of floors"
              ++ lib.optional (
                desk.fleetModel.slices.ci.slots != 3
              ) "ci has ${toString desk.fleetModel.slices.ci.slots} slots, not 3"
              ++ lib.optional (
                desk.fleetModel.slices.ci.oomScoreAdjust != 1000
                || desk.fleetModel.slices.agents.oomScoreAdjust != 300
              ) "ci isn't killed first, or agents not after builds"
              ++ lib.optional (failed desk != [ ]) "desk fails ${toString (failed desk)}"
              ++ lib.optional (stoppable != [ ]) "a later switch that drops ${toString stoppable} would stop it"
              # The batch competes with the agents at the root only through the slices that hold it.
              ++
                map
                  (
                    name:
                    "${name}.slice doesn't have its highest class's weights: ${builtins.toJSON (weightOf ranked name)}"
                  )
                  (
                    lib.filter
                      (
                        name:
                        weightOf ranked name != {
                          cpu = 20;
                          io = 10;
                        }
                      )
                      [
                        "fleet"
                        "fleet-batch"
                      ]
                  )
              ++ lib.optional (
                weightOf desk "fleet" != {
                  cpu = 100;
                  io = 100;
                }
              ) "fleet.slice ranks below the agents and services it holds"
              ++ lib.optional (
                !(moved.systemd.slices ? user) || moved.systemd.slices ? fleet-agents
              ) "agents didn't move to user.slice"
              ++ lib.optional (failed strayed == [ ]) "a batch member left the batch unnoticed"
              ++ lib.optional (
                failed inClass != [ ]
              ) "an agent beside a throttled jobs' slice fails ${toString (failed inClass)}"
              ++ lib.optional (failed inJobs == [ ]) "an agent below the jobs' MemoryHigh passed"
              ++ lib.optional (failed (scored null) == [ ]) "a job in ci's slice at the default score passed"
              ++ lib.optional (
                failed (scored 1000) != [ ]
              ) "a job at ci's score fails ${toString (failed (scored 1000))}";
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
              ++
                lib.optional
                  (
                    failed (eval {
                      "sshd.service" = { };
                    }) != [
                      "fleet.json: forge@core probes forge.service, which core doesn't have"
                    ]
                  )
                  "a missing unit of forge@core passed or reads ${
                    toString (
                      failed (eval {
                        "sshd.service" = { };
                      })
                    )
                  }"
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
                raw ? [ ],
                on ? true,
                tls ? { },
              }:
              (lib.evalModules {
                modules = [
                  ./realizers/model.nix
                  ./realizers/nixos/routes.nix
                  {
                    fleetModel = {
                      inherit resolved;
                      host = "edge";
                      routes = { inherit tls; };
                    };
                  }
                  # The Projects SDK's contract and Caddy, as far as the realizer uses them. The website
                  # serves its files from a site of its own.
                  (
                    { config, ... }:
                    {
                      options.fleet.services.caddy.virtualHosts = lib.mkOption {
                        type = lib.types.attrsOf lib.types.attrs;
                      };
                      options.fleet.services.caddy.rawSites = lib.mkOption {
                        type = lib.types.attrsOf lib.types.attrs;
                      };
                      options.services.caddy = lib.mkOption { };
                      options.assertions = lib.mkOption { type = lib.types.listOf lib.types.attrs; };
                      config.fleet.services.caddy.virtualHosts = lib.genAttrs sites (_: { });
                      config.fleet.services.caddy.rawSites = lib.genAttrs raw (siteLabel: {
                        inherit siteLabel;
                      });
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
            # ci's route with other fields, its port dropped when `port` is null.
            ci = fields: {
              resolved = lib.recursiveUpdate example {
                hosts.edge.routes = map (
                  r: if r.fqdn == "ci.example.net" then lib.filterAttrs (_: v: v != null) (r // fields) else r
                ) example.hosts.edge.routes;
              };
            };
            # edge with one more route.
            more = route: {
              resolved = lib.recursiveUpdate example {
                hosts.edge.routes = example.hosts.edge.routes ++ [
                  (
                    {
                      instance = "ci@edge";
                      runtime = false;
                      static = false;
                      visibility = "tailnet";
                    }
                    // route
                  )
                ];
              };
            };
            site = c: c.fleet.services.caddy.virtualHosts."ci.example.net" or null;
            raw = c: name: c.fleet.services.caddy.rawSites.${name} or null;
            dnsTls = "tls {\n  dns example\n}\n";
            expect =
              name: got: want:
              lib.optional (got != want) "${name}: got ${builtins.toJSON got}, expected ${builtins.toJSON want}";
            problems =
              expect "the plain route's site" (site (eval { })) {
                backend.port = 8080;
                tailscaleOnly = true;
              }
              ++ expect "edge as declared" (failed (eval { })) [ ]
              ++
                expect "a public route"
                  (site (
                    eval (ci {
                      visibility = "public";
                    })
                  )).tailscaleOnly
                  false
              ++
                expect "a local route"
                  (site (
                    eval (ci {
                      visibility = "local";
                    })
                  )).sourceRanges
                  [
                    "127.0.0.1/32"
                    "::1/128"
                  ]
              ++
                expect "a custom route"
                  (failed (
                    eval (ci {
                      custom = "signs in first";
                    })
                  ))
                  [
                    "fleet.json: ci@edge declares ci.example.net, which edge's Caddy doesn't serve"
                  ]
              ++
                expect "a site nothing declares"
                  (failed (eval {
                    sites = [
                      "www.example.net"
                      "old.example.net"
                    ];
                  }))
                  [
                    "fleet.json: edge's Caddy serves old.example.net, which nothing on edge declares"
                  ]
              ++ expect "the host's wildcard" (raw (eval { }) "wildcard-example.net/") {
                siteLabel = "*.example.net";
                extraConfig = "respond 404";
              }
              ++
                expect "the host's wildcard with its certificate"
                  (raw (eval {
                    tls.domain = dnsTls;
                  }) "wildcard-example.net/").extraConfig
                  "${dnsTls}\n\nrespond 404\n"
              ++
                expect "a wildcard route"
                  (raw (eval (
                    more { fqdn = "*.previews.example.net"; }
                    // {
                      tls.wildcards = dnsTls;
                    }
                  )) "wildcard-previews.example.net/")
                  {
                    siteLabel = "*.previews.example.net";
                    extraConfig = "${dnsTls}\n\nrespond 404\n";
                  }
              ++
                expect "a public redirect"
                  (raw (eval (ci {
                    port = null;
                    visibility = "public";
                    redirect = "https://example.org";
                  })) "ci.example.net").extraConfig
                  "redir https://example.org{uri} 308\n"
              ++
                expect "a tailnet redirect"
                  (site (
                    eval (ci {
                      port = null;
                      redirect = "https://example.org";
                    })
                  ))
                  {
                    extraConfig = "redir https://example.org{uri} 308\n";
                    tailscaleOnly = true;
                  }
              ++ expect "files from a directory" (
                lib.hasInfix "root * /srv/files"
                  (site (
                    eval (ci {
                      port = null;
                      static = true;
                      root = "/srv/files";
                      browse = true;
                    })
                  )).extraConfig
                &&
                  lib.hasInfix "file_server browse"
                    (site (
                      eval (ci {
                        port = null;
                        static = true;
                        root = "/srv/files";
                        browse = true;
                      })
                    )).extraConfig
              ) true
              ++
                expect "a route behind sign-in"
                  (failed (
                    eval (ci {
                      signIn = "proxy";
                    })
                  ))
                  [
                    "fleet.json: ci@edge declares ci.example.net, which edge's Caddy doesn't serve"
                  ]
              ++
                expect "Caddy off"
                  (failed (eval {
                    on = false;
                  }))
                  [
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

        # The SSH realizer lets in desk's accounts with their keys and pins every host, and the check
        # refuses desk, or the laptop, whose SSH grants, dials or pins what the model doesn't say.
        realizer-ssh =
          let
            inherit (lib) mkOption types;
            # The NixOS and nix-darwin options the realizer and the check use.
            stubs = {
              options = {
                services.openssh = {
                  enable = mkOption { default = false; };
                  ports = mkOption { default = [ 22 ]; };
                  listenAddresses = mkOption { default = [ ]; };
                  startWhenNeeded = mkOption { default = false; };
                  authorizedKeysInHomedir = mkOption { default = true; };
                  authorizedKeysFiles = mkOption { default = [ ]; };
                  authorizedKeysCommand = mkOption { default = "none"; };
                  openFirewall = mkOption { default = true; };
                  settings = mkOption {
                    type = types.attrsOf types.anything;
                    default = { };
                  };
                  extraConfig = mkOption {
                    type = types.lines;
                    default = "";
                  };
                };
                users.users = mkOption {
                  default = { };
                  type = types.attrsOf (
                    types.submodule {
                      options = {
                        isNormalUser = mkOption { default = false; };
                        isSystemUser = mkOption { default = false; };
                        openssh.authorizedKeys.keys = mkOption {
                          type = types.listOf types.str;
                          default = [ ];
                        };
                        openssh.authorizedKeys.keyFiles = mkOption { default = [ ]; };
                      };
                    }
                  );
                };
                programs.ssh.knownHosts = mkOption {
                  default = { };
                  type = types.attrsOf (
                    types.submodule {
                      options.hostNames = mkOption { default = [ ]; };
                      options.publicKey = mkOption { default = null; };
                      options.publicKeyFile = mkOption { default = null; };
                    }
                  );
                };
                programs.ssh.extraConfig = mkOption {
                  type = types.lines;
                  default = "";
                };
                networking.firewall = {
                  allowedTCPPorts = mkOption { default = [ ]; };
                  interfaces = mkOption {
                    default = { };
                    type = types.attrsOf (types.submodule { options.allowedTCPPorts = mkOption { default = [ ]; }; });
                  };
                };
                services.tailscale.interfaceName = mkOption { default = "tailscale0"; };
                nix.buildMachines = mkOption {
                  type = types.listOf types.attrs;
                  default = [ ];
                };
                assertions = mkOption { type = types.listOf types.attrs; };
                system.checks = mkOption { default = [ ]; };
                system.activationScripts.postActivation.text = mkOption {
                  type = types.lines;
                  default = "";
                };
                # nix-darwin's file that has sshd read the keys it writes.
                environment.etc = mkOption {
                  default."ssh/sshd_config.d/101-authorized-keys.conf".text = ''
                    AuthorizedKeysCommand /bin/cat /etc/ssh/nix_authorized_keys.d/%u
                    AuthorizedKeysCommandUser _sshd
                  '';
                };
              };
            };
            eval =
              host: platform: extra:
              evalWith example host platform extra;
            evalWith =
              resolved: host: platform: extra:
              (lib.evalModules {
                modules = [
                  ./realizers/model.nix
                  ./realizers/${platform}/ssh.nix
                  stubs
                  {
                    _module.args.pkgs = pkgs;
                    fleetModel = {
                      inherit resolved host;
                    };
                  }
                  # NixOS lists the home directory's file while it reads keys there.
                  (
                    { config, ... }:
                    {
                      services.openssh.authorizedKeysFiles =
                        lib.optional config.services.openssh.authorizedKeysInHomedir "%h/.ssh/authorized_keys"
                        ++ [ "/etc/ssh/authorized_keys.d/%u" ];
                      users.users = lib.mapAttrs (_: _: { isNormalUser = true; }) {
                        alex = { };
                        cache-push = { };
                      };
                    }
                  )
                  extra
                ];
              }).config;
            key = name: (lib.findFirst (l: l.name == name) null example.hosts.desk.ssh.logins).keys;
            # The cache's module gives the program cache-push's key runs.
            push.fleetModel.ssh.programs.receive = "/bin/receive";
            realize.fleetModel.ssh.realize = true;
            desk =
              extra:
              eval "desk" "nixos" (
                {
                  imports = [
                    push
                    realize
                  ];
                }
                // extra
              );
            failed = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);
            alex = (lib.head (key "alex")).line;
            # An SSH server of a service on edge, which every host pins.
            serverKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBzKy8f2sTkFbQ9rZ1cW7oHnU3vXqLdPm4AeGtYjR5Ni";
            served = lib.recursiveUpdate example {
              hosts.desk.ssh.servers = [
                {
                  instance = "forge@edge";
                  endpoint = "ssh";
                  names = [ "git.example.net" ];
                  port = 22;
                  hostKey = serverKey;
                }
              ];
            };
            other = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGMOt9nerEV9o3Q1EwpHeIuoB71nAs6KTu/MSw6fOgpV";
            plain = key: {
              command = null;
              from = null;
              inherit key;
              restrict = false;
            };
            pushLine = (lib.head (key "cache-push")).line;
            pushed = command: restrict: {
              inherit command restrict;
              from = [ "100.64.0.1" ];
              key = lib.concatStringsSep " " (lib.sublist 1 2 (lib.splitString " " pushLine));
            };
            # cache-push's key as the cache's module might write it instead.
            pushedAs =
              options:
              desk {
                users.users.cache-push.openssh.authorizedKeys.keys = lib.mkForce [ "${options},${pushLine}" ];
              };
            # A Mac's sshd settings and Alex's key, as nix-darwin writes them.
            laptop =
              extraConfig:
              eval "laptop" "darwin" {
                services.openssh = {
                  enable = true;
                  inherit extraConfig;
                };
                users.users.alex.openssh.authorizedKeys.keys = [ alex ];
              };
            expect =
              name: got: want:
              lib.optional (got != want) "${name}: got ${builtins.toJSON got}, expected ${builtins.toJSON want}";
            problems =
              expect "desk as declared" (failed (desk { })) [ ]
              ++ expect "desk's sshd" (removeAttrs (desk { }).services.openssh [ "extraConfig" ]) {
                enable = true;
                ports = [ 22 ];
                authorizedKeysInHomedir = false;
                authorizedKeysFiles = [ "/etc/ssh/authorized_keys.d/%u" ];
                authorizedKeysCommand = "none";
                openFirewall = false;
                settings = {
                  AllowUsers = [
                    "alex"
                    "cache-push"
                  ];
                  KbdInteractiveAuthentication = false;
                  PasswordAuthentication = false;
                  PermitRootLogin = "no";
                };
                listenAddresses = [ ];
                startWhenNeeded = false;
              }
              ++ expect "sshd's own check" (lib.length (desk { }).system.checks) 1
              ++ expect "Alex's key" (desk { }).users.users.alex.openssh.authorizedKeys.keys [ alex ]
              ++ expect "the pins" (lib.mapAttrs (_: k: k.hostNames) (desk { }).programs.ssh.knownHosts) {
                core = [
                  "100.64.0.2"
                  "core"
                ];
                desk = [
                  "100.64.0.3"
                  "desk"
                  "192.168.1.10"
                ];
                edge = [
                  "[100.64.0.1]:2222"
                  "[edge]:2222"
                ];
                laptop = [
                  "100.64.0.4"
                  "laptop"
                ];
              }
              ++ expect "edge by its names" (lib.hasInfix
                "Match localuser alex originalhost edge,gw\n  HostName 100.64.0.1\n  Port 2222\n  ForwardAgent yes\n"
                (desk { }).programs.ssh.extraConfig
              ) true
              ++
                expect "cache-push's key with its forced command"
                  (desk { }).users.users.cache-push.openssh.authorizedKeys.keys
                  [ ''command="/bin/receive edge",restrict,${pushLine}'' ]
              ++
                expect "desk's sshd on the tailnet only"
                  [
                    (desk { }).networking.firewall.interfaces.tailscale0.allowedTCPPorts
                    (desk { }).services.openssh.openFirewall
                  ]
                  [
                    [ 22 ]
                    false
                  ]
              ++
                expect "desk's sshd on its LAN too"
                  (evalWith (lib.recursiveUpdate example { hosts.desk.ssh.lan = true; }) "desk" "nixos" {
                    imports = [
                      push
                      realize
                    ];
                  }).services.openssh.openFirewall
                  true
              ++
                expect "a service's SSH server"
                  (
                    let
                      c = evalWith served "desk" "nixos" {
                        imports = [
                          push
                          realize
                        ];
                      };
                    in
                    [
                      c.programs.ssh.knownHosts."forge@edge:ssh".hostNames
                      (failed c)
                    ]
                  )
                  [
                    [ "git.example.net" ]
                    [ ]
                  ]
              ++
                expect "a wrong pin of a service's SSH server"
                  (failed (
                    evalWith served "desk" "nixos" {
                      imports = [
                        push
                        realize
                      ];
                      programs.ssh.knownHosts.forge.hostNames = [ "git.example.net" ];
                      programs.ssh.knownHosts.forge.publicKey = other;
                    }
                  ))
                  [
                    "fleet.json: programs.ssh.knownHosts.forge pins forge@edge's SSH server (git.example.net) as ${other}, but fleet.json gives ${serverKey}"
                  ]
              ++ expect "a program by another name" (lib.elem
                "fleetModel.ssh.programs.receive is /bin/take, but must be an absolute path of letters, digits and ._+-/ to a program called receive"
                (
                  failed (desk {
                    fleetModel.ssh.programs.receive = lib.mkForce "/bin/take";
                  })
                )
              ) true
              ++ expect "a key without its program" (failed (eval "desk" "nixos" realize)) [
                "fleet.json: a key on desk runs receive, which no module gives a path in fleetModel.ssh.programs"
              ]
              ++
                expect "an account nothing declares"
                  (failed (desk {
                    users.users.root.openssh.authorizedKeys.keys = [ other ];
                  }))
                  [
                    "fleet.json: desk gives root SSH keys, which nothing on desk declares"
                  ]
              ++
                expect "another key"
                  (failed (desk {
                    users.users.alex.openssh.authorizedKeys.keys = [ other ];
                  }))
                  [
                    "fleet.json: host:desk declares alex's keys as ${
                      builtins.toJSON [ (plain (lib.removeSuffix " alex" alex)) ]
                    }, but desk gives it ${
                      builtins.toJSON [
                        (plain other)
                        (plain (lib.removeSuffix " alex" alex))
                      ]
                    }"
                  ]
              ++
                expect "a wrong pin"
                  (failed (desk {
                    programs.ssh.knownHosts.old = {
                      hostNames = [ "[edge]:2222" ];
                      publicKey = other;
                    };
                  }))
                  [
                    "fleet.json: programs.ssh.knownHosts.old pins edge ([edge]:2222) as ${other}, but fleet.json gives ${example.hosts.edge.ssh.hostKey}"
                  ]
              # Nix pins in base64. edge's key with its comment is edge's key; the laptop's isn't.
              ++
                expect "build machines"
                  (failed (desk {
                    nix.buildMachines = [
                      {
                        hostName = "edge:2222";
                        sshUser = "alex";
                        publicHostKey = "c3NoLWVkMjU1MTkgQUFBQUMzTnphQzFsWkRJMU5URTVBQUFBSUZZbFRWRTNTMExQQmhzMktGQytVTEcvSGxyc0x2ZzhDWkRoUE5zVTRkS0Ygcm9vdEBlZGdlCg==";
                      }
                      {
                        hostName = "100.64.0.1:2222?remote-program=builder";
                        sshUser = "alex";
                        publicHostKey = "c3NoLWVkMjU1MTkgQUFBQUMzTnphQzFsWkRJMU5URTVBQUFBSUdNT3Q5bmVyRVY5bzNRMUV3cEhlSXVvQjcxbkFzNktUdS9NU3c2Zk9ncFYK";
                      }
                      {
                        hostName = "100.64.0.1";
                        sshUser = "builder";
                      }
                    ];
                  }))
                  [
                    "fleet.json: nix.buildMachines dials 100.64.0.1:22, but edge's sshd listens on 2222"
                    "fleet.json: nix.buildMachines dials 100.64.0.1:22 as builder, who doesn't log in on edge"
                    "fleet.json: nix.buildMachines pins edge ([100.64.0.1]:2222) as ${other}, but fleet.json gives ${example.hosts.edge.ssh.hostKey}"
                  ]
              ++
                expect "a forced command of another program" (failed (pushedAs ''command="/bin/false",restrict''))
                  [
                    "fleet.json: cache@desk declares cache-push's keys as ${
                      builtins.toJSON [ (pushed "receive edge" true) ]
                    }, but desk gives it ${builtins.toJSON [ (pushed "false" true) ]}"
                  ]
              ++ expect "a forced command without restrict" (failed (pushedAs ''command="/run/receive edge"'')) [
                "fleet.json: cache@desk declares cache-push's keys as ${
                  builtins.toJSON [ (pushed "receive edge" true) ]
                }, but desk gives it ${builtins.toJSON [ (pushed "receive edge" false) ]}"
              ]
              ++
                expect "a pin in a file"
                  (failed (desk {
                    programs.ssh.knownHosts.old = {
                      hostNames = [ "core" ];
                      publicKeyFile = builtins.toFile "core.pub" "${other}\n";
                    };
                  }))
                  [
                    "fleet.json: programs.ssh.knownHosts.old pins core (core) as ${other}, but fleet.json gives ${example.hosts.core.ssh.hostKey}"
                  ]
              ++ expect "a service that means a fleet host and names none" (failed (desk {
                fleetModel.ssh.observed.dials = [
                  {
                    by = "the pusher";
                    hostName = "edg";
                    user = "cache-push";
                    inFleet = true;
                  }
                ];
              })) [ "fleet.json: the pusher dials edg:22, which is no fleet host's address" ]
              ++
                expect "a host without logins"
                  (
                    let
                      c = evalWith (lib.recursiveUpdate example { hosts.desk.ssh.logins = [ ]; }) "desk" "nixos" {
                        imports = [ realize ];
                        users.users.root.openssh.authorizedKeys.keys = [ other ];
                        # Its clients are still checked.
                        nix.buildMachines = [ { hostName = "edge"; } ];
                      };
                    in
                    {
                      failed = failed c;
                      allowUsers = c.services.openssh.settings ? AllowUsers;
                    }
                  )
                  {
                    failed = [ "fleet.json: nix.buildMachines dials edge:22, but edge's sshd listens on 2222" ];
                    allowUsers = false;
                  }
              ++
                expect "restrict with a feature back on"
                  (failed (pushedAs ''command="/run/receive edge",restrict,pty''))
                  [
                    "fleet.json: cache@desk declares cache-push's keys as ${
                      builtins.toJSON [ (pushed "receive edge" true) ]
                    }, but desk gives it ${builtins.toJSON [ (pushed "receive edge" false) ]}"
                  ]
              ++ expect "the laptop as declared" (failed (
                laptop "PasswordAuthentication no\nKbdInteractiveAuthentication no\nAuthorizedKeysFile none"
              )) [ ]
              ++
                expect "the laptop's limits and forced command"
                  (failed (
                    laptop "PasswordAuthentication no\nKbdInteractiveAuthentication no\nAuthorizedKeysFile none\n  DenyUsers root\nMatch User alex\n  ForceCommand /bin/false"
                  ))
                  [
                    "fleet.json: host:laptop declares that alex runs what it asks, but laptop's sshd runs false"
                    "fleet.json: laptop's sshd limits who logs in with DenyUsers, which fleet.json doesn't say"
                  ]
              ++
                expect "the laptop without keys"
                  (failed (
                    laptop "PasswordAuthentication no\nKbdInteractiveAuthentication no\nAuthorizedKeysFile none\nPubkeyAuthentication \"NO\"\nAuthenticationMethods publickey,publickey"
                  ))
                  [
                    "fleet.json: laptop's sshd limits who logs in with PubkeyAuthentication no, which fleet.json doesn't say"
                    "fleet.json: laptop's sshd limits who logs in with AuthenticationMethods publickey,publickey, which fleet.json doesn't say"
                  ]
              ++
                expect "sshd from a socket"
                  (failed (desk {
                    services.openssh.startWhenNeeded = true;
                  }))
                  [
                    "fleet.json: desk's sshd starts from a socket, whose ports the check doesn't see"
                  ]
              ++ expect "the laptop with macOS's settings" (failed (laptop "")) [
                "fleet.json: laptop's sshd lets passwords in, but fleet.json says passwords = false"
                "fleet.json: laptop's sshd takes keys outside the switch, such as ~/.ssh/authorized_keys, but fleet.json says homeKeys = false"
              ]
              ++ expect "the laptop with one key and quoted values" (failed (
                laptop "PasswordAuthentication 'no'\nKbdInteractiveAuthentication 'no'\nAuthorizedKeysFile 'none'\nAuthenticationMethods publickey"
              )) [ ]
              # Realized, a Mac's sshd gets the model's settings first in nix-darwin's file, its clients the
              # pins and names, and its activation asks sshd itself, so the evaluation reads no sshd text.
              ++ (
                let
                  realized = eval "laptop" "darwin" realize;
                in
                expect "the realized laptop's failures" (failed realized) [ ]
                ++
                  expect "the realized laptop's sshd"
                    {
                      inherit (realized.services.openssh) enable extraConfig;
                    }
                    {
                      enable = true;
                      extraConfig = "PasswordAuthentication no\nKbdInteractiveAuthentication no\nPermitRootLogin no\nAuthorizedKeysFile none\nAllowUsers alex\n";
                    }
                ++ expect "the realized laptop's keys" realized.users.users.alex.openssh.authorizedKeys.keys [
                  alex
                ]
                ++ expect "the realized laptop's pins" (lib.attrNames realized.programs.ssh.knownHosts) [
                  "core"
                  "desk"
                  "edge"
                  "laptop"
                ]
                ++
                  expect "the realized laptop's sshd as the check reads it" realized.fleetModel.ssh.observed.sshd
                    null
                ++
                  expect "the realized laptop's activation asks sshd"
                    (lib.hasInfix "sshd-check.py /usr/sbin/sshd /etc/ssh/sshd_config" realized.system.activationScripts.postActivation.text)
                    true
              )
              ++ expect "a realized laptop whose sshd is off" (failed (
                eval "laptop" "darwin" {
                  imports = [ realize ];
                  services.openssh.enable = lib.mkForce false;
                }
              )) [ "fleet.json: laptop declares logins, but its sshd is off" ];
          in
          pkgs.runCommand "realizer-ssh" { problems = lib.concatStringsSep "\n" problems; } ''
            if [[ -n "$problems" ]]; then
              printf '%s\n' "$problems" >&2
              exit 1
            fi
            touch $out
          '';

        # The Nix realizer gives desk the model's caches, keys, trusted users, limits and features, and
        # edge its builder and signing key, in place of what NixOS sets itself; the check refuses a host
        # whose Nix differs, a Mac's too: a substituter or key the model doesn't declare, a build machine
        # other than its builders, or signing and publishing the model doesn't say.
        realizer-nix =
          let
            inherit (lib) mkOption types;
            list = mkOption {
              type = types.listOf types.str;
              default = [ ];
            };
            # The NixOS and nix-darwin options the realizer and the check use.
            stubs = {
              options = {
                nix.settings = mkOption {
                  default = { };
                  type = types.submodule {
                    freeformType = types.attrsOf types.anything;
                    options = {
                      substituters = list;
                      trusted-public-keys = list;
                      trusted-users = list;
                      system-features = list;
                      secret-key-files = list;
                      trusted-substituters = list;
                      max-jobs = mkOption { default = "auto"; };
                      cores = mkOption { default = 0; };
                      sandbox = mkOption { default = true; };
                    };
                  };
                };
                nix.buildMachines = mkOption {
                  type = types.listOf types.attrs;
                  default = [ ];
                };
                nix.distributedBuilds = mkOption { default = false; };
                nix.extraOptions = mkOption {
                  type = types.lines;
                  default = "";
                };
                nix.gc.automatic = mkOption { default = false; };
                nix.gc.options = mkOption { default = ""; };
                programs.ssh.extraConfig = mkOption {
                  type = types.lines;
                  default = "";
                };
                systemd.services = mkOption {
                  type = types.attrsOf (
                    types.submodule {
                      options.serviceConfig = mkOption {
                        type = types.attrsOf types.anything;
                        default = { };
                      };
                    }
                  );
                  default = { };
                };
                fleetModel.slices = mkOption {
                  type = types.attrsOf types.attrs;
                  default = { };
                };
                assertions = mkOption { type = types.listOf types.attrs; };
                system.checks = mkOption { default = [ ]; };
                system.systemBuilderArgs = mkOption {
                  type = types.attrsOf types.unspecified;
                  default = { };
                };
              };
            };
            # What NixOS adds to these lists itself.
            nixos.nix.settings = {
              substituters = lib.mkAfter [ "https://cache.nixos.org/" ];
              trusted-public-keys = [ "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=" ];
              trusted-users = [ "root" ];
              system-features = [ "nixos-test" ];
            };
            eval =
              host: platform: extra:
              (lib.evalModules {
                modules = [
                  ./realizers/model.nix
                  ./realizers/${platform}/nix.nix
                  stubs
                  {
                    _module.args.pkgs = pkgs;
                    fleetModel = {
                      resolved = example;
                      inherit host;
                    };
                  }
                  extra
                ];
              }).config;
            failed = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);
            model = host: example.hosts.${host}.nix;
            urls = host: map (c: c.url) (model host).substituters;
            realized =
              host: extra:
              eval host "nixos" {
                imports = [
                  nixos
                  extra
                ];
                fleetModel.nix = {
                  realize = true;
                  keyFiles.alex = "/home/alex/.ssh/id_ed25519";
                };
              };
            # edge's publisher, which a module of the cache's makes, copies into desk's cache.
            publishing = url: {
              fleetModel.nix = {
                signingKeyFile = "/run/secrets/edge-signing-key";
                observed.publishes = [
                  {
                    by = "the publisher";
                    inherit url;
                  }
                ];
              };
            };
            # edge as if it published every build: its hook queues each one for desk's cache.
            queues = {
              imports = [ (publishing "https://cache.desk.example.net") ];
              fleetModel.resolved = lib.mkForce (
                lib.recursiveUpdate example { hosts.edge.nix.publishes.onBuild = true; }
              );
            };
            builds = (lib.head example.hosts.edge.nix.builders);
            # Its daemon runs in its builds class, as a host's own modules put it there.
            inBuilds = {
              fleetModel.slices.builds.unit = "fleet-batch-builds";
              systemd.services.nix-daemon.serviceConfig.Slice = "fleet-batch-builds.slice";
            };
            desk = realized "desk" inBuilds;
            edge = realized "edge" (publishing "https://cache.desk.example.net");
            # The laptop's own modules, as the model describes them.
            laptop =
              extra:
              eval "laptop" "darwin" {
                imports = [ extra ];
                nix = {
                  settings = {
                    substituters = urls "laptop";
                    trusted-public-keys = map (c: c.key) (model "laptop").substituters;
                    trusted-users = [
                      "alex"
                      "root"
                    ];
                    sandbox = false;
                  };
                  distributedBuilds = true;
                  buildMachines = [
                    {
                      protocol = "ssh-ng";
                      hostName = "100.64.0.2";
                      sshUser = "alex";
                      system = "aarch64-linux";
                      maxJobs = 2;
                      speedFactor = 2;
                    }
                  ];
                };
              };
            expect =
              name: got: want:
              lib.optional (got != want) "${name} is ${builtins.toJSON got}, expected ${builtins.toJSON want}";
            refuses =
              name: c: message:
              lib.optional (
                !(lib.any (m: lib.hasInfix message m) (failed c))
              ) "${name} passed or reads ${toString (failed c)}";
            problems =
              expect "desk's failures" (failed desk) [ ]
              ++ expect "desk's substituters" desk.nix.settings.substituters (urls "desk")
              ++ expect "desk's trusted keys" desk.nix.settings.trusted-public-keys (
                map (c: c.key) (model "desk").substituters
              )
              ++ expect "desk's trusted users" desk.nix.settings.trusted-users [
                "root"
                "alex"
              ]
              ++ expect "desk's features" desk.nix.settings.system-features (model "desk").features
              ++
                expect "desk's limits"
                  {
                    inherit (desk.nix.settings)
                      max-jobs
                      cores
                      sandbox
                      min-free
                      max-free
                      ;
                  }
                  {
                    max-jobs = "auto";
                    cores = 8;
                    sandbox = true;
                    min-free = 10737418240;
                    max-free = 21474836480;
                  }
              ++ expect "desk's lock limit" (desk.systemd.services.nix-daemon.serviceConfig.LimitMEMLOCK or null
              ) "infinity"
              ++ expect "edge's lock limit" (edge.systemd.services.nix-daemon.serviceConfig.LimitMEMLOCK or null
              ) null
              ++ expect "desk's collection" desk.nix.gc {
                automatic = true;
                options = "--delete-older-than 3d";
              }
              ++
                expect "desk's builders"
                  [ desk.nix.distributedBuilds desk.nix.buildMachines ]
                  [
                    false
                    [ ]
                  ]
              ++ expect "edge's failures" (failed edge) [ ]
              ++ expect "edge's builders" edge.nix.buildMachines [
                {
                  protocol = "ssh-ng";
                  hostName = "100.64.0.3";
                  sshUser = "alex";
                  sshKey = "/home/alex/.ssh/id_ed25519";
                  systems = [ "x86_64-linux" ];
                  maxJobs = 4;
                  speedFactor = 1;
                  supportedFeatures = [ "big-parallel" ];
                  inherit (builds) publicHostKey;
                }
              ]
              ++ expect "edge's signing key" edge.nix.settings.secret-key-files [
                "/run/secrets/edge-signing-key"
              ]
              ++ refuses "edge without its key's file" (eval "edge" "nixos" {
                imports = [
                  nixos
                  (publishing "https://cache.desk.example.net")
                ];
                fleetModel.nix.realize = true;
              }) "set fleetModel.nix.keyFiles.alex"
              ++ refuses "edge publishing nowhere" (realized "edge" {
                fleetModel.nix.signingKeyFile = "/run/secrets/edge-signing-key";
              }) "publishes into nothing"
              ++ refuses "edge publishing elsewhere" (realized "edge" (
                publishing "https://other.example.org"
              )) "publishes into https://other.example.org"
              ++ refuses "desk left to NixOS" (eval "desk" "nixos"
                nixos
              ) "substitutes from https://cache.nixos.org/"
              ++ refuses "desk with another substituter" (realized "desk" {
                nix.settings.extra-substituters = [ "https://rogue.example.org" ];
              }) "substitutes from"
              ++ refuses "desk with another key" (realized "desk" {
                nix.settings.extra-trusted-public-keys = [ "rogue-1:AAAA" ];
              }) "trusts the keys"
              ++ refuses "desk signing its builds" (realized "desk" {
                nix.settings.secret-key-files = [ "/run/rogue" ];
              }) "signs its builds with /run/rogue"
              ++ refuses "desk with raw nix.conf lines" (realized "desk" {
                nix.extraOptions = "max-jobs = 12";
              }) "has nix.conf lines the check can't follow"
              ++ refuses "edge setting builders" (realized "edge" {
                imports = [ (publishing "https://cache.desk.example.net") ];
                nix.settings.builders = "";
              }) "sets builders"
              ++ (
                let
                  queued = realized "edge" {
                    imports = [ queues ];
                    fleetModel.nix.postBuildHook = "/run/queue";
                  };
                in
                expect "edge's failures when it queues every build" (failed queued) [ ]
                ++ expect "edge's hook" queued.nix.settings.post-build-hook "/run/queue"
              )
              ++
                refuses "edge queueing every build without the hook" (realized "edge" queues)
                  "set fleetModel.nix.postBuildHook"
              ++ refuses "edge queueing every build with an empty hook" (realized "edge" {
                imports = [ queues ];
                fleetModel.nix.postBuildHook = "";
              }) "set fleetModel.nix.postBuildHook"
              ++ refuses "edge queueing every build with another hook" (realized "edge" {
                imports = [ queues ];
                fleetModel.nix.postBuildHook = "/run/queue";
                nix.settings.post-build-hook = lib.mkForce "/run/upload";
              }) "runs /run/upload after every build"
              ++ refuses "edge running a hook after each build" (realized "edge" {
                imports = [ (publishing "https://cache.desk.example.net") ];
                nix.settings.post-build-hook = "/run/upload";
              }) "runs /run/upload after every build"
              ++ refuses "edge with a second signing key" (realized "edge" {
                imports = [ (publishing "https://cache.desk.example.net") ];
                nix.settings.secret-key-files = [ "/run/rogue" ];
              }) "signs its builds with"
              ++ refuses "desk's builds left at the kernel's lock limit" (eval "desk" "nixos" {
                imports = [
                  nixos
                  inBuilds
                ];
                nix.settings.substituters = urls "desk";
              }) "lets builds lock 8 MiB"
              ++ expect "desk's failures with its daemon's slice as a list" (failed (
                realized "desk" {
                  fleetModel.slices.builds.unit = "fleet-batch-builds";
                  systemd.services.nix-daemon.serviceConfig.Slice = [
                    ""
                    "fleet-batch-builds.slice"
                  ];
                }
              )) [ ]
              ++ refuses "desk's daemon outside its builds class" (realized "desk" {
                fleetModel.slices.builds.unit = "fleet-batch-builds";
              }) "nix-daemon runs in system.slice, not in fleet-batch-builds.slice"
              ++ refuses "edge's builds locking memory" (realized "edge" {
                imports = [ (publishing "https://cache.desk.example.net") ];
                systemd.services.nix-daemon.serviceConfig.LimitMEMLOCK = "infinity";
              }) "lets builds lock LimitMEMLOCK=infinity"
              ++ refuses "desk with another builder" (realized "desk" {
                nix.buildMachines = [
                  {
                    hostName = "build.example.org";
                    system = "x86_64-linux";
                  }
                ];
              }) "sends builds to"
              ++ expect "the laptop's failures" (failed (laptop { })) [ ]
              ++ refuses "the laptop with another builder" (laptop {
                nix.buildMachines = [
                  {
                    protocol = "ssh-ng";
                    hostName = "100.64.0.3";
                    sshUser = "alex";
                    system = "x86_64-linux";
                  }
                ];
              }) "sends builds to"
              ++ refuses "the laptop trusting another user" (laptop {
                nix.settings.trusted-users = [ "nobody" ];
              }) "trusts the users"
              # Realized, a Mac's Nix is the model's in place of what nix-darwin adds, and its system's build
              # asks Nix what its nix.conf and machines file amount to.
              ++ (
                let
                  realizedLaptop = eval "laptop" "darwin" {
                    nix.settings.trusted-users = [ "root" ];
                    fleetModel.nix = {
                      realize = true;
                      keyFiles.alex = "/etc/nix/builder_ed25519";
                    };
                  };
                in
                expect "the realized laptop's failures" (failed realizedLaptop) [ ]
                ++ expect "the realized laptop's caches" realizedLaptop.nix.settings.substituters (urls "laptop")
                ++ expect "the realized laptop's trusted users" realizedLaptop.nix.settings.trusted-users [
                  "root"
                  "alex"
                ]
                ++ expect "the realized laptop's builder key" (map (m: m.sshKey) realizedLaptop.nix.buildMachines) [
                  "/etc/nix/builder_ed25519"
                ]
                ++
                  expect "the realized laptop's build check"
                    (realizedLaptop.system.systemBuilderArgs.fleetNixCheck.name or null)
                    "fleet-nix-laptop"
              )
              ++ refuses "a realized laptop without its builder's key file" (eval "laptop" "darwin" {
                fleetModel.nix.realize = true;
              }) "set fleetModel.nix.keyFiles.alex"
              # A builder with a timeout: the daemon's SSH, as root, gives up on it after that many seconds.
              # Without one, the realizer writes no SSH settings.
              ++ (
                let
                  waiting =
                    host:
                    lib.mkForce (
                      lib.recursiveUpdate example {
                        hosts.${host}.nix.builders = map (
                          b: b // { connectTimeout = 5; }
                        ) example.hosts.${host}.nix.builders;
                      }
                    );
                  edgeWaits = realized "edge" {
                    imports = [ (publishing "https://cache.desk.example.net") ];
                    fleetModel.resolved = waiting "edge";
                  };
                  laptopWaits = eval "laptop" "darwin" {
                    nix.settings.trusted-users = [ "root" ];
                    fleetModel = {
                      nix = {
                        realize = true;
                        keyFiles.alex = "/etc/nix/builder_ed25519";
                      };
                      resolved = waiting "laptop";
                    };
                  };
                in
                expect "edge's SSH settings" edge.programs.ssh.extraConfig ""
                ++ expect "edge's failures with a timeout" (failed edgeWaits) [ ]
                ++ expect "edge's SSH settings with a timeout" edgeWaits.programs.ssh.extraConfig ''
                  Match localuser root host 100.64.0.3
                    ConnectTimeout 5
                ''
                ++
                  expect "the realized laptop's SSH settings with a timeout" laptopWaits.programs.ssh.extraConfig
                    ''
                      Match localuser root host 100.64.0.2
                        ConnectTimeout 5
                    ''
              );
          in
          pkgs.runCommand "realizer-nix" { problems = lib.concatStringsSep "\n" problems; } ''
            if [[ -n "$problems" ]]; then
              printf '%s\n' "$problems" >&2
              exit 1
            fi
            touch $out
          '';

        # The secrets realizer points sops-nix at the host's copy with its SSH host key, and the check
        # refuses a key, a file or a decryption key the model doesn't give the host.
        realizer-secrets =
          let
            inherit (lib) mkOption types;
            nullOrStr = mkOption {
              type = types.nullOr types.str;
              default = null;
            };
            # The sops-nix and NixOS options the realizer and the check use.
            stubs =
              { config, ... }:
              {
                options = {
                  sops = {
                    defaultSopsFile = mkOption { type = types.either types.str types.path; };
                    defaultSopsFormat = mkOption { default = "yaml"; };
                    secrets = mkOption {
                      default = { };
                      type = types.attrsOf (
                        types.submodule (
                          { name, ... }:
                          {
                            options = {
                              key = mkOption { default = name; };
                              sopsFile = mkOption {
                                type = types.either types.str types.path;
                                default = config.sops.defaultSopsFile;
                              };
                            };
                          }
                        )
                      );
                    };
                    age = {
                      keyFile = nullOrStr;
                      sshKeyFile = nullOrStr;
                      sshKeyCmd = nullOrStr;
                      sshKeyPaths = mkOption { default = [ "/etc/ssh/ssh_host_ed25519_key" ]; };
                    };
                    gnupg = {
                      home = nullOrStr;
                      sshKeyPaths = mkOption { default = [ ]; };
                    };
                    environment = mkOption {
                      type = types.attrsOf (types.either types.str types.path);
                      default = { };
                    };
                  };
                  systemd.services = mkOption {
                    type = types.attrsOf types.anything;
                    default = { };
                  };
                  services.openssh.hostKeys = mkOption {
                    default = [
                      {
                        type = "ed25519";
                        path = "/etc/ssh/ssh_host_ed25519_key";
                      }
                    ];
                  };
                  assertions = mkOption { type = types.listOf types.attrs; };
                };
                # What the host's own modules set before the realizer runs: the file people edit.
                config.sops.defaultSopsFile = lib.mkDefault ./example/secrets/secrets.yaml;
              };
            eval =
              host: platform: extra:
              (lib.evalModules {
                modules = [
                  ./realizers/model.nix
                  ./realizers/${platform}/secrets.nix
                  stubs
                  {
                    fleetModel = {
                      resolved = example;
                      inherit host;
                      secrets.root = ./.;
                    };
                  }
                  extra
                ];
              }).config;
            failed = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);
            realized =
              host: extra:
              eval host "nixos" {
                imports = [ extra ];
                fleetModel.secrets.realize = true;
              };
            # edge's modules read its own keys: its backup's password and the CI's.
            edgeReads.sops.secrets = {
              backup-password.key = "backup/edge/password";
              "ci/forge-token" = { };
              "ci/webhook-secret" = { };
              "ci/agent-token" = { };
            };
            edge = realized "edge" edgeReads;
            expect =
              name: got: want:
              lib.optional (got != want) "${name} is ${builtins.toJSON got}, expected ${builtins.toJSON want}";
            refuses =
              name: c: message:
              lib.optional (
                !(lib.any (m: lib.hasInfix message m) (failed c))
              ) "${name} passed or reads ${toString (failed c)}";
            problems =
              expect "edge's failures" (failed edge) [ ]
              ++ expect "edge's file" edge.sops.defaultSopsFile ./example/secrets/hosts/edge/secrets.json
              ++ expect "edge's format" edge.sops.defaultSopsFormat "json"
              ++
                expect "edge's keys"
                  [ edge.sops.age.sshKeyFile edge.sops.age.sshKeyPaths ]
                  [
                    "/etc/ssh/ssh_host_ed25519_key"
                    [ ]
                  ]
              ++ expect "core's failures, reading the file people edit" (failed (
                eval "core" "nixos" { sops.secrets."forge/admin-token" = { }; }
              )) [ ]
              ++ refuses "edge reading core's key" (realized "edge" {
                imports = [ edgeReads ];
                sops.secrets."forge/admin-token" = { };
              }) "reads forge/admin-token (sops secret forge/admin-token), which the model doesn't give it"
              ++ refuses "edge reading the file people edit" (realized "edge" {
                sops.secrets."ci/agent-token".sopsFile = ./example/secrets/secrets.yaml;
              }) "which is not one of the host's copies"
              ++ refuses "core reading edge's key" (eval "core" "nixos" {
                sops.secrets."ci/agent-token" = { };
              }) "reads ci/agent-token"
              ++ refuses "edge decrypting with another key too" (realized "edge" {
                sops.gnupg.sshKeyPaths = [ "/etc/ssh/ssh_host_rsa_key" ];
              }) "decrypts with other keys than its SSH host key"
              ++ refuses "edge with an age key file too" (realized "edge" {
                sops.age.keyFile = "/etc/sops/age/keys.txt";
              }) "decrypts with other keys than its SSH host key"
              ++ refuses "edge with a key file in sops' environment" (realized "edge" {
                sops.environment.SOPS_AGE_KEY_FILE = "/etc/sops/age/keys.txt";
              }) "decrypts with other keys than its SSH host key"
              ++ refuses "edge with another configuration directory for sops" (realized "edge" {
                sops.environment.XDG_CONFIG_HOME = "/etc";
              }) "decrypts with other keys than its SSH host key"
              ++ refuses "edge installing its users' secrets from a systemd unit" (realized "edge" {
                systemd.services.sops-install-secrets-for-users = { };
              }) "decrypts with other keys than its SSH host key"
              ++ refuses "edge without an ed25519 host key" (realized "edge" {
                services.openssh.hostKeys = [
                  {
                    type = "rsa";
                    path = "/etc/ssh/ssh_host_rsa_key";
                  }
                ];
              }) "isn't one of sshd's ed25519 host keys"
              ++ refuses "a grant over every CI key on edge" (realized "edge" {
                fleetModel.secrets.observed = [
                  {
                    by = "a grant";
                    key = "ci/";
                  }
                ];
              }) "reads ci/ (a grant)"
              ++ refuses "the laptop reading a key" (eval "laptop" "darwin" {
                sops.secrets."ci/agent-token" = { };
              }) "reads ci/agent-token"
              # Realized on a Mac, whose activation runs with root's HOME, sops-nix also empties HOME.
              ++ (
                let
                  mac =
                    extra:
                    eval "edge" "darwin" {
                      imports = [
                        edgeReads
                        extra
                      ];
                      fleetModel.secrets.realize = true;
                    };
                in
                expect "a realized Mac's failures" (failed (mac { })) [ ]
                ++ expect "a realized Mac's sops environment" (mac { }).sops.environment { HOME = "/var/empty"; }
                ++ refuses "a realized Mac whose sops reads another home" (mac {
                  sops.environment.HOME = lib.mkForce "/Users/alex";
                }) "decrypts with other keys"
              );
          in
          pkgs.runCommand "realizer-secrets" { problems = lib.concatStringsSep "\n" problems; } ''
            if [[ -n "$problems" ]]; then
              printf '%s\n' "$problems" >&2
              exit 1
            fi
            touch $out
          '';

        # The build check of the Nix realizer asks Nix what a nix.conf and machines file amount to, and
        # fails on what differs from the model.
        realizer-nix-conf =
          pkgs.runCommand "realizer-nix-conf"
            {
              nativeBuildInputs = [
                pkgs.python3
                pkgs.nix
              ];
            }
            ''
              cp ${./realizers/nixos}/nix-conf-check*.py .
              python3 nix-conf-check-test.py
              touch $out
            '';

        # The build check of the SSH realizer asks sshd what it does for each declared account, Match
        # blocks applied, and fails on what differs from the model.
        realizer-ssh-sshd =
          pkgs.runCommand "realizer-ssh-sshd"
            {
              nativeBuildInputs = [
                pkgs.python3
                pkgs.openssh
              ];
            }
            ''
              python3 ${./realizers/nixos/sshd-check-test.py} ${./realizers/sshd-check.py}
              touch $out
            '';

        # The scripts a Mac's activation runs where the darwin realizers run: the check that asks the
        # Mac's sshd, against configurations laid out as a Mac's, and the comparison of its Tailscale
        # client's state with the model.
        realizer-darwin-scripts =
          pkgs.runCommand "realizer-darwin-scripts"
            {
              nativeBuildInputs = [
                pkgs.python3
                pkgs.openssh
              ];
            }
            ''
              cp ${./realizers/darwin}/*.py .
              python3 sshd-check-test.py ${./realizers/sshd-check.py}
              python3 tailscale-set-test.py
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

        # The NixOS realizer joins edge, core and desk to the tailnet with their tags, names and settings,
        # lets Caddy fetch the certificate of a host's MagicDNS name when a route has it, and gives edge,
        # which doesn't take the tailnet's DNS, the others' names. The check refuses what the model doesn't
        # describe, on NixOS and on the laptop.
        realizer-tailscale =
          let
            inherit (lib) mkOption types;
            option = default: mkOption { inherit default; };
            # The NixOS and nix-darwin options the realizer and the check use, and the units NixOS's
            # Tailscale module makes.
            nixosStubs =
              { config, ... }:
              {
                options = {
                  services.tailscale = {
                    enable = option false;
                    interfaceName = option "tailscale0";
                    extraUpFlags = option [ ];
                    extraSetFlags = option [ ];
                    extraDaemonFlags = option [ ];
                    authKeyFile = option null;
                    authKeyParameters = option {
                      ephemeral = null;
                      preauthorized = null;
                      baseURL = null;
                    };
                    permitCertUid = option null;
                    useRoutingFeatures = option "none";
                    relayServerPort = option null;
                  };
                  services.caddy.user = option "caddy";
                  networking.hosts = mkOption {
                    type = types.attrsOf (types.listOf types.str);
                    default = { };
                  };
                  systemd.services = mkOption {
                    type = types.attrsOf (
                      types.submodule {
                        freeformType = types.attrsOf types.anything;
                        options.enable = option true;
                      }
                    );
                    default = { };
                  };
                  assertions = mkOption { type = types.listOf types.attrs; };
                };
                config.systemd.services = lib.mkIf config.services.tailscale.enable (
                  {
                    tailscaled = { };
                    tailscaled-set = { };
                  }
                  // lib.optionalAttrs (config.services.tailscale.authKeyFile != null) {
                    tailscaled-autoconnect = { };
                  }
                );
              };
            darwinStubs = {
              options = {
                services.tailscale = {
                  enable = option false;
                  overrideLocalDns = option false;
                  package = option pkgs.tailscale;
                };
                system.primaryUser = option "alex";
                environment.etc = mkOption {
                  type = types.attrsOf (
                    types.submodule {
                      freeformType = types.attrsOf types.anything;
                      options.enable = option true;
                    }
                  );
                  default = { };
                };
                system.activationScripts.preActivation.text = mkOption {
                  type = types.lines;
                  default = "";
                };
                system.activationScripts.postActivation.text = mkOption {
                  type = types.lines;
                  default = "";
                };
                assertions = mkOption { type = types.listOf types.attrs; };
              };
            };
            eval =
              resolved: host: platform: extra:
              (lib.evalModules {
                modules = [
                  ./realizers/model.nix
                  (if platform == "nixos" then ./realizers/nixos/tailscale.nix else ./realizers/darwin/tailscale.nix)
                  (if platform == "nixos" then nixosStubs else darwinStubs)
                  {
                    _module.args.pkgs = pkgs;
                    fleetModel = {
                      inherit resolved host;
                    };
                  }
                  extra
                ];
              }).config;
            # A NixOS host the realizer realizes, with the key its install mints.
            realized =
              host: extra:
              eval example host "nixos" {
                imports = [ extra ];
                fleetModel.tailscale.realize = true;
                services.tailscale.authKeyFile = "/var/lib/tailscale/join-key";
              };
            failed = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);
            expect =
              name: got: want:
              lib.optional (got != want) "${name} is ${builtins.toJSON got}, expected ${builtins.toJSON want}";
            refuses =
              name: c: message:
              lib.optional (
                !(lib.any (m: lib.hasInfix message m) (failed c))
              ) "${name} passed or reads ${toString (failed c)}";
            edge = realized "edge" { };
            desk = realized "desk" { };
            # The laptop runs nix-darwin's tailscaled.
            laptop.services.tailscale.enable = true;
            # A route on edge with its MagicDNS name.
            certified = lib.recursiveUpdate example {
              hosts.edge.tailscale.certificate = true;
            };
            withCertificate = eval certified "edge" "nixos" {
              fleetModel.tailscale.realize = true;
              services.tailscale.authKeyFile = "/var/lib/tailscale/join-key";
            };
            problems =
              expect "edge's failures" (failed edge) [ ]
              ++ expect "edge's join" edge.services.tailscale.extraUpFlags [
                "--advertise-tags=tag:server"
                "--hostname=edge"
                "--accept-dns=false"
                "--accept-routes=false"
              ]
              ++ expect "edge's settings at every start" edge.services.tailscale.extraSetFlags [
                "--hostname=edge"
                "--accept-dns=false"
                "--accept-routes=false"
              ]
              ++ expect "edge's /etc/hosts" edge.networking.hosts {
                "100.64.0.2" = [ "core" ];
                "100.64.0.3" = [ "desk" ];
                "100.64.0.4" = [ "laptop" ];
              }
              ++ expect "edge's certificates" edge.services.tailscale.permitCertUid null
              ++ expect "desk's failures" (failed desk) [ ]
              ++ expect "desk's routes" desk.services.tailscale.extraSetFlags [
                "--hostname=desk"
                "--accept-dns=true"
                "--accept-routes=true"
              ]
              ++ expect "desk's /etc/hosts" desk.networking.hosts { }
              ++ expect "a certificate's failures" (failed withCertificate) [ ]
              ++ expect "a certificate" withCertificate.services.tailscale.permitCertUid "caddy"
              ++ refuses "desk left alone" (eval example "desk" "nixos"
                { }
              ) "desk is on the tailnet, but Tailscale's client is off"
              ++ refuses "desk without its key" (eval example "desk" "nixos" {
                fleetModel.tailscale.realize = true;
              }) "authKeyFile is unset"
              ++ refuses "a host off the tailnet" (eval (
                example
                // {
                  hosts = example.hosts // {
                    core = removeAttrs example.hosts.core [ "tailscale" ];
                  };
                }
              ) "core" "nixos" { services.tailscale.enable = true; }) "core isn't on the tailnet"
              ++ refuses "advertised routes" (realized "desk" {
                services.tailscale.extraUpFlags = [ "--advertise-routes=10.0.0.0/8" ];
              }) "tailscale up takes --advertise-routes"
              ++ refuses "Tailscale SSH" (realized "desk" {
                services.tailscale.extraSetFlags = [ "--ssh" ];
              }) "tailscale set takes --ssh"
              ++ refuses "other tags" (realized "desk" {
                services.tailscale.extraUpFlags = lib.mkForce [
                  "--advertise-tags=tag:other"
                  "--hostname=desk"
                  "--accept-dns=true"
                  "--accept-routes=true"
                ];
              }) "--advertise-tags=tag:other; fleet.json says tag:server"
              ++ refuses "a setting left to the last login" (realized "desk" {
                services.tailscale.extraSetFlags = lib.mkForce [ "--hostname=desk" ];
              }) "tailscale set leaves out --accept-dns=true"
              ++ refuses "a flag twice" (realized "desk" {
                services.tailscale.extraSetFlags = lib.mkAfter [ "--hostname=other" ];
              }) "tailscale set gives --hostname more than once"
              ++ refuses "settings left to the last login" (realized "desk" {
                systemd.services.tailscaled-set.enable = false;
              }) "tailscaled-set.service is off"
              ++ refuses "no kernel tunnel" (realized "desk" {
                services.tailscale.interfaceName = "userspace-networking";
              }) "without a kernel tunnel"
              ++ refuses "a daemon flag" (realized "desk" {
                services.tailscale.extraDaemonFlags = [ "--socks5-server=localhost:1080" ];
              }) "tailscaled takes --socks5-server"
              ++ refuses "a daemon variable" (realized "desk" {
                systemd.services.tailscaled.environment.TS_DEBUG_MTU = "1350";
              }) "tailscaled runs with TS_DEBUG_MTU"
              ++ refuses "forwarding" (realized "desk" {
                services.tailscale.useRoutingFeatures = "both";
              }) "forwards for the tailnet"
              ++ refuses "a peer relay" (realized "desk" {
                services.tailscale.relayServerPort = 40000;
              }) "relays for other nodes"
              ++ refuses "another control server" (realized "desk" {
                services.tailscale.authKeyParameters.baseURL = "https://control.example.org";
              }) "joins a control server at https://control.example.org"
              ++ refuses "a coordination server the model doesn't name" (realized "desk" {
                services.tailscale.extraUpFlags = [ "--login-server=https://control.example.org" ];
              }) "tailscale up takes --login-server"
              ++ (
                let
                  controlled = lib.recursiveUpdate example {
                    tailnet.controlUrl = "https://control.example.org";
                  };
                  desk = eval controlled "desk" "nixos" {
                    fleetModel.tailscale.realize = true;
                    services.tailscale.authKeyFile = "/var/lib/tailscale/join-key";
                  };
                in
                expect "a coordination server's failures" (failed desk) [ ]
                ++ expect "the join with a coordination server" desk.services.tailscale.extraUpFlags [
                  "--login-server=https://control.example.org"
                  "--hostname=desk"
                  "--accept-dns=true"
                  "--accept-routes=true"
                ]
                ++ refuses "another coordination server" (eval controlled "desk" "nixos" {
                  fleetModel.tailscale.realize = true;
                  services.tailscale = {
                    authKeyFile = "/var/lib/tailscale/join-key";
                    extraUpFlags = lib.mkForce (
                      map (lib.replaceStrings [ "control" ] [ "other" ]) desk.services.tailscale.extraUpFlags
                    );
                  };
                }) "--login-server=https://other.example.org; fleet.json says https://control.example.org"
                ++ refuses "tags asked of a coordination server" (eval controlled "desk" "nixos" {
                  fleetModel.tailscale.realize = true;
                  services.tailscale = {
                    authKeyFile = "/var/lib/tailscale/join-key";
                    extraUpFlags = [ "--advertise-tags=tag:server" ];
                  };
                }) "tailscale up takes --advertise-tags"
              )
              ++ refuses "an ephemeral key" (realized "desk" {
                services.tailscale.authKeyParameters.ephemeral = true;
              }) "ephemeral node"
              ++ refuses "a certificate without a route" (realized "desk" {
                services.tailscale.permitCertUid = "caddy";
              }) "no route on desk has its MagicDNS name"
              ++ refuses "a route without its certificate" (eval certified "edge" "nixos" {
                services.tailscale = {
                  enable = true;
                  authKeyFile = "/var/lib/tailscale/join-key";
                  extraUpFlags = edge.services.tailscale.extraUpFlags;
                  extraSetFlags = edge.services.tailscale.extraSetFlags;
                };
                networking.hosts = edge.networking.hosts;
              }) "permitCertUid is unset"
              ++ refuses "another unit's command" (realized "desk" {
                systemd.services.exit.script = "tailscale set --advertise-exit-node";
              }) "exit.service runs a tailscale command"
              ++ refuses "a command in ExecStart" (realized "desk" {
                systemd.services.exit.serviceConfig.ExecStart = [ "/bin/tailscale up --exit-node=100.64.0.9" ];
              }) "exit.service runs a tailscale command"
              ++ refuses "names left to MagicDNS" (realized "edge" {
                networking.hosts = lib.mkForce { };
              }) "/etc/hosts doesn't give core at 100.64.0.2"
              ++ expect "the laptop's failures" (failed (eval example "laptop" "darwin" laptop)) [ ]
              ++ refuses "the laptop without its client" (eval example "laptop" "darwin"
                { }
              ) "nix-darwin's tailscaled is off"
              ++ refuses "the daemon beside the app" (eval (lib.recursiveUpdate example {
                hosts.laptop.tailscale.app = true;
              }) "laptop" "darwin" laptop) "beside the Tailscale app"
              ++ refuses "the laptop's resolvers" (eval example "laptop" "darwin" {
                imports = [ laptop ];
                services.tailscale.overrideLocalDns = true;
              }) "overrideLocalDns"
              ++ refuses "a Mac that joins with a key" (eval (lib.recursiveUpdate example {
                hosts.laptop.tailscale.joins = "key";
              }) "laptop" "darwin" laptop) "nothing on a Mac uses one"
              # Realized, a Mac runs nix-darwin's tailscaled unless it runs the app, and its activation sets
              # and checks the client through the CLI of whichever runs, the app's as its user.
              ++ (
                let
                  daemon = eval example "laptop" "darwin" { fleetModel.tailscale.realize = true; };
                  app = eval (lib.recursiveUpdate example {
                    hosts.laptop.tailscale.app = true;
                  }) "laptop" "darwin" { fleetModel.tailscale.realize = true; };
                  runs =
                    c:
                    lib.last (
                      lib.splitString "tailscale-set.py " (lib.trim c.system.activationScripts.postActivation.text)
                    );
                in
                expect "the realized laptop's failures" (failed daemon) [ ]
                ++ expect "the realized laptop's tailscaled" daemon.services.tailscale.enable true
                ++
                  expect "what the realized laptop's activation runs" (lib.tail (lib.splitString " " (runs daemon)))
                    [
                      "root"
                      "${pkgs.tailscale}/bin/tailscale"
                    ]
                ++
                  expect "the realized laptop's resolver/ts.net, which tailscaled writes"
                    (daemon.environment.etc."resolver/ts.net".enable or true)
                    false
                ++
                  expect "whether the realized laptop's activation looks for nix-darwin's ts.net link"
                    (lib.hasInfix "/etc/static/resolver/ts.net" daemon.system.activationScripts.preActivation.text)
                    true
                ++
                  expect "the realized app's activation before it starts"
                    app.system.activationScripts.preActivation.text
                    ""
                ++ expect "the realized app's failures" (failed app) [ ]
                ++ expect "the realized app's tailscaled" app.services.tailscale.enable false
                ++ expect "the realized app's /etc" app.environment.etc { }
                ++ expect "what the realized app's activation runs" (lib.tail (lib.splitString " " (runs app))) [
                  "alex"
                  "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
                ]
              );
          in
          pkgs.runCommand "realizer-tailscale" { problems = lib.concatStringsSep "\n" problems; } ''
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
            pkgs.bun
            (tsrs pkgs)
            pkgs.d2
          ];
        };
      });
    };
}
