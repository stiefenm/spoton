#!/usr/bin/perl
use strict;
use warnings;
no warnings 'once';
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Cwd qw(abs_path);

# ============================================================
# Network proxy (v4 task 4): the librespot Unified daemon passes --proxy,
# and fails closed (no spawn) when a proxy is configured but the binary
# lacks the `proxy` capability. The refusal is logged at ERROR once per
# state change per MAC, at INFO afterwards. Stub harness cloned from
# t/librespot/39_daemon_buffer_latency.t; the real Net.pm is used.
# ============================================================

my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));   # t/<group>/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

my $module = "$project_dir/Plugins/SpotOn/Unified/Daemon.pm";
unless (-f $module) {
    die "Plugins/SpotOn/Unified/Daemon.pm not present in this checkout -- wrong project root or broken checkout (84-09: die, never skip)\n";
}

my $stub_dir  = tempdir(CLEANUP => 1);
my $cache_dir = tempdir(CLEANUP => 1);
make_path("$cache_dir/spoton");

sub write_stub {
    my ($dir, $pkg, $code) = @_;
    my @parts = split /::/, $pkg;
    my $file  = pop @parts;
    my $path  = $dir . '/' . join('/', @parts);
    make_path($path) unless -d $path;
    open(my $fh, '>', "$path/$file.pm") or die "Cannot write stub $pkg: $!";
    print $fh $code;
    close($fh);
}


write_stub($stub_dir, 'Slim::Utils::Log', <<'END');
package Slim::Utils::Log;
our @logged;   # [level, message]
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::logger"} = \&logger;
}
sub logger { return bless {}, 'Slim::Utils::Log' }
sub info  { push @logged, ['info',  $_[1]] }
sub warn  { push @logged, ['warn',  $_[1]] }
sub error { push @logged, ['error', $_[1]] }
sub debug { }
sub is_info  { 1 }
sub is_debug { 0 }
sub AUTOLOAD { }
sub DESTROY { }
sub can { 1 }
1;
END

my $prefs_cache_dir = $cache_dir;
write_stub($stub_dir, 'Slim::Utils::Prefs', <<"END");
package Slim::Utils::Prefs;
our \%_ns_store = ( server => { cachedir => '$prefs_cache_dir', httpport => 9000, authorize => 0 } );
sub import {
    my \$class = shift;
    my \$caller = caller;
    no strict 'refs';
    *{"\${caller}::preferences"} = \\\&preferences;
}
sub preferences { my \$ns = \$_[0] eq 'Slim::Utils::Prefs' ? \$_[1] : \$_[0]; return bless { _ns => \$ns }, 'Slim::Utils::Prefs'; }
sub get { my (\$self, \$key) = \@_; return \$_ns_store{ \$self->{_ns} }{\$key}; }
sub set { my (\$self, \$key, \$val) = \@_; \$_ns_store{ \$self->{_ns} }{\$key} = \$val; }
sub client {
    my (\$self, \$client) = \@_;
    my \$ns = \$self->{_ns} . '_client';
    \$_ns_store{\$ns} ||= { enableSpotifyConnect => 1, discoveryDisabledByCrashLoop => 0, disableDiscovery => 0, digitalVolumeControl => undef, enableAutoplay => undef };
    return bless { _ns => \$ns }, 'Slim::Utils::Prefs';
}
1;
END

write_stub($stub_dir, 'Slim::Networking::SimpleAsyncHTTP', <<'END');
package Slim::Networking::SimpleAsyncHTTP;
sub new { return bless {}, shift }
1;
END

write_stub($stub_dir, 'Slim::Utils::Timers', <<'END');
package Slim::Utils::Timers;
sub killTimers { }
sub setTimer   { }
1;
END

write_stub($stub_dir, 'Slim::Utils::Accessor', <<'END');
package Slim::Utils::Accessor;
use Scalar::Util qw(weaken);
my %slot;
sub new { return bless [], shift }
sub mk_accessor {
    my ($class, $type, @names) = @_;
    no strict 'refs';
    for my $name (@names) {
        my $n = $slot{$class}{$name};
        if (!defined $n) {
            $n = keys %{ $slot{$class} };
            $slot{$class}{$name} = $n;
        }
        *{"${class}::${name}"} = sub {
            my $self = shift;
            $self->[$n] = shift if @_;
            return $self->[$n];
        };
    }
}
1;
END

write_stub($stub_dir, 'Slim::Player::Client', <<'END');
package Slim::Player::Client;
our $FAKE_CLIENT;
sub getClient { return $FAKE_CLIENT; }
1;
END

write_stub($stub_dir, 'Slim::Utils::Network', <<'END');
package Slim::Utils::Network;
sub serverAddr { return '127.0.0.1'; }
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::Helper', <<'END');
package Plugins::SpotOn::Helper;
our %CAPS;
sub get { return '/fake/spoton-helper'; }
sub getCapability { return $CAPS{$_[1]}; }
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::Plugin', <<'END');
package Plugins::SpotOn::Plugin;
sub _bitrateConfigForClient { return 320; }
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::Unified::DaemonManager', <<'END');
package Plugins::SpotOn::Unified::DaemonManager;
sub deviceNameForClient { return 'Test Player'; }
sub resolvePassthroughForClient { return 0; }
1;
END

write_stub($stub_dir, 'Proc::Background', <<'END');
package Proc::Background;
our @LAST_ARGS;
our $SPAWNS = 0;
sub new {
    my ($class, $opts, $path, @args) = @_;
    @LAST_ARGS = @args;
    $SPAWNS++;
    return bless {}, $class;
}
sub alive { return 1; }
1;
END

BEGIN {
    no warnings 'redefine';
    *main::INFOLOG   = sub () { 1 };
    *main::DEBUGLOG  = sub () { 0 };
    *main::ISWINDOWS = sub () { 0 };
    *main::ISMAC     = sub () { 0 };
}

unshift @INC, $stub_dir, $project_dir;

require Slim::Player::Client;
require Slim::Utils::Network;
require Plugins::SpotOn::Plugin;
require Plugins::SpotOn::Unified::DaemonManager;
require Proc::Background;
require Plugins::SpotOn::Helper;
require Plugins::SpotOn::Unified::Daemon;
require Plugins::SpotOn::Net;

package Test::FakeClient;
sub new { return bless { volume => 50 }, shift }
sub isSynced { 0 }
sub model    { 'squeezelite' }
sub volume   { 50 }

package main;

$Slim::Player::Client::FAKE_CLIENT = Test::FakeClient->new;

sub set_proxy {
    my ($host, $port) = @_;
    my $p = Slim::Utils::Prefs::preferences('plugin.spoton');
    $p->set(networkProxyType => 'http');
    $p->set(networkProxyHost => $host);
    $p->set(networkProxyPort => $port);
}
sub set_capability { $Plugins::SpotOn::Helper::CAPS{proxy} = $_[0] }
sub start_daemon   { @Proc::Background::LAST_ARGS = (); return Plugins::SpotOn::Unified::Daemon->new($_[0]) }
sub argv_has {
    my @want = @_;
    my @a = @Proc::Background::LAST_ARGS;
    for my $i (0 .. $#a - $#want) {
        return 1 if join("\0", @a[$i .. $i + $#want]) eq join("\0", @want);
    }
    return 0;
}
sub spawn_count { $Proc::Background::SPAWNS }
sub logs_at     { my $l = shift; scalar grep { $_->[0] eq $l } @Slim::Utils::Log::logged }

my $mac = 'aa:bb:cc:dd:ee:10';

# --proxy reaches the argv when the binary can take it
set_proxy('p', 3128); set_capability(1);
start_daemon($mac);
ok(argv_has('--proxy', 'http://p:3128'), 'argv carries --proxy http://p:3128');
is(spawn_count(), 1, 'daemon spawned with a capable binary');

# IPv6 host is bracketed in the argv
set_proxy('fd00::10', 8080);
start_daemon($mac);
ok(argv_has('--proxy', 'http://[fd00::10]:8080'), 'IPv6 proxy host is bracketed in argv');

# no proxy: no --proxy flag
set_proxy('', '');
start_daemon($mac);
ok(!argv_has('--proxy'), 'no proxy configured: argv has no --proxy');
my $spawned = spawn_count();
is($spawned, 3, 'three spawns so far');

# fail closed: proxy set, capability missing
set_proxy('p', 3128); set_capability(undef);
@Slim::Utils::Log::logged = ();
start_daemon($mac);
is(spawn_count(), $spawned, 'blocked: no spawn');
is(logs_at('error'), 1, 'blocked: one ERROR logged');
start_daemon($mac);
is(spawn_count(), $spawned, 'still blocked: no spawn');
is(logs_at('error'), 1, 'logged once per state change, not per start()');
is(logs_at('info'), 1, 'repeat refusal logged at INFO');
ok(!grep({ $_->[1] =~ /p:3128|--proxy/ } @Slim::Utils::Log::logged), 'log lines never carry the proxy url or argv');

# another MAC has its own state
start_daemon('aa:bb:cc:dd:ee:11');
is(logs_at('error'), 2, 'a different MAC logs its own ERROR');

# unblocking resets the state: a later block logs ERROR again
set_capability(1);
start_daemon($mac);
is(spawn_count(), $spawned + 1, 'capability back: daemon spawns again');
set_capability(undef);
start_daemon($mac);
is(logs_at('error'), 3, 'new blocked period logs ERROR again');
is(spawn_count(), $spawned + 1, 'and still does not spawn');

done_testing();
