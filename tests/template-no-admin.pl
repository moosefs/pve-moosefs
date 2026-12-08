#!/usr/bin/perl -T
# Check that a template that can't be made leaves its disk as it was. Making a
# template needs 'admin' on the export entry, so run this on a node whose entry
# lacks it: perl -T tests/template-no-admin.pl <MooseFS storage> <unused VM ID>
use strict;
use warnings;

BEGIN { $ENV{PATH} = '/usr/sbin:/usr/bin:/sbin:/bin'; delete @ENV{qw(IFS CDPATH ENV BASH_ENV)}; }
use File::Path ();
use Test::More;
use PVE::Storage;
use PVE::Tools qw(run_command);

my $usage = "usage: $0 <MooseFS storage> <unused VM ID>\n";
my ($storeid) = ($ARGV[0] // '') =~ /\A([-\w.]+)\z/ or die $usage;
my ($vmid) = ($ARGV[1] // '') =~ /\A(\d+)\z/ or die $usage;
my $cfg = PVE::Storage::config();
my $scfg = PVE::Storage::storage_config($cfg, $storeid);
die "'$storeid' is not a MooseFS storage\n" if $scfg->{type} ne 'moosefs';
PVE::Storage::activate_storage($cfg, $storeid);

my $class = 'PVE::Storage::Custom::MooseFSPlugin';
my ($root) = $scfg->{path} =~ m{\A(/.+)\z};
my $dir = "$root/images/$vmid";
die "VM ID $vmid is in use\n" if -e $dir;
my $volname = "$vmid/vm-$vmid-disk-0.raw";
my $file = "$dir/vm-$vmid-disk-0.raw";
my $base = "$dir/base-$vmid-disk-0.raw";

my $immutable = sub {
    my $out = '';
    run_command(['mfsgeteattr', $_[0]], outfunc => sub { $out .= "$_[0]\n" });
    return $out =~ /immutable/;
};

my $finished = eval {
    $class->alloc_image($storeid, $scfg, $vmid, 'raw', "vm-$vmid-disk-0.raw", 16 * 1024);
    PVE::Storage::activate_volumes($cfg, ["$storeid:$volname"]);
    my $mode = (stat($file))[2] & 07777;

    my $made = eval { $class->create_base($storeid, $scfg, $volname) };
    my $error = $@;
    ok(!defined($made), 'making the template fails')
        or BAIL_OUT("the template was made: this node's export entry has 'admin'");
    like($error, qr/immutable/, 'the error names the flag it could not set');
    like($error, qr/needs 'admin' on the MooseFS export entry/, 'the error says what is missing');
    ok(-e $file, 'the disk keeps its name');
    ok(!-e $base, 'no template disk is left');
    is((stat($file))[2] & 07777, $mode, 'the disk keeps its mode');
    ok(!$immutable->($file), 'the disk is not immutable');

    PVE::Storage::activate_volumes($cfg, ["$storeid:$volname"]);
    my $path = PVE::Storage::path($cfg, "$storeid:$volname");
    ok(-w $path, 'the disk can still be written');
    1;
};
my $error = $@;
eval { $class->free_image($storeid, $scfg, $volname, 0, 'raw') } if -e $file;
eval { run_command(['mfsdeleattr', '-f', 'immutable', $base]) } if -e $base && $immutable->($base);
eval { $class->free_image($storeid, $scfg, "$vmid/base-$vmid-disk-0.raw", 1, 'raw') } if -e $base;
File::Path::remove_tree($dir);
ok($finished, 'the test finished') or diag($error);
done_testing();
