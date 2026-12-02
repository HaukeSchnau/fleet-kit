// node model/secrets-test.ts: the build's secrets findings and copies, the sops files' parser, the creation
// rules, and the repository check against made-up files. Exits 1 on a failure.
import { build } from "./build.ts"
import { checkSecrets, sopsConfig, sopsJson, sopsYaml, type Repository } from "./secrets.ts"
import type { FleetInput, Host, Secrets } from "./types.ts"

const AGE = "age1qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqs3290gq"
const KEY_A = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFYlTVE3S0LPBhs2KFC+ULG/HlrsLvg8CZDhPNsU4dKF"
const linux: Host = { platform: "nixos", system: "x86_64-linux", power: "always-on", resources: {}, networks: {} }
const secrets: Secrets = {
  recipients: { alex: { age: AGE, heldOn: ["a"], purpose: "Alex's key" } },
  files: { main: { path: "s/main.yaml", recipients: ["alex"] }, other: { path: "s/other.yaml", recipients: ["alex"] } },
  default: "main",
  copies: "s/hosts",
}
const fleet = (a: string[], change: Partial<Secrets> = {}, b: Host = linux): FleetInput => ({
  zone: "example.net",
  networks: {},
  externals: {},
  hosts: { a: { ...linux, ssh: { hostKey: KEY_A }, secrets: a }, b },
  services: { app: { host: ["a", "b"], secrets: ["app/{host}"] } },
  secrets: { ...secrets, ...change },
})

let failed = 0
const fail = (message: string) => {
  console.error(message)
  failed++
}
const errors = (input: FleetInput) => build(input).findings.filter((f) => f.severity === "error").map((f) => f.id).sort()
const cases: [string, FleetInput, string[]][] = [
  ["keys in two files, a prefix among them", fleet(["x/y", "other:z/"]), ["secrets:host:b:hostKey"]],
  ["a file the fleet doesn't have", fleet(["nope:x"]), ["secrets:host:a:nope:x", "secrets:host:b:hostKey"]],
  ["a key with an empty segment", fleet(["x//y"]), ["secrets:host:a:x//y", "secrets:host:b:hostKey"]],
  ["a recipient that names nothing", fleet([], { files: { main: { path: "s/main.yaml", recipients: ["bob"] } } }), ["references:secrets:main:recipient:bob", "secrets:host:b:hostKey"]],
  ["a file no one may decrypt", fleet([], { files: { main: { path: "s/main.yaml", recipients: [] } } }), ["secrets:host:b:hostKey", "secrets:secrets:main:recipients"]],
  ["an age key that isn't one", fleet([], { recipients: { alex: { age: "age1short", heldOn: ["a"], purpose: "x" } } }), ["secrets:host:b:hostKey", "secrets:recipient:alex:age"]],
  ["a default that names no file", fleet([], { default: "zzz" }), ["references:secrets:default", "secrets:host:b:hostKey"]],
  ["every reader with a host key", fleet([], {}, { ...linux, ssh: { hostKey: KEY_A } }), []],
]
for (const [name, input, want] of cases) {
  const got = errors(input)
  if (JSON.stringify(got) !== JSON.stringify(want.sort())) fail(`${name}: ${JSON.stringify(got)}, expected ${JSON.stringify(want)}`)
}
const resolved = build(fleet(["x/y", "other:z/", "hosts/{host}/k"]))
const copies = resolved.hosts.a.secretFiles
const wantCopies = {
  main: { path: "s/hosts/a/main.json", keys: ["app/a", "hosts/a/k", "x/y"], recipients: [AGE, KEY_A] },
  other: { path: "s/hosts/a/other.json", keys: ["z/"], recipients: [AGE, KEY_A] },
}
if (JSON.stringify(copies) !== JSON.stringify(wantCopies)) fail(`a's copies are ${JSON.stringify(copies)}, expected ${JSON.stringify(wantCopies)}`)
if (!resolved.edges.some((e) => e.kind === "reads" && e.from === "host:a" && e.to === "secret:x/y")) fail("a reads x/y, but no edge says so")

// sops' YAML: nested maps, a quoted key, a list, an empty map, a comment, and two recipients.
const yaml = `x:
    y: ENC[AES256_GCM,data:a,type:str]
    "q k": ENC[AES256_GCM,data:b,type:str]
    #ENC[AES256_GCM,data:c,type:comment]
list:
    - ENC[AES256_GCM,data:d,type:str]
empty: {}
z:
    deep:
        k: ENC[AES256_GCM,data:e,type:str]
sops:
    age:
        - recipient: ${AGE}
          enc: |
            -----BEGIN AGE ENCRYPTED FILE-----
            x: not a key
            -----END AGE ENCRYPTED FILE-----
        - recipient: ${KEY_A}
          enc: |
            y
    pgp:
        - created_at: "2026-12-01T00:00:00Z"
          enc: |
            z
          fp: 85D77543B3D624B63CEA9E6DBC17301B491B3F21
    mac: ENC[AES256_GCM,data:f,type:str]
`
const parsed = sopsYaml(yaml)
const wantParsed = { keys: ["x/y", "x/q k", "list", "z/deep/k"], recipients: [AGE, KEY_A, "pgp:85D77543B3D624B63CEA9E6DBC17301B491B3F21"] }
if (JSON.stringify(parsed) !== JSON.stringify(wantParsed)) fail(`sopsYaml gave ${JSON.stringify(parsed)}, expected ${JSON.stringify(wantParsed)}`)
// A list at its field's own indentation, as YAML allows.
const flat = sopsYaml(`x: ENC[a]\nsops:\n    age:\n    - recipient: ${AGE}\n      enc: |\n        y\n    pgp:\n    - fp: 85D7\n      enc: |\n        z\n`)
if (JSON.stringify(flat.recipients) !== JSON.stringify([AGE, "pgp:85D7"])) fail(`sopsYaml with flush lists gave ${JSON.stringify(flat.recipients)}`)
const json = (keys: Record<string, unknown>, recipients: string[]) => JSON.stringify({ ...keys, sops: { age: recipients.map((recipient) => ({ recipient, enc: "x" })) } })
const parsedJson = sopsJson(json({ x: { y: "ENC[a]" }, l: ["ENC[b]"] }, [AGE]))
if (JSON.stringify(parsedJson) !== JSON.stringify({ keys: ["x/y", "l"], recipients: [AGE] })) fail(`sopsJson gave ${JSON.stringify(parsedJson)}`)
const hckms = sopsJson(JSON.stringify({ x: "ENC", sops: { age: [{ recipient: AGE }], hckms: [{ key_id: "tr-west-1:k", enc: "x" }] } }))
if (JSON.stringify(hckms.recipients) !== JSON.stringify([AGE, "hckms:tr-west-1:k"])) fail(`sopsJson with Huawei's KMS gave ${JSON.stringify(hckms.recipients)}`)

// The creation rules, below the configuration's directory.
const rules = sopsConfig(build(fleet(["x/y"], { files: { main: { path: "s/main.yaml", recipients: ["alex"] } } }, { ...linux, ssh: { hostKey: KEY_A } })), "s", "# made up\n")
const wantRules = `# made up
creation_rules:
  - path_regex: "^hosts/a/main\\\\.json$"
    key_groups:
      - age:
          - "${AGE}"
          - "${KEY_A}"
  - path_regex: "^hosts/b/main\\\\.json$"
    key_groups:
      - age:
          - "${AGE}"
          - "${KEY_A}"
  - path_regex: "^main\\\\.yaml$"
    key_groups:
      - age:
          - "${AGE}"
`
if (rules !== wantRules) fail(`sopsConfig gave\n${rules}expected\n${wantRules}`)

// The repository check: a repository that matches, then one change each.
const good = build(fleet(["x/", "other:z"], {}, { ...linux, ssh: { hostKey: KEY_A } }))
const master = `app:\n    a: ENC[x]\n    b: ENC[x]\nx:\n    k: ENC[x]\nunread: ENC[x]\nsops:\n    age:\n        - recipient: ${AGE}\n`
const other = `z: ENC[x]\nsops:\n    age:\n        - recipient: ${AGE}\n`
const files: Record<string, string> = {
  "s/main.yaml": master,
  "s/other.yaml": other,
  "s/hosts/a/main.json": json({ app: { a: "ENC" }, x: { k: "ENC" } }, [AGE, KEY_A]),
  "s/hosts/a/other.json": json({ z: "ENC" }, [AGE, KEY_A]),
  "s/hosts/b/main.json": json({ app: { b: "ENC" } }, [AGE, KEY_A]),
}
const sourcesOf = (all: Record<string, string | undefined>) =>
  JSON.stringify({
    files: { main: `#${all["s/main.yaml"]}`, other: `#${all["s/other.yaml"]}` },
    copies: Object.fromEntries(Object.entries(all).filter(([p, t]) => p.startsWith("s/hosts/") && t !== undefined).map(([p, t]) => [p, `#${t}`])),
  })
files["s/hosts/sources.json"] = sourcesOf(files)
const repo = (change: Record<string, string | undefined>): Repository => {
  const all = { ...files, ...change }
  return {
    read: (p) => all[p],
    list: (dir) => Object.keys(all).filter((p) => p.startsWith(`${dir}/`) && all[p] !== undefined),
    digest: (p) => `#${all[p]}`,
  }
}
const checked = checkSecrets(good, repo({}))
if (checked.problems.length || JSON.stringify(checked.unread) !== JSON.stringify(["main:unread"]))
  fail(`a matching repository: ${JSON.stringify(checked)}`)
const repoCases: [string, Record<string, string | undefined>, string][] = [
  ["a file encrypted to someone else", { "s/other.yaml": other.replace(AGE, KEY_A) }, "s/other.yaml is encrypted to"],
  ["a copy with a key the host doesn't read", { "s/hosts/b/main.json": json({ app: { b: "ENC", a: "ENC" } }, [AGE, KEY_A]) }, "holds app/a, which b doesn't read"],
  ["a copy without a key the host reads", { "s/hosts/a/main.json": json({ app: { a: "ENC" } }, [AGE, KEY_A]) }, "lacks x/k, which a reads"],
  ["a copy encrypted to another host", { "s/hosts/a/other.json": json({ z: "ENC" }, [AGE]) }, "s/hosts/a/other.json is encrypted to"],
  ["a file changed since its copies", { "s/main.yaml": `${master}# changed\n` }, "s/main.yaml changed since the copies were made"],
  ["a copy no host reads", { "s/hosts/c/main.json": json({}, [AGE]) }, "s/hosts/c/main.json is a copy no host reads"],
  ["a copy missing", { "s/hosts/b/main.json": undefined }, "s/hosts/b/main.json doesn't exist"],
  ["a key the file lacks", { "s/main.yaml": master.replace("    b: ENC[x]\n", ""), "s/hosts/sources.json": sourcesOf({ ...files, "s/main.yaml": master.replace("    b: ENC[x]\n", "") }) }, "b reads app/b, which s/main.yaml doesn't have"],
  ["a copy that isn't the sync's", { "s/hosts/a/other.json": json({ z: "ENC[older]" }, [AGE, KEY_A]) }, "s/hosts/a/other.json isn't the copy the sync made"],
  ["a copy also encrypted to a PGP key", { "s/hosts/a/other.json": JSON.stringify({ z: "ENC", sops: { age: [AGE, KEY_A].map((recipient) => ({ recipient })), pgp: [{ fp: "85D7", enc: "x" }] } }) }, "encrypted to " + AGE + ", " + KEY_A + ", pgp:85D7"],
]
for (const [name, change, want] of repoCases) {
  const { problems } = checkSecrets(good, repo(change))
  if (!problems.some((p) => p.includes(want))) fail(`${name}: ${JSON.stringify(problems)}, expected one with "${want}"`)
}

if (failed) process.exit(1)
console.log(`${cases.length + 1} build, 5 file, 1 rule and ${repoCases.length + 1} repository cases pass`)
