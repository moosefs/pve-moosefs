#!/bin/bash
# Run a VM with a qcow2 disk through snapshots, rollback, clones and templates, and
# check its data each time. Run as root on a cluster node with the plugin installed:
#   tests/guest-qcow2.sh <file storage> <first unused VM ID>
# Uses the VM IDs <first> to <first>+2 and destroys them when it finishes.
set -uo pipefail
[ $# -eq 2 ] || { echo "usage: $0 <file storage> <first unused VM ID>" >&2; exit 2; }
store=$1 vm=$2 clone1=$(($2 + 1)) clone2=$(($2 + 2))
for id in $vm $clone1 $clone2; do
    ! qm status $id >/dev/null 2>&1 || { echo "VM ID $id is in use" >&2; exit 2; }
done
root=$(pvesh get /storage/$store --output-format json | perl -MJSON -0e 'print decode_json(<STDIN>)->{path}')
logs=$(mktemp -d)

failed=0 count=0
check() { count=$((count + 1)); if eval "$2" >"$logs/last" 2>&1; then echo "ok $count - $1"; else echo "not ok $count - $1"; sed "s/^/#   /" "$logs/last" | tail -5; failed=1; return 1; fi; }
disk() { echo "$root/images/$1/vm-$1-disk-0.qcow2"; }
# Whether the start of a qcow2 image, or of a running VM's disk, holds a byte pattern.
has() { qemu-io -r -U -f qcow2 -c "read -P $2 0 64k" "$1" >/dev/null; }
# QEMU prints nothing when this works, so check the disk afterwards.
write_running() { qm monitor $vm <<< "qemu-io -d scsi0 \"write -P $1 0 64k\"" >/dev/null && has "$(disk $vm)" $1; }
internal() { qemu-img snapshot -U -l "$1" | grep -c '^[0-9]'; }

cleanup() {
    for id in $clone2 $clone1 $vm; do
        qm status $id >/dev/null 2>&1 || continue
        qm stop $id >/dev/null 2>&1; qm destroy $id --purge >/dev/null 2>&1
    done
    rm -rf "$logs"
}
trap cleanup EXIT

echo "# VM $vm with a qcow2 disk on $store"
check "create" "qm create $vm --name mfs-test-qcow2 --memory 256 --scsi0 $store:1,format=qcow2 --boot order=scsi0"
check "write data" "qemu-io -f qcow2 -c 'write -P 0x41 0 64k' $(disk $vm) >/dev/null"
check "start" "qm start $vm"
check "snapshot while running" "qm snapshot $vm snap1 > $logs/snap1 2>&1"
check "Proxmox asked the storage, not QEMU" "! grep -q 'qemu snapshot' $logs/snap1"
check "the snapshot is a MooseFS copy" "[ -f $root/images/$vm/snaps/snap1/vm-$vm-disk-0.qcow2 ]"
check "not a qcow2 snapshot inside the disk" "[ \$(internal $(disk $vm)) = 0 ]"
check "the VM still runs" "qm status $vm | grep -q running"
check "write while running" "write_running 0x42"
check "the snapshot keeps the old data" "has $root/images/$vm/snaps/snap1/vm-$vm-disk-0.qcow2 0x41"
check "clone the snapshot" "qm clone $vm $clone1 --snapname snap1 --full > $logs/clone1 2>&1"
check "the clone was copied at once" "grep -q 'copied at once on MooseFS' $logs/clone1"
check "the clone has the snapshot data" "has $(disk $clone1) 0x41"
check "stop" "qm stop $vm"
check "roll back" "qm rollback $vm snap1"
check "rollback restored the data" "has $(disk $vm) 0x41 && ! has $(disk $vm) 0x42"
check "start after rollback" "qm start $vm"
check "delete the snapshot while running" "qm delsnapshot $vm snap1"
check "its file is gone" "[ ! -e $root/images/$vm/snaps ]"

# A disk with a qcow2 snapshot from before keeps taking them, through QEMU.
check "stop for an old qcow2 snapshot" "qm stop $vm"
check "add one" "qemu-img snapshot -c legacy $(disk $vm)"
check "start with it" "qm start $vm"
check "snapshot while running" "qm snapshot $vm snap2 > $logs/snap2 2>&1"
check "it is a qcow2 snapshot, taken by QEMU" "grep -q 'internal qemu snapshot' $logs/snap2 && [ \$(internal $(disk $vm)) = 2 ]"
check "not a MooseFS copy" "[ ! -e $root/images/$vm/snaps ]"
check "delete it while running" "qm delsnapshot $vm snap2 && [ \$(internal $(disk $vm)) = 1 ]"
check "stop to remove the old one" "qm stop $vm && qemu-img snapshot -d legacy $(disk $vm)"

check "make a template" "qm template $vm"
check "clone the template" "qm clone $vm $clone2 > $logs/clone2 2>&1"
check "the clone is its own disk" "[ -f $(disk $clone2) ] && ! qemu-img info -U $(disk $clone2) | grep -q 'backing file'"
check "it has the template data" "has $(disk $clone2) 0x41"
check "destroy the clones" "qm destroy $clone1 --purge && qm destroy $clone2 --purge"
check "destroy the template" "qm destroy $vm --purge"
check "no files left" "[ ! -e $root/images/$vm ] && [ ! -e $root/images/$clone1 ] && [ ! -e $root/images/$clone2 ]"

echo "1..$count"
exit $failed
