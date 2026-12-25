# fleet-kit

A fleet of machines written down as a TypeScript model: hosts, networks, services, routes, state,
secrets and memory budgets as plain data. The build resolves the model into one `fleet.json`, runs
checks on it, and draws it. Nix reads `fleet.json` and never runs TypeScript.

The checks find what goes wrong in a fleet before a host does. A route can name a port that another
service already holds. Memory floors can add up to more than the host has. A service can depend on
a machine that sleeps, or the forge can be needed to rebuild its own host.

`example/` is a made-up fleet of four hosts that this repository's checks build.

## Commands

```sh
nix develop                                          # bun, tsrs, d2
bun example/build.ts                                # write example/fleet.json, print findings
bun example/build.ts --check                        # fail when fleet.json is stale or has an error
bun generators/diagrams.ts example/fleet.json out   # every view as D2
bun generators/follow-up-map.ts example/fleet.json map.json   # the map work items point at
nix build .#diagrams                                 # the example's views as D2 and SVG
nix build .#explorer                                 # the explorer with the example, ready to serve
nix flake check                                      # types, the example, diagrams, explorer, realizers, modules
```

Bun runs the TypeScript directly. The model has no npm dependencies. The type checker is tsrs, which
`package.json` pins as its only devDependency; `tsrs.nix` builds it from the npm package that `bun.lock`
records.

## Layout

| Path | Holds |
| --- | --- |
| `model/types.ts` | What a fleet's author writes |
| `model/resolved.ts` | `fleet.json`, what the build writes |
| `model/build.ts` | The build and its checks |
| `model/secrets.ts` | The creation rules sops encrypts the secrets with, and the check of the secrets files and the hosts' copies against `fleet.json` |
| `generators/` | Views of the resolved fleet, their D2, and a map of hosts, services, externals and repositories that work items can point at |
| `explorer/` | A static page that renders every view of a `fleet.json` and simulates failures |
| `realizers/model.nix` | A NixOS and nix-darwin module that gives each host its entry of `fleet.json` |
| `realizers/nixos/` | NixOS modules that realize a host's entry: its workload classes as systemd slices with protected floors, ceilings where a class declares one, and OOM scores, its VMs' admission, its backup, its SSH, its Nix, its secrets, and the check of its deploy probes; `routes.nix`, imported on its own, its plain routes as Caddy sites and the check of its Caddy sites |
| `realizers/darwin/` | nix-darwin modules that realize a Mac's entry where a host turns them on: its SSH, its Nix, its secrets and how it joins the tailnet, with the checks its activation runs; elsewhere they only compare the Mac with its entry |
| `realizers/ssh-check.nix` | The SSH check both of them use; NixOS hosts also run `realizers/sshd-check.py` while they build, and realized Macs at the end of their activation |
| `realizers/nix-check.nix` | The Nix check both of them use; NixOS hosts also run `realizers/nixos/nix-conf-check.py` while they build |
| `realizers/secrets-check.nix` | The secrets check both of them use |
| `example/` | A made-up fleet: `hosts.ts`, `fleet.ts`, a folder per service, and its `fleet.json` |
| `modules/` | Nix modules that don't read `fleet.json`: `homeManagerModules.workspaceRepos`, which keeps a user's checkouts in step with an inventory, `darwinModules.wireguardProfiles`, WireGuard profiles a Mac brings up by name, and `nixosModules.vdoRoot`, a disk laid out as an ESP and a VDO-backed XFS root (`modules/README.md`) |

## Writing a fleet

Copy `example/`. `hosts.ts` declares the hosts, and its keys become the `HostName` type, so a
service that names a host that doesn't exist fails to type-check. Each service is a folder with a
`service.ts`, and `build.ts` finds them. A service's `uses` names what it connects to, in the
direction of the connection: the instance on its own host if there is one, else every instance, and
with `<service>@*` every instance but its own. What it checks on other hosts from outside over the tailnet, a
port it connects to or a ping, is in `monitors`. Its `secrets` name keys and never hold values.

Each piece of `state` says what it is, and that decides how the host's backup takes it. `files`
are read as they are, a `sqlite` database is staged as a consistent copy, a `postgres` database is
dumped, and a `cache` or `regenerable` state stays out. The NixOS realizer fills a host's restic job
(`fleetModel.backup.job`) from that. Before each backup it also looks for live SQLite and DuckDB
files the job would read that nothing declares, leaves them out, and counts them in
`restic_backup_undeclared_databases`.

A host's and a service's `health` say what must hold after a switch, or the host's deploy goes back to
the system it ran: systemd units that must be active, and one of the service's routes, which must
answer 2xx when the host asks it through its own Caddy. The build gathers them per host into
`fleet.json` (`hosts.<host>.health`) for the deploy to read. Its `health` check finds a route that
doesn't exist or that only appears at runtime, units on a darwin host, and a unit probed twice, and
the NixOS realizer refuses a host whose probes name a unit it doesn't have.

A service's `routes` are the HTTPS names a host's Caddy serves for it. A plain route, a `port` and a
`visibility`, needs nothing else: the NixOS realizer writes its site, which passes each request to
the port on loopback, from the Tailnet only unless the route is public. The realizer also writes a
`redirect` to another origin, a `static` route's files from its `root` (listed with `browse`), and a
wildcard, `*.<name>`, which holds the certificate for the runtime routes below it and answers 404;
each host's Caddy also serves the wildcard of its own `domain`. A route with `signIn: "proxy"` goes
behind the fleet's sign-in proxy, which the fleet's own adapter puts in front of its port. A route
that needs more says why in `custom`, and a module of the service writes its site; so does a
`static` one without a `root`. A route whose `/` doesn't show that it works names the path that does
in `health`, with the status codes that count when a healthy answer is an error, such as 401; the
deploy above and the fleet's monitors ask that path. A `runtime` route is made by a controller
without a switch. An
endpoint whose port Caddy holds in the service's place says what Caddy passes on in `caddy`. The
realizer takes the `tls` block of the wildcards' sites from `fleetModel.routes.tls`. The realizer refuses a host
whose Caddy serves a site nothing declares, or misses one that is declared. It writes the sites into
`fleet.services.caddy.virtualHosts`, the host contract of the Projects SDK, and reads them back from
there and from `fleet.services.caddy.rawSites`. So `realizers/nixos` leaves it out, and a host with
that contract imports `realizers/nixos/routes.nix` itself.

Who logs in where over SSH is data too. The fleet's `keys` name the public keys and the hosts that
hold their private halves. A host's `logins`, and a service's on each of its hosts, are the accounts
sshd lets in, each with the keys that may log in as it: only from some hosts' addresses (`from`), or
running one command whatever the client asks (`command`). A login that `dials` reaches every host by
its names, as the account of its own name there. A host's `ssh` gives its port, the ed25519 key every
host pins, what clients dial and the aliases they use. The build resolves every host's view of the
others into `fleet.json` (`hosts.<host>.ssh`), and its `ssh` check finds keys that log in from hosts
that don't hold them, aliases that name two hosts, and a host that dials another as an account no key
it holds logs in as. `passwords` and `homeKeys` are errors, for an sshd that lets passwords in or
reads `~/.ssh/authorized_keys`, which no switch writes or sees.

Where `fleetModel.ssh.realize` is on, the NixOS realizer makes sshd let in only those accounts, writes
their keys, opens sshd's port on the tailnet, and on every interface for a host with `ssh.lan`, pins
every host's key and every SSH server a service runs (a TCP endpoint's `hostKey`, for its `names`) in
`/etc/ssh/ssh_known_hosts`, and puts each host's names into `/etc/ssh/ssh_config` for the accounts
that dial. A key with a forced command runs the program the module that makes its account gives in
`fleetModel.ssh.programs`, by the name the model uses. On every host that declares logins, realized or
not, the check refuses SSH that differs from the model. While the host evaluates: an account with
keys that nothing declares or other keys than declared, a build machine or another client that dials
a fleet host at an address or port the model doesn't give it, and a key pinned for a fleet host other
than the model's. While the system builds, `realizers/sshd-check.py` asks sshd itself
(`sshd -T -C user=…,addr=…`) what it does for each declared account from each address it may come
from, Match blocks applied: its port, AllowUsers and other limits, passwords, keys from home
directories, the command it forces, and that every other way in (empty passwords, host-based, GSSAPI,
Kerberos, user CA keys, principals) is off. It also refuses lines in sshd_config that no probe sees:
an Include, who may log in set in any Match block, and how a login authenticates or what it runs set
in a Match block other than `Match All` or `Match User` with declared accounts. A Mac's sshd also
reads macOS's own sshd_config, which no switch writes, so where `realizers/darwin/ssh.nix` realizes a
Mac, writing its settings first into the file of nix-darwin's that macOS's sshd_config reads, the end
of every activation runs the same script against the Mac's real files, following their Includes, and
compares the keys the AuthorizedKeysCommand gives each account. It fails the activation, so a deploy that goes back
on failure goes back. On a Mac it doesn't realize, it reads what nix-darwin's sshd settings grant while
it evaluates, so a fleet whose Macs keep their own SSH configuration still sees the whole mesh. A
host's own modules add what its clients dial and pin elsewhere, such as a user's `~/.ssh/config`, to
`fleetModel.ssh.observed`.

How each host's Nix gets and builds things is data as well. The fleet's `caches` name the binary
caches with the key each signs with, and the service that serves a cache the fleet runs itself. A
host's `nix` lists the caches it substitutes from, in order, and Nix trusts their keys and no other.
It also gives the accounts its daemon trusts, how many builds it runs at once and with how many cores,
whether they run in Nix's sandbox, the free space below which Nix collects garbage while it builds,
what the scheduled collection keeps, and the features its builds may require. Its `builders` are the
machines it sends builds to: a fleet host, for some systems and features, as an account with a key.
Its `publishes` names the cache it signs its builds for and copies them into, and with `onBuild` a hook
after every build queues the build for that cache, so no collection on the host loses a build the cache
doesn't have yet. The build's `nix` check finds a builder that doesn't build the systems or features it
is sent, an account that doesn't log in there or that its Nix doesn't trust, a key the client doesn't
hold, a cache that nothing serves being published into or that names no login to publish as, a
publisher's `sshKey` it doesn't hold, and, as an error, a builder that isn't a fleet host. A cache's
`publish.login` takes the `sshKey` of each host that publishes into it, running `publish.command
<host>` (with `fromPublisher`, only from that host's addresses), and no other key, so dropping a host's
`publishes` also takes away its way in. Nix asks the substituters by the
priority each cache announces, their order breaking ties, and sends a build to the builder with the
least load for its speed.

Where `fleetModel.nix.realize` is on, the NixOS and nix-darwin realizers set all of that in place of their own
defaults; where builds log in with a key, `fleetModel.nix.keyFiles` says where the host keeps it,
`fleetModel.nix.signingKeyFile` where its signing key is, and `fleetModel.nix.postBuildHook` the program
that queues every build where the model says `onBuild`. When the scheduled collection runs stays the
host's. On every host that declares `nix`, realized or not and on a Mac too, the check refuses a Nix
that differs while the host evaluates: a substituter or trusted key the model doesn't declare, other
trusted users or limits, a build machine other than the model's builders, and a host that signs its
builds, runs a hook after each other than the one that queues them, or publishes into a cache other
than the model says. It refuses raw
`nix.conf` lines (`nix.extraOptions`) and a `builders` setting, which it can't follow. On NixOS, and
on a Mac it realizes, the system's build also runs `realizers/nixos/nix-conf-check.py`, which asks Nix (`nix config show`) what
the generated `nix.conf` and machines file amount to and fails on what differs. What a host's modules
publish outside Nix's options, such as a command that copies builds into a cache, they add to
`fleetModel.nix.observed.publishes`.

Which secrets each host gets is data too. The fleet's `secrets` names the sops files people edit, each
with the age keys that may decrypt all of it (`recipients`), and the file a key without a file's name
is in (`default`). A host's `secrets`, and a service's on each of its hosts, name the keys it reads:
`<key>`, or `<file>:<key>` in another file, where a key that ends in `/` stands for every key below
it, such as the keys a grant lets a service read. The build gives each host that reads secrets a copy
of each file it reads from (`hosts.<host>.secretFiles`), `<copies>/<host>/<file>.json`, holding only
those keys and encrypted to the file's recipients and the host's SSH host key, which sops takes as an
age recipient; so no other host's host key decrypts it, while the file's recipients still decrypt every
copy. `model/secrets.ts` writes the creation rules sops
encrypts the files and copies with, and checks the repository: each file's recipients and each copy's
keys and recipients against `fleet.json`, a key a host reads that its file lacks, and, by each file's
SHA-256 in `<copies>/sources.json`, a file that changed since its copies were made. Making the copies
takes a key that decrypts the files, so it is the fleet's own tool's job (`example/build.ts` checks
the example's made-up files).

Where `fleetModel.secrets.realize` is on, the NixOS and nix-darwin realizers point sops-nix at the
host's copies and have it decrypt with the host's SSH host key alone (`sops.age.sshKeyFile`); a module that names a
secrets file itself takes it from `fleetModel.secrets.sopsFiles`. On every host, realized or not and
on a Mac too, the check refuses a host whose sops-nix secrets (and the templates that use them) read a
key the model doesn't give it, or read from a file that is neither one of the fleet's nor the host's
copy. What a host's modules decrypt outside sops-nix, such as a key a service decrypts at runtime or a
grant's prefix, they add to `fleetModel.secrets.observed`.

The build reports findings as errors and warnings. Its `accepted` option takes the ids of errors
you know about and accept for now, each with a reason.

## Snapshots

This repository is published from a private one, whose CI writes each commit here as one snapshot
of this tree. `CHANGELOG.md` lists what each snapshot changed. Only that CI pushes here, so a pull
request here can't be merged; open an issue instead.

## License

MIT, see `LICENSE`.
