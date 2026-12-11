#!/bin/bash
# Check what 'pvesm remove' leaves running on the node where it runs. Adds test
# storages on this node only, with their own socket, under <subfolder>.
# Run as root on a node with the plugin installed:
#   tests/storage-remove.sh <MooseFS master> <empty subfolder that exists> <unused VM ID>
set -uo pipefail
[ $# -eq 3 ] || { echo "usage: $0 <MooseFS master> <empty subfolder that exists> <unused VM ID>" >&2; exit 2; }
master=$1 subfolder=$2 vmid=$3
here=$(hostname)
a=pve-moosefs-rmtest-a b=pve-moosefs-rmtest-b
socket=/run/pve-moosefs-rmtest/nbdsock
mfsbdev=/usr/libexec/pve-moosefs/mfsbdev
for id in $a $b; do
    ! pvesm status --storage $id >/dev/null 2>&1 || { echo "storage $id exists" >&2; exit 2; }
done
logs=$(mktemp -d)

failed=0 count=0
check() { count=$((count + 1)); if eval "$2" >"$logs/last" 2>&1; then echo "ok $count - $1"; else echo "not ok $count - $1"; sed "s/^/#   /" "$logs/last" | tail -5; failed=1; return 1; fi; }

add() {
    pvesm add moosefs "$1" --path "/mnt/pve/$1" --mfsmaster "$master" --mfssubfolder "$subfolder" \
        --mfsbdev 1 --mfsnbdlink $socket --content images --nodes "$here" >/dev/null
}
mount_unit() { systemd-escape --path --template=pve-moosefs-mount@.service "/mnt/pve/$1"; }
bridge_unit=$(systemd-escape --path --template=pve-moosefs-bdev@.service $socket)
bridge_running() { systemctl is-active --quiet "$bridge_unit"; }
mapped() { $mfsbdev list -l $socket 2>/dev/null | grep -q "/images/$vmid/"; }
# Checked as soon as 'pvesm remove' returns, so the storage can be added again.
mount_gone() { ! grep -q " /mnt/pve/$1 " /proc/mounts && ! systemctl is-active --quiet "$(mount_unit $1)"; }
disk=$a:$vmid/vm-$vmid-disk-0.raw

cleanup() {
    pvesm remove $b >/dev/null 2>&1
    pvesm status --storage $a >/dev/null 2>&1 || add $a 2>/dev/null
    pvesm free $disk >/dev/null 2>&1
    pvesm remove $a >/dev/null 2>&1
    $mfsbdev unmap -l $socket -f /images/$vmid/vm-$vmid-disk-0.raw >/dev/null 2>&1
    systemctl stop "$bridge_unit" 2>/dev/null
    rm -rf "$logs"
}
trap cleanup EXIT

echo "# with no disk mapped, the bridge stops"
check "add the storage" "add $a"
check "a disk can be created and freed" "pvesm alloc $a $vmid vm-$vmid-disk-0.raw 64M && pvesm path $disk && pvesm free $disk"
check "the bridge is running" "bridge_running"
check "pvesm remove works" "pvesm remove $a"
check "the bridge is stopped" "! bridge_running"
check "the storage is unmounted, and its mount has stopped" "mount_gone $a"

echo "# with a disk mapped, the bridge keeps serving it"
check "add the storage again" "add $a"
check "map a disk" "pvesm alloc $a $vmid vm-$vmid-disk-0.raw 64M && pvesm path $disk && mapped"
check "pvesm remove works and warns" "pvesm remove $a 2>&1 | grep 'still serves'"
check "the storage is unmounted, and its mount has stopped" "mount_gone $a"
check "the bridge is still running" "bridge_running"
check "the disk is still mapped" "mapped"
check "add the storage back and free the disk" "add $a && pvesm free $disk && ! mapped"
check "remove it" "pvesm remove $a && ! bridge_running"

echo "# a bridge that another storage uses keeps running"
check "add two storages on one socket" "add $a && add $b"
check "start the bridge" "pvesm alloc $a $vmid vm-$vmid-disk-0.raw 64M && pvesm path $disk && pvesm free $disk && bridge_running"
check "remove the first" "pvesm remove $a"
check "the bridge is still running" "bridge_running"
check "remove the second" "pvesm remove $b"
check "the bridge is stopped" "! bridge_running"

echo "# a status check during the removal doesn't mount the storage again"
# pvestatd activates every storage in storage.cfg, and Proxmox only drops the
# storage from it after the removal hook. 'pvesm status' does the same.
remove_while_checked() {
    rm -f "$logs/stop"
    ( until [ -e "$logs/stop" ]; do pvesm status --storage $a >/dev/null 2>&1; done ) &
    local poller=$!
    pvesm remove $a
    local result=$?
    # Let the status check that is running finish, so whatever it started is
    # there to see.
    touch "$logs/stop"
    wait $poller
    return $result
}
for round in 1 2 3; do
    check "round $round: add the storage and start the bridge" "add $a && pvesm alloc $a $vmid vm-$vmid-disk-0.raw 64M && pvesm path $disk && pvesm free $disk && bridge_running"
    check "round $round: remove it while its status is checked" "remove_while_checked"
    check "round $round: the storage is unmounted, and its mount has stopped" "mount_gone $a"
    check "round $round: the bridge is stopped" "! bridge_running"
done

echo "1..$count"
exit $failed
