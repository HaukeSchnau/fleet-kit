# Modules

Nix modules beside the realizers. They don't read `fleet.json`; a host imports them itself.

## Workspace checkouts

`homeManagerModules.workspaceRepos` (`home-manager/workspace-repos/`) installs a `workspace-repos`
command that clones, fetches and checks a user's repositories against an inventory, and can run it
during Home Manager's activation or on a schedule. The inventory is a JSON file
(`workspaceRepos.inventoryFile`; empty by default) plus typed `workspaceRepos.repositories`, which
replace an inventory entry with the same path:

```json
{
  "version": 1,
  "roots": ["Code"],
  "gitlab_groups": [],
  "repositories": [
    {
      "path": "Code/example",
      "url": "git@github.com:example/example.git",
      "bookmark": "main"
    }
  ]
}
```

- `workspace-repos sync` clones missing repositories, makes each a colocated jj repository, sets
  `origin` and fetches. `--discover-gitlab-groups` also lists every project of each GitLab group,
  subgroups included, and reconciles those.
- `workspace-repos fetch` fetches every repository; `doctor` reports missing ones, wrong origins and
  bases that don't resolve.
- `workspace-repos capture --write` writes the checkouts it finds into
  `workspaceRepos.writableInventoryPath`; `--commit` also commits it, when that file is the only
  change in its jj repository.

Reconciling never deletes a repository or overwrites local changes. It fetches with `jj git fetch`,
which moves a local bookmark that tracks its remote along with it, as any fetch does. A
repository's working copy moves to its base, `<bookmark>@origin` by default, only while its change
is empty and undescribed and its parent is an ancestor of the base; anything else is logged and
left alone. `working_copy: false` turns that off for one repository, and
`working_copy.mode = "snapshot-and-reset"` instead snapshots the change and starts a new one on the
base, so the old change stays in jj's history.

Activation runs `sync` unless `workspaceRepos.activationSync.enable` is off, and a failed
repository doesn't fail the activation. `workspaceRepos.scheduledSync.enable` runs it on
`scheduledSync.period` (hourly) with a systemd user timer on Linux or a launchd agent on macOS; a
second run while one is going exits without doing anything. `home-manager/workspace-repos/checks.nix`
builds homes with the module and runs the command against local repositories.

## WireGuard profiles

`darwinModules.wireguardProfiles` (`darwin/wireguard-profiles.nix`) gives a Mac a `wg-profile`
command (`list`, `up`, `down`, `restart`, `status`) over its WireGuard configurations: complete
wg-quick files that sops-nix decrypts from `fullConfigs.<name>.secretKey` into
`/run/secrets/wireguard/<name>.conf`, each brought up at boot by launchd when its `autostart` is
on, and interfaces nix-darwin's `networking.wg-quick` already declares, named in
`declarativeNames`. It needs sops-nix's nix-darwin module.

## VDO root

`nixosModules.vdoRoot` (`nixos/vdo-root.nix`) lays out one disk with disko, whose NixOS module it
needs: a 1 GiB ESP and an LVM volume group `system`, whose VDO volume `system/root` carries XFS. VDO
adds LZ4 compression and block deduplication below the filesystem. Set `vdoRoot.enable = true`,
`vdoRoot.device` and `vdoRoot.virtualSize`, the volume's logical size: the disk's size times the
savings you expect.

VDO frees a physical block only when the filesystem discards it, so the module trims the root
daily instead of weekly, at `vdoRoot.trimAt` (midnight by default). Pick a time after the host's
garbage collection and clear of its backups: a trim unmaps every free block, which takes from
seconds to minutes. The trim isn't persistent, so one missed while the host was down waits for the
next night.

disko has no VDO type, so a hook in the volume group creates the pool. The logical size is larger
than the disk, so watch physical usage:

```
sudo vdostats --human-readable
sudo lvs -o name,size,data_percent,vdo_saving_percent system
```

When physical usage gets high, add space to the physical volume (`pvresize`) and `lvextend` the
`system/vdopool` LV online.
