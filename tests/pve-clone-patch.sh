#!/bin/bash
# Usage: tests/pve-clone-patch.sh QemuServer.pm LXC.pm
# Checks the instant copy patch helper against unmodified copies of PVE/QemuServer.pm
# (qemu-server) and PVE/LXC.pm (pve-container).
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
helper=$here/pve-clone-patch
[ $# = 2 ] || { echo "usage: $0 QemuServer.pm LXC.pm" >&2; exit 2; }
qemu_original=$1 lxc_original=$2
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
failed=0
name=
check() { if eval "$2"; then :; else echo "FAIL $name: $1"; failed=1; fi; }
marker="pve-moosefs: instant copy"
fresh() {
    rm -rf "$work/case"; mkdir "$work/case"
    q=$work/case/QemuServer.pm l=$work/case/LXC.pm
    install -m 0644 "$qemu_original" "$q"; install -m 0644 "$lxc_original" "$l"
}
run() { "$helper" "$1" "$q" "$l" > "$work/out" 2>&1; }

name="both files"
fresh
check "apply succeeds" 'run apply'
check "QemuServer.pm tries an instant copy" 'grep -q "$marker" "$q"'
check "LXC.pm tries an instant copy" 'grep -q "$marker" "$l"'
check "QemuServer.pm still compiles" 'perl -c "$q" >/dev/null 2>&1'
check "LXC.pm still compiles" 'perl -c "$l" >/dev/null 2>&1'
check "modes are kept" '[ "$(stat -c %a "$q") $(stat -c %a "$l")" = "644 644" ]'
cp "$q" "$work/q.patched"; cp "$l" "$work/l.patched"
check "second apply changes nothing" 'run apply && cmp -s "$work/q.patched" "$q" && cmp -s "$work/l.patched" "$l"'
check "revert restores the exact originals" 'run revert && cmp -s "$qemu_original" "$q" && cmp -s "$lxc_original" "$l"'
check "second revert changes nothing" 'run revert && cmp -s "$qemu_original" "$q" && cmp -s "$lxc_original" "$l"'
check "no stray files" '[ "$(ls -A "$work/case" | tr "\n" " ")" = "LXC.pm QemuServer.pm " ]'

# Upstream changed one file: leave it alone, say what that means, still patch the other.
name="changed QemuServer.pm"
fresh
sed -i 's/print "\$src_drivename " if \$src_drivename;/print "$src_drivename: " if $src_drivename;/' "$q"; cp "$q" "$work/changed"
check "the change was made" '! cmp -s "$qemu_original" "$q"'
check "is an error" '! run apply'
check "warns that copies are slower" 'grep -qi "warning.*QemuServer.pm.*copied the usual way" "$work/out"'
check "leaves it alone" 'cmp -s "$work/changed" "$q"'
check "still patches LXC.pm" 'grep -q "$marker" "$l"'
check "revert restores LXC.pm and leaves QemuServer.pm alone" 'run revert; cmp -s "$lxc_original" "$l" && cmp -s "$work/changed" "$q"'

name="changed LXC.pm"
fresh
sed -i 's/die "cannot copy volumes of type \$mp->{type}\\n"/die "cannot copy a volume of type $mp->{type}\\n"/' "$l"; cp "$l" "$work/changed"
check "the change was made" '! cmp -s "$lxc_original" "$l"'
check "is an error" '! run apply'
check "warns that copies are slower" 'grep -qi "warning.*LXC.pm.*copied the usual way" "$work/out"'
check "leaves it alone" 'cmp -s "$work/changed" "$l"'
check "still patches QemuServer.pm" 'grep -q "$marker" "$q"'

name="broken result"
fresh
mkdir -p "$work/bin"
# A perl that accepts the originals and rejects the patched copies.
cat > "$work/bin/perl" <<'P'
#!/bin/sh
for last; do :; done
! grep -q "pve-moosefs: instant copy" "$last"
P
chmod +x "$work/bin/perl"
check "is refused" '! PATH="$work/bin:$PATH" run apply'
check "leaves both files alone" 'cmp -s "$qemu_original" "$q" && cmp -s "$lxc_original" "$l"'
check "leaves no stray files" '[ "$(ls -A "$work/case" | tr "\n" " ")" = "LXC.pm QemuServer.pm " ]'

name="missing targets"
check "is not an error" '"$helper" apply "$work/none/QemuServer.pm" "$work/none/LXC.pm" >/dev/null 2>&1'

[ $failed = 0 ] && echo "PASS"
exit $failed
