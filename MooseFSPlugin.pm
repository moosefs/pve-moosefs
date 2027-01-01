package PVE::Storage::Custom::MooseFSPlugin;

use strict;
use warnings;

use Data::Dumper qw(Dumper);
use Digest::SHA qw(sha256_hex);
use File::Temp ();
use Fcntl qw(O_CREAT O_EXCL O_RDONLY O_WRONLY);
use IO::File;
use IO::Socket::UNIX;
use File::Path;
use File::Basename;
use POSIX qw(strftime);
use Socket qw(SOL_SOCKET SO_PEERCRED);
use Text::ParseWords qw(shellwords);
use Time::HiRes ();

use PVE::Storage::Plugin;
use PVE::Tools qw(run_command);
use PVE::INotify;
use PVE::Network;
use PVE::ProcFSTools;

use base qw(PVE::Storage::Plugin);

# The debug log is only written on nodes where this file exists.
use constant DEBUG_SWITCH => '/etc/pve-moosefs/debug';

sub log_debug {
    my ($msg) = @_;
    return if !-e DEBUG_SWITCH;
    my $logfile = '/var/log/mfsplugindebug.log';
    my $timestamp = POSIX::strftime('%Y-%m-%d %H:%M:%S', localtime);

    # Direct file write instead of fragile shell echo
    my $fh = IO::File->new(">> $logfile");
    if ($fh) {
        print $fh "$timestamp: $msg\n";
        $fh->close;
    } else {
        warn "Failed to open $logfile for writing: $!";
    }
}

# MooseFS helper functions
sub moosefs_is_mounted {
    my ($mfsmaster, $mfsport, $mountpoint, $mountdata, $mfssubfolder) = @_;
    $mountdata = PVE::ProcFSTools::parse_proc_mounts() if !$mountdata;

    # Default to empty subfolder if not provided
    $mfssubfolder ||= '';
    # Strip leading slashes from mfssubfolder
    $mfssubfolder =~ s|^/+||;
    my $subfolder_pattern = ($mfssubfolder ne '') ? "\Q/$mfssubfolder\E" : "";

    # Check that we return something like mfs#mfsmaster:9421 or mfs#mfsmaster:9421/subfolder
    # on a fuse filesystem with the correct mountpoint
    # Note: mfsbdev may add a trailing slash when no subfolder is specified
    return $mountpoint if grep {
        $_->[2] eq 'fuse' &&
        $_->[0] =~ /^mfs(#|\\043)\Q$mfsmaster\E\Q:\E\Q$mfsport\E$subfolder_pattern\/?$/ &&
        $_->[1] eq $mountpoint
    } @$mountdata;
    return undef;
}

use constant MFSBDEV => '/usr/libexec/pve-moosefs/mfsbdev';

# An upgrade can leave the old daemon serving existing mappings. Apply the
# shared-access default only after the packaged daemon owns the socket.
sub moosefs_uses_packaged_bdev {
    my ($scfg) = @_;

    my $socket = IO::Socket::UNIX->new(Peer => $scfg->{mfsnbdlink} || '/dev/mfs/nbdsock');
    return 0 if !$socket;
    my $credentials = getsockopt($socket, SOL_SOCKET, SO_PEERCRED);
    return 0 if !defined($credentials);
    my ($pid) = unpack('i', $credentials);
    return 0 if $pid <= 0;
    my $exe = readlink("/proc/$pid/exe") // '';
    return $exe eq MFSBDEV || $exe eq MFSBDEV . ' (deleted)';
}

# Apply the same daemon selection to every mfsbdev operation.
sub mfsbdev_command {
    my ($scfg, $operation, @args) = @_;
    my @socket = $scfg->{mfsnbdlink} ? ('-l', $scfg->{mfsnbdlink}) : ();
    push @args, '-i' if $operation eq 'map' && moosefs_uses_packaged_bdev($scfg);
    return [MFSBDEV, $operation, @socket, @args];
}

# mfsbdev's default link name leaves out the subfolder, so the same disk path in
# two subfolders gets the same link. Add the subfolder for storages that use one.
sub moosefs_bdev_link_name {
    my ($scfg, $mfs_path) = @_;

    my $subfolder = $scfg->{mfssubfolder} // '';
    $subfolder =~ s{\A/+|/+\z}{}g;
    return undef if $subfolder eq '';

    my ($master, $port) = ($scfg->{mfsmaster} // 'mfsmaster', $scfg->{mfsport} // '9421');
    my $name = "${master}_${port}_/$subfolder$mfs_path";
    return length($name) <= 255 ? $name : undef; # mfsbdev rejects longer names
}

# A daemon is active only if we can connect to its configured socket.
sub moosefs_bdev_is_active {
    my ($scfg) = @_;
    die "Invalid config: expected hashref" unless ref($scfg) eq 'HASH';

    my $sockpath = $scfg->{mfsnbdlink} || '/dev/mfs/nbdsock';

    # Quick check: does the file exist and is it a socket?
    return unless -e $sockpath && -S $sockpath;

    # Now try to connect
    my $sock = IO::Socket::UNIX->new(
        Peer    => $sockpath,
        Timeout => 0.1,                # 100ms timeout
    );

    # If we got a socket object, the daemon is listening
    return defined($sock) ? 1 : 0;
}

sub moosefs_service_name {
    my ($prefix, $path) = @_;

    my $instance;
    run_command(['/usr/bin/systemd-escape', '--path', '--', $path],
        outfunc => sub { $instance = shift; },
        errmsg => "cannot escape MooseFS service path '$path'");
    ($instance) = ($instance // '') =~ /\A([-a-zA-Z0-9:_.\\]+)\z/;
    die "cannot name MooseFS service for '$path'\n" if !defined($instance);
    my $unit = "$prefix\@$instance.service";

    return length($unit) < 256 ? $unit
        : "$prefix-long-" . sha256_hex($path) . '.service';
}

sub moosefs_bdev_socket {
    my ($scfg) = @_;
    return $scfg->{mfsnbdlink} || '/dev/mfs/nbdsock';
}

# The systemd unit that runs the bridge for a storage's socket.
sub moosefs_bdev_unit {
    my ($scfg) = @_;
    my $socket = moosefs_bdev_socket($scfg);
    return $socket eq '/dev/mfs/nbdsock' ? 'pve-moosefs-bdev.service'
        : moosefs_service_name('pve-moosefs-bdev', $socket);
}

# What a bridge serves: one MooseFS master, port, and subfolder per socket.
sub moosefs_bdev_identity {
    my ($scfg) = @_;

    my $master = lc($scfg->{mfsmaster} // 'mfsmaster');
    my $port = $scfg->{mfsport} // '9421';
    my $subfolder = $scfg->{mfssubfolder} // '/';
    $subfolder =~ s{\A/+}{};
    $subfolder =~ s{/+\z}{};
    $subfolder = $subfolder eq '' ? '/' : "/$subfolder";

    return { master => $master, port => "$port", subfolder => $subfolder };
}

sub moosefs_bdev_identity_key {
    my ($identity) = @_;
    return join("\0", @{$identity}{qw(master port subfolder)});
}

# Other block device storages on this node that would need a different bridge
# on the same socket. A bridge can only serve one master and subfolder.
sub moosefs_bdev_conflicts {
    my ($scfg, $cfg) = @_;

    $cfg //= PVE::Storage::config();
    my $want = moosefs_bdev_identity_key(moosefs_bdev_identity($scfg));
    my $socket = moosefs_bdev_socket($scfg);
    my $node = PVE::INotify::nodename();

    my @conflicts;
    for my $id (sort keys %{$cfg->{ids} // {}}) {
        my $other = $cfg->{ids}->{$id};
        next if ref($other) ne 'HASH' || ($other->{type} // '') ne 'moosefs';
        next if !$other->{mfsbdev} || $other->{disable};
        next if $other->{nodes} && !$other->{nodes}->{$node};
        next if moosefs_bdev_socket($other) ne $socket;
        my $identity = moosefs_bdev_identity($other);
        next if moosefs_bdev_identity_key($identity) eq $want;
        push @conflicts, { id => $id, identity => $identity };
    }
    return @conflicts;
}

# Read the mfsbdev start arguments from a systemd bridge unit file. Returns the
# master, port, and subfolder the running bridge serves, or undef if unknown.
sub moosefs_bdev_parse_unit {
    my ($text) = @_;

    my $line;
    while ($text =~ /^ExecStart=(.*)$/mg) {
        my $value = $1;
        $value =~ s/\r\z//;
        if (length $value) {
            $line = $value;
        } else {
            undef $line;
        }
    }
    return undef if !defined $line;

    $line =~ s/\A[:-@+!]+//;
    my @argv = eval { shellwords($line) };
    return undef if $@ || !@argv;

    my ($index) = grep {
        $argv[$_] eq MFSBDEV || $argv[$_] eq '/usr/sbin/mfsbdev'
    } 0 .. $#argv;
    return undef if !defined($index) || ($argv[$index + 1] // '') ne 'start';

    my %config = (mfsmaster => 'mfsmaster', mfsport => '9421', mfssubfolder => '/');
    my @args = @argv[$index + 2 .. $#argv];
    my %field = ('-H' => 'mfsmaster', '-P' => 'mfsport', '-S' => 'mfssubfolder');
    my %takes_value = map { $_ => 1 } qw(-H -P -B -S -p -x -l -i -o);
    while (@args) {
        my $arg = shift @args;
        last if $arg eq '--';
        if (my $name = $field{$arg}) {
            return undef if !@args;
            $config{$name} = shift @args;
        } elsif ($arg =~ /\A-([HPS])(.+)\z/) {
            $config{$field{"-$1"}} = $2;
        } elsif ($takes_value{$arg}) {
            return undef if !@args;
            shift @args;
        }
    }
    return moosefs_bdev_identity(\%config);
}

sub moosefs_bdev_unit_identity {
    my ($unit) = @_;

    open(my $fh, '<', "/run/systemd/transient/$unit") or return undef;
    local $/;
    my $text = <$fh>;
    close($fh);
    return moosefs_bdev_parse_unit($text // '');
}

# Refuse to use a socket that another storage needs for another master or
# subfolder, and check that an already running bridge serves this storage.
# Returns true if the bridge is active.
sub moosefs_bdev_check_bridge {
    my ($scfg, $storeid, $cfg) = @_;

    my $socket = moosefs_bdev_socket($scfg);
    my $which = defined($storeid) ? "storage '$storeid'" : 'this storage';
    my $want = moosefs_bdev_identity($scfg);

    my @conflicts = moosefs_bdev_conflicts($scfg, $cfg);
    if (@conflicts) {
        my $conflict = $conflicts[0];
        my $other = $conflict->{identity};
        die "MooseFS NBD socket '$socket' cannot serve both storage '$conflict->{id}' "
            . "($other->{master}:$other->{port}, subfolder '$other->{subfolder}') and $which "
            . "($want->{master}:$want->{port}, subfolder '$want->{subfolder}').\n"
            . "Give '$conflict->{id}' its own socket with "
            . "'pvesm set $conflict->{id} --mfsnbdlink <path>' or disable its block devices with "
            . "'pvesm set $conflict->{id} --mfsbdev 0'.\n";
    }

    return 0 if !moosefs_bdev_is_active($scfg);

    my $unit = moosefs_bdev_unit($scfg);
    my $running = moosefs_bdev_unit_identity($unit);
    if ($running && moosefs_bdev_identity_key($running) ne moosefs_bdev_identity_key($want)) {
        die "MooseFS NBD bridge on '$socket' ($unit) serves "
            . "$running->{master}:$running->{port}, subfolder '$running->{subfolder}', "
            . "but $which needs $want->{master}:$want->{port}, subfolder '$want->{subfolder}'.\n"
            . "Stop the bridge with 'systemctl stop $unit' once its disks are idle, then retry.\n";
    }
    return 1;
}

sub moosefs_service_password {
    my ($service, $cmd, $password, $option, $value_prefix) = @_;
    return ($cmd, undef) if !defined($password);

    my $credential = File::Temp->new(DIR => '/run');
    print {$credential} $password or die "cannot write MooseFS credential: $!\n";
    close($credential) or die "cannot close MooseFS credential: $!\n";
    push @$service, '--property=LoadCredential=moosefs-password:' . $credential->filename;
    # Keep the password out of the unit metadata and preserve it as supplied.
    my $launch = ['/usr/bin/perl', '-e', q{
        my ($option, $prefix, $program, @args) = @ARGV;
        my $file = "$ENV{CREDENTIALS_DIRECTORY}/moosefs-password";
        open(my $credential, '<', $file) or die "cannot open credential: $!";
        local $/;
        my $password = <$credential> // '';
        close($credential) or die "cannot close credential: $!";
        exec { $program } $program, @args, $option, $prefix . $password
            or die "cannot exec MooseFS client: $!";
    }, '--', $option, $value_prefix, @$cmd];
    return ($launch, $credential);
}

# storage.cfg can be read by the www-data group on every node. Like Proxmox's
# own plugins, keep the password in a file only root can read.
sub moosefs_password_file {
    my ($storeid) = @_;

    my ($safe) = $storeid =~ /\A([a-z][a-z0-9\-_.]*[a-z0-9])\z/i
        or die "invalid storage ID '$storeid'\n";
    return "/etc/pve/priv/storage/$safe.pw";
}

sub moosefs_password {
    my ($storeid, $scfg) = @_;

    if (defined($storeid)) {
        my $file = moosefs_password_file($storeid);
        return PVE::Tools::file_get_contents($file) if -e $file;
    }
    # Older versions kept it in storage.cfg.
    return $scfg->{mfspassword};
}

# Save a password, or remove it if undef.
sub moosefs_set_password {
    my ($storeid, $password) = @_;

    my $file = moosefs_password_file($storeid);
    if (defined($password)) {
        File::Path::make_path('/etc/pve/priv/storage');
        PVE::Tools::file_set_contents($file, $password, 0600);
    } elsif (!unlink($file) && !$!{ENOENT}) {
        die "cannot remove MooseFS password file '$file': $!\n";
    }
}

sub moosefs_start_bdev {
    my ($scfg, $storeid) = @_;

    # Do not reuse, or start, a bridge that cannot serve this storage.
    return if moosefs_bdev_check_bridge($scfg, $storeid);

    my $mfsmaster = $scfg->{mfsmaster} // 'mfsmaster';

    my $mfspassword = moosefs_password($storeid, $scfg);

    my $mfsport = $scfg->{mfsport};

    my $mfssubfolder = $scfg->{mfssubfolder};

    # Ensure NBD module is loaded before starting mfsbdev
    my $nbd_loaded = -d "/sys/module/nbd";
    if (!$nbd_loaded) {
        eval { run_command(['/usr/sbin/modprobe', 'nbd', 'max_part=16'], errmsg => 'Failed to load nbd module'); };
        if ($@) {
            die "Cannot start mfsbdev: NBD kernel module not loaded. Please run: modprobe nbd max_part=16\n";
        }
    }

    if ($scfg->{mfsnbdlink}) {
        File::Path::make_path(dirname($scfg->{mfsnbdlink}), { mode => 0755 });
    }
    my $socket = moosefs_bdev_socket($scfg);
    my $unit = moosefs_bdev_unit($scfg);
    my $cmd = mfsbdev_command($scfg, 'start', '-F', '-H', $mfsmaster,
        '-S', $mfssubfolder || '/', '-o', 'mfsioretries=99999999',
        # Otherwise the kernel fails all I/O after 30 minutes without an answer,
        # and the VM doesn't recover when the network comes back.
        '-o', 'mfsnbdtimeout=0');
    push @$cmd, '-P', $mfsport if defined($mfsport);

    # ExecStop is parsed as a unit command line. Quote the socket as one
    # argument and disable environment expansion in it.
    my $stop_socket = $socket;
    $stop_socket =~ s{([^a-zA-Z0-9/_.%-])}{sprintf '\x%02x', ord($1)}ge;
    my @service = ('/usr/bin/systemd-run', '--quiet', '--collect',
        '--expand-environment=no', '--unit', $unit, '--property=Type=exec',
        '--description', "MooseFS NBD bridge ($socket)",
        qq{--property=ExecStop=:} . MFSBDEV . qq{ stop -l "$stop_socket"});
    ($cmd, my $credential) = moosefs_service_password(\@service, $cmd, $mfspassword, '-p', '');

    my $started = time();
    eval {
        run_command([@service, '--', @$cmd], timeout => 10,
            errmsg => "cannot start mfsbdev service $unit");
    };
    my $start_error = $@;

    # Type=exec confirms execution. The bridge is ready once it answers list.
    # Another caller may have started the same unit while we were checking.
    my $deadline = time() + 10;
    do {
        if (moosefs_bdev_is_active($scfg)) {
            eval {
                run_command(mfsbdev_command($scfg, 'list'), timeout => 2,
                    outfunc => sub {}, errfunc => sub {});
            };
            return if !$@;
        }
        select(undef, undef, undef, 0.1);
    } while (time() < $deadline);

    # mfsbdev only explains why it stopped in its log, such as a wrong password.
    my $said = moosefs_service_log($unit, $started);
    $said = length($said) ? "mfsbdev said: $said\n" : "check its journal\n";
    die "$start_error$said" if $start_error;
    die "mfsbdev service $unit did not become ready for $socket; $said";
}

# The last few different messages a service's own processes logged since a time.
sub moosefs_service_log {
    my ($unit, $since) = @_;

    my @lines;
    eval {
        run_command(['/usr/bin/journalctl', '--quiet', '--no-pager', '--output=cat',
            "_SYSTEMD_UNIT=$unit", '--since', "\@$since"], timeout => 5,
            outfunc => sub {
                my ($line) = @_;
                # mfsbdev logs most messages twice, once with a level.
                $line =~ s/^\[[a-z]+\]\s*//;
                return if !length($line) || grep { $_ eq $line } @lines;
                push @lines, $line;
                shift @lines if @lines > 3;
            });
    };
    return join('; ', @lines);
}

# Wait until a transient unit has exited and systemd has dropped it, so a unit
# of the same name can be started again.
sub moosefs_wait_unit_gone {
    my ($unit, $timeout) = @_;

    my $deadline = Time::HiRes::time() + $timeout;
    while (1) {
        my $state = '';
        eval {
            run_command(['/usr/bin/systemctl', 'show', '--property=LoadState', '--value', $unit],
                outfunc => sub { $state .= shift }, timeout => 5);
        };
        return 1 if $state eq 'not-found';
        return 0 if Time::HiRes::time() >= $deadline;
        Time::HiRes::sleep(0.1);
    }
}

# Proxmox runs on_delete_hook before it drops the storage from storage.cfg, so
# pvestatd can activate the storage while the hook removes it, or after the
# hook but before storage.cfg is written. The hook holds this lock and leaves a
# marker with the digest of storage.cfg, and activate_storage takes the lock and
# checks the marker.
sub moosefs_storage_lock {
    my ($storeid, $code) = @_;

    my ($safe) = $storeid =~ /\A([a-zA-Z0-9._-]+)\z/
        or die "invalid storage ID '$storeid'\n";
    # Proxmox keeps its own storage locks here. Other users can't write to it.
    my $lockdir = '/var/lock/pve-manager';
    mkdir $lockdir;
    my $result = PVE::Tools::lock_file("$lockdir/pve-moosefs-storage-$safe", 60, $code);
    die $@ if $@;
    return $result;
}

# Under /run, so a reboot clears it.
sub moosefs_removal_marker {
    my ($storeid) = @_;

    my ($safe) = $storeid =~ /\A([a-zA-Z0-9._-]+)\z/
        or die "invalid storage ID '$storeid'\n";
    return "/run/pve-moosefs/removing/$safe";
}

sub moosefs_mark_removal {
    my ($storeid) = @_;

    File::Path::make_path('/run/pve-moosefs/removing');
    PVE::Tools::file_set_contents(moosefs_removal_marker($storeid),
        PVE::Storage::config()->{digest} . "\n");
}

sub moosefs_clear_removal {
    my ($storeid) = @_;

    my $marker = moosefs_removal_marker($storeid);
    unlink($marker) or $!{ENOENT} or die "cannot remove '$marker': $!\n";
}

# Removed, or being removed: the storage is gone from storage.cfg, or
# storage.cfg hasn't changed since the removal hook ran. If storage.cfg changed
# and still has the storage, the removal failed or the storage was added again,
# so the marker no longer counts.
sub moosefs_is_being_removed {
    my ($storeid) = @_;

    my $marker = moosefs_removal_marker($storeid);
    my $digest = eval { PVE::Tools::file_read_firstline($marker) } // return 0;
    my $cfg = PVE::Storage::config();
    return 1 if !$cfg->{ids}->{$storeid} || $digest eq $cfg->{digest};
    moosefs_clear_removal($storeid);
    return 0;
}

# Stop the bridge of a storage that is being removed from this node, unless
# another storage here uses the same socket. A disk that is still mapped keeps
# it running, so no guest loses its disk.
sub moosefs_stop_bdev {
    my ($storeid, $scfg) = @_;

    return if !moosefs_bdev_is_active($scfg);
    my $socket = moosefs_bdev_socket($scfg);

    my $cfg = PVE::Storage::config();
    my $node = PVE::INotify::nodename();
    for my $id (sort keys %{$cfg->{ids}}) {
        my $other = $cfg->{ids}->{$id};
        next if $id eq $storeid || $other->{type} ne 'moosefs' || !$other->{mfsbdev};
        next if $other->{nodes} && !$other->{nodes}->{$node};
        return if moosefs_bdev_socket($other) eq $socket;
    }

    my @mapped;
    run_command(mfsbdev_command($scfg, 'list'), outfunc => sub {
        push @mapped, $1 if $_[0] =~ /^file:\s+(\S+)/;
    }, errmsg => "cannot list the disks that the NBD bridge for '$socket' serves");
    if (@mapped) {
        warn "the NBD bridge for '$socket' still serves " . join(', ', @mapped)
            . ", so it keeps running. Stop it with 'systemctl stop "
            . moosefs_bdev_unit($scfg) . "' once nothing uses these disks.\n";
        return;
    }

    my $unit = moosefs_bdev_unit($scfg);
    run_command(['/usr/bin/systemctl', 'stop', $unit], errmsg => "cannot stop $unit");
    # A bridge that an older version started without this unit.
    run_command(mfsbdev_command($scfg, 'stop'), errmsg => 'mfsbdev stop failed')
        if moosefs_bdev_is_active($scfg);
    moosefs_wait_unit_gone($unit, 10)
        or warn "the NBD bridge service $unit has not exited yet\n";
}

# Mounting functions

sub moosefs_mount {
    my ($scfg, $storeid) = @_;

    my $master = $scfg->{mfsmaster} // 'mfsmaster';
    my $port = $scfg->{mfsport} // '9421';
    my $subfolder = $scfg->{mfssubfolder};
    my $path = $scfg->{path};

    my $unit = moosefs_service_name('pve-moosefs-mount', $path);
    my @service = ('/usr/bin/systemd-run', '--quiet', '--collect',
        '--expand-environment=no', '--unit', $unit, '--property=Type=forking',
        '--property=TimeoutStartSec=20s', '--description', "MooseFS mount ($path)");
    my $cmd = ['/usr/bin/mfsmount', '-o', "mfsmaster=$master", '-o', "mfsport=$port",
        '-o', 'mfsioretries=99999999'];
    push @$cmd, '-o', "mfssubfolder=$subfolder" if defined($subfolder);
    push @$cmd, $path;
    ($cmd, my $credential) = moosefs_service_password(
        \@service, $cmd, moosefs_password($storeid, $scfg), '-o', 'mfspassword=');

    eval {
        run_command([@service, '--', @$cmd], timeout => 25,
            errmsg => "cannot start MooseFS mount service $unit");
    };
    my $error = $@;
    return if moosefs_is_mounted($master, $port, $path,
        PVE::ProcFSTools::parse_proc_mounts(), $subfolder);
    die $error if $error;
    die "MooseFS mount service $unit did not mount '$path'; check its journal\n";
}

sub moosefs_unmount {
    my ($scfg) = @_;

    my $mountdata = PVE::ProcFSTools::parse_proc_mounts();

    my $path = $scfg->{path};

    my $mfsmaster = $scfg->{mfsmaster} // 'mfsmaster';

    my $mfsport = $scfg->{mfsport} // '9421';

    if (moosefs_is_mounted($mfsmaster, $mfsport, $path, $mountdata, $scfg->{mfssubfolder})) {
        my $cmd = ['/bin/umount', $path];
        run_command($cmd, errmsg => 'umount error');
        # mfsmount finishes on its own after the unmount. Don't kill it: it may
        # still be writing data back. Until it exits, the storage can't be
        # mounted again.
        my $unit = moosefs_service_name('pve-moosefs-mount', $path);
        moosefs_wait_unit_gone($unit, 30)
            or warn "MooseFS mount service $unit has not exited yet\n";
    }
}

# Newest storage API this plugin has been checked against. Before raising it,
# read ApiChangeLog in pve-storage.
use constant TESTED_API => 17;

# Proxmox refuses a plugin that reports a newer API than its own.
sub api {
    my $current = PVE::Storage->can('APIVER')->();
    return $current < TESTED_API ? $current : TESTED_API;
}

sub type {
    return 'moosefs';
}

sub plugindata {
    return {
        content => [ { images => 1, vztmpl => 1, iso => 1, backup => 1, rootdir => 1, import => 1, snippets => 1},
                    { images => 1 } ],
        format => [ { raw => 1, qcow2 => 1, vmdk => 1 } , 'raw' ],
        shared => 1,
        # Used by the storage dialog that Proxmox generates since API 17.
        meta => { 'display-name' => 'MooseFS' },
        'advanced-properties' => { mfsnbdlink => 1, mfspassword => 1, mfssubfolder => 1 },
        # Proxmox passes these to the hooks below instead of saving them in storage.cfg.
        'sensitive-properties' => { mfspassword => 1 },
        # The dialog can't tick this by default: it leaves out values that match
        # the default, and removes them on edit. check_config() sets it instead.
        'hidden-properties' => { shared => 1 },
    };
}

sub properties {
    my $properties = {
        mfsmaster => {
            description => "MooseFS master to use for connection (default 'mfsmaster').",
            type => 'string',
        },
        mfsport => {
            description => "Port with which to connect to the MooseFS master (default 9421)",
            type => 'string',
        },
        mfspassword => {
            description => "Password with which to connect to the MooseFS master (default none)",
            type => 'string',
        },
        mfssubfolder => {
            description => "Define subfolder to mount as root (default: /)",
            type => 'string',
        },
        mfsbdev => {
            description => "Use mfsbdev for raw image allocation",
            type => 'boolean',
        },
        mfsnbdlink => {
            description => "Socket path for mfsbdev daemon (default: /dev/mfs/nbdsock)",
            type => 'string',
        }
    };

    # Labels and hints for the generated storage dialog.
    if (api() >= 17) {
        my $titles = {
            mfsmaster => 'MooseFS Master',
            mfsport => 'Master Port',
            mfspassword => 'Password',
            mfssubfolder => 'Subfolder',
            mfsbdev => 'Use Block Device',
            mfsnbdlink => 'NBD Socket',
        };
        $properties->{$_}->{title} = $titles->{$_} for keys %$titles;
        # Hides the value in the dialog. plugindata() keeps it out of storage.cfg.
        $properties->{mfspassword}->{sensitive} = 1;
    }

    return $properties;
}

# Proxmox only marks its own network storage types as shared automatically.
sub check_config {
    my ($class, $storeid, $config, $create, @args) = @_;

    my $opts = $class->SUPER::check_config($storeid, $config, $create, @args);
    $opts->{shared} = 1 if $create && !defined($opts->{shared});
    return $opts;
}

sub options {
    return {
        path => { fixed => 1 },
        'prune-backups' => { optional => 1 },
        'max-protected-backups' => { optional => 1 },
        mfsmaster => { optional => 1 },
        mfsport => { optional => 1 },
        mfspassword => { optional => 1 },
        mfssubfolder => { optional => 1 },
        mfsbdev => { optional => 1 },
        mfsnbdlink => { optional => 1 },
        nodes => { optional => 1 },
        disable => { optional => 1 },
        shared => { optional => 1 },
        content => { optional => 1 },
    };
}

sub get_volume_attribute {
    return PVE::Storage::DirPlugin::get_volume_attribute(@_);
}

sub update_volume_attribute {
    return PVE::Storage::DirPlugin::update_volume_attribute(@_);
}

# Deprecated but still called by PVE
sub update_volume_notes {
    return PVE::Storage::DirPlugin::update_volume_notes(@_);
}

sub get_volume_notes {
    return PVE::Storage::DirPlugin::get_volume_notes(@_);
}

sub volume_has_feature {
    my ($class, $scfg, $feature, $storeid, $volname, $snapname, $running, $opts) = @_;
    my $features = {
        snapshot => {
            current => { qcow2 => 1, raw => 1, vmdk => 1, subvol => 1 },
            snap => { qcow2 => 1, raw => 1, vmdk => 1, subvol => 1 }
        },
        clone => {
            base => { qcow2 => 1, raw => 1, vmdk => 1, subvol => 1 },
            current => { raw => 1 },
            snap => { raw => 1 },
        },
        template => {
            current => { qcow2 => 1, raw => 1, vmdk => 1, subvol => 1 },
        },
        copy => {
            base => { qcow2 => 1, raw => 1, vmdk => 1, subvol => 1 },
            current => { qcow2 => 1, raw => 1, vmdk => 1, subvol => 1 },
            snap => { qcow2 => 1, raw => 1 },
        },
        sparseinit => {
            base => { qcow2 => 1, raw => 1, vmdk => 1, subvol => 1 },
            current => { qcow2 => 1, raw => 1, vmdk => 1, subvol => 1 },
        },
    };

    my ($vtype, $name, $vmid, $basename, $basevmid, $isBase, $format) = $class->parse_volname($volname);

    my $key = undef;
    if ($snapname) {
        $key = 'snap';
    } else {
        $key =  $isBase ? 'base' : 'current';
    }

    # clone_image copies a qcow2 disk at once when the copy is a whole disk, and its
    # snapshots when they are MooseFS copies.
    if ($feature eq 'clone' && $key ne 'base' && $vtype eq 'images' && $format eq 'qcow2') {
        $features->{clone}->{$key}->{qcow2} = $snapname
            ? $class->moosefs_storage_snapshots($scfg, $volname)
            : moosefs_copies_whole($scfg, $vmid, $name, $format);
    }

    # If mfsbdev is active, qcow2 and vmdk are generally not supported for NBD-backed devices.
    # However, we want to keep them enabled for efidisks, as they will be file-backed.
    if ($scfg->{mfsbdev}) {
        if (!(defined($name) && $name =~ m/efidisk/i)) {
            log_debug "[volume_has_feature] mfsbdev is ON and '$name' is NOT an efidisk. Disabling qcow2/vmdk for $feature/$key.";
            $features->{$feature}->{$key}->{qcow2} = 0;
            $features->{$feature}->{$key}->{vmdk} = 0;
        } else {
            log_debug "[volume_has_feature] mfsbdev is ON but '$name' IS an efidisk. qcow2/vmdk support remains for $feature/$key.";
        }
    }

    # Not defined(): a format switched off above is defined, as 0.
    return 1 if $features->{$feature}->{$key}->{$format};
    return undef;
}

sub get_formats {
    my ($class, $scfg, $storeid) = @_;

    # In bdev mode, only support raw format
    if ($scfg->{mfsbdev}) {
        return { default => 'raw', valid => { 'raw' => 1 } };
    }

    # In non-bdev mode, support all formats but default to raw
    return {
        default => 'raw',
        valid => {
            'raw' => 1,
            'qcow2' => 1,
            'vmdk' => 1,
        }
    };
}

sub parse_name_dir {
    my $name = shift;
    return PVE::Storage::Plugin::parse_name_dir($name);
}

sub parse_volname {
    my ($class, $volname) = @_;

    if (ref($volname) eq 'HASH') {
        $volname = $volname->{volid} || $volname->{name}
            || die "[parse_volname] invalid hashref volname with no 'volid' or 'name'";
    }

    # If $volname is not a defined scalar, or if it's a reference (e.g., HASHref),
    # log the situation and delegate to the parent class's implementation.
    # This handles cases where PVE calls with undef during cleanup.
    unless (defined $volname && !ref($volname)) {
        log_debug "[parse-volname] volname is not a defined non-reference scalar: " .
                  (defined $volname ? ref($volname) : 'undef') .
                  ". Delegating to SUPER::parse_volname.";
        return $class->SUPER::parse_volname($volname);
    }

    log_debug "[parse-volname] Parsing volume name: $volname";

    my $storeid;
    if ($volname =~ m/^([^:]+):(.+)$/) {
        $storeid = $1;
        $volname = $2;
    }

    # A linked qcow2 clone (<base vmid>/<base>/<vmid>/<name>) is left to PVE.
    if ($volname =~ m!^(\d+)/([^/]+)$!) {
        my ($vmid, $name) = ($1, $2);
        my $format = 'raw';
        $format = 'qcow2' if $name =~ /\.qcow2$/;
        $format = 'vmdk'  if $name =~ /\.vmdk$/;
        my $is_base = $name =~ /^base-/ ? 1 : undef;
        return ('images', $name, $vmid, undef, undef, $is_base, $format, $storeid);
    }

    elsif ($volname =~ m!^((vm|base)-(\d+)-\S+)$!) {
        my ($name, $is_base, $vmid) = ($1, $2 eq 'base', $3);
        my $format = 'raw';
        $format = 'qcow2' if $name =~ /\.qcow2$/;
        $format = 'vmdk'  if $name =~ /\.vmdk$/;
        return ('images', $name, $vmid, undef, undef, $is_base, $format, $storeid);
    }

    return $class->SUPER::parse_volname($volname);
}

sub alloc_image {
    my ($class, @args) = @_;

    my ($storeid, $scfg, $vmid, $fmt, $name, $size);

    if (ref($args[1]) eq 'HASH') {
        # Correct signature (from other plugin code)
        ($storeid, $scfg, $vmid, $fmt, $name, $size) = @args;
    } else {
        # Legacy signature (what `PVE::Storage` actually calls)
        ($storeid, $vmid, $fmt, $name, $size) = @args;
        $scfg = PVE::Storage::config()->{ids}->{$storeid}
            or die "alloc_image: unable to resolve config for '$storeid'";
    }

    # If mfsbdev is not enabled, or if the volume is an efidisk, bypass the NBD logic.
    # We bypass the NBD logic for any disk of size <= 8MiB, as it's very likely an EFI disk.
    # Also bypass NBD logic for VM state files (vm-XXX-state-NAME.raw) which should remain as regular files
    return $class->SUPER::alloc_image($storeid, $scfg, $vmid, $fmt, $name, $size)
        if !$scfg->{mfsbdev} or $size <= 8 * 1024 or (defined($name) && $name =~ /^vm-\d+-state-/);

    die "mfsbdev only supports raw format" if $fmt ne 'raw';
    $name = $class->find_free_diskname($storeid, $scfg, $vmid, $fmt, 1) if !$name;

    # Since API 16: refuse a name for another format and add a missing
    # extension. Proxmox doesn't list volumes without one.
    $name = $class->volname_for_format($name, $fmt, 0) if $class->can('volname_for_format');

    ($vmid) = $vmid =~ /\A([0-9]+)\z/ or die "invalid MooseFS volume owner\n";
    ($name) = $name =~ /\A([-\w.]+)\z/ or die "invalid MooseFS volume name\n";
    my ($mountpoint) = $scfg->{path} =~ m{\A(/.+)\z} or die "invalid MooseFS storage path\n";
    my $image_dir = "$mountpoint/images/$vmid";
    File::Path::make_path($image_dir);

    my $file = "$image_dir/$name";
    sysopen(my $image, $file, O_WRONLY | O_CREAT | O_EXCL, 0666)
        or die "cannot create MooseFS image '$file': $!\n";

    if (!truncate($image, $size * 1024) || !close($image)) {
        my $error = $!;
        unlink($file) or warn "cannot remove incomplete MooseFS image '$file': $!\n";
        die "cannot set size of MooseFS image '$file': $error\n";
    }

    # Activation maps the volume when a consumer needs the block device.
    return "$vmid/$name";
}

# Only let one process on this node change a disk's mapping at a time. mfsbdev
# can map a file twice if a second request arrives while the first is starting.
# A process can take this lock again while it already holds it.
# A file name for a disk on a storage's NBD bridge.
sub moosefs_bdev_key {
    my ($scfg, $mfs_path) = @_;

    my $name = ($scfg->{mfsnbdlink} || '/dev/mfs/nbdsock') . $mfs_path;
    $name =~ s/[^a-zA-Z0-9.-]/_/g;
    my ($safe) = $name =~ /\A([a-zA-Z0-9._-]+)\z/;
    return $safe;
}

sub moosefs_bdev_lock {
    my ($scfg, $mfs_path, $code) = @_;

    my $safe = moosefs_bdev_key($scfg, $mfs_path);

    # Proxmox keeps its own storage locks here. Other users can't write to it.
    my $lockdir = '/var/lock/pve-manager';
    mkdir $lockdir;
    my $result = PVE::Tools::lock_file("$lockdir/pve-moosefs-$safe", 60, $code);
    die $@ if $@;
    return $result;
}

# A process that gets a disk's device opens it a moment later, after the lock is
# released. A parallel clone does this. Record that the process got the device,
# so that deactivating the disk in the meantime doesn't take it away.
use constant LEASE_SECONDS => 60;

# Mappings don't survive a reboot, so neither do these.
sub moosefs_bdev_lease_dir {
    return '/run/pve-moosefs/leases';
}

# Tell a process from a later one with the same ID.
sub process_start_time {
    my ($pid) = @_;

    my $stat = eval { PVE::Tools::file_read_firstline("/proc/$pid/stat") } // return undef;
    # Field 22. The name in field 2 can contain spaces and parentheses.
    my ($fields) = $stat =~ /\)\s+(.*)\z/ or return undef;
    return (split(/\s+/, $fields))[19];
}

# Call with the disk's lock held, when handing out its device.
sub moosefs_bdev_lease {
    my ($scfg, $mfs_path) = @_;

    eval {
        my $dir = moosefs_bdev_lease_dir();
        File::Path::make_path($dir, { mode => 0700 });
        my $start = process_start_time($$) // die "cannot read this process's start time\n";
        # Remove old records, so they don't pile up for disks that stay mapped.
        moosefs_bdev_lease_holder($scfg, $mfs_path);
        my $file = "$dir/" . moosefs_bdev_key($scfg, $mfs_path) . ".$$";
        PVE::Tools::file_set_contents($file, "$start\n");
    };
    warn "cannot record that process $$ uses '$mfs_path': $@" if $@;
}

# The processes this one descends from. Proxmox commands get a disk's path, then
# do the work in a child task, which counts as the same user of the disk.
sub process_ancestors {
    my %ancestors;
    my $pid = getppid();
    while ($pid > 1 && !$ancestors{$pid}++) {
        my $stat = eval { PVE::Tools::file_read_firstline("/proc/$pid/stat") } // last;
        # Field 4. The name in field 2 can contain spaces and parentheses.
        ($pid) = $stat =~ /\)\s+\S+\s+([0-9]+)/ or last;
    }
    return \%ancestors;
}

# Call with the disk's lock held. Return another live process that got the disk's
# device in the last LEASE_SECONDS, or undef. Remove the other records. This
# process and its ancestors don't count.
sub moosefs_bdev_lease_holder {
    my ($scfg, $mfs_path) = @_;

    my $dir = moosefs_bdev_lease_dir();
    my $key = moosefs_bdev_key($scfg, $mfs_path);
    opendir(my $leases, $dir) or return undef;
    my $ancestors = process_ancestors();
    my $holder;
    for my $entry (readdir($leases)) {
        my ($pid) = $entry =~ /\A\Q$key\E\.([0-9]+)\z/ or next;
        my $file = "$dir/$key.$pid";
        my $start = eval { PVE::Tools::file_read_firstline($file) };
        my $age = time() - ((stat($file))[9] // 0);
        if ($pid != $$ && !$ancestors->{$pid} && $age < LEASE_SECONDS && defined($start)
            && (process_start_time($pid) // '') eq $start) {
            $holder //= $pid;
            next;
        }
        unlink($file);
    }
    closedir($leases);
    return $holder;
}

sub moosefs_bdev_find_mapping {
    my ($scfg, $mfs_path) = @_;

    my ($device, $inode);
    run_command(mfsbdev_command($scfg, 'list'), outfunc => sub {
        my ($line) = @_;
        if ($line =~ m{^file:\s+\Q$mfs_path\E\s+;\s+device:\s+(/dev/nbd[0-9]+)\s+;}) {
            $device = $1;
            # The file the mapping has open. Older daemons don't report it.
            ($inode) = $line =~ m{;\s+inode:\s+([0-9]+)\s*$};
        }
    }, errmsg => "cannot verify NBD mapping for '$mfs_path'");
    return wantarray ? ($device, $inode) : $device;
}

sub moosefs_bdev_lookup_mapping {
    my ($scfg, $mfs_path, $wait_for_mapping) = @_;

    # Never look up a disk on a bridge that serves another subfolder.
    moosefs_bdev_check_bridge($scfg);

    for my $attempt (1 .. 3) {
        my $device = eval { moosefs_bdev_find_mapping($scfg, $mfs_path) };
        my $error = $@;
        if (!$error) {
            return $device if $device || !$wait_for_mapping || $attempt == 3;
        } else {
            die "MooseFS NBD lookup failed for '$mfs_path': $error" if $attempt == 3;
            log_debug "MooseFS NBD lookup attempt $attempt failed for '$mfs_path': $error";
        }
        select(undef, undef, undef, 0.5);
    }
}

sub moosefs_bdev_unmap_verified {
    my ($scfg, $mfs_path) = @_;

    moosefs_bdev_check_bridge($scfg) if moosefs_bdev_is_active($scfg);
    return moosefs_bdev_lock($scfg, $mfs_path, sub {
        return moosefs_bdev_unmap_locked($scfg, $mfs_path);
    });
}

sub moosefs_bdev_unmap_locked {
    my ($scfg, $mfs_path) = @_;

    my $socket = $scfg->{mfsnbdlink} || '/dev/mfs/nbdsock';
    return 0 if !-e $socket && !-l $socket;
    my $mapped = moosefs_bdev_find_mapping($scfg, $mfs_path) or return 0;

    eval {
        run_command(mfsbdev_command($scfg, 'unmap', '-f', $mfs_path),
            errmsg => "cannot unmap MooseFS device '$mfs_path'");
    };
    my $unmap_error = $@;
    if (moosefs_bdev_find_mapping($scfg, $mfs_path)) {
        die "MooseFS device '$mfs_path' is still mapped after unmap: $unmap_error\n";
    }

    # The kernel can release the device a few milliseconds later. Only warn if it
    # takes too long, since another disk may already be using the device.
    my ($name) = $mapped =~ m{\A/dev/(nbd[0-9]+)\z};
    for my $attempt (0 .. 100) {
        Time::HiRes::usleep(20_000) if $attempt;
        my $sectors = eval { PVE::Tools::file_read_firstline("/sys/class/block/$name/size") };
        return 1 if !$sectors;
    }
    warn "$mapped still has a size 2 seconds after unmapping '$mfs_path'\n";
    return 1;
}

# Describe what is using an NBD device, or return undef if nothing is.
sub nbd_device_user {
    my ($device) = @_;

    my ($name) = $device =~ m{\A/dev/(nbd[0-9]+)\z} or die "invalid NBD device '$device'\n";

    # Mounts (including those inside containers), device mapper and swap claim
    # the device exclusively. Partitions claim it through the whole disk.
    sysopen(my $fh, "/dev/$name", O_RDONLY | O_EXCL) or return "a mount or another device ($!)";
    close($fh);

    for my $file (glob("/sys/block/loop*/loop/backing_file")) {
        my $backing = eval { PVE::Tools::file_read_firstline($file) } // next;
        my $target = -l $backing ? readlink($backing) : $backing;
        return "loop device $1"
            if $target =~ m{\A/dev/\Q$name\E(?:p[0-9]+)?\z} && $file =~ m{/(loop[0-9]+)/};
    }

    # Only read the links. Following one could block on an unreachable storage.
    opendir(my $proc, '/proc') or die "cannot check for users of $device: $!\n";
    for my $entry (readdir($proc)) {
        my ($pid) = $entry =~ /\A([0-9]+)\z/ or next;
        my $exe = readlink("/proc/$pid/exe") // '';
        next if $exe =~ m{/mfsbdev(?: \(deleted\))?\z};
        opendir(my $fds, "/proc/$pid/fd") or next;
        for my $fd (readdir($fds)) {
            my $target = readlink("/proc/$pid/fd/$fd") // next;
            return "process $pid ($exe)" if $target =~ m{\A/dev/\Q$name\E(?:p[0-9]+)?\z};
        }
        closedir($fds);
    }
    closedir($proc);
    return undef;
}

# Wait up to a second for a device to stop being used, since udev can open it
# briefly. Return what is still using it, or undef if nothing is.
sub nbd_device_wait_unused {
    my ($device) = @_;

    my $user;
    for my $attempt (1 .. 5) {
        $user = nbd_device_user($device);
        return undef if !defined($user);
        Time::HiRes::usleep(200_000);
    }
    return $user;
}

# A mapping keeps using the file it opened, even if a rollback on another node
# has replaced it. Remove the mapping if that happened, so the disk is mapped
# again. Keep it otherwise: another process may be about to open the device.
# Looking up a path only needs the check: it must not return a device for the
# old file, but has no reason to clear the cache or remap a disk that an older
# mfsbdev serves, which activation already does.
sub moosefs_bdev_release_stale {
    my ($scfg, $mfs_path, $lookup_only) = @_;

    return if !moosefs_bdev_is_active($scfg);
    moosefs_bdev_lookup_mapping($scfg, $mfs_path, 0) or return;
    my ($device, $mapped_inode) = moosefs_bdev_find_mapping($scfg, $mfs_path);
    return if !$device;
    # Keep the mapping if the file can't be checked. The mount may be unavailable.
    my $inode = (stat("$scfg->{path}$mfs_path"))[1] or return;

    # An older mfsbdev, still running after an upgrade, doesn't say which file it
    # has open. Map an unused disk again, so a replaced file is never served. A disk
    # in use belongs to a guest running here, and a file can't be replaced (rolled
    # back) while its guest runs, so keep it and clear its cache.
    if (!defined($mapped_inode)) {
        return if $lookup_only;
        return moosefs_bdev_unmap_verified($scfg, $mfs_path)
            if !defined(nbd_device_wait_unused($device));
        $mapped_inode = $inode;
    }
    if ($mapped_inode == $inode) {
        return if $lookup_only;
        # Another node may have written to this file since it was mapped here, so
        # the kernel's cache for the device can be out of date. Clear it without
        # disconnecting the device.
        run_command(['/usr/sbin/blockdev', '--flushbufs', $device],
            errmsg => "cannot clear the cache of $device for '$mfs_path'");
        return;
    }

    my $user = nbd_device_wait_unused($device);
    return moosefs_bdev_unmap_verified($scfg, $mfs_path) if !defined($user);
    die "$device is using an old copy of '$mfs_path', which has been replaced, and can't be "
        . "mapped again because it's in use by $user. Stop whatever is using it first.\n";
}

# A disk can be deleted on another node while it is still mapped here. The
# mapping keeps the file open, so MooseFS can't free its space. Remove it, but
# only if the file is really missing and nothing is using the device.
sub moosefs_bdev_remove_deleted {
    my ($scfg) = @_;

    return if !moosefs_bdev_check_bridge($scfg);

    # If this can't be read, the mount may be broken and files only look missing.
    opendir(my $images, "$scfg->{path}/images") or return;
    closedir($images);

    my $mappings = {};
    run_command(mfsbdev_command($scfg, 'list'), timeout => 5, outfunc => sub {
        my ($line) = @_;
        $mappings->{$1} = $2
            if $line =~ m{^file:\s+(/images/[0-9]+/[-\w.]+)\s+;\s+device:\s+(/dev/nbd[0-9]+)\s+;};
    }, errmsg => 'cannot list NBD mappings');

    for my $mfs_path (sort keys %$mappings) {
        next if lstat("$scfg->{path}$mfs_path") || !$!{ENOENT};
        next if defined(nbd_device_user($mappings->{$mfs_path}));
        warn "removing NBD mapping $mappings->{$mfs_path} for deleted disk '$mfs_path'\n";
        eval { moosefs_bdev_unmap_verified($scfg, $mfs_path) };
        warn $@ if $@;
    }
}

# Raw snapshots are separate MooseFS files, stored by snapshot and disk name.
sub remove_disk_snapshots {
    my ($image_dir, $name) = @_;

    my $root = "$image_dir/snaps";
    return if -l $root;
    if (!opendir(my $directory, $root)) {
        return if $!{ENOENT};
        die "cannot open MooseFS snapshot directory '$root': $!\n";
    } else {
        for my $entry (readdir($directory)) {
            next if $entry eq '.' || $entry eq '..';
            my ($snapshot) = $entry =~ /\A([-\w.]+)\z/;
            next if !defined($snapshot);
            my $path = "$root/$snapshot";
            next if -l $path || !-d $path;

            my $file = "$path/$name";
            unlink($file) or die "cannot delete MooseFS snapshot '$file': $!\n"
                if -f $file && !-l $file;
            rmdir($path);
        }
        closedir($directory);
    }
    rmdir($root);
}

# Unmap a disk before it's deleted or renamed. mfsbdev disconnects a device even
# if it's in use, so refuse instead, as deactivation does. Returns true if the
# disk was mapped.
sub moosefs_bdev_release_unused {
    my ($scfg, $mfs_path, $action) = @_;

    return 0 if !$scfg->{mfsbdev};
    return moosefs_bdev_lock($scfg, $mfs_path, sub {
        my $device = moosefs_bdev_is_active($scfg) && moosefs_bdev_lookup_mapping($scfg, $mfs_path, 0);
        my $user = $device ? nbd_device_wait_unused($device) : undef;
        die "cannot $action: $device is in use by $user\n" if defined($user);
        return moosefs_bdev_unmap_locked($scfg, $mfs_path);
    });
}

sub free_image {
    my ($class, $storeid, $scfg, $volname, $isBase, $format_param) = @_;

    $scfg = PVE::Storage::config()->{ids}->{$storeid} unless ref($scfg) eq 'HASH';

    unless (defined $volname) {
        log_debug "[free_image] volname is undefined, skipping";
        return undef;
    }

    # $vol_format is the format determined by parse_volname, $format_param is what PVE passed to free_image directly.
    # We typically rely on $vol_format if available for internal logic.
    my ($vtype, $parsed_name, $vmid, undef, undef, undef, $vol_format) = $class->parse_volname($volname);

    return $class->SUPER::free_image($storeid, $scfg, $volname, $isBase, $format_param)
        if $vtype ne 'images' || $vol_format !~ /\A(?:raw|qcow2)\z/
        || $parsed_name =~ /^vm-\d+-(?:state-|tpmstate)/;

    ($vmid) = $vmid =~ /\A([0-9]+)\z/ or die "invalid MooseFS volume owner\n";
    ($parsed_name) = $parsed_name =~ /\A([-\w.]+)\z/ or die "invalid MooseFS volume name\n";
    my ($mountpoint) = $scfg->{path} =~ m{\A(/.+)\z} or die "invalid MooseFS storage path\n";
    my $image_dir = "$mountpoint/images/$vmid";
    my $file = "$image_dir/$parsed_name";

    my $mfs_path = "/images/$vmid/$parsed_name";
    my $unmapped = moosefs_bdev_release_unused($scfg, $mfs_path, "delete '$storeid:$volname'");

    # A template's disk is protected. Lift that only once nothing uses it.
    moosefs_eattr('del', 'immutable', $file) if $parsed_name =~ /^base-/ && -e $file;

    my $result;
    # PVE's own deletion would try chattr on a template's disk, which MooseFS doesn't support.
    if ($unmapped || $parsed_name =~ /^base-/) {
        unlink($file) or die "cannot delete '$file': $!\n" if -e $file;
    } else {
        $result = $class->SUPER::free_image($storeid, $scfg, $volname, $isBase, $format_param);
    }

    remove_disk_snapshots($image_dir, $parsed_name);
    rmdir($image_dir);
    return $result;
}

sub is_nbd_lock_conflict {
    my ($message) = @_;
    return $message =~ /MFS file [^\r\n]+ is locked \(likely mapped elsewhere\)/;
}

sub is_nbd_slot_exhaustion {
    my ($message) = @_;
    return $message =~ /can't find free NBD device/;
}

sub verify_nbd_geometry {
    my ($backing_path, $nbd_path) = @_;

    my ($device) = $nbd_path =~ m{^/dev/(nbd[0-9]+)$};
    my $prefix = "MooseFS NBD geometry check failed for $backing_path on $nbd_path";
    die "$prefix: invalid NBD device\n" if !defined($device);

    my $file_size = -s $backing_path;
    # mfsbdev can report a successful map a few milliseconds before the kernel
    # sets the device size, so give a zero size time to settle.
    my $sectors;
    for my $attempt (0 .. 100) {
        Time::HiRes::usleep(20_000) if $attempt;
        $sectors = eval { PVE::Tools::file_read_firstline("/sys/class/block/$device/size") };
        last if !defined($sectors) || $sectors ne '0';
    }
    die "$prefix: cannot read the backing file or kernel device size\n"
        if !defined($file_size) || !defined($sectors) || $sectors !~ /^[0-9]+$/ || !$sectors;

    my $device_size = $sectors * 512;
    return if $file_size == $device_size;

    my $recovery = $file_size > $device_size
        ? 'retry the grow at the current backing file size'
        : 'stop all users of the device, then unmap and remap it offline';
    die "$prefix: backing file is $file_size bytes, kernel device is $device_size bytes; $recovery\n";
}

# If a file grew outside Proxmox, grow its mapping to match. This is safe while
# the disk is in use. Never shrink it here. verify_nbd_geometry() checks the result.
sub moosefs_bdev_grow_mapping {
    my ($scfg, $mfs_path, $device) = @_;

    my ($name) = $device =~ m{\A/dev/(nbd[0-9]+)\z} or return;
    my $file_size = -s "$scfg->{path}$mfs_path";
    my $sectors = eval { PVE::Tools::file_read_firstline("/sys/class/block/$name/size") };
    return if !$file_size || !$sectors || $file_size <= $sectors * 512;

    warn "growing NBD mapping $device for '$mfs_path' to $file_size bytes to match its file\n";
    eval {
        run_command(mfsbdev_command($scfg, 'resize', '-f', $mfs_path, '-s', $file_size),
            outfunc => sub {}, errmsg => "cannot grow NBD mapping $device");
    };
    warn $@ if $@;
}

# mfsbdev serves a read-only mapping without telling the kernel, so writes only
# fail with I/O errors. Set the kernel's flag for every mapping: it outlives the
# mapping, so a device used for a template's disk would stay read-only.
sub nbd_set_read_only {
    my ($device, $read_only) = @_;

    run_command(['/usr/sbin/blockdev', $read_only ? '--setro' : '--setrw', $device],
        errmsg => "cannot make $device " . ($read_only ? 'read-only' : 'writable'));
}

sub map_volume {
    my ($class, $storeid, $scfg, $volname, $snapname, $hints) = @_;

    # Ensure $scfg is a hashref if it was passed as a storeid (though less likely for this internal func)
    $scfg = PVE::Storage::config()->{ids}->{$storeid} unless ref($scfg) eq 'HASH';

    return undef if ref($scfg) ne 'HASH' || !defined($volname);

    my ($vtype, $name, $vmid, undef, undef, undef, $format) = $class->parse_volname($volname);
    if (!$scfg->{mfsbdev} || $vtype ne 'images' || $format ne 'raw' || defined($snapname)
        || ($name && $name =~ /^vm-\d+-tpmstate/)) {
        return scalar $class->filesystem_path($scfg, $volname, $snapname);
    }

    if ($name =~ /^vm-\d+-state-/) {
        return scalar $class->SUPER::filesystem_path($scfg, $volname, $snapname);
    }

    my $mfs_path = "/images/$vmid/$name";
    my $full_path = "$scfg->{path}$mfs_path";
    my $initial_size = -s $full_path;
    if (defined($initial_size) && $initial_size > 0 && $initial_size <= 8 * 1024 * 1024) {
        # Resolve legacy mappings if present, but do not map a small file.
        return scalar $class->filesystem_path($scfg, $volname, $snapname);
    }

    return moosefs_bdev_lock($scfg, $mfs_path, sub {
        my $nbd = $class->map_volume_locked($storeid, $scfg, $volname, $snapname, $mfs_path);
        if (defined($nbd) && $nbd =~ m{\A(/dev/nbd[0-9]+)\z}) {
            my $device = $1;
            nbd_set_read_only($device, $mfs_path =~ m{/base-[^/]+\z} ? 1 : 0);
            moosefs_bdev_lease($scfg, $mfs_path);
        }
        return $nbd;
    });
}

sub map_volume_locked {
    my ($class, $storeid, $scfg, $volname, $snapname, $mfs_path) = @_;

    my $full_path = "$scfg->{path}$mfs_path";

    # Check if MooseFS bdev is active
    if (!moosefs_bdev_check_bridge($scfg, $storeid)) {
        log_debug "MooseFS bdev is not active, activating it";
        moosefs_start_bdev($scfg, $storeid);
    }

    # The lock means no other process can be in the middle of mapping this disk.
    # Never reuse, or grow, a mapping of a file that has since been replaced.
    moosefs_bdev_release_stale($scfg, $mfs_path, 1);
    if (my $nbd = moosefs_bdev_lookup_mapping($scfg, $mfs_path, 0)) {
        moosefs_bdev_grow_mapping($scfg, $mfs_path, $nbd);
        verify_nbd_geometry($full_path, $nbd);
        return $nbd;
    }

    my $size_bytes = -s $full_path;
    if (!defined $size_bytes || $size_bytes <= 0) {
        log_debug "Cannot determine size for volume $volname from file, size=" . ($size_bytes // 'none');
        return undef;
    }

    my $size_kib = int($size_bytes / 1024);
    log_debug "Activating volume $volname with size $size_bytes bytes ($size_kib KiB)";

    # Check if NBD module is loaded before trying to map
    my $nbd_loaded = -d "/sys/module/nbd";
    if (!$nbd_loaded) {
        # Try to load the nbd module
        eval { run_command(['/usr/sbin/modprobe', 'nbd', 'max_part=16'], errmsg => 'Failed to load nbd module'); };
        # Never use the file instead: the storage is set to use NBD.
        die "Cannot map '$storeid:$volname': cannot load the nbd kernel module: $@" if $@;
    }

    # FIX #54: Retry mapping with exponential backoff for "link exists" errors
    my $map_retries = 5;
    my $map_backoff = 0.1; # Start with 100ms
    my $map_output = '';
    my $map_success = 0;

    for (my $attempt = 0; $attempt < $map_retries; $attempt++) {
        # Don't give mfsbdev a size: it then creates the file if it's missing, so the
        # guest would get an empty disk. Without one, it uses the file's own size.
        my $map_cmd = mfsbdev_command($scfg, 'map', '-f', $mfs_path);
        # A template's disk is immutable, so it can only be opened read-only.
        push @$map_cmd, '-r' if $mfs_path =~ m{/base-[^/]+\z};
        my $link = moosefs_bdev_link_name($scfg, $mfs_path);
        push @$map_cmd, '-n', $link if defined($link);

        $map_output = '';
        my $map_error = '';
        eval {
            run_command($map_cmd,
                errfunc => sub {
                    my ($line) = @_;
                    $map_error .= "$line\n";
                    print STDERR "$line\n";
                },
                outfunc => sub { $map_output .= shift; },
                errmsg => 'mfsbdev map failed');
            $map_success = 1;
        };

        if ($map_success) {
            last; # Mapping succeeded, exit retry loop
        }

        if ($@) {
            my $error = $@;
            log_debug "Map attempt $attempt failed: $error";

            my $diagnostics = "$map_error\n$map_output\n$error";
            if (is_nbd_lock_conflict($diagnostics)) {
                die "Cannot map '$storeid:$volname': MFS file $mfs_path is locked "
                    . "(likely mapped elsewhere). Check the current mapping owner before retrying.\n";
            }

            # FIX #54: Handle "link exists" error - another disk might be mapping simultaneously
            if ($error =~ /link exists/i && $attempt < $map_retries - 1) {
                log_debug "Link exists error detected, waiting ${map_backoff}s before retry $attempt";
                select(undef, undef, undef, $map_backoff);
                $map_backoff *= 1.5; # Exponential backoff
                next; # Try again
            }

            if (is_nbd_slot_exhaustion($diagnostics)) {
                die "Cannot map '$storeid:$volname': can't find free NBD device. "
                    . "Free an NBD slot or increase the nbd module's nbds_max setting.\n";
            }

            # Fail rather than use the file. Another node may have this disk mapped,
            # and the guest would quietly use a different path and cache.
            if ($attempt == $map_retries - 1) {
                chomp(my $said = $map_error);
                die "Cannot map '$storeid:$volname': $error"
                    . (length($said) ? "mfsbdev said: $said\n" : '');
            }
        }
    }

    if ($map_output =~ m|->(/dev/nbd\d+)|) {
        my $nbd_path = $1;
        log_debug "Found NBD device $nbd_path for volume $volname";
        return $nbd_path;
    }

    # The output may have changed. Ask mfsbdev which device it used.
    log_debug "No NBD device found in output: $map_output";
    my $nbd = moosefs_bdev_lookup_mapping($scfg, $mfs_path, 1);
    return $nbd if $nbd;
    die "Cannot map '$storeid:$volname': mfsbdev reported success, but the disk is not mapped\n";
}

sub activate_volume {
    my ($class, $storeid, $scfg, $volname, $snapname, $cache, $hints) = @_;

    # Defensive - make sure $scfg is a hashref, not a storeid
    $scfg = PVE::Storage::config()->{ids}->{$storeid} unless ref($scfg) eq 'HASH';

    log_debug "[activate-volume] Activating volume $volname";
    die "Expected hashref for \$scfg in activate_volume, got: $scfg" unless ref($scfg) eq 'HASH';

    # Snapshots are never mapped, so only check that the file exists.
    return $class->SUPER::activate_volume($storeid, $scfg, $volname, $snapname, $cache, $hints)
        if !$scfg->{mfsbdev} || defined($snapname);

    my ($vtype, $name, $vmid, undef, undef, undef, $format) = $class->parse_volname($volname);
    if ($vtype eq 'images' && $format eq 'raw' && $name !~ /^vm-\d+-(?:state-|tpmstate)/) {
        my $mfs_path = "/images/$vmid/$name";
        moosefs_bdev_lock($scfg, $mfs_path, sub {
            moosefs_bdev_release_stale($scfg, $mfs_path);
            $class->map_volume($storeid, $scfg, $volname, $snapname, $hints);
        });
    } else {
        $class->map_volume($storeid, $scfg, $volname, $snapname, $hints);
    }

    return 1;
}

sub deactivate_volume {
    my ($class, $storeid, $scfg, $volname, $snapname, $cache) = @_;

    # Defensive - make sure $scfg is a hashref, not a storeid
    $scfg = PVE::Storage::config()->{ids}->{$storeid} unless ref($scfg) eq 'HASH';

    return $class->SUPER::deactivate_volume($storeid, $scfg, $volname, $snapname, $cache) if !$scfg->{mfsbdev};

    my ($vtype, $name, $vmid, undef, undef, undef, $format) = $class->parse_volname($volname);
    return $class->SUPER::deactivate_volume($storeid, $scfg, $volname, $snapname, $cache)
        if $vtype ne 'images';

    if (!defined($snapname) && $format eq 'raw' && $name !~ /^vm-\d+-(?:state-|tpmstate)/) {
        my $mfs_path = "/images/$vmid/$name";
        moosefs_bdev_lock($scfg, $mfs_path, sub {
            # mfsbdev disconnects a device even if it's in use. Refuse instead, as LVM
            # does. For example, a parallel clone may still be reading this disk.
            return if !moosefs_bdev_is_active($scfg);
            my $device = moosefs_bdev_lookup_mapping($scfg, $mfs_path, 0) or return;
            my $user = nbd_device_wait_unused($device);
            die "cannot deactivate '$storeid:$volname': $device is in use by $user\n"
                if defined($user);
            # Something may have got the device but not opened it yet.
            if (defined(my $pid = moosefs_bdev_lease_holder($scfg, $mfs_path))) {
                die "cannot deactivate '$storeid:$volname': $device is about to be used by "
                    . "process $pid, which asked for it less than " . LEASE_SECONDS
                    . " seconds ago\n";
            }
            moosefs_bdev_unmap_verified($scfg, $mfs_path);
        });
    }

    return 1;
}

sub path {
    my ($class, $scfg, $volname, $storeid, $snapname) = @_;

    # sanity check: volname must be a simple scalar
    # also handle case where volname is undef before ref() check
    if (defined $volname && ref($volname)) {
        Carp::confess("[${\__PACKAGE__}::path] called with invalid volname: "
            . ref($volname));
    }

    # Return early if volname is undefined
    unless (defined $volname) {
        log_debug "[path] volname is undefined, returning filesystem_path";
        return $class->filesystem_path($scfg, $volname, $snapname);
    }

    # FIX #51: TPM state files require special handling - they must be directory paths
    # Windows TPM expects specific file:// protocol paths that must be absolute
    if (defined $volname && $volname =~ /tpm/i) {
        my ($tpm_path, $tpm_vmid, $tpm_vtype) =
            $class->filesystem_path($scfg, $volname, $snapname);

        # For TPM state files, ensure the directory exists with proper permissions
        if ($tpm_path && $tpm_path =~ /tpmstate/) {
            # Ensure parent directory exists
            use File::Basename;
            my $tpm_dir = dirname($tpm_path);

            if (!-d $tpm_dir) {
                log_debug "[path] Creating TPM state directory: $tpm_dir";
                eval {
                    File::Path::make_path($tpm_dir, { mode => 0700 });
                };
                if ($@) {
                    log_debug "[path] Failed to create TPM directory $tpm_dir: $@";
                }
            }

            log_debug "[path] TPM state path resolved to: $tpm_path";
        }

        return wantarray ? ($tpm_path, $tpm_vmid, $tpm_vtype) : $tpm_path;
    }

    return $class->filesystem_path($scfg, $volname, $snapname) if defined($snapname);

    # PVE's raw importer streams into the backing file before activation.
    if (ref($scfg) eq 'HASH' && $scfg->{moosefs_raw_import}) {
        return $class->SUPER::filesystem_path($scfg, $volname, $snapname);
    }

    # fallback to default if bdev not enabled
    if (!ref($scfg) || !$scfg->{mfsbdev}) {
        return $class->filesystem_path($scfg, $volname, $snapname);
    }

    # Disks of 8 MiB or less (such as EFI disks) use the file directly. Check the
    # file's size, because an NBD device has no size while it's being remapped.
    my $size_in_bytes = -s scalar($class->SUPER::filesystem_path($scfg, $volname, $snapname));

    if (defined($size_in_bytes) && $size_in_bytes <= 8 * 1024 * 1024) { # Compare bytes to bytes
        log_debug "[path] Vol: $volname ($size_in_bytes bytes) is small/EFI disk. Forcing filesystem_path.";
        return $class->filesystem_path($scfg, $volname, $snapname);
    }

    log_debug "[path] Vol: $volname. Not a small/EFI disk based on size (or size check failed). Attempting MooseFS NBD lookup.";

    # Never return the file if mapping fails: the storage is set to use NBD.
    my $nbd = eval { $class->map_volume($storeid, $scfg, $volname, $snapname) };
    if (my $error = $@) {
        my $disk = defined($storeid) ? "$storeid:$volname" : $volname;
        die $error if index($error, "'$disk'") >= 0;
        die "Cannot map '$disk': $error";
    }

    if ($nbd && -b $nbd) {
        my ($vtype_nbd, $name_nbd, $vmid_nbd) = $class->parse_volname($volname);
        log_debug "[path] using NBD $nbd for $volname (vmid $vmid_nbd, name $name_nbd, type $vtype_nbd)";
        return wantarray ? ($nbd, $vmid_nbd, $vtype_nbd) : $nbd;
    }

    log_debug "[path] no NBD found for $volname; defaulting back to filesystem_path.";
    return $class->filesystem_path($scfg, $volname, $snapname);
}

use Carp qw(longmess);

sub filesystem_path {
    my ($class, @args) = @_;

    log_debug "[fs-path] ARGS = " . join(", ", map { defined($_) ? (ref($_) || $_) : 'undef' } @args);

    # Normalize @args to find the scfg hashref
    while (@args && ref($args[0]) ne 'HASH') {
        log_debug "[filesystem_path] Stripping leading non-HASH arg: $args[0]";
        shift @args;
    }

    my ($scfg, $volname, $snapname) = @args;
    die "[fs-path] invalid scfg" unless ref($scfg) eq 'HASH';

    # If volname is undefined, it's likely a request for the storage base path.
    unless (defined $volname) {
        log_debug "[fs-path] volname is undefined. Returning storage base path: $scfg->{path}";
        return $scfg->{path};
    }

    my $ts = POSIX::strftime('%Y-%m-%d %H:%M:%S', localtime);

    my ($vtype, $name, $vmid, undef, undef, $isBase, $format) = $class->parse_volname($volname);

    # Skip NBD mapping for TPM state volumes - they need direct filesystem paths (directories)
    if ($name && $name =~ /^vm-\d+-tpmstate/) {
        log_debug "[filesystem_path] Returning direct path for TPM state volume $volname";
        my $tpm_path = "$scfg->{path}/images/$vmid/$name";
        return wantarray ? ($tpm_path, $vmid, $vtype) : $tpm_path;
    }

    # Snapshots made with mfsmakesnapshot are files of their own.
    if (defined($snapname) && $class->moosefs_storage_snapshots($scfg, $volname)) {
        my $mountpoint = $scfg->{path};
        my $snap_path = "$mountpoint/images/$vmid/snaps/$snapname/$name";
        return wantarray ? ($snap_path, $vmid, $vtype) : $snap_path;
    }

    # Only do NBD logic for raw images without snapshots
    unless ($scfg->{mfsbdev} && $vtype eq 'images' && $format eq 'raw' && !defined($snapname)) {
        return $class->SUPER::filesystem_path($scfg, $volname, $snapname);
    }

    log_debug "[fs-path] Attempting NBD path resolution for $volname";

    my $path = defined($vmid) ? "/images/$vmid/$name" : "/images/$name";

    # Without a running bridge nothing is mapped, so this is the file. Starting the
    # bridge here would find nothing more, and needs the storage ID for its password.
    if (!moosefs_bdev_is_active($scfg)) {
        log_debug "[fs-path] MooseFS bdev not active, using $scfg->{path}$path";
        my $file = "$scfg->{path}$path";
        return wantarray ? ($file, $vmid, $vtype) : $file;
    }

    my $nbd = moosefs_bdev_lock($scfg, $path, sub {
        # Never return, or grow, a mapping of a file that has since been replaced.
        moosefs_bdev_release_stale($scfg, $path, 1);
        my $device = moosefs_bdev_lookup_mapping($scfg, $path, 0) or return undef;
        moosefs_bdev_grow_mapping($scfg, $path, $device);
        verify_nbd_geometry("$scfg->{path}$path", $device);
        moosefs_bdev_lease($scfg, $path);
        return $device;
    });
    if ($nbd) {
        log_debug "[fs-path] Found mapped device: $nbd";
        return wantarray ? ($nbd, $vmid, $vtype) : $nbd;
    }

    log_debug "[fs-path] No mapped device found, falling back to $scfg->{path}$path";
    my $fallback = "$scfg->{path}$path";
    return wantarray ? ($fallback, $vmid, $vtype) : $fallback;
}

# Query mfsbdev for volume size by parsing 'mfsbdev list' output
sub get_mfsbdev_size {
    my ($class, $scfg, $mfs_path) = @_;

    return undef unless moosefs_bdev_is_active($scfg);

    my $list_cmd = mfsbdev_command($scfg, 'list');

    my $list_output = '';
    eval {
        run_command($list_cmd, outfunc => sub { $list_output .= shift; });
    };
    return undef if $@;

    # Parse mfsbdev list output
    # Format: file: /images/204/vm-204-disk-0 ; device: /dev/nbd2 ; link: ... ; size: 2147483648 (2.000GiB) ; ...
    for my $line (split /\r?\n/, $list_output) {
        if ($line =~ /\bfile:\s*\Q$mfs_path\E\b.*?\bsize:\s*(\d+)/) {
            my $size_bytes = $1;
            my $size_kib = int($size_bytes / 1024);
            log_debug "[get_mfsbdev_size] Found $mfs_path: $size_bytes bytes ($size_kib KiB)";
            return $size_kib;
        }
    }

    log_debug "[get_mfsbdev_size] Volume $mfs_path not found in mfsbdev list";
    return undef;
}

sub volume_resize {
    my ($class, $scfg, $storeid, $volname, $size, $running, $snapname) = @_;

    unless (defined $volname && !ref($volname)) {
        Carp::confess("[${\__PACKAGE__}::$0] called with invalid volname: " . (defined $volname ? ref($volname) : 'undef'));
    }

    $scfg = PVE::Storage::config()->{ids}->{$storeid} unless ref($scfg) eq 'HASH';

    my ($vtype, $name, $vmid, undef, undef, undef, $format) = $class->parse_volname($volname);
    return $class->SUPER::volume_resize($scfg, $storeid, $volname, $size, $running, $snapname)
        if !$scfg->{mfsbdev} || $vtype ne 'images' || $format ne 'raw';
    die "resizing a MooseFS snapshot is not supported\n" if defined($snapname);

    my $mfs_path = "/images/$vmid/$name";
    my $full_path = "$scfg->{path}$mfs_path";
    my $old_size = -s $full_path;
    die "volume '$storeid:$volname' does not exist at $full_path\n" if !defined($old_size);
    die "cannot shrink MooseFS volume '$storeid:$volname'\n" if $size < $old_size;

    my ($device, $device_size);
    my $socket = $scfg->{mfsnbdlink} || '/dev/mfs/nbdsock';
    if (-e $socket || -l $socket) {
        my $mapping = moosefs_bdev_lookup_mapping($scfg, $mfs_path, 0);
        ($device) = $mapping =~ m{\A/dev/(nbd[0-9]+)\z} if defined($mapping);
    }
    if (defined($device)) {
        my $sysfs = "/sys/class/block/$device";
        my $logical_size = PVE::Tools::file_read_firstline("$sysfs/queue/logical_block_size");
        my $sectors = PVE::Tools::file_read_firstline("$sysfs/size");
        die "cannot read geometry of /dev/$device for '$storeid:$volname'\n"
            if !$logical_size || !$sectors;
        $device_size = $sectors * 512;
        die "cannot shrink mapped device /dev/$device for '$storeid:$volname'\n"
            if $size < $device_size;
        die "size for '$storeid:$volname' must be a multiple of $logical_size bytes\n"
            if $size % $logical_size;
    }

    if ($size > $old_size) {
        run_command(['truncate', '-s', $size, $full_path],
            errmsg => "cannot grow backing file for '$storeid:$volname'");
    }
    if (defined($device) && $device_size != $size) {
        my $resize_error = "backing file for '$storeid:$volname' is $size bytes, but "
            . "the NBD resize failed; retry the grow to update /dev/$device";
        run_command(mfsbdev_command($scfg, 'resize', '-f', $mfs_path, '-s', $size),
            errmsg => $resize_error);
        # Some mfsbdev versions return success even if the kernel rejects the resize.
        my $sectors = PVE::Tools::file_read_firstline("/sys/class/block/$device/size");
        die "$resize_error\n" if !$sectors || $sectors * 512 != $size;
    }

    return undef;
}

sub volume_snapshot {
    my ($class, $scfg, $storeid, $volname, $snap) = @_;

    my ($storageType, $name, $vmid, $basename, $basedvmid, $isBase, $format) = $class->parse_volname($volname);

    if (!$class->moosefs_storage_snapshots($scfg, $volname)) {
        return PVE::Storage::Plugin::volume_snapshot(@_);
    }

    die "snapshots not supported for this storage type" if $storageType ne 'images';

    ($vmid) = $vmid =~ /\A([0-9]+)\z/ or die "invalid snapshot volume owner\n";
    ($name) = $name =~ /\A([-\w.]+)\z/ or die "invalid snapshot volume name\n";
    ($snap) = $snap =~ /\A([a-zA-Z0-9_][a-zA-Z0-9_.-]*)\z/
        or die "invalid snapshot name\n";

    my $source = "$scfg->{path}/images/$vmid";
    my $snapdir = "$source/snaps/$snap";
    File::Path::make_path($snapdir);
    if (-e "$snapdir/$name") {
        # PVE records a snapshot in the guest config, under its lock, before
        # asking for it, and refuses a name that is already there. So a file
        # here belongs to no snapshot PVE knows of. Only vzdump uses the
        # reserved name 'vzdump', for a temporary snapshot it would delete
        # anyway; one left by a failed cleanup would block every backup.
        die "MooseFS snapshot '$snapdir/$name' already exists, but the guest has no"
            . " snapshot '$snap'. Move it away if it is not needed.\n"
            if $snap ne 'vzdump';
        warn "removing stale vzdump snapshot '$snapdir/$name'\n";
        unlink("$snapdir/$name") or $!{ENOENT}
            or die "cannot remove stale snapshot '$snapdir/$name': $!\n";
    }
    run_command(['/usr/bin/mfsmakesnapshot', "$source/$name", "$snapdir/$name"],
        errmsg => 'An error occurred while making the snapshot');

    return undef;
}

# Have PVE freeze a container's filesystems while it takes a snapshot. Backups
# mount the snapshot without replaying the journal, so syncing is not enough.
sub volume_snapshot_needs_fsfreeze {
    return 1;
}

sub volume_snapshot_delete {
    my ($class, $scfg, $storeid, $volname, $snap, $running) = @_;

    my ($storageType, $name, $vmid, $basename, $basedvmid, $isBase, $format) = $class->parse_volname($volname);

    if (!$class->moosefs_storage_snapshots($scfg, $volname)) {
        return PVE::Storage::Plugin::volume_snapshot_delete(@_);
    }

    ($vmid) = $vmid =~ /\A([0-9]+)\z/ or die "invalid snapshot volume owner\n";
    ($name) = $name =~ /\A([-\w.]+)\z/ or die "invalid snapshot volume name\n";
    ($snap) = $snap =~ /\A([a-zA-Z0-9_][a-zA-Z0-9_.-]*)\z/
        or die "invalid snapshot name\n";

    my ($mountpoint) = $scfg->{path} =~ m{\A(/.+)\z} or die "invalid MooseFS storage path\n";
    my $snapdir = "$mountpoint/images/$vmid/snaps/$snap";
    # Don't use mfsrmsnapshot: it refuses a snapshot that was written to, and
    # mounting one for a backup can do that. A missing file lets PVE retry.
    unlink("$snapdir/$name") or $!{ENOENT}
        or die "cannot delete MooseFS snapshot '$snapdir/$name': $!\n";
    rmdir($snapdir);
    rmdir("$mountpoint/images/$vmid/snaps");
    return undef;
}

sub volume_snapshot_rollback {
    my ($class, $scfg, $storeid, $volname, $snap) = @_;

    my ($storageType, $name, $vmid, $basename, $basedvmid, $isBase, $format) = $class->parse_volname($volname);

    if (!$class->moosefs_storage_snapshots($scfg, $volname)) {
        return PVE::Storage::Plugin::volume_snapshot_rollback(@_);
    }

    die "snapshots not supported for this storage type" if $storageType ne 'images';

    ($vmid) = $vmid =~ /\A([0-9]+)\z/ or die "invalid snapshot volume owner\n";
    ($name) = $name =~ /\A([-\w.]+)\z/ or die "invalid snapshot volume name\n";
    ($snap) = $snap =~ /\A([a-zA-Z0-9_][a-zA-Z0-9_.-]*)\z/
        or die "invalid snapshot name\n";

    my $image_dir = "$scfg->{path}/images/$vmid";
    my $snapshot = "$image_dir/snaps/$snap/$name";
    die "MooseFS snapshot '$snapshot' does not exist\n" if !-f $snapshot;

    # PVE stops the guest before rollback. Release any leftover mapping so
    # activation opens the restored file through a fresh bridge handle.
    moosefs_bdev_unmap_verified($scfg, "/images/$vmid/$name") if $scfg->{mfsbdev} && $format eq 'raw';
    run_command(['/usr/bin/mfsmakesnapshot', '-o', $snapshot, "$image_dir/$name"],
        errmsg => 'An error occurred while restoring the snapshot');
    # The guest is stopped, and a snapshot of it running says it is in use.
    ext4_mmp_clear_copy("$image_dir/$name") if $format eq 'raw';

    return undef;
}

# Templates and clones. mfsmakesnapshot copies a file of any size at once: the
# copy shares the source's chunks until either is written. It only works within
# one mount, so only within one storage.

# The file of a disk, or of one of its snapshots.
sub moosefs_image_file {
    my ($scfg, $vmid, $name, $snap) = @_;

    my ($mountpoint) = $scfg->{path} =~ m{\A(/.+)\z} or die "invalid MooseFS storage path\n";
    ($vmid) = $vmid =~ /\A([0-9]+)\z/ or die "invalid MooseFS volume owner\n";
    ($name) = $name =~ /\A([-\w.]+)\z/ or die "invalid MooseFS volume name\n";
    return "$mountpoint/images/$vmid/$name" if !defined($snap);
    ($snap) = $snap =~ /\A([a-zA-Z0-9_][a-zA-Z0-9_.-]*)\z/ or die "invalid snapshot name\n";
    return "$mountpoint/images/$vmid/snaps/$snap/$name";
}

# Whether a qcow2 image reads another file through a backing path, and how many
# snapshots it holds inside it, from its header.
use constant QCOW2_MAGIC => 0x514649fb;

sub qcow2_header {
    my ($file) = @_;

    open(my $fh, '<:raw', $file) or die "cannot open '$file': $!\n";
    my $header = '';
    my $read = sysread($fh, $header, 64);
    close($fh);
    die "'$file' is not a qcow2 image\n"
        if !defined($read) || $read < 64 || unpack('N', $header) != QCOW2_MAGIC;
    my ($backing_offset) = unpack('Q>', substr($header, 8, 8));
    my ($snapshots) = unpack('N', substr($header, 60, 4));
    return { backing => $backing_offset != 0, snapshots => $snapshots };
}

# Whether a MooseFS copy of a disk is a complete, independent disk. A qcow2 disk
# with snapshots inside it would pass them to a copy that knows nothing of them,
# and one with a backing file names it by a path relative to its own directory.
sub moosefs_copies_whole {
    my ($scfg, $vmid, $name, $format) = @_;

    return 1 if $format eq 'raw';
    return 0 if $format ne 'qcow2';
    my $header = qcow2_header(moosefs_image_file($scfg, $vmid, $name));
    return !$header->{backing} && !$header->{snapshots};
}

# Whether the snapshots of a disk are MooseFS copies in its snapshot directory.
# Raw disks always use them. A qcow2 disk does too, unless it keeps qcow2's own
# snapshots: because it has some already, so that they stay together, or because
# it has a backing file.
sub moosefs_storage_snapshots {
    my ($class, $scfg, $volname) = @_;

    my ($vtype, $name, $vmid, undef, undef, undef, $format) = $class->parse_volname($volname);
    return 0 if $vtype ne 'images';
    return 1 if $format eq 'raw';
    return 0 if $format ne 'qcow2';
    return moosefs_copies_whole($scfg, $vmid, $name, $format);
}

sub volume_qemu_snapshot_method {
    my ($class, $storeid, $scfg, $volname) = @_;

    my ($vtype, undef, undef, undef, undef, undef, $format) = $class->parse_volname($volname);
    return $class->SUPER::volume_qemu_snapshot_method($storeid, $scfg, $volname)
        if $vtype ne 'images' || $format ne 'qcow2';
    return $class->moosefs_storage_snapshots($scfg, $volname) ? 'storage' : 'qemu';
}

# A disk whose snapshots are MooseFS copies would arrive without them.
sub volume_export_formats {
    my ($class, $scfg, $storeid, $volname, $snapshot, $base_snapshot, $with_snapshots) = @_;

    return () if $with_snapshots && $class->moosefs_storage_snapshots($scfg, $volname);
    return $class->SUPER::volume_export_formats($scfg, $storeid, $volname, $snapshot, $base_snapshot,
        $with_snapshots);
}

# Proxmox makes container filesystems with ext4's multi-mount protection (MMP). A
# copy taken while one is mounted says it is in use, and mounting the copy waits
# for twice the MMP interval, over 40 seconds. Call only on a copy that no one
# can have mounted. Anything that isn't such a filesystem is left as it is, unread
# past its superblock, so it keeps sharing its data with its source.
use constant {
    EXT4_SUPER_MAGIC => 0xEF53,
    EXT4_FEATURE_INCOMPAT_MMP => 0x0100,
    EXT4_MMP_MAGIC => 0x004D4D50,
    EXT4_MMP_SEQ_CLEAN => 0xFF4D4D50,
};

sub ext4_mmp_in_use {
    my ($file) = @_;

    open(my $fh, '<:raw', $file) or die "cannot open '$file': $!\n";
    my $super = '';
    sysseek($fh, 1024, 0) && sysread($fh, $super, 1024) == 1024 or return 0;
    my ($log_block_size) = unpack('V', substr($super, 24, 4));
    my ($magic) = unpack('v', substr($super, 56, 2));
    my ($incompat) = unpack('V', substr($super, 96, 4));
    return 0 if $magic != EXT4_SUPER_MAGIC || !($incompat & EXT4_FEATURE_INCOMPAT_MMP);

    my ($mmp_block) = unpack('Q<', substr($super, 360, 8));
    return 0 if !$mmp_block || $log_block_size > 6;
    my $mmp = '';
    sysseek($fh, $mmp_block * (1024 << $log_block_size), 0) && sysread($fh, $mmp, 8) == 8 or return 0;
    my ($mmp_magic, $sequence) = unpack('VV', $mmp);
    return $mmp_magic == EXT4_MMP_MAGIC && $sequence != EXT4_MMP_SEQ_CLEAN;
}

sub ext4_mmp_clear_copy {
    my ($file) = @_;

    return if !ext4_mmp_in_use($file);
    run_command(['/usr/sbin/tune2fs', '-f', '-E', 'clear_mmp', $file], outfunc => sub { },
        errmsg => "cannot mark the filesystem in '$file' as not in use");
}

# Set ('set') or clear ('del') one of MooseFS's own file flags.
sub moosefs_eattr {
    my ($op, $flag, $file) = @_;

    run_command(["/usr/bin/mfs${op}eattr", '-f', $flag, $file], outfunc => sub { },
        errmsg => "cannot change MooseFS flag '$flag' of '$file'");
}

# PVE protects a template's disk with chattr, which MooseFS doesn't support. Use
# MooseFS's own immutable flag, which even root can't write through.
sub create_base {
    my ($class, $storeid, $scfg, $volname) = @_;

    my ($vtype, $name, $vmid, undef, undef, $isBase, $format) = $class->parse_volname($volname);
    return $class->SUPER::create_base($storeid, $scfg, $volname)
        if $vtype ne 'images' || !moosefs_copies_whole($scfg, $vmid, $name, $format);
    die "create_base not possible with base image\n" if $isBase;

    (my $newname = $name) =~ s/^vm-/base-/;
    die "cannot make a template disk of '$volname'\n" if $newname eq $name;
    my $file = moosefs_image_file($scfg, $vmid, $name);
    my $newfile = moosefs_image_file($scfg, $vmid, $newname);
    die "file '$newfile' already exists\n" if -e $newfile;

    # The bridge would keep serving the file under its old name.
    moosefs_bdev_release_unused($scfg, "/images/$vmid/$name", "make a template of '$storeid:$volname'");
    my $mode = (stat($file))[2] & 07777;
    rename($file, $newfile) or die "rename '$file' to '$newfile' failed - $!\n";
    eval {
        chmod(0444, $newfile) or die "cannot make '$newfile' read-only - $!\n";
        moosefs_eattr('set', 'immutable', $newfile);
    };
    if (my $error = $@) {
        # The VM config still names the old disk, so put it back as it was.
        chmod($mode, $newfile);
        rename($newfile, $file)
            or die "${error}cannot rename '$newfile' back to '$file' - $!\n";
        chomp($error);
        $error .= " (making a template needs 'admin' on the MooseFS export entry)"
            if $error =~ /Operation not permitted/;
        die "$error\n";
    }

    return "$vmid/$newname";
}

# A clone is an independent disk, even of a template: deleting its source never
# affects it. That also makes it a full clone, so instant_copy uses it.
sub clone_image {
    my ($class, $scfg, $storeid, $volname, $vmid, $snap) = @_;

    my ($vtype, $name, $source_vmid, undef, undef, $isBase, $format) = $class->parse_volname($volname);
    return $class->SUPER::clone_image($scfg, $storeid, $volname, $vmid, $snap)
        if $vtype ne 'images' || !moosefs_copies_whole($scfg, $source_vmid, $name, $format);

    my $source = moosefs_image_file($scfg, $source_vmid, $name, $snap);
    die "cannot clone '$storeid:$volname'" . ($snap ? " at snapshot '$snap'" : '') . ": $source does not exist\n"
        if !-f $source;

    my $newname = $class->find_free_diskname($storeid, $scfg, $vmid, $format, 1);
    my $target = moosefs_image_file($scfg, $vmid, $newname);
    my $target_dir = File::Basename::dirname($target);
    File::Path::make_path($target_dir);

    run_command(['/usr/bin/mfsmakesnapshot', $source, $target],
        errmsg => "cannot clone '$storeid:$volname'");
    eval {
        # The copy inherits the source's flags and mode, such as a template's.
        moosefs_eattr('del', 'immutable', $target) if $isBase;
        moosefs_eattr('del', 'snapshot', $target);
        chmod(0666 & ~umask(), $target) or die "cannot set the mode of '$target': $!\n";
        ext4_mmp_clear_copy($target);
    };
    if (my $error = $@) {
        eval { moosefs_eattr('del', 'immutable', $target) };
        unlink($target);
        rmdir($target_dir);
        die $error;
    }

    return "$vmid/$newname";
}

# Used by the patched clone and copy code of qemu-server and pve-container: copy a
# guest disk at once if it stays on the same MooseFS storage. Returns the new
# volume ID, or undef to let PVE copy it the usual way.
sub instant_copy {
    my ($cfg, $volid, $snap, $target_storeid, $target_format, $vmid, $drivename) = @_;

    my ($storeid, $volname) = PVE::Storage::parse_volume_id($volid, 1);
    return undef if !defined($storeid);
    return undef if defined($target_storeid) && $target_storeid ne $storeid;
    # Their size and content are set separately when they're cloned.
    return undef if defined($drivename) && $drivename =~ /^(?:efidisk|tpmstate)/;

    my $scfg = PVE::Storage::storage_config($cfg, $storeid);
    return undef if $scfg->{type} ne type();

    my ($vtype, $name, $source_vmid, undef, undef, undef, $format) = __PACKAGE__->parse_volname($volname);
    return undef if $vtype ne 'images' || $format !~ /\A(?:raw|qcow2)\z/;
    return undef if defined($target_format) && $target_format ne $format;
    return undef if $name =~ /^vm-\d+-(?:cloudinit|state-|tpmstate)/;
    return undef if !moosefs_copies_whole($scfg, $source_vmid, $name, $format);
    return undef if defined($snap) && !__PACKAGE__->moosefs_storage_snapshots($scfg, $volname);

    return PVE::Storage::vdisk_clone($cfg, $volid, $vmid, $snap);
}

sub volume_export {
    my ($class, $scfg, $storeid, $fh, $volname, $format, $snapshot, $base_snapshot, $with_snapshots) = @_;

    log_debug "[volume_export] Starting export: volname=$volname, format=$format, storeid=$storeid";

    # For mfsbdev-enabled raw volumes, unmap NBD device before export to ensure
    # clean migration. The volume will be remapped on the destination node via volume_import.
    if ($scfg->{mfsbdev}) {
        my ($vtype, $name, $vmid, undef, undef, undef, $file_format) = eval { $class->parse_volname($volname) };

        if ($vtype eq 'images' && $file_format eq 'raw') {
            my $mfs_path = "/images/$vmid/$name";

            # Check if volume is currently mapped to NBD
            if (moosefs_bdev_is_active($scfg)) {
                moosefs_bdev_check_bridge($scfg);
                my $list_cmd = mfsbdev_command($scfg, 'list');
                my $list_output = '';
                eval {
                    run_command($list_cmd, outfunc => sub { $list_output .= shift; }, errmsg => 'mfsbdev list failed');
                };

                # Check if this specific volume is mapped
                my $is_mapped = 0;
                for my $line (split /\r?\n/, $list_output) {
                    if ($line =~ /\bfile:\s*\Q$mfs_path\E\b/) {
                        $is_mapped = 1;
                        last;
                    }
                }

                if ($is_mapped) {
                    log_debug "[volume_export] Unmapping NBD device for $volname before migration export";
                    my $unmap_cmd = mfsbdev_command($scfg, 'unmap', '-f', $mfs_path);
                    eval { run_command($unmap_cmd, errmsg => "Failed to unmap $mfs_path before export"); };
                    if ($@) {
                        log_debug "[volume_export] WARNING: Failed to unmap volume before export: $@";
                        # Don't fail the export if unmap fails - volume might not be in use
                    }
                }
            }
        }
    }

    # Call parent implementation to perform the actual export
    my $result = eval {
        $class->SUPER::volume_export($scfg, $storeid, $fh, $volname, $format, $snapshot, $base_snapshot, $with_snapshots);
    };

    if (my $export_err = $@) {
        log_debug "[volume_export] Parent export failed: $export_err";
        die $export_err;
    }

    log_debug "[volume_export] Export completed successfully for $volname";
    return $result;
}

sub volume_import {
    my ($class, $scfg, $storeid, $fh, $volname, $format, $snapshot, $base_snapshot, $with_snapshots, $allow_rename) = @_;

    log_debug "[volume_import] Starting import: volname=$volname, format=$format, storeid=$storeid";

    my $import_cfg = $scfg;
    if ($scfg->{mfsbdev} && $format eq 'raw+size') {
        my ($type, undef, undef, undef, undef, undef, $disk_format) = $class->parse_volname($volname);
        $import_cfg = { %$scfg, moosefs_raw_import => 1 }
            if $type eq 'images' && $disk_format eq 'raw';
    }
    my $result = eval {
        $class->SUPER::volume_import($import_cfg, $storeid, $fh, $volname, $format, $snapshot, $base_snapshot, $with_snapshots, $allow_rename);
    };

    if (my $import_err = $@) {
        log_debug "[volume_import] Parent import failed: $import_err";
        die $import_err;
    }

    log_debug "[volume_import] Parent import succeeded: $result";

    # Extract volname from result (format: "storeid:volname")
    my $imported_volname = $result;
    $imported_volname =~ s/^[^:]+://;  # Strip "storeid:" prefix

    # Verify the backing image now. Activation maps it when a consumer needs it.
    if ($scfg->{mfsbdev}) {
        my ($vtype, $name, $vmid, undef, undef, undef, $file_format) = eval { $class->parse_volname($imported_volname) };

        if ($vtype eq 'images' && $file_format eq 'raw') {
            log_debug "[volume_import] Verifying imported MooseFS volume: $imported_volname";

            my $image_path = "$scfg->{path}/images/$vmid/$name";

            # Verification: Check image file exists and has valid size
            if (!-e $image_path) {
                log_debug "[volume_import] ERROR: Image file missing: $image_path";
                eval { $class->free_image($storeid, $scfg, $imported_volname, 0, $file_format) };
                warn "Cleanup after verification failure: $@" if $@;
                die "Volume import verification failed: image file missing (incomplete transfer)\n";
            }

            my $actual_size_bytes = -s $image_path;
            if (!defined $actual_size_bytes || $actual_size_bytes <= 0) {
                log_debug "[volume_import] ERROR: Invalid size for imported image: $actual_size_bytes";
                eval { $class->free_image($storeid, $scfg, $imported_volname, 0, $file_format) };
                warn "Cleanup after verification failure: $@" if $@;
                die "Volume import verification failed: invalid file size (incomplete transfer)\n";
            }

            log_debug "[volume_import] Verification passed: $imported_volname ($actual_size_bytes bytes)";
        }
    }

    return $result;
}

sub status {
    my ($class, $storeid, $scfg, $cache) = @_;

    $cache->{mountdata} = PVE::ProcFSTools::parse_proc_mounts()
        if !$cache->{mountdata};

    my $path = $scfg->{path};

    my $mfsmaster = $scfg->{mfsmaster} // 'mfsmaster';

    my $mfsport = $scfg->{mfsport} // '9421';

    my $mfssubfolder = $scfg->{mfssubfolder};

    return undef if !moosefs_is_mounted($mfsmaster, $mfsport, $path, $cache->{mountdata}, $mfssubfolder);

    return $class->SUPER::status($storeid, $scfg, $cache);
}

# Proxmox calls this before using a storage. Don't touch the mount here: if the
# master is unreachable, even a stat blocks and can't be interrupted.
sub check_connection {
    my ($class, $storeid, $scfg) = @_;

    my ($master, $port) = ($scfg->{mfsmaster} // 'mfsmaster', $scfg->{mfsport} // 9421);
    return 1 if PVE::Network::tcp_ping($master, $port, 2);

    # Without this, Proxmox only says that the storage is not online.
    die "cannot connect to MooseFS master '$master' on port $port. Check that it is running, "
        . "its name resolves, and this node can reach the port.\n";
}

sub activate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;

    my $path = $scfg->{path};

    my $mfsmaster = $scfg->{mfsmaster} // 'mfsmaster';

    my $mfsport = $scfg->{mfsport} // '9421';

    my $mfssubfolder = $scfg->{mfssubfolder};

    moosefs_storage_lock($storeid, sub {
        die "storage '$storeid' is being removed\n" if moosefs_is_being_removed($storeid);

        my $bdev_active = 1;
        if ($scfg->{mfsbdev}) {
            $bdev_active = moosefs_bdev_check_bridge($scfg, $storeid);
        }

        # The removal may have unmounted it while this waited for the lock.
        $cache->{mountdata} = PVE::ProcFSTools::parse_proc_mounts();
        if (!moosefs_is_mounted($mfsmaster, $mfsport, $path, $cache->{mountdata}, $mfssubfolder)) {

            File::Path::make_path($path) if !(defined($scfg->{mkdir}) && !$scfg->{mkdir});

            die "unable to activate storage '$storeid' - " .
                "directory '$path' does not exist\n" if ! -d $path;

            moosefs_mount($scfg, $storeid);
        }

        if ($scfg->{mfsbdev} && !$bdev_active) {
            moosefs_start_bdev($scfg, $storeid);
        }
    });

    $class->SUPER::activate_storage($storeid, $scfg, $cache);

    if ($scfg->{mfsbdev}) {
        eval { moosefs_bdev_remove_deleted($scfg) };
        warn "cannot clean up NBD mappings on '$storeid': $@" if $@;
    }
}

sub on_add_hook {
    my ($class, $storeid, $scfg, %sensitive) = @_;

    # A storage that was just removed can be added again at once.
    moosefs_clear_removal($storeid);
    moosefs_set_password($storeid, $sensitive{mfspassword}) if defined($sensitive{mfspassword});
    return undef;
}

sub on_update_hook_full {
    my ($class, $storeid, $scfg, $update, $delete, $sensitive) = @_;

    # Only present if the password is set or deleted. Deleting it gives undef.
    return undef if !exists($sensitive->{mfspassword});
    moosefs_set_password($storeid, $sensitive->{mfspassword});
    # Remove the copy older versions kept in storage.cfg. Proxmox saves $scfg.
    delete $scfg->{mfspassword};
    return undef;
}

# Also called if a new storage can't be activated.
sub on_delete_hook {
    my ($class, $storeid, $scfg, $cache) = @_;

    moosefs_set_password($storeid, undef);

    moosefs_storage_lock($storeid, sub {
        moosefs_mark_removal($storeid);

        if ($scfg->{mfsbdev}) {
            eval { moosefs_stop_bdev($storeid, $scfg) };
            warn $@ if $@;
        }

        my $path = $scfg->{path};

        my $mfsmaster = $scfg->{mfsmaster} // 'mfsmaster';

        my $mfsport = $scfg->{mfsport} // '9421';

        my $mfssubfolder = $scfg->{mfssubfolder};

        if (moosefs_is_mounted($mfsmaster, $mfsport, $path,
            PVE::ProcFSTools::parse_proc_mounts(), $mfssubfolder)) {
            moosefs_unmount($scfg);
        }
    });
}

1;
