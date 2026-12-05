#!/usr/bin/perl -T
# Check that deactivating a disk doesn't take it from a process that is about
# to open it, such as a parallel clone that has just asked for its path.
# Run on a test node: perl -T tests/nbd-lease.pl <NBD storage> <unused VM ID>
use strict;
use warnings;

BEGIN { $ENV{PATH} = '/usr/sbin:/usr/bin:/sbin:/bin'; delete @ENV{qw(IFS CDPATH ENV BASH_ENV)}; }
use File::Path ();
use POSIX ();
use Test::More;
use PVE::Storage;

my ($storeid) = ($ARGV[0] // '') =~ /\A([-\w.]+)\z/ or die "usage: $0 <NBD storage> <unused VM ID>\n";
my ($vmid) = ($ARGV[1] // '') =~ /\A(\d+)\z/ or die "usage: $0 <NBD storage> <unused VM ID>\n";
my $cfg = PVE::Storage::config();
my $scfg = PVE::Storage::storage_config($cfg, $storeid);
die "'$storeid' is not a MooseFS NBD storage\n" if $scfg->{type} ne 'moosefs' || !$scfg->{mfsbdev};
PVE::Storage::activate_storage($cfg, $storeid);

my $class = 'PVE::Storage::Custom::MooseFSPlugin';
my ($root) = $scfg->{path} =~ m{\A(/.+)\z};
my $dir = "$root/images/$vmid";
die "VM ID $vmid is in use\n" if -e $dir;
my $volname = "$vmid/vm-$vmid-disk-0.raw";
my $mfs_path = "/images/$vmid/vm-$vmid-disk-0.raw";
my $mapped = sub { scalar $class->can('moosefs_bdev_find_mapping')->($scfg, $mfs_path) };
my $deactivate = sub { eval { $class->deactivate_volume($storeid, $scfg, $volname); 1 } };

# Another process asks for the disk's path, then waits until told to exit.
my $other_process = sub {
    pipe(my $ready_r, my $ready_w) or die $!;
    pipe(my $exit_r, my $exit_w) or die $!;
    my $pid = fork() // die "cannot fork: $!\n";
    if (!$pid) {
        close($ready_r);
        close($exit_w);
        my $ok = eval { $class->path($scfg, $volname, $storeid); 1 };
        print $ready_w ($ok ? "ok\n" : "failed: $@");
        close($ready_w);
        <$exit_r>;
        POSIX::_exit(0);
    }
    close($ready_w);
    close($exit_r);
    my $said = <$ready_r>;
    is($said, "ok\n", 'another process gets the path');
    return ($pid, sub { close($exit_w); waitpid($pid, 0) });
};

File::Path::make_path($dir);
my $finished = eval {
    open(my $fh, '>', "$dir/vm-$vmid-disk-0.raw") or die $!;
    truncate($fh, 32 * 1024 * 1024) or die $!;
    close($fh) or die $!;

    PVE::Storage::activate_volumes($cfg, ["$storeid:$volname"]);
    ok($mapped->(), 'the disk is mapped');
    ok($deactivate->(), 'a process can deactivate a disk it activated itself') or diag($@);
    ok(!$mapped->(), 'and that removes the mapping');

    my ($pid, $stop) = $other_process->();
    ok(!$deactivate->(), 'just after another process got the path: deactivation fails');
    like($@, qr/about to be used by process $pid/, 'the error names that process');
    ok($mapped->(), 'and the mapping is kept');

    # A process that is gone can't open the device any more.
    $stop->();
    ok($deactivate->(), 'once that process has exited: deactivation works') or diag($@);
    ok(!$mapped->(), 'and that removes the mapping');

    # Proxmox commands get a disk's path, then do the work in a child task, which
    # deactivates the disk when it's done, as "qm disk move --delete" does.
    PVE::Storage::activate_volumes($cfg, ["$storeid:$volname"]);
    ok(eval { $class->path($scfg, $volname, $storeid); 1 }, 'this process gets the path') or diag($@);
    pipe(my $result_r, my $result_w) or die $!;
    my $child = fork() // die "cannot fork: $!\n";
    if (!$child) {
        close($result_r);
        print $result_w ($deactivate->() ? "ok\n" : "failed: $@");
        close($result_w);
        POSIX::_exit(0);
    }
    close($result_w);
    my $said = <$result_r> // 'no answer';
    waitpid($child, 0);
    is($said, "ok\n", 'its own child task can deactivate it');
    ok(!$mapped->(), 'and that removes the mapping');

    # Past the lease time, the process is no longer about to open it.
    ($pid, $stop) = $other_process->();
    my $leases = $class->can('moosefs_bdev_lease_dir')->();
    my @files = map { /\A(.+)\z/ } glob("$leases/*_images_${vmid}_vm-$vmid-disk-0.raw.*");
    ok(scalar(@files), 'the path is recorded');
    utime(time() - 3600, time() - 3600, @files);
    ok($deactivate->(), 'after the lease time: deactivation works') or diag($@);
    ok(!$mapped->(), 'and that removes the mapping');
    $stop->();
    1;
};
my $error = $@;
eval { $class->can('moosefs_bdev_unmap_verified')->($scfg, $mfs_path) };
File::Path::remove_tree($dir);
ok($finished, 'the test finished') or diag($error);
done_testing();
