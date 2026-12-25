import { service } from "../../define.ts"

export default service({
  host: "core",
  description: "Git hosting, and the source every host rebuilds from",
  routes: { git: { port: 3000, visibility: "tailnet", health: { path: "/api/healthz" } } },
  endpoints: { ssh: { protocol: "ssh", visibility: "tailnet" } },
  state: {
    repositories: { path: "/var/lib/forge", backup: "daily" },
    // The backup dumps it; the cluster's own files stay out (core's state).
    database: { kind: "postgres", database: "forge", backup: "daily" },
  },
  secrets: ["forge/admin-token"],
  uses: ["ext:mirror"],
  budget: { memory: "1G" },
  health: { route: "git", units: ["forge.service"] },
})
