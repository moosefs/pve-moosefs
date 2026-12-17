#!/usr/bin/perl -T
# Check that qcow2 disks get the same instant MooseFS snapshots and clones as raw
# disks, and that disks with qcow2's own snapshots or a backing file keep them.
# Run on a test node: perl -T tests/qcow2-snapshots.pl <file storage> <unused VM ID>
# Uses the VM IDs <ID> and <ID>+1.
use strict;
use warnings;

BEGIN { $ENV{PATH} = '/usr/sbin:/usr/bin:/sbin:/bin'; delete @ENV{qw(IFS CDPATH ENV BASH_ENV)}; }
use File::Path ();
use Test::More;
use PVE::Storage;
use PVE::Tools qw(run_command);

my $usage = "usage: $0 <file storage> <unused VM ID>\n";
my ($storeid) = ($ARGV[0] // '') =~ /\A([-\w.]+)\z/ or die $usage;
my ($vmid) = ($ARGV[1] // '') =~ /\A(\d+)\z/ or die $usage;
my $clone_vmid = $vmid + 1;
my $cfg = PVE::Storage::config();
my $scfg = PVE::Storage::storage_config($cfg, $storeid);
die "'$storeid' is not a MooseFS file storage\n" if $scfg->{type} ne 'moosefs' || $scfg->{mfsbdev};
PVE::Storage::activate_storage($cfg, $storeid);

my $class = 'PVE::Storage::Custom::MooseFSPlugin';
my ($root) = $scfg->{path} =~ m{\A(/.+)\z};
-e "$root/images/$_" and die "VM ID $_ is in use\n" for $vmid, $clone_vmid;

my $file = sub { my ($id, $name) = $_[0] =~ m{\A(\d+)/([-\w.]+)\z}; "$root/images/$id/$name" };
my $snapfile = sub { my ($id, $name) = $_[0] =~ m{\A(\d+)/([-\w.]+)\z}; "$root/images/$id/snaps/$_[1]/$name" };
my $quiet = { outfunc => sub { }, errfunc => sub { } };
# Write, or check, one byte pattern at the start of a qcow2 image.
my $write = sub { run_command(['qemu-io', '-f', 'qcow2', '-c', "write -P $_[1] 0 64k", $_[0]], %$quiet) };
my $has = sub { eval { run_command(['qemu-io', '-r', '-U', '-f', 'qcow2', '-c', "read -P $_[1] 0 64k", $_[0]], %$quiet); 1 } };
my $internal = sub {
    my $out = '';
    run_command(['qemu-img', 'snapshot', '-U', '-l', $_[0]], outfunc => sub { $out .= "$_[0]\n" });
    return scalar(() = $out =~ /^\d+\s/mg);
};
my $method = sub { $class->volume_qemu_snapshot_method($storeid, $scfg, $_[0]) };
my $feature = sub { $class->volume_has_feature($scfg, $_[0], $storeid, $_[1], $_[2]) };
my $alloc = sub { $class->alloc_image($storeid, $scfg, $_[0], 'qcow2', $_[1], 1024 * 1024) };

my @cleanup;
my $finished = eval {
    my $disk = $alloc->($vmid, "vm-$vmid-disk-0.qcow2");
    push @cleanup, $disk;
    $write->($file->($disk), '0x41');

    is($method->($disk), 'storage', 'a plain qcow2 disk is snapshotted by the storage');
    is($method->("$vmid/vm-$vmid-disk-9.raw"), 'storage', 'and so is a raw disk, as before');

    $class->volume_snapshot($scfg, $storeid, $disk, 'one');
    ok(-f $snapfile->($disk, 'one'), 'a snapshot is a MooseFS copy of the disk');
    is($internal->($file->($disk)), 0, 'not a qcow2 snapshot inside it');
    ok($has->($snapfile->($disk, 'one'), '0x41'), 'the snapshot has the data');
    is(scalar $class->filesystem_path($scfg, $disk, 'one'), $snapfile->($disk, 'one'),
        "Proxmox finds the snapshot's file");
    is(PVE::Storage::path($cfg, "$storeid:$disk", 'one'), $snapfile->($disk, 'one'), 'also through PVE::Storage');

    $write->($file->($disk), '0x42');
    ok($has->($snapfile->($disk, 'one'), '0x41'), 'writing the disk does not change the snapshot');
    ok(eval { $class->volume_snapshot_rollback($scfg, $storeid, $disk, 'one'); 1 }, 'roll back') or diag($@);
    ok($has->($file->($disk), '0x41'), 'rolling back restores the data');

    ok($feature->('snapshot', $disk), 'snapshots are offered');
    ok($feature->('clone', $disk), 'clones of the disk are offered');
    ok($feature->('clone', $disk, 'one'), 'and of its snapshots');

    my $clone = $class->clone_image($scfg, $storeid, $disk, $clone_vmid, 'one');
    push @cleanup, $clone;
    is($clone, "$clone_vmid/vm-$clone_vmid-disk-0.qcow2", 'a clone of a snapshot is a qcow2 disk of the new guest');
    ok($has->($file->($clone), '0x41'), 'it has the data');
    is($internal->($file->($clone)), 0, 'without the source snapshots');
    $write->($file->($clone), '0x43');
    ok($has->($file->($disk), '0x41'), 'writing it does not change the source');

    my $instant = $class->can('instant_copy');
    my $copy = $instant->($cfg, "$storeid:$disk", undef, undef, 'qcow2', $clone_vmid, 'scsi1');
    push @cleanup, $copy =~ s/\A\Q$storeid\E://r if defined($copy);
    is($copy, "$storeid:$clone_vmid/vm-$clone_vmid-disk-1.qcow2", 'a full copy to the same format is instant');
    is($instant->($cfg, "$storeid:$disk", undef, undef, 'raw', $clone_vmid, 'scsi2'), undef,
        'not when it changes the format');

    is_deeply([$class->volume_export_formats($scfg, $storeid, $disk, undef, undef, 1)], [],
        'a disk is not sent with its snapshots, which the stream would leave behind');
    is_deeply([$class->volume_export_formats($scfg, $storeid, $disk)], ['raw+size'],
        'without them it is sent as before');

    ok(eval { $class->volume_snapshot_delete($scfg, $storeid, $disk, 'one'); 1 }, 'delete the snapshot') or diag($@);
    ok(!-e $snapfile->($disk, 'one'), 'its file is gone');
    ok(eval { $class->volume_snapshot_delete($scfg, $storeid, $disk, 'one'); 1 }, 'deleting it again is not an error');

    # Disks with qcow2 snapshots from before keep using them, so they stay together.
    my $old = $alloc->($vmid, "vm-$vmid-disk-1.qcow2");
    push @cleanup, $old;
    $write->($file->($old), '0x51');
    run_command(['qemu-img', 'snapshot', '-c', 'before', $file->($old)]);
    is($method->($old), 'qemu', 'a disk with a qcow2 snapshot keeps qcow2 snapshots');
    $class->volume_snapshot($scfg, $storeid, $old, 'two');
    is($internal->($file->($old)), 2, 'a new snapshot of it is a qcow2 snapshot');
    ok(!-e $snapfile->($old, 'two'), 'not a MooseFS copy');
    ok(!$feature->('clone', $old, 'two'), 'its snapshots are not offered for instant clones');
    is($instant->($cfg, "$storeid:$old", undef, undef, undef, $clone_vmid, 'scsi3'), undef,
        'nor is an instant copy, which would carry its snapshots along');
    $write->($file->($old), '0x52');
    $class->volume_snapshot_rollback($scfg, $storeid, $old, 'two');
    ok($has->($file->($old), '0x51'), 'it rolls back as before');
    $class->volume_snapshot_delete($scfg, $storeid, $old, $_) for 'two', 'before';
    is($internal->($file->($old)), 0, 'its snapshots can be deleted');
    is($method->($old), 'storage', 'once they are gone, it uses MooseFS snapshots');

    # A qcow2 linked clone from before reads its template through a relative path,
    # which a copy in the snapshot directory would not find.
    my $base = $class->create_base($storeid, $scfg, $disk);
    @cleanup = grep { $_ ne $disk } @cleanup;
    push @cleanup, $base;
    is($base, "$vmid/base-$vmid-disk-0.qcow2", 'a qcow2 disk can be made a template disk');
    my $linked = "$base/$clone_vmid/vm-$clone_vmid-disk-2.qcow2";
    File::Path::make_path("$root/images/$clone_vmid");
    run_command(['qemu-img', 'create', '-q', '-f', 'qcow2', '-F', 'qcow2', '-b', "../$vmid/base-$vmid-disk-0.qcow2",
        $file->("$clone_vmid/vm-$clone_vmid-disk-2.qcow2")]);
    unshift @cleanup, $linked;
    is($method->($linked), 'qemu', 'a linked qcow2 clone keeps qcow2 snapshots');
    $class->volume_snapshot($scfg, $storeid, $linked, 'three');
    ok(!-e "$root/images/$clone_vmid/snaps/three", 'its snapshot stays inside it');
    $class->volume_snapshot_delete($scfg, $storeid, $linked, 'three');

    my $from_base = $class->clone_image($scfg, $storeid, $base, $clone_vmid);
    push @cleanup, $from_base;
    is($from_base, "$clone_vmid/vm-$clone_vmid-disk-3.qcow2", 'a template disk is cloned at once');
    ok($has->($file->($from_base), '0x41'), 'the clone has its data');

    $class->volume_snapshot($scfg, $storeid, $from_base, 'gone');
    $class->free_image($storeid, $scfg, $from_base, 0, 'qcow2');
    @cleanup = grep { $_ ne $from_base } @cleanup;
    ok(!-e $file->($from_base), 'a qcow2 disk can be deleted');
    ok(!-e "$root/images/$clone_vmid/snaps/gone", 'with its snapshots');

    # Proxmox 8 takes qcow2 snapshots inside QEMU while a VM runs, whatever the storage says.
    {
        no strict 'refs';
        local *{'PVE::Storage::volume_qemu_snapshot_method'};
        $class->volume_snapshot($scfg, $storeid, $old, 'four');
        is($internal->($file->($old)), 1, 'without the snapshot method API, qcow2 snapshots stay inside the disk');
        $class->volume_snapshot_delete($scfg, $storeid, $old, 'four');
    }
    1;
};
my $error = $@;
for my $volname (@cleanup) {
    eval { run_command(['mfsdeleattr', '-f', 'immutable', $file->($volname =~ s{\A.*/(\d+/[^/]+)\z}{$1}r)], %$quiet) };
    eval { $class->free_image($storeid, $scfg, $volname, $volname =~ m{\A\d+/base-[^/]+\z} ? 1 : 0, 'qcow2') };
    diag("cleanup of $volname: $@") if $@;
}
File::Path::remove_tree("$root/images/$_") for $vmid, $clone_vmid;
ok($finished, 'the test finished') or diag($error);
done_testing();
