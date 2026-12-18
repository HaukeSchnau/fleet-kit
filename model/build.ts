// Resolves a FleetInput into fleet.json. Pure: the same input gives the same bytes.

import type { Budget, ClassBudget, FleetInput, Grant, HostClass, Login, Realizer, Service, ServiceHealth, Size, State } from "./types.ts"
import type {
  ClassSlice, Edge, Finding, HostBackup, Instance, ResolvedBuilder, ResolvedCache, ResolvedDns, ResolvedFleet, ResolvedGrant, ResolvedHost,
  ResolvedNix, ResolvedRoute, ResolvedSecrets, ResolvedState, ResolvedTailnet, Slice, SshPeer, SshServer, TailnetTest,
} from "./resolved.ts"

const UNIT: Record<string, number> = { K: 2 ** 10, M: 2 ** 20, G: 2 ** 30, T: 2 ** 40 }
export const bytes = (s: Size): number => Math.round(parseFloat(s) * UNIT[s.slice(-1)])
export const gib = (n: number): string => `${Math.round((n / 2 ** 30) * 10) / 10} GiB`

/** Accepts one error, by the id fleet.json gives the finding. */
export interface Acceptance {
  id: string
  reason: string
}

export interface BuildOptions {
  /** Findings the fleet knows about and accepts for now. */
  accepted?: Acceptance[]
  /** Whether a repository path exists, for runbook links. */
  exists?: (path: string) => boolean
}

const hostsOf = (s: Service): string[] => (Array.isArray(s.host) ? s.host : [s.host])
const resolveState = ([name, st]: [string, State]): ResolvedState => {
  const kind = st.kind ?? "files"
  const backup = !("backup" in st) || typeof st.backup !== "string" ? "none" : st.backup
  return { name, kind, ...("path" in st && { path: st.path }), ...("database" in st && { database: st.database }), backup }
}
/** SQLite writes these beside a database; a copy of the database alone, or of them alone, is torn. */
const sqliteFiles = (path: string) => [path, `${path}-wal`, `${path}-shm`, `${path}-journal`]
/** Adds a piece of state to what its host's backup takes. */
function backUp(b: HostBackup, st: ResolvedState) {
  const add = (list: string[], ...items: string[]) => items.forEach((i) => list.includes(i) || list.push(i))
  if (st.kind === "postgres") {
    if (st.backup !== "none") add(b.postgres, st.database!)
    return
  }
  const path = st.path!
  if (st.kind === "sqlite") {
    add(b.exclude, ...sqliteFiles(path))
    if (st.backup !== "none") add(b.sqlite, path)
  } else if (st.backup === "none") add(b.exclude, path)
  else add(b.paths, path)
}
const budgetOn = (s: Service, host: string): Budget | undefined =>
  !s.budget ? undefined : "memory" in s.budget ? (s.budget as Budget) : (s.budget as Record<string, Budget | undefined>)[host]
/** A service's health is one for every instance unless its keys are hosts. */
const healthPerHost = (s: Service): Record<string, ServiceHealth | undefined> | undefined =>
  s.health && !Object.keys(s.health).every((k) => k === "units" || k === "http" || k === "route")
    ? (s.health as Record<string, ServiceHealth | undefined>)
    : undefined
const secretsOn = (s: Service, host: string): string[] =>
  (s.secrets ?? []).flatMap((e) => (typeof e === "string" ? [e] : e.hosts.includes(host) ? [e.name] : [])).map((n) => n.replaceAll("{host}", host))
/** A secret reference's file, by name (undefined for the default one), and its key or prefix. */
export const secretRef = (ref: string): { file?: string; key: string } => {
  const m = /^([^:/]+):(.*)$/.exec(ref)
  return m ? { file: m[1], key: m[2] } : { key: ref }
}
/** A sops key: segments of letters, digits and `._-` between slashes; a prefix ends in one. */
const secretKey = /^[A-Za-z0-9._-]+(\/[A-Za-z0-9._-]+)*\/?$/
/** What a host's Nix builds without emulation: its system, and on x86_64-linux also i686-linux. */
const nixSystems = (system: string): string[] => (system === "x86_64-linux" ? [system, "i686-linux"] : [system])
/** A Nix signing key as trusted-public-keys has it. */
const signingKey = /^[^\s:]+:[A-Za-z0-9+/]+={0,2}$/
const byId = (a: [string, unknown], b: [string, unknown]) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0)

function closest(word: string, options: string[]): string | undefined {
  let best: [string, number] | undefined
  for (const o of options) {
    const d: number[][] = Array.from({ length: word.length + 1 }, (_, i) => [i, ...Array<number>(o.length).fill(0)])
    for (let j = 1; j <= o.length; j++) d[0][j] = j
    for (let i = 1; i <= word.length; i++)
      for (let j = 1; j <= o.length; j++)
        d[i][j] = Math.min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (word[i - 1] === o[j - 1] ? 0 : 1))
    const dist = d[word.length][o.length]
    if (!best || dist < best[1]) best = [o, dist]
  }
  return best && best[1] <= Math.max(2, Math.floor(word.length / 3)) ? best[0] : undefined
}

function slice(b: Budget): Slice {
  const memory = bytes(b.memory)
  return {
    memory,
    ...(b.high !== "none" && { high: b.high ? bytes(b.high) : Math.floor(memory * 0.9) }),
    ...(b.cpuWeight !== undefined && { cpuWeight: b.cpuWeight }),
    ...(b.ioWeight !== undefined && { ioWeight: b.ioWeight }),
    ...(b.swap && { swap: bytes(b.swap) }),
  }
}

/** A class's slice; its `reach` comes once the services' budgets are known (`checkCapacity`). */
const classSlice = (b: ClassBudget): ClassSlice => ({
  floor: bytes(b.floor),
  ...(b.ceiling && { ceiling: bytes(b.ceiling) }),
  ...(b.swap && { swap: bytes(b.swap) }),
  ...(b.each && { each: bytes(b.each) }),
  ...(b.slots !== undefined && { slots: b.slots }),
  ...(b.cpuWeight !== undefined && { cpuWeight: b.cpuWeight }),
  ...(b.ioWeight !== undefined && { ioWeight: b.ioWeight }),
})

/** Networks a connection from `consumer` to an address with this visibility can take: every network of
 *  kind internet for a public one, the network called tailnet for a tailnet one. */
function via(visibility: string, consumer: ResolvedHost, provider: ResolvedHost, internet: string[]): string[] {
  if (visibility === "public") return internet
  if (visibility === "tailnet" && "tailnet" in consumer.networks && "tailnet" in provider.networks) return ["tailnet"]
  return []
}

export function build(input: FleetInput, options: BuildOptions = {}): ResolvedFleet {
  const findings: Finding[] = []
  const find = (check: string, severity: Finding["severity"], subject: string, message: string, key = "") =>
    findings.push({ id: `${check}:${subject}${key ? `:${key}` : ""}`, check, severity, subject, message })
  const edges = new Map<string, Edge>()
  const edge = (kind: Edge["kind"], from: string, to: string, derived: boolean, through?: string[]) =>
    edges.set(`${kind} ${from} ${to}`, { kind, from, to, derived, ...(through && { via: through }) })
  const ref = (check: string, subject: string, what: string, name: string, pool: string[]) => {
    if (pool.includes(name)) return true
    const near = closest(name, pool)
    find(check, "error", subject, `${what} "${name}" names nothing${near ? `; did you mean "${near}"?` : ""}`, `${what}:${name}`)
    return false
  }
  const hostNames = Object.keys(input.hosts).sort()
  const extNames = Object.keys(input.externals).sort()
  const netNames = Object.keys(input.networks).sort()
  const serviceNames = Object.keys(input.services).sort()
  const internet = netNames.filter((n) => input.networks[n].kind === "internet")
  const entries = (visibility: string) => (visibility === "public" ? internet : visibility === "tailnet" && netNames.includes("tailnet") ? ["tailnet"] : [])
  const realizers: Record<string, Realizer> = {}

  // Networks, externals, hosts
  for (const [name, n] of Object.entries(input.networks)) {
    realizers[`net:${name}`] = n.kind === "internet" ? "manual" : n.provisionedBy ? "stack" : "manual"
    if (n.provisionedBy && ref("references", `net:${name}`, "provisionedBy", n.provisionedBy, extNames))
      edge("provides", `ext:${n.provisionedBy}`, `net:${name}`, true)
  }
  for (const [name, e] of Object.entries(input.externals)) {
    realizers[`ext:${name}`] = e.realizer
    if (e.network && ref("references", `ext:${name}`, "network", e.network, netNames)) edge("memberOf", `ext:${name}`, `net:${e.network}`, false)
  }

  const hosts: Record<string, ResolvedHost> = {}
  for (const [name, h] of Object.entries(input.hosts).sort(byId)) {
    realizers[`host:${name}`] = "nix"
    const networks: ResolvedHost["networks"] = {}
    for (const [net, hn] of Object.entries(h.networks)) {
      if (!ref("references", `host:${name}`, "network", net, netNames)) continue
      networks[net] = { ...(hn?.address && { address: hn.address }), ...(hn?.address6 && { address6: hn.address6 }), publicIngress: !!hn?.publicIngress }
      edge("memberOf", `host:${name}`, `net:${net}`, false)
    }
    if (h.provider && ref("references", `host:${name}`, "provider", h.provider, extNames)) edge("hostedBy", `host:${name}`, `ext:${h.provider}`, false)
    const slices: ResolvedHost["slices"] = {}
    for (const [cls, b] of Object.entries(h.budgets ?? {}) as [HostClass, ClassBudget][]) slices[cls] = classSlice(b)
    const state = Object.entries(h.state ?? {}).sort(byId).map(resolveState)
    for (const st of state) {
      const sid = `state:${name}:${st.name}`
      realizers[sid] = "nix"
      edge("storesIn", `host:${name}`, sid, false)
      if (input.backup && st.backup !== "none") edge("backedUpTo", sid, `ext:${input.backup.target}`, true)
    }
    hosts[name] = {
      platform: h.platform, system: h.system, power: h.power, deployedBy: h.deployedBy ?? "infra",
      ...(h.domain && { domain: h.domain }), networks,
      ssh: {
        port: h.ssh?.port ?? 22, ...(h.ssh?.hostKey && { hostKey: h.ssh.hostKey }),
        passwords: !!h.ssh?.passwords, homeKeys: !!h.ssh?.homeKeys, lan: !!h.ssh?.lan, logins: [], hosts: [], servers: [],
      },
      ...(h.resources.cpu && { cpu: h.resources.cpu }),
      ...(h.resources.memory && { memory: bytes(h.resources.memory) }),
      reserve: h.resources.reserve ? bytes(h.resources.reserve) : 0,
      floors: 0,
      instances: [], slices, routes: [], state,
      ...(h.batch && { batch: { floor: 0, classes: [...new Set(h.batch.classes)].sort() } }),
      backup: { ...(input.backup && { target: input.backup.target }), paths: [], exclude: [], sqlite: [], postgres: [] },
      secrets: [], health: { units: (h.health?.units ?? []).map((unit) => ({ unit })), http: [] },
    }
    for (const st of state) backUp(hosts[name].backup, st)
    for (const sec of new Set((h.secrets ?? []).map((n) => n.replaceAll("{host}", name)))) {
      realizers[`secret:${sec}`] = "nix"
      edge("reads", `host:${name}`, `secret:${sec}`, false)
      hosts[name].secrets.push(sec)
    }
  }

  // Instances
  const instances: Record<string, Instance> = {}
  const instancesOf: Record<string, string[]> = {}
  for (const [name, s] of Object.entries(input.services).sort(byId)) {
    instancesOf[name] = []
    const perHost = healthPerHost(s)
    for (const host of Object.keys(perHost ?? {}))
      if (!hostsOf(s).includes(host)) find("health", "error", `service:${name}`, `health names ${host}, where ${name} doesn't run`, host)
    for (const [key, r] of Object.entries(s.routes ?? {}).sort(byId)) {
      if (r.hosts && !r.hosts.length) find("routes", "error", `service:${name}`, `route ${key} names no hosts; leave hosts out to serve it on all of ${name}'s`, `${key}:hosts`)
      for (const host of r.hosts ?? [])
        if (!hostsOf(s).includes(host)) find("routes", "error", `service:${name}`, `route ${key} names ${host}, where ${name} doesn't run`, `${key}:${host}`)
    }
    for (const host of hostsOf(s)) {
      if (!ref("references", `service:${name}`, "host", host, hostNames)) continue
      const id = `${name}@${host}`
      const h = input.hosts[host]
      instancesOf[name].push(id)
      realizers[id] = s.realizer ?? "nix"
      const routeEntries = Object.entries(s.routes ?? {}).sort(byId).filter(([, r]) => !r.hosts || r.hosts.includes(host))
      const routes: ResolvedRoute[] = routeEntries.map(([key, r]) => ({
        fqdn: r.fqdn ?? `${key}.${h.domain ?? input.zone}`, ...(r.port !== undefined && { port: r.port }), static: !!r.static,
        ...(r.root !== undefined && { root: r.root }), ...(r.browse && { browse: true as const }),
        ...(r.signIn !== undefined && { signIn: r.signIn }), ...(r.redirect !== undefined && { redirect: r.redirect }),
        visibility: r.visibility, runtime: !!r.runtime, ...(r.custom !== undefined && { custom: r.custom }), instance: id,
      }))
      routes.forEach((r, i) => {
        const key = routeEntries[i][0]
        const wildcard = r.fqdn.startsWith("*.")
        if (r.static && r.port !== undefined) find("routes", "error", id, `${r.fqdn} is static and has a port; pick one`, `${key}:static`)
        if (!r.static && !r.runtime && !wildcard && r.custom === undefined && r.port === undefined && r.redirect === undefined)
          find("routes", "error", id, `${r.fqdn} needs a port, static: true, a redirect, runtime: true or the reason for a custom site`, `${key}:port`)
        if (r.root !== undefined && (!r.static || !/^\/[A-Za-z0-9._\/-]*$/.test(r.root)))
          find("routes", "error", id, `${r.fqdn}'s root ${r.root} needs static: true and an absolute path of letters, digits, ".", "_", "-" and "/"`, `${key}:root`)
        if (r.browse && r.root === undefined) find("routes", "error", id, `${r.fqdn} lists directories, but the realizer serves none without a root`, `${key}:browse`)
        if (r.signIn !== undefined && (r.port === undefined || r.custom !== undefined || r.runtime || r.visibility !== "tailnet"))
          find("routes", "error", id, `${r.fqdn} signs in first, which the sign-in proxy does for a port on the tailnet; it has no port, is custom, made at runtime or not on the tailnet`, `${key}:signIn`)
        if (r.redirect !== undefined && (!/^https:\/\/[a-z0-9.-]+$/.test(r.redirect) || r.port !== undefined || r.static || r.custom !== undefined || r.runtime || r.signIn !== undefined))
          find("routes", "error", id, `${r.fqdn} redirects to ${r.redirect}, which must be https://<name>, on a route with nothing else behind it`, `${key}:redirect`)
        if (wildcard && !r.runtime && r.custom === undefined && (r.port !== undefined || r.static || r.redirect !== undefined || r.signIn !== undefined))
          find("routes", "error", id, `${r.fqdn} answers 404 for the names nothing serves below it; a port, files or a redirect make it custom`, `${key}:wildcard`)
        if (r.runtime && r.custom !== undefined) find("routes", "error", id, `${r.fqdn} is made at runtime, so no switch writes a site for custom to describe`, `${key}:custom`)
        else if (r.custom !== undefined && !r.custom.trim()) find("routes", "error", id, `${r.fqdn}'s custom names no reason for its site`, `${key}:custom`)
      })
      const budget = budgetOn(s, host)
      instances[id] = {
        service: name, host, realizer: s.realizer ?? "nix", routes,
        endpoints: Object.entries(s.endpoints ?? {}).sort(byId).map(([n, e]) => ({
          name: n, port: e.protocol === "ssh" ? hosts[host].ssh.port : e.port, protocol: e.protocol, visibility: e.visibility,
          ...(e.protocol !== "ssh" && e.caddy !== undefined && { caddy: e.caddy }),
        })),
        state: Object.entries(s.state ?? {}).sort(byId).map(resolveState),
        secrets: secretsOn(s, host).sort(), uses: [],
        ...(s.monitors && {
          monitors: Object.entries(s.monitors).sort(byId).flatMap(([to, ports]) =>
            (ports ?? []).map((p) => (p === "icmp" ? { host: to, protocol: "icmp" as const, port: 0 } : { host: to, protocol: "tcp" as const, port: p }))),
        }),
        ...(budget && { slice: slice(budget) }),
      }
      for (const m of instances[id].monitors ?? []) ref("references", id, "monitors", m.host, hostNames)
      for (const e of instances[id].endpoints)
        if (e.caddy !== undefined && e.protocol !== "tcp") find("routes", "error", id, `endpoint ${e.name} is ${e.protocol}, which Caddy can't hold for it`, `${e.name}:caddy`)
        else if (e.caddy !== undefined && !e.caddy.trim()) find("routes", "error", id, `endpoint ${e.name}'s caddy names nothing Caddy passes on`, `${e.name}:caddy`)
      edge("runsOn", id, `host:${host}`, false)
      hosts[host].instances.push(id)
      hosts[host].routes.push(...routes)
      for (const r of routes) {
        realizers[`route:${r.fqdn}`] = r.runtime ? "runtime" : "nix"
        edge("serves", id, `route:${r.fqdn}`, false)
        for (const n of entries(r.visibility)) edge("enters", `net:${n}`, `route:${r.fqdn}`, true)
      }
      for (const st of instances[id].state) {
        const sid = `state:${id}:${st.name}`
        realizers[sid] = "nix"
        edge("storesIn", id, sid, false)
        backUp(hosts[host].backup, st)
        if (input.backup && st.backup !== "none") edge("backedUpTo", sid, `ext:${input.backup.target}`, true)
      }
      for (const sec of instances[id].secrets) {
        realizers[`secret:${sec}`] = "nix"
        edge("reads", id, `secret:${sec}`, false)
        if (!hosts[host].secrets.includes(sec)) hosts[host].secrets.push(sec)
      }
      const health = perHost ? perHost[host] : (s.health as ServiceHealth | undefined)
      for (const unit of health?.units ?? []) hosts[host].health.units.push({ unit, instance: id })
      if (health?.http === undefined) {
        if (health?.route !== undefined) find("health", "error", id, "health.route is set, but health.http isn't", "route")
      } else {
        const keys = routeEntries.map(([key]) => key)
        const probe = (r: ResolvedRoute) => hosts[host].health.http.push({ instance: id, url: `https://${r.fqdn}${health.http}` })
        if (!health.http.startsWith("/")) find("health", "error", id, `health.http "${health.http}" is a path and starts with /`, "http")
        else if (health.route !== undefined) {
          if (ref("health", id, "route", health.route, keys)) {
            const r = routes[keys.indexOf(health.route)]
            if (r.runtime) find("health", "error", id, `${r.fqdn} is made at runtime, not by the switch, so a deploy can't wait for it`, `route:${health.route}`)
            else probe(r)
          }
        } else {
          const made = routeEntries.filter(([, r]) => !r.runtime).map(([key]) => key)
          if (made.length === 1) probe(routes[keys.indexOf(made[0])])
          else if (!made.length) find("health", "error", id, `health.http is set, but ${name} has no route on ${host} to probe`)
          else find("health", "error", id, `health.http needs health.route to pick one of ${made.join(", ")}`, "route")
        }
      }
      // Unthrottled: a MemoryHigh stalls everything below it once the slice goes over, so one
      // service's growth would stall the others. Each service keeps its unit's own limits.
      if (budget) (hosts[host].slices.services ??= { memory: 0 }).memory += bytes(budget.memory)
    }
  }

  // Uses, resolved to instances: the one on the same host if there is one, else all of them; with @*, all
  // of them but itself.
  // A use across hosts records the networks it can travel over; with none, it can't connect.
  for (const [id, inst] of Object.entries(instances)) {
    for (const u of input.services[inst.service].uses ?? []) {
      if (u.startsWith("ext:")) {
        if (ref("references", id, "uses", u.slice(4), extNames)) { inst.uses.push(u); edge("uses", id, u, false) }
        continue
      }
      const every = u.endsWith("@*")
      const name = every ? u.slice(0, -"@*".length) : u
      if (!ref("references", id, "uses", name, serviceNames)) continue
      const local = instancesOf[name].filter((t) => instances[t].host === inst.host)
      for (const t of every ? instancesOf[name].filter((t) => t !== id) : local.length ? local : instancesOf[name]) {
        inst.uses.push(t)
        const provider = instances[t]
        if (provider.host === inst.host) {
          edge("uses", id, t, false)
          continue
        }
        const nets = [...new Set([...provider.routes, ...provider.endpoints].flatMap((r) => via(r.visibility, hosts[inst.host], hosts[provider.host], internet)))].sort()
        edge("uses", id, t, false, nets)
        if (!nets.length)
          find("reachability", "error", t, `${id} connects to ${t} on another host, but ${t} declares no route or endpoint ${inst.host} can reach`, id)
      }
    }
    inst.uses.sort()
  }

  // Sources: every host rebuilds from the forge, or from a fallback while the forge is down. Each
  // edge records the networks the host reaches that source over, as uses edges do.
  if (input.sources && ref("references", "sources", "forge", input.sources.forge, serviceNames)) {
    const forge = instancesOf[input.sources.forge]
    const fallbacks = [...new Set((input.sources.fallbacks ?? []).flatMap((f) =>
      f.startsWith("ext:")
        ? ref("references", "sources", "fallback", f.slice(4), extNames) ? [f] : []
        : ref("references", "sources", "fallback", f, serviceNames) ? instancesOf[f] : [],
    ))].filter((f) => !forge.includes(f))
    // The networks a host reaches a source over; empty means it can't reach it.
    const pathTo = (host: string, t: string): string[] | undefined => {
      const provider = instances[t]
      if (!provider) {
        const net = input.externals[t.slice(4)].network
        return net ? (net in hosts[host].networks ? [net] : []) : internet
      }
      if (provider.host === host) return undefined
      return [...new Set([...provider.routes, ...provider.endpoints].flatMap((r) => via(r.visibility, hosts[host], hosts[provider.host], internet)))].sort()
    }
    for (const host of hostNames) for (const t of [...forge, ...fallbacks]) edge("buildsFrom", `host:${host}`, t, true, pathTo(host, t))
    for (const id of forge) {
      const host = instances[id].host
      const reachable = fallbacks.filter((f) => (pathTo(host, f) ?? ["local"]).length)
      if (reachable.length) find("sources", "warn", `host:${host}`, `${host} serves the forge its own rebuild needs; it relies on ${reachable.join(", ")} while ${id} is down`)
      else find("sources", "error", `host:${host}`, `${host} serves the forge its own rebuild needs, and no fallback it can reach stands in for it`)
    }
  }

  // SSH: the accounts that log in on each host and the keys that may, and every host as the others'
  // clients dial and pin it. A key held on one host that logs in on another is an edge between them.
  const keys = input.keys ?? {}
  const keyNames = Object.keys(keys).sort()
  for (const [name, k] of Object.entries(keys).sort(byId)) {
    if (!/^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) [A-Za-z0-9+/]+={0,2}( \S.*)?$/.test(k.publicKey))
      find("ssh", "error", `key:${name}`, "publicKey isn't a key as authorized_keys has it: its type, the key, and a comment if it has one", "publicKey")
    if (!k.heldOn.length) find("ssh", "error", `key:${name}`, "heldOn names no host, so nothing can log in with it", "heldOn")
    for (const h of k.heldOn) ref("references", `key:${name}`, "heldOn", h, hostNames)
  }
  // The addresses `from` has on the networks it shares with `to`, which a login may limit a key to.
  const addressesOn = (from: string, to: string) =>
    Object.keys(hosts[from].networks).filter((n) => n in hosts[to].networks).sort()
      .flatMap((n) => [hosts[from].networks[n].address, hosts[from].networks[n].address6].filter((a): a is string => !!a))
  for (const [name, h] of Object.entries(input.hosts).sort(byId)) {
    const declared: [string, Login, string | undefined][] = Object.entries(h.logins ?? {}).sort(byId).map(([l, x]) => [l, x, undefined])
    for (const id of hosts[name].instances)
      for (const [l, x] of Object.entries(input.services[instances[id].service].logins ?? {}).sort(byId)) declared.push([l, x, id])
    const ssh = hosts[name].ssh
    for (const [login, x, instance] of declared) {
      const subject = instance ?? `host:${name}`
      const other = ssh.logins.find((l) => l.name === login)
      if (other) {
        find("ssh", "error", subject, `${login} logs in on ${name} for ${other.instance ?? name} already`, `${login}:duplicate`)
        continue
      }
      // A cache's publish login takes the key of each host that publishes into the cache, and only those.
      const publishes = instance === undefined ? [] : Object.entries(input.caches ?? {}).sort(byId)
        .filter(([, c]) => c.service === instances[instance].service && c.publish?.login === login)
      const derived: Grant[] = publishes.flatMap(([cache, c]) => Object.entries(input.hosts).sort(byId).flatMap(([p, ph]) =>
        ph.nix?.publishes?.cache === cache && ph.nix.publishes.sshKey
          ? [{ key: ph.nix.publishes.sshKey, command: `${c.publish!.command} ${p}`, ...(c.publish!.fromPublisher && { from: [p] }) }] : []))
      if (publishes.length && x.keys.length)
        find("ssh", "error", subject, `${login}'s keys are those of the hosts that publish into ${publishes.map(([c]) => c).join(" and ")}, so it declares none`, `${login}:keys`)
      else if (!publishes.length && !x.keys.length) find("ssh", "error", subject, `no key may log in as ${login} on ${name}`, `${login}:keys`)
      if (x.command !== undefined && !x.command.trim()) find("ssh", "error", subject, `${login}'s command names nothing`, `${login}:command`)
      const grants: ResolvedGrant[] = []
      for (const g of publishes.length ? derived : x.keys) {
        const { key, from, command } = typeof g === "string" ? { key: g, from: undefined, command: undefined } : g
        if (!ref("references", subject, "key", key, keyNames)) continue
        if (command !== undefined && !command.trim()) find("ssh", "error", subject, `${key}'s command for ${login} names nothing`, `${login}:${key}:command`)
        let addresses: string[] | undefined
        if (from) {
          addresses = []
          for (const f of from) {
            if (!ref("references", subject, "from", f, hostNames)) continue
            const at = addressesOn(f, name)
            if (!keys[key].heldOn.includes(f)) find("ssh", "error", subject, `${login} lets ${key} in from ${f}, which doesn't hold it`, `${login}:${key}:from:${f}`)
            else if (!at.length) find("ssh", "error", subject, `${login} lets ${key} in from ${f}, which has no address on a network it shares with ${name}`, `${login}:${key}:from:${f}`)
            addresses.push(...at)
          }
        }
        grants.push({
          key, line: `${addresses ? `from="${addresses.join(",")}" ` : ""}${keys[key].publicKey}`,
          ...(addresses && { from: addresses }), ...(command !== undefined && { command }),
        })
        for (const holder of keys[key].heldOn)
          if (holder !== name && hosts[holder] && (!from || from.includes(holder))) edge("logsIn", `host:${holder}`, `login:${login}@${name}`, true)
      }
      realizers[`login:${login}@${name}`] = "nix"
      ssh.logins.push({ name: login, purpose: x.purpose, ...(instance && { instance }), ...(x.command !== undefined && { command: x.command }), dials: !!x.dials, keys: grants })
    }
    ssh.logins.sort((a, b) => (a.name < b.name ? -1 : 1))
    if (h.ssh?.passwords)
      find("ssh", "error", `host:${name}`, `${name}'s sshd lets passwords in, so a guessed or leaked one logs in where only the model's keys should`, "passwords")
    if (h.ssh?.homeKeys)
      find("ssh", "error", `host:${name}`, `${name}'s sshd also takes keys from ~/.ssh/authorized_keys, which no switch writes or sees`, "homeKeys")
    if (!h.ssh?.hostKey) find("ssh", "warn", `host:${name}`, `${name} declares no host key, so the fleet's hosts can't pin it`, "hostKey")
    else if (!/^ssh-ed25519 [A-Za-z0-9+/]+={0,2}$/.test(h.ssh.hostKey))
      find("ssh", "error", `host:${name}`, `hostKey is "ssh-ed25519 <key>", without a comment`, "hostKey")
  }
  const peers: SshPeer[] = []
  const named = new Map<string, string>()
  const dialed = Object.values(hosts).some((r) => r.ssh.logins.some((l) => l.dials))
  for (const [name, h] of Object.entries(input.hosts).sort(byId)) {
    const names = [name, ...(h.ssh?.aliases ?? [])]
    for (const n of names) {
      const other = named.get(n)
      if (other) find("ssh", "error", `host:${name}`, `${n} names ${other} already`, `alias:${n}`)
      named.set(n, name)
    }
    const r = hosts[name]
    const address = h.ssh?.address ?? r.networks.tailnet?.address
    if (!address) {
      if (dialed) find("ssh", "error", `host:${name}`, `clients have nothing to dial ${name} at: give it ssh.address, or an address on the tailnet`, "address")
      continue
    }
    const onNetworks = Object.keys(r.networks).sort().flatMap((n) => [r.networks[n].address, r.networks[n].address6].filter((a): a is string => !!a))
    peers.push({
      host: name, names, address, addresses: [...new Set([address, name, ...onNetworks])], port: r.ssh.port,
      forwardAgent: !!h.ssh?.forwardAgent, ...(r.ssh.hostKey && { hostKey: r.ssh.hostKey }), logins: r.ssh.logins.map((l) => l.name),
    })
  }
  // The services' own SSH servers, which every host pins like the hosts' sshd.
  const servers: SshServer[] = []
  for (const [id, i] of Object.entries(instances).sort(byId))
    for (const [endpoint, e] of Object.entries(input.services[i.service].endpoints ?? {}).sort(byId)) {
      if (e.protocol === "ssh" || e.hostKey === undefined) continue
      if (!/^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) [A-Za-z0-9+/]+={0,2}$/.test(e.hostKey))
        find("ssh", "error", id, `${endpoint}'s hostKey is "<type> <key>", without a comment`, `${endpoint}:hostKey`)
      // known_hosts would read a pattern, such as "*", as matching other names.
      const literal = (n: string) => /^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)*[a-z0-9]([a-z0-9-]*[a-z0-9])?$/.test(n) || /^[0-9a-f:.]+$/.test(n)
      if (e.protocol !== "tcp" || !e.names?.length || !e.names.every(literal))
        find("ssh", "error", id, `${endpoint} has a host key, which clients pin for the names a TCP endpoint gives, each a host name or an address`, `${endpoint}:names`)
      else servers.push({ instance: id, endpoint, names: [...e.names], port: e.port, hostKey: e.hostKey })
    }
  for (const [name, r] of Object.entries(hosts)) {
    r.ssh.hosts = peers
    r.ssh.servers = servers
    for (const l of r.ssh.logins.filter((l) => l.dials))
      for (const p of peers.filter((p) => p.host !== name)) {
        const there = hosts[p.host].ssh.logins.find((x) => x.name === l.name)
        const from = addressesOn(name, p.host)
        const lets = there && there.command === undefined && there.keys.some((g) =>
          g.command === undefined && keys[g.key].heldOn.includes(name) && (!g.from || g.from.some((a) => from.includes(a))))
        if (!lets) find("ssh", "error", `host:${name}`, `${l.name} on ${name} dials ${p.host} by name, but no key ${name} holds logs in as ${l.name} there`, `${l.name}:dials:${p.host}`)
      }
  }

  // Nix: the caches hosts substitute from and publish into, and each host's builders as its Nix dials
  // and pins them. A builder must be a fleet host that builds the systems and features it is sent, and
  // the build logs in there as a trusted user with a key the client holds.
  const caches: Record<string, ResolvedCache> = {}
  const cacheNames = Object.keys(input.caches ?? {}).sort()
  for (const [name, c] of Object.entries(input.caches ?? {}).sort(byId)) {
    if (!signingKey.test(c.key)) find("nix", "error", `cache:${name}`, `key isn't "<name>:<base64>", as trusted-public-keys has it`, "key")
    let instance: string | undefined
    if (c.service !== undefined && ref("references", `cache:${name}`, "service", c.service, serviceNames)) {
      if (instancesOf[c.service].length === 1) instance = instancesOf[c.service][0]
      else find("nix", "error", `cache:${name}`, `${c.service} runs on ${instancesOf[c.service].length} hosts, so the cache has no one place to publish into`, "service")
    }
    caches[name] = { url: c.url, key: c.key, purpose: c.purpose, ...(instance && { instance }), publishers: [] }
  }
  for (const [name, h] of Object.entries(input.hosts).sort(byId)) {
    if (!h.nix) continue
    const n = h.nix
    const subject = `host:${name}`
    const own = hosts[name]
    const once = (what: string, list: string[]) => {
      for (const x of new Set(list.filter((x, i) => list.indexOf(x) !== i))) find("nix", "error", subject, `${what} names ${x} twice`, `${what}:${x}`)
    }
    once("substituters", n.substituters)
    once("trustedUsers", n.trustedUsers)
    once("features", n.features ?? [])
    const substituters = n.substituters.filter((c) => ref("references", subject, "substituter", c, cacheNames))
      .map((c) => ({ cache: c, url: caches[c].url, key: caches[c].key }))
    if (n.maxJobs !== undefined && n.maxJobs !== "auto" && !(Number.isInteger(n.maxJobs) && n.maxJobs >= 0))
      find("nix", "error", subject, `maxJobs is a number of builds, or "auto"`, "maxJobs")
    else if (n.maxJobs === 0 && !n.builders?.length)
      find("nix", "error", subject, "maxJobs 0 builds nothing locally, so it needs builders", "maxJobs")
    if (n.cores !== undefined && !(Number.isInteger(n.cores) && n.cores >= 0)) find("nix", "error", subject, "cores is a number of cores, or 0 for all", "cores")
    if (n.maxFree !== undefined && n.minFree === undefined) find("nix", "error", subject, "maxFree does nothing without minFree, below which Nix starts collecting", "maxFree")
    else if (n.maxFree !== undefined && bytes(n.maxFree) < bytes(n.minFree!)) find("nix", "error", subject, `maxFree ${n.maxFree} is below minFree ${n.minFree}`, "maxFree")
    if (n.gc && !/^[1-9][0-9]*d$/.test(n.gc.keep)) find("nix", "error", subject, `gc.keep "${n.gc.keep}" is a number of days, such as "3d", as --delete-older-than takes it`, "gc")
    if (n.lockMemory && h.platform !== "nixos") find("nix", "error", subject, `lockMemory is nix-daemon's LimitMEMLOCK, which only NixOS sets`, "lockMemory")
    else if (n.lockMemory && !own.slices.builds) find("nix", "error", subject, `${name}'s builds may lock memory, but it has no builds class to admit and score them`, "lockMemory")
    const builders: ResolvedBuilder[] = []
    for (const b of n.builders ?? []) {
      const what = b.host ?? b.address
      if (what === undefined) {
        find("nix", "error", subject, "a builder names a fleet host, or an outside machine's address", "builder")
        continue
      }
      const k = `builder:${what}`
      if (!(Number.isInteger(b.maxJobs) && b.maxJobs > 0)) find("nix", "error", subject, `${what} takes a positive number of builds at once`, `${k}:maxJobs`)
      if (b.connectTimeout !== undefined && !(Number.isInteger(b.connectTimeout) && b.connectTimeout > 0))
        find("nix", "error", subject, `${name} waits for ${what} a positive number of seconds`, `${k}:connectTimeout`)
      if (!b.systems.length) find("nix", "error", subject, `${what} builds no systems for ${name}`, `${k}:systems`)
      if (ref("references", subject, "key", b.key, keyNames) && !keys[b.key].heldOn.includes(name))
        find("nix", "error", subject, `${name} logs in to ${what} with ${b.key}, which it doesn't hold`, `${k}:key`)
      const features = b.features ?? []
      const common = {
        user: b.user, key: b.key, systems: b.systems, maxJobs: b.maxJobs, speedFactor: b.speedFactor ?? 1, features,
        ...(b.program !== undefined && { program: b.program }),
        ...(b.connectTimeout !== undefined && { connectTimeout: b.connectTimeout }),
      }
      if (b.host === undefined) {
        find("nix", "error", subject, `${name} sends builds to ${b.address}, which isn't a fleet host, so nothing checks what it builds, who logs in there, or its host key`, k)
        builders.push({ address: what, port: 22, ...common })
        continue
      }
      if (!ref("references", subject, "builder", b.host!, hostNames)) continue
      const there = input.hosts[b.host!]
      const r = hosts[b.host!]
      if (b.host === name) find("nix", "error", subject, `${name} sends builds to itself`, k)
      const builds = nixSystems(there.system)
      for (const s of b.systems)
        if (!builds.includes(s)) find("nix", "error", subject, `${name} sends ${s} builds to ${b.host}, which builds ${builds.join(" and ")}`, `${k}:${s}`)
      if (!there.nix?.features) find("nix", "error", subject, `${name} sends builds to ${b.host}, which declares no features, so nothing says what it builds`, `${k}:features`)
      else for (const f of features)
        if (!there.nix.features.includes(f)) find("nix", "error", subject, `${name} sends ${f} builds to ${b.host}, which doesn't have that feature`, `${k}:${f}`)
      const login = r.ssh.logins.find((l) => l.name === b.user)
      const from = addressesOn(name, b.host!)
      if (!login || login.command !== undefined || !login.keys.some((g) => g.key === b.key && g.command === undefined && (!g.from || g.from.some((a) => from.includes(a)))))
        find("nix", "error", subject, `${name}'s builds log in to ${b.host} as ${b.user} with ${b.key}, which doesn't log in there`, `${k}:user`)
      if (there.nix && !there.nix.trustedUsers.includes(b.user))
        find("nix", "error", subject, `${name}'s builds log in to ${b.host} as ${b.user}, which its Nix doesn't trust, so it refuses to build what they send`, `${k}:trusted`)
      const peer = r.ssh.hosts.find((p) => p.host === b.host)
      if (!peer) {
        find("nix", "error", subject, `${name} has nothing to dial ${b.host} at`, `${k}:address`)
        continue
      }
      const address = b.address ?? peer.address
      if (!peer.addresses.includes(address)) find("nix", "error", subject, `${name} dials ${b.host} at ${address}, which isn't one of its addresses`, `${k}:address`)
      builders.push({
        host: b.host, address, port: r.ssh.port, ...common,
        ...(r.ssh.hostKey && { publicHostKey: btoa(`${r.ssh.hostKey}\n`) }),
      })
      edge("buildsOn", `host:${name}`, `host:${b.host}`, false)
    }
    let publishes: ResolvedNix["publishes"]
    if (n.publishes && ref("references", subject, "cache", n.publishes.cache, cacheNames)) {
      const c = caches[n.publishes.cache]
      if (!signingKey.test(n.publishes.key)) find("nix", "error", subject, `publishes.key isn't "<name>:<base64>", as trusted-public-keys has it`, "publishes:key")
      if (!c.instance) find("nix", "error", subject, `${name} publishes into ${n.publishes.cache}, which the fleet doesn't serve, so nothing there takes its builds`, "publishes")
      else {
        edge("publishesTo", `host:${name}`, c.instance, false)
        const publish = input.caches?.[n.publishes.cache]?.publish
        if (!publish || !hosts[instances[c.instance].host].ssh.logins.some((l) => l.instance === c.instance && l.name === publish.login))
          find("nix", "error", subject, `${name} publishes into ${n.publishes.cache}, which names no login of ${c.instance}'s to publish as`, "publishes:login")
        if (!keys[n.publishes.sshKey]?.heldOn.includes(name))
          find("nix", "error", subject, `${name} publishes into ${n.publishes.cache} with ${n.publishes.sshKey}, which it doesn't hold`, "publishes:sshKey")
      }
      c.publishers.push({ host: name, key: n.publishes.key })
      publishes = { cache: n.publishes.cache, url: c.url, key: n.publishes.key, ...(n.publishes.onBuild && { onBuild: true as const }) }
    }
    own.nix = {
      substituters, trustedUsers: n.trustedUsers, maxJobs: n.maxJobs ?? "auto", cores: n.cores ?? 0,
      ...(n.lockMemory && { lockMemory: true as const }),
      sandbox: n.sandbox ?? h.platform === "nixos",
      ...(n.minFree !== undefined && { minFree: bytes(n.minFree) }), ...(n.maxFree !== undefined && { maxFree: bytes(n.maxFree) }),
      ...(n.gc && { gc: { keep: n.gc.keep } }), ...(n.features && { features: n.features }),
      systems: nixSystems(h.system), builders, ...(publishes && { publishes }),
    }
  }

  for (const [name, c] of Object.entries(caches)) {
    const served = c.instance && hosts[instances[c.instance].host]
    if (!served) continue
    if (!served.nix) find("nix", "error", c.instance!, `${instances[c.instance!].host} serves the cache ${name} but declares no Nix, so nothing checks whom it takes builds from`, "nix")
    else (served.nix.serves ??= []).push({ cache: name, url: c.url, publishers: c.publishers })
  }

  const secrets = resolveSecrets(input, hosts, hostNames, find)
  const tailnet = resolveTailnet(input, hosts, instances, caches, [...edges.values()], find)

  checkRoutes(hosts, instances, find)
  const dns = resolveDns(input.zone, hosts, find)
  checkHealth(hosts, find)
  checkCapacity(hosts, instances, find)
  checkPower(input, instances, find)
  checkManual(input, options.exists, find)
  if (input.backup) ref("references", "backup", "target", input.backup.target, extNames)

  // Acceptances cover errors only; warnings stay visible.
  for (const f of findings) {
    const a = f.severity === "error" && options.accepted?.find((x) => x.id === f.id)
    if (a) f.accepted = a.reason
  }
  for (const a of options.accepted ?? [])
    if (!findings.some((f) => f.severity === "error" && f.id === a.id))
      find("accepted", "error", a.id, `accepted, but the finding no longer exists; remove the acceptance ("${a.reason}")`)

  for (const h of Object.values(hosts)) {
    h.instances.sort(); h.routes.sort((a, b) => (a.fqdn < b.fqdn ? -1 : 1)); h.secrets.sort()
    // A path inside another one comes along with it.
    const plain = h.backup.paths.filter((p) => !/[*?[]/.test(p))
    h.backup.paths = h.backup.paths.filter((p) => !plain.some((q) => p.startsWith(`${q === "/" ? "" : q}/`)))
    for (const list of [h.backup.paths, h.backup.exclude, h.backup.sqlite, h.backup.postgres]) list.sort()
    h.health.units.sort((a, b) => (a.unit < b.unit ? -1 : a.unit > b.unit ? 1 : 0))
    h.health.http.sort((a, b) => (a.instance < b.instance ? -1 : 1))
  }
  const coverage: Record<Realizer, number> = { nix: 0, stack: 0, runtime: 0, manual: 0 }
  for (const r of Object.values(realizers)) coverage[r] += 1

  return {
    version: 1,
    zone: input.zone,
    identities: [...(input.identities ?? [])].sort(),
    hosts,
    instances,
    externals: Object.fromEntries(Object.entries(input.externals).sort(byId).map(([n, e]) => [n, { provides: e.provides, realizer: e.realizer }])),
    networks: Object.fromEntries(Object.entries(input.networks).sort(byId).map(([n, v]) => [n, { kind: v.kind, realizer: realizers[`net:${n}`] }])),
    repositories: [...new Set(input.repositories ?? [])].sort(),
    keys: Object.fromEntries(Object.entries(keys).sort(byId).map(([n, k]) => [n, { publicKey: k.publicKey, heldOn: [...k.heldOn].sort(), purpose: k.purpose }])),
    caches,
    ...(secrets && { secrets }),
    ...(tailnet && { tailnet }),
    ...(dns && { dns }),
    edges: [...edges.values()].sort((a, b) => (`${a.kind} ${a.from} ${a.to}` < `${b.kind} ${b.from} ${b.to}` ? -1 : 1)),
    findings: findings.sort((a, b) => (a.id < b.id ? -1 : a.id > b.id ? 1 : 0)),
    coverage,
  }
}

type Find = (check: string, severity: Finding["severity"], subject: string, message: string, key?: string) => void

/**
 * The fleet's secrets files and, for each host that reads secrets, its copy of each file it reads from:
 * the keys it and its instances declare there, encrypted to the file's recipients and the host's SSH
 * host key. Whether a key exists is the repository's to check (the files are encrypted), not the build's.
 */
function resolveSecrets(input: FleetInput, hosts: Record<string, ResolvedHost>, hostNames: string[], find: Find): ResolvedSecrets | undefined {
  const s = input.secrets
  if (!s) return undefined
  const fileNames = Object.keys(s.files).sort()
  const recipientNames = Object.keys(s.recipients).sort()
  for (const [name, r] of Object.entries(s.recipients).sort(byId)) {
    if (!/^age1[02-9ac-hj-np-z]{58}$/.test(r.age)) find("secrets", "error", `recipient:${name}`, `age isn't an age recipient, "age1" and 58 more characters`, "age")
    for (const h of r.heldOn) if (!hostNames.includes(h)) find("references", "error", `recipient:${name}`, `heldOn "${h}" names nothing`, `heldOn:${h}`)
  }
  for (const [name, f] of Object.entries(s.files).sort(byId)) {
    if (!f.recipients.length) find("secrets", "error", `secrets:${name}`, "no one may decrypt the file, so no one can edit it or make its copies", "recipients")
    for (const r of f.recipients) if (!recipientNames.includes(r)) find("references", "error", `secrets:${name}`, `recipient "${r}" names nothing`, `recipient:${r}`)
  }
  if (!fileNames.includes(s.default)) find("references", "error", "secrets", `default "${s.default}" names no secrets file`, "default")
  const ages = (file: string) => s.files[file].recipients.filter((r) => recipientNames.includes(r)).map((r) => s.recipients[r].age)
  for (const [name, h] of Object.entries(hosts)) {
    if (!h.secrets.length) continue
    const subject = `host:${name}`
    const byFile: Record<string, string[]> = {}
    for (const ref of h.secrets) {
      const { file = s.default, key } = secretRef(ref)
      // A default that names no file is its own finding.
      if (file === s.default && !fileNames.includes(file)) continue
      if (!fileNames.includes(file)) find("secrets", "error", subject, `${ref} names the secrets file "${file}", which the fleet doesn't have`, ref)
      else if (!secretKey.test(key)) find("secrets", "error", subject, `${ref} isn't a sops key: segments of letters, digits and ._- between slashes`, ref)
      else (byFile[file] ??= []).includes(key) || byFile[file].push(key)
    }
    const hostKey = h.ssh.hostKey
    if (!hostKey) {
      find("secrets", "error", subject, `${name} reads secrets but declares no ssh.hostKey, which its copies are encrypted to`, "hostKey")
      continue
    }
    h.secretFiles = Object.fromEntries(Object.entries(byFile).sort(byId).map(([file, keys]) => [file, {
      path: `${s.copies}/${name}/${file}.json`, keys: keys.sort(), recipients: [...ages(file), hostKey],
    }]))
  }
  return {
    default: s.default, copies: s.copies,
    files: Object.fromEntries(Object.entries(s.files).sort(byId).map(([n, f]) => [n, { path: f.path, recipients: [...f.recipients] }])),
    recipients: Object.fromEntries(Object.entries(s.recipients).sort(byId).map(([n, r]) => [n, { age: r.age, heldOn: [...r.heldOn].sort(), purpose: r.purpose }])),
  }
}

/** A MagicDNS name: one DNS label, lowercase. */
const magicDnsName = /^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/
// As Tailscale's client checks a tag: a letter after "tag:", then letters, digits or dashes.
const tailscaleTag = /^tag:[A-Za-z][A-Za-z0-9-]*$/

/**
 * The tailnet Tailscale provisions: how each host on it joins, and the parts of its policy that follow
 * from the fleet: who owns the hosts' tags, the hosts someone signed in by hand whose tags the policy's
 * stack sets, and a test for each connection the fleet relies on over the tailnet, which Tailscale runs
 * whenever the policy changes. A connection is a login a host's key may use on another host, a build it
 * sends there, a use of another host's service, the forge it rebuilds from and the caches it substitutes
 * from, each over the routes and endpoints the tailnet may reach; and the owners' own devices reach
 * every route on the tailnet.
 */
function resolveTailnet(
  input: FleetInput, hosts: Record<string, ResolvedHost>, instances: Record<string, Instance>,
  caches: Record<string, ResolvedCache>, edges: Edge[], find: Find,
): ResolvedTailnet | undefined {
  for (const [name, n] of Object.entries(input.networks).sort(byId))
    if (n.tailscale && name !== "tailnet") find("tailscale", "error", `net:${name}`, `only the network called tailnet can be a tailnet, which routes and endpoints mean by their visibility`, "tailscale")
  const t = input.networks.tailnet?.tailscale
  if (!t) {
    for (const [name, h] of Object.entries(input.hosts).sort(byId))
      if (h.tailscale) find("tailscale", "error", `host:${name}`, `${name} declares how it joins a tailnet, but no network called tailnet declares tailscale`, "tailscale")
    return undefined
  }
  if (!t.owners.length) find("tailscale", "error", "net:tailnet", "no one owns the tailnet's tags", "owners")
  if (t.controlUrl !== undefined && !/^https:\/\/[a-z0-9.-]+(:[0-9]+)?$/.test(t.controlUrl))
    find("tailscale", "error", "net:tailnet", `${t.controlUrl} isn't a coordination server's URL: https://, a name, and a port if it isn't 443`, "controlUrl")
  const names = new Map<string, string>()
  for (const [name, h] of Object.entries(input.hosts).sort(byId)) {
    const subject = `host:${name}`
    const r = hosts[name]
    const ts = h.tailscale
    if (!("tailnet" in r.networks)) {
      if (ts) find("tailscale", "error", subject, `${name} declares how it joins the tailnet, but isn't on it`, "tailscale")
      continue
    }
    if (!ts) {
      find("tailscale", "error", subject, `${name} is on the tailnet, but declares no tailscale, so nothing says how it joins`, "tailscale")
      continue
    }
    const tags = [...new Set(ts.tags ?? [])].sort()
    for (const tag of tags) if (!tailscaleTag.test(tag)) find("tailscale", "error", subject, `${tag} isn't a tag: "tag:", a letter, then letters, digits or dashes`, `tag:${tag}`)
    if (tags.length && ts.owner !== undefined) find("tailscale", "error", subject, `${name} has tags, so it belongs to them, not to ${ts.owner}`, "owner")
    else if (!tags.length && ts.owner === undefined) find("tailscale", "error", subject, `${name} has no tags and no owner, so nothing says whose device it is`, "owner")
    else if (ts.owner !== undefined && !t.owners.includes(ts.owner)) find("tailscale", "error", subject, `${name} is signed in as ${ts.owner}, who doesn't own the tailnet`, "owner")
    if (ts.deviceId !== undefined && !/^[0-9]+$/.test(ts.deviceId)) find("tailscale", "error", subject, `deviceId is the device's numeric ID, as the coordination server's API gives it`, "deviceId")
    else if (ts.deviceId !== undefined && !tags.length) find("tailscale", "error", subject, `deviceId lets the policy's stack give ${name} its tags, and it has none`, "deviceId")
    if (ts.app && h.platform !== "darwin") find("tailscale", "error", subject, `${name} runs ${h.platform}, which has no Tailscale app`, "app")
    const label = ts.name ?? name
    if (!magicDnsName.test(label)) find("tailscale", "error", subject, `${label} isn't a MagicDNS name: one lowercase DNS label`, "name")
    const other = names.get(label)
    if (other) find("tailscale", "error", subject, `${label} is ${other}'s MagicDNS name already`, `name:${label}`)
    names.set(label, name)
    if (!r.networks.tailnet.address) find("tailscale", "error", subject, `${name} has no address on the tailnet, which the policy's tests name`, "address")
    const fqdn = `${label}.${t.domain}`
    for (const route of r.routes)
      if (route.fqdn.endsWith(`.${t.domain}`) && route.fqdn !== fqdn)
        find("tailscale", "error", route.instance, `${route.fqdn} is below the tailnet's domain, where tailscaled gives ${name} a certificate only for ${fqdn}`, route.fqdn)
    r.tailscale = {
      name: label, fqdn, tags, ...(ts.owner !== undefined && { owner: ts.owner }),
      acceptDns: ts.acceptDns ?? true, acceptRoutes: ts.acceptRoutes ?? false, app: !!ts.app,
      joins: tags.length && ts.deviceId === undefined ? "key" : "hand", ...(ts.deviceId !== undefined && { deviceId: ts.deviceId }),
      certificate: r.routes.some((route) => route.fqdn === fqdn),
    }
  }

  // Each connection by its source, a host's name or an owner's login, and protocol; then by destination.
  type Proto = TailnetTest["proto"]
  const conns = new Map<string, Map<string, { host: string; address: string; port: number; why: Set<string> }>>()
  const node = (host: string) => (hosts[host]?.tailscale ? hosts[host].networks.tailnet.address : undefined)
  // `dials` is the address a client dials, which stands in the test when it is one of the host's Tailscale
  // addresses; a name stands for its IPv4 one, as MagicDNS answers it. ICMP's port is 0.
  const connect = (src: string, proto: Proto, to: string, port: number, why: string, dials?: string) => {
    const v4 = node(to)
    if (v4 === undefined || src === to) return
    if (hosts[src] && node(src) === undefined) return
    const address = dials !== undefined && dials === hosts[to].networks.tailnet.address6 ? dials : v4
    const key = `${proto} ${src}`
    const dsts = conns.get(key) ?? new Map<string, { host: string; address: string; port: number; why: Set<string> }>()
    conns.set(key, dsts)
    const dst = dsts.get(`${address} ${port}`) ?? { host: to, address, port, why: new Set<string>() }
    dsts.set(`${address} ${port}`, dst)
    dst.why.add(why)
  }
  // A dial reaches a host over the tailnet unless it names the host's address on another network.
  const overTailnet = (to: string, address: string) =>
    !Object.entries(hosts[to].networks).some(([n, a]) => n !== "tailnet" && (a.address === address || a.address6 === address))
  // What a service offers the tailnet: its routes through its host's Caddy, which answers HTTPS on TCP and
  // HTTP/3 on UDP, and its endpoints on their ports.
  const offers = (from: string, id: string, why: (what: string) => string) => {
    const to = instances[id].host
    for (const r of instances[id].routes) if (r.visibility === "tailnet") for (const proto of ["tcp", "udp"] as const) connect(from, proto, to, 443, why(r.fqdn))
    for (const e of instances[id].endpoints)
      if (e.visibility === "tailnet") connect(from, e.protocol === "udp" ? "udp" : "tcp", to, e.port, why(`${id}'s ${e.name}`))
  }
  for (const e of edges) {
    if (e.kind === "logsIn") {
      const from = e.from.slice("host:".length)
      const [login, to] = e.to.slice("login:".length).split("@")
      const peer = hosts[from]?.ssh.hosts.find((p) => p.host === to)
      if (peer && overTailnet(to, peer.address)) connect(from, "tcp", to, hosts[to].ssh.port, `SSH as ${login}`, peer.address)
    } else if (e.kind === "uses" && e.via?.includes("tailnet")) {
      offers(instances[e.from].host, e.to, (what) => `${instances[e.from].service} uses ${what}`)
    } else if (e.kind === "buildsFrom" && e.via?.includes("tailnet") && instances[e.to]) {
      offers(e.from.slice("host:".length), e.to, (what) => `rebuilds from ${what}`)
    }
  }
  for (const [from, h] of Object.entries(hosts).sort(byId)) {
    for (const b of h.nix?.builders ?? [])
      if (b.host !== undefined && overTailnet(b.host, b.address)) connect(from, "tcp", b.host, b.port, `Nix builds for ${b.systems.join(", ")}`, b.address)
    for (const s of h.nix?.substituters ?? []) {
      const id = caches[s.cache]?.instance
      const site = new URL(s.url).hostname
      for (const r of id ? instances[id].routes : [])
        if (r.visibility === "tailnet" && r.fqdn === site)
          for (const proto of ["tcp", "udp"] as const) connect(from, proto, instances[id!].host, 443, `substitutes from ${s.cache}`)
    }
  }
  // What monitors check from outside, over the tailnet: a port, or a ping.
  for (const [id, inst] of Object.entries(instances).sort(byId))
    for (const m of inst.monitors ?? []) {
      if (!hosts[m.host]) continue
      if (node(inst.host) === undefined || node(m.host) === undefined)
        find("tailscale", "error", id, `${id} monitors ${m.host} over the tailnet, but ${node(inst.host) === undefined ? inst.host : m.host} isn't on it`, `monitors:${m.host}`)
      else connect(inst.host, m.protocol, m.host, m.port, `${inst.service} monitors it`)
    }
  for (const owner of t.owners)
    for (const [to, h] of Object.entries(hosts).sort(byId))
      for (const r of h.routes) if (r.visibility === "tailnet") for (const proto of ["tcp", "udp"] as const) connect(owner, proto, to, 443, r.fqdn)

  const tests: TailnetTest[] = [...conns.entries()].map(([key, dsts]) => {
    const [proto, src] = key.split(" ") as [Proto, string]
    const host = hosts[src] ? src : undefined
    return {
      src: host !== undefined ? node(host)! : src, ...(host !== undefined && { host }), proto,
      accept: [...dsts.values()]
        .sort((a, b) => (a.host < b.host ? -1 : a.host > b.host ? 1 : a.address < b.address ? -1 : a.address > b.address ? 1 : a.port - b.port))
        .map((d) => ({ host: d.host, address: d.address, port: d.port, why: [...d.why].sort() })),
    }
  })
  // Hosts in name order, then the owners' devices; icmp, tcp, udp.
  const order = (x: TailnetTest) => `${x.host === undefined ? 1 : 0} ${x.host ?? x.src} ${x.proto}`
  tests.sort((a, b) => (order(a) < order(b) ? -1 : order(a) > order(b) ? 1 : 0))

  const tags = [...new Set(Object.values(hosts).flatMap((h) => h.tailscale?.tags ?? []))].sort()
  return {
    network: "tailnet", domain: t.domain, owners: [...t.owners], ...(t.controlUrl !== undefined && { controlUrl: t.controlUrl }),
    tagOwners: Object.fromEntries(tags.map((tag) => [tag, [...t.owners]])),
    devices: Object.entries(hosts).sort(byId).flatMap(([host, h]) =>
      h.tailscale?.deviceId !== undefined && h.tailscale.tags.length ? [{ host, id: h.tailscale.deviceId, tags: h.tailscale.tags }] : []),
    tests,
  }
}

function checkRoutes(hosts: Record<string, ResolvedHost>, instances: Record<string, Instance>, find: Find) {
  const seen = new Map<string, string>()
  for (const [name, h] of Object.entries(hosts)) {
    // Occupancy per transport. Caddy's upstreams are TCP; sshd holds its port for every SSH endpoint.
    const ports = new Map<string, string>([[`tcp/${h.ssh.port}`, "sshd"]])
    const take = (key: string, id: string) => {
      const p = ports.get(key)
      if (p && p !== id) find("routes", "error", id, `${key} on ${name} is also taken by ${p}`, key)
      ports.set(key, id)
    }
    for (const id of h.instances)
      for (const e of instances[id].endpoints) if (e.protocol !== "ssh") take(`${e.protocol}/${e.port}`, id)
    for (const r of h.routes) {
      const other = seen.get(r.fqdn)
      if (other) find("routes", "error", r.instance, `${r.fqdn} is also served by ${other}`, `${r.fqdn}:duplicate:${other}`)
      seen.set(r.fqdn, r.instance)
      if (r.port !== undefined) take(`tcp/${r.port}`, r.instance)
      if (r.visibility === "public" && !Object.values(h.networks).some((n) => n.publicIngress))
        find("routes", "error", r.instance, `${r.fqdn} is public, but ${name} takes no public traffic`, `${r.fqdn}:public`)
    }
  }
}

/**
 * Where public DNS sends each name the hosts serve in the zone (ResolvedDns). It holds only while every
 * name resolves to the host that serves it: the ingress's names stay out of the domains and wildcards
 * other hosts answer for, and only the ingress's names are public.
 */
function resolveDns(zone: string, hosts: Record<string, ResolvedHost>, find: Find): ResolvedDns | undefined {
  const below = (name: string, domain: string) => name === domain || name.endsWith(`.${domain}`)
  const relative = (name: string) => name.slice(0, -(zone.length + 1))
  const ingresses = Object.keys(hosts).filter((name) => hosts[name].domain === zone).sort()
  for (const name of ingresses.slice(1))
    find("dns", "error", `host:${name}`, `${ingresses.join(" and ")} have the zone ${zone} as their domain; public DNS has one ingress`, "ingress")
  const ingress = ingresses[0]
  if (ingress === undefined || ingresses.length > 1) return undefined
  // Without its tailnet address a host's names can't go anywhere; the fleet then has no zone view, and a
  // realizer that syncs the zone refuses to.
  let addressed = true
  const address = (name: string) => {
    const a = hosts[name].networks.tailnet?.address
    if (a === undefined) addressed = false
    return a ?? ""
  }
  const hostDomains: Record<string, string> = {}
  const directAddresses: Record<string, string> = {}
  // The domains each other host answers for: its own and its wildcard routes'.
  const answered = new Map<string, string>()
  const others = Object.entries(hosts).sort(byId).filter(([name]) => name !== ingress)
  const ownDomain = (h: ResolvedHost) => (h.domain !== undefined && below(h.domain, zone) ? h.domain : undefined)
  for (const [name, h] of others) {
    const domains = new Set([ownDomain(h), ...h.routes.filter((r) => r.fqdn.startsWith("*.") && below(r.fqdn, zone)).map((r) => r.fqdn.slice(2))])
    for (const d of domains) {
      if (d === undefined) continue
      const other = d === zone ? ingress : answered.get(d)
      if (other) find("dns", "error", `host:${name}`, `${other} and ${name} both answer for *.${d}`, `${d}:duplicate`)
      if (d === zone) continue
      hostDomains[d] = address(name)
      answered.set(d, name)
    }
  }
  const owner = (fqdn: string) => [...answered].filter(([d]) => below(fqdn, d)).sort(([a], [b]) => b.length - a.length)[0]
  for (const [name, h] of others)
    for (const r of h.routes) {
      if (!below(r.fqdn, zone)) continue
      if (r.visibility === "public")
        find("dns", "error", r.instance, `${r.fqdn} is public, but public DNS gives only ${ingress}'s names a public address`, `${r.fqdn}:public`)
      // Every name it serves, even one its own domain's wildcard covers: a DNS-01 challenge below a name
      // keeps the wildcard from answering it (RFC 4592), and the planner writes a record only where the
      // wildcards would answer wrongly.
      if (!r.fqdn.startsWith("*.")) directAddresses[r.fqdn] = address(name)
    }
  const routes: ResolvedDns["routes"] = []
  const parents = new Set<string>()
  for (const r of hosts[ingress].routes) {
    if (!below(r.fqdn, zone)) continue
    const wildcard = r.fqdn.startsWith("*.")
    const name = wildcard ? r.fqdn.slice(2) : r.fqdn
    const covering = owner(name)
    if (covering)
      find("dns", "error", r.instance, `${r.fqdn} is below ${covering[0]}, which public DNS sends to ${covering[1]}`, `${r.fqdn}:dns`)
    if (wildcard) {
      if (r.visibility === "public")
        find("dns", "error", r.instance, `${r.fqdn} is public, but public DNS's wildcards answer with ${ingress}'s tailnet address; give each public name its route`, `${r.fqdn}:public`)
      if (name !== zone) parents.add(relative(name))
      continue
    }
    routes.push({ hostName: r.fqdn, visibility: r.visibility === "public" ? "public" : "tailnet" })
    // A private name resolves to the tailnet, out of reach of HTTP challenges, so a nested one is
    // certified through its parent's wildcard, which the ingress declares as a route the switch makes.
    const parent = name.slice(name.indexOf(".") + 1)
    if (!covering && r.visibility !== "public" && name !== zone && parent !== zone
      && !hosts[ingress].routes.some((w) => w.fqdn === `*.${parent}` && !w.runtime))
      find("dns", "error", r.instance, `${r.fqdn} is nested below ${parent}, whose wildcard ${ingress} doesn't declare; declare *.${parent} for its certificate`, `${r.fqdn}:parent`)
  }
  const sorted = (o: Record<string, string>) => Object.fromEntries(Object.entries(o).sort(byId))
  const publicAddress = Object.values(hosts[ingress].networks).find((n) => n.publicIngress)?.address
  const privateAddress = address(ingress)
  if (!addressed) return undefined
  return {
    zone, ingress, ...(publicAddress !== undefined && { publicAddress }), privateAddress,
    routes: routes.sort((a, b) => (a.hostName < b.hostName ? -1 : 1)), wildcardParents: [...parents].sort(),
    hostDomains: sorted(hostDomains), directAddresses: sorted(directAddresses),
  }
}

/** The unit types systemd knows; Calder asks for a unit by its full name. */
const unitTypes = /\.(service|socket|target|timer|path|mount|automount|swap|slice|scope|device)$/

function checkHealth(hosts: Record<string, ResolvedHost>, find: Find) {
  for (const [name, h] of Object.entries(hosts)) {
    const seen = new Map<string, string>()
    for (const { unit, instance } of h.health.units) {
      const by = instance ?? `host:${name}`
      if (h.platform !== "nixos") find("health", "error", by, `${unit} can't be probed: ${name} runs ${h.platform}, without systemd`, unit)
      else if (!unitTypes.test(unit)) find("health", "error", by, `${unit} needs its unit type, such as .service`, unit)
      const other = seen.get(unit)
      if (other) find("health", "error", by, `${unit} is probed on ${name} for ${other} already`, `${unit}:duplicate`)
      seen.set(unit, by)
    }
  }
}

function checkCapacity(hosts: Record<string, ResolvedHost>, instances: Record<string, Instance>, find: Find) {
  for (const [name, h] of Object.entries(hosts)) {
    const classes = (Object.entries(h.slices) as [string, ClassSlice | Slice][])
      .filter((e): e is [HostClass, ClassSlice] => e[0] !== "services")
      .sort(byId)
    for (const cls of h.batch?.classes ?? [])
      if (!h.slices[cls]) find("capacity", "error", `host:${name}`, `batch shares ${cls}, which has no budget on ${name}`, `batch:${cls}`)
    if (h.batch) h.batch.floor = h.batch.classes.reduce((a, cls) => a + (h.slices[cls]?.floor ?? 0), 0)
    for (const [c, s] of classes)
      if (s.ceiling !== undefined && s.floor > s.ceiling) find("capacity", "error", `host:${name}`, `${c}'s floor of ${gib(s.floor)} is above its ceiling of ${gib(s.ceiling)}`, `ceiling:${c}`)
    const services = h.slices.services?.memory ?? 0
    const floors = classes.reduce((a, [, s]) => a + s.floor, 0)
    h.floors = h.reserve + services + floors
    const without = h.instances.filter((id) => !instances[id].slice && instances[id].realizer !== "runtime")
    if (without.length) find("capacity", "warn", `host:${name}`, `${without.length} of ${h.instances.length} services declare no budget: ${without.join(", ")}`, "budgets")
    if (h.memory === undefined) {
      find("capacity", "warn", `host:${name}`, `${name} declares no memory, so nothing on it can be checked`, "memory")
      continue
    }
    for (const [, s] of classes) s.reach = Math.min(s.ceiling ?? Infinity, Math.max(0, h.memory - h.reserve - services - (floors - s.floor)))
    const parts = [`reserve ${gib(h.reserve)}`, ...(services ? [`services ${gib(services)}`] : []), ...classes.map(([c, s]) => `${c} ${gib(s.floor)}`)]
    if (h.floors > h.memory)
      find("capacity", "error", `host:${name}`, `floors add up to ${gib(h.floors)} (${parts.join(", ")}) on ${gib(h.memory)}`, "floors")
  }
}

function checkPower(input: FleetInput, instances: Record<string, Instance>, find: Find) {
  for (const [id, inst] of Object.entries(instances)) {
    for (const t of inst.uses) {
      if (t.startsWith("ext:")) continue
      const provider = instances[t]
      const power = input.hosts[provider.host].power
      if (provider.host !== inst.host && power !== "always-on")
        find("power", "warn", t, `${id} needs ${t}, but ${provider.host} ${power === "sleeps" ? "sleeps" : "roams"}`, id)
    }
  }
}

function checkManual(input: FleetInput, exists: BuildOptions["exists"], find: Find) {
  if (!exists) return
  const all: [string, { runbook: string }[] | undefined][] = [
    ...Object.entries(input.hosts).map(([n, h]): [string, typeof h.manual] => [`host:${n}`, h.manual]),
    ...Object.entries(input.services).map(([n, s]): [string, typeof s.manual] => [`service:${n}`, s.manual]),
    ...Object.entries(input.externals).map(([n, e]): [string, typeof e.manual] => [`ext:${n}`, e.manual]),
    ...Object.entries(input.networks).map(([n, v]): [string, typeof v.manual] => [`net:${n}`, v.manual]),
  ]
  for (const [subject, manual] of all)
    for (const m of manual ?? [])
      if (!m.runbook.startsWith("https://") && !exists(m.runbook)) find("manual", "error", subject, `runbook ${m.runbook} doesn't exist`, m.runbook)
}
