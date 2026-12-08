import { hosts } from "../model/index.ts"

// Alex's account on every host, for them and their agents, which dial the other hosts by name.
const logins = { alex: { purpose: "Alex and their agents", keys: ["alex"], dials: true } }
// Every host substitutes from the package set's cache, then desk's, and trusts Alex, as whom builds log in.
const nix = { substituters: ["upstream", "builds"], trustedUsers: ["root", "alex"] }
const x86 = ["nixos-test", "benchmark", "big-parallel", "kvm"]
// The servers join the tailnet with a key their install mints, which carries their tag.
const server = { tags: ["tag:server"] }

// A made-up fleet: two rented servers, a desktop at home that sleeps, and a laptop.
const all = hosts({
  edge: {
    platform: "nixos",
    system: "aarch64-linux",
    provider: "hoster",
    power: "always-on",
    domain: "example.net",
    ssh: { port: 2222, hostKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFYlTVE3S0LPBhs2KFC+ULG/HlrsLvg8CZDhPNsU4dKF", aliases: ["gw"], forwardAgent: true },
    logins,
    // CI builds here, sends x86_64 builds to desk, and publishes what it builds into desk's cache.
    nix: {
      ...nix, maxJobs: 2, gc: { keep: "7d" }, features: [...x86, "gccarch-armv8-a"],
      builders: [{ host: "desk", systems: ["x86_64-linux"], maxJobs: 4, features: ["big-parallel"], user: "alex", key: "alex" }],
      publishes: { cache: "builds", key: "edge-1:bWFkZS11cCBrZXkgdGhhdCBlZGdlIHNpZ25zIHdpdGg=", sshKey: "ci-push" },
    },
    resources: { cpu: 4, memory: "8G", reserve: "1G" },
    networks: { internet: { publicIngress: true }, tailnet: { address: "100.64.0.1" } },
    // Public resolvers answer for it, so it finds the others' names in /etc/hosts.
    tailscale: { ...server, acceptDns: false },
    budgets: { ci: { floor: "1G", each: "1G", slots: 3 } },
    state: { "ssh-host-keys": { path: "/etc/ssh", backup: "daily" } },
    // Its backup's repository password.
    secrets: ["backup/{host}/password"],
  },
  core: {
    platform: "nixos",
    system: "aarch64-linux",
    provider: "hoster",
    power: "always-on",
    domain: "core.example.net",
    ssh: { hostKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMNlATpf4jG100dJSK2MG5VEHuSpIAU9GpJOmIKtg1RX", forwardAgent: true },
    logins,
    nix: { ...nix, features: [...x86, "gccarch-armv8-a"], gc: { keep: "3d" } },
    resources: { cpu: 4, memory: "8G", reserve: "1G" },
    networks: { internet: {}, tailnet: { address: "100.64.0.2" } },
    tailscale: server,
    budgets: { builds: { floor: "2G" } },
    // The forge's own probes come with it (services/forge).
    health: { units: ["sshd.service"] },
    state: {
      postgresql: { path: "/var/lib/postgresql", backup: { none: "the cluster's files; its databases are dumped" } },
      "build-cache": { kind: "cache", path: "/root/.cache" },
    },
  },
  desk: {
    platform: "nixos",
    system: "x86_64-linux",
    power: "sleeps",
    domain: "desk.example.net",
    ssh: { hostKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPCb3Pb+vC/50guNIgSm+FpnxqFF9uMOzFKoD2D/K3Ov", forwardAgent: true },
    logins,
    // Its VM tests lock their guests' memory, so a busy desk swaps other builds instead.
    nix: { ...nix, cores: 8, minFree: "10G", maxFree: "20G", features: x86, gc: { keep: "3d" }, lockMemory: true },
    resources: { cpu: 16, memory: "32G", reserve: "2G" },
    networks: { "home-lan": { address: "192.168.1.10" }, tailnet: { address: "100.64.0.3" } },
    tailscale: { ...server, acceptRoutes: true },
    // Each class keeps what one or two of its units need; above that each takes what is free.
    budgets: { agents: { floor: "4G" }, ci: { floor: "4G", each: "2G", slots: 3 }, builds: { floor: "2G" } },
    // CI and builds share a parent slice, which protects their floors together.
    batch: { classes: ["ci", "builds"] },
  },
  laptop: {
    platform: "darwin",
    system: "aarch64-darwin",
    power: "roaming",
    ssh: { hostKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGMOt9nerEV9o3Q1EwpHeIuoB71nAs6KTu/MSw6fOgpV" },
    logins,
    nix: { ...nix, builders: [{ host: "core", systems: ["aarch64-linux"], maxJobs: 2, speedFactor: 2, user: "alex", key: "alex" }] },
    resources: { memory: "16G" },
    networks: { tailnet: { address: "100.64.0.4" } },
    // Alex's own laptop, signed in as them.
    tailscale: { owner: "alex@example.net" },
  },
})

export default all
export type HostName = keyof typeof all
