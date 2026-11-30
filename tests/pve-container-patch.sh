#!/bin/bash
# Usage: tests/pve-container-patch.sh LXC.pm...
# Checks the #50 patch helper against unmodified copies of PVE/API2/LXC.pm.
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
helper=$here/pve-container-patch
[ $# -gt 0 ] || { echo "usage: $0 LXC.pm..." >&2; exit 2; }
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
failed=0
check() { if eval "$2"; then :; else echo "FAIL $name: $1"; failed=1; fi; }

for original in "$@"; do
    name=$original
    dir=$work/case; rm -rf "$dir"; mkdir "$dir"; f=$dir/LXC.pm
    install -m 0644 "$original" "$f"

    check "apply succeeds" '"$helper" apply "$f" >/dev/null 2>&1'
    check "apply changes the file" '! cmp -s "$original" "$f"'
    check "deactivation now precedes the config update" 'grep -q "The destination must be ready before the config switches to it" "$f"'
    check "mode is kept" '[ "$(stat -c %a "$f")" = 644 ]'
    cp "$f" "$work/patched"
    check "second apply succeeds" '"$helper" apply "$f" >/dev/null 2>&1'
    check "second apply changes nothing" 'cmp -s "$work/patched" "$f"'
    check "revert succeeds" '"$helper" revert "$f" >/dev/null 2>&1'
    check "revert restores the exact original" 'cmp -s "$original" "$f"'
    check "second revert succeeds" '"$helper" revert "$f" >/dev/null 2>&1'
    check "second revert changes nothing" 'cmp -s "$original" "$f"'

    # Upstream changed the code: refuse, warn and leave the file alone.
    sed -i 's/my $new_volid/my $other_volid/; s/\$mpdata->{volume} = \$new_volid;/$mpdata->{volume} = $changed;/' "$f"
    cp "$f" "$work/changed"
    check "mismatch is an error" '! "$helper" apply "$f" >/dev/null 2>"$work/err"'
    check "mismatch warns" 'grep -qi warning "$work/err"'
    check "mismatch leaves the file alone" 'cmp -s "$work/changed" "$f"'

    check "no stray files" '[ "$(ls -A "$dir")" = LXC.pm ]'
done

name="broken result"
first=$1
dir=$work/broken; mkdir "$dir"; f=$dir/LXC.pm; install -m 0644 "$1" "$f"; mkdir "$work/bin"
# A perl that accepts the original and rejects the patched copy.
cat > "$work/bin/perl" <<'P'
#!/bin/sh
for last; do :; done
! grep -q "The destination must be ready" "$last"
P
chmod +x "$work/bin/perl"
check "rejects a patch that breaks the syntax" '! PATH="$work/bin:$PATH" "$helper" apply "$f" >/dev/null 2>&1'
check "leaves the file alone" 'cmp -s "$first" "$f"'
check "leaves no stray files" '[ "$(ls -A "$dir")" = LXC.pm ]'

name="missing target"
check "is not an error" '"$helper" apply "$work/none/LXC.pm" >/dev/null 2>&1'

[ $failed = 0 ] && echo "PASS $# file(s)"
exit $failed
