#!/usr/bin/perl -T
# Check that activating a disk never uses an outdated NBD mapping.
# Run on a test node: perl -T tests/nbd-mapping.pl <NBD storage> <unused VM ID>
use strict;
use warnings;

BEGIN { $ENV{PATH} = '/usr/sbin:/usr/bin:/sbin:/bin'; delete @ENV{qw(IFS CDPATH ENV BASH_ENV)}; }
use Fcntl qw(O_RDONLY);
use Test::More;
use PVE::Storage;
use PVE::Tools qw(run_command);

my ($storeid) = ($ARGV[0] // '') =~ /\A([-\w.]+)\z/ or die "usage: $0 <NBD storage> <unused VM ID>\n";
my ($vmid) = ($ARGV[1] // '') =~ /\A(\d+)\z/ or die "usage: $0 <NBD storage> <unused VM ID>\n";
my $cfg = PVE::Storage::config();
my $scfg = PVE::Storage::storage_config($cfg, $storeid);
die "'$storeid' is not a MooseFS NBD storage\n" if $scfg->{type} ne 'moosefs' || !$scfg->{mfsbdev};
PVE::Storage::activate_storage($cfg, $storeid);

my $class = 'PVE::Storage::Custom::MooseFSPlugin';
my $mfs_path = "/images/$vmid/vm-$vmid-disk-0.raw";
my ($root) = $scfg->{path} =~ m{\A(/.+)\z};
my ($dir, $file) = ("$root/images/$vmid", "$root$mfs_path");
die "VM ID $vmid is in use\n" if -e $dir;
my $volid = "$storeid:$vmid/vm-$vmid-disk-0.raw";
my $size = 32 * 1024 * 1024;

my $bdev = sub {
    my ($op, @args) = @_;
    run_command($class->can('mfsbdev_command')->($scfg, $op, @args), outfunc => sub { }, errfunc => sub { });
};
my $mapped = sub { scalar $class->can('moosefs_bdev_find_mapping')->($scfg, $mfs_path) };
my $activate = sub { eval { PVE::Storage::activate_volumes($cfg, [$volid]); 1 } };
my $write = sub {
    my ($path, $data) = @_;
    open(my $fh, '>', $path) or die "cannot create $path: $!\n";
    print $fh $data;
    truncate($fh, $size) or die $!;
    close($fh) or die $!;
};
my $recreate = sub { unlink($file); $write->($file, $_[0]) };
my $rollback = sub {
    $write->("$dir/copy", $_[0]);
    run_command(['/usr/bin/mfsmakesnapshot', '-o', "$dir/copy", $file]);
    unlink("$dir/copy");
};
my $read = sub {
    my $out = '';
    run_command(['/usr/bin/dd', 'bs=4096', 'count=1', 'status=none', @_], outfunc => sub { $out .= shift });
    return substr($out, 0, 8);
};
# The device must hold the current data, and writes must reach the current file.
my $check_io = sub {
    my ($expected, $name) = @_;
    my $device = $mapped->() // return fail("$name: mapped");
    is($read->("if=$device", 'iflag=direct'), $expected, "$name: reads the current file");
    run_command("printf WRITTEN1 | dd of=$device bs=4096 seek=4 conv=sync,fsync oflag=direct status=none");
    is($read->("if=$file", 'skip=4'), 'WRITTEN1', "$name: writes reach the current file");
};

mkdir($dir) or die "cannot create $dir: $!\n";
my $finished = eval {
    $recreate->('ORIGINAL');
    ok($activate->(), 'activate a new disk') or diag($@);
    $check_io->('ORIGINAL', 'new');

    for my $case (['recreated', $recreate, 'RECREATE'], ['rolled back', $rollback, 'ROLLBACK']) {
        my ($name, $replace, $data) = @$case;
        $replace->($data);
        isnt($read->('if=' . $mapped->(), 'iflag=direct'), $data, "$name: the leftover mapping is outdated");
        ok($activate->(), "$name: activate it") or diag($@);
        $check_io->($data, $name);
    }

    # A mapping the plugin did not make.
    $bdev->('unmap', '-f', $mfs_path);
    $bdev->('map', '-f', $mfs_path, '-s', $size);
    $recreate->('INJECTED');
    ok($activate->(), 'made by hand: activate it') or diag($@);
    $check_io->('INJECTED', 'made by hand');

    # A running guest must keep its mapping. Compare the link, which is made
    # again for every mapping.
    my $id = sub {
        my ($link) = grep { (readlink($_) // '') eq $mapped->() } glob('/dev/mfs/*');
        return join(' ', (lstat($link))[0, 1, 10]);
    };
    sysopen(my $busy, $mapped->(), O_RDONLY) or die $!;
    my $before = $id->();
    ok($activate->(), 'in use: activate it') or diag($@);
    is($id->(), $before, 'in use: the mapping is kept');

    # If its file was replaced, refuse to use it, but don't take it away.
    $recreate->('REPLACED');
    ok(!$activate->(), 'in use and replaced: activation fails');
    like($@, qr/in use by/, 'in use and replaced: the error says why');
    is($id->(), $before, 'in use and replaced: the mapping is kept');
    close($busy);
    ok($activate->(), 'replaced and no longer in use: activate it') or diag($@);
    $check_io->('REPLACED', 'replaced and no longer in use');

    # Another process may be about to open this device, so don't remap it.
    $before = $id->();
    ok($activate->(), 'current and not in use: activate it') or diag($@);
    is($id->(), $before, 'current and not in use: the mapping is kept');

    # The kernel caches what it reads, but another node can change the same file.
    $read->('if=' . $mapped->());
    run_command("printf CHANGED1 | dd of=$file bs=4096 conv=notrunc,sync,fsync status=none");
    is($read->('if=' . $mapped->()), 'REPLACED', 'changed elsewhere: the cache is out of date');
    ok($activate->(), 'changed elsewhere: activate it') or diag($@);
    is($id->(), $before, 'changed elsewhere: the mapping is kept');
    is($read->('if=' . $mapped->()), 'CHANGED1', 'changed elsewhere: normal reads see the new data');

    # Some callers look up the path without activating the disk, such as
    # destroying a VM. They must not get a device for a replaced file either.
    my $path = sub { eval { scalar PVE::Storage::path($cfg, $volid) } };
    for my $case (['same size', $size, 'LOOKUP01'], ['other size', 2 * $size, 'LOOKUP02']) {
        my ($name, $new_size, $data) = @$case;
        $recreate->($data);
        truncate($file, $new_size) or die $!;
        my $device = $path->() or diag($@);
        is($read->("if=$device", 'iflag=direct'), $data, "path, replaced at the $name: the device holds the current file");
        is(-s $file, $new_size, "path, replaced at the $name: the file keeps its size");
    }
    sysopen($busy, $mapped->(), O_RDONLY) or die $!;
    $recreate->('LOOKUP03');
    ok(!$path->(), 'path, replaced and in use: the lookup fails');
    like($@, qr/in use by/, 'path, replaced and in use: the error says why');
    close($busy);

    # Something else may still be using it, such as a parallel clone.
    sysopen($busy, $mapped->(), O_RDONLY) or die $!;
    ok(!eval { $class->deactivate_volume($storeid, $scfg, "$vmid/vm-$vmid-disk-0.raw"); 1 },
        'in use: deactivation fails');
    like($@, qr/in use by/, 'in use: the error says why');
    ok($mapped->(), 'in use: deactivation keeps the mapping');
    close($busy);

    PVE::Storage::deactivate_volumes($cfg, [$volid]);
    ok(!$mapped->(), 'deactivation removes the mapping');

    # Storage checks remove mappings of deleted disks, but only unused ones.
    $activate->() or die $@;
    my $check_storage = sub { $class->activate_storage($storeid, $scfg, {}) };
    $check_storage->();
    ok($mapped->(), 'a storage check keeps the mapping of an existing disk');
    sysopen($busy, $mapped->(), O_RDONLY) or die $!;
    unlink($file) or die $!;
    $check_storage->();
    ok($mapped->(), 'deleted disk: the mapping is kept while it is in use');
    close($busy);
    {
        local $scfg->{path} = "$dir/missing";
        $class->can('moosefs_bdev_remove_deleted')->($scfg);
    }
    ok($mapped->(), 'deleted disk: nothing is removed if the storage cannot be read');
    # PVE's regular checks may remove it first.
    $check_storage->();
    ok(!$mapped->(), 'deleted disk: the unused mapping is removed');
    1;
};
my $error = $@;
eval { $bdev->('unmap', '-f', $mfs_path) if $mapped->() };
unlink($file, "$dir/copy");
rmdir($dir);
ok($finished, 'the test finished') or diag($error);
done_testing();
