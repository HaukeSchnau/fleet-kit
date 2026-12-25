// fleet.json: what the build writes and Nix, Calder, Alchemy and the
// generators read. Every fact is resolved here: names are full, sizes are
// bytes, references point at instances. Readers never derive fleet facts.

import type { HostClass, Platform, Power, Realizer, RouteHealth, StateKind, System, Visibility } from "./types.ts"

export interface ResolvedFleet {
  version: 1
  zone: string
  identities: string[]
  hosts: Record<string, ResolvedHost>
  /** One per service and host it runs on, keyed `<service>@<host>`. */
  instances: Record<string, Instance>
  externals: Record<string, { provides: string; realizer: Realizer }>
  networks: Record<string, { kind: string; realizer: Realizer }>
  repositories: string[]
  /** SSH keys that log in somewhere, by name. */
  keys: Record<string, { publicKey: string; heldOn: string[]; purpose: string }>
  /** Binary caches, by name. */
  caches: Record<string, ResolvedCache>
  /** Where the secrets live and who may decrypt them; absent when the fleet declares none. */
  secrets?: ResolvedSecrets
  /** The tailnet's policy as far as it follows from the fleet; absent when Tailscale provisions no network. */
  tailnet?: ResolvedTailnet
  /** Public DNS for the zone; absent when no host has the zone as its domain, or a host serving names in it has no tailnet address. */
  dns?: ResolvedDns
  edges: Edge[]
  findings: Finding[]
  coverage: Record<Realizer, number>
}

export interface ResolvedHost {
  platform: Platform
  system: System
  power: Power
  deployedBy: "infra" | "fleet"
  /** Where its routes get their names unless they name themselves; on NixOS its Caddy serves `*.<domain>`. */
  domain?: string
  networks: Record<string, { address?: string; address6?: string; publicIngress: boolean }>
  ssh: ResolvedSsh
  /** How it joins the tailnet; absent on a host that isn't on it. */
  tailscale?: ResolvedTailscale
  /** How its Nix gets and builds things; absent on a host that declares none. */
  nix?: ResolvedNix
  cpu?: number
  memory?: number
  reserve: number
  /**
   * What the host keeps for sure: its reserve, the services' budgets and every class's floor. The
   * capacity check compares it with memory.
   */
  floors: number
  instances: string[]
  /** The services' slice, which sums their budgets; it holds a sub-slice per instance. */
  slices: { services?: Slice } & Partial<Record<HostClass, ClassSlice>>
  /** The parent slice that `classes` share, protecting their floors together. */
  batch?: { floor: number; classes: HostClass[] }
  /** What this host's Caddy serves. */
  routes: ResolvedRoute[]
  /** State no service owns. */
  state: ResolvedState[]
  /** What the host's backup takes, from its own state and its instances'. */
  backup: HostBackup
  /** The sops keys the host and its instances read, as they declare them (SecretRef), `{host}` filled in. */
  secrets: string[]
  /** The host's copy of each secrets file it reads from, by file; absent when it reads none. */
  secretFiles?: Record<string, SecretsCopy>
  /** What decides whether a switch succeeded: the probes of the host's deploy. */
  health: {
    /** Units that must be active; `instance` declares the unit, or the host does when it's absent. */
    units: { unit: string; instance?: string }[]
    /** URLs that must answer 2xx. */
    http: { instance: string; url: string }[]
  }
}

/** How a host joins the tailnet. */
export interface ResolvedTailscale {
  /** Its MagicDNS name, and that name below the tailnet's domain. */
  name: string
  fqdn: string
  /** Tags it joins with; none for a person's device. */
  tags: string[]
  /** The login an untagged host is signed in as. */
  owner?: string
  acceptDns: boolean
  acceptRoutes: boolean
  /** It runs Tailscale's app instead of the client its system's configuration runs. */
  app: boolean
  /** "key": a single-use key its install mints carries its tags; "hand": someone signed it in, and the policy's stack sets its tags. */
  joins: "key" | "hand"
  /** The device's ID, for a host signed in by hand. */
  deviceId?: string
  /** A route on the host has its MagicDNS name, so its Caddy fetches the name's certificate from tailscaled. */
  certificate: boolean
}

/**
 * Public DNS for the zone, from the routes. The ingress, the host whose domain is the zone, answers every
 * name no other host does: its own names with its public address when they are public and its tailnet
 * address otherwise, and the rest through the zone's wildcard with its tailnet address. Every other host
 * gets its domain and its wildcard routes as wildcards, and its other names in the zone one by one, all
 * with its tailnet address.
 */
export interface ResolvedDns {
  zone: string
  ingress: string
  /** The ingress's address on the network it takes public traffic on, when it declares one. */
  publicAddress?: string
  privateAddress: string
  /** The ingress's names in the zone, its wildcards left out. */
  routes: { hostName: string; visibility: "public" | "tailnet" }[]
  /** Names, relative to the zone, whose children the ingress serves: its wildcard routes'. */
  wildcardParents: string[]
  /** Domains another host answers for, its own and its wildcard routes', with its address. */
  hostDomains: Record<string, string>
  /** Every name another host serves in the zone, with its address. */
  directAddresses: Record<string, string>
}

/** The tailnet's policy, as far as it follows from the fleet. */
export interface ResolvedTailnet {
  /** The network Tailscale provisions. */
  network: string
  /** Its MagicDNS suffix. */
  domain: string
  owners: string[]
  /** Its coordination server, when it isn't Tailscale's. */
  controlUrl?: string
  /** tagOwners: every tag a host joins with, owned by the owners. */
  tagOwners: Record<string, string[]>
  /** Hosts signed in by hand that have tags, which the policy's stack sets with their key expiry off. */
  devices: { host: string; id: string; tags: string[] }[]
  /**
   * The connections the fleet relies on over the tailnet, as the policy's tests: from a host's Tailscale
   * address, or an owner's devices, to the addresses and ports that must accept them.
   */
  tests: TailnetTest[]
}

export interface TailnetTest {
  /** A host's Tailscale address, or an owner's login. */
  src: string
  /** The host `src` is, or absent for an owner's devices. */
  host?: string
  proto: "tcp" | "udp" | "icmp"
  /** The addresses and ports that must accept it (ICMP's port is 0), the host each is, and why. */
  accept: { host: string; address: string; port: number; why: string[] }[]
}

export interface ResolvedSecrets {
  /** The file a reference without `<file>:` names. */
  default: string
  /** Repository directory of the hosts' copies. */
  copies: string
  /** The files people edit, by name: the repository path and who may decrypt every key, by name. */
  files: Record<string, { path: string; recipients: string[] }>
  recipients: Record<string, { age: string; heldOn: string[]; purpose: string }>
}

/** A host's copy of a secrets file: the keys it reads from the file and whom it is encrypted to. */
export interface SecretsCopy {
  /** Repository path, `<copies>/<host>/<file>.json`. */
  path: string
  /** Keys in the file, as declared: a key, or a prefix ending in `/` for every key below it. */
  keys: string[]
  /** The file's recipients' age keys, then the host's SSH host key, which sops takes as an age recipient. */
  recipients: string[]
}

/** Who logs in to a host over SSH, and how its clients dial and pin the fleet's hosts. */
export interface ResolvedSsh {
  port: number
  /** "ssh-ed25519 AAAA…", which every fleet host pins. */
  hostKey?: string
  passwords: boolean
  homeKeys: boolean
  /** sshd answers on every network, not only the tailnet. */
  lan: boolean
  /** Every account that logs in, the host's and its instances', by name. */
  logins: ResolvedLogin[]
  /** Every fleet host, this one included, as this host's clients dial and pin it. */
  hosts: SshPeer[]
  /** The SSH servers the fleet's services run besides the hosts' sshd, as this host's clients pin them. */
  servers: SshServer[]
}

export interface SshServer {
  instance: string
  /** The service's endpoint it answers on. */
  endpoint: string
  names: string[]
  port: number
  hostKey: string
}

export interface ResolvedLogin {
  name: string
  purpose: string
  /** The instance that declares it; the host does when it's absent. */
  instance?: string
  /** What sshd runs for every session; the module that makes the account sets it. */
  command?: string
  /** The account dials the fleet's hosts by name, as the account of its own name there. */
  dials: boolean
  keys: ResolvedGrant[]
}

export interface ResolvedGrant {
  /** Its name in the fleet's keys. */
  key: string
  /** Its authorized_keys line, apart from a forced command: `from` as an option, the key, its comment. */
  line: string
  /** The addresses it may log in from; absent when any may. */
  from?: string[]
  /** What it runs whatever the client asks; the module that makes the account writes the key. */
  command?: string
}

export interface SshPeer {
  host: string
  /** `ssh <name>` reaches it by these: its own name and its aliases. */
  names: string[]
  /** What clients dial. */
  address: string
  /** Every address it answers on: the dialed one, its name, and its addresses on each network. */
  addresses: string[]
  port: number
  forwardAgent: boolean
  hostKey?: string
  /** The accounts that log in there. */
  logins: string[]
}

export interface ResolvedNix {
  /** As nix.conf lists them; Nix trusts their keys and no other. */
  substituters: { cache: string; url: string; key: string }[]
  trustedUsers: string[]
  maxJobs: number | "auto"
  /** 0 is every core. */
  cores: number
  /** Its builds may lock memory; absent when they get the kernel's default of 8 MiB. */
  lockMemory?: true
  sandbox: boolean
  /** Bytes; absent when Nix doesn't collect garbage for space. */
  minFree?: number
  maxFree?: number
  gc?: { keep: string }
  /** system-features; absent when the platform's defaults hold. */
  features?: string[]
  /** What its Nix builds itself: its system, and those its Nix builds besides without emulation. */
  systems: string[]
  builders: ResolvedBuilder[]
  /** The cache it signs its builds for and publishes them into; `onBuild` when every build goes there as it finishes. */
  publishes?: { cache: string; url: string; key: string; onBuild?: true }
  /** The caches its instances serve, with the hosts that publish into them and the keys they sign with. */
  serves?: { cache: string; url: string; publishers: { host: string; key: string }[] }[]
}

export interface ResolvedBuilder {
  /** The fleet host, when it is one. */
  host?: string
  /** What the client dials. */
  address: string
  port: number
  user: string
  /** Its name in the fleet's keys. */
  key: string
  systems: string[]
  maxJobs: number
  speedFactor: number
  /** supportedFeatures. */
  features: string[]
  /** What the builder runs instead of nix-daemon. */
  program?: string
  /** Seconds the client's SSH waits for the builder to answer. */
  connectTimeout?: number
  /** The builder's host key and a newline in base64, as nix.buildMachines pins it. */
  publicHostKey?: string
}

export interface ResolvedCache {
  url: string
  key: string
  purpose: string
  /** The instance that serves it, when the fleet runs it. */
  instance?: string
  /** The hosts that publish into it, with the keys they sign with, which it trusts besides the substituters' keys. */
  publishers: { host: string; key: string }[]
}

export interface ResolvedState {
  name: string
  kind: StateKind
  /** A path or restic pattern; a PostgreSQL database has none. */
  path?: string
  /** The PostgreSQL database's name. */
  database?: string
  /** "none" for state the host's backup leaves out, caches and regenerable state included. */
  backup: "hourly" | "daily" | "none"
}

export interface HostBackup {
  target?: string
  /** Read as they are. */
  paths: string[]
  /** Left out: caches, regenerable state, state without a backup, and the live SQLite databases
   *  whose staged copies stand in for them, with their WAL, shared-memory and journal files. */
  exclude: string[]
  /** SQLite databases, or patterns of them, to stage as consistent copies before the backup. */
  sqlite: string[]
  /** PostgreSQL databases to dump before the backup. */
  postgres: string[]
}

export interface Slice {
  memory: number
  /** Absent when the slice is unthrottled. */
  high?: number
  cpuWeight?: number
  ioWeight?: number
  swap?: number
}

/** A workload class's slice: a floor, and a ceiling only where the class declares one (ClassBudget). */
export interface ClassSlice {
  /** Bytes protected (MemoryLow). */
  floor: number
  /** Bytes the class's units hold together at most (MemoryMax). */
  ceiling?: number
  /** Bytes the class's units hold in swap together at most (MemorySwapMax). */
  swap?: number
  /**
   * Bytes the class can reach while every other class holds only its floor: the host's memory less its
   * reserve, the services' budgets and the other floors, and no more than its ceiling. Absent where the
   * host declares no memory.
   */
  reach?: number
  each?: number
  slots?: number
  cpuWeight?: number
  ioWeight?: number
}

export interface Instance {
  service: string
  host: string
  realizer: Realizer
  routes: ResolvedRoute[]
  endpoints: { name: string; port: number; protocol: "tcp" | "udp" | "ssh"; visibility: Visibility; caddy?: string }[]
  state: ResolvedState[]
  secrets: string[]
  /** Instance ids or `ext:<name>`. */
  uses: string[]
  /** Hosts it checks from outside over the tailnet; ICMP's port is 0. */
  monitors?: { host: string; protocol: "tcp" | "icmp"; port: number }[]
  slice?: Slice
}

export interface ResolvedRoute {
  fqdn: string
  /** Missing for static files, redirects, wildcards and runtime routes. */
  port?: number
  static: boolean
  /** The directory a static route serves, when the realizer writes its site. */
  root?: string
  browse?: true
  signIn?: "proxy"
  /** The origin every request goes to. */
  redirect?: string
  visibility: Visibility
  runtime: boolean
  /** Why a module writes the site instead of the realizer. */
  custom?: string
  /** What monitors ask, when that isn't `/`, and the only status codes that count, when they aren't theirs. */
  health?: RouteHealth
  instance: string
}

export type EdgeKind =
  | "memberOf" | "hostedBy" | "provides" | "runsOn" | "serves" | "enters"
  | "uses" | "storesIn" | "backedUpTo" | "reads" | "buildsFrom" | "logsIn"
  | "buildsOn" | "publishesTo"

export interface Edge {
  kind: EdgeKind
  from: string
  to: string
  /** Derived by the build rather than written by an author. */
  derived: boolean
  /** For a use across hosts: the networks the connection can travel over. */
  via?: string[]
}

export interface Finding {
  /** Stable: `<check>:<subject>[:<key>]`. Acceptances name it. */
  id: string
  check: string
  severity: "error" | "warn"
  subject: string
  message: string
  /** Set when the fleet accepted this finding, with the reason it gave. */
  accepted?: string
}
