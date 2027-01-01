#!/usr/bin/perl
# Check how the plugin identifies the MooseFS instance behind an NBD socket and
# reads the configuration a running bridge unit was started with.
# Runs without a Proxmox node or a MooseFS cluster.
use strict;
use warnings;

use FindBin ();
use Test::More;

my @candidates = (
    $ENV{MOOSEFS_PLUGIN},
    "$FindBin::Bin/../MooseFSPlugin.pm",
    '/usr/share/perl5/PVE/Storage/Custom/MooseFSPlugin.pm',
);
my ($plugin) = grep { defined $_ && -f $_ } @candidates;
die "cannot find MooseFSPlugin.pm\n" if !$plugin;
do $plugin or die "cannot load $plugin: " . ($@ || $!);
my $class = 'PVE::Storage::Custom::MooseFSPlugin';
my $identity = $class->can('moosefs_bdev_identity')
    or die "moosefs_bdev_identity is not implemented yet\n";
my $key = $class->can('moosefs_bdev_identity_key')
    or die "moosefs_bdev_identity_key is not implemented yet\n";
my $conflicts = $class->can('moosefs_bdev_conflicts')
    or die "moosefs_bdev_conflicts is not implemented yet\n";
my $parse_unit = $class->can('moosefs_bdev_parse_unit')
    or die "moosefs_bdev_parse_unit is not implemented yet\n";

is_deeply($identity->({ path => '/mnt/pve/a' }),
    { master => 'mfsmaster', port => '9421', subfolder => '/' },
    'defaults: default master, port 9421, and root subfolder');

is($key->($identity->({ mfssubfolder => 'vm' })),
    $key->($identity->({ mfssubfolder => '/vm/' })),
    'a subfolder is the same with or without leading and trailing slashes');
is($key->($identity->({ mfssubfolder => '/' })),
    $key->($identity->({ mfssubfolder => '///' })),
    'all root subfolders are the same');
is($key->($identity->({ mfsmaster => 'MFSMaster.Example' })),
    $key->($identity->({ mfsmaster => 'mfsmaster.example' })),
    'master names are compared without case');
isnt($key->($identity->({ mfssubfolder => 'vm' })),
    $key->($identity->({ mfssubfolder => 'vmbackups' })),
    'different subfolders are different');
isnt($key->($identity->({ mfsport => '9421' })),
    $key->($identity->({ mfsport => '9422' })),
    'different master ports are different');

my $node = PVE::INotify::nodename();
my $fake = {
    ids => {
        'bdev-vm' => { type => 'moosefs', mfsbdev => 1, path => '/mnt/pve/vm',
            mfsmaster => 'master.example', mfsport => 9421, mfssubfolder => 'vm',
            mfsnbdlink => '/dev/mfs/nbdsock' },
        'bdev-vmbackups' => { type => 'moosefs', mfsbdev => 1, path => '/mnt/pve/vmbackups',
            mfsmaster => 'master.example', mfsport => 9421, mfssubfolder => 'vmbackups' },
        'bdev-vm-same' => { type => 'moosefs', mfsbdev => 1, path => '/mnt/pve/vm-copy',
            mfsmaster => 'MASTER.example', mfsport => 9421, mfssubfolder => '/vm/',
            mfsnbdlink => '/dev/mfs/nbdsock' },
        'file-vm' => { type => 'moosefs', mfsbdev => 0, path => '/mnt/pve/vm-file',
            mfsmaster => 'master.example', mfsport => 9421, mfssubfolder => 'vmbackups' },
        'bdev-other-socket' => { type => 'moosefs', mfsbdev => 1, path => '/mnt/pve/other',
            mfsmaster => 'master.example', mfsport => 9421, mfssubfolder => 'vmbackups',
            mfsnbdlink => '/dev/mfs/other.sock' },
        'bdev-other-node' => { type => 'moosefs', mfsbdev => 1, path => '/mnt/pve/remote',
            mfsmaster => 'master.example', mfsport => 9421, mfssubfolder => 'vmbackups',
            nodes => { 'some-other-node' => 1 } },
        'bdev-disabled' => { type => 'moosefs', mfsbdev => 1, disable => 1,
            path => '/mnt/pve/disabled', mfsmaster => 'master.example', mfsport => 9421,
            mfssubfolder => 'vmbackups' },
    },
};
my @found = map { $_->{id} } $conflicts->($fake->{ids}->{'bdev-vm'}, $fake);
is_deeply(\@found, ['bdev-vmbackups'],
    'only another enabled block device storage on this node and socket conflicts');
is_deeply([map { $_->{id} } $conflicts->($fake->{ids}->{'bdev-vm-same'}, $fake)],
    ['bdev-vmbackups'],
    'a storage on the same socket and same master, port, and subfolder does not conflict');
is_deeply([$conflicts->($fake->{ids}->{'bdev-other-socket'}, $fake)],
    [], 'another socket does not conflict');
is_deeply([map { $_->{id} } $conflicts->({ type => 'moosefs', mfsbdev => 1,
    path => '/mnt/pve/new', mfsmaster => 'master.example', mfsport => 9421,
    mfssubfolder => 'vm', mfsnbdlink => '/dev/mfs/nbdsock' }, $fake)],
    [$found[0]],
    'a new storage on the default socket conflicts with the other root');

my $plain = <<'EOF';
# This is a transient unit file, created programmatically via the systemd API. Do not edit.
[Unit]
Description=MooseFS NBD bridge (/dev/mfs/nbdsock)

[Service]
Type=exec
ExecStop=
ExecStop=:"/usr/libexec/pve-moosefs/mfsbdev" "stop" "-l" "/dev/mfs/nbdsock"
ExecStart=
ExecStart=:"/usr/libexec/pve-moosefs/mfsbdev" "start" "-l" "/dev/mfs/nbdsock" "-F" "-H" "master.example" "-S" "vm" "-o" "mfsioretries=99999999" "-o" "mfsnbdtimeout=0" "-P" "9421"
EOF
is_deeply($parse_unit->($plain),
    { master => 'master.example', port => '9421', subfolder => '/vm' },
    'a plain bridge unit reports its master, port, and subfolder');

my $wrapped = <<'EOF';
[Service]
ExecStart=
ExecStart=:"/usr/bin/perl" "-e" "\n        my ($option, $prefix, $program, @args) = @ARGV;\n        my $file = \"$ENV{CREDENTIALS_DIRECTORY}/moosefs-password\";\n        exec { $program } $program, @args, $option, $prefix . $password\n    " "--" "-p" "" "/usr/libexec/pve-moosefs/mfsbdev" "start" "-l" "/dev/mfs/nbdsock" "-F" "-H" "master.example" "-S" "vmbackups" "-o" "mfsioretries=99999999" "-o" "mfsnbdtimeout=0" "-P" "9422"
EOF
is_deeply($parse_unit->($wrapped),
    { master => 'master.example', port => '9422', subfolder => '/vmbackups' },
    'a password wrapper still reports the bridge arguments');

is_deeply($parse_unit->('ExecStart=/usr/sbin/mfsbdev start'),
    { master => 'mfsmaster', port => '9421', subfolder => '/' },
    'a bridge unit without flags has the daemon defaults');
is($parse_unit->('ExecStart=/usr/bin/sleep 60'), undef,
    'a unit that does not start mfsbdev has no identity');
is($parse_unit->(''), undef, 'an empty unit has no identity');

my $check = $class->can('moosefs_bdev_check_bridge')
    or die "moosefs_bdev_check_bridge is not implemented yet\n";
my $scfg = { %{$fake->{ids}->{'bdev-vm'}} };
my $ok = eval { $check->($scfg, 'bdev-vm', $fake); 1 };
ok(!$ok, 'a conflicting storage configuration is refused');
like($@, qr/\Q\/dev\/mfs\/nbdsock\E/, 'the error names the socket');
like($@, qr/'bdev-vmbackups'/, 'the error names the conflicting storage');
like($@, qr/vmbackups/, 'the error shows the conflicting subfolder');

done_testing();
