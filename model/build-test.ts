// bun model/build-test.ts: the route, health, SSH and Nix checks' findings, probes, logins and builders on small fleets.
// Exits 1 on a failure.
import { build } from "./build.ts"
import type { Builder, FleetInput, Grant, Host, HostNix, Service, Size } from "./types.ts"

const linux: Host = { platform: "nixos", system: "x86_64-linux", power: "always-on", domain: "a.example.net", resources: {}, networks: {} }
const mac: Host = { platform: "darwin", system: "aarch64-darwin", power: "roaming", resources: {}, networks: {} }
const fleet = (services: Record<string, Service>, health: Host["health"] = {}): FleetInput => ({
  zone: "example.net",
  networks: {},
  externals: {},
  hosts: { a: { ...linux, health }, b: { ...linux, domain: "b.example.net" }, mac },
  services,
})
const routes = { api: { port: 8000, visibility: "local" }, ui: { port: 8001, visibility: "local" }, live: { visibility: "local", runtime: true } } as const

const cases: [string, FleetInput, string[]][] = [
  ["a route by its key", fleet({ web: { host: "a", routes, health: { route: "ui" } } }), []],
  ["a route that doesn't exist", fleet({ web: { host: "a", routes, health: { route: "uii" } } }), ["health:web@a:route:uii"]],
  ["a route made at runtime", fleet({ web: { host: "a", routes, health: { route: "live" } } }), ["health:web@a:route:live"]],
  ["a deploy that waits for a 401", fleet({ web: { host: "a", routes: { ui: { ...routes.ui, health: { path: "/mcp", status: [401] } } }, health: { route: "ui" } } }), ["health:web@a:route:ui"]],
  ["a unit without its type", fleet({}, { units: ["caddy"] }), ["health:host:a:caddy"]],
  ["a unit on a Mac", fleet({ app: { host: ["a", "mac"], health: { units: ["app.service"] } } }), ["health:app@mac:app.service"]],
  ["a unit probed twice", fleet({ app: { host: "a", health: { units: ["app.service"] } } }, { units: ["app.service"] }), ["health:app@a:app.service:duplicate"]],
  ["a host the service doesn't run on", fleet({ app: { host: "a", health: { mac: { units: ["app.service"] } } } }), ["health:service:app:mac"]],
  ["one host's probes", fleet({ app: { host: ["a", "mac"], health: { a: { units: ["app.service"] } } } }), []],
]

const routeCases: [string, FleetInput, string[]][] = [
  ["a proxy with its own site", fleet({ web: { host: "a", routes: { ui: { port: 8001, visibility: "local", custom: "signs in first" } } } }), []],
  ["a redirect without a port", fleet({ web: { host: "a", routes: { old: { visibility: "local", custom: "redirects to ui" } } } }), []],
  ["a route with nothing behind it", fleet({ web: { host: "a", routes: { ui: { visibility: "local" } } } }), ["routes:web@a:ui:port"]],
  ["a runtime route with its own site", fleet({ web: { host: "a", routes: { live: { visibility: "local", runtime: true, custom: "x" } } } }), ["routes:web@a:live:custom"]],
  ["an empty reason", fleet({ web: { host: "a", routes: { ui: { port: 8001, visibility: "local", custom: " " } } } }), ["routes:web@a:ui:custom"]],
  ["a route on a host the service doesn't run on", fleet({ web: { host: "a", routes: { ui: { port: 8001, visibility: "local", hosts: ["mac"] } } } }), ["routes:service:web:ui:mac"]],
  ["a route on no host", fleet({ web: { host: "a", routes: { ui: { port: 8001, visibility: "local", hosts: [] } } } }), ["routes:service:web:ui:hosts"]],
  ["Caddy holding a UDP port", fleet({ dns: { host: "a", endpoints: { query: { protocol: "udp", port: 53, visibility: "local", caddy: "x" } } } }), ["routes:dns@a:query:caddy"]],
  ["a name on two hosts", fleet({ web: { host: ["a", "b"], routes: { ui: { port: 8001, visibility: "local", fqdn: "ui.example.net" } } } }), ["routes:web@b:ui.example.net:duplicate:web@a"]],
  ["a redirect", fleet({ web: { host: "a", routes: { old: { visibility: "local", redirect: "https://ui.example.net" } } } }), []],
  ["a redirect to a path", fleet({ web: { host: "a", routes: { old: { visibility: "local", redirect: "https://ui.example.net/x" } } } }), ["routes:web@a:old:redirect"]],
  ["sign-in for a local route", fleet({ web: { host: "a", routes: { ui: { port: 8001, visibility: "local", signIn: "proxy" } } } }), ["routes:web@a:ui:signIn"]],
  ["files from a root with a space", fleet({ web: { host: "a", routes: { files: { visibility: "local", static: true, root: "/srv/shared files" } } } }), ["routes:web@a:files:root"]],
  ["sign-in without a port", fleet({ web: { host: "a", routes: { ui: { visibility: "local", signIn: "proxy", custom: "x" } } } }), ["routes:web@a:ui:signIn"]],
  ["files from a relative root", fleet({ web: { host: "a", routes: { files: { visibility: "local", static: true, root: "srv" } } } }), ["routes:web@a:files:root"]],
  ["a listing without a root", fleet({ web: { host: "a", routes: { files: { visibility: "local", static: true, browse: true } } } }), ["routes:web@a:files:browse"]],
  ["a wildcard with a port", fleet({ web: { host: "a", routes: { all: { port: 9000, visibility: "local", fqdn: "*.x.example.net" } } } }), ["routes:web@a:all:wildcard"]],
  ["a health path", fleet({ web: { host: "a", routes: { ui: { ...routes.ui, health: { path: "/mcp", status: [401] } } } } }), []],
  ["a health path without its slash", fleet({ web: { host: "a", routes: { ui: { ...routes.ui, health: { path: "health" } } } } }), ["routes:web@a:ui:health"]],
  ["a health path on a runtime route", fleet({ web: { host: "a", routes: { live: { ...routes.live, health: { path: "/health" } } } } }), ["routes:web@a:live:health"]],
]

// Two Linux hosts on a tailnet, a key on each, and an account on each that the other's key logs in as.
const key = (n: number) => `ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI${String(n).repeat(43)}`
const sshFleet = (a: Partial<Host> = {}, b: Partial<Host> = {}, services: Record<string, Service> = {}): FleetInput => ({
  zone: "example.net",
  networks: { tailnet: { kind: "overlay" }, lan: { kind: "lan" } },
  externals: {},
  keys: { ka: { publicKey: `${key(1)} a`, heldOn: ["a"], purpose: "a's" }, kb: { publicKey: key(2), heldOn: ["b"], purpose: "b's" } },
  hosts: {
    a: { ...linux, networks: { tailnet: { address: "100.64.0.1", address6: "fd00::1" } }, ssh: { hostKey: key(3) }, logins: { ops: { purpose: "x", keys: ["kb"], dials: true } }, ...a },
    b: { ...linux, networks: { tailnet: { address: "100.64.0.2" }, lan: { address: "10.0.0.2" } }, ssh: { hostKey: key(4), aliases: ["bee"] }, logins: { ops: { purpose: "x", keys: ["ka"], dials: true } }, ...b },
  },
  services,
})
const forge = (endpoint: Partial<{ hostKey: string; names: string[] }>): Record<string, Service> =>
  ({ forge: { host: "a", endpoints: { ssh: { protocol: "tcp", port: 22, visibility: "tailnet", ...endpoint } } } })
const sshCases: [string, FleetInput, string[]][] = [
  ["each dials the other", sshFleet(), []],
  ["a service's SSH server", sshFleet({}, {}, forge({ hostKey: key(5), names: ["git.example.net"] })), []],
  ["a service's host key without names", sshFleet({}, {}, forge({ hostKey: key(5) })), ["ssh:forge@a:ssh:names"]],
  ["a service's SSH server by a pattern", sshFleet({}, {}, forge({ hostKey: key(5), names: ["*"] })), ["ssh:forge@a:ssh:names"]],
  ["a service's host key with a comment", sshFleet({}, {}, forge({ hostKey: `${key(5)} forge`, names: ["git.example.net"] })), ["ssh:forge@a:ssh:hostKey"]],
  ["a key nothing names", sshFleet({ logins: { ops: { purpose: "x", keys: ["kc"] } } }), ["references:host:a:key:kc", "ssh:host:b:ops:dials:a"]],
  ["from a host that doesn't hold the key", sshFleet({ logins: { ops: { purpose: "x", keys: [{ key: "kb", from: ["a"] }] } } }), ["ssh:host:a:ops:kb:from:a", "ssh:host:b:ops:dials:a"]],
  ["from a host on no shared network", sshFleet({ networks: { lan: { address: "10.0.0.1" } }, ssh: { hostKey: key(3), address: "10.0.0.1" }, logins: { ops: { purpose: "x", keys: [{ key: "kb", from: ["b"] }] } } }, { networks: { tailnet: { address: "100.64.0.2" } }, logins: {} }), ["ssh:host:a:ops:kb:from:b"]],
  ["an account twice", sshFleet({}, {}, { svc: { host: "a", logins: { ops: { purpose: "y", keys: ["kb"] } } } }), ["ssh:svc@a:ops:duplicate"]],
  ["passwords and home keys", sshFleet({ ssh: { hostKey: key(3), passwords: true, homeKeys: true } }), ["ssh:host:a:homeKeys", "ssh:host:a:passwords"]],
  ["a host key with its comment", sshFleet({ ssh: { hostKey: `${key(3)} root@a` } }), ["ssh:host:a:hostKey"]],
  ["an alias that names another host", sshFleet({ ssh: { hostKey: key(3), aliases: ["b"] } }), ["ssh:host:b:alias:b"]],
  ["dialing a host no key of its reaches", sshFleet({}, { logins: { ops: { purpose: "x", keys: ["kb"] } } }), ["ssh:host:a:ops:dials:b"]],
  ["a forced command for every session", sshFleet({}, { logins: { ops: { purpose: "x", keys: ["ka"], command: "y" } } }), ["ssh:host:a:ops:dials:b"]],
]

// a sends x86_64-linux builds to b, as ops with a's key, and publishes into b's cache, whose push login the model
// gives a's key.
const sign = (n: number) => `${n}.example.net-1:${String(n).repeat(43)}=`
const pushLogin = (keys: Grant[] = []) => ({ cache: { host: "b" as const, logins: { push: { purpose: "z", keys } } } })
const nixFleet = (a: Partial<HostNix> = {}, b: Partial<HostNix> = {}, services: Record<string, Service> = pushLogin()): FleetInput => {
  const base = sshFleet({}, {}, services)
  return {
    ...base,
    caches: { up: { url: "https://up.example.net", key: sign(1), purpose: "x" }, own: { url: "https://own.example.net", key: sign(2), purpose: "y", service: "cache", publish: { login: "push", command: "receive" } } },
    hosts: {
      a: { ...base.hosts.a, nix: { substituters: ["up", "own"], trustedUsers: ["root"], builders: [{ host: "b", systems: ["x86_64-linux"], maxJobs: 1, features: ["kvm"], user: "ops", key: "ka" }], publishes: { cache: "own", key: sign(3), sshKey: "ka" }, ...a } },
      b: { ...base.hosts.b, nix: { substituters: ["up"], trustedUsers: ["root", "ops"], features: ["kvm"], ...b } },
    },
  }
}
const builder = (b: Partial<Builder>): Partial<HostNix> => ({ builders: [{ host: "b", systems: ["x86_64-linux"], maxJobs: 1, features: ["kvm"], user: "ops", key: "ka", ...b }] })
const nixCases: [string, FleetInput, string[]][] = [
  ["a builds on b and publishes into b's cache", nixFleet(), []],
  ["i686 on an x86_64 host", nixFleet(builder({ systems: ["x86_64-linux", "i686-linux"] })), []],
  ["a cache nothing names", nixFleet({ substituters: ["up", "nope"] }), ["references:host:a:substituter:nope"]],
  ["a cache twice", nixFleet({ substituters: ["up", "up"] }), ["nix:host:a:substituters:up"]],
  ["an outside machine", nixFleet({ builders: [{ address: "build.example.org", systems: ["x86_64-linux"], maxJobs: 1, user: "root", key: "ka" }] }), ["nix:host:a:builder:build.example.org"]],
  ["a system the builder doesn't build", nixFleet(builder({ systems: ["aarch64-linux"] })), ["nix:host:a:builder:b:aarch64-linux"]],
  ["a feature the builder doesn't have", nixFleet(builder({ features: ["big-parallel"] })), ["nix:host:a:builder:b:big-parallel"]],
  ["a builder that declares no features", nixFleet({}, { features: undefined }), ["nix:host:a:builder:b:features"]],
  ["an account the builder doesn't trust", nixFleet({}, { trustedUsers: ["root"] }), ["nix:host:a:builder:b:trusted"]],
  ["an account that doesn't log in there", nixFleet(builder({ user: "nobody" })), ["nix:host:a:builder:b:trusted", "nix:host:a:builder:b:user"]],
  ["a key the host doesn't hold", nixFleet(builder({ key: "kb" })), ["nix:host:a:builder:b:key", "nix:host:a:builder:b:user"]],
  ["an address that isn't the builder's", nixFleet(builder({ address: "10.9.9.9" })), ["nix:host:a:builder:b:address"]],
  ["the builder's LAN address", nixFleet(builder({ address: "10.0.0.2" })), []],
  ["waiting no time for a builder", nixFleet(builder({ connectTimeout: 0 })), ["nix:host:a:builder:b:connectTimeout"]],
  ["waiting part of a second for a builder", nixFleet(builder({ connectTimeout: 0.5 })), ["nix:host:a:builder:b:connectTimeout"]],
  ["publishing into a cache the fleet doesn't serve", nixFleet({ publishes: { cache: "up", key: sign(3), sshKey: "ka" } }), ["nix:host:a:publishes"]],
  ["publishing with a key the host doesn't hold", nixFleet({ publishes: { cache: "own", key: sign(3), sshKey: "kb" } }), ["nix:host:a:publishes:sshKey"]],
  ["publishing with a key nothing names", nixFleet({ publishes: { cache: "own", key: sign(3), sshKey: "kc" } }), ["nix:host:a:publishes:sshKey", "references:cache@b:key:kc"]],
  ["publishing into a cache without its login", nixFleet({}, {}, { cache: { host: "b" } }), ["nix:host:a:publishes:login"]],
  ["a host that stops publishing", nixFleet({ publishes: undefined }), []],
  ["maxFree without minFree", nixFleet({ maxFree: "2G" }), ["nix:host:a:maxFree"]],
  ["maxFree below minFree", nixFleet({ minFree: "4G", maxFree: "2G" }), ["nix:host:a:maxFree"]],
  ["a collection that keeps hours", nixFleet({ gc: { keep: "3h" } }), ["nix:host:a:gc"]],
  ["no local builds, all on b", nixFleet({ maxJobs: 0 }), []],
  ["no local builds and no builders", nixFleet({ maxJobs: 0, builders: [] }), ["nix:host:a:maxJobs"]],
]

let failed = 0
for (const [name, input, expected] of nixCases) {
  const ids = build(input).findings.filter((f) => f.check === "nix" || f.check === "references").map((f) => f.id)
  if (JSON.stringify(ids) !== JSON.stringify(expected)) {
    console.error(`${name}: found ${JSON.stringify(ids)}, expected ${JSON.stringify(expected)}`)
    failed++
  }
}
// The push login takes the key of each host that publishes into b's cache, running the cache's command for it, and
// keys declared on it are an error; once a stops publishing, nothing logs in as push.
const publishGrants = (input: FleetInput) => {
  const r = build(input)
  return { keys: r.hosts.b.ssh.logins.find((l) => l.name === "push")?.keys.map((g) => `${g.key} ${g.command}`), ssh: r.findings.filter((f) => f.check === "ssh").map((f) => f.id) }
}
const pushCases: [string, FleetInput, ReturnType<typeof publishGrants>][] = [
  ["a publishes", nixFleet(), { keys: ["ka receive a"], ssh: [] }],
  ["a stops publishing", nixFleet({ publishes: undefined }), { keys: [], ssh: [] }],
  ["a key declared on the publish login", nixFleet({}, {}, pushLogin(["kb"])), { keys: ["ka receive a"], ssh: ["ssh:cache@b:push:keys"] }],
]
{
  // With fromPublisher, each grant lets the key in only from its publisher's addresses on the networks it
  // shares with the cache's host.
  const input = nixFleet()
  input.caches!.own.publish = { login: "push", command: "receive", fromPublisher: true }
  const grant = build(input).hosts.b.ssh.logins.find((l) => l.name === "push")?.keys[0]
  if (JSON.stringify(grant?.from) !== JSON.stringify(["100.64.0.1", "fd00::1"]) || !grant?.line.startsWith(`from="100.64.0.1,fd00::1" `)) {
    console.error(`fromPublisher: found ${JSON.stringify(grant)}`)
    failed++
  }
}
for (const [name, input, expected] of pushCases) {
  const got = publishGrants(input)
  if (JSON.stringify(got) !== JSON.stringify(expected)) {
    console.error(`${name}: found ${JSON.stringify(got)}, expected ${JSON.stringify(expected)}`)
    failed++
  }
}
// b lets its builds lock memory, which needs a builds class to admit and score them.
const locking = (builds: Size | undefined, b: Partial<Host> = {}): FleetInput => {
  const input = nixFleet({}, { lockMemory: true })
  return { ...input, hosts: { ...input.hosts, b: { ...input.hosts.b, ...(builds && { budgets: { builds: { floor: builds } } }), ...b } } }
}
const lockCases: [string, FleetInput, string[]][] = [
  ["locked memory in a builds class", locking("6G"), []],
  ["locked memory without a builds class", locking(undefined), ["nix:host:b:lockMemory"]],
  ["locked memory on a Mac", locking("6G", { platform: "darwin", system: "aarch64-darwin" }), ["nix:host:b:lockMemory"]],
]
for (const [name, input, expected] of lockCases) {
  const ids = build(input).findings.filter((f) => f.id.endsWith(":lockMemory")).map((f) => f.id)
  if (JSON.stringify(ids) !== JSON.stringify(expected)) {
    console.error(`${name}: found ${JSON.stringify(ids)}, expected ${JSON.stringify(expected)}`)
    failed++
  }
}
if (build(locking("6G")).hosts.b.nix!.lockMemory !== true || "lockMemory" in build(nixFleet()).hosts.b.nix!) {
  console.error("b's lockMemory doesn't resolve, or a host without it gets it")
  failed++
}

const nixed = build(nixFleet({ ...builder({ address: "10.0.0.2", connectTimeout: 5 }), publishes: { cache: "own", key: sign(3), sshKey: "ka", onBuild: true } }))
const nixWant = [
  { host: "b", address: "10.0.0.2", port: 22, user: "ops", key: "ka", systems: ["x86_64-linux"], maxJobs: 1, speedFactor: 1, features: ["kvm"], connectTimeout: 5, publicHostKey: btoa(`${key(4)}\n`) },
  { cache: "own", url: "https://own.example.net", key: sign(3), onBuild: true },
  [{ cache: "own", url: "https://own.example.net", publishers: [{ host: "a", key: sign(3) }] }],
  ["buildsOn host:a host:b", "publishesTo host:a cache@b"],
  { maxJobs: "auto", cores: 0, sandbox: true, systems: ["x86_64-linux", "i686-linux"] },
]
const { maxJobs, cores, sandbox, systems } = nixed.hosts.a.nix!
const nixGot = [
  nixed.hosts.a.nix!.builders[0], nixed.hosts.a.nix!.publishes, nixed.hosts.b.nix!.serves,
  nixed.edges.filter((e) => e.kind === "buildsOn" || e.kind === "publishesTo").map((e) => `${e.kind} ${e.from} ${e.to}`),
  { maxJobs, cores, sandbox, systems },
]
if (JSON.stringify(nixGot) !== JSON.stringify(nixWant)) {
  console.error(`a's Nix resolves to ${JSON.stringify(nixGot)}, expected ${JSON.stringify(nixWant)}`)
  failed++
}
if ("onBuild" in build(nixFleet()).hosts.a.nix!.publishes!) {
  console.error("a publishes on every build, though it doesn't say so")
  failed++
}

for (const [name, input, expected] of sshCases) {
  const resolved = build(input)
  const ids = resolved.findings.filter((f) => f.check === "ssh" || f.check === "references").map((f) => f.id)
  if (JSON.stringify(ids) !== JSON.stringify(expected)) {
    console.error(`${name}: found ${JSON.stringify(ids)}, expected ${JSON.stringify(expected)}`)
    failed++
  }
}
const mesh = build(sshFleet({ logins: { ops: { purpose: "x", keys: ["kb"] }, push: { purpose: "z", keys: [{ key: "kb", from: ["b"], command: "receive" }] } } }))
const push = mesh.hosts.a.ssh.logins.find((l) => l.name === "push")?.keys[0]
const peerB = mesh.hosts.a.ssh.hosts.find((p) => p.host === "b")
const meshWant = [
  { key: "kb", line: `from="100.64.0.2" ${key(2)}`, from: ["100.64.0.2"], command: "receive" },
  { host: "b", names: ["b", "bee"], address: "100.64.0.2", addresses: ["100.64.0.2", "b", "10.0.0.2"], port: 22, forwardAgent: false, hostKey: key(4), logins: ["ops"] },
  ["logsIn host:a login:ops@b", "logsIn host:b login:ops@a", "logsIn host:b login:push@a"],
]
const meshGot = [push, peerB, mesh.edges.filter((e) => e.kind === "logsIn").map((e) => `${e.kind} ${e.from} ${e.to}`)]
if (JSON.stringify(meshGot) !== JSON.stringify(meshWant)) {
  console.error(`the mesh resolves to ${JSON.stringify(meshGot)}, expected ${JSON.stringify(meshWant)}`)
  failed++
}

for (const [check, list] of [["health", cases], ["routes", routeCases]] as const)
  for (const [name, input, expected] of list) {
    const resolved = build(input)
    const ids = resolved.findings.filter((f) => f.check === check).map((f) => f.id)
    if (JSON.stringify(ids) !== JSON.stringify(expected)) {
      console.error(`${name}: found ${JSON.stringify(ids)}, expected ${JSON.stringify(expected)}`)
      failed++
    }
  }

const split = build(fleet({ web: { host: ["a", "b"], routes: { ui: { port: 8001, visibility: "local" }, only: { port: 8002, visibility: "local", hosts: ["b"] } } } })).hosts
if (JSON.stringify([split.a.routes.map((r) => r.fqdn), split.b.routes.map((r) => r.fqdn)]) !== JSON.stringify([["ui.a.example.net"], ["only.b.example.net", "ui.b.example.net"]])) {
  console.error(`routes limited to b reach ${JSON.stringify([split.a.routes, split.b.routes])}`)
  failed++
}

const probes = build(fleet({ web: { host: "a", routes: { ...routes, ui: { ...routes.ui, health: { path: "/health" } } }, health: { route: "ui", units: ["web.service"] } } }, { units: ["sshd.service"] })).hosts.a.health
const want = { units: [{ unit: "sshd.service" }, { unit: "web.service", instance: "web@a" }], http: [{ instance: "web@a", url: "https://ui.a.example.net/health" }] }
if (JSON.stringify(probes) !== JSON.stringify(want)) {
  console.error(`probes are ${JSON.stringify(probes)}, expected ${JSON.stringify(want)}`)
  failed++
}
const mine = build(fleet({ app: { host: ["a", "mac"], health: { a: { units: ["app.service"] } } } })).hosts.mac.health.units
if (mine.length) {
  console.error(`mac probes ${JSON.stringify(mine)}, though only a's were declared`)
  failed++
}

// A host keeps its reserve, its services' budgets and its classes' floors for sure, and each class can
// reach what the other floors leave.
const floored = (budgets: Host["budgets"], batch?: Host["batch"]) => {
  const input = fleet({ cache: { host: "b", budget: { memory: "1G" } } })
  const b: Host = { ...input.hosts.b, resources: { memory: "16G", reserve: "2G" }, budgets, ...(batch && { batch }) }
  return build({ ...input, hosts: { ...input.hosts, b } })
}
const GiB = 2 ** 30
const fitting = floored({ agents: { floor: "4G" }, ci: { floor: "3G", each: "2G", slots: 4 }, builds: { floor: "2G" } }, { classes: ["ci", "builds"] })
const fitted = fitting.hosts.b
const fitGot = { floors: fitted.floors / GiB, reach: fitted.slices.ci?.reach! / GiB, batch: fitted.batch?.floor! / GiB, slots: fitted.slices.ci?.slots, errors: fitting.findings.filter((f) => f.check === "capacity" && f.severity === "error").length }
if (JSON.stringify(fitGot) !== JSON.stringify({ floors: 12, reach: 7, batch: 5, slots: 4, errors: 0 })) {
  console.error(`floors that fit: found ${JSON.stringify(fitGot)}`)
  failed++
}
// A class with a ceiling reaches no more than it, and its floor of 0 takes nothing from the others.
const ceiled = floored({ agents: { floor: "4G" }, vms: { floor: "0G", ceiling: "8G", swap: "1G" } }).hosts.b
const ceilGot = { vms: ceiled.slices.vms?.reach! / GiB, swap: ceiled.slices.vms?.swap! / GiB, agents: ceiled.slices.agents?.reach! / GiB, floors: ceiled.floors / GiB }
if (JSON.stringify(ceilGot) !== JSON.stringify({ vms: 8, swap: 1, agents: 13, floors: 7 })) {
  console.error(`a class with a ceiling: found ${JSON.stringify(ceilGot)}`)
  failed++
}
const aboveIds = floored({ vms: { floor: "8G", ceiling: "4G" } }).findings.filter((f) => f.check === "capacity" && f.severity === "error").map((f) => f.id)
if (JSON.stringify(aboveIds) !== JSON.stringify(["capacity:host:b:ceiling:vms"])) {
  console.error(`a floor above its ceiling: found ${JSON.stringify(aboveIds)}`)
  failed++
}
const overIds = floored({ agents: { floor: "10G" }, ci: { floor: "4G" } }).findings.filter((f) => f.check === "capacity" && f.severity === "error").map((f) => f.id)
if (JSON.stringify(overIds) !== JSON.stringify(["capacity:host:b:floors"])) {
  console.error(`floors past the RAM: found ${JSON.stringify(overIds)}`)
  failed++
}

if (failed) process.exit(1)
console.log(`${cases.length + 2} health, ${routeCases.length + 1} route, ${sshCases.length + 1} SSH and ${nixCases.length + lockCases.length + 2} Nix cases pass`)
