// node model/dns-test.ts: public DNS for the zone from the routes, and the findings when a name wouldn't
// resolve to the host that serves it. Exits 1 on a failure.
import { build } from "./build.ts"
import type { FleetInput, Host, Service } from "./types.ts"

const linux: Host = { platform: "nixos", system: "x86_64-linux", power: "always-on", resources: {}, networks: {} }
// edge is the zone's ingress, core and lab serve their own domains, lab also the subtree lab.example.net.
const fleet = (services: Record<string, Service>, hosts: Record<string, Partial<Host>> = {}): FleetInput => ({
  zone: "example.net",
  networks: { tailnet: { kind: "overlay" }, internet: { kind: "internet" } },
  externals: {},
  hosts: {
    edge: { ...linux, domain: "example.net", networks: { tailnet: { address: "100.64.0.1" }, internet: { address: "203.0.113.1", publicIngress: true } }, ...hosts.edge },
    core: { ...linux, domain: "core.example.net", networks: { tailnet: { address: "100.64.0.2" }, internet: {} }, ...hosts.core },
    lab: { ...linux, domain: "box.example.net", networks: { tailnet: { address: "100.64.0.3" } }, ...hosts.lab },
  },
  services,
})
const services: Record<string, Service> = {
  site: { host: "edge", routes: { www: { visibility: "public", static: true }, shop: { visibility: "public", runtime: true }, ops: { port: 9000, visibility: "tailnet", fqdn: "ops.team.example.net" } } },
  previews: { host: "edge", routes: { all: { visibility: "tailnet", fqdn: "*.preview.example.net" }, team: { visibility: "tailnet", fqdn: "*.team.example.net" } } },
  forge: { host: "core", routes: { git: { port: 3000, visibility: "tailnet", fqdn: "git.example.net" }, ci: { port: 3001, visibility: "tailnet" } } },
  dev: { host: "lab", routes: { instances: { visibility: "tailnet", fqdn: "*.lab.example.net", custom: "the instances' certificate" } } },
}

let failed = 0
const check = (name: string, actual: unknown, expected: unknown) => {
  if (JSON.stringify(actual) !== JSON.stringify(expected)) {
    console.error(`${name}: ${JSON.stringify(actual)}, expected ${JSON.stringify(expected)}`)
    failed++
  }
}

check("the zone", build(fleet(services)).dns, {
  zone: "example.net", ingress: "edge", publicAddress: "203.0.113.1", privateAddress: "100.64.0.1",
  routes: [{ hostName: "ops.team.example.net", visibility: "tailnet" }, { hostName: "shop.example.net", visibility: "public" }, { hostName: "www.example.net", visibility: "public" }],
  wildcardParents: ["preview", "team"],
  hostDomains: { "box.example.net": "100.64.0.3", "core.example.net": "100.64.0.2", "lab.example.net": "100.64.0.3" },
  directAddresses: { "ci.core.example.net": "100.64.0.2", "git.example.net": "100.64.0.2" },
})
check("no ingress", build(fleet(services, { edge: { domain: "edge.example.net" } })).dns, undefined)
check("a host without a tailnet address", build(fleet(services, { lab: { networks: {} } })).dns, undefined)
check("a name below its host's domain that another host's wildcard covers", build(fleet({ ...services, mon: { host: "core", routes: { m: { port: 3003, visibility: "tailnet", fqdn: "m.lab.core.example.net" } } }, dev: { host: "lab", routes: { instances: { visibility: "tailnet", fqdn: "*.lab.core.example.net", custom: "x" } } } })).dns?.directAddresses["m.lab.core.example.net"], "100.64.0.2")
check("a name that is its own wildcard's parent", build(fleet({ ...services, top: { host: "lab", routes: { top: { port: 3004, visibility: "tailnet", fqdn: "lab.example.net" } } } })).dns?.directAddresses["lab.example.net"], "100.64.0.3")
check("a name that is its host's domain", build(fleet({ ...services, top: { host: "core", routes: { top: { port: 3002, visibility: "tailnet", fqdn: "core.example.net" } } } })).dns?.directAddresses["core.example.net"], "100.64.0.2")

const errors = (input: FleetInput) => build(input).findings.filter((f) => f.check === "dns" && f.severity === "error").map((f) => f.id)
const cases: [string, FleetInput, string[]][] = [
  ["every name resolves to its host", fleet(services), []],
  ["the ingress's name below another host's domain", fleet({ ...services, stray: { host: "edge", routes: { x: { port: 9001, visibility: "tailnet", fqdn: "x.core.example.net" } } } }), ["dns:stray@edge:x.core.example.net:dns"]],
  ["the ingress's name below another host's wildcard", fleet({ ...services, stray: { host: "edge", routes: { x: { port: 9001, visibility: "tailnet", fqdn: "x.lab.example.net" } } } }), ["dns:stray@edge:x.lab.example.net:dns"]],
  ["a public name off the ingress", fleet({ ...services, shop: { host: "core", routes: { shop: { port: 9002, visibility: "public", fqdn: "shop2.example.net" } } } }), ["dns:shop@core:shop2.example.net:public"]],
  ["the zone's apex", fleet({ ...services, apex: { host: "edge", routes: { apex: { visibility: "public", fqdn: "example.net", redirect: "https://www.example.net" } } } }), []],
  ["a nested public name", fleet({ ...services, shop: { host: "edge", routes: { shop: { visibility: "public", fqdn: "shop.eu.example.net", static: true } } } }), []],
  ["a nested name below a runtime wildcard", fleet({ ...services, previews: { host: "edge", routes: { all: { visibility: "tailnet", fqdn: "*.preview.example.net" }, team: { visibility: "tailnet", fqdn: "*.team.example.net", runtime: true } } } }), ["dns:site@edge:ops.team.example.net:parent"]],
  ["a nested name without its parent's wildcard", fleet({ ...services, previews: { host: "edge", routes: { all: { visibility: "tailnet", fqdn: "*.preview.example.net" } } } }), ["dns:site@edge:ops.team.example.net:parent"]],
  ["two hosts with the zone as their domain", fleet(services, { core: { domain: "example.net" } }), ["dns:host:edge:ingress"]],
  ["a wildcard that is another host's domain", fleet({ ...services, dev: { host: "lab", routes: { instances: { visibility: "tailnet", fqdn: "*.core.example.net", custom: "x" } } } }), ["dns:host:lab:core.example.net:duplicate"]],
  ["a host without a tailnet address", fleet(services, { lab: { networks: {} } }), []],
  ["another host's wildcard for the zone", fleet({ ...services, dev: { host: "lab", routes: { instances: { visibility: "tailnet", fqdn: "*.example.net", custom: "x" } } } }), ["dns:host:lab:example.net:duplicate"]],
  ["a public wildcard on the ingress", fleet({ ...services, previews: { host: "edge", routes: { all: { visibility: "public", fqdn: "*.preview.example.net", custom: "x" }, team: { visibility: "tailnet", fqdn: "*.team.example.net" } } } }), ["dns:previews@edge:*.preview.example.net:public"]],
]
for (const [name, input, expected] of cases) check(name, errors(input), expected)

if (failed) process.exit(1)
console.log(`${cases.length + 6} DNS cases pass`)
