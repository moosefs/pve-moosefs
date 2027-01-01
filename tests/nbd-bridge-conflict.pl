#!/usr/bin/perl -T
# Check that two block device storages cannot silently share an NBD socket for
# different MooseFS subfolders, and that a bridge serving another subfolder is
# not reused.
# Run as root on a node with the plugin installed, under two empty subfolders
# that exist on the Master Server:
#   perl -T tests/nbd-bridge-conflict.pl <MooseFS master> <subfolder A> <subfolder B>
use strict;
use warnings;

BEGIN { $ENV{PATH} = '/usr/sbin:/usr/bin:/sbin:/bin'; delete @ENV{qw(IFS CDPATH ENV BASH_ENV)}; }
use Test::More;
use PVE::INotify;
use PVE::Storage;
use PVE::Tools qw(run_command);
use PVE::Storage::Custom::MooseFSPlugin;

@ARGV == 3 or die "usage: $0 <MooseFS master> <subfolder A> <subfolder B>\n";
my ($master) = ($ARGV[0] // '') =~ /\A([a-zA-Z0-9.:-]+)\z/ or die "invalid master\n";
my ($folder_a) = ($ARGV[1] // '') =~ /\A([a-zA-Z0-9._\/-]+)\z/ or die "invalid first subfolder\n";
my ($folder_b) = ($ARGV[2] // '') =~ /\A([a-zA-Z0-9._\/-]+)\z/ or die "invalid second subfolder\n";
$folder_a ne $folder_b or die "the two subfolders must differ\n";

my $class = 'PVE::Storage::Custom::MooseFSPlugin';
my $node = PVE::INotify::nodename();
my $id_a = "pve-moosefs-conflict-a-$$";
my $id_b = "pve-moosefs-conflict-b-$$";
my $path_a = "/mnt/pve/$id_a";
my $path_b = "/mnt/pve/$id_b";
my $socket = "/run/pve-moosefs-conflict-$$.sock";
my $unit = $class->can('moosefs_bdev_unit')->({ mfsnbdlink => $socket });

my $exists = sub {
    my ($id) = @_;
    return defined(PVE::Storage::config()->{ids}->{$id});
};

my $run = sub {
    my (@cmd) = @_;
    my $output = '';
    my $ok = eval {
        run_command(\@cmd, outfunc => sub { $output .= shift },
            errfunc => sub { $output .= "$_[0]\n" });
        1;
    };
    return ($ok, $output . ($@ // ''));
};

my $add = sub {
    my ($id, $folder, $disabled) = @_;
    my @cmd = ('pvesm', 'add', 'moosefs', $id,
        '--path', "/mnt/pve/$id", '--mfsmaster', $master,
        '--mfssubfolder', $folder, '--mfsbdev', '1',
        '--mfsnbdlink', $socket, '--content', 'images', '--nodes', $node);
    push @cmd, '--disable', '1' if $disabled;
    my ($ok, $output) = $run->(@cmd);
    die "cannot add $id: $output" if !$ok;
};

my $remove = sub {
    my ($id) = @_;
    return if !$exists->($id);
    $run->('pvesm', 'remove', $id);
};

my $status = sub {
    my ($id) = @_;
    return $run->('pvesm', 'status', '--storage', $id);
};

my $mounted = sub {
    my ($path) = @_;
    return scalar grep { $_->[1] eq $path } @{PVE::ProcFSTools::parse_proc_mounts()};
};

my $bridge_running = sub {
    my $output = '';
    my $ok = eval {
        run_command(['/usr/bin/systemctl', 'is-active', '--quiet', $unit],
            outfunc => sub { $output .= shift });
        1;
    };
    return $ok;
};

my $finished = eval {
    $add->($id_a, $folder_a, 1);
    $add->($id_b, $folder_b, 1);
    my ($ok, $output) = $run->('pvesm', 'set', $id_a, '--disable', '0');
    ok($ok, 'the first storage is enabled') or diag($output);
    ($ok, $output) = $run->('pvesm', 'set', $id_b, '--disable', '0');
    ok($ok, 'a conflicting storage can exist in the configuration') or diag($output);

    ($ok, $output) = $status->($id_a);
    like($output, qr/cannot serve both storage/s,
        'two configured storages on one socket with different subfolders: activation is refused');
    like($output, qr/\Q$socket\E/, 'the error names the shared socket');
    like($output, qr/\Q$id_b\E/, 'the error names the conflicting storage');
    like($output, qr/\Q$folder_b\E/, 'the error shows the conflicting subfolder');
    ok(!$mounted->($path_a), 'the conflicting storage is not mounted');
    ok(!$bridge_running->(), 'and no bridge is started for it');

    ($ok, $output) = $status->($id_b);
    like($output, qr/\Q$id_a\E/, 'the other storage is refused too, naming the first storage');

    $remove->($id_b);
    ($ok, $output) = $status->($id_a);
    ok($ok, 'once the conflicting storage is removed, the remaining one activates') or diag($output);
    ok($bridge_running->(), 'and starts its bridge');

    # Keep the running bridge while disabling its storage, so the next storage
    # finds the socket active without another enabled conflicting storage.
    $add->($id_b, $folder_b, 1);
    $run->('pvesm', 'set', $id_a, '--disable', '1');
    $run->('pvesm', 'set', $id_b, '--disable', '0');
    ok($bridge_running->(), 'disabling the storage keeps its running bridge');
    ($ok, $output) = $status->($id_b);
    like($output, qr/NBD bridge on .* serves/s, 'a bridge started for another subfolder is refused');
    like($output, qr/\Q$unit\E/, 'the error names the running bridge unit');
    like($output, qr/\Q$folder_a\E/, 'the error shows the subfolder the bridge serves');
    like($output, qr/\Q$folder_b\E/, 'and the subfolder the storage needs');

    1;
};
my $error = $@;
$remove->($id_b);
$remove->($id_a);
eval { run_command(['/usr/bin/systemctl', 'stop', $unit], outfunc => sub { }, errfunc => sub { }) };
eval { run_command(['/usr/bin/umount', $path_a], outfunc => sub { }, errfunc => sub { }) } if $mounted->($path_a);
unlink($socket);
rmdir($path_a);
rmdir($path_b);
ok($finished, 'the test finished') or diag($error);
done_testing();
