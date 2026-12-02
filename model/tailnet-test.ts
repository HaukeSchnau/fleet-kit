// node model/tailnet-test.ts: the build's tailnet findings, how hosts join, the policy's tests derived from
// the fleet's connections and monitors, and the policy file's rendering. Exits 1 on a failure.
import { build } from "./build.ts"
import { hujson, tailnetPolicy } from "./tailnet.ts"
import type { FleetInput, Host, HostTailscale, Service } from "./types.ts"

const key = (n: number) => `ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI${String(n).repeat(43)}`
const linux: Host = { platform: "nixos", system: "x86_64-linux", power: "always-on", resources: {}, networks: {} }
const server: HostTailscale = { tags: ["tag:server"] }
// Two servers on a tailnet, b also on a LAN; a person's laptop; a's key logs in on b, the person's on both.
const fleet = (
  change: { a?: Partial<Host>; b?: Partial<Host>; laptop?: Partial<Host> } = {},
  services: Record<string, Service> = {},
  tailscale: FleetInput["networks"][string]["tailscale"] = { domain: "t.ts.net", owners: ["ann@example.net"] },
): FleetInput => ({
  zone: "example.net",
  networks: { tailnet: { kind: "overlay", tailscale }, lan: { kind: "lan" } },
  externals: {},
  keys: { ka: { publicKey: key(1), heldOn: ["a"], purpose: "a's" }, ann: { publicKey: key(2), heldOn: ["laptop"], purpose: "Ann's" } },
  hosts: {
    a: { ...linux, domain: "a.example.net", networks: { tailnet: { address: "100.64.0.1" } }, tailscale: server, ssh: { hostKey: key(3) }, ...change.a },
    b: {
      ...linux, domain: "b.example.net", networks: { tailnet: { address: "100.64.0.2" }, lan: { address: "10.0.0.2" } }, tailscale: server,
      ssh: { hostKey: key(4), port: 2222 }, logins: { ops: { purpose: "x", keys: ["ka", "ann"] } }, ...change.b,
    },
    laptop: { platform: "darwin", system: "aarch64-darwin", power: "roaming", resources: {}, networks: { tailnet: { address: "100.64.0.3" } }, tailscale: { owner: "ann@example.net" }, ...change.laptop },
  },
  services,
})

let failed = 0
const fail = (message: string) => {
  console.error(message)
  failed++
}
const errors = (input: FleetInput) => build(input).findings.filter((f) => f.severity === "error").map((f) => f.id).sort()
const findingCases: [string, FleetInput, string[]][] = [
  ["servers and a person's laptop", fleet(), []],
  ["a host on the tailnet that doesn't say how it joins", fleet({ a: { tailscale: undefined } }), ["tailscale:host:a:tailscale"]],
  ["a host that joins a tailnet it isn't on", fleet({ a: { networks: {} } }), ["tailscale:host:a:tailscale"]],
  ["a tagged host with an owner", fleet({ a: { tailscale: { ...server, owner: "ann@example.net" } } }), ["tailscale:host:a:owner"]],
  ["a host with neither", fleet({ a: { tailscale: {} } }), ["tailscale:host:a:owner"]],
  ["an owner who doesn't own the tailnet", fleet({ laptop: { tailscale: { owner: "bob@example.net" } } }), ["tailscale:host:laptop:owner"]],
  ["a device ID without tags", fleet({ laptop: { tailscale: { owner: "ann@example.net", deviceId: "123" } } }), ["tailscale:host:laptop:deviceId"]],
  ["a device ID that isn't one", fleet({ a: { tailscale: { ...server, deviceId: "nA1" } } }), ["tailscale:host:a:deviceId"]],
  ["a tag that isn't one", fleet({ a: { tailscale: { tags: ["server"] } } }), ["tailscale:host:a:tag:server"]],
  ["a tag that starts with a digit", fleet({ a: { tailscale: { tags: ["tag:1"] } } }), ["tailscale:host:a:tag:tag:1"]],
  ["Tailscale's app on Linux", fleet({ a: { tailscale: { ...server, app: true } } }), ["tailscale:host:a:app"]],
  ["a MagicDNS name that isn't one", fleet({ a: { tailscale: { ...server, name: "A.b" } } }), ["tailscale:host:a:name"]],
  ["two hosts with one name", fleet({ b: { tailscale: { ...server, name: "a" } } }), ["tailscale:host:b:name:a"]],
  ["a host without an address", fleet({ a: { networks: { tailnet: {} } } }), ["tailscale:host:a:address"]],
  [
    "a route on another host's MagicDNS name",
    fleet({}, { web: { host: "a", routes: { ui: { visibility: "tailnet", fqdn: "b.t.ts.net", port: 80 } } } }),
    ["tailscale:web@a:b.t.ts.net"],
  ],
  ["a tailnet no one owns", fleet({}, {}, { domain: "t.ts.net", owners: [] }), ["tailscale:host:laptop:owner", "tailscale:net:tailnet:owners"]],
  ["a coordination server", fleet({}, {}, { domain: "t.ts.net", owners: ["ann@example.net"], controlUrl: "https://control.example.net:8443" }), []],
  ["a coordination server's URL that isn't one", fleet({}, {}, { domain: "t.ts.net", owners: ["ann@example.net"], controlUrl: "control.example.net" }), ["tailscale:net:tailnet:controlUrl"]],
  ["a fleet without a tailnet", { ...fleet(), networks: { tailnet: { kind: "overlay" }, lan: { kind: "lan" } } }, ["tailscale:host:a:tailscale", "tailscale:host:b:tailscale", "tailscale:host:laptop:tailscale"]],
  ["another network that says it is one", { ...fleet(), networks: { ...fleet().networks, lan: { kind: "lan", tailscale: { domain: "x", owners: [] } } } }, ["tailscale:net:lan:tailscale"]],
]
for (const [name, input, expected] of findingCases) {
  const got = errors(input).filter((id) => id.startsWith("tailscale:"))
  if (JSON.stringify(got) !== JSON.stringify(expected)) fail(`${name}: found ${JSON.stringify(got)}, expected ${JSON.stringify(expected)}`)
}

const expect = (name: string, got: unknown, want: unknown) => {
  if (JSON.stringify(got) !== JSON.stringify(want)) fail(`${name} is ${JSON.stringify(got)}, expected ${JSON.stringify(want)}`)
}
const services: Record<string, Service> = {
  web: {
    host: "b",
    routes: { ui: { port: 8000, visibility: "tailnet" }, open: { port: 8001, visibility: "public" }, magic: { port: 8002, visibility: "tailnet", fqdn: "b.t.ts.net" } },
    endpoints: { api: { protocol: "tcp", port: 9000, visibility: "tailnet" }, dns: { protocol: "udp", port: 53, visibility: "tailnet" }, admin: { protocol: "tcp", port: 9001, visibility: "local" } },
  },
  client: { host: "a", uses: ["web"] },
}
const resolved = build(
  fleet(
    {
      a: { nix: { substituters: [], trustedUsers: [], builders: [{ host: "b", address: "10.0.0.2", systems: ["x86_64-linux"], maxJobs: 1, user: "ops", key: "ka" }] } },
      b: { networks: { tailnet: { address: "100.64.0.2" }, lan: { address: "10.0.0.2" }, internet: { publicIngress: true } }, nix: { substituters: [], trustedUsers: ["ops"], features: [] } },
    },
    services,
  ),
)
expect("a's tailscale", resolved.hosts.a.tailscale, {
  name: "a", fqdn: "a.t.ts.net", tags: ["tag:server"], acceptDns: true, acceptRoutes: false, app: false, joins: "key", certificate: false,
})
expect("b's certificate", resolved.hosts.b.tailscale?.certificate, true)
expect("the laptop's tailscale", resolved.hosts.laptop.tailscale, {
  name: "laptop", fqdn: "laptop.t.ts.net", tags: [], owner: "ann@example.net", acceptDns: true, acceptRoutes: false, app: false, joins: "hand", certificate: false,
})
expect("tagOwners", resolved.tailnet?.tagOwners, { "tag:server": ["ann@example.net"] })
expect("Tailscale's coordination server", resolved.tailnet?.controlUrl, undefined)
expect(
  "another coordination server",
  build(fleet({}, {}, { domain: "t.ts.net", owners: ["ann@example.net"], controlUrl: "https://control.example.net" })).tailnet?.controlUrl,
  "https://control.example.net",
)
// a uses web over its tailnet routes, HTTPS and HTTP/3, and endpoints, not the public route or the local
// endpoint; its builds go to b's LAN address, off the tailnet. The laptop's key logs in on b; Ann reaches
// b's routes.
const brief = resolved.tailnet?.tests.map((t) => ({ src: t.src, proto: t.proto, accept: t.accept.map((a) => `${a.host}:${a.port} ${a.why.join("; ")}`) }))
expect("the tests", brief, [
  { src: "100.64.0.1", proto: "tcp", accept: ["b:443 client uses b.t.ts.net; client uses ui.b.example.net", "b:2222 SSH as ops", "b:9000 client uses web@b's api"] },
  { src: "100.64.0.1", proto: "udp", accept: ["b:53 client uses web@b's dns", "b:443 client uses b.t.ts.net; client uses ui.b.example.net"] },
  { src: "100.64.0.3", proto: "tcp", accept: ["b:2222 SSH as ops"] },
  { src: "ann@example.net", proto: "tcp", accept: ["b:443 b.t.ts.net; ui.b.example.net"] },
  { src: "ann@example.net", proto: "udp", accept: ["b:443 b.t.ts.net; ui.b.example.net"] },
])
// A client that dials b's IPv6 address is tested there; one that dials its name, at its IPv4 one.
const v6 = build(fleet({ b: { networks: { tailnet: { address: "100.64.0.2", address6: "fd7a::2" } }, ssh: { hostKey: key(4), port: 2222, address: "fd7a::2" } } }))
expect("a dial of b's IPv6 address", v6.tailnet?.tests.map((t) => t.accept.map((a) => `${a.address}:${a.port}`)), [["fd7a::2:2222"], ["fd7a::2:2222"]])
// A monitor connects to a port on another host over the tailnet, or pings it; one of a host off the
// tailnet, or of no host, is refused.
const watching = build(fleet({}, { web: services.web, mon: { host: "a", monitors: { b: [9000, 2222, "icmp"] } } }))
expect("a monitor's tests", watching.tailnet?.tests.filter((t) => t.host === "a").map((t) => [t.proto, t.accept.map((a) => `${a.host}:${a.port} ${a.why.join("; ")}`)]), [
  ["icmp", ["b:0 mon monitors it"]],
  ["tcp", ["b:2222 SSH as ops; mon monitors it", "b:9000 mon monitors it"]],
])
expect("a monitor of a host that isn't one", errors(fleet({}, { mon: { host: "a", monitors: { c: [22] } as Service["monitors"] } })), ["references:mon@a:monitors:c"])
const offTailnet = fleet({}, { mon: { host: "a", monitors: { c: ["icmp"] } as Service["monitors"] } })
offTailnet.hosts.c = { ...linux, networks: { lan: { address: "10.0.0.3" } } }
expect("a monitor of a host off the tailnet", errors(offTailnet), ["tailscale:mon@a:monitors:c"])

// `<service>@*` uses every instance, the one on its own host too, but never itself; a plain name only
// the one on its own host.
const everywhere = build(fleet({}, {
  web: { host: ["a", "b"], routes: { ui: { port: 8000, visibility: "tailnet" } }, uses: ["web@*"] },
  ctl: { host: "a", uses: ["web@*"] },
  near: { host: "a", uses: ["web"] },
}))
expect("uses of every instance", ["ctl@a", "near@a", "web@a", "web@b"].map((id) => everywhere.instances[id].uses), [["web@a", "web@b"], ["web@a"], ["web@b"], ["web@a"]])
expect("a use of every instance of nothing", errors(fleet({}, { ctl: { host: "a", uses: ["nothing@*"] } })), ["references:ctl@a:uses:nothing"])

const handJoined = build(fleet({ a: { tailscale: { ...server, deviceId: "42" } } }))
expect("a hand-joined server", [handJoined.hosts.a.tailscale?.joins, handJoined.tailnet?.devices], ["hand", [{ host: "a", id: "42", tags: ["tag:server"] }]])

// The policy file: everything but the markers stays as written.
const template = '// top\n{\n\t"grants": [{"src": ["*"], "dst": ["*"], "ip": ["*"]}], // "tests": []\n\n\t// fleet: tagOwners\n\n\t// fleet: tests\n}\n'
const policy = tailnetPolicy(resolved.tailnet!, template)
expect("the policy's head", policy.split("\n").slice(0, 5), ["// top", "{", '\t"grants": [{"src": ["*"], "dst": ["*"], "ip": ["*"]}], // "tests": []', "", '\t"tagOwners": {"tag:server": ["ann@example.net"]},'])
const parsed = hujson(policy) as { tests: { src: string; proto?: string; accept: string[] }[] }
// Each test names its protocol: without one, Tailscale checks TCP and UDP both.
expect("the policy's tests", parsed.tests, [
  { src: "100.64.0.1", proto: "tcp", accept: ["100.64.0.2:443", "100.64.0.2:2222", "100.64.0.2:9000"] },
  { src: "100.64.0.1", proto: "udp", accept: ["100.64.0.2:53", "100.64.0.2:443"] },
  { src: "100.64.0.3", proto: "tcp", accept: ["100.64.0.2:2222"] },
  { src: "ann@example.net", proto: "tcp", accept: ["100.64.0.2:443"] },
  { src: "ann@example.net", proto: "udp", accept: ["100.64.0.2:443"] },
])
expect("an IPv6 destination", tailnetPolicy(v6.tailnet!, "{\n\t// fleet: tagOwners\n\t// fleet: tests\n}").includes('"[fd7a::2]:2222", // b: SSH as ops'), true)
expect("HuJSON", hujson('{"a": "x // y", /* c */ "b": [1, 2,],} // z'), { a: "x // y", b: [1, 2] })
const refuses = (name: string, t: string, message: string) => {
  try {
    tailnetPolicy(resolved.tailnet!, t)
    fail(`${name} rendered`)
  } catch (e) {
    if (!String(e).includes(message)) fail(`${name} failed with ${String(e)}`)
  }
}
refuses("a template that writes tagOwners itself", '{\n\t"tagOwners": {},\n\t// fleet: tests\n}', "writes tagOwners itself")
refuses("a marker twice", "{\n\t// fleet: tagOwners\n\t// fleet: tagOwners\n\t// fleet: tests\n}", "stands in the policy's template twice")
refuses("no marker for the tests", "{\n\t// fleet: tagOwners\n}", 'has no "// fleet: tests" line')
refuses("a marker in a comment", "{\n/*\n\t// fleet: tagOwners\n*/\n\t// fleet: tests\n}", "ends up commented out")
refuses("a marker for nothing", "{\n\t// fleet: tagOwners\n\t// fleet: tests\n\t// fleet: hosts\n}", "names no part")

if (failed) process.exit(1)
console.log(`${findingCases.length} tailnet findings, joins, tests and the policy file pass`)
