# Changelog

Each snapshot squashes the commits that changed this tree in the private repository it is
published from, and lists their subjects.

## Snapshot 42, 2026-12-26

- chore(deps): update toolchain

## Snapshot 41, 2026-12-25

- fix(alerts): critical alerts are red only when something is wrong
- fix(alerts): the Notion gateway's probe asks the gateway, not Notion

## Snapshot 40, 2026-12-23

- fix(slices): the batch yields to agents on every Linux host

## Snapshot 39, 2026-12-23

- chore(deps): update toolchain

## Snapshot 38, 2026-12-22

- build: type-check fleet and fleet-kit with tsrs

## Snapshot 37, 2026-12-21

- build(model): run fleet and fleet-kit generators and checks on Bun

## Snapshot 36, 2026-12-18

- feat(model): a workload class can cap its swap

## Snapshot 35, 2026-12-11

- fix(storage): trim VDO roots daily and alert at 85% physical use
- fix(storage): keep a suspending host awake through running oneshots, and reject a blank VDO reading
- fix(storage): keep services.fstrim.enable = false as the opt-out from trims

## Snapshot 34, 2026-12-11

- fix(slices): a devices class whose weights outrank builds and CI

## Snapshot 33, 2026-12-11

- feat(vms): a vms class with a ceiling, whose units start only while the host has room

## Snapshot 32, 2026-12-10

- fix(darwin): every launchd job on the Macs waits for /nix/store before it starts

## Snapshot 31, 2026-12-08

- feat(model): workload classes get protected floors and OOM scores instead of ceilings
- fix(kit): the explorer draws classes' floors, and the OOM order is best effort
- fix(kit): a class's floor holds through the slices above it, and the OOM order promises less

## Snapshot 30, 2026-12-07

- fix(realizers): tailscaled owns a Mac's /etc/resolver, so it can set the Mac's DNS
- fix(realizers): a Mac's tailscaled writes /etc/resolver again once nix-darwin's ts.net link is gone
- fix(realizers): a Mac keeps rewriting tailscaled's DNS until it sees it work, in either of tailscaled's DNS modes
- fix(realizers): a Mac's DNS rewrite checks that the Mac resolves its own MagicDNS name, not how tailscaled wrote it
- fix(realizers): a Mac's DNS rewrite waits for tailscaled's network map and keeps within its time
- fix(realizers): the Mac's DNS check reads the time left once per step, and skips a status of the wrong shape

## Snapshot 29, 2026-12-07

- feat(workspace-repos): scheduledSync.requireACPower skips scheduled runs on battery

## Snapshot 28, 2026-12-07

- feat(model): maxJobs 0 sends every build to the host's builders

## Snapshot 27, 2026-12-05

- feat(dns): every name a host serves reaches the zone planner
- feat(routes): sign-in, redirects, static roots and wildcards are route features
- feat(ssh): forced-command keys, service SSH host keys and sshd's firewall come from the model

## Snapshot 26, 2026-12-04

- chore(legacy): the NixOS base, backups, ingress and a VDO root disk move out of legacy/

## Snapshot 25, 2026-12-04

- feat(dns): public DNS comes from the fleet model's routes

## Snapshot 24, 2026-12-04

- feat(nix): a host may publish every build into its cache from a post-build hook

## Snapshot 23, 2026-12-02

- feat(tailnet): the model knows the connections the hosts make, and the policy tests them

## Snapshot 22, 2026-12-02

- feat(nix): builds may lock memory where the model says, so VM tests keep theirs out of swap

## Snapshot 21, 2026-12-02

- feat(secrets): every reader on the hosts decrypts with the host's SSH key, not Hauke's age key

## Snapshot 20, 2026-12-02

- feat(nix): a builder may give up on a machine that doesn't answer

## Snapshot 19, 2026-12-02

- feat(model): a tailnet may name a Headscale as its coordination server

## Snapshot 18, 2026-12-02

- fix(realizers): NixOS and nix-darwin run one sshd check, so Linux gets the Mac's rules

## Snapshot 17, 2026-12-02

- feat(realizers): darwin realizers for SSH, Nix, secrets and Tailscale, on for one Mac

## Snapshot 16, 2026-12-02

- fix: the follow-up map takes only the parts of fleet.json it reads

## Snapshot 15, 2026-12-02

- refactor: move what fleet uses from nix-infra-modules into fleet, and drop the input

## Snapshot 14, 2026-12-02

- feat(tailnet): hosts join the tailnet as the fleet model says, and the policy's tag owners follow from it

## Snapshot 13, 2026-12-02

- feat(secrets): each host reads only its own copy of the secrets its model declares

## Snapshot 12, 2026-12-01

- feat(nix): how each host's Nix gets and builds things comes from the fleet model

## Snapshot 11, 2026-12-01

- fix(ssh): the sshd check refuses Include and access lists in Match blocks, which its probes can't see

## Snapshot 10, 2026-12-01

- feat(ssh): who logs in where over SSH comes from the fleet model

## Snapshot 9, 2026-12-01

- feat(model): repositories, and a map of the fleet that work items point at

## Snapshot 8, 2026-12-01

- feat(routes): plain Caddy sites come from the fleet model's routes

## Snapshot 7, 2026-12-01

- feat(health): each deploy's probes come from the fleet model

## Snapshot 6, 2026-11-30

- fix(slices): only jobs run below a MemoryHigh

## Snapshot 5, 2026-11-30

- feat(backup): each host's backup comes from the state the fleet model declares

## Snapshot 4, 2026-11-28

- feat(realizers): the NixOS realizer makes each budgeted class a systemd slice, with the batch as its classes' parent

## Snapshot 3, 2026-11-27

- feat(ci): main keeps the built explorer as the pages step's output

## Snapshot 2, 2026-11-27

- feat(example): a build cache on desk, so the example shows the power check

## Snapshot 1, 2026-11-27

- feat: the fleet as a TypeScript model, phase 0
- fix: review findings on the model, leak guard and explorer
- fix: second round of review findings
- fix: third round of review findings
- feat: build every host from fleet
- feat(model): classes can share one batch ceiling, and builds can go unthrottled
- feat: publish public/ as fleet-kit, with an example fleet and checks of its own
