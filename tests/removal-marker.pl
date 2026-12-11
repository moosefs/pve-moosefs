#!/usr/bin/perl -T
# Check when a removal marker keeps a storage from being activated. Adds a test
# storage on this node only, under <subfolder>.
# Run as root on a node with the plugin installed:
#   perl -T tests/removal-marker.pl <MooseFS master> <empty subfolder that exists>
use strict;
use warnings;

BEGIN { $ENV{PATH} = '/usr/sbin:/usr/bin:/sbin:/bin'; delete @ENV{qw(IFS CDPATH ENV BASH_ENV)}; }
use Test::More;
use PVE::INotify;
use PVE::Storage;
use PVE::Tools qw(run_command);
use PVE::Storage::Custom::MooseFSPlugin;

@ARGV == 2 or die "usage: $0 <MooseFS master> <empty subfolder that exists>\n";
my ($master) = $ARGV[0] =~ /\A([a-zA-Z0-9.:-]+)\z/ or die "invalid master\n";
my ($subfolder) = $ARGV[1] =~ /\A([a-zA-Z0-9._\/-]+)\z/ or die "invalid subfolder\n";

my $class = 'PVE::Storage::Custom::MooseFSPlugin';
my $id = 'pve-moosefs-markertest';
my $path = "/mnt/pve/$id";
my $node = PVE::INotify::nodename();

my $exists = sub { defined(PVE::Storage::config()->{ids}->{$id}) };
die "storage $id exists\n" if $exists->();

my $pvesm = sub { run_command(['pvesm', @_], outfunc => sub {}) };
my $add = sub {
    $pvesm->('add', 'moosefs', $id, '--path', $path, '--mfsmaster', $master,
        '--mfssubfolder', $subfolder, '--content', 'images', '--nodes', $node);
};
my $activate = sub {
    my $scfg = PVE::Storage::config()->{ids}->{$id};
    eval { $class->activate_storage($id, $scfg, {}) };
    return $@;
};
my $mounted = sub {
    grep { $_->[1] eq $path } @{PVE::ProcFSTools::parse_proc_mounts()};
};
my $marker = $class->can('moosefs_removal_marker')->($id);
my $mark = sub { $class->can('moosefs_mark_removal')->($id) };

my $finished = eval {
    $add->();
    is($activate->(), '', 'a new storage activates');
    ok($mounted->(), 'and is mounted');

    $mark->();
    like($activate->(), qr/is being removed/, 'marked, storage.cfg unchanged: refused');

    # What a removal that failed after the hook leaves behind.
    $pvesm->('set', $id, '--content', 'images,iso');
    is($activate->(), '', 'marked, storage.cfg changed since: activates');
    ok(!-e $marker, 'and the stale marker is gone');

    $pvesm->('remove', $id);
    ok(!$mounted->(), 'pvesm remove unmounts it');
    ok(-e $marker, 'and leaves a marker');
    ok($class->can('moosefs_is_being_removed')->($id),
        'a storage gone from storage.cfg counts as removed');

    $add->();
    ok(!-e $marker, 'adding it again clears the marker');
    is($activate->(), '', 'and it activates');

    1;
};
my $error = $@;
eval { $pvesm->('remove', $id) } if $exists->();
unlink($marker);
die $error if !$finished;
done_testing();
