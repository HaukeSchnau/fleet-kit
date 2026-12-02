// node generators/follow-up-map.ts <fleet.json> <out.json>: a map of the fleet that work items point
// at by node id, in the shape T3 Code's follow-ups read from T3CODE_FOLLOW_UP_MAP. Hosts are
// `host:<name>`, their service instances `<service>@<host>` with the host as parent, externals
// `ext:<name>` and repositories `repo:<name>`; the edges are the instances' uses.
import { readFileSync, writeFileSync } from "node:fs"
import type { ResolvedFleet } from "../model/index.ts"

type Kind = "host" | "service" | "external" | "repo"
/** The parts of fleet.json the map reads. A caller may pass only these, so that nothing else in the
 * model changes the map's input. */
type MapInput = {
  hosts: Record<string, unknown>
  instances: Record<string, Pick<ResolvedFleet["instances"][string], "service" | "host" | "uses">>
  externals: Record<string, unknown>
  repositories?: ResolvedFleet["repositories"]
}

const [input, out] = process.argv.slice(2)
if (!input || !out) {
  console.error("usage: node generators/follow-up-map.ts <fleet.json> <out.json>")
  process.exit(2)
}
const fleet: MapInput = JSON.parse(readFileSync(input, "utf8"))
const node = (id: string, label: string, kind: Kind, parent?: string) => ({ id, label, kind, ...(parent && { parent }) })
const map = {
  nodes: [
    ...Object.keys(fleet.hosts).map((name) => node(`host:${name}`, name, "host")),
    ...Object.entries(fleet.instances).map(([id, i]) => node(id, i.service, "service", `host:${i.host}`)),
    ...Object.keys(fleet.externals).map((name) => node(`ext:${name}`, name, "external")),
    ...(fleet.repositories ?? []).map((name) => node(`repo:${name}`, name, "repo")),
  ],
  edges: Object.entries(fleet.instances).flatMap(([id, i]) => i.uses.map((to) => ({ from: id, to, kind: "uses" }))),
}
writeFileSync(out, JSON.stringify(map, null, 2) + "\n")
