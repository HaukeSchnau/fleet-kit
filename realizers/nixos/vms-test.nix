# The vms class in a NixOS VM: a VM unit starts in the class's slice under its own MemoryMax, even one
# that needs the whole ceiling, and admission refuses one the host lacks the memory for, or that the
# ceiling can't hold beside what the other VMs may hold, without failing the unit.
{ pkgs, example }:
let
  # desk with a vms class: no floor, and a ceiling of 512 MiB.
  resolved = pkgs.lib.recursiveUpdate example {
    hosts.desk.slices.vms = {
      floor = 0;
      ceiling = 512 * 1024 * 1024;
    };
  };
  # A stand-in for QEMU that holds its memory, as one with a locked guest does.
  hold =
    mib:
    pkgs.writers.writePython3 "hold-${toString mib}" { } ''
      import time
      held = b"\x01" * (${toString mib} << 20)
      time.sleep(1e9)
    '';
in
pkgs.testers.runNixOSTest {
  name = "realizer-vms";
  nodes.machine = {
    imports = [
      ../model.nix
      ./slices.nix
      ./vms.nix
    ];
    virtualisation.memorySize = 1536;
    fleetModel = {
      inherit resolved;
      host = "desk";
      vms = {
        whole.memory = "512M";
        # One that is still starting: it holds next to nothing yet.
        starting.memory = "300M";
        second.memory = "300M";
        big.memory = "512M";
      };
    };
    systemd.services = {
      whole.serviceConfig.ExecStart = hold 400;
      starting.serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
      second.serviceConfig.ExecStart = hold 200;
      big.serviceConfig.ExecStart = hold 100;
    };
  };
  testScript = ''
    machine.wait_for_unit("multi-user.target")

    with subtest("a VM that needs the whole ceiling starts in the empty slice, under its MemoryMax"):
        machine.succeed("systemctl start whole")
        machine.wait_until_succeeds("test $(systemctl show -P MemoryCurrent whole) -gt $((390 << 20))")
        machine.succeed("systemctl is-active whole")
        assert machine.succeed("systemctl show -P Slice whole").strip() == "fleet-vms.slice"
        assert machine.succeed("systemctl show -P MemoryMax whole").strip() == str(512 << 20)
        assert machine.succeed("systemctl show -P MemoryMax fleet-vms.slice").strip() == str(512 << 20)
        assert machine.succeed("systemctl show -P OOMScoreAdjust whole").strip() == "500"
        assert machine.succeed("systemctl show -P MemoryLow fleet-vms.slice").strip() == "0"
        machine.succeed("systemctl stop whole")

    with subtest("a VM the host lacks the memory for is refused, and the unit doesn't fail"):
        # Leaves the host less than big's 512 MiB available.
        machine.succeed("systemd-run --unit=ballast ${hold 1000}")
        machine.wait_until_succeeds("test $(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo) -lt $((500 << 10))")
        machine.succeed("systemctl start big")
        machine.succeed("test \"$(systemctl is-active big)\" = inactive")
        machine.fail("systemctl is-failed big")
        status, reason = machine.execute("big-admission")
        assert status == 1, status
        assert "not starting: desk has" in reason and "the VM needs 512 MiB" in reason, reason
        machine.succeed("journalctl -u big | grep 'not starting: desk has'")
        machine.succeed("systemctl stop ballast")

    with subtest("a VM the ceiling can't hold beside what a starting VM may hold is refused"):
        machine.succeed("systemctl start starting")
        machine.succeed("systemctl start second")
        machine.succeed("test \"$(systemctl is-active second)\" = inactive")
        status, reason = machine.execute("second-admission")
        assert status == 1, status
        assert "the other VMs on desk may hold 300 of their 512 MiB" in reason, reason

    with subtest("once the other VM stops, it starts"):
        machine.succeed("systemctl stop starting")
        machine.succeed("systemctl start second")
        machine.succeed("systemctl is-active second")
        machine.succeed("journalctl -u second | grep -E 'second-admission\\[[0-9]+\\]: starting: desk has'")

    with subtest("a size admission can't read fails the unit instead of skipping it"):
        status, reason = machine.execute("fleet-vm-admission 8X")
        assert status == 255 and "is not a size" in reason, (status, reason)
  '';
}
