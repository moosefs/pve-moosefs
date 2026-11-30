#!/usr/bin/perl
# Run on a Proxmox VE host with the plugin installed: perl tests/storage-api.pl
use strict;
use warnings;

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

done_testing();
