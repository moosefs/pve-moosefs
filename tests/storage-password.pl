#!/usr/bin/perl
# Check that MooseFS passwords are kept out of storage.cfg.
# Run on a Proxmox VE host with the plugin installed: perl tests/storage-password.pl
# Writes and removes /etc/pve/priv/storage/<test ID>.pw, but changes no storage.
use strict;
use warnings;

use Test::More;
use PVE::Storage;

my $class = 'PVE::Storage::Custom::MooseFSPlugin';
my $storeid = "moosefs-password-test-$$";
my $file = "/etc/pve/priv/storage/$storeid.pw";
my $password = $class->can('moosefs_password');
my $read = sub { -e $file ? PVE::Tools::file_get_contents($file) : undef };

is_deeply(PVE::Storage::Plugin::sensitive_properties('moosefs'), ['mfspassword'],
    'Proxmox treats the password as sensitive');

my $finished = eval {
    my $scfg = { path => "/mnt/pve/$storeid" };
    $class->on_add_hook($storeid, $scfg, mfspassword => 'first secret');
    is($read->(), 'first secret', 'adding a storage saves its password in a private file');
    is((stat($file))[2] & 0777, 0600, 'only root can read it');
    ok(!exists($scfg->{mfspassword}), 'and not in the storage configuration');
    is($password->($storeid, $scfg), 'first secret', 'mounts and bridges use it');

    $class->on_update_hook_full($storeid, $scfg, {}, undef, {});
    is($read->(), 'first secret', 'other changes keep the password');

    # Storages from older versions have it in storage.cfg.
    $scfg->{mfspassword} = 'old secret';
    is($password->($storeid, $scfg), 'first secret', 'the private file comes first');
    $class->on_update_hook_full($storeid, $scfg, {}, undef, { mfspassword => 'new secret' });
    is($read->(), 'new secret', 'a new password replaces the file');
    ok(!exists($scfg->{mfspassword}), 'and removes an old one from the storage configuration');

    $class->on_update_hook_full($storeid, $scfg, {}, ['mfspassword'], { mfspassword => undef });
    ok(!-e $file, 'deleting the password removes the file');
    is($password->($storeid, $scfg), undef, 'and then no password is used');

    $scfg->{mfspassword} = 'old secret';
    is($password->($storeid, $scfg), 'old secret', 'an old password in storage.cfg still works');
    is($password->(undef, $scfg), 'old secret', 'also without a storage ID');

    $class->on_add_hook($storeid, { path => "/mnt/pve/$storeid" }, mfspassword => 'secret');
    $class->on_delete_hook($storeid, { path => "/mnt/pve/$storeid" }, {});
    ok(!-e $file, 'removing a storage removes its password');

    $class->on_add_hook($storeid, { path => "/mnt/pve/$storeid" });
    ok(!-e $file, 'a storage without a password has no file');
    1;
};
my $error = $@;
unlink($file);
ok($finished, 'the test finished') or diag($error);
done_testing();
