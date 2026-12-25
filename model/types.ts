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

/** A service's memory on one host: its units' own limits, which its slice sums up. */
export interface Budget {
  /** Hard ceiling (MemoryMax). */
  memory: Size
  /**
   * Throttle point (MemoryHigh). Defaults to 90 % of memory. "none" leaves the service unthrottled.
   * Below a MemoryHigh run only jobs, units that end by themselves: the NixOS realizer refuses a unit
   * that keeps running below one, which the throttle would stall with the jobs.
   */
  high?: Size | "none"
  cpuWeight?: number
  ioWeight?: number
  swap?: Size
}

/**
 * One workload class on one host: memory the kernel doesn't reclaim from it while other work holds more
 * than its own floor (MemoryLow), sized so one or two of its units always run. Above its floor the class
 * takes what is free, and nothing caps it: the work that starts its units, such as a CI agent or T3's
 * placement, starts one only while the host has room for it. When the host runs out anyway, the kernel
 * kills by class (the NixOS realizer's OOM scores).
 */
export interface ClassBudget {
  /** Protected memory (MemoryLow). "0G" for a class that should take nothing from the others while idle, such as VMs. */
  floor: Size
  /**
   * What the class's units hold together at most (MemoryMax), for a class whose units hold memory the
   * kernel can't reclaim, such as VMs that lock their guest's RAM, or whose units nothing admits, such as
   * the builds other hosts send. The ceiling caps rather than reserves; above it the kernel kills inside
   * the class.
   */
  ceiling?: Size
  /** What the class's units hold in swap together at most (MemorySwapMax), so a ceiling doesn't move them into swap. */
  swap?: Size
  /** What one unit is planned at, for consumers that admit units by memory, such as a CI job without a measured peak. Caps nothing. */
  each?: Size
  /** How many units run at once at most, for consumers that count them, such as a CI agent's slots. Memory admits them; this bounds their CPU. */
  slots?: number
  cpuWeight?: number
  ioWeight?: number
}

/** Workload classes besides `services`, whose slice sums the services' own budgets. */
export type HostClass = "agents" | "ci" | "builds" | "maintenance" | "vms" | "devices"

export interface HostNetwork {
  address?: string
  /** Its IPv6 address on the network, when it has one beside `address`. */
  address6?: string
  /** The host accepts public traffic on this network (ports 80 and 443). */
  publicIngress?: boolean
}

/** A public SSH key. Its private half stays on the hosts that hold it. */
export interface Key<H extends string = string> {
  /** As authorized_keys has it: the type, the key, and a comment if it has one. */
  publicKey: string
  /** The hosts that hold the private half. */
  heldOn: H[]
  /** What holds it, and what for. */
  purpose: string
}

/** A key, by its name in the fleet's `keys`, that may log in as an account. */
export type Grant<H extends string = string> =
  | string
  | {
      key: string
      /** Only from these hosts, at their addresses on the networks they share with the account's host. */
      from?: H[]
      /**
       * What the key runs whatever the client asks: the program by name and its arguments, with sshd's
       * other features off (`restrict`). The module that makes the account writes such a key, since it
       * knows the program's path; the realizer writes every other key.
       */
      command?: string
    }

/** An account that logs in over SSH. */
export interface Login<H extends string = string> {
  /** Who logs in as it, and what for. */
  purpose: string
  keys: Grant<H>[]
  /** What sshd runs for every session of the account, whatever the client asks: the program by name and its
   *  arguments. The module that makes the account sets it. */
  command?: string
  /** The account dials the fleet's hosts by their names (`ssh <host>`), as the account of its own name there. */
  dials?: boolean
}

/** The host's sshd, and how clients reach it. */
export interface HostSsh {
  /** Defaults to 22. */
  port?: number
  /** Its ed25519 host key, "ssh-ed25519 AAAA…" without a comment, which every fleet host pins. */
  hostKey?: string
  /** What clients dial when it isn't the host's Tailnet address: a name, or an address on another network. */
  address?: string
  /** Names `ssh <name>` reaches it by, beside the host's own. */
  aliases?: string[]
  /** Clients forward their SSH agent to it, so that a session there can use their keys. */
  forwardAgent?: boolean
  /** sshd lets passwords in, keyboard-interactive ones too, which the build refuses. */
  passwords?: boolean
  /** sshd also takes keys from `~/.ssh/authorized_keys`, which no switch writes or sees, so the build refuses it. */
  homeKeys?: boolean
  /** sshd answers on every network the host is on, not only the tailnet, so it stays reachable while the
   *  tailnet is down. */
  lan?: boolean
}

/** A binary cache that hosts substitute from. */
export interface Cache {
  url: string
  /** The key it signs what it serves with, as trusted-public-keys has it: "<name>:<base64>". */
  key: string
  /** What it holds, and who fills it. */
  purpose: string
  /** The fleet's service that serves it, when the fleet runs it. Only such a cache takes what hosts publish. */
  service?: string
  /**
   * How hosts publish into it: they log in to its service's host as `login`, a login of the service whose
   * keys the model gives it, one per host that publishes into the cache, each running `command <host>`, and
   * with `fromPublisher` only from that host's addresses. Dropping a host's `publishes` takes away its way
   * in with its key.
   */
  publish?: { login: string; command: string; fromPublisher?: boolean }
}

/** A machine a host sends builds to over SSH. */
export interface Builder<H extends string = string> {
  /** A fleet host. */
  host?: H
  /**
   * What the client dials. For a fleet host, one of the addresses it answers on, when it isn't the one
   * its clients dial; without `host`, an outside machine, which the build refuses.
   */
  address?: string
  /** What it builds for this host, such as "x86_64-linux". */
  systems: string[]
  /** Builds it takes from this host at once. */
  maxJobs: number
  /** Nix prefers faster builders; defaults to 1. */
  speedFactor?: number
  /** The features of the builder's (`HostNix.features`) this host may send builds for. */
  features?: string[]
  /** The account the build logs in as, which must log in there with `key` and be a trusted user. */
  user: string
  /** The key it logs in with, by its name in the fleet's keys, which this host must hold. */
  key: string
  /** What the builder runs instead of nix-daemon, such as a wrapper that admits each build: a path there. */
  program?: string
  /**
   * Seconds the client waits for the builder to answer before it builds elsewhere, for a builder that may
   * be asleep or away where the client's connection doesn't wake it. Without it the system's TCP timeout
   * holds each build that tries the builder, 75 s on macOS.
   */
  connectTimeout?: number
}

/** How a host's Nix gets and builds things. */
export interface HostNix<H extends string = string> {
  /**
   * The caches it substitutes from, by name, as nix.conf lists them: Nix asks them by the priority each
   * cache announces, this order breaking ties. Nix trusts their keys and no other.
   */
  substituters: string[]
  /** Accounts the daemon trusts: they may change any setting and add unsigned paths. */
  trustedUsers: string[]
  /** Derivations it builds at once; "auto", the default, is one per core. 0 sends every build to its builders. */
  maxJobs?: number | "auto"
  /** Cores each build may use; 0, the default, is every core. */
  cores?: number
  /**
   * Its builds may lock memory, as a NixOS test's VMs do to keep theirs out of swap. Nothing swaps or
   * reclaims locked memory: the builds class's ceiling, where it has one, and its OOM score bound it.
   * Without it, a build may lock the kernel's default of 8 MiB. NixOS only.
   */
  lockMemory?: boolean
  /** Builds run in Nix's sandbox. Defaults to true on NixOS and false on darwin. */
  sandbox?: boolean
  /** Below this much free space Nix collects garbage while it builds, until `maxFree` is free. Without it, it doesn't. */
  minFree?: Size
  maxFree?: Size
  /** The store's scheduled collection, which deletes the profiles' generations older than `keep` ("3d"). Without it, none runs. */
  gc?: { keep: string }
  /** The features its builds may require (system-features), which its clients may send builds for.
   *  Without it, the platform's defaults hold, and nothing may send it builds. */
  features?: string[]
  /** Machines it sends builds to, as its machines file lists them. Nix picks among those that build a
   *  derivation by their load and speedFactor. */
  builders?: Builder<H>[]
  /**
   * The cache it publishes its builds into, by name, the key it signs them with ("<name>:<base64>"), and
   * `sshKey`, the fleet key it holds and logs in to the cache with: the cache's `publish.login` takes it.
   * `onBuild`: a hook after every build queues the build for the cache, so no collection on the host loses
   * a build the cache doesn't have yet. Without it, the host's jobs publish what they choose.
   */
  publishes?: { cache: string; key: string; sshKey: string; onBuild?: boolean }
}

/**
 * A sops key a host or service reads: `<key>` in the fleet's default secrets file, or `<file>:<key>` in
 * another one. A key that ends in `/` stands for every key below it, such as the keys a grant may read.
 */
export type SecretRef = string

/** An age key that may decrypt every key of the secrets files that name it. */
export interface Recipient<H extends string = string> {
  /** "age1…". */
  age: string
  /** The hosts that hold the private half. */
  heldOn: H[]
  purpose: string
}

/** A sops file the fleet's secrets live in, which people edit. Hosts read copies of it, never the file. */
export interface SecretsFile {
  /** Repository path. */
  path: string
  /** Who may decrypt every key in it, by name in `recipients`. The copies are encrypted to them too. */
  recipients: string[]
}

/**
 * Where the fleet's secrets live and who may decrypt them. Each host that reads secrets gets a copy of
 * each file it reads from, `<copies>/<host>/<file>.json`, with only the keys it and its services
 * declare, encrypted to the file's recipients and to the host's SSH host key.
 */
export interface Secrets<H extends string = string> {
  recipients: Record<string, Recipient<H>>
  files: Record<string, SecretsFile>
  /** The file a reference without `<file>:` names. */
  default: string
  /** Repository directory of the hosts' copies. */
  copies: string
}

/**
 * How a host joins the network Tailscale provisions (the one called tailnet), and what it asks for there.
 * A host with tags belongs to them; one without is a person's device, signed in as its owner.
 */
export interface HostTailscale {
  /** Tags it joins with, such as "tag:server"; the tailnet's owners own them. */
  tags?: string[]
  /** The login an untagged host is signed in as, one of the tailnet's owners. */
  owner?: string
  /** Its MagicDNS name, when it isn't the host's name. */
  name?: string
  /** It takes the tailnet's DNS settings, MagicDNS among them (--accept-dns). Defaults to true. */
  acceptDns?: boolean
  /** It routes to the subnets other nodes advertise (--accept-routes). Defaults to false. */
  acceptRoutes?: boolean
  /**
   * It runs Tailscale's app, which someone installs by hand, instead of the client its system's
   * configuration runs (NixOS's or nix-darwin's tailscaled). Only a Mac has the app.
   */
  app?: boolean
  /**
   * The device's ID, for a host someone signed in by hand: the tailnet's policy stack gives it its tags
   * and turns its key expiry off. Without it, a tagged host joins with a single-use key its install mints,
   * which carries its tags.
   */
  deviceId?: string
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
  /** How it joins the tailnet; every host on a network Tailscale provisions declares it. */
  tailscale?: HostTailscale
  ssh?: HostSsh
  /** Accounts that log in over SSH, besides the ones its services declare. */
  logins?: Record<string, Login>
  nix?: HostNix
  budgets?: Partial<Record<HostClass, ClassBudget>>
  /**
   * A parent slice around the listed classes' slices. Its floor is theirs together, since a parent's
   * MemoryLow must cover its children's for their protection to hold.
   */
  batch?: { classes: HostClass[] }
  /** What the host itself must still run after a switch, apart from its services' own. */
  health?: Health
  /** State no service owns, such as host keys and home directories. */
  state?: Record<string, State>
  /** sops keys the host itself reads, beside its services': its accounts', its backup's, its users' homes'. */
  secrets?: SecretRef[]
  manual?: Manual[]
}

export interface Network {
  kind: "internet" | "overlay" | "lan"
  /** External that provides it, for an overlay. */
  provisionedBy?: string
  /** For the overlay called tailnet, when Tailscale provisions it: what its policy follows from. */
  tailscale?: Tailnet
  manual?: Manual[]
}

/**
 * A tailnet, and what the fleet's part of its policy follows from: its tagOwners, and its tests, one
 * for each connection the fleet relies on over it, which Tailscale runs whenever the policy changes.
 */
export interface Tailnet {
  /** Its MagicDNS suffix, such as "example.ts.net"; a host's MagicDNS name is `<name>.<domain>`. */
  domain: string
  /** Logins that own the hosts' tags, and whose own devices reach every route on the tailnet. */
  owners: string[]
  /**
   * The coordination server its hosts log in to (`tailscale up --login-server`), when it isn't
   * Tailscale's: "https://<name>[:<port>]". It is a Headscale, which gives a host that joins with a key
   * the key's tags and refuses a join that asks for tags too. The darwin realizer's activation still
   * expects Tailscale's.
   */
  controlUrl?: string
}

export interface External {
  provides: string
  realizer: Realizer
  /** Network the external sits on, when it isn't the internet. */
  network?: string
  manual?: Manual[]
}

/**
 * An HTTPS name the host's Caddy serves. The realizer writes the site of a plain route, a port and a
 * visibility: every request goes to the port on loopback, from the Tailnet only unless it is public. It
 * also writes a route that signs in first (`signIn`), a redirect (`redirect`), files from a directory
 * (`static` with `root`), and a wildcard, which answers 404 for the names nothing serves below it. Every
 * other route's site comes from a module of its own: files with handlers of their own (`static`), a
 * site that needs more than that (`custom`), and names a controller makes at runtime.
 */
export interface Route<H extends string = string> {
  /** Local port Caddy proxies to. Omit for static files, redirects, wildcards and runtime routes. */
  port?: number
  /** Caddy serves files itself. */
  static?: boolean
  /** The directory a static route serves as it is; without it, a module of the service writes the site. */
  root?: string
  /** A static route with a root also lists its directories. */
  browse?: boolean
  /** The fleet's sign-in proxy lets only signed-in requests through to the port (forward auth). */
  signIn?: "proxy"
  /** Every request goes to this origin, `https://<name>`, with its path, for good (308). */
  redirect?: string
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
  /** How it shows that it works, when `/` doesn't: monitors ask this, and so does a deploy that waits
   *  for the route (ServiceHealth.route). A runtime route's controller knows it instead. */
  health?: RouteHealth
}

export interface RouteHealth {
  /** The path to ask, from its first slash. */
  path: string
  /** The only status codes that count, when the healthy answer is an error, such as 401 from a path that
   *  asks for a sign-in. */
  status?: number[]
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
      /** An SSH server of the service's own, not the host's sshd: its host key, "<type> <key>" without a
       *  comment, which every fleet host pins for `names`. */
      hostKey?: string
      /** The names clients dial the SSH server by. */
      names?: string[]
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
   * The key of a route of the service whose health path, or `/`, must answer 2xx, asked from the host
   * itself, so the request goes through the host's Caddy.
   */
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
  /** sops keys the service reads (SecretRef). `{host}` in a name becomes the instance's host; an object
   *  limits a key to some of the service's hosts. */
  secrets?: (SecretRef | { name: SecretRef; hosts: H[] })[]
  /** What this service connects to: other services by name, or externals as `ext:<name>`. A name means the
   *  instance on the same host if there is one, else every instance; `<name>@*` means every instance but its
   *  own, as for a controller that drives each host's. The direction matters: an agent that dials its
   *  controller uses the controller. */
  uses?: string[]
  /** Hosts each instance checks from outside over the tailnet, as a monitor does, beside what it uses: the
   *  TCP ports it connects to on their Tailnet addresses, or "icmp" for a ping. */
  monitors?: Partial<Record<H, (number | "icmp")[]>>
  /** One budget for every instance, or one per host. */
  budget?: Budget | Partial<Record<H, Budget>>
  /** What its instances must show after a switch: one for every instance, or one per host. */
  health?: ServiceHealth | Partial<Record<H, ServiceHealth>>
  /** Accounts on each of its hosts that log in over SSH for it. */
  logins?: Record<string, Login<H>>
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
  /** SSH keys that log in somewhere, by name. */
  keys?: Record<string, Key<H>>
  /** Binary caches hosts substitute from or publish into, by name. */
  caches?: Record<string, Cache>
  /** Where the secrets hosts and services read live. Without it, their `secrets` are names only. */
  secrets?: Secrets<H>
  /** People and accounts whose names must never reach the public tree; the leak guard reads them. */
  identities?: string[]
}
