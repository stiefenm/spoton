#!/usr/bin/perl
# 94-01 (CONN-01, SC4): the librespot role is NEVER lazy. Its role hook answers 0, the librespot
# branch of startHelper starts a daemon for a Connect-off player exactly as before, and the 5 s
# poll never idle-stops it. The REAL DaemonManager and the REAL Backend::Librespot run over LMS
# stubs and a stub Daemon; core time() is movable (*CORE::GLOBAL::time, t/librespot/80 idiom).
use strict;
use warnings;
no warnings 'once';
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Cwd qw(abs_path);

our $FAKE_NOW;
BEGIN { *CORE::GLOBAL::time = sub () { defined $main::FAKE_NOW ? $main::FAKE_NOW : CORE::time() }; }

my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));   # t/<group>/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

my $module = "$project_dir/Plugins/SpotOn/Unified/DaemonManager.pm";
unless (-f $module) {
    die "Plugins/SpotOn/Unified/DaemonManager.pm not yet present in this checkout -- wrong project root or broken checkout (84-09: die, never skip)\n";
}

my $stub_dir = tempdir(CLEANUP => 1);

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

write_stub($stub_dir, 'Log::Log4perl::Logger', <<'END');
package Log::Log4perl::Logger;
sub new { bless {}, shift }
sub AUTOLOAD { }
sub can { 1 }
1;
END

write_stub($stub_dir, 'Log::Log4perl', <<'END');
package Log::Log4perl;
sub get_logger { return bless {}, 'Log::Log4perl::Logger' }
sub init { }
1;
END

write_stub($stub_dir, 'Slim::Utils::Log', <<'END');
package Slim::Utils::Log;
use parent 'Exporter';
our @EXPORT_OK = qw(logger);
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::logger"} = \&logger;
}
sub logger { return bless {}, 'Slim::Utils::Log' }
sub info  { }
sub warn  { }
sub error { }
sub debug { }
sub is_info  { 1 }
sub is_debug { 0 }
sub is_warn  { 1 }
sub AUTOLOAD { }
sub can { 1 }
1;
END

write_stub($stub_dir, 'Slim::Utils::Prefs', <<'END');
package Slim::Utils::Prefs;
our %FAKE_VALUES = ( cachedir => '/tmp/spoton-test-cachedir' );
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::preferences"} = \&preferences;
}
sub preferences { return bless { _ns => $_[0] }, 'Slim::Utils::Prefs' }
sub get      { my ($self, $key) = @_; return $FAKE_VALUES{$key}; }
sub set      { my ($self, $key, $val) = @_; $FAKE_VALUES{$key} = $val; }
sub client   { return bless {}, 'Slim::Utils::Prefs' }
sub setChange { }
1;
END

write_stub($stub_dir, 'Slim::Utils::Cache', <<'END');
package Slim::Utils::Cache;
our %STORE;
sub new    { return bless {}, shift }
sub get    { return $STORE{ $_[1] } }
sub set    { $STORE{ $_[1] } = $_[2] }
sub remove { delete $STORE{ $_[1] } }
1;
END

write_stub($stub_dir, 'Slim::Utils::Strings', <<'END');
package Slim::Utils::Strings;
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::cstring"} = sub { $_[1] };
    *{"${caller}::string"}  = sub { '' };
}
1;
END

write_stub($stub_dir, 'Slim::Utils::Timers', <<'END');
package Slim::Utils::Timers;
our @TIMERS;
sub killTimers {
    my ($obj, $cb) = @_;
    @TIMERS = grep { !($_->[0] eq $obj && $_->[2] == $cb) } @TIMERS;
}
sub setTimer { push @TIMERS, [@_]; }
1;
END

write_stub($stub_dir, 'Slim::Networking::Select', <<'END');
package Slim::Networking::Select;
sub addRead    { }
sub removeRead { }
1;
END

write_stub($stub_dir, 'Slim::Networking::SimpleAsyncHTTP', <<'END');
package Slim::Networking::SimpleAsyncHTTP;
sub new { return bless {}, shift }
sub get { }
sub post { }
1;
END

write_stub($stub_dir, 'JSON::XS::VersionOneAndTwo', <<'END');
package JSON::XS::VersionOneAndTwo;
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::to_json"}   = sub { '{}' };
    *{"${caller}::from_json"} = sub { {} };
}
1;
END

write_stub($stub_dir, 'Slim::Utils::OSDetect', <<'END');
package Slim::Utils::OSDetect;
sub details { return { osArch => 'x86_64-linux-gnu-thread-multi' } }
1;
END

write_stub($stub_dir, 'Slim::Utils::Accessor', <<'END');
package Slim::Utils::Accessor;
sub new { return bless [], shift }
sub mk_accessor { }
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::Plugin', <<'END');
package Plugins::SpotOn::Plugin;
use constant SPOTON_CACHE_VERSION => 4;
our $FAKE_BASEDIR = 'test-basedir';
sub _pluginDataFor { return $FAKE_BASEDIR }
sub _bitrateConfigForClient { return 160 }
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::Unified::Daemon', <<'END');
package Plugins::SpotOn::Unified::Daemon;
our $NEW = 0;
sub new {
    my ($class, $mac) = @_;
    $NEW++;
    return bless { mac => $mac, alive => 1 }, $class;
}
sub backendName { return 'librespot' }
sub mac                 { return $_[0]->{mac} }
sub alive               { return $_[0]->{alive} }
sub pid                 { return 4242 }
sub name                { my $c = $Slim::Player::Client::BY_MAC{ $_[0]->{mac} }; return $c ? $c->name : undef }
sub _accountId          { return 'ACCT0123456789abcdef' }
sub _streamPort         { return undef }
sub _lastHealthSession  { return undef }
sub stderrTail          { return '' }
sub _connectEnabled     { return 0 }
sub _passthrough        { return 0 }
sub _bitrate            { return 160 }
sub _stoppedDeliberately { return 0 }
sub start               { $_[0]->{alive} = 1; return 1 }
sub stop                { $_[0]->{alive} = 0; return }
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::API::Credentials', <<'END');
package Plugins::SpotOn::API::Credentials;
sub isCredentialError     { return 0 }
sub needsPlaybackAuth     { return 0 }
sub markNeedsPlaybackAuth { return 1 }
sub accountMismatch       { return 0 }
sub lastAudioKeyLine      { return undef }
sub classifyAudioKeyError { return undef }
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::Status', <<'END');
package Plugins::SpotOn::Status;
sub recordError { }
sub clearError  { }
sub hasError    { 0 }
1;
END

BEGIN {
    no warnings 'redefine';
    *main::TRANSCODING = sub () { 0 };
    *main::WEBUI       = sub () { 0 };
    *main::SCANNER     = sub () { 0 };
    *main::INFOLOG     = sub () { 0 };
    *main::DEBUGLOG    = sub () { 0 };
    *main::PERFMON     = sub () { 0 };
}
our $FAKE_ISWINDOWS = 0;
our $FAKE_ISMAC     = 0;
BEGIN {
    no warnings 'redefine';
    *main::ISWINDOWS   = sub () { $main::FAKE_ISWINDOWS };
    *main::ISMAC       = sub () { $main::FAKE_ISMAC };
}

$::VERSION = '9.0.0';
unshift @INC, $stub_dir, $project_dir;

require_ok('Plugins::SpotOn::Unified::DaemonManager') or BAIL_OUT('DaemonManager.pm does not load');
require_ok('Plugins::SpotOn::Backend::Librespot')     or BAIL_OUT('Backend/Librespot.pm does not load');
require_ok('Plugins::SpotOn::Backend')                or BAIL_OUT('Backend.pm does not load');

my $DM = 'Plugins::SpotOn::Unified::DaemonManager';
my $LR = 'Plugins::SpotOn::Backend::Librespot';

{
    package Test::Song;
    sub new   { return bless { url => $_[1] }, $_[0]; }
    sub track { return $_[0]; }
    sub url   { return $_[0]->{url}; }

    package Slim::Player::Client;
    our %BY_MAC;
    sub getClient { return $BY_MAC{ $_[0] // '' }; }
    sub clients   { return map { $BY_MAC{$_} } sort keys %BY_MAC; }

    package Slim::Player::Sync;
    sub isSlave { return 0; }
    sub slaves  { return (); }

    package Test::Client;
    sub new {
        my ($c, $id, %a) = @_;
        my $s = bless { id => $id, %a }, $c;
        $Slim::Player::Client::BY_MAC{$id} = $s;
        return $s;
    }
    sub id          { return $_[0]->{id}; }
    sub name        { return 'Player ' . $_[0]->{id}; }
    sub model       { return 'squeezebox'; }
    sub isSynced    { return 0; }
    sub master      { return $_[0]; }
    sub isStopped   { return 1; }
    sub isPaused    { return 0; }
    sub isPlaying   { return 0; }
    sub playingSong { return undef; }
    sub formats     { return (); }
}

# credentials.json for the active account: the librespot branch refuses a start without it
my $acct     = 'ACCT0123456789abcdef';
my $tmpCache = tempdir(CLEANUP => 1);
make_path("$tmpCache/spoton/$acct");
open(my $cf, '>', "$tmpCache/spoton/$acct/credentials.json") or die "credentials.json: $!";
print $cf '{"username":"x"}';
close($cf);
$Slim::Utils::Prefs::FAKE_VALUES{cachedir}             = $tmpCache;
$Slim::Utils::Prefs::FAKE_VALUES{activeAccount}        = $acct;
$Slim::Utils::Prefs::FAKE_VALUES{accounts}             = { $acct => { displayName => 'x' } };
$Slim::Utils::Prefs::FAKE_VALUES{backend}              = 'librespot';
$Slim::Utils::Prefs::FAKE_VALUES{streamFormat}         = 'pcm';
$Slim::Utils::Prefs::FAKE_VALUES{enableSpotifyConnect} = 0;    # Connect OFF: the case the Soloist role would lazy-skip

my $GRACE = 60;
my $T0    = 1_800_000_000;

# ------------------------------------------------------------
# role hook
# ------------------------------------------------------------
ok($LR->can('lazyWhenConnectOff'), 'role seam: Backend::Librespot has lazyWhenConnectOff');
is(eval { $LR->lazyWhenConnectOff }, 0, 'role seam: Backend::Librespot->lazyWhenConnectOff == 0');
ok($LR->can('canStartNow') && $LR->canStartNow == 1, 'role seam (94 review WR-04): Backend::Librespot->canStartNow == 1');
{
    my $src = do { local $/; open(my $fh, '<', $module) or die; <$fh> };
    my $n = () = $src =~ /lazyWhenConnectOff/g;
    cmp_ok($n, '>=', 1, 'role seam: DaemonManager asks the role hook');
}

# ------------------------------------------------------------
# the librespot startHelper branch is unchanged: a Connect-off player gets its daemon
# ------------------------------------------------------------
my $mac = 'aa:94:11:00:00:01';
my $c   = Test::Client->new($mac);
$FAKE_NOW = $T0;

ok(!eval { $DM->_lazyApplies($c) }, 'SC4: _lazyApplies is false for a Connect-off player under the librespot role');

my $h = $DM->startHelper($mac);
ok($h, 'SC4: startHelper starts a daemon for a Connect-off librespot player');
is($Plugins::SpotOn::Unified::Daemon::NEW, 1, 'SC4: exactly one librespot daemon constructed');

# the 5 s poll never idle-stops a librespot daemon, however long it sits idle
for (my $t = $T0; $t <= $T0 + 10 * $GRACE; $t += 5) {
    $FAKE_NOW = $t;
    Plugins::SpotOn::Unified::DaemonManager::_streamAlivePoll();
}
is(scalar(grep { $_->mac eq $mac } $DM->helperInstances), 1, 'SC4: an idle librespot daemon is never stopped by the lazy rule');

# a track request for a librespot player is never demand-started
{
    $DM->stopHelper($mac);
    $Plugins::SpotOn::Unified::Daemon::NEW = 0;
    $DM->queuePendingTrackRequest($mac, 'spoton://track:1111111111111111111111', 0,
        { successCb => sub { }, errorCb => sub { } }, sub { Time::HiRes::time() + 20 });
    is($Plugins::SpotOn::Unified::Daemon::NEW, 0, 'SC4: queuePendingTrackRequest never demand-starts a librespot daemon');
    $DM->stopHelper($mac);
}

done_testing();
