// The flake checks every system has, which Calder builds on every push.
import { Flake } from "@calder-ci/core"

export const flake = Flake.make({
  packages: ["diagrams", "explorer"],
  checks: ["diagrams", "explorer", "lint", "realizer-backup", "realizer-backup-scripts", "realizer-health", "realizer-nix", "realizer-nix-conf", "realizer-routes", "realizer-slices", "realizer-ssh", "realizer-ssh-sshd", "realizers"],
  devShells: ["default"],
})
