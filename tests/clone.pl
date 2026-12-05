#!/usr/bin/perl -T
# Check that clones and templates are instant MooseFS copies that share data with
# their source until either is written, and never depend on it.
# Run on a test node: perl -T tests/clone.pl <NBD storage> <other MooseFS storage> <unused VM ID>
# Uses the VM IDs <ID> to <ID>+2.
use strict;
use warnings;

BEGIN { $ENV{PATH} = '/usr/sbin:/usr/bin:/sbin:/bin'; delete @ENV{qw(IFS CDPATH ENV BASH_ENV)}; }
use Fcntl qw(O_RDONLY O_WRONLY);
use File::Path ();
use Test::More;
use PVE::Storage;
use PVE::Storage::Common;
use PVE::Tools qw(run_command);

my $usage = "usage: $0 <NBD storage> <other MooseFS storage> <unused VM ID>\n";
my ($storeid) = ($ARGV[0] // '') =~ /\A([-\w.]+)\z/ or die $usage;
my ($otherid) = ($ARGV[1] // '') =~ /\A([-\w.]+)\z/ or die $usage;
my ($vmid) = ($ARGV[2] // '') =~ /\A(\d+)\z/ or die $usage;
my ($clone_vmid, $base_vmid) = ($vmid + 1, $vmid + 2);
my $cfg = PVE::Storage::config();
my $scfg = PVE::Storage::storage_config($cfg, $storeid);
die "'$storeid' is not a MooseFS NBD storage\n" if $scfg->{type} ne 'moosefs' || !$scfg->{mfsbdev};
die "'$otherid' is not another MooseFS storage\n"
    if $otherid eq $storeid || PVE::Storage::storage_config($cfg, $otherid)->{type} ne 'moosefs';
PVE::Storage::activate_storage($cfg, $storeid);

my $class = 'PVE::Storage::Custom::MooseFSPlugin';
my ($root) = $scfg->{path} =~ m{\A(/.+)\z};
for my $id ($vmid, $clone_vmid, $base_vmid) {
    die "VM ID $id is in use\n" if -e "$root/images/$id";
}
my $size = 64 * 1024 * 1024;

# Names. These need no MooseFS.
my @parsed = $class->parse_volname("$vmid/base-$vmid-disk-0.raw");
is_deeply([@parsed[0, 1, 2, 5, 6]], ['images', "base-$vmid-disk-0.raw", $vmid, 1, 'raw'],
    'a template disk is recognised as one');
@parsed = $class->parse_volname("$vmid/vm-$vmid-disk-0.raw");
ok(!$parsed[5], 'an ordinary disk is not a template disk');
@parsed = $class->parse_volname("$vmid/base-$vmid-disk-0.qcow2/$clone_vmid/vm-$clone_vmid-disk-0.qcow2");
is_deeply([@parsed[1 .. 4, 6]],
    ["vm-$clone_vmid-disk-0.qcow2", $clone_vmid, "base-$vmid-disk-0.qcow2", $vmid, 'qcow2'],
    'a linked qcow2 clone names its template disk');
ok(PVE::Storage::Common::is_guest_vtype($parsed[0]), 'and is a guest disk');

my $file = sub { my ($volname) = @_; my ($id, $name) = $volname =~ m{\A(\d+)/([-\w.]+)\z}; return "$root/images/$id/$name" };
my $write = sub {
    my ($path, $text) = @_;
    sysopen(my $fh, $path, O_WRONLY) or die "cannot open $path: $!\n";
    syswrite($fh, $text) // die $!;
    close($fh) or die $!;
};
my $read = sub {
    my ($path) = @_;
    my $out = '';
    run_command(['/usr/bin/dd', 'bs=4096', 'count=1', 'status=none', 'iflag=direct', "if=$path"],
        outfunc => sub { $out .= shift });
    return substr($out, 0, 8);
};
my $first_chunk = sub {
    my ($path) = @_;
    my $chunk;
    run_command(['/usr/bin/mfsfileinfo', $path], outfunc => sub { $chunk //= $1 if $_[0] =~ /chunk 0: ([0-9A-F]+)_/ });
    return $chunk // die "no chunk for $path\n";
};
my $flags = sub {
    my ($path) = @_;
    my $out = '';
    run_command(['/usr/bin/mfsgeteattr', $path], outfunc => sub { $out .= shift });
    return $out =~ /:\s*(\S+)\s*\z/ ? $1 : $out;
};
my $device = sub { scalar $class->can('moosefs_bdev_find_mapping')->($scfg, $_[0]) };
my $read_only = sub {
    my $out = '';
    run_command(['/usr/sbin/blockdev', '--getro', $_[0]], outfunc => sub { $out .= shift });
    return $out =~ /1/ ? 1 : 0;
};

my $source = "$vmid/vm-$vmid-disk-0.raw";
my @cleanup = ($source);
my $finished = eval {
    is($class->alloc_image($storeid, $scfg, $vmid, 'raw', "vm-$vmid-disk-0.raw", $size / 1024), $source,
        'make a source disk');
    $write->($file->($source), 'ORIGINAL');

    # From the current disk
    my $clone = $class->clone_image($scfg, $storeid, $source, $clone_vmid);
    push @cleanup, $clone;
    is($clone, "$clone_vmid/vm-$clone_vmid-disk-0.raw", 'a clone is an ordinary disk of the new guest');
    is($first_chunk->($file->($clone)), $first_chunk->($file->($source)), 'it shares its data instead of copying it');
    is($read->($file->($clone)), 'ORIGINAL', 'it has the data');
    is($flags->($file->($clone)), '-', 'it has no MooseFS flags');
    ok((stat($file->($clone)))[2] & 0200, 'it can be written');
    $write->($file->($source), 'CHANGED!');
    is($read->($file->($clone)), 'ORIGINAL', 'writing the source does not change the clone');
    $write->($file->($clone), 'CLONED!!');
    is($read->($file->($source)), 'CHANGED!', 'writing the clone does not change the source');

    # From a snapshot
    $class->volume_snapshot($scfg, $storeid, $source, 'before');
    $write->($file->($source), 'LATER!!!');
    my $from_snap = $class->clone_image($scfg, $storeid, $source, $clone_vmid, 'before');
    push @cleanup, $from_snap;
    is($from_snap, "$clone_vmid/vm-$clone_vmid-disk-1.raw", 'clone a snapshot: it gets the next free name');
    is($read->($file->($from_snap)), 'CHANGED!', 'clone a snapshot: it has the snapshot data');
    $class->volume_snapshot_delete($scfg, $storeid, $source, 'before');

    # From a disk in use
    $class->activate_volume($storeid, $scfg, $source);
    my $used = $device->("/images/$vmid/vm-$vmid-disk-0.raw");
    sysopen(my $busy, $used, O_RDONLY) or die $!;
    my $from_busy = eval { $class->clone_image($scfg, $storeid, $source, $clone_vmid) };
    ok($from_busy, 'a disk in use can be cloned') or diag($@);
    push @cleanup, $from_busy if $from_busy;
    close($busy);
    is($read->($file->($from_busy)), 'LATER!!!', 'in use: the clone has the data');

    # A clone is used like any disk
    $class->activate_volume($storeid, $scfg, $clone);
    my $clone_device = $device->("/images/$clone_vmid/vm-$clone_vmid-disk-0.raw");
    like($clone_device // '', qr{\A/dev/nbd\d+\z}, 'a clone is mapped like any disk');
    is($read->($clone_device), 'CLONED!!', 'and its device has its data');
    $class->deactivate_volume($storeid, $scfg, $clone);

    # Templates
    $class->deactivate_volume($storeid, $scfg, $source);
    my $base = $class->create_base($storeid, $scfg, $source);
    @cleanup = grep { $_ ne $source } @cleanup;
    push @cleanup, $base;
    is($base, "$vmid/base-$vmid-disk-0.raw", 'make a template disk');
    ok(!-e $file->($source), 'the disk is renamed');
    is($flags->($file->($base)), 'immutable', 'the template disk is protected');
    ok(!eval { $write->($file->($base), 'BROKEN!!'); 1 }, 'it cannot be written');
    $class->activate_volume($storeid, $scfg, $base);
    my $base_device = $device->("/images/$vmid/base-$vmid-disk-0.raw");
    like($base_device // '', qr{\A/dev/nbd\d+\z}, 'it can be mapped');
    is($read_only->($base_device), 1, 'read-only');
    is($read->($base_device), 'LATER!!!', 'with its data');
    $class->deactivate_volume($storeid, $scfg, $base);

    my $from_base = $class->clone_image($scfg, $storeid, $base, $base_vmid);
    push @cleanup, $from_base;
    is($from_base, "$base_vmid/vm-$base_vmid-disk-0.raw", 'clone a template disk');
    is($first_chunk->($file->($from_base)), $first_chunk->($file->($base)), 'it shares the template data');
    is($flags->($file->($from_base)), '-', 'it is not protected');
    $write->($file->($from_base), 'MINE!!!!');
    is($read->($file->($from_base)), 'MINE!!!!', 'it can be written');
    # The kernel keeps a device's read-only flag after it's unmapped.
    $class->activate_volume($storeid, $scfg, $from_base);
    my $reused = $device->("/images/$base_vmid/vm-$base_vmid-disk-0.raw");
    is($reused, $base_device, "the template's device is used again");
    is($read_only->($reused), 0, 'and is writable for an ordinary disk');
    $class->deactivate_volume($storeid, $scfg, $from_base);

    ok(eval { $class->free_image($storeid, $scfg, $base, 1, 'raw'); 1 }, 'the template disk can be deleted')
        or diag($@);
    @cleanup = grep { $_ ne $base } @cleanup;
    ok(!-e $file->($base), 'it is gone');
    is($read->($file->($from_base)), 'MINE!!!!', 'its clone is not affected');

    # The entry point the Proxmox patches use
    my $instant = $class->can('instant_copy');
    ok($instant, 'instant_copy exists') or die "no instant_copy\n";
    my $copy = $instant->($cfg, "$storeid:$clone", undef, undef, undef, $base_vmid, 'scsi0');
    push @cleanup, $copy =~ s/\A\Q$storeid\E://r if defined($copy);
    is($copy, "$storeid:$base_vmid/vm-$base_vmid-disk-1.raw", 'instant copy on the same storage');
    is($first_chunk->($file->($copy =~ s/\A\Q$storeid\E://r)), $first_chunk->($file->($clone)),
        'it shares the data');
    is($instant->($cfg, "$storeid:$clone", undef, $storeid, 'raw', $base_vmid, 'scsi1') =~ s/\A\Q$storeid\E://r,
        "$base_vmid/vm-$base_vmid-disk-2.raw", 'naming the same storage and raw is the same');
    push @cleanup, "$base_vmid/vm-$base_vmid-disk-2.raw";
    is($instant->($cfg, "$storeid:$clone", undef, $otherid, undef, $base_vmid, 'scsi2'), undef,
        'not to another storage');
    is($instant->($cfg, "$storeid:$clone", undef, undef, 'qcow2', $base_vmid, 'scsi2'), undef,
        'not to another format');
    is($instant->($cfg, "$storeid:$clone", undef, undef, undef, $base_vmid, 'efidisk0'), undef,
        'not to an EFI disk');
    is($instant->($cfg, "$storeid:$clone", undef, undef, undef, $base_vmid, 'tpmstate0'), undef,
        'not to a TPM state');
    is($instant->($cfg, "$storeid:$clone_vmid/vm-$clone_vmid-cloudinit.raw", undef, undef, undef, $base_vmid, 'ide2'),
        undef, 'not for a cloud-init disk');
    is($instant->($cfg, 'local:iso/none.iso', undef, undef, undef, $base_vmid, 'scsi2'), undef,
        'not from another storage type');
    1;
};
my $error = $@;
for my $volname (reverse @cleanup) {
    eval { run_command(['/usr/bin/mfsdeleattr', '-f', 'immutable', $file->($volname)], outfunc => sub { }, errfunc => sub { }) };
    eval { $class->deactivate_volume($storeid, $scfg, $volname) };
    eval { $class->free_image($storeid, $scfg, $volname, $volname =~ /base-/ ? 1 : 0, 'raw') };
    diag("cleanup of $volname: $@") if $@;
}
File::Path::remove_tree("$root/images/$_") for $vmid, $clone_vmid, $base_vmid;
ok($finished, 'the test finished') or diag($error);
done_testing();
