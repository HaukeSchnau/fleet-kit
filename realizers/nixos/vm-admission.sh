# fleet-vm-admission NEED: exits 0 when the host has room for a VM that holds NEED at most (its
# MemoryMax, such as 8192M), and 1 with the reason otherwise. A VM unit runs it as its ExecCondition, so
# a refusal skips the start without failing the unit; whatever waits for the VM can run it again for
# the reason. It exits 255, which fails the unit, when it can't tell.
#
# The other VMs in the slice count with their MemoryMax, not with what they hold now: a VM that is
# still starting hasn't locked its guest's memory yet. The cgroup this check runs in is the starting
# unit's, which doesn't count.
#
# Inputs (environment):
#   HOST     the host's name, for the messages
#   SLICE    the vms class's slice, such as fleet-vms.slice
#   CEILING  the slice's MemoryMax in bytes

cannot() {
  echo "fleet-vm-admission: $*"
  exit 255
}
need=$(numfmt --from=iec "${1:-}" 2>/dev/null) || cannot "${1:-} is not a size such as 8192M"
((need > 0 && need <= CEILING)) || cannot "$1 is not between 1 byte and the VMs' ceiling of $((CEILING >> 20)) MiB"
own=$(</proc/self/cgroup)
own=/sys/fs/cgroup${own#0::}
mib() { echo $(($1 >> 20)); }

group=$(systemctl show -P ControlGroup "$SLICE") || cannot "systemctl can't show $SLICE"
# What the other VMs may hold, and the part of it they don't hold yet, which MemAvailable still counts.
reserved=0
pending=0
if [[ -n $group ]]; then
  for unit in "/sys/fs/cgroup$group"/*.service; do
    # A unit with Delegate= runs its ExecCondition in a child cgroup, such as .control.
    [[ -d $unit && $unit != "$own" && $own != "$unit"/* ]] || continue
    # A unit that stopped since the glob counts no more.
    max=$(cat "$unit/memory.max" 2>/dev/null) || continue
    current=$(cat "$unit/memory.current" 2>/dev/null) || continue
    # A unit in the slice without a MemoryMax counts with what it holds.
    if [[ $max == max ]]; then
      max=$current
    fi
    reserved=$((reserved + max))
    if ((max > current)); then
      pending=$((pending + max - current))
    fi
  done
fi
# Read after the other VMs, so memory one of them locked meanwhile isn't counted as free and as pending.
available=$(awk '/^MemAvailable:/ { print $2 * 1024 }' /proc/meminfo)
available=$((available - pending))

if ((available < need)); then
  starting=""
  if ((pending > 0)); then
    starting=" beside the VMs that are starting"
  fi
  echo "not starting: $HOST has $(mib "$available") MiB available$starting, the VM needs $(mib "$need") MiB"
  exit 1
fi
if ((CEILING - reserved < need)); then
  echo "not starting: the other VMs on $HOST may hold $(mib "$reserved") of their $(mib "$CEILING") MiB, the VM needs $(mib "$need") MiB"
  exit 1
fi
echo "starting: $HOST has $(mib "$available") MiB available and the VMs $(mib "$((CEILING - reserved))") MiB left, the VM needs $(mib "$need") MiB"
