import type { FleetInput } from "../model/index.ts"
import type { HostName } from "./hosts.ts"

export default {
  zone: "example.net",
  identities: ["Alex Example", "alex"],
  networks: {
    internet: { kind: "internet" },
    // Alex owns the servers' tag, and their own devices reach every route on it.
    tailnet: { kind: "overlay", provisionedBy: "vpn", tailscale: { domain: "example-tailnet.ts.net", owners: ["alex@example.net"] } },
    "home-lan": { kind: "lan" },
  },
  externals: {
    vpn: { provides: "overlay coordination and its access policy", realizer: "stack" },
    hoster: { provides: "rented servers", realizer: "manual" },
    "object-store": { provides: "the restic repository", realizer: "manual" },
    mirror: { provides: "public mirrors of the forge", realizer: "runtime" },
  },
  sources: { forge: "forge", fallbacks: ["ext:mirror"] },
  repositories: ["fleet", "website"],
  backup: { target: "object-store" },
  caches: {
    upstream: {
      url: "https://cache.example.org",
      key: "cache.example.org-1:bWFkZS11cCBrZXkgb2YgdGhlIHVwc3RyZWFtIG9uZSE=",
      purpose: "the package set's builds",
    },
    builds: {
      url: "https://cache.desk.example.net",
      key: "cache.desk.example.net-1:bWFkZS11cCBrZXkgb2YgdGhlIGJ1aWxkIGNhY2hlISE=",
      purpose: "what CI builds, which edge publishes",
      service: "cache",
      publish: { login: "cache-push", command: "receive", fromPublisher: true },
    },
  },
  // The file Alex edits; each host reads a copy with only its own keys (example/secrets/hosts).
  secrets: {
    recipients: {
      alex: {
        age: "age1qyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqs3290gq",
        heldOn: ["laptop"],
        purpose: "Alex's own age key, which decrypts every secret and makes the hosts' copies",
      },
    },
    files: { secrets: { path: "example/secrets/secrets.yaml", recipients: ["alex"] } },
    default: "secrets",
    copies: "example/secrets/hosts",
  },
  keys: {
    alex: {
      publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIORNdFv2kPr7nRXR8pprYDKaExWDt3q8JJnakoJwVZIo alex",
      heldOn: ["edge", "core", "desk", "laptop"],
      purpose: "Alex's key, on every host for their agents",
    },
    "ci-push": {
      publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKPqJ1dIuCrSEfbTJFr2GTznJXJWrqfNgyT4/LT6/cxs ci@edge",
      heldOn: ["edge"],
      purpose: "The CI controller, which pushes what it built into desk's cache",
    },
  },
} satisfies Omit<FleetInput<HostName>, "hosts" | "services">
