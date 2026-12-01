// What a fleet author writes. Everything here is plain data: no functions,
// no computed values. The build resolves it into fleet.json (resolved.ts).

/** Bytes as a number with a unit: "512M", "7G". */
export type Size = `${number}${"K" | "M" | "G" | "T"}`

export type Platform = "nixos" | "darwin"
export type System = "aarch64-linux" | "x86_64-linux" | "aarch64-darwin"

/** How a host is reachable over time. Sleeping and roaming hosts can't hold what others need. */
export type Power = "always-on" | "sleeps" | "roaming"

export type Visibility = "public" | "tailnet" | "local"

/** How an entity comes to exist. `manual` entities name the runbook a person follows. */
export type Realizer = "nix" | "stack" | "runtime" | "manual"

/** A step someone does by hand, until something does it for them. */
export interface Manual {
  step: string
  /** Repository path of the runbook, which the build checks exists, or an https URL. */
  runbook: string
}

/** A memory share for one workload class on one host, enforced as a systemd slice. */
export interface Budget {
  /** Hard ceiling (MemoryMax). */
  memory: Size
  /**
   * Throttle point (MemoryHigh). Defaults to 90 % of memory. "none" leaves the class unthrottled:
   * Nix builds share their cgroup with the daemon workers every evaluation talks to, so throttling
   * the builds stalls evaluations too. Below a MemoryHigh run only jobs, units that end by themselves:
   * the NixOS realizer refuses a unit that keeps running there, such as an agent that holds a
   * connection, which the throttle would stall with the jobs.
   */
  high?: Size | "none"
  cpuWeight?: number
  ioWeight?: number
  swap?: Size
  /**
   * What one job or session of the class is planned at; consumers derive their slot counts from it.
   * A consumer may also cap each one there, as T3 does its sessions.
   */
  each?: Size
}

/** Workload classes besides `services`, whose budget is the sum of the services' own, unthrottled. */
export type HostClass = "agents" | "ci" | "builds" | "maintenance"

export interface HostNetwork {
  address?: string
  /** The host accepts public traffic on this network (ports 80 and 443). */
  publicIngress?: boolean
}

export interface Host<N extends string = string> {
  platform: Platform
  system: System
  /** External that hosts the machine, if any. */
  provider?: string
  /** Which repository builds and deploys the host while hosts move over. Defaults to infra. */
  deployedBy?: "infra" | "fleet"
  power: Power
  /**
   * Domain below which this host's routes get their names, e.g. "host-a.example.org". On NixOS its
   * Caddy also serves the wildcard `*.<domain>`, whose certificate covers the runtime routes below it.
   */
  domain?: string
  resources: { cpu?: number; memory?: Size; disk?: Size; reserve?: Size }
  networks: Partial<Record<N, HostNetwork>>
  /** The host's sshd. Defaults to port 22. */
  ssh?: { port: number }
  budgets?: Partial<Record<HostClass, Budget>>
  /**
   * One ceiling that the listed classes share, as a parent slice around theirs. Each class keeps
   * its own ceiling inside it, so classes that peak at different times can each have more than
   * their share. The capacity check counts the parent once instead of its members.
   */
  batch?: Omit<Budget, "each"> & { classes: HostClass[] }
  /** What the host itself must still run after a switch, apart from its services' own. */
  health?: Health
  /** State no service owns, such as host keys and home directories. */
  state?: Record<string, State>
  manual?: Manual[]
}

export interface Network {
  kind: "internet" | "overlay" | "lan"
  /** External that provides it, for an overlay. */
  provisionedBy?: string
  manual?: Manual[]
}

export interface External {
  provides: string
  realizer: Realizer
  /** Network the external sits on, when it isn't the internet. */
  network?: string
  manual?: Manual[]
}

/**
 * An HTTPS name the host's Caddy serves. A plain route, a port and a visibility, gets its site from
 * the realizer: every request goes to the port on loopback, from the Tailnet only unless it is
 * public. Every other route's site comes from a module of its own: files (`static`), a site that
 * needs more than a proxy (`custom`), and names a controller makes at runtime.
 */
export interface Route<H extends string = string> {
  /** Local port Caddy proxies to. Omit for static files and for runtime routes. */
  port?: number
  /** Caddy serves files itself. */
  static?: boolean
  visibility: Visibility
  /** Full name, when it isn't `<key>.<host domain>`. A wildcard, `*.<domain>`, holds the certificate
   *  for the runtime routes below it and answers the names none of them serves. */
  fqdn?: string
  /** A controller creates it without a switch (agent-service, placements). */
  runtime?: boolean
  /** Why the site needs more than the realizer's plain proxy, such as sign-in in front or a
   *  redirect. A module of the service writes it instead. */
  custom?: string
  /** The hosts that serve it, when only some of the service's do. */
  hosts?: H[]
}

/** A port a service listens on directly, without Caddy in front (SSH, a TCP API, a builder). */
export type Endpoint =
  | {
      protocol: "tcp" | "udp"
      port: number
      visibility: Visibility
      /** Caddy holds the port instead, over plain HTTP, and passes on only what this says. Its
       *  site is `http://:<port>`, or `http://127.0.0.1:<port>` for a local one. */
      caddy?: string
    }
  /** Reached through the host's own sshd, so it shares the host's SSH port. */
  | { protocol: "ssh"; visibility: Visibility }

/** How often the host's backup takes state, or why it leaves the state out. */
export type Backup = "hourly" | "daily" | { none: string }

/**
 * Something a host keeps, and what it is, which decides how the host's backup takes it. A path may
 * be a restic pattern: `*` within a component, `**` across any number of them.
 */
export type State =
  /** Files and directories, backed up as they are. The default kind. */
  | { kind?: "files"; path: string; backup: Backup }
  /**
   * A SQLite database in WAL mode, which the backup stages as a consistent copy and reads instead of
   * the live file. A pattern stages every database it matches.
   */
  | { kind: "sqlite"; path: string; backup: Backup }
  /** A database in the host's PostgreSQL, which the backup dumps; the cluster's files stay out. */
  | { kind: "postgres"; database: string; backup: Backup }
  /** Kept out of the backup: a program rebuilds a cache on its own, and regenerable state is rebuilt
   *  from elsewhere: clones, dependencies, images, build output. */
  | { kind: "cache" | "regenerable"; path: string }

export type StateKind = NonNullable<State["kind"]>

/**
 * What must hold after a switch, or the host's deploy goes back to the system it ran. Everything
 * else only alerts. The deploy waits up to 3 minutes for all of it, and also for the host to reach
 * its deploy controller again, which needs no declaration; a host without probes has only that.
 */
export interface Health {
  /** systemd units that must be active, by their full names ("caddy.service"). darwin hosts have none. */
  units?: string[]
}

export interface ServiceHealth extends Health {
  /**
   * A path on one of the service's routes that must answer 2xx, asked from the host itself, so the
   * request goes through the host's Caddy.
   */
  http?: string
  /** The key of the route `http` asks, when the service has more than one. */
  route?: string
}

export interface Service<H extends string = string> {
  /** One host, or several: each gets its own instance `<service>@<host>`. */
  host: H | H[]
  description?: string
  /** HTTPS names this host's Caddy serves for the service. */
  routes?: Record<string, Route<H>>
  endpoints?: Record<string, Endpoint>
  state?: Record<string, State>
  /** sops keys the service reads. `{host}` in a name becomes the instance's host; an object limits
   *  a key to some of the service's hosts. */
  secrets?: (string | { name: string; hosts: H[] })[]
  /** What this service connects to: other services by name, or externals as `ext:<name>`.
   *  The direction matters: an agent that dials its controller uses the controller. */
  uses?: string[]
  /** One budget for every instance, or one per host. */
  budget?: Budget | Partial<Record<H, Budget>>
  /** What its instances must show after a switch: one for every instance, or one per host. */
  health?: ServiceHealth | Partial<Record<H, ServiceHealth>>
  realizer?: Realizer
  manual?: Manual[]
}

/** Where a host's Nix inputs come from, so the build can find hosts that need themselves to rebuild. */
export interface Sources {
  /** Service that serves the flake's own inputs. */
  forge: string
  /** Externals or services that can stand in when the forge is down. */
  fallbacks?: string[]
}

export interface FleetInput<H extends string = string> {
  zone: string
  networks: Record<string, Network>
  externals: Record<string, External>
  hosts: Record<H, Host>
  services: Record<string, Service<H>>
  sources?: Sources
  /** Names of the source repositories the fleet's people and agents work in. */
  repositories?: string[]
  /** Where backups go. */
  backup?: { target: string }
  /** People and accounts whose names must never reach the public tree; the leak guard reads them. */
  identities?: string[]
}
