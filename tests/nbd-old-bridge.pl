#!/usr/bin/perl -T
# Check that disks can still be activated while an older mfsbdev serves them, as
# after upgrading from a version that used the system's mfsbdev.
# Run on a test node: perl -T tests/nbd-old-bridge.pl <NBD storage> <unused VM ID>
use strict;
use warnings;

BEGIN { $ENV{PATH} = '/usr/sbin:/usr/bin:/sbin:/bin'; delete @ENV{qw(IFS CDPATH ENV BASH_ENV)}; }
use Fcntl qw(O_RDONLY);
use File::Path ();
use Test::More;
use PVE::Storage;
use PVE::Tools qw(run_command);

my ($storeid) = ($ARGV[0] // '') =~ /\A([-\w.]+)\z/ or die "usage: $0 <NBD storage> <unused VM ID>\n";
my ($vmid) = ($ARGV[1] // '') =~ /\A(\d+)\z/ or die "usage: $0 <NBD storage> <unused VM ID>\n";
plan skip_all => 'needs the system mfsbdev in /usr/sbin' if !-x '/usr/sbin/mfsbdev';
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
my $size = 32 * 1024 * 1024;

# Start the older daemon on its own socket for the same MooseFS folder.
my $socket = "/run/pve-moosefs-old-bridge-$$.sock";
my $old = { %$scfg, mfsnbdlink => $socket };
my ($master) = ($scfg->{mfsmaster} // 'mfsmaster') =~ /\A([-\w.:]+)\z/;
my ($folder) = ($scfg->{mfssubfolder} // '/') =~ /\A([-\w.\/]+)\z/;
my ($password) = ($class->can('moosefs_password')->($storeid, $scfg) // '') =~ /\A(.*)\z/s;
run_command(['/usr/sbin/mfsbdev', 'start', '-l', $socket, '-H', $master, '-S', $folder,
    (length($password) ? ('-p', $password) : ()),
    (defined($scfg->{mfsport}) ? ('-P', $scfg->{mfsport} =~ /\A(\d+)\z/) : ())],
    outfunc => sub { }, errfunc => sub { });

my $mapped = sub { scalar $class->can('moosefs_bdev_find_mapping')->($old, $mfs_path) };
my $activate = sub { eval { $class->activate_volume($storeid, $old, $volname); 1 } };
my $write = sub {
    open(my $fh, '>', $file) or die "cannot create $file: $!\n";
    print $fh $_[0];
    truncate($fh, $size) or die $!;
    close($fh) or die $!;
};
my $read = sub {
    my $out = '';
    run_command(['/usr/bin/dd', 'bs=4096', 'count=1', 'status=none', 'iflag=direct', "if=$_[0]"],
        outfunc => sub { $out .= shift });
    return substr($out, 0, 8);
};
# Links are made again for every mapping, so they tell mappings apart.
my $id = sub {
    my $device = $mapped->() // return '';
    my ($link) = grep { (readlink($_) // '') eq $device } glob('/dev/mfs/*');
    return join(' ', (lstat($link))[0, 1, 10]);
};

File::Path::make_path($dir);
my $finished = eval {
    $write->('ORIGINAL');
    ok($activate->(), 'activate a disk') or diag($@);
    my (undef, $inode) = $class->can('moosefs_bdev_find_mapping')->($old, $mfs_path);
    SKIP: {
        skip 'this system mfsbdev reports the open file', 1 if defined $inode;
        ok(!defined($inode), 'the older daemon does not say which file it has open');
    }
    is($read->($mapped->()), 'ORIGINAL', 'the device has the data');

    # A container start activates its disk twice.
    ok($activate->(), 'activate it again, unused') or diag($@);
    is($read->($mapped->()), 'ORIGINAL', 'the device still has the data');

    # Nothing can be checked, but a running guest must keep its device.
    sysopen(my $busy, $mapped->(), O_RDONLY) or die $!;
    my $before = $id->();
    ok($activate->(), 'activate it while in use') or diag($@);
    is($id->(), $before, 'in use: the mapping is kept');
    close($busy);

    # Unused, it is mapped again, so a replaced file is never served.
    unlink($file) or die $!;
    $write->('REPLACED');
    ok($activate->(), 'replaced and unused: activate it') or diag($@);
    is($read->($mapped->()), 'REPLACED', 'replaced and unused: the device has the new data');
    1;
};
my $error = $@;
eval { $class->can('moosefs_bdev_unmap_verified')->($old, $mfs_path) };
eval { run_command(['/usr/sbin/mfsbdev', 'stop', '-l', $socket], outfunc => sub { }, errfunc => sub { }) };
File::Path::remove_tree($dir);
ok($finished, 'the test finished') or diag($error);
done_testing();
