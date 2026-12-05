#!/usr/bin/perl
# Run on a Proxmox VE host with the plugin installed: perl tests/storage-api.pl
use strict;
use warnings;

use File::Path ();
use File::Temp qw(tempdir);
use Test::More;

my @load_warnings;
BEGIN { $SIG{__WARN__} = sub { push @load_warnings, $_[0] }; }
use PVE::Storage;
BEGIN { $SIG{__WARN__} = 'DEFAULT'; }

my $class = 'PVE::Storage::Custom::MooseFSPlugin';
my $current = PVE::Storage->can('APIVER')->();

is(PVE::Storage::Plugin->lookup('moosefs'), $class, 'Proxmox loaded the plugin');
my @ours = grep { /MooseFSPlugin/ } @load_warnings;
if ($current <= 17) {
    is(scalar(@ours), 0, 'no warnings when loading the plugin') or diag(@ours);
}

# Proxmox refuses plugins that report a newer API than its own.
for my $case ([12, 12], [13, 13], [16, 16], [17, 17], [18, 17]) {
    my ($host, $expected) = @$case;
    no warnings qw(redefine prototype);
    local *PVE::Storage::APIVER = sub { $host };
    is($class->api(), $expected, "reports $expected when Proxmox supports $host");
}

# NBD handling depends on guest volumes being 'images'.
for my $volname (
    '100/vm-100-disk-0.raw', '100/vm-100-disk-0', '100/base-100-disk-0.raw',
    '100/vm-100-state-snap.raw', '100/vm-100-disk-0.qcow2', 'vm-100-disk-0.raw',
) {
    is(($class->parse_volname($volname))[0], 'images', "$volname is 'images'");
}
is(($class->parse_volname('iso/test.iso'))[0], 'iso', 'an ISO is still an ISO');

# A name without an extension is invisible in the storage list.
my $scfg = { path => tempdir(CLEANUP => 1), mfsbdev => 1 };
my $alloc = sub {
    my ($name) = @_;
    local $SIG{__WARN__} = sub { };
    return eval { $class->alloc_image('test', $scfg, 100, 'raw', $name, 64 * 1024) };
};
SKIP: {
    skip 'needs storage API 16', 5 if !$class->can('volname_for_format');
    is($alloc->('vm-100-disk-1'), '100/vm-100-disk-1.raw', 'a missing extension is added');
    is(-s "$scfg->{path}/images/100/vm-100-disk-1.raw", 64 * 1024 * 1024, 'size is correct');
    is($alloc->('vm-100-disk-2.raw'), '100/vm-100-disk-2.raw', 'a .raw name is kept');
    is($alloc->('vm-100-disk-3.qcow2'), undef, 'a name for another format is refused');
    is($alloc->('vm-100-disk-1'), undef, 'an adapted name cannot replace an existing disk');
}

# Backups of running containers need a frozen filesystem.
ok($class->volume_snapshot_needs_fsfreeze(), 'container filesystems are frozen for snapshots');

# Deleting a snapshot must work after something wrote to it, and when retried.
{
    my $snapdir = "$scfg->{path}/images/100/snaps/test";
    File::Path::make_path($snapdir);
    open(my $fh, '>', "$snapdir/vm-100-disk-9.raw") or die $!;
    print $fh 'written';
    close($fh);
    my $delete = sub {
        return eval { $class->volume_snapshot_delete($scfg, 'test', '100/vm-100-disk-9.raw', 'test'); 1 };
    };
    ok($delete->(), 'a snapshot that was written to can be deleted') or diag($@);
    ok(!-e $snapdir, 'its directory is removed');
    ok($delete->(), 'deleting it again is not an error') or diag($@);
}

# A vzdump snapshot left by a failed cleanup must not block the next backup;
# a leftover file under any other name may be someone's data and is kept.
{
    my @made;
    no warnings 'redefine';
    local *PVE::Storage::Custom::MooseFSPlugin::run_command = sub {
        my ($cmd) = @_;
        push @made, $cmd->[-1];
        die "$cmd->[-1]: File exists\n" if -e $cmd->[-1];    # as mfsmakesnapshot
        open(my $fh, '>', $cmd->[-1]) or die $!;
        print $fh 'new';
        close($fh);
    };
    my $snapshot = sub {
        my ($snap) = @_;
        my $file = "$scfg->{path}/images/100/snaps/$snap/vm-100-disk-8.raw";
        File::Path::make_path("$scfg->{path}/images/100/snaps/$snap");
        open(my $fh, '>', $file) or die $!;
        print $fh 'stale';
        close($fh);
        @made = ();
        my @warnings;
        local $SIG{__WARN__} = sub { push @warnings, @_ };
        my $ok = eval { $class->volume_snapshot($scfg, 'test', '100/vm-100-disk-8.raw', $snap); 1 };
        open($fh, '<', $file) or die $!;
        my $content = <$fh>;
        close($fh);
        return ($ok, $content, "@warnings");
    };
    my ($ok, $content, $warned) = $snapshot->('vzdump');
    ok($ok, 'a stale vzdump snapshot does not block a new one') or diag($@);
    is($content, 'new', 'it is replaced by the new snapshot');
    like($warned, qr/stale vzdump snapshot/, 'and the replacement is logged');
    ($ok, $content) = $snapshot->('keep');
    ok(!$ok, 'a leftover file under another snapshot name is an error');
    like($@, qr/already exists.*no snapshot 'keep'/, 'the error says what is wrong');
    is($content, 'stale', 'that file is left alone');
    is(scalar(@made), 0, 'and no snapshot is made over it');
}

# Activating a snapshot must fail if it doesn't exist.
{
    my $activate = sub {
        return eval { $class->activate_volume('test', $scfg, '100/vm-100-disk-7.raw', 'snap1'); 1 };
    };
    ok(!$activate->(), 'a missing snapshot cannot be activated');
    like($@, qr/does not exist/, 'and the error says so');
    my $snapdir = "$scfg->{path}/images/100/snaps/snap1";
    File::Path::make_path($snapdir);
    open(my $fh, '>', "$snapdir/vm-100-disk-7.raw") or die $!;
    close($fh);
    ok($activate->(), 'an existing snapshot can be activated') or diag($@);
}

# If the master can't be reached, say which one and what to check.
{
    no warnings qw(redefine prototype);
    local *PVE::Network::tcp_ping = sub { return $_[1] == 9421 };
    ok($class->check_connection('test', { mfsmaster => 'm1' }), 'a reachable master is online');
    ok(!eval { $class->check_connection('test', { mfsmaster => 'm1', mfsport => 9499 }) }, 'an unreachable master is not');
    like($@, qr/cannot connect to MooseFS master 'm1' on port 9499/, 'the error names the master and port');
}

# New storage is shared unless the user says otherwise.
my $check = sub {
    my ($create, %config) = @_;
    # The path can only be set when creating a storage.
    my $base = $create ? { path => '/mnt/pve/test' } : {};
    return $class->check_config('test', { %$base, %config }, $create, 1);
};
is($check->(1)->{shared}, 1, 'new storage is shared by default');
is($check->(1, shared => 0)->{shared}, 0, 'new storage can be unshared');
is($check->(0, mfsport => '9421')->{shared}, undef, 'updating a storage does not change shared');

SKIP: {
    skip 'needs generated dialogs', 8 if !eval { require PVE::API2::Plugins::Storage::Plugin; 1 };
    my $json = `pvesh get /plugins/storage/plugin/moosefs --output-format json`;
    require JSON;
    my $metadata = JSON::decode_json($json);
    my $schema = $metadata->{schema};
    is($metadata->{'display-name'}, 'MooseFS', 'dialog has a display name');
    is($schema->{mfsmaster}->{title}, 'MooseFS Master', 'fields have labels');
    is_deeply([grep { !$schema->{$_}->{title} } grep { /^mfs/ } keys %$schema], [], 'no label is missing');
    is($schema->{mfspassword}->{sensitive}, 1, 'the password is hidden');
    is($schema->{mfsnbdlink}->{'x-advanced'}, 1, 'the socket is an advanced setting');
    is($schema->{mfsbdev}->{'x-advanced'}, 0, 'the block device option is not');
    ok($schema->{shared}->{'x-hidden'} && !defined($schema->{shared}->{default}), 'shared is hidden and has no default');
    is($schema->{path}->{optional}, 0, 'the path is required');
}

done_testing();
