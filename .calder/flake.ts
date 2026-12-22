// The flake checks Calder builds on every push, for the system of the run: the workspace-repos ones
// exist on Linux only.
import { Flake } from "@calder-ci/core"

export const flake = Flake.make({
  packages: ["diagrams", "explorer", "tsrs"],
  checks: ["diagrams", "explorer", "lint", "realizer-backup", "realizer-backup-scripts", "realizer-darwin-scripts", "realizer-health", "realizer-nix", "realizer-nix-conf", "realizer-routes", "realizer-secrets", "realizer-slices", "realizer-ssh", "realizer-ssh-sshd", "realizer-tailscale", "realizers", "workspace-repos-discovery-failure", "workspace-repos-gitlab-discovery", "workspace-repos-home", "workspace-repos-home-no-gitlab-discovery", "workspace-repos-killed-fetch", "workspace-repos-python", "workspace-repos-typed-repositories", "workspace-repos-working-copy"],
  devShells: ["default"],
})
