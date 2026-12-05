#!/bin/bash
# Clone, copy and template guests the way Proxmox does, and check which copies are
# made at once on MooseFS (sharing the source's chunks) and that each has the
# right data and stays independent of its source.
# Run as root on a cluster node with the plugin installed:
#   tests/guest-clone.sh <NBD storage> <other MooseFS storage> <first unused VM ID>
# Uses the VM IDs <first> to <first>+9 on this node and destroys them at the end.
set -uo pipefail
[ $# -eq 3 ] || { echo "usage: $0 <NBD storage> <other MooseFS storage> <first unused VM ID>" >&2; exit 2; }
nbd=$1 other=$2 first=$3
vm=$first c1=$((first + 1)) c2=$((first + 2)) c3=$((first + 3)) c4=$((first + 4)) c5=$((first + 5))
ct=$((first + 6)) ct2=$((first + 7)) ct3=$((first + 8)) ct4=$((first + 9))
ids="$vm $c1 $c2 $c3 $c4 $c5 $ct $ct2 $ct3 $ct4"
template=$(pvesm list local --content vztmpl | awk '/debian-13-standard.*amd64/ {print $1; exit}')
[ -n "$template" ] || { echo "needs a Debian 13 container template on 'local'" >&2; exit 2; }
exists() {
    pvesh get /cluster/resources --type vm --output-format json | perl -MJSON -0e \
        'print scalar grep { $_->{vmid} == $ARGV[0] } @{decode_json(<STDIN>)}' "$1"
}
for id in $ids; do [ "$(exists $id)" = 0 ] || { echo "VM ID $id is in use" >&2; exit 2; }; done
logs=$(mktemp -d)

failed=0 count=0
# within SECONDS COMMAND: run it, and fail if it takes longer.
within() { local limit=$1 start=$SECONDS; shift; eval "$*" || return 1; echo "took $((SECONDS - start))s"; [ $((SECONDS - start)) -le "$limit" ]; }
check() { count=$((count + 1)); if eval "$2" >"$logs/last" 2>&1; then echo "ok $count - $1"; else echo "not ok $count - $1"; sed "s/^/#   /" "$logs/last" | tail -5; failed=1; return 1; fi; }

storage_path() { pvesh get /storage/$1 --output-format json | perl -MJSON -0e 'print decode_json(<STDIN>)->{path}'; }
nbd_path=$(storage_path $nbd)
# A guest's disk, as a volume ID, from its config.
# Helpers take missing arguments, so a failed step fails only its own checks:
# with set -u, a missing one would end the script.
qm_vol() { qm config ${1-} | sed -n "s/^${2-}: \([^,]*\).*/\1/p"; }
pct_vol() { pct config ${1-} | sed -n "s/^${2-}: \([^,]*\).*/\1/p"; }
# The MooseFS file behind a volume on the NBD storage.
vol_file() { local vol=${1-}; echo "$nbd_path/images/${vol#*:}"; }
chunk() { mfsfileinfo "$(vol_file ${1-})" | sed -n 's/.*chunk 0: \([0-9A-F]*\)_.*/\1/p' | head -1; }
# Proxmox mounts a cloned container's disk to set its hostname, which rewrites a
# few chunks. A copy made at once still shares most of them with its source.
chunks() { mfsfileinfo "$(vol_file ${1-})" | sed -n 's/.*chunk \([0-9]*\): \([0-9A-F]*\)_.*/\1 \2/p' | sort; }
shares_most() {
    local total shared
    total=$(chunks ${1-} | wc -l)
    shared=$(comm -12 <(chunks ${1-}) <(chunks ${2-}) | wc -l)
    echo "$shared of $total chunks shared"
    [ "$total" -gt 0 ] && [ $((shared * 4)) -ge $((total * 3)) ]
}
# The first 4 KiB of a disk start with an 8-byte marker.
mark() { printf '%s' "${2-}" | dd of="$(pvesm path ${1-})" bs=4096 count=1 conv=sync,fsync oflag=direct iflag=fullblock status=none; }
marker() { dd if="$(pvesm path ${1-})" bs=4096 count=1 iflag=direct status=none | head -c 8; }
# The size a guest's config gives a disk must be its file's.
size_ok() {
    local kind=${1-} id=${2-} key=${3-} cfg file
    cfg=$($kind config $id | sed -n "s/^$key: .*size=\([0-9.]*[KMGT]\{0,1\}\).*/\1/p")
    file=$(stat -c %s "$(vol_file $(${kind}_vol $id $key))")
    echo "the config says $cfg, the file is $file bytes"
    [ -n "$cfg" ] && [ "$(perl -MPVE::JSONSchema -e 'print PVE::JSONSchema::parse_size($ARGV[0])' "$cfg")" = "$file" ]
}
ct_sum() { pct exec ${1-} -- sha256sum /root/data | cut -d' ' -f1; }
# Run a command and keep what it printed for later checks.
run() { "$@" >"$logs/out" 2>&1; local rc=$?; cat "$logs/out"; return $rc; }
instant() { grep -q "at once on MooseFS" "$logs/out"; }

cleanup() {
    for id in $ids; do
        [ "$(exists $id)" = 0 ] && continue
        qm stop $id >/dev/null 2>&1; pct stop $id >/dev/null 2>&1
        qm destroy $id --purge >/dev/null 2>&1 || pct destroy $id --purge >/dev/null 2>&1
    done
    rm -rf "$logs"
}
trap cleanup EXIT

echo "# VM $vm on $nbd"
check "create" "qm create $vm --name mfs-clone-vm --memory 128 --scsi0 $nbd:1 --boot order=scsi0"
src=$(qm_vol $vm scsi0)
check "write a marker" "mark $src ORIGINAL && [ \"\$(marker $src)\" = ORIGINAL ]"

check "full clone of a stopped VM" "run qm clone $vm $c1 --full 1 --name mfs-clone-c1"
check "is made at once" "instant"
check "shares the source's data" "[ \"\$(chunk $(qm_vol $c1 scsi0))\" = \"\$(chunk $src)\" ]"
check "has the data" "[ \"\$(marker $(qm_vol $c1 scsi0))\" = ORIGINAL ]"
check "writing the clone leaves the source alone" "mark $(qm_vol $c1 scsi0) CLONE-C1 && [ \"\$(marker $src)\" = ORIGINAL ]"

check "snapshot" "qm snapshot $vm s1"
check "write after the snapshot" "mark $src CHANGED!"
check "grow the disk after the snapshot" "qm resize $vm scsi0 +64M"
check "full clone of the snapshot" "run qm clone $vm $c2 --snapname s1 --full 1 --name mfs-clone-c2"
check "is made at once" "instant"
check "has the snapshot's data" "[ \"\$(marker $(qm_vol $c2 scsi0))\" = ORIGINAL ]"
check "its config has the snapshot's size" "size_ok qm $c2 scsi0"
check "delete the snapshot" "qm delsnapshot $vm s1"

check "full clone to another storage" "run qm clone $vm $c3 --full 1 --storage $other --name mfs-clone-c3"
check "is copied the usual way" "! instant"
check "has the current data" "[ \"\$(marker $(qm_vol $c3 scsi0))\" = CHANGED! ]"

check "start a VM" "qm start $c1"
check "full clone of a running VM" "run qm clone $c1 $c4 --full 1 --name mfs-clone-c4"
check "is mirrored live, as before" "! instant && grep -q 'mirror' $logs/out"
check "has the data" "[ \"\$(marker $(qm_vol $c4 scsi0))\" = CLONE-C1 ]"
check "stop it" "qm stop $c1"

check "move a disk to another storage" "run qm disk move $c2 scsi0 $other --delete 1"
check "is copied the usual way" "! instant"
check "has the data" "[ \"\$(marker $(qm_vol $c2 scsi0))\" = ORIGINAL ]"

check "make a template" "qm template $vm"
base=$(qm_vol $vm scsi0)
check "its disk is a template disk" "[[ $base == *base-$vm-disk-0* ]]"
check "which MooseFS protects" "mfsgeteattr $(vol_file $base) | grep -q immutable"
check "clone the template (linked, the default)" "run qm clone $vm $c5 --name mfs-clone-c5"
check "is an ordinary disk of the clone" "[[ $(qm_vol $c5 scsi0) == $nbd:$c5/vm-$c5-disk-0.raw ]]"
check "shares the template's data" "[ \"\$(chunk $(qm_vol $c5 scsi0))\" = \"\$(chunk $base)\" ]"
check "has the data" "[ \"\$(marker $(qm_vol $c5 scsi0))\" = CHANGED! ]"
check "can be written" "mark $(qm_vol $c5 scsi0) CLONE-C5 && [ \"\$(marker $(qm_vol $c5 scsi0))\" = CLONE-C5 ]"
check "delete the template" "qm destroy $vm --purge"
check "the clone is not affected" "[ \"\$(marker $(qm_vol $c5 scsi0))\" = CLONE-C5 ]"
check "and starts" "qm start $c5 && qm stop $c5"

echo "# container $ct on $nbd"
check "create" "pct create $ct $template --hostname mfs-clone-ct --memory 256 --swap 0 --rootfs $nbd:2 --unprivileged 1"
check "start" "pct start $ct"
check "write data" "pct exec $ct -- sh -c 'head -c 16M /dev/urandom > /root/data && sync'"
sum=$(ct_sum $ct)
check "snapshot while running" "pct snapshot $ct s1"
check "grow it after the snapshot" "pct resize $ct rootfs +256M"
# A snapshot of a mounted filesystem says it is in use (ext4 MMP), which made
# mounting its copies wait over 40 seconds.
check "full clone of the running container's snapshot, in 20s" "within 20 run pct clone $ct $ct2 --snapname s1 --full 1 --hostname mfs-clone-ct2"
check "is made at once" "instant"
check "starts in 20s" "within 20 pct start $ct2"
check "has the data" "[ \"\$(ct_sum $ct2)\" = $sum ]"
check "its config has the snapshot's size" "size_ok pct $ct2 rootfs"
check "stop the clone" "pct stop $ct2"
check "write after the snapshot" "pct exec $ct -- sh -c 'echo changed > /root/data && sync'"
check "roll back to it" "pct rollback $ct s1"
check "starts in 20s" "within 20 pct start $ct"
check "has the data of the snapshot" "[ \"\$(ct_sum $ct)\" = $sum ]"
check "delete the snapshot" "pct delsnapshot $ct s1"

check "stop" "pct stop $ct"
check "full clone of a stopped container" "run pct clone $ct $ct3 --full 1 --hostname mfs-clone-ct3"
check "is made at once" "instant"
check "shares most of the source's data" "shares_most $(pct_vol $ct rootfs) $(pct_vol $ct3 rootfs)"

check "make a template" "pct template $ct"
check "clone the template (linked, the default)" "run pct clone $ct $ct4 --hostname mfs-clone-ct4"
check "shares most of the template's data" "shares_most $(pct_vol $ct rootfs) $(pct_vol $ct4 rootfs)"
check "delete the template" "pct destroy $ct --purge"
check "the clone starts" "pct start $ct4"
check "and has the data" "[ \"\$(ct_sum $ct4)\" = $sum ]"
check "stop it" "pct stop $ct4"

echo "1..$count"
exit $failed
