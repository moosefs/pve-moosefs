#!/bin/bash
# Run guests through the operations Proxmox uses, and check their data each time.
# Run as root on a cluster node with the plugin installed:
#   tests/guest-lifecycle.sh <NBD storage> <file storage> <other node> <first unused VM ID>
# Uses the VM IDs <first> to <first>+3, creates guests on the test storages only, and
# backs up to 'local'. It destroys the guests it created when it finishes.
set -uo pipefail
[ $# -eq 4 ] || { echo "usage: $0 <NBD storage> <file storage> <other node> <first unused VM ID>" >&2; exit 2; }
nbd=$1 file=$2 peer=$3 first=$4
ct=$first vm=$((first + 1)) clone1=$((first + 2)) clone2=$((first + 3))
here=$(hostname)
template=$(pvesm list local --content vztmpl | awk '/debian-13-standard.*amd64/ {print $1; exit}')
[ -n "$template" ] || { echo "needs a Debian 13 container template on 'local'" >&2; exit 2; }
# The node a guest is on, or nothing if it doesn't exist.
where() {
    pvesh get /cluster/resources --type vm --output-format json | perl -MJSON -0e \
        'print map { "$_->{node}\n" } grep { $_->{vmid} == $ARGV[0] } @{decode_json(<STDIN>)}' "$1"
}
for id in $ct $vm $clone1 $clone2; do
    [ -z "$(where $id)" ] || { echo "VM ID $id is in use" >&2; exit 2; }
done
logs=$(mktemp -d)

failed=0 count=0
check() { count=$((count + 1)); if eval "$2" >"$logs/last" 2>&1; then echo "ok $count - $1"; else echo "not ok $count - $1"; sed "s/^/#   /" "$logs/last" | tail -5; failed=1; return 1; fi; }
# Reach the other node as Proxmox does: plain ssh doesn't know the cluster's host keys.
# Load the cluster's member list first, or the node's address is looked up in DNS.
mapfile -t peer_ssh < <(perl -MPVE::Cluster -MPVE::SSHInfo -e 'PVE::Cluster::cfs_update();
    print map { "$_\n" } @{PVE::SSHInfo::ssh_info_to_command(PVE::SSHInfo::get_ssh_info($ARGV[0]))}' "$peer")
[ ${#peer_ssh[@]} -gt 0 ] && "${peer_ssh[@]}" true || { echo "cannot reach $peer over ssh" >&2; exit 2; }
# ssh joins its arguments into one command line, so quote each one.
on_node() { local node=$1; shift; if [ "$node" = "$here" ]; then "$@"; else "${peer_ssh[@]}" "$(printf '%q ' "$@")"; fi; }
socket=$(pvesh get /storage/$nbd --output-format json | perl -MJSON -0e 'print decode_json(<STDIN>)->{mfsnbdlink} // "/dev/mfs/nbdsock"')
mappings() { /usr/libexec/pve-moosefs/mfsbdev list -l "$socket" 2>/dev/null | grep -c "/images/$1/"; }
ct_sum() { on_node "$(where $ct)" pct exec $ct -- sha256sum /root/data | cut -d' ' -f1; }
# The first 64 MiB of a disk, read on a node. pvesm path maps it there.
disk_sum() {
    on_node "$1" sh -c "dd if=\$(pvesm path $2) bs=1M count=64 status=none | sha256sum | cut -d' ' -f1"
}

cleanup() {
    for id in $clone2 $clone1 $vm $ct; do
        node=$(where $id); [ -n "$node" ] || continue
        on_node "$node" sh -c "qm stop $id >/dev/null 2>&1; pct stop $id >/dev/null 2>&1; qm destroy $id --purge >/dev/null 2>&1 || pct destroy $id --purge >/dev/null 2>&1"
    done
    rm -f /var/lib/vz/dump/vzdump-lxc-$ct-*
    rm -rf "$logs"
}
trap cleanup EXIT

echo "# container $ct on $nbd"
check "create" "pct create $ct $template --hostname mfs-test-ct --memory 256 --swap 0 --rootfs $nbd:2 --unprivileged 1"
check "start" "pct start $ct"
check "write data" "pct exec $ct -- sh -c 'head -c 64M /dev/urandom > /root/data && sync'"
sum=$(ct_sum)
check "snapshot while running" "pct snapshot $ct snap1"
check "data unchanged after snapshot" "[ \"\$(ct_sum)\" = $sum ]"
check "snapshot backup while running" "vzdump $ct --mode snapshot --storage local --compress zstd"
# Not grep -q: with pipefail, tar's SIGPIPE would fail the check.
check "backup has the data" "tar -I zstd -tf /var/lib/vz/dump/vzdump-lxc-$ct-*.tar.zst | grep -c '^./root/data\$'"
check "grow while running" "pct resize $ct rootfs +1G"
check "container sees the new size" "[ \"\$(pct exec $ct -- df -BG --output=size / | tail -1 | tr -dc 0-9)\" -ge 2 ]"
check "restart migration to $peer" "pct migrate $ct $peer --restart"
check "data intact on $peer" "[ \"\$(ct_sum)\" = $sum ]"
check "restart migration back" "on_node $peer pct migrate $ct $here --restart"
check "data intact after migrating back" "[ \"\$(ct_sum)\" = $sum ]"
check "change data" "pct exec $ct -- sh -c 'echo changed >> /root/data && sync'"
check "stop" "pct stop $ct"
check "roll back" "pct rollback $ct snap1"
check "start after rollback" "pct start $ct"
check "rollback restored the data" "[ \"\$(ct_sum)\" = $sum ]"
check "stop again" "pct stop $ct"
# Proxmox won't move a volume with snapshots and delete the source.
check "delete snapshot" "pct delsnapshot $ct snap1"
check "move volume to $file" "pct move-volume $ct rootfs $file --delete 1"
check "move volume back" "pct move-volume $ct rootfs $nbd --delete 1"
check "start after moves" "pct start $ct"
check "data intact after moves" "[ \"\$(ct_sum)\" = $sum ]"
check "stop before destroy" "pct stop $ct"
check "destroy" "pct destroy $ct --purge"
check "no mappings left" "[ \"\$(mappings $ct)\" = 0 ]"
check "no files left" "[ ! -e /mnt/pve/$nbd/images/$ct ]"

echo "# VM $vm on $nbd"
check "create" "qm create $vm --name mfs-test-vm --memory 256 --scsi0 $nbd:2 --scsi1 $nbd:2 --boot order=scsi0"
check "write data to both disks" "for d in 0 1; do dd if=/dev/urandom of=\$(pvesm path $nbd:$vm/vm-$vm-disk-\$d.raw) bs=1M count=64 oflag=direct status=none || exit 1; done"
sum0=$(disk_sum $here $nbd:$vm/vm-$vm-disk-0.raw) sum1=$(disk_sum $here $nbd:$vm/vm-$vm-disk-1.raw)
check "start" "qm start $vm"
check "snapshot while running" "qm snapshot $vm snap1"
check "live migration to $peer" "qm migrate $vm $peer --online"
check "live migration back" "on_node $peer qm migrate $vm $here --online"
check "grow while running" "qm resize $vm scsi1 +1G"
check "stop" "qm stop $vm"
check "disks intact" "[ \"\$(disk_sum $here $nbd:$vm/vm-$vm-disk-0.raw)\" = $sum0 ] && [ \"\$(disk_sum $here $nbd:$vm/vm-$vm-disk-1.raw)\" = $sum1 ]"
check "delete snapshot" "qm delsnapshot $vm snap1"
# Two clones to another node read the same disks at the same time. Each one
# deactivates the source disks when it finishes (see commit ad762e1).
qm clone $vm $clone1 --full --target $peer --storage $nbd > "$logs/clone1" 2>&1 & c1=$!
qm clone $vm $clone2 --full --target $peer --storage $nbd > "$logs/clone2" 2>&1 & c2=$!
check "parallel clone 1" "wait $c1" || cat "$logs/clone1"
check "parallel clone 2" "wait $c2" || cat "$logs/clone2"
grep -h WARN "$logs"/clone* | sed 's/^/# /'
for c in $clone1 $clone2; do
    check "clone $c has the same data" "[ \"\$(disk_sum $peer $nbd:$c/vm-$c-disk-0.raw)\" = $sum0 ] && [ \"\$(disk_sum $peer $nbd:$c/vm-$c-disk-1.raw)\" = $sum1 ]"
done
check "destroy clones" "on_node $peer qm destroy $clone1 --purge && on_node $peer qm destroy $clone2 --purge"
check "destroy" "qm destroy $vm --purge"
check "no mappings left here" "[ \"\$(mappings $vm)\" = 0 ]"
check "no files left" "[ ! -e /mnt/pve/$nbd/images/$vm ] && [ ! -e /mnt/pve/$nbd/images/$clone1 ] && [ ! -e /mnt/pve/$nbd/images/$clone2 ]"

echo "1..$count"
exit $failed
