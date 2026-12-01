// fleet.json: what the build writes and Nix, Calder, Alchemy and the
// generators read. Every fact is resolved here: names are full, sizes are
// bytes, references point at instances. Readers never derive fleet facts.

import type { HostClass, Platform, Power, Realizer, StateKind, System, Visibility } from "./types.ts"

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
  networks: Record<string, { address?: string; publicIngress: boolean }>
  ssh: { port: number }
  cpu?: number
  memory?: number
  reserve: number
  /** reserve plus every top-level slice's ceiling, batch once; the capacity check compares it with memory. */
  ceilings: number
  instances: string[]
  /** One systemd slice per workload class; `services` holds a sub-slice per instance. */
  slices: Partial<Record<"services" | HostClass, Slice>>
  /** The parent slice that `classes` share. */
  batch?: Slice & { classes: HostClass[] }
  /** What this host's Caddy serves. */
  routes: ResolvedRoute[]
  /** State no service owns. */
  state: ResolvedState[]
  /** What the host's backup takes, from its own state and its instances'. */
  backup: HostBackup
  secrets: string[]
  /** What decides whether a switch succeeded: the probes of the host's deploy. */
  health: {
    /** Units that must be active; `instance` declares the unit, or the host does when it's absent. */
    units: { unit: string; instance?: string }[]
    /** URLs that must answer 2xx. */
    http: { instance: string; url: string }[]
  }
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
  /** Absent when the class is unthrottled. */
  high?: number
  cpuWeight?: number
  ioWeight?: number
  swap?: number
  /** Consumers derive slot counts from this: slots = floor(memory / each). */
  each?: number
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
  slice?: Slice
}

export interface ResolvedRoute {
  fqdn: string
  /** Missing for static files and runtime routes. */
  port?: number
  static: boolean
  visibility: Visibility
  runtime: boolean
  /** Why a module writes the site instead of the realizer. */
  custom?: string
  instance: string
}

export type EdgeKind =
  | "memberOf" | "hostedBy" | "provides" | "runsOn" | "serves" | "enters"
  | "uses" | "storesIn" | "backedUpTo" | "reads" | "buildsFrom"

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
