#!/usr/bin/perl
# 94-01 (CONN-01, GH #203): the lazy daemon of a paired, Connect-off Soloist player.
# The REAL DaemonManager.pm and the REAL Backend::Soloist role run over LMS stubs; only the
# SoloistDaemon process (new/start/stop), the Soloist binary state and the LMS clients are
# doubles. The idle grace runs on core time(), so a *CORE::GLOBAL::time override (installed
# before DaemonManager is compiled, same idiom as t/librespot/80) moves it.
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
our (@INFOS, @WARNS);
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::logger"} = \&logger;
}
sub logger { return bless {}, 'Slim::Utils::Log' }
sub info  { shift; push @INFOS, join('', @_); }
sub warn  { shift; push @WARNS, join('', @_); }
sub error { }
sub debug { }
sub is_info  { 1 }
sub is_debug { 0 }
sub is_warn  { 1 }
sub AUTOLOAD { }
sub can { 1 }
1;
END

# Prefs: a per-client layer (%CLIENT, mac => { key => value }) over the global %FAKE_VALUES, so a
# case can switch Connect on or off for ONE player while the global default stays off.
write_stub($stub_dir, 'Slim::Utils::Prefs', <<'END');
package Slim::Utils::Prefs;
our %FAKE_VALUES = ( cachedir => '/tmp/spoton-test-cachedir', backend => 'soloist', enableSpotifyConnect => 0 );
our %CLIENT;
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::preferences"} = \&preferences;
}
sub preferences { return bless { _id => undef }, 'Slim::Utils::Prefs' }
sub get {
    my ($self, $key) = @_;
    return $FAKE_VALUES{$key} unless defined $self->{_id};
    my $per = $CLIENT{ $self->{_id} };
    return $per->{$key} if $per && exists $per->{$key};
    return $FAKE_VALUES{$key};
}
sub set {
    my ($self, $key, $val) = @_;
    if (defined $self->{_id}) { $CLIENT{ $self->{_id} }{$key} = $val } else { $FAKE_VALUES{$key} = $val }
}
sub client {
    my ($self, $c) = @_;
    return bless { _id => (ref $c ? $c->id : $c) }, 'Slim::Utils::Prefs';
}
sub setChange { }
1;
END

write_stub($stub_dir, 'Slim::Utils::Cache', <<'END');
package Slim::Utils::Cache;
my %STORE;
sub new    { return bless {}, shift }
sub get    { my ($self, $k) = @_; return $STORE{$k}; }
sub set    { my ($self, $k, $v, $ttl) = @_; $STORE{$k} = $v; }
sub remove { my ($self, $k) = @_; delete $STORE{$k}; }
1;
END

write_stub($stub_dir, 'Slim::Utils::Strings', <<'END');
package Slim::Utils::Strings;
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::cstring"} = sub { '' };
    *{"${caller}::string"}  = sub { '' };
}
1;
END

# Timers: recording, with a firing helper that fires only the timers of one callback (the
# stagger and pending-request cases need a single timer type to run, not the whole queue).
write_stub($stub_dir, 'Slim::Utils::Timers', <<'END');
package Slim::Utils::Timers;
our @TIMERS;
sub killTimers {
    my ($obj, $cb) = @_;
    @TIMERS = grep { !($_->[0] eq $obj && $_->[2] == $cb) } @TIMERS;
}
sub setTimer { push @TIMERS, [@_]; }
sub fire_matching {
    my ($cb) = @_;
    my @due = grep { $_->[2] == $cb } @TIMERS;
    my %gone = map { ("$_" => 1) } @due;
    @TIMERS = grep { !$gone{"$_"} } @TIMERS;
    for my $t (@due) {
        my ($obj, undef, $code, @extra) = @$t;
        $code->($obj, @extra);
    }
}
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

write_stub($stub_dir, 'Plugins::SpotOn::Plugin', <<'END');
package Plugins::SpotOn::Plugin;
use constant SPOTON_CACHE_VERSION => 4;
our $FAKE_BASEDIR = 'test-basedir';
sub _pluginDataFor { return $FAKE_BASEDIR }
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::Unified::Daemon', <<'END');
package Plugins::SpotOn::Unified::Daemon;
our $TAIL = '';
sub new   { my ($class, $mac) = @_; return bless { mac => $mac, alive => 1 }, $class }
sub backendName { return 'librespot' }
sub mac   { return $_[0]->{mac} }
sub alive { my $s = shift; $s->{alive} = shift if @_; return $s->{alive} }
sub start { $_[0]->{alive} = 1; return 1 }
sub stop  { $_[0]->{alive} = 0; return 1 }
sub stderrTail { return $TAIL }
sub _stoppedDeliberately { my $s = shift; $s->{sd} = shift if @_; return $s->{sd} }
sub AUTOLOAD { return undef }
sub DESTROY { }
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::API::Credentials', <<'END');
package Plugins::SpotOn::API::Credentials;
sub isCredentialError     { return 0 }
sub needsPlaybackAuth     { return 0 }
sub markNeedsPlaybackAuth { return 1 }
sub accountMismatch       { return 0 }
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

unshift @INC, $stub_dir, $project_dir;

require_ok('Plugins::SpotOn::Soloist')
    or BAIL_OUT("Failed to load the real Plugins::SpotOn::Soloist");

our $FAKE_BINARY = '/fake/cachedir/spoton/soloist/x86_64-linux/soloist';
our @ROLLBACK_CALLS;
our @RENEW_CALLS;
our ($FAKE_HAS_KEY, $FAKE_BIN_PRESENT) = (1, 1);    # WR-04: the Soloist key file / on-disk binary exist
our %PAIRED;    # mac => 1 | 0 | 'DIE' (the pairing read dies = unknown); absent = paired
{
    no warnings 'redefine';
    *Plugins::SpotOn::Soloist::get    = sub { return $FAKE_BINARY };
    *Plugins::SpotOn::Soloist::hasKey = sub { return $main::FAKE_HAS_KEY ? 1 : 0 };
    # 94 review WR-04: the PURE readiness read (no activation) the role's canStartNow uses
    *Plugins::SpotOn::Soloist::installedBinaryPath = sub { return $main::FAKE_BIN_PRESENT ? $main::FAKE_BINARY : undef };
    *Plugins::SpotOn::Soloist::rollbackToPrevious = sub { my (%o) = @_; push @ROLLBACK_CALLS, \%o; return (1, '1.3.8.68'); };
    *Plugins::SpotOn::Soloist::renewBinary        = sub { my (%o) = @_; push @RENEW_CALLS, \%o; return 'started'; };
    *Plugins::SpotOn::Soloist::isPairedForClient  = sub {
        my ($mac) = @_;
        my $v = exists $PAIRED{$mac} ? $PAIRED{$mac} : 1;
        die "pairing read failed\n" if defined $v && $v eq 'DIE';
        return $v;
    };
}

require_ok('Plugins::SpotOn::Unified::DaemonManager')
    or BAIL_OUT("Failed to load Plugins::SpotOn::Unified::DaemonManager");
require_ok('Plugins::SpotOn::Unified::SoloistDaemon')
    or BAIL_OUT("Failed to load Plugins::SpotOn::Unified::SoloistDaemon");
require_ok('Plugins::SpotOn::Backend::Soloist')
    or BAIL_OUT("Failed to load Plugins::SpotOn::Backend::Soloist");

my $DM = 'Plugins::SpotOn::Unified::DaemonManager';
my $SD = 'Plugins::SpotOn::Unified::SoloistDaemon';
my $SR = 'Plugins::SpotOn::Backend::Soloist';

# ------------------------------------------------------------
# Doubles
# ------------------------------------------------------------
{
    package Test::FakeProc;
    sub new   { my ($c, %a) = @_; return bless { %a }, $c; }
    sub wait  { return $_[0]->{status}; }
    sub alive { return $_[0]->{alive} // 0; }
    sub die   { $_[0]->{alive} = 0; }
    sub pid   { return 12345; }

    package Test::Song;
    sub new   { return bless { url => $_[1], index => $_[2] // 0 }, $_[0]; }
    sub track { return $_[0]; }
    sub url   { return $_[0]->{url}; }
    # 96-01 Wave 0: the LMS song carries its queue index and the seekdata the demand start reads
    sub index    { return $_[0]->{index}; }
    sub seekdata { my $s = shift; $s->{seekdata} = shift if @_; return $s->{seekdata}; }

    package Slim::Player::Client;
    our %BY_MAC;
    sub getClient { return $BY_MAC{ $_[0] // '' }; }
    sub clients   { return map { $BY_MAC{$_} } sort keys %BY_MAC; }

    package Slim::Player::Sync;
    sub isSlave { return $_[0]->{slave} ? 1 : 0; }
    sub slaves  { my ($m) = @_; return grep { $_->{mstr} && $_->{mstr} == $m } values %Slim::Player::Client::BY_MAC; }

    package Test::Client;
    sub new {
        my ($c, $id, %a) = @_;
        my $s = bless { id => $id, stopped => 1, paused => 0, url => undef, synced => 0, slave => 0, mstr => undef, %a }, $c;
        $Slim::Player::Client::BY_MAC{$id} = $s;
        return $s;
    }
    sub id          { return $_[0]->{id}; }
    sub name        { return 'Player ' . $_[0]->{id}; }
    sub model       { return 'squeezebox'; }
    sub isSynced    { return $_[0]->{synced} ? 1 : 0; }
    sub master      { return $_[0]->{mstr} || $_[0]; }
    sub isStopped   { return $_[0]->{stopped} ? 1 : 0; }
    sub isPaused    { return $_[0]->{paused} ? 1 : 0; }
    sub isPlaying   { return (!$_[0]->{stopped} && !$_[0]->{paused}) ? 1 : 0; }
    sub playingSong { return $_[0]->{url} ? Test::Song->new($_[0]->{url}, $_[0]->{index}) : undef; }
    # LMS gapless: streamingSong is the NEXT title already being requested/streamed (songqueue->[0])
    sub streamingSong { return $_[0]->{surl} ? Test::Song->new($_[0]->{surl}) : undef; }
    # 94 review WR-02: the power state; default on (existing cells never set it)
    sub power       { my $s = shift; $s->{power} = shift if @_; return defined $s->{power} ? $s->{power} : 1; }
    # LMS keeps playingSong after a stop; these three set the state a case needs.
    # 96-01 Wave 0: pluginData with the LMS semantics of Client.pm:1237-1260 (a DEFINED value sets, a
    # read returns it; 0 is defined and so overwrites). The namespace by caller package is not modelled:
    # one plugin, one key space.
    sub pluginData  { my ($s, $k, $v) = @_; $s->{pd}{$k} = $v if defined $v; return $s->{pd}{$k}; }
    # 96 RV-WR-02: LMS's currentPlaylistUpdateTime (Client.pm:1197-1210) - written only by changes of the
    # queue's CONTENT, not by `playlist jump`. A cell sets {upd} the way a `playlist play` would.
    sub currentPlaylistUpdateTime { my $s = shift; $s->{upd} = shift if @_; return $s->{upd}; }
    # 96-01 Wave 0: the LMS playcontrol model. `stop` as an LMS COMMAND reads the play mode through
    # Slim::Player::Source::playmode first and does nothing when it reads 'stop', which it does for every
    # switched-off player (Commands.pm:718/757, Source.pm:59). Every command is recorded.
    sub execute     {
        my ($s, $cmd) = @_;
        push @main::EXEC_CALLS, [ $s->{id}, @$cmd ];
        if ($cmd->[0] eq 'stop') {
            return if Slim::Player::Source::playmode($s) eq 'stop';
            Slim::Player::Source::playmode($s, 'stop');
        }
        return;
    }
    sub playBrowse  { my $s = shift; $s->{url} = shift // 'spoton://track:0000000000000000000000'; $s->{stopped} = 0; $s->{paused} = 0; }
    sub pauseIt     { $_[0]->{stopped} = 0; $_[0]->{paused} = 1; }
    sub stopIt      { $_[0]->{stopped} = 1; $_[0]->{paused} = 0; }
}

# 96-01 Wave 0: the call-order log shared by the Slim::Player::Source::playmode recorder and the
# stopHelper wrapper; the playmode model switch/die flags; the LMS commands sent through a client.
our (@CALL_ORDER, @EXEC_CALLS, $PM_MODEL, $PM_DIE) = ();
$PM_MODEL = 0;
$PM_DIE   = 0;
# the REAL Soloist health tick, captured before the stub below (96 WR-02 drives it)
our $REAL_HEALTH_TICK = \&Plugins::SpotOn::Unified::DaemonManager::_soloistHealthTick;
our $STREAM_ACTIVE = 0;
our ($NEW_CALLS, @NEW_MACS, @START_CALLS, @STOP_MACS, @DEFER_CALLS) = (0);
{
    no warnings 'redefine';
    *Plugins::SpotOn::Unified::DaemonManager::_isStreamActive = sub { return $STREAM_ACTIVE; };
    # the Soloist health tick is not under test here; a long fake-clock jump would make it judge the fake daemon unhealthy
    *Plugins::SpotOn::Unified::DaemonManager::_soloistHealthTick = sub { return 1; };

    *Plugins::SpotOn::Unified::SoloistDaemon::new = sub {
        my ($class, $id) = @_;
        $NEW_CALLS++;
        push @NEW_MACS, $id;
        my $self = bless [], $class;
        $self->mac($id);
        $self->name( Plugins::SpotOn::Unified::DaemonManager->deviceNameForClient( Slim::Player::Client::getClient($id) ) );
        $self->_proc(Test::FakeProc->new(alive => 1));
        $self->_startTimes([ time() ]);
        return $self;
    };
    *Plugins::SpotOn::Unified::SoloistDaemon::start = sub {
        my $self = shift;
        $self->_proc(Test::FakeProc->new(alive => 1));
        $self->_startTimes([ time() ]);
        return 1;
    };
    *Plugins::SpotOn::Unified::SoloistDaemon::stop = sub {
        my $self = shift;
        $self->_proc->die if $self->_proc && $self->_proc->alive;
        return 1;
    };
    my $origDefer = \&Plugins::SpotOn::Unified::SoloistDaemon::deferTrackRequest;
    *Plugins::SpotOn::Unified::SoloistDaemon::deferTrackRequest = sub { push @DEFER_CALLS, $_[0]->mac; goto &$origDefer; };

    my $origStart = \&Plugins::SpotOn::Unified::DaemonManager::startHelper;
    my $origStop  = \&Plugins::SpotOn::Unified::DaemonManager::stopHelper;
    *Plugins::SpotOn::Unified::DaemonManager::startHelper = sub {
        my ($class, $id, $opts) = @_;
        push @START_CALLS, [ (ref $id ? $id->id : $id), { %{ $opts || {} } } ];
        goto &$origStart;
    };
    *Plugins::SpotOn::Unified::DaemonManager::stopHelper = sub {
        my ($class, $id) = @_;
        push @STOP_MACS, (ref $id ? $id->id : $id);
        push @CALL_ORDER, 'stopHelper:' . (ref $id ? $id->id : $id);
        goto &$origStop;
    };
}

# --- helpers ---
my $ERR = sub { return ('PROBLEM_OPENING', @_) };
sub clear_world {
    for my $h ($DM->helperInstances) { $DM->stopHelper($h->mac); }
    @Slim::Utils::Timers::TIMERS = ();
    %Slim::Player::Client::BY_MAC = ();
    %Slim::Utils::Prefs::CLIENT = ();
    %PAIRED = ();
    $STREAM_ACTIVE = 0;
    ($NEW_CALLS, @NEW_MACS, @START_CALLS, @STOP_MACS, @DEFER_CALLS) = (0);
    @ROLLBACK_CALLS = ();
    @RENEW_CALLS    = ();
    (@CALL_ORDER, @EXEC_CALLS) = ();
    ($PM_MODEL, $PM_DIE) = (0, 0);
    $FAKE_NOW = 1_800_000_000;
}
sub connect_on  { $Slim::Utils::Prefs::CLIENT{ $_[0] }{enableSpotifyConnect} = 1; }
sub connect_off { $Slim::Utils::Prefs::CLIENT{ $_[0] }{enableSpotifyConnect} = 0; }
sub registered  { my ($mac) = @_; return scalar grep { $_->mac eq $mac } $DM->helperInstances; }
sub helper_of   { my ($mac) = @_; my ($h) = grep { $_->mac eq $mac } $DM->helperInstances; return $h; }
sub poll_at     { $FAKE_NOW = shift; Plugins::SpotOn::Unified::DaemonManager::_streamAlivePoll(); }
sub run_polls   { my ($from, $to) = @_; for (my $t = $from; $t <= $to; $t += 5) { poll_at($t); } }
sub timers_of   { my ($name) = @_; no strict 'refs'; my $cb = \&{"Plugins::SpotOn::Unified::DaemonManager::$name"}; return scalar grep { $_->[2] == $cb } @Slim::Utils::Timers::TIMERS; }
sub demand_request {
    my ($mac, %o) = @_;
    my @errs;
    $DM->queuePendingTrackRequest($mac, $o{uri} // 'spoton://track:1111111111111111111111', 0,
        { successCb => sub { }, errorCb => sub { push @errs, [@_] } }, sub { Time::HiRes::time() + 20 });
    return \@errs;
}
my $T0 = 1_800_000_000;
my $GRACE = 60;

# ============================================================
# Role seam: the hook the core asks (not a Soloist name in the core)
# ============================================================
ok($SR->can('lazyWhenConnectOff'), 'role seam: Backend::Soloist has lazyWhenConnectOff');
is(eval { $SR->lazyWhenConnectOff }, 1, 'role seam: Backend::Soloist->lazyWhenConnectOff == 1');
{
    my $src = do { local $/; open(my $fh, '<', $module) or die; <$fh> };
    my $n = () = $src =~ /lazyWhenConnectOff/g;
    cmp_ok($n, '>=', 1, 'role seam: DaemonManager consults lazyWhenConnectOff (the decision follows the hook)');
    my ($lazyBody) = join "\n", ($src =~ /(sub _lazy\w+ \{.*?\n\})\n/gs);
    ok(length($lazyBody // ''), 'role seam: the _lazy* subs exist in the core');
    unlike($lazyBody // '', qr/Backend::Soloist|SoloistDaemon/, 'role seam: no _lazy* sub of the core names a Soloist module');
}
{
    local $@;
    my $c = eval { $DM->can('LAZY_IDLE_GRACE_S') };
    ok($c, 'LAZY_IDLE_GRACE_S exists');
    is(eval { $DM->LAZY_IDLE_GRACE_S }, 60, 'LAZY_IDLE_GRACE_S == 60 (one watchdog pass)');
}

# ============================================================
# SC1 (CONN-01): no eager daemon for a paired Connect-off player
# ============================================================
{
    clear_world();
    my $mac = 'aa:94:00:00:00:01';
    Test::Client->new($mac);
    connect_off($mac);
    my $r = $DM->startHelper($mac);
    ok(!$r, 'SC1: startHelper returns nothing for a paired Connect-off idle Soloist player');
    is($NEW_CALLS, 0, 'SC1: no SoloistDaemon constructed by startHelper');
    is(registered($mac), 0, 'SC1: nothing registered');

    # initHelpers is the production entry (the 60 s watchdog and every client event)
    $DM->initHelpers;
    is($NEW_CALLS, 0, 'SC1: initHelpers starts no daemon for the idle lazy player');
    is(registered($mac), 0, 'SC1: still nothing registered after initHelpers');
    Slim::Utils::Timers::killTimers($DM, \&Plugins::SpotOn::Unified::DaemonManager::initHelpers);
}

# a dead registered helper that the gate refuses is cleaned through stopHelper
{
    clear_world();
    my $mac = 'aa:94:00:00:00:02';
    Test::Client->new($mac);
    connect_on($mac);
    my $h = $DM->startHelper($mac);
    ok($h, 'SC1 cleanup setup: the Connect-on player got its daemon');
    connect_off($mac);
    $h->_proc->die;
    @STOP_MACS = ();
    my $before = $NEW_CALLS;
    $DM->startHelper($mac);
    is(registered($mac), 0, 'SC1: the refused dead helper was removed from the registry');
    is($NEW_CALLS, $before, 'SC1: and no new daemon was built');
    ok((grep { $_ eq $mac } @STOP_MACS), 'SC1: the cleanup went through stopHelper');
}

# negatives: Connect-on, unpaired (0), unknown (die) start a daemon
{
    clear_world();
    my $on = 'aa:94:00:00:00:03';
    Test::Client->new($on);
    connect_on($on);
    ok($DM->startHelper($on), 'SC1 negative: Connect-ON player gets a daemon');
    is($NEW_CALLS, 1, 'SC1 negative: Connect-ON constructed one daemon');

    my $unp = 'aa:94:00:00:00:04';
    Test::Client->new($unp);
    connect_off($unp);
    $PAIRED{$unp} = 0;
    ok($DM->startHelper($unp), 'SC1 negative: UNPAIRED (pairedForMac 0) Connect-off player gets a daemon');

    my $unk = 'aa:94:00:00:00:05';
    Test::Client->new($unk);
    connect_off($unk);
    $PAIRED{$unk} = 'DIE';
    ok($DM->startHelper($unk), 'SC1 negative: UNKNOWN pairing (read dies) Connect-off player gets a daemon');
    is($NEW_CALLS, 3, 'SC1 negative: exactly the three eager players constructed a daemon');
}

# a busy Connect-off lazy player keeps/gets its daemon (playing, paused)
{
    clear_world();
    my $mac = 'aa:94:00:00:00:06';
    my $c = Test::Client->new($mac);
    connect_off($mac);
    $c->playBrowse;
    ok($DM->startHelper($mac), 'SC1: a PLAYING paired Connect-off player gets its daemon (busy is not lazy)');
    $DM->stopHelper($mac);
    $c->pauseIt;
    ok($DM->startHelper($mac), 'SC1: a PAUSED Browse title keeps its daemon (resume is instant)');
}

# ============================================================
# SC2 (CONN-01): the Browse demand start
# ============================================================
{
    clear_world();
    my $mac = 'aa:94:00:00:00:10';
    Test::Client->new($mac);
    connect_off($mac);
    my $errs = demand_request($mac);
    is($NEW_CALLS, 1, 'SC2: a Browse request for a lazy player constructs exactly one daemon');
    is(scalar(grep { $_->[0] eq $mac && $_->[1]{demand} } @START_CALLS), 1, 'SC2: exactly one startHelper with { demand => 1 }');
    is(registered($mac), 1, 'SC2: the daemon is registered');
    is(scalar(@DEFER_CALLS), 1, 'SC2: the stored request was handed to the daemon exactly once');
    my $h = helper_of($mac);
    is($h && $h->_pendingTrackRequest ? $h->_pendingTrackRequest->{uri} : undef, 'spoton://track:1111111111111111111111',
        'SC2: the daemon carries the stored request');
    is(timers_of('_pendingTrackRequestTimeout'), 0, 'SC2: the outer pending-request timer was cleared by the hand-off');
    is(scalar(@$errs), 0, 'SC2: the request was not released with an error');

    # two demand calls in a row: still ONE daemon
    my $before = $NEW_CALLS;
    demand_request($mac, uri => 'spoton://track:2222222222222222222222');
    is($NEW_CALLS, $before, 'SC2: a second demand call constructs no second daemon');
    is(scalar(grep { $_->[0] eq $mac && $_->[1]{demand} } @START_CALLS), 1, 'SC2: ... and no second demand startHelper');
}

# non-lazy players are byte-unchanged: the request stays stored, no start
{
    clear_world();
    my $mac = 'aa:94:00:00:00:11';
    Test::Client->new($mac);
    connect_on($mac);
    demand_request($mac);
    is($NEW_CALLS, 0, 'SC2: a Connect-ON player is NOT demand-started');
    is(scalar(@START_CALLS), 0, 'SC2: Connect-ON queuePendingTrackRequest calls no startHelper');
    is(timers_of('_pendingTrackRequestTimeout'), 1, 'SC2: the request stays stored with its TTL timer (today\'s lifecycle)');

    my $unp = 'aa:94:00:00:00:12';
    Test::Client->new($unp);
    connect_off($unp);
    $PAIRED{$unp} = 0;
    @START_CALLS = ();
    demand_request($unp);
    is($NEW_CALLS, 0, 'SC2: an UNPAIRED Connect-off player is NOT demand-started either');
}

# ============================================================
# SC3 (CONN-01): the idle stop in the 5 s poll
# ============================================================
{
    clear_world();
    my $mac = 'aa:94:00:00:00:20';
    my $c = Test::Client->new($mac);
    connect_off($mac);
    ok($DM->startHelper($mac, { demand => 1 }), 'SC3 setup: a demand start gives an idle daemon');
    @STOP_MACS = ();
    poll_at($T0);
    poll_at($T0 + $GRACE - 5);
    is(registered($mac), 1, 'SC3: idle < grace keeps the daemon');
    is(scalar(@STOP_MACS), 0, 'SC3: no stopHelper before the grace');
    poll_at($T0 + $GRACE);
    is(registered($mac), 0, 'SC3: idle >= grace stops the daemon');
    is(scalar(grep { $_ eq $mac } @STOP_MACS), 1, 'SC3: exactly one stopHelper for the idle stop');
    is($DM->crashStateSnapshot($mac), undef, 'SC3: an intentional lazy stop is not a crash (no crash state)');
    my $nstart = scalar(@START_CALLS);
    run_polls($T0 + $GRACE + 5, $T0 + $GRACE + 40);
    is(scalar(@START_CALLS), $nstart, 'SC3: no startHelper follows the lazy stop');
}

# busy keeps the daemon: playing, paused, pending request; a stale playingSong after a stop is idle
{
    clear_world();
    my $mac = 'aa:94:00:00:00:21';
    my $c = Test::Client->new($mac);
    connect_off($mac);
    $DM->startHelper($mac, { demand => 1 });

    $c->playBrowse;
    run_polls($T0, $T0 + 3 * $GRACE);
    is(registered($mac), 1, 'SC3: a PLAYING Browse title keeps the daemon far beyond the grace');

    $c->pauseIt;
    run_polls($T0 + 3 * $GRACE + 5, $T0 + 6 * $GRACE);
    is(registered($mac), 1, 'SC3: a PAUSED Browse title keeps the daemon (playing OR paused is busy)');

    # back to idle: the grace restarts from the FIRST idle observation, not from the old stamp
    $c->stopIt;                      # playingSong stays set (LMS), isStopped is true = idle
    my $idleAt = $T0 + 6 * $GRACE + 10;
    poll_at($idleAt);
    poll_at($idleAt + $GRACE - 5);
    is(registered($mac), 1, 'SC3: a busy observation reset the stamp: idle < grace after a pause keeps the daemon');
    poll_at($idleAt + $GRACE);
    is(registered($mac), 0, 'SC3: stopped with a stale spoton playingSong is idle and stops after the grace');
}
{
    clear_world();
    my $mac = 'aa:94:00:00:00:22';
    my $c = Test::Client->new($mac);
    connect_off($mac);
    my $h = $DM->startHelper($mac, { demand => 1 });
    $h->_pendingTrackRequest({ uri => 'spoton://track:x', posMs => 0, opts => {} });
    run_polls($T0, $T0 + 3 * $GRACE);
    is(registered($mac), 1, 'SC3: a pending track request on the daemon keeps it (Browse start in flight)');
    $h->_pendingTrackRequest(undef);
    poll_at($T0 + 3 * $GRACE + 5);
    poll_at($T0 + 4 * $GRACE + 5);
    is(registered($mac), 0, 'SC3: the request resolved: idle, then stopped after the grace');
}
{
    clear_world();
    my $mac = 'aa:94:00:00:00:23';
    my $c = Test::Client->new($mac);
    connect_off($mac);
    $DM->startHelper($mac, { demand => 1 });
    $c->playBrowse('file:///music/a.mp3');          # not a Spotify title: the daemon is not needed
    poll_at($T0);
    poll_at($T0 + $GRACE);
    is(registered($mac), 0, 'SC3: a non-spoton title playing does not keep the daemon');
}

# Connect-ON daemons are never idle-stopped
{
    clear_world();
    my $mac = 'aa:94:00:00:00:24';
    Test::Client->new($mac);
    connect_on($mac);
    $DM->startHelper($mac);
    run_polls($T0, $T0 + 10 * $GRACE);
    is(registered($mac), 1, 'SC3 negative: a Connect-ON idle daemon is never stopped by the lazy rule');
}

# ============================================================
# Task 2 (hardening)
# ============================================================
my $STAGGER = \&Plugins::SpotOn::Unified::DaemonManager::_staggeredStartFor;

# --- per-MAC stagger cancel (prohibition 4) ---
{
    clear_world();
    my @m = map { "aa:94:30:00:00:0$_" } 1 .. 3;
    for (@m) { Test::Client->new($_); connect_on($_); }
    $DM->initHelpers;
    is(registered($m[0]), 1, 'stagger: the first player starts at once');
    is(registered($m[1]) + registered($m[2]), 0, 'stagger: the others wait for their stagger timer');
    is(timers_of('_staggeredStartFor'), 2, 'stagger: one per-MAC timer per waiting player');

    $DM->stopHelper($m[1]);
    is(timers_of('_staggeredStartFor'), 1, 'stagger: stopHelper(B) cancels only B\'s stagger timer');
    Slim::Utils::Timers::fire_matching($STAGGER);
    is(registered($m[1]), 0, 'stagger: no start for B at the stagger deadline');
    is(registered($m[2]), 1, 'stagger: C (not stopped) still starts at its deadline');

    $DM->initHelpers;
    $DM->initHelpers;
    is(timers_of('_staggeredStartFor'), 2, 'stagger: a fresh initHelpers cycle clears every old stagger timer (no accumulation)');
}

# a stagger timer that fires for a player that became lazy is refused by the gate at fire time
{
    clear_world();
    my @m = map { "aa:94:31:00:00:0$_" } 1 .. 2;
    for (@m) { Test::Client->new($_); connect_off($_); }
    connect_on($m[0]);                                  # the first starts eagerly, the second is staggered ...
    connect_on($m[1]);
    $DM->initHelpers;
    connect_off($m[1]);                                 # ... and turns lazy before its timer fires
    Slim::Utils::Timers::fire_matching($STAGGER);
    is(registered($m[1]), 0, 'stagger: a stale stagger timer is refused by the lazy gate at fire time');
}

# --- an intentional stop is not a crash; a busy death still is (prohibition 2, BOTH halves) ---
{
    clear_world();
    my $mac = 'aa:94:32:00:00:01';
    Test::Client->new($mac);
    connect_off($mac);
    my $h = $DM->startHelper($mac, { demand => 1 });
    $h->_proc->die;                                     # dies while IDLE (no request, player stopped)
    @START_CALLS = ();
    poll_at($T0);
    is(registered($mac), 0, 'not a crash (idle half): a dead lazy-IDLE registered helper is dropped');
    is($DM->crashStateSnapshot($mac), undef, 'not a crash (idle half): no crash count, no crash state');
    run_polls($T0 + 5, $T0 + 30);
    is(scalar(@START_CALLS), 0, 'not a crash (idle half): no startHelper follows');
}
{
    clear_world();
    my $mac = 'aa:94:32:00:00:02';
    Test::Client->new($mac);
    connect_off($mac);
    my $h = $DM->startHelper($mac, { demand => 1 });
    $h->_pendingTrackRequest({ uri => 'spoton://track:x', posMs => 0, opts => {} });    # BUSY: a request is in flight
    $h->_proc->die;
    @START_CALLS = ();
    poll_at($T0);
    my $st = $DM->crashStateSnapshot($mac);
    is($st ? $st->{count} : undef, 1, 'not a crash (busy half): a dead lazy-BUSY helper IS counted (GH #147 backoff)');
    is(scalar(grep { $_->[1]{crash_restart} } @START_CALLS), 1, 'not a crash (busy half): ... and restarted through the crash path');
}
{
    # D-07: a busy dead helper still reaches the switch_crashes rollback
    clear_world();
    my $mac = 'aa:94:32:00:00:03';
    my $c = Test::Client->new($mac);
    connect_off($mac);
    $c->playBrowse;                                     # busy: playing a Browse title
    ok($DM->startHelper($mac), 'D-07 setup: a busy lazy player keeps its daemon');
    $DM->onSoloistBinaryReplaced({ version => '1.3.8.70' });
    $STREAM_ACTIVE = 0;
    $DM->_processPendingSwitches;
    ok(defined $DM->switchedAtFor($mac), 'D-07 setup: the binary switch was recorded');
    is(registered($mac), 1, 'Pitfall 4: a busy (playing) lazy daemon is restarted by the binary switch');
    my $h = helper_of($mac);
    $h->_proc(Test::FakeProc->new(status => 1 << 8, alive => 0));
    my $state = $DM->_crashStateFor($mac);
    %$state = (count => 2, last_crash_at => time() - 10, next_allowed_at => 0, switch_crashes => 2);
    my @rb;
    {
        no warnings 'redefine';
        my $orig = $SR->can('rollbackBinary');
        local *Plugins::SpotOn::Backend::Soloist::rollbackBinary = sub { my ($cls, %a) = @_; push @rb, $a{reason}; return (1, 'x'); };
        poll_at($T0);
    }
    is(scalar(@rb), 1, 'not a crash (busy half): the third counted crash within the switch window rolls the binary back (D-07)');
    is($DM->crashStateSnapshot($mac)->{count}, 3, 'not a crash (busy half): the count went 2 -> 3');
}
{
    # Pitfall 4, the other outcome: an IDLE lazy daemon is left stopped by the binary switch
    clear_world();
    my $mac = 'aa:94:32:00:00:04';
    Test::Client->new($mac);
    connect_off($mac);
    $DM->startHelper($mac, { demand => 1 });
    $DM->onSoloistBinaryReplaced({ version => '1.3.8.70' });
    $STREAM_ACTIVE = 0;
    $DM->_processPendingSwitches;
    is(registered($mac), 0, 'Pitfall 4: an IDLE lazy daemon is stopped by the binary switch and NOT rebuilt');
}

# --- exit 10 (expired build) of a demand-started daemon: renew + park, never a crash ---
{
    clear_world();
    my $mac = 'aa:94:32:00:00:05';
    Test::Client->new($mac);
    connect_off($mac);
    my $h = $DM->startHelper($mac, { demand => 1 });
    $h->_proc(Test::FakeProc->new(status => 10 << 8, alive => 0));
    poll_at($T0);
    is(scalar(@RENEW_CALLS), 1, 'exit 10: exactly one renewBinary call for a demand-started daemon');
    is($RENEW_CALLS[-1]{reason}, 'exit10', 'exit 10: the renewal reason is exit10');
    is(registered($mac), 0, 'exit 10: parked (stopHelper), not restarted');
    Slim::Utils::Cache->new('spoton', 4)->remove('spoton_soloist_expired');

    # _applyExitAction('renew') and noteExpiredExit with NOTHING registered are no-ops
    my $ghost = bless [], $SD;
    $ghost->mac('aa:94:32:00:00:99');
    my $ok = eval { is($DM->_applyExitAction($ghost, 'renew'), 1, 'renew with nothing registered: handled, no die'); 1 };
    ok($ok, 'renew with nothing registered does not die');
    is(registered('aa:94:32:00:00:99'), 0, 'renew with nothing registered: still nothing registered');
    is($DM->noteExpiredExit($ghost), 0, 'noteExpiredExit on an unregistered helper returns 0');
}

# --- no zombie: three start/stop cycles ---
{
    clear_world();
    my $mac = 'aa:94:33:00:00:01';
    Test::Client->new($mac);
    connect_off($mac);
    my $t = $T0;
    for my $i (1 .. 3) {
        $DM->startHelper($mac, { demand => 1 });
        is(registered($mac), 1, "no zombie: cycle $i starts a daemon");
        poll_at($t);
        poll_at($t + $GRACE);
        is(registered($mac), 0, "no zombie: cycle $i ends with the idle stop");
        $t += 4 * $GRACE;
    }
    is(scalar($DM->helperInstances), 0, 'no zombie: helperInstances empty after three cycles');
    is(scalar($DM->helperPids), 0, 'no zombie: helperPids empty after three cycles');
    poll_at($t);    # the poll re-armed once after the last stop; the empty-registry tick ends it
    is(timers_of('_staggeredStartFor') + timers_of('_pendingTrackRequestTimeout') + timers_of('_streamAlivePoll'), 0,
        'no zombie: no stagger, pending-request or poll timer is armed (the poll ends itself on the empty registry)');
    is($DM->crashStateSnapshot($mac), undef, 'no zombie: no crash state after three intentional stops');
}

# --- sync groups: the master's pref and busy state decide, a slave never gets a daemon ---
{
    clear_world();
    my $m = Test::Client->new('aa:94:40:00:00:01', synced => 1);
    my $s = Test::Client->new('aa:94:40:00:00:02', synced => 1, slave => 1, mstr => $m);
    connect_off($m->id);
    connect_off($s->id);
    $DM->initHelpers;
    is($NEW_CALLS, 0, 'sync group: an idle lazy master and its slave get no daemon');

    $m->playBrowse;
    $DM->initHelpers;
    is(registered($m->id), 1, 'sync group: a busy master gets its daemon');
    is(registered($s->id), 0, 'sync group: the slave never gets a daemon of its own');
    is(eval { $DM->_lazyBusy($s) }, 1, 'sync group: the slave counts as busy through its master');
    run_polls($T0, $T0 + 3 * $GRACE);
    is(registered($m->id), 1, 'sync group: a slave marked busy through its master keeps the master daemon alive');
    $m->stopIt;
    poll_at($T0 + 3 * $GRACE + 5);
    poll_at($T0 + 4 * $GRACE + 5);
    is(registered($m->id), 0, 'sync group: master idle for the grace: its daemon stops');
}
{
    clear_world();
    my $m = Test::Client->new('aa:94:41:00:00:01', synced => 1);
    my $s = Test::Client->new('aa:94:41:00:00:02', synced => 1, slave => 1, mstr => $m);
    connect_on($m->id);
    connect_off($s->id);
    ok(!eval { $DM->_lazyApplies($s) }, 'sync group: master Connect-ON, slave Connect-off: NOT lazy (the master\'s pref decides)');
    connect_off($m->id);
    connect_on($s->id);
    ok(eval { $DM->_lazyApplies($s) }, 'sync group: master Connect-off, slave Connect-on: lazy (the master\'s pref decides)');
}

# --- second account (90.1 claim): a lazy stop of player A leaves player B's claim of another account intact ---
{
    clear_world();
    my $loaded = eval { require Plugins::SpotOn::Connect; 1 };
    ok($loaded, 'claim guard: the real Connect.pm loads') or diag($@);
  SKIP: {
        skip 'Connect.pm did not load', 4 unless $loaded;
        my $a  = Test::Client->new('aa:94:50:00:00:01');          # lazy, account X
        my $b  = Test::Client->new('aa:94:50:00:00:02');          # account Y, holds a Connect claim
        my $pr = Test::Client->new('aa:94:50:00:00:03');          # probe of account Y without a claim
        connect_off($a->id);
        my %key = ($a->id => 'aaaaaaaa', $b->id => 'bbbbbbbb', $pr->id => 'bbbbbbbb');
        my (@calls);
        no warnings 'redefine';
        local *Plugins::SpotOn::Backend::Soloist::state = sub {
            my ($self) = @_;
            my $k = $key{ $self->{mac} };
            return { account => (defined $k ? { key => $k, short => '1234' } : undef) };
        };
        local *Plugins::SpotOn::Connect::releaseConnectClaim = sub { push @calls, 'release'; };
        local *Plugins::SpotOn::Connect::bindConnectClaim    = sub { push @calls, 'bind'; };
        Plugins::SpotOn::Connect::_claimSet($b, 'start');
        is_deeply([ Plugins::SpotOn::Connect::_claimGroupPeers($pr) ], [ $b->id ], 'claim guard setup: B holds a claim of account Y');

        $DM->startHelper($a->id, { demand => 1 });
        poll_at($T0);
        poll_at($T0 + $GRACE);                                   # the lazy idle stop of A
        is(registered($a->id), 0, 'claim guard: A was stopped by the lazy rule');
        is(scalar(@calls), 0, 'claim guard: the lazy stop ran no claim release or bind');
        is_deeply([ Plugins::SpotOn::Connect::_claimGroupPeers($pr) ], [ $b->id ],
            'claim guard: B\'s claim (account Y) is intact after the lazy stop of A');
    }
}

# --- runtime toggle (D-03): "at once" means the next poll ---
{
    clear_world();
    my $mac = 'aa:94:60:00:00:01';
    Test::Client->new($mac);
    connect_on($mac);
    $DM->startHelper($mac);
    run_polls($T0, $T0 + 2 * $GRACE);
    is(registered($mac), 1, 'toggle: a Connect-ON idle daemon keeps running');
    connect_off($mac);
    poll_at($T0 + 2 * $GRACE + 5);
    is(registered($mac), 0, 'toggle: Connect switched off on a long-idle daemon stops it at the NEXT poll');
}
{
    clear_world();
    my $mac = 'aa:94:60:00:00:02';
    my $c = Test::Client->new($mac);
    connect_on($mac);
    $DM->startHelper($mac);
    $c->playBrowse;
    run_polls($T0, $T0 + 2 * $GRACE);
    connect_off($mac);
    poll_at($T0 + 2 * $GRACE + 5);
    is(registered($mac), 1, 'toggle: a busy player keeps its daemon after Connect is switched off');
    $c->stopIt;
    my $t = $T0 + 3 * $GRACE;
    poll_at($t);
    poll_at($t + $GRACE - 5);
    is(registered($mac), 1, 'toggle: once idle, the grace starts from the first idle observation');
    poll_at($t + $GRACE);
    is(registered($mac), 0, 'toggle: idle for the grace: the daemon stops');
}
{
    clear_world();
    my $mac = 'aa:94:60:00:00:03';
    Test::Client->new($mac);
    connect_off($mac);
    $DM->initHelpers;
    is(registered($mac), 0, 'toggle: lazy and idle: no daemon');
    connect_on($mac);
    $DM->initHelpers;
    is(registered($mac), 1, 'toggle: Connect switched on: the next initHelpers starts the daemon eagerly');
}

# ============================================================
# 94-02 (D-04/D-05): DaemonManager->lazyIdleFor, the public read the Status page and the settings info
# use to present a lazy player as idle on purpose. True ONLY for a connected, non-slave, paired,
# Connect-off, lazy-capable client with no registered helper; a pure read (nothing started, vivified
# or stopped). The Status-side wiring is in t/soloist/13 and t/core/13 over a stub of this answer.
# ============================================================
{
    package Test::ClientDisc;
    our @ISA = ('Test::Client');
    sub connected { return 0; }
}
{
    clear_world();
    my $mac = 'aa:94:70:00:00:01';
    my $c = Test::Client->new($mac);
    connect_off($mac);
    is($DM->lazyIdleFor($c), 1, 'lazyIdleFor: connected, paired, Connect off, no helper -> 1');
    is($NEW_CALLS, 0, 'lazyIdleFor: a pure read - no daemon object built');
    is(scalar(@START_CALLS) + scalar(@STOP_MACS), 0, 'lazyIdleFor: a pure read - nothing started or stopped');
    is(registered($mac), 0, 'lazyIdleFor: a pure read - no helper registered');
    is(scalar(@Slim::Utils::Timers::TIMERS), 0, 'lazyIdleFor: a pure read - no timer armed');
    is($DM->lazyIdleFor(undef), 0, 'lazyIdleFor: no client -> 0');
    is($DM->lazyIdleFor($mac), 0, 'lazyIdleFor: a bare mac string (not a client object) -> 0');
}
{
    clear_world();
    my ($on, $unp, $unk) = ('aa:94:70:00:00:02', 'aa:94:70:00:00:03', 'aa:94:70:00:00:04');
    my @c = map { Test::Client->new($_) } ($on, $unp, $unk);
    connect_on($on);   connect_off($unp);   connect_off($unk);
    $PAIRED{$unp} = 0;
    $PAIRED{$unk} = 'DIE';
    is($DM->lazyIdleFor($c[0]), 0, 'lazyIdleFor: Connect ON -> 0 (it has or gets its own daemon, never the neutral state)');
    is($DM->lazyIdleFor($c[1]), 0, 'lazyIdleFor: UNPAIRED (pairedForMac 0) -> 0 (it must stay visible to be paired)');
    is($DM->lazyIdleFor($c[2]), 0, 'lazyIdleFor: pairing UNKNOWN (undef, the read died) -> 0');
}
{
    clear_world();
    my ($m, $s, $d) = ('aa:94:70:00:00:05', 'aa:94:70:00:00:06', 'aa:94:70:00:00:07');
    my $master = Test::Client->new($m, synced => 1);
    my $slave  = Test::Client->new($s, synced => 1, slave => 1, mstr => $master);
    my $disc   = Test::ClientDisc->new($d);
    connect_off($_) for ($m, $s, $d);
    is($DM->lazyIdleFor($slave), 0, 'lazyIdleFor: a sync SLAVE -> 0 (its daemon runs on the master; the slave never owns one)');
    is($DM->lazyIdleFor($master), 1, 'lazyIdleFor: the sync MASTER of a paired Connect-off group, no helper -> 1');
    is($DM->lazyIdleFor($disc), 0, 'lazyIdleFor: a DISCONNECTED client -> 0');
}
{
    clear_world();
    my $mac = 'aa:94:70:00:00:08';
    my $c = Test::Client->new($mac);
    connect_off($mac);
    is($DM->lazyIdleFor($c), 1, 'lazyIdleFor: idle before the first demand -> 1');
    ok($DM->startHelper($mac, { demand => 1 }), 'lazyIdleFor: (setup) a demand start gives a daemon');
    is(registered($mac), 1, 'lazyIdleFor: (setup) the daemon is registered');
    is($DM->lazyIdleFor($c), 0, 'lazyIdleFor: a REGISTERED helper -> 0 (the daemon runs, the plain entry shows)');
    poll_at($T0);
    poll_at($T0 + $GRACE);
    is(registered($mac), 0, 'lazyIdleFor: (setup) the idle grace stopped it');
    is($DM->lazyIdleFor($c), 1, 'lazyIdleFor: back to 1 after the lazy stop - the neutral state again');
}

# ============================================================
# 94 review fix CR-01: a DEAD helper dropped on an idle lazy player must also retire its Control/WS
# pair. The harness stubs SoloistDaemon::new/start/stop, so these cells build a REAL
# Soloist::Control the way _pollWsPort's on_found does and drive the REAL role entry point
# (Backend::Soloist control('track', source => 'getNextTrack')). Without the retire step
# Control->for_client keeps answering for a gone process and getNextTrack never reaches the
# demand start (queuePendingTrackRequest): the request parks in the stale Control until its budget ends.
# ============================================================
# (a failed earlier require leaves an undef %INC slot that cannot be assigned: delete it first)
for my $f (qw(Slim/Player/Client.pm Slim/Player/Sync.pm Slim/Player/Source.pm Slim/Player/Playlist.pm)) {
    delete $INC{$f};
    $INC{$f} = 1;
}
{
    no strict 'refs'; no warnings 'redefine';
    # 96-01 Wave 0: playmode answers the legacy 'stop' (the Control cells above read it) until a cell
    # switches the model on ($PM_MODEL). The model is Source.pm:59/:75: a read says 'stop' for a
    # switched-off player, a set of 'stop' acts at any power. playingSongIndex and songTime read what
    # the cell put on the client.
    *{"Slim::Player::Source::playmode"} = sub {
        my ($c, $new) = @_;
        return 'stop' unless $main::PM_MODEL;
        if (defined $new) {
            push @main::CALL_ORDER, 'playmode:' . $c->id . ':' . $new;
            die "playmode died\n" if $main::PM_DIE;
            if ($new eq 'stop') { $c->{stopped} = 1; $c->{paused} = 0; }
            return;
        }
        return 'stop' if !$c->power;
        return $c->{stopped} ? 'stop' : $c->{paused} ? 'pause' : 'play';
    };
    *{"Slim::Player::Source::playingSongIndex"} = sub { return $_[0]->{index} // 0; };
    # 96 RV-IN-03: real LMS answers startOffset + elapsed once stopped, not the paused position - the double
    # answers 0 for a stopped client, so a read AFTER the stop turns the record's position into 0.
    *{"Slim::Player::Source::songTime"}         = sub { return $_[0]->{stopped} ? 0 : $_[0]->{songtime}; };
    *{"Slim::Player::Playlist::song"}   = sub { undef };
    *{"Slim::Player::Playlist::count"}  = sub { 0 };
    *{"Test::Client::volume"}           = sub { 50 };
}
delete $INC{"Plugins/SpotOn/Soloist/Control.pm"};    # an earlier lazy require (Connect.pm cell) failed without the stubs above
my $CTL_LOADED = eval { no warnings "redefine"; require Plugins::SpotOn::Soloist::Control; 1 };
ok($CTL_LOADED, 'CR-01 harness: the real Soloist::Control loads') or diag($@);
my $CTL = 'Plugins::SpotOn::Soloist::Control';

sub build_control_for {
    my ($mac) = @_;
    my $h   = helper_of($mac);
    my $ctl = $CTL->new(mac => $mac, daemon => $h);
    $h->_control($ctl);
    return $ctl;
}
sub role_get_next_track {
    my ($mac, $uri) = @_;
    my (@errs, @oks);
    my $out = eval {
        $DM->backendFor($mac)->control('track', source => 'getNextTrack', url => $uri, position_ms => 0,
            successCb => sub { push @oks, [@_] }, errorCb => sub { push @errs, [@_] });
    };
    return ($out // "died: $@", \@oks, \@errs);
}

SKIP: {
    skip 'real Control not loadable', 9 unless $CTL_LOADED;

    # (a) the daemon dies while its lazy player is idle: dropped by the poll, Control retired
    clear_world();
    my $mac = 'aa:94:90:00:00:01';
    my $c = Test::Client->new($mac);
    connect_off($mac);
    demand_request($mac);
    my $h = helper_of($mac);
    $h->_pendingTrackRequest(undef);
    my $ctl = build_control_for($mac);
    is($CTL->for_client($mac), $ctl, 'CR-01 setup: the daemon\'s Control is registered');
    $h->_proc->die;                          # dies on its own while the player is idle
    poll_at($T0);
    is(registered($mac), 0, 'CR-01: the dead lazy-idle helper is dropped by the poll');
    is($CTL->for_client($mac), undef, 'CR-01: ... and its Control is no longer registered (Control->for_client undef)');

    # (b) the next play constructs exactly one daemon through the real role entry
    ($NEW_CALLS, @START_CALLS) = (0);
    $c->playBrowse('spoton://track:2222222222222222222222');
    my ($out, $oks, $errs) = role_get_next_track($mac, 'spoton://track:2222222222222222222222');
    is($out, 'ok', 'CR-01: getNextTrack after the idle death answers ok');
    is($NEW_CALLS, 1, 'CR-01: the next play constructs exactly one daemon (the demand start is reached)');
    is(scalar(grep { $_->[1]{demand} } @START_CALLS), 1, 'CR-01: through exactly one startHelper with { demand => 1 }');
    is(registered($mac), 1, 'CR-01: the new daemon is registered');
    is(scalar(@$errs), 0, 'CR-01: the play is not released with an error');

    # (c) the same cleanup through the refusing lazy gate of startHelper (a dead helper of an idle lazy player)
    clear_world();
    my $mac2 = 'aa:94:90:00:00:02';
    Test::Client->new($mac2);
    connect_off($mac2);
    demand_request($mac2);
    my $h2 = helper_of($mac2);
    $h2->_pendingTrackRequest(undef);
    build_control_for($mac2);
    $h2->_proc->die;
    $DM->startHelper($mac2);                 # the 60 s watchdog: refused at the lazy gate, dead helper cleaned
    is($CTL->for_client($mac2), undef, 'CR-01: the lazy gate\'s dead-helper cleanup retires the Control too');
}

# ============================================================
# 94 review fix WR-01: the busy term reads BOTH songs of the LMS queue. During a gapless change a
# non-SpotOn title is still the playingSong while the next SpotOn title is already requested/streamed
# (streamingSong): the daemon must not be stopped under it.
# ============================================================
{
    clear_world();
    my $mac = 'aa:94:91:00:00:01';
    my $c = Test::Client->new($mac);
    connect_off($mac);
    $DM->startHelper($mac, { demand => 1 });
    $c->playBrowse('file:///music/interlude.flac');           # playing a local title (not stopped)
    $c->{surl} = 'spoton://track:3333333333333333333333';      # ... the next SpotOn title is already streaming
    is($DM->_lazyBusy($c), 1, 'WR-01: playingSong = file, streamingSong = spoton -> busy');
    run_polls($T0, $T0 + 3 * $GRACE);
    is(registered($mac), 1, 'WR-01: the daemon survives far beyond the grace while the next SpotOn title streams');

    $c->{surl} = undef;                                        # the queue holds only the local title now
    is($DM->_lazyBusy($c), 0, 'WR-01: playingSong = file, no streamingSong -> not busy');
    my $t = $T0 + 3 * $GRACE + 5;
    poll_at($t);
    poll_at($t + $GRACE);
    is(registered($mac), 0, 'WR-01: with no SpotOn title on the queue the grace stops it');

    $c->{surl} = 'file:///music/other.flac';
    is($DM->_lazyBusy($c), 0, 'WR-01: playingSong = file, streamingSong = file -> not busy');
    $c->{surl} = undef;
    $c->playBrowse;                                            # playingSong = spoton (existing behaviour)
    is($DM->_lazyBusy($c), 1, 'WR-01: playingSong = spoton -> busy (unchanged)');
}

# ============================================================
# 94 review fix WR-02 (product owner: "fix it now"): POWER-OFF = IDLE. LMS pauses (not stops) a player
# at power-off (powerOnResume default PauseOff-PlayOn), so a powered-off player sits PAUSED on a SpotOn
# title for as long as it is off. A powered-off player is not busy: the idle stamp runs and the daemon
# stops after the grace. The next play from the off player is a cold start without a Control.
# ============================================================
{
    clear_world();
    my $mac = 'aa:94:92:00:00:01';
    my $c = Test::Client->new($mac);
    connect_off($mac);
    $DM->startHelper($mac, { demand => 1 });
    $c->playBrowse;
    run_polls($T0, $T0 + 2 * $GRACE);
    is(registered($mac), 1, 'WR-02 setup: a playing powered-on player keeps its daemon');
    $c->pauseIt;
    run_polls($T0 + 2 * $GRACE + 5, $T0 + 4 * $GRACE);
    is(registered($mac), 1, 'WR-02: a PAUSED powered-ON player keeps its daemon (resume stays instant, D-01)');

    $c->power(0);                                              # what LMS leaves behind: paused + power off
    is($DM->_lazyBusy($c), 0, 'WR-02: a powered-off paused SpotOn player is NOT busy');
    my $t = $T0 + 4 * $GRACE + 5;
    @STOP_MACS = ();
    poll_at($t);                                               # the idle stamp runs
    poll_at($t + $GRACE - 5);
    is(registered($mac), 1, 'WR-02: powered off < grace: the daemon is still there');
    poll_at($t + $GRACE);
    is(registered($mac), 0, 'WR-02: powered off for the grace: the daemon stops');
    is(scalar(grep { $_ eq $mac } @STOP_MACS), 1, 'WR-02: through exactly one stopHelper');
    is($DM->crashStateSnapshot($mac), undef, 'WR-02: no crash state - an intentional stop');
    is($CTL->for_client($mac), undef, 'WR-02: no Control left for the stopped daemon');

    # the next play from the off player (power-on resume) is a cold start without a Control
    $c->power(1);
    ($NEW_CALLS, @START_CALLS) = (0);
    my ($out, $oks, $errs) = role_get_next_track($mac, 'spoton://track:4444444444444444444444');
    is($out, 'ok', 'WR-02: the play after power-on is accepted by the role');
    is($NEW_CALLS, 1, 'WR-02: ... and cold-starts exactly one daemon (demand start, no Control needed)');
    is(registered($mac), 1, 'WR-02: ... which is registered');
    is(scalar(@$errs), 0, 'WR-02: ... without an error release');
}
{
    package Test::ClientNoPower;
    our @ISA = ('Test::Client');
    sub power { die "no power accessor\n"; }
    sub can { my ($s, $m) = @_; return $m eq 'power' ? undef : $s->SUPER::can($m); }
}
{
    # a powered-off player with a track request in flight is still busy (the request wins)
    clear_world();
    my $mac = 'aa:94:92:00:00:02';
    my $c = Test::Client->new($mac);
    connect_off($mac);
    $c->power(0);
    demand_request($mac);
    is($DM->_lazyBusy($c), 1, 'WR-02: a powered-off player with a stored track request is busy');
    # an off client without a power accessor keeps the old behaviour (guarded by can)
    my $np = bless { id => 'aa:94:92:00:00:03', stopped => 0, paused => 1, url => 'spoton://track:1' }, 'Test::ClientNoPower';
    is($DM->_lazyBusy($np), 1, 'WR-02: a client without a power accessor is judged by the play state only (paused SpotOn = busy)');
}

# ============================================================
# 96-01 (CONN-01, GH #203 CR-01, D-04): the idle stop of a SWITCHED-OFF owner paused on a SpotOn title
# first remembers {index, pos, url, at} as the owner's pluginData lazyResume and stops the owner in LMS
# through Slim::Player::Source::playmode (the LMS stop COMMAND is a no-op at power 0: the double models
# Commands.pm:718/757), and only then stops the daemon. The next getNextTrack of the owner reads the
# record through takeLazyResume. Mutants M1 (stop sent as an LMS command) and M2 (no stop) must fail.
# ============================================================
my $CR_URL = 'spoton://track:5555555555555555555555';
sub cr01_world {
    my ($mac, %o) = @_;
    clear_world();
    my $c = Test::Client->new($mac);
    connect_off($mac);
    $DM->startHelper($mac, { demand => 1 });
    $c->{index}    = 3;
    $c->{songtime} = 42.5;
    $c->playBrowse($o{url} // $CR_URL);
    $c->pauseIt;
    $c->power($o{power} // 0);
    $c->stopIt if $o{stopped};
    $PM_MODEL = 1;
    (@CALL_ORDER, @EXEC_CALLS) = ();
    @Slim::Utils::Log::WARNS = ();
    return $c;
}
sub cr01_idle_stop { poll_at($T0); poll_at($T0 + $GRACE - 5); poll_at($T0 + $GRACE); }
sub cr01_order     { my ($mac) = @_; return [ grep { /:\Q$mac\E/ } @CALL_ORDER ]; }
sub take           { my @r = eval { $DM->takeLazyResume(@_) }; return $r[0]; }
my $TTL = eval { $DM->LAZY_RESUME_TTL_S };
{
    # a
    my $mac = 'aa:96:01:00:00:01';
    my $c = cr01_world($mac);
    is($c->power, 0, '96 CR-01 a setup: the owner is switched off');
    ok($c->isPaused && !$c->isStopped, '96 CR-01 a setup: ... and paused on a spoton title (what LMS leaves behind)');
    cr01_idle_stop();
    is_deeply(cr01_order($mac), [ "playmode:$mac:stop", "stopHelper:$mac" ],
        '96 CR-01 a: the call-order log reads playmode(stop) BEFORE stopHelper');
    is(registered($mac), 0, '96 CR-01 a: the daemon is stopped');
    ok($c->isStopped, '96 CR-01 a: the owner is stopped in LMS afterwards');
    my $rec = $c->pluginData('lazyResume');
    is(ref $rec, 'HASH', '96 CR-01 a: pluginData lazyResume holds a record');
    is($rec->{index}, 3, '96 CR-01 a: ... with the queue index');
    is($rec->{pos}, 42.5, '96 CR-01 a: ... with the paused position (songTime)');
    is($rec->{url}, $CR_URL, '96 CR-01 a: ... with the url');
    is($rec->{at}, $T0 + $GRACE, '96 CR-01 a: ... with the stop time');

    # b: the LMS stop COMMAND is a no-op at power 0 - the model, and the poll sends none
    is(scalar(@EXEC_CALLS), 0, '96 CR-01 b: the idle stop sends no LMS stop command through the client');
    my $m = Test::Client->new('aa:96:01:00:00:02');
    $m->playBrowse; $m->pauseIt; $m->power(0); $PM_MODEL = 1;
    $m->execute(['stop']);
    ok($m->isPaused && !$m->isStopped, '96 CR-01 b model: an LMS stop command leaves a switched-off paused player paused');
    $m->power(1);
    $m->execute(['stop']);
    ok($m->isStopped, '96 CR-01 b model: ... but stops a switched-on one');
}
{
    # c: a switched-ON player on a non-SpotOn title, idle: the daemon stops, no LMS stop
    my $mac = 'aa:96:01:00:00:03';
    my $c = cr01_world($mac, url => 'file:///music/x.flac', power => 1);
    cr01_idle_stop();
    is(scalar(grep { /^playmode:/ } @CALL_ORDER), 0, '96 CR-01 c: a switched-on player on a non-SpotOn title gets no LMS stop');
    is(registered($mac), 0, '96 CR-01 c: ... its idle daemon still stops');
    ok(!$c->isStopped, '96 CR-01 c: ... and the player is left as it was');
    ok(!defined $c->pluginData('lazyResume'), '96 CR-01 c: ... nothing is remembered');
    is(scalar(grep { /lazy idle stop/ } @Slim::Utils::Log::WARNS), 0, '96 CR-01 c: ... and "nothing to do" logs no WARN');
}
for my $pw (0, 1) {
    # d: a STOPPED player (spoton title kept by LMS), switched off or on
    my $mac = 'aa:96:01:00:00:0' . (4 + $pw);
    my $c = cr01_world($mac, power => $pw, stopped => 1);
    cr01_idle_stop();
    is(scalar(grep { /^playmode:/ } @CALL_ORDER), 0, "96 CR-01 d: a stopped player (power $pw) gets no LMS stop");
    is(registered($mac), 0, "96 CR-01 d: ... its idle daemon stops (power $pw)");
    ok(!defined $c->pluginData('lazyResume'), "96 CR-01 d: ... nothing is remembered (power $pw)");
    is(scalar(grep { /lazy idle stop/ } @Slim::Utils::Log::WARNS), 0, "96 CR-01 d: ... and logs no WARN (power $pw)");
}
{
    # e: a switched-OFF player paused on a NON-SpotOn title is left alone
    my $mac = 'aa:96:01:00:00:06';
    my $c = cr01_world($mac, url => 'file:///music/y.flac', power => 0);
    cr01_idle_stop();
    is(scalar(grep { /^playmode:/ } @CALL_ORDER), 0, '96 CR-01 e: a switched-off player paused on a non-SpotOn title gets no LMS stop');
    ok($c->isPaused && !$c->isStopped, '96 CR-01 e: ... its non-SpotOn title stays paused');
    is(registered($mac), 0, '96 CR-01 e: ... its idle daemon still stops');
    is(scalar(grep { /lazy idle stop/ } @Slim::Utils::Log::WARNS), 0, '96 CR-01 e: ... and logs no WARN');
}
{
    # f: playmode dies - the daemon still stops, exactly one WARN
    my $mac = 'aa:96:01:00:00:07';
    my $c = cr01_world($mac);
    $PM_DIE = 1;
    cr01_idle_stop();
    is(registered($mac), 0, '96 CR-01 f: a dying client call does not keep the daemon');
    is(scalar(grep { $_ eq "stopHelper:$mac" } @CALL_ORDER), 1, '96 CR-01 f: stopHelper still ran, once');
    is(scalar(grep { /lazy idle stop/ } @Slim::Utils::Log::WARNS), 1, '96 CR-01 f: exactly one WARN names the lazy idle stop');
}
{
    # g: same url and index returns the position, once
    my $mac = 'aa:96:01:00:00:08';
    clear_world();
    my $c = Test::Client->new($mac);
    $c->pluginData(lazyResume => { index => 3, pos => 42.5, url => $CR_URL, at => $FAKE_NOW - 10 });
    my $song = Test::Song->new($CR_URL, 3);
    is(take($c, $song, $CR_URL), 42.5, '96 CR-01 g: the same url and index return the remembered position');
    is(take($c, $song, $CR_URL), undef, '96 CR-01 g: a second read returns nothing (consumed)');
}
{
    # h: url, index and TTL boundary each return nothing and consume
    my $mac = 'aa:96:01:00:00:09';
    clear_world();
    my $c = Test::Client->new($mac);
    ok(defined $TTL && $TTL == 7 * 86400, '96 CR-01 h setup: LAZY_RESUME_TTL_S is 7 days');
    $TTL //= 7 * 86400;
    my $mk = sub { return { index => 3, pos => 42.5, url => $CR_URL, at => $FAKE_NOW - 10, @_ } };
    $c->pluginData(lazyResume => $mk->());
    is(take($c, Test::Song->new($CR_URL, 3), 'spoton://track:6666666666666666666666'), undef, '96 CR-01 h: another url returns nothing');
    ok(!$c->pluginData('lazyResume'), '96 CR-01 h: ... and the record is consumed');
    $c->pluginData(lazyResume => $mk->());
    is(take($c, Test::Song->new($CR_URL, 4), $CR_URL), undef, '96 CR-01 h: another index returns nothing');
    ok(!$c->pluginData('lazyResume'), '96 CR-01 h: ... and the record is consumed');
    $c->pluginData(lazyResume => $mk->(at => $FAKE_NOW - $TTL));
    is(take($c, Test::Song->new($CR_URL, 3), $CR_URL), undef, '96 CR-01 h: an age equal to the TTL is expired');
    ok(!$c->pluginData('lazyResume'), '96 CR-01 h: ... and the record is consumed');
    $c->pluginData(lazyResume => $mk->(at => $FAKE_NOW - $TTL + 1));
    is(take($c, Test::Song->new($CR_URL, 3), $CR_URL), 42.5, '96 CR-01 h: an age one second below the TTL is valid');
}
{
    # i: index 0 is an index; a record without a position returns nothing
    my $mac = 'aa:96:01:00:00:0a';
    clear_world();
    my $c = Test::Client->new($mac);
    $c->pluginData(lazyResume => { index => 0, pos => 7, url => $CR_URL, at => $FAKE_NOW });
    is(take($c, Test::Song->new($CR_URL, 0), $CR_URL), 7, '96 CR-01 i: a record at index 0 matches a song at index 0');
    $c->pluginData(lazyResume => { index => 0, pos => undef, url => $CR_URL, at => $FAKE_NOW });
    is(take($c, Test::Song->new($CR_URL, 0), $CR_URL), undef, '96 CR-01 i: a record without a position returns nothing');
    ok(!$c->pluginData('lazyResume'), '96 CR-01 i: ... and is consumed');
    is(take($c, Test::Song->new($CR_URL, 0), $CR_URL), undef, '96 CR-01 i: no record, no answer');
}

# ============================================================
# 96.1-03 (96-05 IN-01, todo in01-lazy-stop-three-places): the LMS stop of a switched-off owner paused on a
# SpotOn title belongs to EVERY path that takes its daemon away, not only the 60 s idle stop. LAZYSTOP a: the
# lazy drop of a daemon that died while its owner was idle. LAZYSTOP b, c: the name change whose rebuild the
# lazy gate refuses (startHelper). One sub (_lazyIdleLmsStop) with the guards, three callers.
# ============================================================
{
    # a: the dead-daemon lazy drop stops the switched-off paused owner first, and keeps its place
    my $mac = 'aa:96:10:00:00:01';
    my $c = cr01_world($mac);
    helper_of($mac)->_proc->die;                  # dies on its own while the switched-off owner is paused and idle
    poll_at($T0);
    is(registered($mac), 0, '96.1 LAZYSTOP a setup: the dead lazy-idle helper is dropped by the poll');
    is_deeply(cr01_order($mac), [ "playmode:$mac:stop", "stopHelper:$mac" ],
        '96.1 LAZYSTOP a: the call-order log reads the LMS stop BEFORE stopHelper on the lazy drop path');
    ok($c->isStopped, '96.1 LAZYSTOP a: the owner is stopped in LMS afterwards');
    my $rec = $c->pluginData('lazyResume');
    is(ref $rec, 'HASH', '96.1 LAZYSTOP a: pluginData lazyResume holds a record');
    is($rec->{index}, 3,      '96.1 LAZYSTOP a: ... with the queue index read before the stop');
    is($rec->{pos}, 42.5,     '96.1 LAZYSTOP a: ... with the paused position read before the stop');
    is($rec->{url}, $CR_URL,  '96.1 LAZYSTOP a: ... with the url');
    is(take($c, Test::Song->new($CR_URL, 3), $CR_URL), 42.5, '96.1 LAZYSTOP a: ... and the next play resumes there');

    # a (switched on): the guards of the sub hold on this path too - the drop happens, no LMS stop
    my $mac2 = 'aa:96:10:00:00:02';
    my $c2 = cr01_world($mac2, url => 'file:///music/z.flac', power => 1);
    helper_of($mac2)->_proc->die;
    poll_at($T0);
    is(registered($mac2), 0, '96.1 LAZYSTOP a (switched on): the dead idle helper is dropped');
    is(scalar(grep { /^playmode:/ } @CALL_ORDER), 0, '96.1 LAZYSTOP a (switched on): a switched-on player gets no LMS stop');
    ok(!$c2->isStopped, '96.1 LAZYSTOP a (switched on): ... and is left as it was');
    ok(!defined $c2->pluginData('lazyResume'), '96.1 LAZYSTOP a (switched on): ... nothing is remembered');
}
{
    # b: a name change on an alive daemon of a switched-off paused lazy owner: startHelper stops the daemon for
    # the new name and the lazy gate refuses the rebuild - the LMS stop and the record belong to that path too
    my $mac = 'aa:96:10:00:00:03';
    my $c = cr01_world($mac);
    helper_of($mac)->name('a stale name');
    ($NEW_CALLS) = (0);
    my $r = $DM->startHelper($mac);
    is(registered($mac), 0, '96.1 LAZYSTOP b setup: the name change stopped the daemon and the lazy gate refused the rebuild');
    is($NEW_CALLS, 0, '96.1 LAZYSTOP b setup: ... no new daemon was constructed');
    is_deeply(cr01_order($mac), [ "playmode:$mac:stop", "stopHelper:$mac" ],
        '96.1 LAZYSTOP b: the call-order log reads the LMS stop BEFORE stopHelper on the name-change path');
    ok($c->isStopped, '96.1 LAZYSTOP b: the owner is stopped in LMS afterwards');
    my $rec = $c->pluginData('lazyResume');
    is(ref $rec, 'HASH', '96.1 LAZYSTOP b: pluginData lazyResume holds a record');
    is($rec->{index}, 3,     '96.1 LAZYSTOP b: ... with the queue index');
    is($rec->{pos}, 42.5,    '96.1 LAZYSTOP b: ... with the paused position');
    is($rec->{url}, $CR_URL, '96.1 LAZYSTOP b: ... with the url');
}
{
    # c: the same name change for a switched-ON player (busy: paused on a spoton title) is no lazy case: no LMS
    # stop, the daemon is rebuilt as today. An EAGER player (Connect on) never reaches the stop either.
    my $mac = 'aa:96:10:00:00:04';
    my $c = cr01_world($mac, power => 1);
    helper_of($mac)->name('a stale name');
    ($NEW_CALLS) = (0);
    $DM->startHelper($mac);
    is(scalar(grep { /^playmode:/ } @CALL_ORDER), 0, '96.1 LAZYSTOP c: a switched-on player gets no LMS stop on a name change');
    is($NEW_CALLS, 1, '96.1 LAZYSTOP c: ... and its daemon is rebuilt as today');
    is(registered($mac), 1, '96.1 LAZYSTOP c: ... which is registered');
    ok($c->isPaused && !$c->isStopped, '96.1 LAZYSTOP c: ... and the player is left as it was');
    ok(!defined $c->pluginData('lazyResume'), '96.1 LAZYSTOP c: ... nothing is remembered');

    my $mac2 = 'aa:96:10:00:00:05';
    my $c2 = cr01_world($mac2);
    connect_on($mac2);                                  # an eager player: Connect on, never lazy
    helper_of($mac2)->name('a stale name');
    ($NEW_CALLS) = (0);
    $DM->startHelper($mac2);
    is(scalar(grep { /^playmode:/ } @CALL_ORDER), 0, '96.1 LAZYSTOP c: an eager (Connect on) player gets no LMS stop on a name change');
    is($NEW_CALLS, 1, '96.1 LAZYSTOP c: ... and its daemon is rebuilt');
    ok($c2->isPaused && !$c2->isStopped, '96.1 LAZYSTOP c: ... the eager player is left as it was');
}
{
    # 96.1-08 WR-03 (Fable review): the LMS stop belongs to every path that takes the daemon of a switched-off paused
    # owner away - also the ones that end in the lazy gate of startHelper with a registered, NOT alive helper.
    # a: the sync rename shape - the sync subscription stopped the alive daemon (stopForSync marks it deliberately
    # stopped, the 5 s poll skips it), initHelpers then runs startHelper, which has no name-change block left to run
    my $mac = 'aa:96:12:00:00:01';
    my $c = cr01_world($mac);
    my $h = helper_of($mac);
    $h->_stoppedDeliberately(1);
    $h->_proc->die;
    ($NEW_CALLS) = (0);
    $DM->startHelper($mac);
    is(registered($mac), 0, '96.1-08 WR-03 a setup: the lazy gate dropped the stopped daemon and built no new one');
    is($NEW_CALLS, 0, '96.1-08 WR-03 a setup: ... no new daemon was constructed');
    is_deeply(cr01_order($mac), [ "playmode:$mac:stop", "stopHelper:$mac" ],
        '96.1-08 WR-03 a: the call-order log reads the LMS stop BEFORE stopHelper in the lazy gate (sync rename shape)');
    ok($c->isStopped, '96.1-08 WR-03 a: the owner is stopped in LMS afterwards');
    my $rec = $c->pluginData('lazyResume');
    is(ref $rec, 'HASH', '96.1-08 WR-03 a: pluginData lazyResume holds a record');
    is(ref $rec ? $rec->{pos} : undef, 42.5, '96.1-08 WR-03 a: ... with the paused position');
    is(take($c, Test::Song->new($CR_URL, 3), $CR_URL), 42.5, '96.1-08 WR-03 a: ... and the next play resumes there');
}
{
    # b: a crashed helper that a staggered start or the 60 s watchdog reaches before the 5 s poll does
    my $mac = 'aa:96:12:00:00:02';
    my $c = cr01_world($mac);
    helper_of($mac)->_proc->die;
    $DM->startHelper($mac);
    is_deeply(cr01_order($mac), [ "playmode:$mac:stop", "stopHelper:$mac" ],
        '96.1-08 WR-03 b: the LMS stop comes BEFORE stopHelper when startHelper reaches a crashed helper first');
    is(take($c, Test::Song->new($CR_URL, 3), $CR_URL), 42.5, '96.1-08 WR-03 b: ... and the next play resumes at the remembered position');
}
{
    # c: the binary switch of an idle lazy owner: stopHelper, then the rebuild the gate refuses
    my $mac = 'aa:96:12:00:00:03';
    my $c = cr01_world($mac);
    $DM->onSoloistBinaryReplaced({ version => '1.3.8.70' });
    $STREAM_ACTIVE = 0;
    $DM->_processPendingSwitches;
    is(registered($mac), 0, '96.1-08 WR-03 c setup: the binary switch stopped the idle daemon and the gate refused the rebuild');
    is_deeply(cr01_order($mac), [ "playmode:$mac:stop", "stopHelper:$mac" ],
        '96.1-08 WR-03 c: the LMS stop comes BEFORE the daemon stop on the binary switch');
    ok($c->isStopped, '96.1-08 WR-03 c: the owner is stopped in LMS afterwards');
    is(take($c, Test::Song->new($CR_URL, 3), $CR_URL), 42.5, '96.1-08 WR-03 c: ... and the next play resumes at the remembered position');
}
{
    # d: the guards hold on the new paths - a switched-on paused player is busy, the gate is not reached, nothing is stopped
    my $mac = 'aa:96:12:00:00:04';
    my $c = cr01_world($mac, power => 1);
    helper_of($mac)->_proc->die;
    $DM->startHelper($mac);
    is(scalar(grep { /^playmode:/ } @CALL_ORDER), 0, '96.1-08 WR-03 d: a switched-on player gets no LMS stop');
    ok($c->isPaused && !$c->isStopped, '96.1-08 WR-03 d: ... and is left as it was');
    ok(!defined $c->pluginData('lazyResume'), '96.1-08 WR-03 d: ... nothing is remembered');

    # e: a switched-off owner with no SpotOn title (nothing to remember) is dropped as before, no stop
    my $mac2 = 'aa:96:12:00:00:05';
    my $c2 = cr01_world($mac2, url => 'file:///music/z.flac');
    helper_of($mac2)->_proc->die;
    $DM->startHelper($mac2);
    is(scalar(grep { /^playmode:/ } @CALL_ORDER), 0, '96.1-08 WR-03 e: a non-SpotOn title gets no LMS stop in the lazy gate');
    is(registered($mac2), 0, '96.1-08 WR-03 e: ... the dead helper is dropped as before');
    ok(!defined $c2->pluginData('lazyResume'), '96.1-08 WR-03 e: ... nothing is remembered');
}

# ============================================================
# 96.1-08 RR1-WR-01 (Fable re-review 1): the sync rename takes the daemon away in the sync subscription itself
# (stopForSync); the lazy gate behind it only runs later, after initHelpers. A next-track request that LMS sends
# for the lost stream inside that window is parked on the dead helper, the helper counts as busy and the gate (with
# its LMS stop) is never reached. So the LMS stop has to come BEFORE stopForSync, in the subscription. The cells run
# the REAL subscription handler (DaemonManager->init subscribes it; the Request double below only records it).
# ============================================================
{
    package Slim::Control::Request;
    our @SUBSCRIPTIONS = ();
    sub subscribe   { push @SUBSCRIPTIONS, [ $_[0], $_[1] ]; }
    sub unsubscribe { }
}
{
    package Test::SyncRequest;
    sub new          { return bless { client => $_[1] }, $_[0]; }
    sub isNotCommand { return 0; }    # pretend it IS a ['sync'] command
    sub client       { return $_[0]->{client}; }
}
{
    no warnings 'redefine';
    my $origSfs = \&Plugins::SpotOn::Unified::SoloistDaemon::stopForSync;
    *Plugins::SpotOn::Unified::SoloistDaemon::stopForSync = sub { push @CALL_ORDER, 'stopForSync:' . $_[0]->mac; goto &$origSfs; };
}
sub sync_handler {
    $DM->init();
    my ($e) = grep { ref($_->[1]) eq 'ARRAY' && ($_->[1][0][0] // '') eq 'sync' } @Slim::Control::Request::SUBSCRIPTIONS;
    die "no sync subscription\n" unless $e;
    return $e->[0];
}
{
    # a: the subscription alone (nothing else between the daemon stop and the gate)
    my $mac = 'aa:96:13:00:00:01';
    my $c = cr01_world($mac);
    my $h = helper_of($mac);
    $h->name('a stale name');                     # the rename the sync change causes
    my $sub = sync_handler();
    (@CALL_ORDER, @EXEC_CALLS) = ();
    $sub->(Test::SyncRequest->new($c));
    is_deeply(cr01_order($mac), [ "playmode:$mac:stop", "stopForSync:$mac" ],
        '96.1-08 RR1-WR-01 a: the sync subscription stops the owner in LMS BEFORE stopForSync');
    ok($c->isStopped, '96.1-08 RR1-WR-01 a: the owner is stopped in LMS');
    my $rec = $c->pluginData('lazyResume');
    is(ref $rec, 'HASH', '96.1-08 RR1-WR-01 a: pluginData lazyResume holds a record');
    is(ref $rec ? $rec->{pos} : undef, 42.5, '96.1-08 RR1-WR-01 a: ... with the paused position');
}
{
    # b: the PROBE-B shape - a next-track request parks on the stopped, dead helper before the gate runs
    my $mac = 'aa:96:13:00:00:02';
    my $c = cr01_world($mac);
    helper_of($mac)->name('a stale name');
    my $sub = sync_handler();
    (@CALL_ORDER, @EXEC_CALLS) = ();
    $sub->(Test::SyncRequest->new($c));
    helper_of($mac)->_proc->die;                  # the stopped process is gone
    my ($out, $oks, $errs) = role_get_next_track($mac, $CR_URL);
    is($out, 'ok', '96.1-08 RR1-WR-01 b setup: LMS asks for the next title and the role accepts it');
    $DM->startHelper($mac);                       # initHelpers 0.1 s later: busy helper, the gate is not reached
    my @o = @{ cr01_order($mac) };
    is($o[0], "playmode:$mac:stop", '96.1-08 RR1-WR-01 b: the LMS stop is the first thing that happened to the owner');
    is(scalar(grep { /^playmode:/ } @o), 1, '96.1-08 RR1-WR-01 b: ... and happened once');
    # RR2-IN-01: role_get_next_track calls the role directly and skips the take ProtocolHandler runs first, so this
    # only shows that the record the stop wrote is intact after the restart branch ran - not that a resume happens.
    my $rec = $c->pluginData('lazyResume');
    is(ref $rec eq 'HASH' ? $rec->{pos} : undef, 42.5, '96.1-08 RR1-WR-01 b: ... and the record written by the stop is intact after the restart branch ran');
}
{
    # c: guards - a switched-on owner and an eager player are left alone by the subscription
    my $mac = 'aa:96:13:00:00:03';
    my $c = cr01_world($mac, power => 1);
    helper_of($mac)->name('a stale name');
    my $sub = sync_handler();
    (@CALL_ORDER, @EXEC_CALLS) = ();
    $sub->(Test::SyncRequest->new($c));
    is(scalar(grep { /^playmode:/ } @CALL_ORDER), 0, '96.1-08 RR1-WR-01 c: a switched-on owner gets no LMS stop from the subscription');
    ok($c->isPaused && !$c->isStopped, '96.1-08 RR1-WR-01 c: ... and is left as it was');
    my $mac2 = 'aa:96:13:00:00:04';
    my $c2 = cr01_world($mac2);
    connect_on($mac2);
    helper_of($mac2)->name('a stale name');
    $sub->(Test::SyncRequest->new($c2));
    is(scalar(grep { /^playmode:/ } @CALL_ORDER), 0, '96.1-08 RR1-WR-01 c: an eager (Connect on) player gets no LMS stop either');
}

# ============================================================
# 96.1-08 RR2-WR-01 (Fable re-review 2): the subscription walks the request's client, its master and every slave.
# For a slave _lazyOwner/_lazyApplies resolve to the MASTER, so an LMS stop called for the slave's pass would stop the
# master (the whole group), while the daemon taken away two lines later is the slave's. The LMS stop belongs to the
# pass of the player that owns the renamed helper.
# ============================================================
sub rr2_group {
    my ($mac, $macA) = @_;
    my $c = cr01_world($mac);                     # lazy master M, paused on a SpotOn title, switched off, helper alive
    $c->{synced} = 1;
    my $a = Test::Client->new($macA, synced => 1, slave => 1, mstr => $c);
    connect_on($macA);                            # an eager slave: its own pref is on, the master's is off
    $DM->startHelper($macA, { demand => 1 });
    return ($c, $a);
}
{
    # a: the slave's helper is renamed through the sync change, the master keeps its name
    my ($mac, $macA) = ('aa:96:14:00:00:01', 'aa:96:14:00:00:02');
    my ($c, $a) = rr2_group($mac, $macA);
    is(registered($macA), 1, '96.1-08 RR2-WR-01 a setup: the slave has a daemon');
    helper_of($mac)->name($DM->deviceNameForClient($c));    # the master keeps its name
    helper_of($macA)->name('a stale name');                 # the slave is renamed
    my $sub = sync_handler();
    (@CALL_ORDER, @EXEC_CALLS) = ();
    $sub->(Test::SyncRequest->new($a));
    is(scalar(grep { /^playmode:/ } @CALL_ORDER), 0, '96.1-08 RR2-WR-01 a: no LMS stop for a renamed SLAVE (it would stop the master)');
    ok($c->isPaused && !$c->isStopped, '96.1-08 RR2-WR-01 a: ... the master keeps playing state as it was');
    ok(!defined $c->pluginData('lazyResume'), '96.1-08 RR2-WR-01 a: ... and no record is written on the master');
    is(registered($mac), 1, '96.1-08 RR2-WR-01 a: ... the master\'s own daemon is untouched');
    is_deeply([ grep { /^stopForSync:/ } @CALL_ORDER ], [ "stopForSync:$macA" ], '96.1-08 RR2-WR-01 a: ... only the slave\'s daemon was taken away');
}
{
    # b: the positive half - the master itself is renamed (and the slave with it): the stop is for the master's pass
    my ($mac, $macA) = ('aa:96:14:00:00:03', 'aa:96:14:00:00:04');
    my ($c, $a) = rr2_group($mac, $macA);
    helper_of($mac)->name('a stale name');
    helper_of($macA)->name('a stale name');
    my $sub = sync_handler();
    (@CALL_ORDER, @EXEC_CALLS) = ();
    $sub->(Test::SyncRequest->new($c));
    is_deeply([ grep { /^(playmode|stopForSync):/ } @CALL_ORDER ], [ "playmode:$mac:stop", "stopForSync:$mac", "stopForSync:$macA" ],
        '96.1-08 RR2-WR-01 b: the renamed master is stopped in LMS before its own daemon; the slave is not stopped in LMS');
    ok($c->isStopped, '96.1-08 RR2-WR-01 b: the master is stopped in LMS');
    is(ref($c->pluginData('lazyResume')) eq 'HASH' ? $c->pluginData('lazyResume')->{pos} : undef, 42.5,
        '96.1-08 RR2-WR-01 b: ... and its place is remembered');
}

# ============================================================
# 96.1-03 (96-REVIEW IN-01): the lazy resume record that takeLazyResume applied is put back when the demand start for
# that title fails, wherever the request is when it fails. The demand start is queuePendingTrackRequest -> startHelper
# (demand) -> a SYNCHRONOUS hand-off to SoloistDaemon::deferTrackRequest, so every failure below happens after the
# request left the package store: the daemon's 20 s timer, the daemon teardown, a supersession. The cells drive the
# REAL demand start; the callbacks of the request travel unchanged through every level.
# ============================================================
sub rr_world {
    my ($mac) = @_;
    my $c = cr01_world($mac);
    cr01_idle_stop();                                   # the daemon is gone, the record is written
    my $taken = take($c, Test::Song->new($CR_URL, 3), $CR_URL);
    return ($c, $taken);
}
sub rr_demand {
    my ($mac, %o) = @_;
    my (@oks, @errs);
    my $inner = $o{errorCb};
    @DEFER_CALLS = ();
    $DM->queuePendingTrackRequest($mac, $o{uri} // $CR_URL, 42500,
        { successCb => sub { push @oks, [@_] }, errorCb => sub { push @errs, [@_]; $inner->(@_) if $inner } },
        sub { Time::HiRes::time() + 20 });
    return (\@oks, \@errs);
}
sub rr_handed_off {
    my ($mac, $label) = @_;
    is(scalar(@DEFER_CALLS), 1, "$label setup: the demand start handed the request to the daemon at once");
    my $h = helper_of($mac);
    ok($h && $h->_pendingTrackRequest, "$label setup: ... the daemon carries the request");
    is(timers_of('_pendingTrackRequestTimeout'), 0, "$label setup: ... the package store holds nothing (no outer timer)");
    return $h;
}
{
    # a: the daemon's 20 s timer fires
    my $mac = 'aa:96:11:00:00:01';
    my ($c, $taken) = rr_world($mac);
    is($taken, 42.5, '96.1 RESUME-REARM a setup: the take applied the record');
    my ($oks, $errs) = rr_demand($mac);
    my $h = rr_handed_off($mac, '96.1 RESUME-REARM a');
    Plugins::SpotOn::Unified::SoloistDaemon::_pendingTrackTimeout($h);
    is_deeply($errs->[0], [ 'PROBLEM_OPENING', 'Soloist daemon not ready' ], '96.1 RESUME-REARM a: the errorCb gets the daemon timeout');
    my $rec = $c->pluginData('lazyResume');
    is(ref $rec, 'HASH', '96.1 RESUME-REARM a: the owner holds a record again');
    my %r = ref $rec eq 'HASH' ? %$rec : ();
    is($r{index}, 3,            '96.1 RESUME-REARM a: ... with the original index');
    is($r{pos}, 42.5,           '96.1 RESUME-REARM a: ... the original position');
    is($r{url}, $CR_URL,        '96.1 RESUME-REARM a: ... the original url');
    is($r{at}, $T0 + $GRACE,    '96.1 RESUME-REARM a: ... and the original stop time (the 7-day age keeps counting)');
    is(take($c, Test::Song->new($CR_URL, 3), $CR_URL), 42.5, '96.1 RESUME-REARM a: going back to the title resumes it');
}
{
    # b: the daemon is torn down during the start
    my $mac = 'aa:96:11:00:00:02';
    my ($c, $taken) = rr_world($mac);
    is($taken, 42.5, '96.1 RESUME-REARM b setup: the take applied the record');
    my ($oks, $errs) = rr_demand($mac);
    my $h = rr_handed_off($mac, '96.1 RESUME-REARM b');
    $h->_shutdownExistingControl;
    is_deeply($errs->[0], [ 'PROBLEM_OPENING', 'Soloist daemon shut down' ], '96.1 RESUME-REARM b: the errorCb gets the teardown');
    my $rec = $c->pluginData('lazyResume');
    is(ref $rec ? $rec->{index} : undef, 3,     '96.1 RESUME-REARM b: the owner holds the record again (index)');
    is(ref $rec ? $rec->{pos} : undef, 42.5,    '96.1 RESUME-REARM b: ... (position)');
    is(take($c, Test::Song->new($CR_URL, 3), $CR_URL), 42.5, '96.1 RESUME-REARM b: going back to the title resumes it');
}
{
    # c: superseded by a second request on the daemon: nothing is re-armed, not for the second one either
    my $mac = 'aa:96:11:00:00:03';
    my ($c, $taken) = rr_world($mac);
    is($taken, 42.5, '96.1 RESUME-REARM c setup: the take applied the record');
    my ($oks, $errs) = rr_demand($mac);
    my $h = rr_handed_off($mac, '96.1 RESUME-REARM c');
    my @errs2;
    $h->deferTrackRequest('spoton://track:7777777777777777777777', 0, { successCb => sub { }, errorCb => sub { push @errs2, [@_] } });
    is_deeply($errs->[0], [ 'PROBLEM_OPENING', 'superseded' ], '96.1 RESUME-REARM c: the first errorCb fires with superseded');
    ok(!$c->pluginData('lazyResume'), '96.1 RESUME-REARM c: ... and nothing is re-armed');
    Plugins::SpotOn::Unified::SoloistDaemon::_pendingTrackTimeout($h);
    is_deeply($errs2[0], [ 'PROBLEM_OPENING', 'Soloist daemon not ready' ], '96.1 RESUME-REARM c: the second request times out');
    ok(!$c->pluginData('lazyResume'), '96.1 RESUME-REARM c: ... and re-arms nothing either (it carried no record)');
}
{
    # d: the take applied the record of $CR_URL, but the queued request names another title
    my $mac = 'aa:96:11:00:00:04';
    my ($c, $taken) = rr_world($mac);
    is($taken, 42.5, '96.1 RESUME-REARM d setup: the take applied the record');
    my ($oks, $errs) = rr_demand($mac, uri => 'spoton://track:6666666666666666666666');
    my $h = rr_handed_off($mac, '96.1 RESUME-REARM d');
    Plugins::SpotOn::Unified::SoloistDaemon::_pendingTrackTimeout($h);
    is($errs->[0][1], 'Soloist daemon not ready', '96.1 RESUME-REARM d: the other title times out');
    ok(!$c->pluginData('lazyResume'), '96.1 RESUME-REARM d: ... and re-arms nothing (a stale offset must never shift another title)');
}
{
    # e: a newer record stays as written; a request whose successCb fired re-arms nothing on a later errorCb
    my $mac = 'aa:96:11:00:00:05';
    my ($c, $taken) = rr_world($mac);
    is($taken, 42.5, '96.1 RESUME-REARM e setup: the take applied the record');
    my ($oks, $errs) = rr_demand($mac);
    my $h = rr_handed_off($mac, '96.1 RESUME-REARM e');
    my $newer = { index => 9, pos => 5, url => 'spoton://track:8888888888888888888888', upd => undef, at => $T0 + 2 * $GRACE };
    $c->pluginData(lazyResume => { %$newer });
    Plugins::SpotOn::Unified::SoloistDaemon::_pendingTrackTimeout($h);
    is_deeply($c->pluginData('lazyResume'), $newer, '96.1 RESUME-REARM e: a newer record written meanwhile stays exactly as written');

    my $mac2 = 'aa:96:11:00:00:06';
    my ($c2, $taken2) = rr_world($mac2);
    is($taken2, 42.5, '96.1 RESUME-REARM e setup: the second take applied the record');
    my ($oks2, $errs2) = rr_demand($mac2);
    my $h2 = rr_handed_off($mac2, '96.1 RESUME-REARM e (success)');
    my $opts = $h2->_pendingTrackRequest->{opts};
    $opts->{successCb}->('ok');
    $opts->{errorCb}->('PROBLEM_OPENING', 'a later double fire');
    is(scalar(@$oks2), 1, '96.1 RESUME-REARM e: the success reached the original successCb');
    ok(!$c2->pluginData('lazyResume'), '96.1 RESUME-REARM e: an errorCb after the success re-arms nothing');
}
{
    # f: LMS asks for the NEXT title inside the errorCb (StreamingController _nextTrackError -> _NextIfMore ->
    # _getNextTrack): that take must not consume the re-armed record, so the re-arm runs AFTER the errorCb returned
    my $mac = 'aa:96:11:00:00:07';
    my ($c, $taken) = rr_world($mac);
    is($taken, 42.5, '96.1 RESUME-REARM f setup: the take applied the record');
    my $NEXT = 'spoton://track:6666666666666666666666';
    my $innerTake;
    my ($oks, $errs) = rr_demand($mac, errorCb => sub { $innerTake = take($c, Test::Song->new($NEXT, 4), $NEXT); });
    my $h = rr_handed_off($mac, '96.1 RESUME-REARM f');
    Plugins::SpotOn::Unified::SoloistDaemon::_pendingTrackTimeout($h);
    is(scalar(@$errs), 1, '96.1 RESUME-REARM f: the errorCb ran (and asked for the next title)');
    is($innerTake, undef, '96.1 RESUME-REARM f: ... the next title takes no offset');
    my $rec = $c->pluginData('lazyResume');
    is(ref $rec ? $rec->{url} : undef, $CR_URL, '96.1 RESUME-REARM f: the owner holds the record again after the callback');
    is(take($c, Test::Song->new($CR_URL, 3), $CR_URL), 42.5, '96.1 RESUME-REARM f: going back to the title right away resumes it');
}
{
    # 96.4 D-09 (96-REVIEW WR-02): Soloist Control releases a deferred request with the reasons `stopped` (an LMS stop
    # during the deferred login) and `player switched off` (the player was off at the login). The queue keeps its place,
    # so the lazy resume record must be re-armed for both; `superseded` is the only reason that is not. Pinned here
    # without a DaemonManager change: its wrapped errorCb (_lazyResumeWrapCbs) decides by reason alone.
    for my $case ([ 'stopped', 'a', 1 ], [ 'player switched off', 'b', 1 ], [ 'superseded', 'c', 0 ]) {
        my ($reason, $n, $rearm) = @$case;
        my $mac = 'aa:96:11:00:09:0' . ($n eq 'a' ? 1 : $n eq 'b' ? 2 : 3);
        my ($c, $taken) = rr_world($mac);
        is($taken, 42.5, "96.4 D-09 $n setup: the take applied the record");
        my ($oks, $errs) = rr_demand($mac);
        my $h = rr_handed_off($mac, "96.4 D-09 $n");
        $h->_pendingTrackRequest->{opts}->{errorCb}->('PROBLEM_OPENING', $reason);
        is_deeply($errs->[0], [ 'PROBLEM_OPENING', $reason ], "96.4 D-09 $n: the original errorCb got the reason '$reason' unchanged");
        my $rec = $c->pluginData('lazyResume');
        if ($rearm) {
            is(ref $rec, 'HASH', "96.4 D-09 $n: '$reason' re-arms - the owner holds the record again");
            is(ref $rec eq 'HASH' ? $rec->{pos} : undef, 42.5, "96.4 D-09 $n: ... with the original position");
            is(take($c, Test::Song->new($CR_URL, 3), $CR_URL), 42.5, "96.4 D-09 $n: going back to the title resumes it");
        }
        else {
            ok(!$rec, "96.4 D-09 $n: '$reason' re-arms nothing");
        }
    }
}
{
    # 96.4-09 WR-01 (Fable review): an LMS stop in the first seconds of a cold start finds the title request still
    # waiting in the daemon store (before Control exists). Control's own release (leaveBrowse) never sees it, so the
    # login that follows started the play. DaemonManager->releaseTrackRequestOnStop releases it at both earlier levels
    # with the reason `stopped`, through the same errorCb path (so the lazy resume record is re-armed, D-09).
    ok($DM->can('releaseTrackRequestOnStop'), '96.4-09 WR-01: DaemonManager has releaseTrackRequestOnStop');
    my $mac = 'aa:96:11:00:0a:01';
    my ($c, $taken) = rr_world($mac);
    is($taken, 42.5, '96.4-09 WR-01 daemon level setup: the take applied the record');
    my ($oks, $errs) = rr_demand($mac);
    my $h = rr_handed_off($mac, '96.4-09 WR-01 daemon level');
    is(scalar(grep { $_->[2] == \&Plugins::SpotOn::Unified::SoloistDaemon::_pendingTrackTimeout } @Slim::Utils::Timers::TIMERS), 1,
        '96.4-09 WR-01 daemon level setup: the daemon TTL timer is armed');
    eval { $DM->releaseTrackRequestOnStop($mac); 1 };
    is_deeply($errs, [ [ 'PROBLEM_OPENING', 'stopped' ] ], "96.4-09 WR-01 daemon level: the stop fired the errorCb once with the reason 'stopped'");
    ok(!$h->_pendingTrackRequest, '96.4-09 WR-01 daemon level: the daemon holds no request any more (the login replays nothing)');
    my $dcb = \&Plugins::SpotOn::Unified::SoloistDaemon::_pendingTrackTimeout;
    is(scalar(grep { $_->[2] == $dcb } @Slim::Utils::Timers::TIMERS), 0, '96.4-09 WR-01 daemon level: the daemon TTL timer is gone');
    my $rec = $c->pluginData('lazyResume');
    is(ref $rec, 'HASH', '96.4-09 WR-01 daemon level: the lazy resume record is re-armed (D-09)');
    eval { $DM->releaseTrackRequestOnStop($mac); 1 };
    is(scalar(@$errs), 1, '96.4-09 WR-01 daemon level: a second stop releases nothing more');
}
{
    # the package-level store (before any daemon object exists)
    clear_world();
    my $mac = 'aa:96:11:00:0a:02';
    Test::Client->new($mac);
    connect_on($mac);
    my $errs = demand_request($mac);
    is(timers_of('_pendingTrackRequestTimeout'), 1, '96.4-09 WR-01 package level setup: the request waits in the package store with its timer');
    eval { $DM->releaseTrackRequestOnStop($mac); 1 };
    is_deeply($errs, [ [ 'PROBLEM_OPENING', 'stopped' ] ], "96.4-09 WR-01 package level: the stop fired the errorCb once with the reason 'stopped'");
    is(timers_of('_pendingTrackRequestTimeout'), 0, '96.4-09 WR-01 package level: the outer timer is gone');
    eval { $DM->releaseTrackRequestOnStop($mac); 1 };
    is(scalar(@$errs), 1, '96.4-09 WR-01 package level: a second stop releases nothing more');
    # a player with nothing waiting: no effect, no die
    ok(eval { $DM->releaseTrackRequestOnStop('aa:96:11:00:0a:03'); 1 }, '96.4-09 WR-01: a stop for a player with no request and no daemon is a no-op');
}
{
    # 96.1-08 WR-02 (Fable review): while the demand start is open the owner's lazyResume is 0 and the record lives only
    # in the wrapped errorCb. A metadata refetch that finishes meanwhile writes LMS's playlist stamp
    # (bumpPlaylistUpdateTime); the record in flight must follow it like the one on the owner (96 RV-RR1-WR-02), or the
    # re-armed record fails the `playlist` test of the next take.
    my $mac = 'aa:96:11:00:00:08';
    my $c = cr01_world($mac);
    $c->{upd} = 1000.25;
    cr01_idle_stop();
    my $taken = take($c, Test::Song->new($CR_URL, 3), $CR_URL);
    is($taken, 42.5, '96.1-08 WR-02 a setup: the take applied the record (the stamp still matches)');
    my ($oks, $errs) = rr_demand($mac);
    my $h = rr_handed_off($mac, '96.1-08 WR-02 a');
    $DM->bumpPlaylistUpdateTime($c);
    ok(defined $c->{upd} && $c->{upd} != 1000.25, '96.1-08 WR-02 a setup: the refetch moved the stamp during the demand start');
    Plugins::SpotOn::Unified::SoloistDaemon::_pendingTrackTimeout($h);
    is(scalar(@$errs), 1, '96.1-08 WR-02 a setup: the demand start timed out');
    my $rec = $c->pluginData('lazyResume');
    is(ref $rec ? $rec->{upd} : undef, $c->{upd}, '96.1-08 WR-02 a: the re-armed record carries the stamp the refetch wrote');
    is(take($c, Test::Song->new($CR_URL, 3), $CR_URL), 42.5, '96.1-08 WR-02 a: going back to the title still resumes it');
    ok(!$c->pluginData('lazyResumeInFlight'), '96.1-08 WR-02 a: nothing stays in flight after the request settled');
}
{
    # b: the same for a request that succeeds - the record is gone for good, a later stamp write finds nothing in flight
    my $mac = 'aa:96:11:00:00:09';
    my $c = cr01_world($mac);
    $c->{upd} = 1000.25;
    cr01_idle_stop();
    is(take($c, Test::Song->new($CR_URL, 3), $CR_URL), 42.5, '96.1-08 WR-02 b setup: the take applied the record');
    my ($oks, $errs) = rr_demand($mac);
    my $h = rr_handed_off($mac, '96.1-08 WR-02 b');
    $h->_pendingTrackRequest->{opts}{successCb}->('ok');
    ok(!$c->pluginData('lazyResumeInFlight'), '96.1-08 WR-02 b: nothing stays in flight after the success');
    $DM->bumpPlaylistUpdateTime($c);
    ok(!$c->pluginData('lazyResume'), '96.1-08 WR-02 b: a later stamp write creates no record');
}
{
    # c: the stamp rule is the one of the record on the owner - an in-flight record that was already stale stays stale
    my $mac = 'aa:96:11:00:00:0a';
    my $c = cr01_world($mac);
    $c->{upd} = 1000.25;
    cr01_idle_stop();
    is(take($c, Test::Song->new($CR_URL, 3), $CR_URL), 42.5, '96.1-08 WR-02 c setup: the take applied the record');
    my ($oks, $errs) = rr_demand($mac);
    my $h = rr_handed_off($mac, '96.1-08 WR-02 c');
    $c->{upd} = 2000.5;    # the queue was rebuilt while the demand start is open
    $DM->bumpPlaylistUpdateTime($c);
    Plugins::SpotOn::Unified::SoloistDaemon::_pendingTrackTimeout($h);
    is(take($c, Test::Song->new($CR_URL, 3), $CR_URL), undef, '96.1-08 WR-02 c: a record that was stale in flight is not revived by a stamp write');
}

# ============================================================
# 96-01 (CONN-01, #203 WR-01, D-06): after the idle stop of a switched-off owner no demand start follows.
# The test models LMS's reaction to a stream end: a STOPPED controller gets no next-track request, a
# paused one does (role_get_next_track = getNextTrack -> queuePendingTrackRequest). Mutant M2 (no LMS
# stop) leaves the owner paused: the modelled request demand-starts a daemon for a switched-off player.
# 96 RV-IN-07 (96-05 review): the LMS half of this cell is a MODEL - the loop itself decides that a stopped
# controller asks for nothing (`unless $c->isStopped`), so the cell proves the stop is sent and the daemon
# stays away, not LMS's reaction. The chain record -> seekdata -> Control -> onStream twin is covered by the
# 96 RV-WR-01 cells in t/soloist/44 (real Control, the real LMS call order); a master change between stop and
# read (a sync group) is covered nowhere, see todo 2026-12-05-96-wr06-sync-group-lazy-resume.md.
# ============================================================
{
    my $mac = 'aa:96:01:00:00:0b';
    my $c = cr01_world($mac);
    cr01_idle_stop();
    is(registered($mac), 0, '96 WR-01 a setup: the idle stop removed the daemon');
    @START_CALLS = ();
    for my $t (1 .. 6) {
        role_get_next_track($mac, $CR_URL) unless $c->isStopped;
        poll_at($T0 + $GRACE + 5 * $t);
    }
    is(scalar(grep { $_->[1]{demand} } @START_CALLS), 0, '96 WR-01 a (model: a stopped controller asks for nothing): no demand start for the switched-off owner over further polls');
    is(registered($mac), 0, '96 WR-01 a: ... and no daemon is registered for it');
    is($c->power, 0, '96 WR-01 a: ... the owner is still switched off');
}

# ============================================================
# 96-01 (CONN-01, #203 WR-02, D-06): a paired player WITHOUT login is not dropped lazily. The real
# _soloistHealthTick stops its no_login daemon and counts the streak; _lazyApplies reads the streak, so
# the dead helper takes the COUNTED path (restart, the user can pair again) instead of the lazy drop. A
# lazy drop for another reason names the health reason in its WARN and clears it.
# ============================================================
{
    package Test::FakeCtl;
    sub new      { return bless { obs => $_[1] }, $_[0]; }
    sub observed { return $_[0]->{obs}; }
}
{
    my $mac = 'aa:96:02:00:00:01';
    clear_world();
    my $c = Test::Client->new($mac);
    connect_off($mac);
    my $h = $DM->startHelper($mac, { demand => 1 });
    $h->_startTimes([ Time::HiRes::time() - 100 ]);        # up for 100 s, never logged in (no Control)
    is($DM->_lazyApplies($c), 1, '96 WR-02 a setup: a paired Connect-off player is lazy');
    $REAL_HEALTH_TICK->($DM, $h, $FAKE_NOW);
    my $hs = $DM->soloistHealthFor($mac);
    is($hs ? $hs->{no_login_streak} : undef, 1, '96 WR-02 a: the real health tick stopped the daemon for no_login and counted the streak');
    is($h->_healthStopReason, 'no_login', '96 WR-02 a setup: ... and marked the reason on the helper');
    is($DM->_lazyApplies($c), 0, '96 WR-02 a: _lazyApplies answers 0 while the no_login streak is above 0');

    # b: the dead helper takes the counted path
    @Slim::Utils::Log::WARNS = ();
    @START_CALLS = ();
    poll_at($T0);
    is(scalar(grep { /exited while its player was idle/ } @Slim::Utils::Log::WARNS), 0, '96 WR-02 b: the dead helper is NOT dropped by the lazy branch');
    my $cs = $DM->crashStateSnapshot($mac);
    is($cs ? $cs->{count} : undef, 1, '96 WR-02 b: it takes the counted path (crash state count 1)');
    is(scalar(grep { $_->[1]{crash_restart} } @START_CALLS), 1, '96 WR-02 b: ... and is restarted so the player can be paired again');

    # the login resets the streak and the player is lazy again
    my $h2 = helper_of($mac);
    ok($h2, '96 WR-02 a setup: the restarted helper is registered');
    if ($h2) {
        $h2->_control(Test::FakeCtl->new({ logged_in => 1 }));
        $REAL_HEALTH_TICK->($DM, $h2, $FAKE_NOW);
    }
    is(($DM->soloistHealthFor($mac) || {})->{no_login_streak}, 0, '96 WR-02 a: a login resets the streak');
    is($DM->_lazyApplies($c), 1, '96 WR-02 a: _lazyApplies answers 1 again after the login reset');
}
{
    # c: a lazy drop names the health reason and clears it
    my $mac = 'aa:96:02:00:00:02';
    clear_world();
    Test::Client->new($mac);
    connect_off($mac);
    my $h = $DM->startHelper($mac, { demand => 1 });
    $h->_healthStopReason('no_answer');
    $h->_proc->die;
    @Slim::Utils::Log::WARNS = ();
    poll_at($T0);
    my @w = grep { /\Q$mac\E/ && /exited while its player was idle/ } @Slim::Utils::Log::WARNS;
    is(scalar(@w), 1, '96 WR-02 c: the lazy drop logs its WARN');
    like($w[0] // '', qr/\(health stop: no_answer\)/, '96 WR-02 c: ... which carries the health reason');
    is($h->_healthStopReason, undef, '96 WR-02 c: ... and the reason is cleared afterwards');

    my $mac2 = 'aa:96:02:00:00:03';
    Test::Client->new($mac2);
    connect_off($mac2);
    my $h3 = $DM->startHelper($mac2, { demand => 1 });
    $h3->_proc->die;
    @Slim::Utils::Log::WARNS = ();
    poll_at($T0);
    my @w2 = grep { /\Q$mac2\E/ && /exited while its player was idle/ } @Slim::Utils::Log::WARNS;
    is(scalar(@w2), 1, '96 WR-02 c: a drop without a reason logs its WARN');
    unlike($w2[0] // '', qr/health stop/, '96 WR-02 c: ... without a health reason text (today\'s wording)');
}

# ============================================================
# 96 RV (96-05 review): WR-02 the record carries LMS's playlist content stamp, WR-03 the no_login mark has
# a fresh grace at the login and survives networkRecovered, IN-03 no record without the stop, IN-05 no
# resume below the position tolerance. The LMS half of every cell is the model of the doubles above.
# ============================================================
{
    # WR-02 a-c: the stamp
    my $mac = 'aa:96:05:00:00:01';
    my $c = cr01_world($mac);
    $c->{upd} = 1000.25;
    cr01_idle_stop();
    my $rec = $c->pluginData('lazyResume');
    is(ref $rec ? $rec->{upd} : undef, 1000.25, '96 RV-WR-02 a: the record carries the owner\'s playlist update time');
    $c->{upd} = 2000.5;    # `playlist play` / `loadtracks` of the same title at the same index
    is(take($c, Test::Song->new($CR_URL, 3), $CR_URL), undef, '96 RV-WR-02 b: a rebuilt queue (new update time) takes no offset');
    ok(!$c->pluginData('lazyResume'), '96 RV-WR-02 b: ... and the record is consumed');

    my $mac2 = 'aa:96:05:00:00:02';
    my $c2 = cr01_world($mac2);
    $c2->{upd} = 1000.25;
    cr01_idle_stop();
    is(take($c2, Test::Song->new($CR_URL, 3), $CR_URL), 42.5, '96 RV-WR-02 c: the stopped queue (same update time, `playlist jump` does not change it) resumes');
}
{
    # 96 RV-RR1-WR-02 (96-05 re-review RR1): the plugin writes LMS's playlist stamp itself after every metadata refetch (ProtocolHandler
    # _storeRefetchedMeta, Connect.pm) - a refetch for ANY queue entry that a status query lists. The stamp is the content test of the record, so
    # the plugin's own write must not read as a content change: the record follows the stamp when it carried exactly the old value.
    my $can = $DM->can('bumpPlaylistUpdateTime') ? 1 : 0;
    ok($can, '96 RV-RR1-WR-02 a: DaemonManager owns the plugin-side stamp write (bumpPlaylistUpdateTime)');
    my $bump = sub { my ($cl) = @_; return $can ? eval { $DM->bumpPlaylistUpdateTime($cl); 1 } : 0; };
    my $mac = 'aa:96:05:00:00:21';
    my $c = cr01_world($mac);
    $c->{upd} = 1000.25;
    cr01_idle_stop();
    $bump->($c);
    ok(defined $c->{upd} && $c->{upd} != 1000.25, '96 RV-RR1-WR-02 b: the refetch moved the stamp (LMS pollers still see the change)');
    is(take($c, Test::Song->new($CR_URL, 3), $CR_URL), 42.5, '96 RV-RR1-WR-02 c: ... and the record still resumes (a refetch is no queue change)');

    my $mac2 = 'aa:96:05:00:00:22';
    my $c2 = cr01_world($mac2);
    $c2->{upd} = 1000.25;
    cr01_idle_stop();
    $bump->($c2);
    $c2->{upd} = 3000.5;    # a real change of the queue after the refetch
    is(take($c2, Test::Song->new($CR_URL, 3), $CR_URL), undef, '96 RV-RR1-WR-02 d: a queue change after the refetch still drops the record');

    my $mac3 = 'aa:96:05:00:00:23';
    my $c3 = cr01_world($mac3);
    $c3->{upd} = 1000.25;
    cr01_idle_stop();
    $c3->{upd} = 2000.5;    # the queue was rebuilt BEFORE the refetch: the record is stale and must not be revived by the bump
    $bump->($c3);
    is(take($c3, Test::Song->new($CR_URL, 3), $CR_URL), undef, '96 RV-RR1-WR-02 e: a record that was already stale is not revived by a later refetch');

    my $mac4 = 'aa:96:05:00:00:24';
    my $c4 = cr01_world($mac4);
    $c4->{upd} = 1000.25;
    ok($bump->($c4) || !$can, '96 RV-RR1-WR-02 f: without a record the stamp is just written');
    ok(!$c4->pluginData('lazyResume'), '96 RV-RR1-WR-02 f: ... and no record appears');
}
{
    # RV-RR1-WR-02 g: the two plugin-side writers call the one method (a direct write would move the stamp past the record again)
    my %src;
    for my $f (qw(ProtocolHandler.pm Connect.pm)) {
        local $/;
        open(my $fh, '<', "$project_dir/Plugins/SpotOn/$f") or die "open $f: $!";
        $src{$f} = <$fh>;
    }
    my ($ph) = $src{'ProtocolHandler.pm'} =~ /(^sub _storeRefetchedMeta\b.*?^\})/ms;
    my ($cn) = $src{'Connect.pm'} =~ /(^sub _fetchTrackMetadata\b.*?\n\}\n)/ms;
    like($ph // '', qr/DaemonManager->bumpPlaylistUpdateTime\(\$client\)/, '96 RV-RR1-WR-02 g: _storeRefetchedMeta writes the stamp through DaemonManager->bumpPlaylistUpdateTime');
    like($cn // '', qr/DaemonManager->bumpPlaylistUpdateTime\(\$client\)/, '96 RV-RR1-WR-02 g: Connect::_fetchTrackMetadata writes the stamp through DaemonManager->bumpPlaylistUpdateTime');
}
{
    # WR-02 d: a Connect history title is stopped, but no record is left behind for it
    my $mac = 'aa:96:05:00:00:03';
    my $c = cr01_world($mac, url => 'spoton://connect-abcdef');
    $c->pluginData(lazyResume => { index => 3, pos => 9, url => 'spoton://track:7777777777777777777777', at => $FAKE_NOW, upd => 1 });
    cr01_idle_stop();
    ok($c->isStopped, '96 RV-WR-02 d: the switched-off owner paused on a Connect title is stopped (it asks for nothing)');
    ok(!$c->pluginData('lazyResume'), '96 RV-WR-02 d: ... and no record (neither new nor an older one) survives for a title that cannot resume');
}
{
    # IN-03: no record without the stop
    my $mac = 'aa:96:05:00:00:04';
    my $c = cr01_world($mac);
    $PM_DIE = 1;
    cr01_idle_stop();
    ok(!$c->pluginData('lazyResume'), '96 RV-IN-03 a: a stop that dies leaves no record (the owner is still paused)');
}
{
    # IN-05 a: up to the tolerance a remembered position gives nothing (a seek twin to 0 is the S1 defect). RR2-IN-02: the bound is
    # Control's (a seek parks only ABOVE HIT_POSITION_TOLERANCE_MS, 1500 ms), so exactly 1.5 s is no resume either - the record
    # would be taken and its twin not absorbed (a second play of the uri). RR3-IN-01: Control sees the position in whole ms
    # (both senders truncate with int(pos * 1000)), so 1.5004 s reaches it as 1500 and parks nothing; the record tests that
    # same value, and the first position that resumes is 1.501 s.

    my $mac = 'aa:96:05:00:00:05';
    clear_world();
    my $c = Test::Client->new($mac);
    for my $pos (0, 0.4, 1.49, 1.5, 1.5004, 1.50099) {
        $c->pluginData(lazyResume => { index => 3, pos => $pos, url => $CR_URL, at => $FAKE_NOW });
        is(take($c, Test::Song->new($CR_URL, 3), $CR_URL), undef, "96 RV-IN-05 a: a position of $pos s resumes nothing");
        ok(!$c->pluginData('lazyResume'), "96 RV-IN-05 a: ... and the record ($pos s) is consumed");
    }
    $c->pluginData(lazyResume => { index => 3, pos => 1.501, url => $CR_URL, at => $FAKE_NOW });
    is(take($c, Test::Song->new($CR_URL, 3), $CR_URL), 1.501, '96 RV-IN-05 a: 1.501 s (1501 ms at Control) resumes');
}
{
    # WR-03 a: the login after a no_login stop gets a fresh grace
    my $mac = 'aa:96:05:00:00:06';
    clear_world();
    my $c = Test::Client->new($mac);
    connect_off($mac);
    my $h = $DM->startHelper($mac, { demand => 1 });
    $h->_startTimes([ Time::HiRes::time() - 100 ]);
    $REAL_HEALTH_TICK->($DM, $h, $FAKE_NOW);
    poll_at($T0);                       # the dead helper takes the counted restart
    my $h2 = helper_of($mac);
    ok($h2, '96 RV-WR-03 a setup: the restarted helper is registered');
    poll_at($T0 + 1);                   # alive and idle: the idle stamp is set
    $h2->_control(Test::FakeCtl->new({ logged_in => 1 }));
    $REAL_HEALTH_TICK->($DM, $h2, $FAKE_NOW);    # the user paired again: login
    is($DM->_lazyApplies($c), 1, '96 RV-WR-03 a setup: the player is lazy again after the login');
    poll_at($T0 + 1 + $GRACE + 1);      # the stamp predates the login by more than the grace
    is(registered($mac), 1, '96 RV-WR-03 a: the daemon is NOT stopped as idle right after the login (fresh grace)');
    poll_at($T0 + 1 + $GRACE + 1 + $GRACE + 1);
    is(registered($mac), 0, '96 RV-WR-03 a: ... it is stopped one full grace after the login');
}
{
    # WR-03 b: networkRecovered re-arms the restart budget but the player stays "no login"
    my $mac = 'aa:96:05:00:00:07';
    clear_world();
    my $c = Test::Client->new($mac);
    connect_off($mac);
    my $h = $DM->startHelper($mac, { demand => 1 });
    $h->_startTimes([ Time::HiRes::time() - 100 ]);
    $REAL_HEALTH_TICK->($DM, $h, $FAKE_NOW);
    is($DM->_lazyApplies($c), 0, '96 RV-WR-03 b setup: after the no_login stop the player is not lazy');
    $DM->networkRecovered;
    is($DM->_lazyApplies($c), 0, '96 RV-WR-03 b: networkRecovered does not make a player without login lazy again');
    @START_CALLS = ();
    poll_at($T0);
    is(scalar(grep { /exited while its player was idle/ } @Slim::Utils::Log::WARNS), 0, '96 RV-WR-03 b: ... so its dead daemon is not dropped as idle');
    is(scalar(grep { $_->[1]{crash_restart} } @START_CALLS), 1, '96 RV-WR-03 b: ... it is restarted so the app can pair it again');
}

# ============================================================
# 94 review fix WR-03: the idle stamp predates the pairing. An unpaired Connect-off player runs eagerly
# (it must be visible to be paired), sits idle for hours with an old stamp, and at pairedForMac 0 -> 1
# it turns lazy. The grace restarts at that edge: the freshly paired player is NOT stopped within 5 s
# (it would race the quality reconcile and the device the user just selected would vanish). Switching
# Connect OFF on a long-idle paired player keeps its immediate stop (D-03).
# ============================================================
{
    clear_world();
    my $mac = 'aa:94:93:00:00:01';
    Test::Client->new($mac);
    connect_off($mac);
    $PAIRED{$mac} = 0;
    ok($DM->startHelper($mac), 'WR-03 setup: an unpaired Connect-off player runs eagerly');
    run_polls($T0, $T0 + 3600);
    is(registered($mac), 1, 'WR-03 setup: still running after 1 h idle (unpaired)');

    $PAIRED{$mac} = 1;                                        # the user taps the player in the Spotify app
    my $t = $T0 + 3605;
    poll_at($t);
    is(registered($mac), 1, 'WR-03: the freshly paired player survives the first poll after pairing');
    poll_at($t + 5);
    poll_at($t + $GRACE - 5);
    is(registered($mac), 1, 'WR-03: ... and every poll inside the new grace');
    poll_at($t + $GRACE);
    is(registered($mac), 0, 'WR-03: ... and stops only after a full grace from the pairing');
}
{
    # the grace restarts at the pairing edge, not at every poll: a paired player that was already lazy keeps its clock
    clear_world();
    my $mac = 'aa:94:93:00:00:02';
    Test::Client->new($mac);
    connect_off($mac);
    $DM->startHelper($mac, { demand => 1 });
    poll_at($T0);
    poll_at($T0 + $GRACE - 5);
    poll_at($T0 + $GRACE);
    is(registered($mac), 0, 'WR-03 negative: an already-paired lazy daemon still stops one grace after its first idle poll');
}
{
    # the Connect toggle keeps its immediate stop (no pairing edge involved)
    clear_world();
    my $mac = 'aa:94:93:00:00:03';
    Test::Client->new($mac);
    connect_on($mac);
    $DM->startHelper($mac);
    run_polls($T0, $T0 + 2 * $GRACE);
    connect_off($mac);
    poll_at($T0 + 2 * $GRACE + 5);
    is(registered($mac), 0, 'WR-03 negative: Connect switched off on a long-idle paired daemon still stops at the next poll');
}
{
    # an unknown pairing read (die) is no edge; it must not reset or stop anything
    clear_world();
    my $mac = 'aa:94:93:00:00:04';
    Test::Client->new($mac);
    connect_off($mac);
    $PAIRED{$mac} = 0;
    $DM->startHelper($mac);
    run_polls($T0, $T0 + 600);
    $PAIRED{$mac} = 'DIE';
    run_polls($T0 + 605, $T0 + 700);
    is(registered($mac), 1, 'WR-03: an unknown pairing (read dies) keeps the eager daemon');
}

# ============================================================
# 94 review fix WR-06: a daemon that dies while its lazy player is idle is dropped UNCOUNTED (D-05) but
# no longer silently: one warn line names the MAC and the exit code, so "the first title after a pause
# did not start" can be tied to a process death. The counted busy path logs its own crash line.
# ============================================================
{
    clear_world();
    my $mac = 'aa:94:94:00:00:01';
    Test::Client->new($mac);
    connect_off($mac);
    my $h = $DM->startHelper($mac, { demand => 1 });
    $h->_proc(Test::FakeProc->new(status => 3 << 8, alive => 0));      # exits with code 3 while the player is idle
    @Slim::Utils::Log::WARNS = ();
    poll_at($T0);
    is(registered($mac), 0, 'WR-06 setup: the dead lazy-idle helper is dropped');
    my @w = grep { /\Q$mac\E/ && /exited while its player was idle/ } @Slim::Utils::Log::WARNS;
    is(scalar(@w), 1, 'WR-06: exactly one warn line names the MAC and the idle death');
    like($w[0] // '', qr/exit code 3/, 'WR-06: the warn line carries the exit code');
    like($w[0] // '', qr/not counted/, 'WR-06: the warn line says the drop is not counted');
    is($DM->crashStateSnapshot($mac), undef, 'WR-06: the drop stays uncounted (no crash state)');
}
{
    # a busy death keeps the counted path and does NOT log the idle-death line
    clear_world();
    my $mac = 'aa:94:94:00:00:02';
    Test::Client->new($mac);
    connect_off($mac);
    my $h = $DM->startHelper($mac, { demand => 1 });
    $h->_pendingTrackRequest({ uri => 'spoton://track:x', posMs => 0, opts => {} });
    $h->_proc->die;
    @Slim::Utils::Log::WARNS = ();
    poll_at($T0);
    is(scalar(grep { /exited while its player was idle/ } @Slim::Utils::Log::WARNS), 0, 'WR-06: a BUSY death logs no idle-death line (it is counted)');
    is($DM->crashStateSnapshot($mac)->{count}, 1, 'WR-06: a BUSY death is still counted');
}

# ============================================================
# 94 review fix WR-04: lazyIdleFor answers 1 only while a daemon COULD start on demand. With the build
# expired, the spak key missing or the binary missing, "no helper" means "cannot start", not "idle on
# purpose": the neutral "idle, starts on playback" must not hide it. The readiness is read PURELY
# (the status poll is an informational reader: it must never activate the binary).
# ============================================================
{
    clear_world();
    my $mac = 'aa:94:95:00:00:01';
    my $c = Test::Client->new($mac);
    connect_off($mac);
    is($DM->lazyIdleFor($c), 1, 'WR-04 setup: a ready build -> 1');

    Slim::Utils::Cache->new('spoton', 4)->set('spoton_soloist_expired', 1);
    is($DM->backendPrereqState('soloist'), 'soloist_build_expired', 'WR-04 setup: the expiry flag makes the prerequisite state soloist_build_expired');
    is($DM->lazyIdleFor($c), 0, 'WR-04: build EXPIRED -> 0 (no neutral idle: no daemon can start)');
    Slim::Utils::Cache->new('spoton', 4)->remove('spoton_soloist_expired');
    is($DM->lazyIdleFor($c), 1, 'WR-04: expiry flag cleared -> 1 again');

    {
        local $main::FAKE_HAS_KEY = 0;
        is($DM->backendPrereqState('soloist'), 'soloist_missing_key', 'WR-04 setup: no key -> soloist_missing_key');
        is($DM->lazyIdleFor($c), 0, 'WR-04: spak key MISSING -> 0');
    }
    {
        local $main::FAKE_BIN_PRESENT = 0;
        local *Plugins::SpotOn::Soloist::get = sub { return undef };
        is($DM->backendPrereqState('soloist'), 'soloist_missing_binary', 'WR-04 setup: no binary -> soloist_missing_binary');
        is($DM->lazyIdleFor($c), 0, 'WR-04: binary MISSING -> 0');
    }
    is($DM->lazyIdleFor($c), 1, 'WR-04: everything restored -> 1');

    # the read is PURE: it never calls the activating Soloist->get
    my $gets = 0;
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::get = sub { $gets++; return $main::FAKE_BINARY };
        $DM->lazyIdleFor($c) for 1 .. 3;
    }
    is($gets, 0, 'WR-04: lazyIdleFor never activates the binary (no Soloist->get call)');

    # the role hook itself
    ok($SR->can('canStartNow'), 'WR-04: Backend::Soloist has canStartNow');
    is($SR->canStartNow, 1, 'WR-04: canStartNow -> 1 with binary and key');
    { local $main::FAKE_HAS_KEY = 0;     is($SR->canStartNow, 0, 'WR-04: canStartNow -> 0 without the key'); }
    { local $main::FAKE_BIN_PRESENT = 0; is($SR->canStartNow, 0, 'WR-04: canStartNow -> 0 without the binary'); }
}

# ============================================================
# 94 review fix IN-01: the lazy poll code decides through the role hook lazyWhenConnectOff, not through a
# backend-name test, and through the HELPER'S OWN role (a leftover librespot daemon of a backend switch
# keeps its own lifecycle even while the pref says soloist and the player reads lazy).
# ============================================================
{
    clear_world();
    my $mac = 'aa:94:96:00:00:01';
    Test::Client->new($mac);
    connect_off($mac);
    my $soloHelper = $DM->startHelper($mac, { demand => 1 });
    require Plugins::SpotOn::Unified::Daemon;
    my $libHelper  = Plugins::SpotOn::Unified::Daemon->new($mac);        # the librespot stub: backendName 'librespot'
    is($libHelper->backendName, 'librespot', 'IN-01 setup: the stub helper is a librespot one');
    is($DM->_helperLazyCapable($soloHelper), 1, 'IN-01: a Soloist helper is lazy-capable (its role hook answers 1)');
    is($DM->_helperLazyCapable($libHelper),  0, 'IN-01: a librespot helper is not (its role hook answers 0)');
    is($DM->_helperLazyCapable(undef),       0, 'IN-01: no helper is not');
    is($DM->_lazyIdleHelper($soloHelper), 1, 'IN-01: the idle lazy Soloist helper reads lazy-idle');
    is($DM->_lazyIdleHelper($libHelper),  0,
        'IN-01: a leftover librespot helper is never lazy-idle, although the pref is soloist and the player reads lazy');

    # the poll code carries no backend-name test: the stamp block and the dead-branch gate use the hook
    my $src = do { local $/; open(my $fh, '<', $module) or die; <$fh> };
    my ($stamp) = $src =~ /(94-01 \(CONN-01, D-01\/D-02\): the idle stamp.*?84\.1 plan 03 \(D-04\/D-05\/D-06\))/s;
    ok(length($stamp // ''), 'IN-01 setup: the idle-stamp block was found in the core');
    unlike($stamp // '', qr/backendName\s+eq\s+'soloist'/, 'IN-01: the idle-stamp block has no backend-name test');
    unlike($src, qr/\$isSoloist\s*&&\s*\$class->_lazyIdleHelper/, 'IN-01: the dead-branch drop has no backend-name test');
}

# ============================================================
# 98-04 (HARD-02): the lazyResume record of the idle stop is written only for a Browse title whose url
# anchors with \z; a url with a newline directly after the id leaves the record at 0 (a stopped
# controller asks for nothing), a plain url keeps the hash, an empty url writes no record at all.
# ============================================================
{
    my $mac = 'aa:98:04:00:00:01';
    my $c = cr01_world($mac, url => "$CR_URL\n");
    cr01_idle_stop();
    ok($c->isStopped, 'HARD-02 DaemonManager setup: the idle stop ran (owner stopped)');
    my $rec = $c->pluginData('lazyResume');
    ok(defined $rec && !ref $rec && $rec == 0,
        'HARD-02 DaemonManager: a url with a newline directly after the id leaves lazyResume at 0');

    $mac = 'aa:98:04:00:00:02';
    $c = cr01_world($mac);
    cr01_idle_stop();
    is(ref($c->pluginData('lazyResume')), 'HASH', 'HARD-02 DaemonManager: the plain url keeps the lazyResume record');

    $mac = 'aa:98:04:00:00:03';
    $c = cr01_world($mac, url => '');
    cr01_idle_stop();
    ok(!$c->pluginData('lazyResume'), 'HARD-02 DaemonManager: an empty url takes the not-a-SpotOn-title branch (no record)');
    is(scalar(@Slim::Utils::Log::WARNS), 0, 'HARD-02 DaemonManager: no warning for the empty url') or diag(join(' | ', @Slim::Utils::Log::WARNS));
}

clear_world();
done_testing();
