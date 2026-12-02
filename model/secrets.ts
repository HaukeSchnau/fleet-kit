// The repository's side of the fleet's secrets: what a sops file holds and whom it is encrypted to, the
// creation rules sops encrypts the files and the hosts' copies with, and whether the copies hold exactly
// what fleet.json gives each host. Nothing here decrypts: a sops file keeps its key names and recipients
// in plain text.

import type { ResolvedFleet } from "./resolved.ts"

export interface SopsFile {
  /** Key paths, slash-joined, of every value in the file. */
  keys: string[]
  /**
   * Who may decrypt it: its age recipients as sops writes them, "age1…" or "ssh-ed25519 AAAA…", and any
   * other kind of key sops knows as "<kind>:<its id>", such as "pgp:<fingerprint>", or "key_groups" for
   * more than one group.
   */
  recipients: string[]
}

/** The kinds of key sops encrypts a file's data key to besides age, as its metadata names them. */
const otherKeys = ["pgp", "kms", "gcp_kms", "hckms", "azure_kv", "hc_vault", "key_groups"]
/** The field that names such a key. */
const keyIds = ["fp", "arn", "resource_id", "key_id", "vault_url", "vault_address"]

/**
 * Reads a sops YAML file as sops writes it: a map per indentation level, one encrypted value per line,
 * and the metadata under `sops`. Lists count as one value.
 */
export function sopsYaml(text: string): SopsFile {
  const keys: string[] = []
  const recipients: string[] = []
  const stack: { indent: number; name: string }[] = []
  let inSops = false
  // Within `sops`: the indentation of its fields, and the field the current line is in.
  let field = { indent: -1, name: "" }
  for (const [n, line] of text.split("\n").entries()) {
    if (!line.trim() || /^\s*#/.test(line)) continue
    const indent = line.length - line.trimStart().length
    if (indent === 0) inSops = line.startsWith("sops:")
    if (inSops) {
      if (indent === 0) continue
      // A list may sit at its field's own indentation.
      const listed = line.trimStart().startsWith("- ")
      if (field.indent < 0 || indent < field.indent || (indent === field.indent && !listed))
        field = { indent, name: line.trim().split(":")[0] }
      const r = /^\s*(?:- )?(\w+): (.+)$/.exec(line)
      const unquoted = r?.[2].trim().replace(/^(["'])(.*)\1$/, "$2")
      if (field.name === "age" && r?.[1] === "recipient") recipients.push(unquoted!)
      else if (field.name === "key_groups" && (indent > field.indent || listed) && !recipients.includes("key_groups")) recipients.push("key_groups")
      else if (otherKeys.includes(field.name) && r && keyIds.includes(r[1])) recipients.push(`${field.name}:${unquoted}`)
      continue
    }
    while (stack.length && stack[stack.length - 1].indent >= indent) stack.pop()
    if (/^\s*- /.test(line)) {
      const path = stack.map((s) => s.name).join("/")
      if (path && !keys.includes(path)) keys.push(path)
      continue
    }
    const m = /^\s*(?:"([^"]*)"|'([^']*)'|([^\s:"'][^:]*)):(?:\s+(.*))?$/.exec(line)
    if (!m) throw new Error(`can't read line ${n + 1} of a sops file`)
    const name = m[1] ?? m[2] ?? m[3]
    const path = [...stack.map((s) => s.name), name].join("/")
    // An empty map, such as `nix: {}`, holds no value.
    if (m[4] !== undefined && m[4].trim() && m[4].trim() !== "{}") keys.push(path)
    else stack.push({ indent, name })
  }
  return { keys, recipients }
}

/** Reads a sops JSON file. */
export function sopsJson(text: string): SopsFile {
  const data = JSON.parse(text) as Record<string, unknown> & { sops?: Record<string, unknown> & { age?: { recipient: string }[] } }
  const keys: string[] = []
  const walk = (value: unknown, path: string[]) => {
    if (value && typeof value === "object" && !Array.isArray(value))
      for (const [k, v] of Object.entries(value)) walk(v, [...path, k])
    else keys.push(path.join("/"))
  }
  for (const [k, v] of Object.entries(data)) if (k !== "sops") walk(v, [k])
  const recipients = (data.sops?.age ?? []).map((a) => a.recipient)
  for (const kind of otherKeys) {
    const entries = data.sops?.[kind]
    if (Array.isArray(entries) && entries.length)
      if (kind === "key_groups") recipients.push(kind)
      else for (const e of entries as Record<string, unknown>[]) recipients.push(`${kind}:${keyIds.map((id) => e[id]).find((v) => v !== undefined) ?? ""}`)
  }
  return { keys, recipients }
}

/** The file's keys that a host's declared keys and prefixes stand for, and the plain keys the file lacks. */
export function expand(declared: string[], keys: string[]): { keys: string[]; missing: string[] } {
  const out = new Set<string>()
  const missing: string[] = []
  for (const d of declared) {
    if (d.endsWith("/")) keys.filter((k) => k.startsWith(d)).forEach((k) => out.add(k))
    else if (keys.includes(d)) out.add(d)
    else missing.push(d)
  }
  return { keys: [...out].sort(), missing }
}

const regex = (path: string) => `^${path.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}$`
const relative = (path: string, dir: string) => (dir && path.startsWith(`${dir}/`) ? path.slice(dir.length + 1) : path)

/**
 * The creation rules for sops' configuration in the repository directory `dir`: the files people edit to
 * their recipients, and each host's copies to the file's recipients and the host. sops matches each
 * rule's path against the file's path below the configuration's directory.
 */
export function sopsConfig(fleet: ResolvedFleet, dir: string, header: string): string {
  const s = fleet.secrets
  if (!s) return header
  const rules: [string, string[]][] = []
  for (const [name, h] of Object.entries(fleet.hosts).sort(([a], [b]) => (a < b ? -1 : 1)))
    for (const [file, copy] of Object.entries(h.secretFiles ?? {})) rules.push([copy.path, copy.recipients])
  for (const f of Object.values(s.files)) rules.push([f.path, f.recipients.map((r) => s.recipients[r].age)])
  const lines = [header.trimEnd(), "creation_rules:"]
  for (const [path, recipients] of rules) {
    lines.push(`  - path_regex: ${JSON.stringify(regex(relative(path, dir)))}`, "    key_groups:", "      - age:")
    for (const r of recipients) lines.push(`          - ${JSON.stringify(r)}`)
  }
  return `${lines.join("\n")}\n`
}

export interface Repository {
  /** A repository file's text, or undefined when it doesn't exist. */
  read(path: string): string | undefined
  /** The repository paths of the files below a directory. */
  list(dir: string): string[]
  /** A file's SHA-256, hex. */
  digest(path: string): string
}

/**
 * What the sync last made the copies from and made: each file's SHA-256 by its name, and each copy's by
 * its path, so a file changed since, or a copy changed by anything but the sync, shows.
 */
export const sourcesFile = (fleet: ResolvedFleet) => `${fleet.secrets!.copies}/sources.json`
export interface Sources {
  files: Record<string, string>
  copies: Record<string, string>
}

/**
 * What differs between the repository's secrets and fleet.json: a file whose recipients aren't the
 * model's, a key a host declares that its file doesn't have, a copy missing, stale, extra, or encrypted
 * to others than the file's recipients and its host. Also returns the keys no host reads.
 */
export function checkSecrets(fleet: ResolvedFleet, repo: Repository): { problems: string[]; unread: string[] } {
  const s = fleet.secrets
  const problems: string[] = []
  if (!s) return { problems, unread: [] }
  const same = (a: string[], b: string[]) => JSON.stringify([...a].sort()) === JSON.stringify([...b].sort())
  const files: Record<string, SopsFile> = {}
  for (const [name, f] of Object.entries(s.files)) {
    const text = repo.read(f.path)
    if (text === undefined) {
      problems.push(`${f.path} doesn't exist`)
      continue
    }
    files[name] = sopsYaml(text)
    const want = f.recipients.map((r) => s.recipients[r].age)
    if (!same(files[name].recipients, want))
      problems.push(`${f.path} is encrypted to ${files[name].recipients.join(", ") || "no one"}; the model says ${want.join(", ")}`)
  }
  const read = new Set<string>()
  const expected = new Set<string>()
  let sources: Sources = { files: {}, copies: {} }
  try {
    sources = { ...sources, ...JSON.parse(repo.read(sourcesFile(fleet)) ?? "{}") }
  } catch {
    problems.push(`${sourcesFile(fleet)} isn't JSON`)
  }
  const stale = new Set<string>()
  for (const [host, h] of Object.entries(fleet.hosts)) {
    for (const [file, copy] of Object.entries(h.secretFiles ?? {})) {
      expected.add(copy.path)
      const source = files[file]
      if (!source) continue
      const { keys, missing } = expand(copy.keys, source.keys)
      keys.forEach((k) => read.add(`${file}:${k}`))
      for (const k of missing) problems.push(`${host} reads ${file === s.default ? "" : `${file}:`}${k}, which ${s.files[file].path} doesn't have`)
      const text = repo.read(copy.path)
      if (text === undefined) {
        problems.push(`${copy.path} doesn't exist; run the sync`)
        continue
      }
      const got = sopsJson(text)
      if (!same(got.recipients, copy.recipients))
        problems.push(`${copy.path} is encrypted to ${got.recipients.join(", ") || "no one"}; the model says ${copy.recipients.join(", ")}`)
      const extra = got.keys.filter((k) => !keys.includes(k))
      const lacks = keys.filter((k) => !got.keys.includes(k))
      if (extra.length) problems.push(`${copy.path} holds ${extra.join(", ")}, which ${host} doesn't read`)
      if (lacks.length) problems.push(`${copy.path} lacks ${lacks.join(", ")}, which ${host} reads`)
      if (sources.files[file] !== repo.digest(s.files[file].path)) stale.add(file)
      else if (sources.copies[copy.path] !== repo.digest(copy.path))
        problems.push(`${copy.path} isn't the copy the sync made; run the sync, which needs a key that decrypts ${s.files[file].path}`)
    }
  }
  for (const file of [...stale].sort())
    problems.push(`${s.files[file].path} changed since the copies were made from it; run the sync, which needs a key that decrypts it`)
  for (const path of repo.list(s.copies))
    if (path.endsWith(".json") && path !== sourcesFile(fleet) && !expected.has(path)) problems.push(`${path} is a copy no host reads`)
  const unread = Object.entries(files).flatMap(([file, f]) => f.keys.map((k) => `${file}:${k}`)).filter((k) => !read.has(k)).sort()
  return { problems, unread }
}
