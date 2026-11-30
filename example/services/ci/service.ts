import { service } from "../../define.ts"

export default service({
  host: "edge",
  description: "The CI controller: it plans runs and hands jobs to its agents",
  routes: { ci: { port: 8080, visibility: "tailnet" } },
  state: {
    runs: { path: "/var/lib/ci", backup: "daily" },
    // The backup stages a consistent copy of the queue and reads that instead.
    queue: { kind: "sqlite", path: "/var/lib/ci/queue.db", backup: "daily" },
    workspaces: { kind: "regenerable", path: "/var/lib/ci/workspaces" },
  },
  secrets: ["ci/webhook-secret", "ci/forge-token"],
  uses: ["forge"],
  budget: { memory: "512M" },
})
