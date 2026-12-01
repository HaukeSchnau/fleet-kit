// node model/build-test.ts: the health check's findings and probes on small fleets. Exits 1 on a failure.
import { build } from "./build.ts"
import type { FleetInput, Host, Service } from "./types.ts"

const linux: Host = { platform: "nixos", system: "x86_64-linux", power: "always-on", domain: "a.example.net", resources: {}, networks: {} }
const mac: Host = { platform: "darwin", system: "aarch64-darwin", power: "roaming", resources: {}, networks: {} }
const fleet = (services: Record<string, Service>, health: Host["health"] = {}): FleetInput => ({
  zone: "example.net",
  networks: {},
  externals: {},
  hosts: { a: { ...linux, health }, mac },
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

let failed = 0
for (const [name, input, expected] of cases) {
  const resolved = build(input)
  const ids = resolved.findings.filter((f) => f.check === "health").map((f) => f.id)
  if (JSON.stringify(ids) !== JSON.stringify(expected)) {
    console.error(`${name}: found ${JSON.stringify(ids)}, expected ${JSON.stringify(expected)}`)
    failed++
  }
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
console.log(`${cases.length + 2} health cases pass`)
