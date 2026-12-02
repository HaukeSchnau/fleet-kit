// The tailnet's policy file: the HuJSON a person writes, with the parts that follow from the fleet
// (fleet.json's `tailnet`) where its markers stand. A marker is a line of its own, `// fleet: tagOwners`
// or `// fleet: tests`; everything else stays as written, byte for byte, comments included, since
// Tailscale keeps the file as it is sent.

import type { ResolvedTailnet } from "./resolved.ts"

/** The parts of the policy that follow from the fleet, by the key each has in the policy. */
export const fleetParts = ["tagOwners", "tests"] as const
export type FleetPart = (typeof fleetParts)[number]

/** Reads HuJSON, JSON with comments and trailing commas, as Tailscale's policy file has it. */
export function hujson(text: string): unknown {
  let out = ""
  for (let i = 0; i < text.length; i++) {
    const c = text[i]
    if (c === '"') {
      let j = i + 1
      while (j < text.length && text[j] !== '"') j += text[j] === "\\" ? 2 : 1
      out += text.slice(i, j + 1)
      i = j
    } else if (c === "/" && text[i + 1] === "/") {
      while (i < text.length && text[i] !== "\n") i++
      out += "\n"
    } else if (c === "/" && text[i + 1] === "*") {
      const end = text.indexOf("*/", i + 2)
      if (end < 0) throw new Error("a /* comment never ends")
      i = end + 1
      out += " "
    } else if (c === "}" || c === "]") {
      // HuJSON allows a comma after the last member.
      out = out.replace(/,(\s*)$/, "$1") + c
    } else out += c
  }
  return JSON.parse(out)
}

const quote = (s: string) => JSON.stringify(s)
const address = (a: string, port: number) => `${a.includes(":") ? `[${a}]` : a}:${port}`

function render(part: FleetPart, t: ResolvedTailnet, indent: string): string[] {
  if (part === "tagOwners") {
    const owners = Object.entries(t.tagOwners).map(([tag, o]) => `${quote(tag)}: [${o.map(quote).join(", ")}]`)
    return [`${indent}"tagOwners": {${owners.join(", ")}},`]
  }
  const lines = [
    `${indent}// Each connection the fleet relies on over the tailnet, from the fleet model; Tailscale refuses a`,
    `${indent}// policy that breaks one.`,
    `${indent}"tests": [`,
  ]
  for (const test of t.tests) {
    lines.push(`${indent}\t// ${test.host ?? `${test.src}'s own devices`}`, `${indent}\t{`, `${indent}\t\t"src": ${quote(test.src)},`)
    // Without a proto, Tailscale checks TCP and UDP both.
    lines.push(`${indent}\t\t"proto": ${quote(test.proto)},`)
    lines.push(`${indent}\t\t"accept": [`)
    for (const a of test.accept) lines.push(`${indent}\t\t\t${quote(address(a.address, a.port))}, // ${a.host}: ${a.why.join("; ")}`)
    lines.push(`${indent}\t\t],`, `${indent}\t},`)
  }
  lines.push(`${indent}],`)
  return lines
}

/**
 * The policy file: `template` with each part of the fleet's where its marker stands. Refuses a template
 * that writes one of those parts itself, names a marker twice, or lacks one for a part the fleet has.
 */
export function tailnetPolicy(t: ResolvedTailnet, template: string): string {
  const written = hujson(template) as Record<string, unknown>
  for (const part of fleetParts)
    if (part in written) throw new Error(`the policy's template writes ${part} itself, which follows from the fleet; put "// fleet: ${part}" there instead`)
  const found = new Set<FleetPart>()
  const lines = template.split("\n").flatMap((line) => {
    const m = /^(\s*)\/\/ fleet: (\S+)$/.exec(line)
    if (!m) return [line]
    const part = m[2] as FleetPart
    if (!fleetParts.includes(part)) throw new Error(`"// fleet: ${m[2]}" names no part of the policy the fleet makes; those are ${fleetParts.join(", ")}`)
    if (found.has(part)) throw new Error(`"// fleet: ${part}" stands in the policy's template twice`)
    found.add(part)
    return render(part, t, m[1])
  })
  const has: Record<FleetPart, boolean> = { tagOwners: Object.keys(t.tagOwners).length > 0, tests: t.tests.length > 0 }
  for (const part of fleetParts)
    if (has[part] && !found.has(part)) throw new Error(`the policy's template has no "// fleet: ${part}" line, so the fleet's ${part} has nowhere to go`)
  const policy = lines.join("\n")
  const rendered = hujson(policy) as Record<string, unknown>
  for (const part of found)
    if (!(part in rendered)) throw new Error(`"// fleet: ${part}" stands where its part ends up commented out, such as inside a /* comment */`)
  return policy
}
