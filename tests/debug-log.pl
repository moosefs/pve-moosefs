#!/usr/bin/perl -T
# Check that the debug log is only written while its switch file exists, and
# that the installed logrotate rule is valid.
# Run on a node with the package installed: perl -T tests/debug-log.pl
use strict;
use warnings;

BEGIN { $ENV{PATH} = '/usr/sbin:/usr/bin:/sbin:/bin'; delete @ENV{qw(IFS CDPATH ENV BASH_ENV)}; }
use File::Temp ();
use Test::More;
use PVE::Tools qw(run_command);
use PVE::Storage::Custom::MooseFSPlugin;

my $log = '/var/log/mfsplugindebug.log';
my $switch = '/etc/pve-moosefs/debug';
my $rule = '/etc/logrotate.d/pve-moosefs';
my $class = 'PVE::Storage::Custom::MooseFSPlugin';

my $was_on = -e $switch;
my $size = sub { -s $log // 0 };
# parse_volname always writes a debug line.
my $log_something = sub { $class->parse_volname('100/vm-100-disk-0.raw') };

my $finished = eval {
    unlink($switch);
    my $before = $size->();
    $log_something->();
    is($size->(), $before, 'switch off: nothing is written');

    mkdir('/etc/pve-moosefs');
    open(my $fh, '>', $switch) or die "cannot create $switch: $!\n";
    close($fh);
    $before = $size->();
    $log_something->();
    cmp_ok($size->(), '>', $before, 'switch on: a line is written');

    ok(-f $rule, 'the logrotate rule is installed');
    my $state = File::Temp->new();
    my $out = '';
    my $ok = eval {
        run_command(['logrotate', '--debug', '--state', $state->filename, $rule],
            outfunc => sub { $out .= "$_[0]\n" }, errfunc => sub { $out .= "$_[0]\n" });
        1;
    };
    ok($ok && $out =~ m{\Q$log\E} && $out !~ /error/i, 'logrotate accepts the rule')
        or diag($@ . $out);
    1;
};
my $error = $@;
if ($was_on) {
    if (open(my $fh, '>', $switch)) { close($fh) }
} else {
    unlink($switch);
    rmdir('/etc/pve-moosefs');
}
ok($finished, 'the test finished') or diag($error);
done_testing();
