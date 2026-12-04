#!/usr/bin/perl -T
# Check that a disk on an NBD storage never silently uses its file instead.
# Run on a test node: perl -T tests/nbd-map-failure.pl <NBD storage> <unused VM ID>
use strict;
use warnings;

BEGIN { $ENV{PATH} = '/usr/sbin:/usr/bin:/sbin:/bin'; delete @ENV{qw(IFS CDPATH ENV BASH_ENV)}; }
use File::Path ();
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
my $mapped = sub { scalar $class->can('moosefs_bdev_find_mapping')->($_[0] // $scfg, $mfs_path) };
my $create = sub {
    my ($file, $size) = @_;
    File::Path::make_path($1) if $file =~ m{\A(.+)/[^/]+\z};
    open(my $fh, '>', $file) or die "cannot create $file: $!\n";
    truncate($fh, $size) or die $!;
    close($fh) or die $!;
};

my $finished = eval {
    # Disks that are never mapped keep using their file.
    is(scalar $class->path($scfg, $volname, $storeid), "$dir/vm-$vmid-disk-0.raw",
        'a disk that does not exist yet: path is its file');
    $create->("$dir/vm-$vmid-disk-0.raw", 4 * 1024 * 1024);
    is(scalar $class->path($scfg, $volname, $storeid), "$dir/vm-$vmid-disk-0.raw",
        'a small disk: path is its file');
    unlink("$dir/vm-$vmid-disk-0.raw") or die $!;

    # The mount shows a disk the NBD bridge can't open, as when they don't agree.
    # mfsbdev fails, and the disk must not quietly use the file instead.
    my $other = "$dir/other";
    $create->("$other/images/$vmid/vm-$vmid-disk-0.raw", 32 * 1024 * 1024);
    my $broken = { %$scfg, path => $other };

    ok(!eval { $class->activate_volume($storeid, $broken, $volname); 1 },
        'mapping fails: activation fails');
    like($@, qr/\Q$storeid:$volname\E/, 'mapping fails: the error names the disk');
    like($@, qr/mfsbdev/, 'mapping fails: the error includes what mfsbdev said');

    my $path = eval { scalar $class->path($broken, $volname, $storeid) };
    ok(!defined($path), 'mapping fails: path fails instead of returning the file')
        or diag("path returned $path");
    like($@, qr/\Q$storeid:$volname\E/, 'mapping fails: the path error names the disk');
    ok(!$mapped->(), 'mapping fails: nothing is left mapped');
    # mfsbdev creates a missing file when it is given a size.
    ok(!-e "$dir/vm-$vmid-disk-0.raw", 'mapping fails: no empty disk is created');

    # A bridge that can't reach its master must say why, not just that it failed.
    my $unreachable = { %$scfg, mfsport => 1, mfsnbdlink => "/run/pve-moosefs-test-$$.sock" };
    ok(!eval { $class->can('moosefs_start_bdev')->($unreachable); 1 }, 'bridge fails: starting it fails');
    like($@, qr/can't connect to master/, 'bridge fails: the error includes what mfsbdev said');
    1;
};
my $error = $@;
eval { $class->can('moosefs_bdev_unmap_verified')->($scfg, $mfs_path) };
File::Path::remove_tree($dir);
ok($finished, 'the test finished') or diag($error);
done_testing();
