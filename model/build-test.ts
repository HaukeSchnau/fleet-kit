// node model/build-test.ts: the route, health and SSH checks' findings, probes and logins on small fleets.
// Exits 1 on a failure.
import { build } from "./build.ts"
import type { FleetInput, Host, Service } from "./types.ts"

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
  ["a route by its key", fleet({ web: { host: "a", routes, health: { http: "/health", route: "ui" } } }), []],
  ["a route that doesn't exist", fleet({ web: { host: "a", routes, health: { http: "/health", route: "uii" } } }), ["health:web@a:route:uii"]],
  ["several routes and none picked", fleet({ web: { host: "a", routes, health: { http: "/health" } } }), ["health:web@a:route"]],
  ["a route made at runtime", fleet({ web: { host: "a", routes, health: { http: "/health", route: "live" } } }), ["health:web@a:route:live"]],
  ["no route", fleet({ web: { host: "a", health: { http: "/health" } } }), ["health:web@a"]],
  ["a route without a path", fleet({ web: { host: "a", routes, health: { route: "ui" } } }), ["health:web@a:route"]],
  ["a path without its slash", fleet({ web: { host: "a", routes, health: { http: "health", route: "ui" } } }), ["health:web@a:http"]],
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
const sshCases: [string, FleetInput, string[]][] = [
  ["each dials the other", sshFleet(), []],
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

let failed = 0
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

const probes = build(fleet({ web: { host: "a", routes, health: { http: "/health", route: "ui", units: ["web.service"] } } }, { units: ["sshd.service"] })).hosts.a.health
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

if (failed) process.exit(1)
console.log(`${cases.length + 2} health, ${routeCases.length + 1} route and ${sshCases.length + 1} SSH cases pass`)
