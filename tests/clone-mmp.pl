#!/usr/bin/perl -T
# Proxmox creates container filesystems with ext4's multi-mount protection (MMP).
# A copy of one taken while it is mounted says it is in use, and mounting that
# copy waits for twice the MMP interval, over 40 seconds. Check that clones and
# rollbacks start out as not in use, and that other copies aren't written to.
# Run on a test node: perl -T tests/clone-mmp.pl <MooseFS storage> <unused VM ID>
# Uses that VM ID and the next.
use strict;
use warnings;

BEGIN { $ENV{PATH} = '/usr/sbin:/usr/bin:/sbin:/bin'; delete @ENV{qw(IFS CDPATH ENV BASH_ENV)}; }
use File::Path ();
use Test::More;
use PVE::Storage;
use PVE::Tools qw(run_command);

my $usage = "usage: $0 <MooseFS storage> <unused VM ID>\n";
my ($storeid) = ($ARGV[0] // '') =~ /\A([-\w.]+)\z/ or die $usage;
my ($vmid) = ($ARGV[1] // '') =~ /\A(\d+)\z/ or die $usage;
my $clone_vmid = $vmid + 1;
my $cfg = PVE::Storage::config();
my $scfg = PVE::Storage::storage_config($cfg, $storeid);
die "'$storeid' is not a MooseFS storage\n" if $scfg->{type} ne 'moosefs';
PVE::Storage::activate_storage($cfg, $storeid);

my $class = 'PVE::Storage::Custom::MooseFSPlugin';
my ($root) = $scfg->{path} =~ m{\A(/.+)\z};
for my $id ($vmid, $clone_vmid) { die "VM ID $id is in use\n" if -e "$root/images/$id" }

my $file = sub { my ($id, $name) = $_[0] =~ m{\A(\d+)/([-\w.]+)\z}; return "$root/images/$id/$name" };
my $quiet = sub { run_command($_[0], outfunc => sub { }, errfunc => sub { }) };

# The MMP sequence: "clean" when no one has the filesystem mounted.
my $mmp_state = sub {
    my $out = '';
    run_command(['/usr/sbin/debugfs', '-R', 'dump_mmp', $_[0]], outfunc => sub { $out .= "$_[0]\n" },
        errfunc => sub { });
    my ($sequence) = $out =~ /^sequence:\s*([0-9a-f]+)/m or return 'none';
    return $sequence eq 'ff4d4d50' ? 'clean' : 'in use';
};
my $first_chunk = sub {
    my $chunk;
    run_command(['/usr/bin/mfsfileinfo', $_[0]],
        outfunc => sub { $chunk //= $1 if $_[0] =~ /chunk 0: ([0-9A-F]+)_/ });
    return $chunk;
};

my $mountpoint = "/run/pve-moosefs-test-mmp-$$";
my $loop;
my $mount = sub {
    File::Path::make_path($mountpoint);
    run_command(['/usr/sbin/losetup', '--show', '-f', $_[0]], outfunc => sub { ($loop) = $_[0] =~ m{\A(/dev/loop\d+)\z} });
    run_command(['/usr/bin/mount', $loop, $mountpoint]);
};
my $unmount = sub {
    eval { $quiet->(['/usr/bin/umount', $mountpoint]) };
    eval { $quiet->(['/usr/sbin/losetup', '-d', $loop]) } if $loop;
    undef $loop;
    rmdir($mountpoint);
};

my $source = "$vmid/vm-$vmid-disk-0.raw";
my $plain = "$vmid/vm-$vmid-disk-1.raw";
my @cleanup = ($source, $plain);
my $finished = eval {
    File::Path::make_path("$root/images/$vmid");
    for my $volname ($source, $plain) {
        open(my $fh, '>', $file->($volname)) or die $!;
        truncate($fh, 128 * 1024 * 1024) or die $!;
        close($fh) or die $!;
    }
    # As Proxmox makes a container's root disk
    run_command(['/usr/sbin/mkfs.ext4', '-q', '-O', 'mmp', '-E', 'mmp_update_interval=5', $file->($source)]);
    is($mmp_state->($file->($source)), 'clean', 'a new container filesystem is clean');

    $mount->($file->($source));
    is($mmp_state->($file->($source)), 'in use', 'mounted, it is in use');

    # A clone from the running state
    my $clone = $class->clone_image($scfg, $storeid, $source, $clone_vmid);
    push @cleanup, $clone;
    is($mmp_state->($file->($clone)), 'clean', 'a clone of it is not in use');

    # A snapshot of it, and a clone from that
    $class->volume_snapshot($scfg, $storeid, $source, 'mmp');
    my $snapshot_file = "$root/images/$vmid/snaps/mmp/vm-$vmid-disk-0.raw";
    is($mmp_state->($snapshot_file), 'in use', 'a snapshot keeps it as it was');
    my $from_snapshot = $class->clone_image($scfg, $storeid, $source, $clone_vmid, 'mmp');
    push @cleanup, $from_snapshot;
    is($mmp_state->($file->($from_snapshot)), 'clean', 'a clone of the snapshot is not in use');

    # Proxmox stops a container before rolling it back
    $unmount->();
    $class->volume_snapshot_rollback($scfg, $storeid, $source, 'mmp');
    is($mmp_state->($file->($source)), 'clean', 'a rolled back disk is not in use');
    $class->volume_snapshot_delete($scfg, $storeid, $source, 'mmp');

    # A clean filesystem needs no change, so its copy still shares all its data
    my $clean_copy = $class->clone_image($scfg, $storeid, $source, $clone_vmid);
    push @cleanup, $clean_copy;
    is($first_chunk->($file->($clean_copy)), $first_chunk->($file->($source)),
        'a clone of a clean filesystem shares its first chunk');

    # Anything else, such as a VM disk, is never written
    open(my $fh, '+<', $file->($plain)) or die $!;
    print $fh 'not ext4' x 1024;
    close($fh) or die $!;
    my $plain_copy = $class->clone_image($scfg, $storeid, $plain, $clone_vmid);
    push @cleanup, $plain_copy;
    is($first_chunk->($file->($plain_copy)), $first_chunk->($file->($plain)),
        'a clone of another disk shares its first chunk');
    1;
};
my $error = $@;
$unmount->() if $loop;
for my $volname (reverse @cleanup) {
    eval { $class->deactivate_volume($storeid, $scfg, $volname) };
    eval { $class->free_image($storeid, $scfg, $volname, 0, 'raw') };
    diag("cleanup of $volname: $@") if $@;
}
File::Path::remove_tree("$root/images/$_") for $vmid, $clone_vmid;
ok($finished, 'the test finished') or diag($error);
done_testing();
