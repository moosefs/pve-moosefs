#!/usr/bin/perl -T
# Check that deleting a disk never pulls its device from under a process using it.
# Run on a test node: perl -T tests/nbd-free.pl <NBD storage> <unused VM ID>
use strict;
use warnings;

BEGIN { $ENV{PATH} = '/usr/sbin:/usr/bin:/sbin:/bin'; delete @ENV{qw(IFS CDPATH ENV BASH_ENV)}; }
use Fcntl qw(O_RDONLY);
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
my $file = "$root$mfs_path";
my $mapped = sub { scalar $class->can('moosefs_bdev_find_mapping')->($scfg, $mfs_path) };
my $free = sub { eval { $class->free_image($storeid, $scfg, $volname, 0, 'raw'); 1 } };

File::Path::make_path($dir);
my $finished = eval {
    open(my $fh, '>', $file) or die $!;
    truncate($fh, 32 * 1024 * 1024) or die $!;
    close($fh) or die $!;
    PVE::Storage::activate_volumes($cfg, ["$storeid:$volname"]);

    sysopen(my $busy, $mapped->(), O_RDONLY) or die $!;
    ok(!$free->(), 'in use: deleting the disk fails');
    like($@, qr/in use by/, 'in use: the error says why');
    ok(-e $file, 'in use: the file is kept');
    ok($mapped->(), 'in use: the mapping is kept');
    close($busy);

    ok($free->(), 'no longer in use: deleting the disk works') or diag($@);
    ok(!-e $file, 'the file is gone');
    ok(!$mapped->(), 'and so is the mapping');
    1;
};
my $error = $@;
eval { $class->can('moosefs_bdev_unmap_verified')->($scfg, $mfs_path) };
File::Path::remove_tree($dir);
ok($finished, 'the test finished') or diag($error);
done_testing();
