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
# Phase 76-05 gap fill (Nyquist validation): GH-151 (power save/restore)
# and GH-158 (group pause-skip-play restart loop). Prior coverage
# (t/37_connect_lifecycle.t) is grep-gate only -- this test drives the
# real _connectEvent()/_restorePowerAfterConnect() code with a fake
# client/request pair, reusing the harness pattern from
# t/38_autoplay_gate.t.
# ============================================================

my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));   # t/<group>/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

my $module = "$project_dir/Plugins/SpotOn/Connect.pm";
unless (-f $module) {
    die "Plugins/SpotOn/Connect.pm not present in this checkout -- wrong project root or broken checkout (84-09: die, never skip)\n";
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

write_stub($stub_dir, 'Slim::Utils::Log', <<'END');
package Slim::Utils::Log;
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::logger"} = \&logger;
}
sub logger { return bless {}, 'Slim::Utils::Log' }
# 84-17: info lines are recorded (INFOLOG is switched on below) so the via /
# deferred log lines can be asserted; every other level stays silent.
our @LINES;
sub info  { my $self = shift; push @LINES, join('', @_); }
# 84.3-01: warn lines are recorded too (the context-end settle is a warn line).
our @WARNS;
sub warn  { my $self = shift; push @WARNS, join('', @_); }
sub error { }
sub debug { }
sub is_info  { 1 }
sub is_debug { 1 }
sub AUTOLOAD { }
sub can { 1 }
1;
END

write_stub($stub_dir, 'Slim::Utils::Prefs', <<'END');
package Slim::Utils::Prefs;
our %FAKE_VALUES = ( diagnosticMode => 0 );
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::preferences"} = \&preferences;
}
sub preferences { return bless {}, 'Slim::Utils::Prefs' }
sub get    { my ($self, $key) = @_; return $FAKE_VALUES{$key}; }
sub set    { my ($self, $key, $val) = @_; $FAKE_VALUES{$key} = $val; }
sub client { return bless {}, 'Slim::Utils::Prefs' }
1;
END

write_stub($stub_dir, 'Slim::Utils::Timers', <<'END');
package Slim::Utils::Timers;
# 84.3-01: a recorder (copied from t/soloist/44_soloist_control.t) -- our @TIMERS
# holds [$obj, $when, $cb, @extra_args]; fire_due($now) fires and removes every
# timer whose $when <= $now, in order. The 84-17 section below re-installs an
# equivalent setTimer/killTimers at runtime.
our @TIMERS;
sub setTimer {
    my ($obj, $when, $cb, @args) = @_;
    push @TIMERS, [$obj, $when, $cb, @args];
    return;
}
sub killTimers {
    my ($obj, $cb) = @_;
    @TIMERS = grep { !($_->[0] == $obj && $_->[2] == $cb) } @TIMERS;
    return;
}
sub fire_due {
    my ($now) = @_;
    my @due = grep { $_->[1] <= $now } @TIMERS;
    @TIMERS = grep { $_->[1] > $now } @TIMERS;
    for my $t (@due) {
        my ($obj, undef, $cb, @extra) = @$t;
        $cb->($obj, @extra);
    }
}
1;
END

write_stub($stub_dir, 'Slim::Utils::Cache', <<'END');
package Slim::Utils::Cache;
sub new    { return bless {}, shift }
sub get    { return undef }
sub set    { }
sub remove { }
1;
END

write_stub($stub_dir, 'Slim::Networking::SimpleAsyncHTTP', <<'END');
package Slim::Networking::SimpleAsyncHTTP;
sub new { return bless {}, shift }
1;
END

write_stub($stub_dir, 'JSON::XS::VersionOneAndTwo', <<'END');
package JSON::XS::VersionOneAndTwo;
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::to_json"} = sub {
        require JSON::PP;
        return JSON::PP->new->canonical->encode($_[0]);
    };
    *{"${caller}::from_json"} = sub {
        require JSON::PP;
        return JSON::PP->new->utf8(1)->decode($_[0]);
    };
}
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::Plugin', <<'END');
package Plugins::SpotOn::Plugin;
use constant SPOTON_CACHE_VERSION => 4;
sub _pluginDataFor { return 'test-basedir' }
1;
END

write_stub($stub_dir, 'Slim::Control::Request', <<'END');
package Slim::Control::Request;
our @EXECUTED;
# 84.1-08 (CR-01): a registry keyed by coderef, exactly like LMS's own
# %listeners (Request.pm:797/:821) -- a second subscribe of the same
# coderef replaces the first, matching production semantics.
our %LISTENERS;
our $SUBSCRIBE_CALLS = 0;
# 84.3-01: a hook run after every execute() -- the LMS state-table double
# (fake_lms_rows) models "pause discarded while BUFFERING" by construction.
our $ON_EXECUTE;
sub new {
    my ($class, $clientid, $cmdArray) = @_;
    return bless { clientid => $clientid, cmd => $cmdArray, source => undef }, $class;
}
sub source {
    my $self = shift;
    $self->{source} = shift if @_;
    return $self->{source};
}
sub execute {
    my $self = shift;
    push @EXECUTED, $self;
    $ON_EXECUTE->($self) if $ON_EXECUTE;
    return 1;
}
sub notifyFromArray { }
sub subscribe {
    my ($coderef, $spec) = @_;
    $SUBSCRIBE_CALLS++;
    $LISTENERS{$coderef} = [ $coderef, $spec ];
}
sub unsubscribe {
    my ($coderef) = @_;
    delete $LISTENERS{$coderef};
}
sub addDispatch { }
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::Unified::DaemonManager', <<'END');
package Plugins::SpotOn::Unified::DaemonManager;
# 96.4-09 WR-01: Connect::_onLmsStop frees a track request that waits before Control exists.
sub releaseTrackRequestOnStop { return; }
our $UPTIME = 30;   # well past RESTART_START_GRACE -- these tests are about
                    # GH-151/GH-158, not the restart gate (covered by t/38).
sub uptime { return $UPTIME; }
sub helperForClient { return undef; }
# 84-07: Connect.pm reaches the daemon through the backend role. This
# per-file mock role has the Soloist shape (connectClaimGate 0), records
# every control()/notify() verb in @VERBS, and delegates to whatever
# Plugins::SpotOn::Soloist::Control->for_client returns -- so every
# `local *...::Control::for_client = sub { $ctl }` site below keeps driving
# its $ctl exactly as before (assertions unchanged).
our @VERBS;
# 79-42 (D-33 FULL-2 CR-01): $GATE switches the mock role's connectClaimGate
# (default 0 = the Soloist shape every existing case uses; 1 = librespot);
# $NO_ROLE makes backendFor return undef (no role known).
our $GATE    = 0;
our $NO_ROLE = 0;
# 90.1-03: claimPerAccount (default 0 = the librespot/one-claim shape every older case
# uses) and the account key per player mac (the Soloist state()->{account} shape).
our $PER_ACCOUNT = 0;
our %ACCOUNT;
sub backendFor { return undef if $NO_ROLE; return bless { mac => (ref $_[1] ? $_[1]->id : $_[1]) }, 'Test::MockRole41'; }
package Test::MockRole41;
# 84-08: Connect.pm no longer `require`s Control itself -- the mock loads the
# Control stand-in on first use, exactly like the real Backend::Soloist.
sub _ctl { require Plugins::SpotOn::Soloist::Control; return Plugins::SpotOn::Soloist::Control->for_client($_[0]->{mac}); }
# 84-08 Task 3: the Soloist-shaped capabilities the moved Connect.pm sites
# read (connectEntry/claimOnStart/holdOnChange/readyReplaysLastTrack and the
# 84-17 hold timings from Control's constants).
sub capabilities {
    my $C = 'Plugins::SpotOn::Soloist::Control';
    return {
        connectClaimGate => $Plugins::SpotOn::Unified::DaemonManager::GATE, connectEntry => 'pertrack', claimOnStart => 0, holdOnChange => 1,
        claimPerAccount => $Plugins::SpotOn::Unified::DaemonManager::PER_ACCOUNT,
        readyReplaysLastTrack => 1,
        holdCapS     => ($C->can('HOLD_CAP_S')     ? $C->HOLD_CAP_S     : undef),
        holdRecheckS => ($C->can('HOLD_RECHECK_S') ? $C->HOLD_RECHECK_S : undef),
        holdMaxS     => ($C->can('HOLD_MAX_S')     ? $C->HOLD_MAX_S     : undef),
    };
}
sub state {
    my $c = $_[0]->_ctl;
    my $o = ($c && $c->can('observed')) ? ($c->observed || {}) : {};
    my $k = $Plugins::SpotOn::Unified::DaemonManager::ACCOUNT{ $_[0]->{mac} };
    return { mode => ($c ? $c->mode : undef), status => $o->{status}, observedTrack => $o->{track},
             account => (defined $k ? { key => $k, short => '1234' } : undef),
             active => (defined $o->{is_active} ? ($o->{is_active} ? 1 : 0) : undef) };
}
sub control {
    my ($self, $verb, %a) = @_;
    push @Plugins::SpotOn::Unified::DaemonManager::VERBS, $verb;
    my $c = $self->_ctl or return 'down';
    my $rc = $verb eq 'pause'      ? $c->requestPause($a{isStop} ? 1 : 0)
           : $verb eq 'play'       ? $c->requestResume
           : $verb eq 'set_volume' ? $c->requestVolume(int($a{volume} // 0))
           : $verb eq 'skip_next'  ? $c->requestSkip('next', $a{reason})
           : $verb eq 'skip_prev'  ? $c->requestSkip('prev', $a{reason})
           : $verb eq 'restart'    ? $c->requestRestart($a{reason})
           : $verb eq 'seek'       ? (int($a{position_ms} // 0) == 0 ? $c->requestSkip('prev', 'time0') : 1)
           : return 'unsupported';
    return $rc ? 'ok' : 'declined';
}
# 84-08 Task 3: the Connect.pm notify events delegate to the Control
# stand-in exactly as Backend::Soloist does (so the `local for_client`
# sites below keep observing the same Control calls).
my %NOTIFY41 = (
    endForeignLeave     => sub { $_[0]->endForeignLeave($_[1]{reason}); },
    leaveBrowse         => sub { $_[0]->leaveBrowse; },
    leaveConnect        => sub { $_[0]->leaveConnect($_[1]{reason}); },
    clearHold           => sub { $_[0]->clearHold($_[1]{trackId}); },
    recordErrorOnce     => sub { $_[0]->_recordErrorOnce($_[1]{key}, $_[1]{level}, $_[1]{message}); },
    claimLost           => sub { $_[0]->observed->{is_active} = 0; },
    notePlaylistChanged => sub { $_[0]->notePlaylistChanged; },
    watchdogRing        => sub { $_[0]->watchdogRing($_[1]{url}); },
);
sub notify {
    my ($self, $event, %a) = @_;
    push @Plugins::SpotOn::Unified::DaemonManager::VERBS, "notify:$event";
    my $h = $NOTIFY41{$event} or return 'unsupported';
    my $c = $self->_ctl or return 'down';
    $h->($c, \%a);
    return 'ok';
}
sub query { return undef; }
1;
END

write_stub($stub_dir, 'Slim::Player::Client', <<'END');
package Slim::Player::Client;
# 90.1-03: %BY_ID (empty by default = getClient undef as before) lets the claim-conflict
# cases of bindConnectClaim find the OLD player.
our %BY_ID;
sub getClient { return $BY_ID{ $_[0] }; }
1;
END

# 83.1-07 (Group C): _connectEvent now asks Control's mode once per event
# (the sharpened change/seek guards, the D-08 start guard, the resume
# re-entry). This harness has no SoloistDaemon (helperForClient => undef
# above), so no Control instance would ever be registered for this player
# either -- for_client => undef matches that same librespot-only scenario
# without pulling in the real Soloist/Control.pm (which would drag in real
# Slim::Player::Source/Playlist, unstubbed here by design: t/44/t/45 own
# that harness).
write_stub($stub_dir, 'Plugins::SpotOn::Soloist::Control', <<'END');
package Plugins::SpotOn::Soloist::Control;
sub for_client { return undef; }
1;
END

BEGIN {
    no warnings 'redefine';
    *main::INFOLOG  = sub () { 1 };    # 84-17: Slim::Utils::Log stub records info lines (@LINES)
    *main::DEBUGLOG = sub () { 0 };
}

unshift @INC, $stub_dir, $project_dir;

require_ok('Slim::Player::Client')
    or BAIL_OUT("Failed to load the Slim::Player::Client stub");
require_ok('Slim::Control::Request')
    or BAIL_OUT("Failed to load the Slim::Control::Request stub");
require_ok('Plugins::SpotOn::Unified::DaemonManager')
    or BAIL_OUT("Failed to load the DaemonManager stub");
require_ok('Plugins::SpotOn::Plugin')
    or BAIL_OUT("Failed to load the Plugins::SpotOn::Plugin stub");

require_ok('Plugins::SpotOn::Connect')
    or BAIL_OUT("Failed to load Plugins::SpotOn::Connect");

package Test::FakeClient;
my $counter = 0;
sub new {
    my ($class, %args) = @_;
    $counter++;
    return bless {
        id         => "aa:bb:cc:dd:ee:$counter",
        pluginData => {},
        power      => 0,
        isPlaying  => 0,
        %args,
    }, $class;
}
sub id     { return $_[0]->{id}; }
sub master { return $_[0]; }
sub pluginData {
    my $self = shift;
    my $key  = shift;
    # 79-69 (GH #151): LMS's real rule, /usr/share/perl5/Slim/Player/Client.pm:1253
    # (Client.pm:1253 `if ( defined $value )`): an undef value does NOT write,
    # it is a read. The former fake stored undef, i.e. treated it as a delete,
    # which hid the beta.3 bug (the clear of connectPrevPower never happened).
    $self->{pluginData}{$key} = $_[0] if @_ && defined $_[0];
    return $self->{pluginData}{$key};
}
sub power       { return $_[0]->{power}; }
# GH #230: the strict view (LMS isPlaying(1), playingState PLAYING) is {strict} when a
# cell sets it; otherwise it follows {isPlaying} as before.
sub isPlaying   { my ($s, $really) = @_; return ($really && defined $s->{strict}) ? $s->{strict} : $s->{isPlaying}; }
sub isPaused    { return 0; }
sub playingSong { return undef; }
sub songElapsedSeconds { return 0; }

package Test::FakeRequest;
sub new {
    my ($class, $client, %params) = @_;
    return bless { client => $client, params => \%params }, $class;
}
sub client   { return $_[0]->{client}; }
sub getParam { return $_[0]->{params}{ $_[1] }; }

package main;

sub power_off_dispatched {
    return grep {
        $_->{cmd} && ref($_->{cmd}) eq 'ARRAY'
            && ($_->{cmd}[0] // '') eq 'power'
            && ($_->{cmd}[1] // '') eq '0'
    } @Slim::Control::Request::EXECUTED;
}

sub pause_unpause_dispatched {
    return grep {
        $_->{cmd} && ref($_->{cmd}) eq 'ARRAY'
            && ($_->{cmd}[0] // '') eq 'pause'
            && ($_->{cmd}[1] // '') eq '0'
    } @Slim::Control::Request::EXECUTED;
}

# ------------------------------------------------------------------
# 79-69 (GH #151, D-36) helpers. The saved pre-Connect power state is read
# through Connect.pm's _prevPowerGet (a cleared state is the PREV_POWER_NONE
# sentinel, never an undef write: LMS ignores that, Client.pm:1253). At RED
# the sub does not exist yet: the helper then reads the raw value, so the
# RED cells fail with `not ok` instead of dying.
# ------------------------------------------------------------------
sub prev_power {
    my ($client) = @_;
    my $f = Plugins::SpotOn::Connect->can('_prevPowerGet');
    return $f ? $f->($client) : $client->pluginData('connectPrevPower');
}

sub set_power_pref {
    my ($v) = @_;
    if (defined $v) { $Slim::Utils::Prefs::FAKE_VALUES{connectPowerOff} = $v; }
    else            { delete $Slim::Utils::Prefs::FAKE_VALUES{connectPowerOff}; }
}

# fire the due _powerOffDue timers of ONE client at (now + $after_s); other
# timers of the harness stay untouched. Returns the number fired.
sub fire_power_off {
    my ($client, $after_s) = @_;
    my $now = Time::HiRes::time() + $after_s;
    my $cb  = \&Plugins::SpotOn::Connect::_powerOffDue;
    my @due = grep { $_->[2] == $cb && $_->[0] == $client && $_->[1] <= $now } @Slim::Utils::Timers::TIMERS;
    my %gone = map { ("$_" => 1) } @due;
    @Slim::Utils::Timers::TIMERS = grep { !$gone{"$_"} } @Slim::Utils::Timers::TIMERS;
    for my $t (@due) {
        my ($obj, undef, $f, @extra) = @$t;
        $f->($obj, @extra);
    }
    return scalar(@due);
}

sub power_off_timers {
    my ($client) = @_;
    my $cb = \&Plugins::SpotOn::Connect::_powerOffDue;
    return scalar(grep { $_->[2] == $cb && $_->[0] == $client } @Slim::Utils::Timers::TIMERS);
}

# start / end of a session WITHOUT resetting @EXECUTED (the blip cells count
# power commands across both events)
sub raw_start {
    my ($client) = @_;
    Plugins::SpotOn::Connect::_connectEvent(Test::FakeRequest->new($client, _cmd => 'start', _p2 => undef));
    $client->pluginData(newTrack => 0);
    $client->{power} = 1;    # production: the playlist play of the start powers the player on
}
sub raw_end {
    my ($client) = @_;
    Plugins::SpotOn::Connect::_connectEvent(Test::FakeRequest->new($client, _cmd => 'stop', _p2 => 'inactive'));
}

sub start_session {
    my ($client) = @_;
    @Slim::Control::Request::EXECUTED = ();
    my $request = Test::FakeRequest->new($client, _cmd => 'start', _p2 => undef);
    Plugins::SpotOn::Connect::_connectEvent($request);

    # Production clears the 'newTrack' transitional-window flag from
    # _finishNewTrack, invoked by the async metadata-fetch callback (H7).
    # These tests never issue a trackId, so no fetch is in flight -- clear
    # it here to simulate a session that is past its transitional window
    # (otherwise every subsequent 'stop'/'change' is swallowed by the H7
    # newTrack guard at the top of _connectEvent, unrelated to what these
    # tests exercise).
    $client->pluginData(newTrack => 0);
}

# ==================================================================
# GH-151 Scenario 1: player was OFF before the session -- session end
# ('inactive'-marked stop) powers it back OFF, since 79-69 (D-36) only
# when the per-player setting connectPowerOff is on, and after the 30 s wait.
# ==================================================================
{
    set_power_pref(1);
    my $client = Test::FakeClient->new(power => 0);
    start_session($client);
    is($client->pluginData('connectPrevPower'), 0,
        'GH-151: pre-Connect power state (off) saved on session start');
    $client->{power} = 1;    # 79-69: the session's playlist play powers the player on

    @Slim::Control::Request::EXECUTED = ();
    my $stopReq = Test::FakeRequest->new($client, _cmd => 'stop', _p2 => 'inactive');
    Plugins::SpotOn::Connect::_connectEvent($stopReq);
    fire_power_off($client, 31);

    is(power_off_dispatched(), 1,
        'GH-151: session-end (inactive stop) restores power OFF for a player that was off before (setting on, after the wait)');
    is(prev_power($client), undef,
        'GH-151: saved power flag is cleared after restore');
    set_power_pref(undef);
}

# ==================================================================
# GH-151 Scenario 2: player was ALREADY ON before the session -- session
# end must NOT power it off (ShairTunes prior art: never power ON, and
# never power OFF a player that was on before).
# ==================================================================
{
    my $client = Test::FakeClient->new(power => 1);
    start_session($client);
    is($client->pluginData('connectPrevPower'), 1,
        'GH-151: pre-Connect power state (on) saved on session start');

    @Slim::Control::Request::EXECUTED = ();
    my $stopReq = Test::FakeRequest->new($client, _cmd => 'stop', _p2 => 'inactive');
    Plugins::SpotOn::Connect::_connectEvent($stopReq);

    is(power_off_dispatched(), 0,
        'GH-151: session-end does NOT power off a player that was already on before the session');
}

# ==================================================================
# GH-158 Scenario 1: a genuine post-grace stop (Spotify-side pause) sets
# connectSessionPaused; a subsequent 'change' (skip while paused) must
# NOT force-unpause the player -- this is the fix for the group
# pause-skip-play restart loop (diag log: /stream GET while paused drove
# LMS's sync-group rebuffer machinery into a restart spiral).
# ==================================================================
{
    my $client = Test::FakeClient->new(power => 1, isPlaying => 0);
    start_session($client);

    # Bypass CONNECT_START_GRACE (12s) deterministically instead of sleeping.
    $client->pluginData(connectStartTime => 0);

    @Slim::Control::Request::EXECUTED = ();
    my $stopReq = Test::FakeRequest->new($client, _cmd => 'stop', _p2 => undef);
    Plugins::SpotOn::Connect::_connectEvent($stopReq);

    is($client->pluginData('connectSessionPaused'), 1,
        'GH-158: a genuine post-grace stop records the Spotify-side pause state');

    @Slim::Control::Request::EXECUTED = ();
    my $changeReq = Test::FakeRequest->new($client, _cmd => 'change', _p2 => 'newtrack123', _p3 => 'oldtrack456');
    Plugins::SpotOn::Connect::_connectEvent($changeReq);

    is(pause_unpause_dispatched(), 0,
        'GH-158: change handler does NOT force-unpause while connectSessionPaused is set (fixes the restart loop)');
}

# ==================================================================
# GH-158 Scenario 2 (non-regression): a 'change' event with NO tracked
# pause state (normal skip-while-playing scenario) still force-unpauses
# a stalled player -- the gate must not break the pre-existing recovery
# behavior.
# ==================================================================
{
    my $client = Test::FakeClient->new(power => 1, isPlaying => 0);
    start_session($client);
    # connectSessionPaused was cleared by start_session's 'start' handler;
    # no stop event fired, so it stays 0/false.

    @Slim::Control::Request::EXECUTED = ();
    my $changeReq = Test::FakeRequest->new($client, _cmd => 'change', _p2 => 'newtrack789', _p3 => 'oldtrack000');
    Plugins::SpotOn::Connect::_connectEvent($changeReq);

    is(pause_unpause_dispatched(), 1,
        'GH-158: change handler still force-unpauses when no Spotify-side pause was recorded (non-regression)');
}

# ==================================================================
# Debug session connect-seek-zeit-ab-null (2026-09-24, fix option A):
# ProtocolHandler::onStream now sets song->startOffset = seek target on
# the restart (t/29 "zeit-ab-null"). The daemon's later seek echo reaches
# the REAL CON-13 'seek' branch here, which must OVERWRITE absolutely
# (startOffset = position - player elapsed) -- never add to the value
# onStream left, or the clock would read 2*target. Drives the real
# _connectEvent with a song whose startOffset already holds the target.
# ==================================================================
package Test::FakeSongSO;
sub new         { my ($class, $so) = @_; return bless { so => $so }, $class; }
sub startOffset { my $self = shift; $self->{so} = shift if @_; return $self->{so}; }

package Test::FakeClientSong;
our @ISA = ('Test::FakeClient');
sub playingSong        { return $_[0]->{song}; }
sub songElapsedSeconds { return $_[0]->{elapsed}; }
# 84-26 F-24-2: the paused/controller view the resume branch and the change handler read
sub isPaused           { return $_[0]->{paused} ? 1 : 0; }
sub controller         { return $_[0]->{controller}; }

# 84-26 F-24-2: a StreamingController stub -- the two public streaming-state accessors, the streaming/playing
# song identity (the queued-next-song test) and a `jumpToTime` recorder of [ newtime, EXECUTED count at call time ]
# (the count proves the ORDER against the `['pause', 0]` the resume branch dispatches afterwards).
package Test::FakeController;
our @JUMPS;
sub new {
    my ($class, %a) = @_;
    return bless { streaming => 0, streamout => 0, streamingSong => undef, playingSong => undef, %a }, $class;
}
sub isStreaming   { return $_[0]->{streaming}; }
sub isStreamout   { return $_[0]->{streamout}; }
sub streamingSong { return $_[0]->{streamingSong}; }
sub playingSong   { return $_[0]->{playingSong}; }
sub jumpToTime {
    my ($self, $t) = @_;
    push @JUMPS, [ $t, scalar(@Slim::Control::Request::EXECUTED) ];
    return 1;
}

package main;

sub seek_echo {
    my ($client, $position) = @_;
    my $req = Test::FakeRequest->new($client, _cmd => 'seek', _p2 => $position);
    Plugins::SpotOn::Connect::_connectEvent($req);
}

# --- echo right after the restart: onStream left 150, echo 150.000 at
# player elapsed 0.07 -> 149.93 (clock = 150.00), not 299.93 ---
{
    my $song   = Test::FakeSongSO->new(150);
    my $client = Test::FakeClientSong->new(power => 1, isPlaying => 1, song => $song, elapsed => 0.07);
    Plugins::SpotOn::Connect->bindConnectClaim($client, 'transfer');

    seek_echo($client, '150.000');
    is(sprintf('%.2f', $song->startOffset), '149.93',
        'zeit-ab-null: echo 150.000 at elapsed 0.07 over onStream\'s 150 -> startOffset 149.93 (absolute, no 2*target)');
    is(sprintf('%.2f', $song->startOffset + $client->songElapsedSeconds), '150.00',
        'zeit-ab-null: LMS clock after the echo = target (startOffset + elapsed = 150.00)');

    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- late echo: 20 s played since the restart, echo 170.000 -> 150.00
# (clock 170 = target + played), not 320 ---
{
    my $song   = Test::FakeSongSO->new(150);
    my $client = Test::FakeClientSong->new(power => 1, isPlaying => 1, song => $song, elapsed => 20);
    Plugins::SpotOn::Connect->bindConnectClaim($client, 'transfer');

    seek_echo($client, '170.000');
    is(sprintf('%.2f', $song->startOffset), '150.00',
        'zeit-ab-null: late echo 170.000 at elapsed 20 over onStream\'s 150 -> startOffset 150.00 (clock = target + played)');

    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# ==================================================================
# 84.1-07 (D-02, C1-D02 edge 84.1-02-PLAN.md:35; revision 1, the accepted
# Mistral finding): empty/undef/spoton:// urls never leave connect, and a
# genuine foreign url does -- driven against the REAL _onNewSong (not just
# a t/37 source grep). N5 (revision 2) drives the REAL _onLmsStop.
# ==================================================================

package Test::FakeTrackD02;
sub new { my ($class, $url) = @_; return bless { url => $url }, $class; }
sub url { return $_[0]->{url}; }

package Test::FakeSongD02;
sub new {
    my ($class, %args) = @_;
    return bless { track => $args{track}, streamUrl => $args{streamUrl} }, $class;
}
sub track     { return $_[0]->{track}; }
sub streamUrl { return $_[0]->{streamUrl}; }

package Test::FakeRequestD02;
sub new    { my ($class, $client) = @_; return bless { client => $client }, $class; }
sub client { return $_[0]->{client}; }
sub source { return undef; }

# Test::FakeCtlD02 -- a tiny recording fake Control (mode + leaveConnect,
# and for N5 also endForeignLeave/requestPause). leaveConnect mirrors the
# REAL sub's order: calls the real releaseConnectClaim FIRST, then sets
# its own mode idle -- so the D-16 block below finds no claim, exactly as
# in production.
# observed{leftConnectForeign} is tracked too (WR-08, quick 260928-q2k):
# endForeignLeave deletes it, mirroring Control.pm:4893-4897, so W1..W3
# can assert on the marker itself, not only on the recorded call.
package Test::FakeCtlD02;
sub new {
    my ($class, %args) = @_;
    return bless {
        mode                  => ($args{mode} // 'connect'),
        client                => $args{client},
        leaveConnectCalls     => [],
        endForeignLeaveCalls  => [],
        requestPauseCalls     => [],
        observed              => ($args{observed} // {}),
    }, $class;
}
sub mode {
    my $self = shift;
    $self->{mode} = shift if @_;
    return $self->{mode};
}
sub leaveConnect {
    my ($self, $reason) = @_;
    push @{ $self->{leaveConnectCalls} }, $reason;
    Plugins::SpotOn::Connect->releaseConnectClaim($self->{client}, $reason);
    $self->{mode} = 'idle';
    return;
}
sub endForeignLeave {
    my ($self, $why) = @_;
    push @{ $self->{endForeignLeaveCalls} }, $why;
    delete $self->{observed}{leftConnectForeign};
    return;
}
sub requestPause {
    my ($self, @args) = @_;
    push @{ $self->{requestPauseCalls} }, [ @args ];
    return;
}

package main;

# Slim::Player::Source playmode stub (WR-08, quick 260928-q2k) -- mirrors
# t/45_soloist_control_watchdog.t:173-177. Default 'stop' = a genuine LMS
# stop, so the pre-existing N5/N7b/N7c/N7d cases (which never touch this)
# keep calling endForeignLeave exactly as before. Inline rather than
# write_stub: Connect.pm never `require`s this package, it calls the
# fully-qualified Slim::Player::Source::playmode($client) at run time, the
# way Control.pm's requestPause does (Control.pm:632).
package Slim::Player::Source;
our $PLAYMODE = 'stop';
sub playmode { return $PLAYMODE; }
package main;

# _d02_onNewSong(SONG) -- setup + the ONE real _onNewSong call, for_client
# overridden only for the duration of this call (local, scoped to the
# nested block). Returns ($client, $ctl); the caller asserts, then does
# its own end-of-block releaseConnectClaim cleanup (harmless no-op if
# leaveConnect already released it -- the same guard either way).
sub _d02_onNewSong {
    my (%args) = @_;
    # 84.1-08 (WR-02): the connect entry happens with NO song playing yet
    # -- bindConnectClaim's entry-song read must never see the song this
    # test is about to hand to _onNewSong as a "new" song. In LMS every
    # real content start creates its Song object AFTER the connect entry
    # (bindConnectClaim runs from the transfer/reconnect class, before any
    # song has played); the old helper set the song at construction, so
    # bindConnectClaim's entry-song capture (Task 2 Step 3) would have
    # wrongly captured the SAME object N4's genuine-foreign-url case later
    # hands to _onNewSong, exactly WR-02's positive case in disguise.
    my $client = Test::FakeClientSong->new(power => 1, isPlaying => 1, song => undef);
    $client->pluginData(connectPrevPower => 0);
    Plugins::SpotOn::Connect->bindConnectClaim($client, 'transfer');
    $client->{song} = $args{song};
    @Slim::Control::Request::EXECUTED = ();

    my $ctl = Test::FakeCtlD02->new(mode => 'connect', client => $client);
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl };
        Plugins::SpotOn::Connect::_onNewSong(Test::FakeRequestD02->new($client));
    }
    return ($client, $ctl);
}

# --- 84.1-07 N1: no song object (playingSong undef) -- leaveConnect never
# called, claim stays bound, nothing executed ---
{
    my ($client, $ctl) = _d02_onNewSong(song => undef);
    is(scalar(@{ $ctl->{leaveConnectCalls} }), 0, "84.1-07 N1: no song -- leaveConnect not called");
    is($ctl->mode, 'connect', "84.1-07 N1: mode unchanged");
    is(Plugins::SpotOn::Connect->isSpotifyConnect($client), 1, "84.1-07 N1: claim still bound");
    is_deeply(\@Slim::Control::Request::EXECUTED, [], "84.1-07 N1: nothing executed");
    is($client->pluginData('connectPrevPower'), 0, "84.1-07 N1: connectPrevPower untouched");
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- 84.1-07 N2: a song whose track url and streamUrl are both undef, so
# the resolved url is empty -- same as N1 ---
{
    my $song = Test::FakeSongD02->new(track => Test::FakeTrackD02->new(undef), streamUrl => undef);
    my ($client, $ctl) = _d02_onNewSong(song => $song);
    is(scalar(@{ $ctl->{leaveConnectCalls} }), 0, "84.1-07 N2: empty url -- leaveConnect not called");
    is($ctl->mode, 'connect', "84.1-07 N2: mode unchanged");
    is(Plugins::SpotOn::Connect->isSpotifyConnect($client), 1, "84.1-07 N2: claim still bound");
    is_deeply(\@Slim::Control::Request::EXECUTED, [], "84.1-07 N2: nothing executed");
    is($client->pluginData('connectPrevPower'), 0, "84.1-07 N2: connectPrevPower untouched");
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- 84.1-07 N3: a spoton:// url -- ours; requestTrack owns spoton
# transitions, never leaveConnect ---
{
    my $song = Test::FakeSongD02->new(
        track     => Test::FakeTrackD02->new('spoton://track:4iV5W9uYEdYUVa79Axb7Rh'),
        streamUrl => undef,
    );
    my ($client, $ctl) = _d02_onNewSong(song => $song);
    is(scalar(@{ $ctl->{leaveConnectCalls} }), 0, "84.1-07 N3: spoton:// url -- leaveConnect not called");
    is($ctl->mode, 'connect', "84.1-07 N3: mode unchanged");
    is(Plugins::SpotOn::Connect->isSpotifyConnect($client), 1, "84.1-07 N3: claim still bound");
    is_deeply(\@Slim::Control::Request::EXECUTED, [], "84.1-07 N3: nothing executed");
    is($client->pluginData('connectPrevPower'), 0, "84.1-07 N3: connectPrevPower untouched");
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- 84.1-07 N4 (positive control): a genuine foreign url leaves once and
# discards the saved power state WITHOUT powering off (GH #151 parity) ---
{
    my $song = Test::FakeSongD02->new(
        track     => Test::FakeTrackD02->new('http://radio.example/1live.mp3'),
        streamUrl => undef,
    );
    my ($client, $ctl) = _d02_onNewSong(song => $song);
    is(scalar(@{ $ctl->{leaveConnectCalls} }), 1, "84.1-07 N4: foreign url -- leaveConnect called exactly once");
    is($ctl->{leaveConnectCalls}[0], 'foreign-lms-content', "84.1-07 N4: reason is foreign-lms-content");
    is($ctl->mode, 'idle', "84.1-07 N4: mode idle after leaveConnect");
    is(Plugins::SpotOn::Connect->isSpotifyConnect($client), 0, "84.1-07 N4: claim released");
    is(power_off_dispatched(), 0, "84.1-07 N4: no power 0 dispatched (discard, not a power-off)");
    is(prev_power($client), undef, "84.1-07 N4: connectPrevPower discarded (GH #151 parity)");
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# ==================================================================
# 79-69 (GH #151, D-36): the power-off after Connect is a per-player opt-in
# (connectPowerOff, default off) with a 30 s wait, and it works in EVERY
# session since the clear is a defined sentinel, not an undef write that LMS
# ignores (Client.pm:1253). All cells run against the fake that follows that
# rule (see Test::FakeClient::pluginData).
# ==================================================================

# a: the fake follows LMS's rule
{
    my $c = Test::FakeClient->new();
    $c->pluginData(connectPrevPower => 1);
    $c->pluginData(connectPrevPower => undef);
    is($c->pluginData('connectPrevPower'), 1,
        '79-69 T1 a: the fake follows Client.pm:1253 - an undef write does not clear the value');
}

# b: the live bug - session A from power on ends, session B from power off
# ends: B must still power off (beta.3 kept A's saved 1 until the next restart)
{
    set_power_pref(1);
    my $client = Test::FakeClient->new(power => 1);
    raw_start($client);
    raw_end($client);
    fire_power_off($client, 60);
    $client->{power} = 0;
    @Slim::Control::Request::EXECUTED = ();
    raw_start($client);
    raw_end($client);
    fire_power_off($client, 31);
    is(power_off_dispatched(), 1,
        '79-69 T1 b: the second session of a player (first one from power on) still powers off after the wait');
    set_power_pref(undef);
}

# c: the default - setting unset: no power-off, saved state cleared
{
    set_power_pref(undef);
    my $client = Test::FakeClient->new(power => 0);
    @Slim::Control::Request::EXECUTED = ();
    raw_start($client);
    raw_end($client);
    is(power_off_dispatched(), 0, '79-69 T1 c: default (setting off) - no power 0 at the session end');
    fire_power_off($client, 60);
    is(power_off_dispatched(), 0, '79-69 T1 c: default (setting off) - no power 0 after the wait either');
    is(prev_power($client), undef, '79-69 T1 c: default - the saved state is cleared (a defined sentinel reads as undef)');
    is(power_off_timers($client), 0, '79-69 T1 c: default - no timer is armed');
}

# d: the wait - nothing at +29 s, one power 0 at +30 s
{
    set_power_pref(1);
    my $client = Test::FakeClient->new(power => 0);
    @Slim::Control::Request::EXECUTED = ();
    raw_start($client);
    raw_end($client);
    is(power_off_dispatched(), 0, '79-69 T1 d: no power 0 at the session end itself (the wait runs first)');
    fire_power_off($client, 29);
    is(power_off_dispatched(), 0, '79-69 T1 d: no power 0 at +29 s');
    fire_power_off($client, 30);
    is(power_off_dispatched(), 1, '79-69 T1 d: exactly one power 0 at +30 s');
    set_power_pref(undef);
}

# e: a blip - the session is picked up again inside the wait
{
    set_power_pref(1);
    my $client = Test::FakeClient->new(power => 0);
    @Slim::Control::Request::EXECUTED = ();
    raw_start($client);
    raw_end($client);
    $client->{power} = 1;    # the replay of the Connect stream switches the player on
    raw_start($client);
    fire_power_off($client, 60);
    is(power_off_dispatched(), 0, '79-69 T1 e: blip - no power 0 at the end, none after +60 s');
    is(prev_power($client), 0, '79-69 T1 e: blip - the saved state (off) is kept for the next session end');
    raw_end($client);
    fire_power_off($client, 31);
    is(power_off_dispatched(), 1, '79-69 T1 e: blip - the next session end powers off after the wait');
    set_power_pref(undef);
}

# f: other playback starts inside the wait (the D-02 discard site: claim bound,
# mode connect), and f2: the production shape after a session end (claim
# released, mode idle - the generic check)
{
    set_power_pref(1);
    my $client = Test::FakeClientSong->new(power => 0, isPlaying => 0, song => undef);
    Plugins::SpotOn::Connect->bindConnectClaim($client, 'transfer');
    my $ctl = Test::FakeCtlD02->new(mode => 'connect', client => $client);
    @Slim::Control::Request::EXECUTED = ();
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl };
        raw_start($client);
        raw_end($client);
        $client->{song} = Test::FakeSongD02->new(
            track => Test::FakeTrackD02->new('http://radio.example/1live.mp3'), streamUrl => undef);
        Plugins::SpotOn::Connect::_onNewSong(Test::FakeRequestD02->new($client));
    }
    fire_power_off($client, 60);
    is(power_off_dispatched(), 0, '79-69 T1 f: other playback inside the wait - no power 0 after +60 s');
    is(power_off_timers($client), 0, '79-69 T1 f: other playback - the timer is gone');
    is(prev_power($client), undef, '79-69 T1 f: other playback - the saved state is cleared');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');

    my $c2 = Test::FakeClientSong->new(power => 0, isPlaying => 0, song => undef);
    my $ctl2 = Test::FakeCtlD02->new(mode => 'connect', client => $c2);
    @Slim::Control::Request::EXECUTED = ();
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl2 };
        raw_start($c2);
        raw_end($c2);
        $ctl2->{mode} = 'idle';   # Control leaves connect right after the stop 'inactive' emit
        $c2->{song} = Test::FakeSongD02->new(
            track => Test::FakeTrackD02->new('http://radio.example/1live.mp3'), streamUrl => undef);
        Plugins::SpotOn::Connect::_onNewSong(Test::FakeRequestD02->new($c2));
    }
    fire_power_off($c2, 60);
    is(power_off_dispatched(), 0, '79-69 T1 f2: other playback after the session claim was released - no power 0');
    is(prev_power($c2), undef, '79-69 T1 f2: the saved state is cleared');
    set_power_pref(undef);
}

# g: the setting is switched off inside the wait
{
    set_power_pref(1);
    my $client = Test::FakeClient->new(power => 0);
    @Slim::Control::Request::EXECUTED = ();
    raw_start($client);
    raw_end($client);
    set_power_pref(0);
    fire_power_off($client, 31);
    is(power_off_dispatched(), 0, '79-69 T1 g: setting switched off inside the wait - no power 0 at fire');
    set_power_pref(undef);
}

# h: at fire the player plays something that is not the Connect session
{
    set_power_pref(1);
    my $client = Test::FakeClientSong->new(power => 0, isPlaying => 0, song => undef);
    @Slim::Control::Request::EXECUTED = ();
    raw_start($client);
    raw_end($client);
    $client->{isPlaying} = 1;
    $client->{song} = Test::FakeSongD02->new(
        track => Test::FakeTrackD02->new('http://radio.example/1live.mp3'), streamUrl => undef);
    fire_power_off($client, 31);
    is(power_off_dispatched(), 0, '79-69 T1 h: the player plays non-Connect content at fire - no power 0');
    set_power_pref(undef);
}

# j (found live, 79-69 Task 3 window on lavender-UAT, 2026-11-02): the session is entered by a `resume`
# event on a player that already holds the Connect stream (the daemon still had its paused session; no
# `start` arrives). The resume's `pause 0` powers the player on, so the pre-Connect state must be saved
# THERE too - without it the session end finds nothing saved and never powers off.
{
    set_power_pref(1);
    my $song   = Test::FakeSongC4->new(url => 'spoton://connect-1790000000001');
    my $client = Test::FakeClientSong->new(power => 0, isPlaying => 0, song => $song, elapsed => 0);
    @Slim::Control::Request::EXECUTED = ();
    Plugins::SpotOn::Connect::_connectEvent(
        Test::FakeRequest->new($client, _cmd => 'resume', _p2 => '5Awt99LSbIaTmWkoOFhP03', _p3 => '120.000'));
    is(prev_power($client), 0, '79-69 T1 j: a resume on a player that already holds the Connect stream saves the pre-Connect state (off)');
    $client->{power} = 1;       # the resume's pause 0 powered the player on
    $client->{isPlaying} = 1;
    raw_end($client);
    $client->{isPlaying} = 0;   # the session-end pause took effect
    fire_power_off($client, 31);
    is(power_off_dispatched(), 1, '79-69 T1 j: the session end after a resume-entered session powers off after the wait');
    # a player that was ON before such a resume is never switched off
    my $c2 = Test::FakeClientSong->new(power => 1, isPlaying => 0, song => Test::FakeSongC4->new(url => 'spoton://connect-1790000000002'), elapsed => 0);
    @Slim::Control::Request::EXECUTED = ();
    Plugins::SpotOn::Connect::_connectEvent(
        Test::FakeRequest->new($c2, _cmd => 'resume', _p2 => '5Awt99LSbIaTmWkoOFhP03', _p3 => '120.000'));
    is(prev_power($c2), 1, '79-69 T1 j: a resume on a player that was on saves "on"');
    raw_end($c2);
    fire_power_off($c2, 60);
    is(power_off_dispatched(), 0, '79-69 T1 j: a player that was on before the resume is not switched off');
    set_power_pref(undef);
}

# --- 84.1-07 N5 (revision 2): the REAL _onLmsStop calls endForeignLeave
# in every mode while LMS's playmode is not 'play' (WR-08, quick
# 260928-q2k); requestPause only in browse (D-01(b) path, unchanged) ---
{
    my $client = Test::FakeClientSong->new(power => 1, isPlaying => 1, song => undef);
    my $ctl    = Test::FakeCtlD02->new(mode => 'idle', client => $client);
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl };
        Plugins::SpotOn::Connect::_onLmsStop(Test::FakeRequestD02->new($client));
    }
    is(scalar(@{ $ctl->{endForeignLeaveCalls} }), 1, "84.1-07 N5 (idle): endForeignLeave called exactly once");
    is($ctl->{endForeignLeaveCalls}[0], 'lms-stop', "84.1-07 N5 (idle): endForeignLeave('lms-stop')");
    is(scalar(@{ $ctl->{requestPauseCalls} }), 0, "84.1-07 N5 (idle): requestPause NOT called outside browse");
}
{
    my $client = Test::FakeClientSong->new(power => 1, isPlaying => 1, song => undef);
    my $ctl    = Test::FakeCtlD02->new(mode => 'browse', client => $client);
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl };
        Plugins::SpotOn::Connect::_onLmsStop(Test::FakeRequestD02->new($client));
    }
    is(scalar(@{ $ctl->{endForeignLeaveCalls} }), 1, "84.1-07 N5 (browse): endForeignLeave called exactly once");
    is($ctl->{endForeignLeaveCalls}[0], 'lms-stop', "84.1-07 N5 (browse): endForeignLeave('lms-stop')");
    is(scalar(@{ $ctl->{requestPauseCalls} }), 1, "84.1-07 N5 (browse): requestPause called exactly once");
    is_deeply($ctl->{requestPauseCalls}[0], [ 1 ], "84.1-07 N5 (browse): requestPause(1)");
}

# --- 84.1-08 N6 (WR-02, D-02): a title-change re-announce of the song
# playing AT CONNECT ENTRY keeps the session -- the client plays S_r when
# the claim is bound, then the REAL _onNewSong sees the SAME S_r object
# again (a title change: LMS reuses the Song, Info.pm:520-534). Pre-fix:
# leaveConnect is called. ---
{
    my $client = Test::FakeClientSong->new(power => 1, isPlaying => 1, song => undef);
    my $S_r    = Test::FakeSongD02->new(
        track     => Test::FakeTrackD02->new('http://radio.example/1live.mp3'),
        streamUrl => undef,
    );
    $client->{song} = $S_r;
    Plugins::SpotOn::Connect->bindConnectClaim($client, 'transfer');
    @Slim::Control::Request::EXECUTED = ();

    my $ctl = Test::FakeCtlD02->new(mode => 'connect', client => $client);
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl };
        Plugins::SpotOn::Connect::_onNewSong(Test::FakeRequestD02->new($client));
    }
    is(scalar(@{ $ctl->{leaveConnectCalls} }), 0,
        "84.1-08 N6: title-change re-announce of the connect-entry song -- leaveConnect not called");
    is($ctl->mode, 'connect', "84.1-08 N6: mode stays connect");
    is(Plugins::SpotOn::Connect->isSpotifyConnect($client), 1, "84.1-08 N6: claim stays bound");
    is_deeply(\@Slim::Control::Request::EXECUTED, [], "84.1-08 N6: nothing executed");

    # --- 84.1-08 N6b (WR-02): continue N6 -- the client now plays a NEW
    # S_r2 object with the SAME url (a re-started station). _onNewSong
    # calls leaveConnect exactly once with foreign-lms-content and
    # releases the claim: a re-started station is new content. ---
    my $S_r2 = Test::FakeSongD02->new(
        track     => Test::FakeTrackD02->new('http://radio.example/1live.mp3'),
        streamUrl => undef,
    );
    $client->{song} = $S_r2;
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl };
        Plugins::SpotOn::Connect::_onNewSong(Test::FakeRequestD02->new($client));
    }
    is(scalar(@{ $ctl->{leaveConnectCalls} }), 1,
        "84.1-08 N6b: same url, NEW Song object -- leaveConnect called exactly once");
    is($ctl->{leaveConnectCalls}[0], 'foreign-lms-content', "84.1-08 N6b: reason is foreign-lms-content");
    is($ctl->mode, 'idle', "84.1-08 N6b: mode idle after leaveConnect");
    is(Plugins::SpotOn::Connect->isSpotifyConnect($client), 0, "84.1-08 N6b: claim released");
}

# ==================================================================
# 84.1-08 (CR-01): a registry keyed by coderef exactly like LMS's own
# %listeners (Request.pm:797/:821, a second subscribe of the same coderef
# replaces the first) -- proves initConnectHandlers no longer subscribes
# one coderef twice for ['stop'] and ['playlist'],['clear'].
# ==================================================================

sub _lms_listeners_for {
    my (@cmd) = @_;
    my @matches;
    for my $entry (values %Slim::Control::Request::LISTENERS) {
        my ($coderef, $spec) = @$entry;
        my $ok = 1;
        for my $i (0 .. $#$spec) {
            my $term = $cmd[$i];
            unless (defined $term && grep { $_ eq $term } @{ $spec->[$i] }) {
                $ok = 0;
                last;
            }
        }
        push @matches, $coderef if $ok;
    }
    return @matches;
}

%Slim::Control::Request::LISTENERS  = ();
$Slim::Control::Request::SUBSCRIBE_CALLS = 0;
Plugins::SpotOn::Connect->initConnectHandlers;

# 84.1-08 N7a
{
    my @stop_listeners = _lms_listeners_for('stop');
    is(scalar(@stop_listeners), 1, "84.1-08 N7a: exactly one listener matches ('stop')");
}

# 79-70 BR4-02: a power-on by anyone but SpotOn inside the 30 s wait cancels the wait (the player is in use). The
# dispatch goes through the REAL subscription (_lms_listeners_for('power')) and, as a fallback at RED, the sub by name.
{
    package Test::FakeRequestPower70;
    sub new    { my ($class, $client, $source) = @_; return bless { client => $client, source => $source }, $class; }
    sub client { return $_[0]->{client}; }
    sub source { return $_[0]->{source}; }
    package main;

    my @power_listeners = _lms_listeners_for('power');
    is(scalar(@power_listeners), 1, "79-70 BR4-02 a: exactly one listener matches ('power') after init");
    my ($on_power) = @power_listeners;
    $on_power ||= Plugins::SpotOn::Connect->can('_onPower') || sub { };
    my $fire_power = sub { my ($client, $source) = @_; $on_power->(Test::FakeRequestPower70->new($client, $source)); };

    # b: a manual `power 1` inside the wait cancels it and clears the saved state
    {
        set_power_pref(1);
        my $client = Test::FakeClient->new(power => 0);
        @Slim::Control::Request::EXECUTED = ();
        raw_start($client);
        raw_end($client);
        is(power_off_timers($client), 1, '79-70 BR4-02 b: the wait is armed after the session end');
        $client->{power} = 1;    # the user presses power on the player / in the web UI
        $fire_power->($client, undef);
        is(power_off_timers($client), 0, '79-70 BR4-02 b: a manual power-on inside the wait kills the timer');
        is(prev_power($client), undef, '79-70 BR4-02 b: ... and clears the saved state');
        fire_power_off($client, 60);
        is(power_off_dispatched(), 0, '79-70 BR4-02 b: no power 0 at +30 s / +60 s under the user hands');
        set_power_pref(undef);
    }

    # c: SpotOn's own power request (source = Connect) does not cancel the wait
    {
        set_power_pref(1);
        my $client = Test::FakeClient->new(power => 0);
        @Slim::Control::Request::EXECUTED = ();
        raw_start($client);
        raw_end($client);
        $client->{power} = 1;
        $fire_power->($client, 'Plugins::SpotOn::Connect');
        is(power_off_timers($client), 1, '79-70 BR4-02 c: a SpotOn-sourced power request leaves the wait armed');
        is(prev_power($client), 0, '79-70 BR4-02 c: ... and the saved state alone');
        fire_power_off($client, 31);
        is(power_off_dispatched(), 1, '79-70 BR4-02 c: the wait still ends in the one power 0');
        set_power_pref(undef);
    }

    # d: a power-off notification (the player is off) inside the wait does not cancel it
    {
        set_power_pref(1);
        my $client = Test::FakeClient->new(power => 0);
        @Slim::Control::Request::EXECUTED = ();
        raw_start($client);
        raw_end($client);
        $client->{power} = 0;
        $fire_power->($client, undef);
        is(power_off_timers($client), 1, '79-70 BR4-02 d: a power notification for an OFF player leaves the wait armed');
        is(prev_power($client), 0, '79-70 BR4-02 d: ... and the saved state');
        set_power_pref(undef);
    }

    # e: no wait armed (a live session, the saved state waits for its end): a power-on does not touch the state
    {
        set_power_pref(1);
        my $client = Test::FakeClient->new(power => 0);
        @Slim::Control::Request::EXECUTED = ();
        raw_start($client);                 # saved 0, the start's playlist play powers the player on
        $fire_power->($client, undef);
        is(prev_power($client), 0, '79-70 BR4-02 e: without an armed wait a power-on leaves the saved state (the session is live)');
        raw_end($client);
        fire_power_off($client, 31);
        is(power_off_dispatched(), 1, '79-70 BR4-02 e: the session end still powers off after the wait');
        set_power_pref(undef);
    }

    # f: the wait is gone (fired) - a later power-on is no business of the handler
    {
        set_power_pref(1);
        my $client = Test::FakeClient->new(power => 0);
        raw_start($client);
        raw_end($client);
        fire_power_off($client, 31);
        $client->{power} = 1;
        $fire_power->($client, undef);
        is(prev_power($client), undef, '79-70 BR4-02 f: after the wait fired nothing is saved and nothing is touched');
        is(power_off_timers($client), 0, '79-70 BR4-02 f: no timer appears');
        set_power_pref(undef);
    }
}

# 79-70 BR4-03: the saved "was off" state does not survive a session that ends other than through the normal
# `stop inactive` path (claim released for any other reason, daemon torn down mid-session). A stale 0 would power
# off a LATER session's player that was on before it (GH #151: "a player that was on before simply stays on").
{
    my $discard = Plugins::SpotOn::Connect->can('discardPowerState');

    # a: a claim release for any reason but 'inactive' discards the saved state
    for my $reason ('foreign-lms-content', 'browse-entry', 'transfer', 'test') {
        set_power_pref(1);
        my $client = Test::FakeClient->new(power => 0);
        raw_start($client);
        is(prev_power($client), 0, "79-70 BR4-03 a ($reason): the pre-Connect state (off) is saved");
        Plugins::SpotOn::Connect->releaseConnectClaim($client, $reason);
        is(prev_power($client), undef, "79-70 BR4-03 a ($reason): releaseConnectClaim discards the saved state");
        set_power_pref(undef);
    }

    # b: the normal session end keeps the state and the wait: releaseConnectClaim('inactive') follows the stop
    {
        set_power_pref(1);
        my $client = Test::FakeClient->new(power => 0);
        @Slim::Control::Request::EXECUTED = ();
        raw_start($client);
        raw_end($client);
        Plugins::SpotOn::Connect->releaseConnectClaim($client, 'inactive');
        is(prev_power($client), 0, "79-70 BR4-03 b: releaseConnectClaim('inactive') keeps the saved state (the wait owns it)");
        is(power_off_timers($client), 1, "79-70 BR4-03 b: ... and keeps the wait armed");
        fire_power_off($client, 31);
        is(power_off_dispatched(), 1, "79-70 BR4-03 b: the normal session end still powers off after the wait");
        set_power_pref(undef);
    }

    # c: an armed wait is cancelled when the player goes into Browse (browse-entry release): other playback
    {
        set_power_pref(1);
        my $client = Test::FakeClient->new(power => 0);
        @Slim::Control::Request::EXECUTED = ();
        raw_start($client);
        raw_end($client);
        Plugins::SpotOn::Connect->releaseConnectClaim($client, 'browse-entry');
        is(power_off_timers($client), 0, "79-70 BR4-03 c: a browse-entry release inside the wait kills the timer");
        fire_power_off($client, 60);
        is(power_off_dispatched(), 0, "79-70 BR4-03 c: no power 0 after Browse playback took over");
        set_power_pref(undef);
    }

    # d: the live failure: session A (player off) is lost with the daemon (no stop inactive); a later session B
    # of a player that was ON must not power it off
    {
        set_power_pref(1);
        my $client = Test::FakeClient->new(power => 0);
        @Slim::Control::Request::EXECUTED = ();
        raw_start($client);                           # A: saved off
        ok($discard, '79-70 BR4-03 d: Connect has discardPowerState (the daemon-gone hook)');
        $discard->('Plugins::SpotOn::Connect', $client, 'daemon shutdown') if $discard;
        is(prev_power($client), undef, '79-70 BR4-03 d: the daemon teardown discards the saved state');
        $client->{power} = 1;                         # hours later: the player is switched on for LMS content
        raw_start($client);                           # B: saved on
        is(prev_power($client), 1, '79-70 BR4-03 d: session B saves "on" (no stale off wins)');
        raw_end($client);
        fire_power_off($client, 60);
        is(power_off_dispatched(), 0, '79-70 BR4-03 d: session B of a player that was on is never powered off');
        set_power_pref(undef);
    }

    # e: the hook also drops an armed wait (daemon torn down inside the 30 s)
    {
        set_power_pref(1);
        my $client = Test::FakeClient->new(power => 0);
        @Slim::Control::Request::EXECUTED = ();
        raw_start($client);
        raw_end($client);
        $discard->('Plugins::SpotOn::Connect', $client, 'daemon shutdown') if $discard;
        is(power_off_timers($client), 0, '79-70 BR4-03 e: the hook drops an armed wait');
        is(prev_power($client), undef, '79-70 BR4-03 e: ... and the state');
        # nothing saved, nothing armed: a no-op that does not die
        $discard->('Plugins::SpotOn::Connect', $client, 'daemon shutdown') if $discard;
        is(prev_power($client), undef, '79-70 BR4-03 e: the hook without saved state is a no-op');
        set_power_pref(undef);
    }
}

# 79-70 BR4-R1-01: the 'inactive' release exempts the saved state only when the `stop inactive` handler really took
# it over (an armed wait). Control emits that stop through _emit, which is silent while Connect is switched off for
# the player (enableSpotifyConnect), yet releases with 'inactive' regardless: the saved "was off" would survive into a
# LATER session of a player that was on and power it off.
{
    # f: the emission was dropped (no raw_end), the release says 'inactive': nothing armed -> the state goes
    {
        set_power_pref(1);
        my $client = Test::FakeClient->new(power => 0);
        @Slim::Control::Request::EXECUTED = ();
        raw_start($client);                           # A: saved off; Connect is switched off for the player, A ends
        is(prev_power($client), 0, '79-70 BR4-R1-01 f: the pre-Connect state (off) is saved');
        Plugins::SpotOn::Connect->releaseConnectClaim($client, 'inactive');   # the stop inactive never reached Connect
        is(power_off_timers($client), 0, '79-70 BR4-R1-01 f: no wait is armed');
        is(prev_power($client), undef, "79-70 BR4-R1-01 f: releaseConnectClaim('inactive') without an armed wait discards the saved state");
        $client->{power} = 1;                         # later the switch is on again, the player runs LMS content
        raw_start($client);                           # B: saves on (no stale off wins)
        is(prev_power($client), 1, '79-70 BR4-R1-01 f: session B saves "on"');
        raw_end($client);
        fire_power_off($client, 60);
        is(power_off_dispatched(), 0, '79-70 BR4-R1-01 f: session B of a player that was on is never powered off');
        set_power_pref(undef);
    }

    # g: the normal path (handler ran, wait armed) is untouched, also when the pref is on and the state is "was on"
    {
        set_power_pref(1);
        my $client = Test::FakeClient->new(power => 1);
        raw_start($client);
        raw_end($client);                             # was on: the handler clears the state itself
        Plugins::SpotOn::Connect->releaseConnectClaim($client, 'inactive');
        is(prev_power($client), undef, '79-70 BR4-R1-01 g: a was-on player keeps no state after the normal end');
        is(power_off_timers($client), 0, '79-70 BR4-R1-01 g: ... and arms no wait');
        set_power_pref(undef);
    }
}

# 84.1-08 N7b (D-01(b), browse)
{
    my ($stop_cr) = _lms_listeners_for('stop');
    my $client = Test::FakeClientSong->new(power => 1, isPlaying => 1, song => undef);
    my $ctl    = Test::FakeCtlD02->new(mode => 'browse', client => $client);
    if ($stop_cr) {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl };
        $stop_cr->(Test::FakeRequestD02->new($client));
    }
    is_deeply($ctl->{endForeignLeaveCalls}, ['lms-stop'], "84.1-08 N7b: browse dispatch -- endForeignLeave('lms-stop')");
    is_deeply($ctl->{requestPauseCalls}, [ [1] ], "84.1-08 N7b: browse dispatch -- requestPause(1)");
}

# 84.1-08 N7c (D-01 clarification: a stop in connect stays a session pause)
{
    my ($stop_cr) = _lms_listeners_for('stop');
    my $client = Test::FakeClientSong->new(power => 1, isPlaying => 1, song => undef);
    my $ctl    = Test::FakeCtlD02->new(mode => 'connect', client => $client);
    if ($stop_cr) {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl };
        $stop_cr->(Test::FakeRequestD02->new($client));
    }
    is(scalar(@{ $ctl->{endForeignLeaveCalls} }), 1, "84.1-08 N7c: connect dispatch -- endForeignLeave called once");
    is(scalar(@{ $ctl->{requestPauseCalls} }), 0, "84.1-08 N7c: connect dispatch -- requestPause not called");
}

# 84.1-08 N7d
{
    my @clear_listeners = _lms_listeners_for('playlist', 'clear');
    is(scalar(@clear_listeners), 1, "84.1-08 N7d: exactly one listener matches ('playlist','clear')");
    my ($clear_cr) = @clear_listeners;
    my $client = Test::FakeClientSong->new(power => 1, isPlaying => 1, song => undef);
    my $ctl    = Test::FakeCtlD02->new(mode => 'browse', client => $client);
    if ($clear_cr) {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl };
        $clear_cr->(Test::FakeRequestD02->new($client));
    }
    is_deeply($ctl->{endForeignLeaveCalls}, ['lms-stop'], "84.1-08 N7d: playlist-clear dispatch in browse -- endForeignLeave('lms-stop')");
    is_deeply($ctl->{requestPauseCalls}, [ [1] ], "84.1-08 N7d: playlist-clear dispatch in browse -- requestPause(1)");
}

# 84.1-08 N7e: no subscribe overwrote another
{
    my $entries = scalar(keys %Slim::Control::Request::LISTENERS);
    is($entries, $Slim::Control::Request::SUBSCRIBE_CALLS,
        "84.1-08 N7e: registry entry count equals subscribe call count (no coderef overwrite)");
}

# --- q2k-WR08 W1..W3 (quick 260928-q2k, 84.1-REVIEW.md:55-86): the REAL
# `stop` listener must clear leftConnectForeign only when LMS's playmode
# is not 'play' (WR-08, D-02). W1/W2 replay the review's step 2 -- LMS's
# own internal `['playlist','stop']` on a station change arrives with
# playmode already 'play', so the D-02 hold marker must survive; W3 is
# the control case, a genuine stop (playmode 'stop') still clears it.

# q2k-WR08 W1 (idle, D-02 step 2): playmode 'play' -- marker must survive
{
    my ($stop_cr) = _lms_listeners_for('stop');
    my $client = Test::FakeClientSong->new(power => 1, isPlaying => 1, song => undef);
    my $ctl    = Test::FakeCtlD02->new(mode => 'idle', client => $client, observed => { leftConnectForeign => 1 });
    local $Slim::Player::Source::PLAYMODE = 'play';
    if ($stop_cr) {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl };
        $stop_cr->(Test::FakeRequestD02->new($client));
    }
    is_deeply($ctl->{endForeignLeaveCalls}, [], "q2k-WR08 W1: idle, playmode play -- endForeignLeave NOT called");
    is($ctl->{observed}{leftConnectForeign}, 1, "q2k-WR08 W1: idle, playmode play -- leftConnectForeign marker survives");
    is(scalar(@{ $ctl->{requestPauseCalls} }), 0, "q2k-WR08 W1: idle, playmode play -- requestPause not called");
}

# q2k-WR08 W2 (browse, D-01(b) unchanged): playmode 'play' -- marker must
# survive; requestPause(1) still fires (its own playmode rule, Befund 3,
# not this guard's business)
{
    my ($stop_cr) = _lms_listeners_for('stop');
    my $client = Test::FakeClientSong->new(power => 1, isPlaying => 1, song => undef);
    my $ctl    = Test::FakeCtlD02->new(mode => 'browse', client => $client, observed => { leftConnectForeign => 1 });
    local $Slim::Player::Source::PLAYMODE = 'play';
    if ($stop_cr) {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl };
        $stop_cr->(Test::FakeRequestD02->new($client));
    }
    is_deeply($ctl->{endForeignLeaveCalls}, [], "q2k-WR08 W2: browse, playmode play -- endForeignLeave NOT called");
    is($ctl->{observed}{leftConnectForeign}, 1, "q2k-WR08 W2: browse, playmode play -- leftConnectForeign marker survives");
    is_deeply($ctl->{requestPauseCalls}, [ [1] ], "q2k-WR08 W2: browse, playmode play -- requestPause(1) still called");
}

# q2k-WR08 W3 (control): playmode 'stop' -- genuine LMS stop still clears
# the marker as before
{
    my ($stop_cr) = _lms_listeners_for('stop');
    my $client = Test::FakeClientSong->new(power => 1, isPlaying => 1, song => undef);
    my $ctl    = Test::FakeCtlD02->new(mode => 'idle', client => $client, observed => { leftConnectForeign => 1 });
    local $Slim::Player::Source::PLAYMODE = 'stop';
    if ($stop_cr) {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl };
        $stop_cr->(Test::FakeRequestD02->new($client));
    }
    is_deeply($ctl->{endForeignLeaveCalls}, ['lms-stop'], "q2k-WR08 W3: idle, playmode stop -- endForeignLeave('lms-stop') called");
    is($ctl->{observed}{leftConnectForeign}, undef, "q2k-WR08 W3: idle, playmode stop -- leftConnectForeign marker cleared");
    is(scalar(@{ $ctl->{requestPauseCalls} }), 0, "q2k-WR08 W3: idle, playmode stop -- requestPause not called");
}

# 84.1-08 N7f
my $power_listeners_before_shutdown = scalar(_lms_listeners_for('power'));
Plugins::SpotOn::Connect->shutdown;
{
    my @stop_listeners  = _lms_listeners_for('stop');
    my @clear_listeners = _lms_listeners_for('playlist', 'clear');
    my @power_listeners = _lms_listeners_for('power');
    # 79-70 BR4-02 g: shutdown unsubscribes the power listener symmetrically (LMS keys %listeners by coderef)
    is($power_listeners_before_shutdown, 1, "79-70 BR4-02 g: the power listener is registered before shutdown");
    is(scalar(@power_listeners), 0, "79-70 BR4-02 g: after shutdown no listener matches ('power')");
    is(scalar(@stop_listeners), 0, "84.1-08 N7f: after shutdown no listener matches ('stop')");
    is(scalar(@clear_listeners), 0, "84.1-08 N7f: after shutdown no listener matches ('playlist','clear')");
}


# ==================================================================
# 84-02 (cluster 4, D-21): the LMS clock after an app `next`.
#
# Frozen mechanism (todo connect-app-skip-lms-uhr-negativer-startoffset,
# 2026-09-24 23:45:18.7586..7672; also 84-01's L1 runs: `adjusted startOffset
# to -13.14 / -12.82` right after every early boundary): the Soloist `change`
# handler dispatches `playlist play spoton://track:<new>`; the daemon's zero
# `seek` echo arrives 8 ms later, when LMS already holds the NEW song object
# but squeezelite still reports the OLD stream's elapsed (87.5 s).
# `startOffset = position - elapsed` = -87.5 made the clock sit at 0.0 for
# ~88 s. LMS clock = song->startOffset + songElapsedSeconds, clamped at 0
# (StreamingController.pm:1719-1747); songElapsedSeconds counts from the
# CURRENT stream start, so a value larger than the time since the new stream
# was dispatched cannot belong to it.
#
# C4-a  (RED pre-fix)  seek echo 0.000 after a Soloist change, stale elapsed 87.5
#                      -> startOffset >= 0 (expected 0; pre-fix -87.5)
# C4-a2 (RED pre-fix)  the same with a `resume` echo (the verb sequence at a
#                      normal boundary is seek,resume)
# C4-b  (guard only)   resume P=120 right after a (re)start, elapsed 0.4 -> P - 0.4
# C4-c  (RED pre-fix)  transfer-in: `start` carries the app position (Control
#                      passes anchor->{position_ms}); the first clock read is P
# C4-c2 (RED pre-fix)  the same while the player still reports the previous
#                      session's stream elapsed (61 s)
# C4-l  (guard only)   librespot entry (no Soloist dispatch marker): the old
#                      arithmetic is unchanged -- elapsed 87.5 stays subtracted
# ==================================================================

package Plugins::SpotOn::Unified::SoloistDaemon;
sub new         { return bless {}, shift; }
sub alive       { return 1; }
sub _streamPort { return 4711; }

package Test::FakeClientSong;
sub playPoint { return undef; }   # the Soloist change handler resets it

package Test::FakeTrackC4;
sub new { my ($class, $url) = @_; return bless { url => $url }, $class; }
sub url { return $_[0]->{url}; }

package Test::FakeSongC4;
sub new {
    my ($class, %a) = @_;
    return bless { so => ($a{so} // 0), url => ($a{url} // 'spoton://track:NEWNEWNEWNEWNEWNEWNEWN') }, $class;
}
sub startOffset { my $self = shift; $self->{so} = shift if @_; return $self->{so}; }
sub track       { return Test::FakeTrackC4->new($_[0]->{url}); }
sub streamUrl   { return $_[0]->{url}; }
sub pluginData  { return { title => 'live' }; }

package main;

my $c4_soloist = Plugins::SpotOn::Unified::SoloistDaemon->new;

sub c4_client {
    my (%a) = @_;
    my $client = Test::FakeClientSong->new(power => 1, isPlaying => 1, song => $a{song}, elapsed => $a{elapsed});
    Plugins::SpotOn::Connect->bindConnectClaim($client, 'transfer');
    return $client;
}

sub c4_change {
    my ($client) = @_;
    no warnings 'redefine';
    local *Plugins::SpotOn::Unified::DaemonManager::helperForClient = sub { $c4_soloist };
    @Slim::Control::Request::EXECUTED = ();
    Plugins::SpotOn::Connect::_connectEvent(
        Test::FakeRequest->new($client, _cmd => 'change', _p2 => '5Awt99LSbIaTmWkoOFhP03', _p3 => '1bcCUnCiOttYRh7AfoihFH'));
}

sub c4_play_dispatched {
    return grep {
        $_->{cmd} && ref($_->{cmd}) eq 'ARRAY' && ($_->{cmd}[0] // '') eq 'playlist' && ($_->{cmd}[1] // '') eq 'play'
    } @Slim::Control::Request::EXECUTED;
}

# --- C4-a ---
{
    my $old    = Test::FakeSongC4->new(url => 'spoton://track:1bcCUnCiOttYRh7AfoihFH');
    my $client = c4_client(song => $old, elapsed => 87.5);
    c4_change($client);
    is(scalar(c4_play_dispatched()), 1, 'C4-a setup: the Soloist change dispatched exactly one playlist play');
    my $new = Test::FakeSongC4->new(url => 'spoton://track:5Awt99LSbIaTmWkoOFhP03');   # LMS opened the new Song
    $client->{song} = $new;
    seek_echo($client, '0.000');
    cmp_ok($new->startOffset, '>=', 0,
        'C4-a: seek echo 0.000 after a change, player still reporting the old stream\'s elapsed 87.5 -> startOffset not negative');
    is(sprintf('%.2f', $new->startOffset), '0.00',
        'C4-a: the new song\'s clock starts at 0 (startOffset 0; pre-fix -87.50)');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- C4-a2 ---
{
    my $old    = Test::FakeSongC4->new(url => 'spoton://connect-1790000000000');
    my $client = c4_client(song => $old, elapsed => 87.5);
    c4_change($client);
    my $new = Test::FakeSongC4->new(url => 'spoton://connect-1790000000001');
    $client->{song} = $new;
    Plugins::SpotOn::Connect::_connectEvent(
        Test::FakeRequest->new($client, _cmd => 'resume', _p2 => '5Awt99LSbIaTmWkoOFhP03', _p3 => '0.000'));
    cmp_ok($new->startOffset, '>=', 0,
        'C4-a2: resume echo 0.000 after a change with the old stream\'s elapsed 87.5 -> startOffset not negative');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- C4-b (guard only): a plausible elapsed (0.4 s into a just-(re)started stream) is still subtracted ---
{
    my $old    = Test::FakeSongC4->new(url => 'spoton://connect-1790000000000');
    my $client = c4_client(song => $old, elapsed => 0.4);
    c4_change($client);
    my $new = Test::FakeSongC4->new(url => 'spoton://connect-1790000000001');
    $client->{song} = $new;
    Plugins::SpotOn::Connect::_connectEvent(
        Test::FakeRequest->new($client, _cmd => 'resume', _p2 => '5Awt99LSbIaTmWkoOFhP03', _p3 => '120.000'));
    is(sprintf('%.2f', $new->startOffset), '119.60',
        'C4-b (guard only): resume P=120 at stream elapsed 0.4 -> startOffset 119.60 (unchanged arithmetic)');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- C4-l (guard only): librespot entry, no Soloist dispatch marker -> old arithmetic ---
{
    my $song   = Test::FakeSongC4->new(so => 0);
    my $client = c4_client(song => $song, elapsed => 87.5);
    seek_echo($client, '0.000');
    is(sprintf('%.2f', $song->startOffset), '-87.50',
        'C4-l (guard only): no Soloist dispatch marker (librespot repeating stream) -> startOffset = position - elapsed, unchanged');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- C4-r (RED pre-fix): the reactivation transfer-in (seek + resume, LMS holds no song yet): the
# `seek` echo finds no song to adjust and is dropped; the `resume` re-entry dispatches the
# playlist play WITHOUT its position (live 2026-09-30 11:59:30.289, l2-proof empty run:
# verbs seek,resume, POS_LMS_FIRST_S=0 while the app was at 47 s). The re-entry hands the
# position to _onNewSong exactly like `start` does. ---
{
    my $client = c4_client(song => undef, elapsed => 0);
    $client->pluginData(connectPrevPower => 0);
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Unified::DaemonManager::helperForClient = sub { $c4_soloist };
        seek_echo($client, '47.000');        # no song: nothing to adjust, nothing stored
        @Slim::Control::Request::EXECUTED = ();
        Plugins::SpotOn::Connect::_connectEvent(
            Test::FakeRequest->new($client, _cmd => 'resume', _p2 => '7jmHyHMEqm9MJWiMAneF05', _p3 => '47.000'));
    }
    is(scalar(c4_play_dispatched()), 1, 'C4-r setup: the resume re-entry dispatched exactly one playlist play');
    my $new = Test::FakeSongC4->new(url => 'spoton://track:7jmHyHMEqm9MJWiMAneF05');
    $client->{song} = $new;
    my $ctl = Test::FakeCtlD02->new(mode => 'connect', client => $client);
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Unified::DaemonManager::helperForClient = sub { $c4_soloist };
        local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl };
        Plugins::SpotOn::Connect::_onNewSong(Test::FakeRequestD02->new($client));
    }
    cmp_ok(abs($new->startOffset - 47), '<=', 1.0,
        'C4-r: the resume re-entry hands the app position 47 s to the new song\'s clock (got ' . sprintf('%.2f', $new->startOffset) . '; pre-fix 0)');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# ==================================================================
# 84-26 F-24-2 Connect (C6, 84-24): a transfer-in after away-and-back resumed at LMS's stale
# `resumeTime` (31.2 s) instead of the daemon's 53.4 s. The resume branch unpaused a PAUSED-IDLE
# player (stream gone) with a plain ['pause', 0]; StreamingController's `_JumpOrResume` (the IDLE
# column of the Pause/Resume rows, SC:138/:145) turns that into a seek to `resumeTime`, and the seek
# chain forwarded the LMS-originated figure to the daemon as a user seek. Repair: set LMS's resume
# position to the daemon's BEFORE the unpause (controller->jumpToTime while PAUSED -> `_JumpPaused`
# sets resumeTime, SC:166/:1051-1090), and skip the stale startOffset write on that path. Excluded:
# playing/streaming players (the live unpause, `_Resume` column), no/sub-second position, and
# PAUSED-TRACKWAIT (a queued next song). Sibling: the change handler's unpause on the same state is
# skipped for the Soloist backend (the `playlist play` that follows re-opens the new title).
# ==================================================================
sub f242_client {
    my (%a) = @_;
    my $client = Test::FakeClientSong->new(
        power => 1, isPlaying => ($a{playing} ? 1 : 0), paused => ($a{paused} // 1),
        song => $a{song}, elapsed => ($a{elapsed} // 28.195),
        controller => Test::FakeController->new(%{ $a{ctl} || {} }),
    );
    Plugins::SpotOn::Connect->bindConnectClaim($client, 'transfer');
    return $client;
}

sub f242_resume {
    my ($client, $position) = @_;
    @Slim::Control::Request::EXECUTED = ();
    @Test::FakeController::JUMPS      = ();
    @Slim::Utils::Log::LINES          = ();
    Plugins::SpotOn::Connect::_connectEvent(
        Test::FakeRequest->new($client, _cmd => 'resume', _p2 => '5Awt99LSbIaTmWkoOFhP03', _p3 => $position));
}

sub f242_song { return Test::FakeSongC4->new(url => 'spoton://connect-1790000000001', so => 0); }

# Fall A: paused client, stream gone, a paused song at elapsed 28.195, resume at 53.386 -> one jumpToTime(53.386)
# BEFORE the single ['pause', 0]
{
    my $client = f242_client(song => f242_song());
    f242_resume($client, '53.386');
    is(scalar(@Test::FakeController::JUMPS), 1, '84-26 F-24-2 Connect Fall A: exactly one jumpToTime call');
    is($Test::FakeController::JUMPS[0][0], '53.386', '84-26 F-24-2 Connect Fall A: LMS resume position = the daemon position');
    is($Test::FakeController::JUMPS[0][1], 0, '84-26 F-24-2 Connect Fall A: the jump precedes every dispatched request (EXECUTED count 0)');
    is(scalar(pause_unpause_dispatched()), 1, '84-26 F-24-2 Connect Fall A: the unpause is still dispatched exactly once, after the jump');
    is(scalar(grep { /resume while LMS paused with the stream gone/ } @Slim::Utils::Log::LINES), 1,
        '84-26 F-24-2 Connect Fall A: one INFO line names the jump');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# Fall B (guard): a playing client -- no jump, the unpause as today
{
    my $client = f242_client(song => f242_song(), paused => 0, playing => 1);
    f242_resume($client, '53.386');
    is(scalar(@Test::FakeController::JUMPS), 0, '84-26 F-24-2 Connect Fall B: a playing client never jumps');
    is(scalar(pause_unpause_dispatched()), 1, '84-26 F-24-2 Connect Fall B: the unpause as today');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# Fall C (guard): paused but the stream is alive (PAUSED-STREAMING: the live unpause, `_Resume` column) -- no jump
{
    my $client = f242_client(song => f242_song(), ctl => { streaming => 1 });
    f242_resume($client, '53.386');
    is(scalar(@Test::FakeController::JUMPS), 0, '84-26 F-24-2 Connect Fall C: paused with a live stream never jumps');
    is(scalar(pause_unpause_dispatched()), 1, '84-26 F-24-2 Connect Fall C: the unpause as today');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# Fall D (guard): no position carried -- no jump
{
    my $client = f242_client(song => f242_song());
    f242_resume($client, '');
    is(scalar(@Test::FakeController::JUMPS), 0, '84-26 F-24-2 Connect Fall D: without a position there is nothing to jump to');
    is(scalar(pause_unpause_dispatched()), 1, '84-26 F-24-2 Connect Fall D: the unpause as today');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# Fall E: the stale startOffset write (position - the OLD stream's elapsed) is skipped when the jump was taken
{
    my $song   = f242_song();
    my $client = f242_client(song => $song);
    is($song->startOffset, 0, '84-26 F-24-2 Connect Fall E setup: startOffset 0 before the event');
    f242_resume($client, '53.386');
    is($song->startOffset, 0, '84-26 F-24-2 Connect Fall E: startOffset UNCHANGED after the event (today 53.386 - 28.195 = 25.191)');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# Fall F (guard): PAUSED-TRACKWAIT shape -- the controller holds a queued NEXT song (streamingSong != playingSong): no jump
{
    my $playing  = f242_song();
    my $queued   = Test::FakeSongC4->new(url => 'spoton://track:NEXTNEXTNEXTNEXTNEXTNEX');
    my $client   = f242_client(song => $playing, ctl => { streamingSong => $queued, playingSong => $playing });
    f242_resume($client, '53.386');
    is(scalar(@Test::FakeController::JUMPS), 0, '84-26 F-24-2 Connect Fall F: a queued next song (TRACKWAIT shape) never jumps');
    is(scalar(pause_unpause_dispatched()), 1, '84-26 F-24-2 Connect Fall F: the unpause as today');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# Fall H (the floor, guard against a `> 0` implementation): a sub-second reset figure never jumps (jumpToTime(0.112) would restart the title)
{
    my $client = f242_client(song => f242_song());
    f242_resume($client, '0.112');
    is(scalar(@Test::FakeController::JUMPS), 0, '84-26 F-24-2 Connect Fall H: a sub-second position (below the 1000 ms floor) never jumps');
    is(scalar(pause_unpause_dispatched()), 1, '84-26 F-24-2 Connect Fall H: the unpause as today');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# Fall G (the change-handler sibling): a `change` on a paused Soloist client with the stream gone and no remembered
# Spotify-side pause -- the unpause is skipped (the `playlist play` re-opens the NEW title), exactly one `playlist play`
{
    my $old    = Test::FakeSongC4->new(url => 'spoton://track:1bcCUnCiOttYRh7AfoihFH');
    my $client = f242_client(song => $old);
    @Test::FakeController::JUMPS = ();
    @Slim::Utils::Log::LINES     = ();
    c4_change($client);
    is(scalar(pause_unpause_dispatched()), 0, '84-26 F-24-2 Connect Fall G: the change handler does not unpause a paused Soloist client with the stream gone');
    is(scalar(c4_play_dispatched()), 1, '84-26 F-24-2 Connect Fall G: exactly one playlist play re-opens the new title');
    is(scalar(grep { /change while LMS paused with the stream gone/ } @Slim::Utils::Log::LINES), 1,
        '84-26 F-24-2 Connect Fall G: one INFO line names the skip');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# Fall G2 (90.1 review WR-01 changed this guard): the same change while LMS is merely STOPPED (not paused) on another
# spoton://track: entry. `pause 0` on a stopped player is LMS's `playlist jump <playingSongIndex>` (Commands.pm), which
# re-opens the STALE entry; its getNextTrack names another title than the daemon's and Control hands the session to
# browse. For the per-track backend the `playlist play` below opens the new title by itself, so no unpause.
{
    my $old    = Test::FakeSongC4->new(url => 'spoton://track:1bcCUnCiOttYRh7AfoihFH');
    my $client = f242_client(song => $old, paused => 0);
    @Slim::Utils::Log::LINES = ();
    c4_change($client);
    is(scalar(pause_unpause_dispatched()), 0, '90.1 WR-01 Connect Fall G2: a stopped (not paused) Soloist client is not unpaused (no jump to the stale entry)');
    my @plays = c4_play_dispatched();
    is(scalar(@plays), 1, '90.1 WR-01 Connect Fall G2: exactly one playlist play opens the new title');
    is($plays[0] && $plays[0]{cmd}[2], 'spoton://track:5Awt99LSbIaTmWkoOFhP03', '90.1 WR-01 Connect Fall G2: ... the new title, not the stale entry');
    is(scalar(grep { /change while LMS stopped -- unpause skipped/ } @Slim::Utils::Log::LINES), 1,
        '90.1 WR-01 Connect Fall G2: one INFO line names the skip');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# 90.1 review WR-01: the adopted session after an LMS restart (claim bound as `reconnect`, LMS stopped on the stale
# entry OLD, the 'restored' start suppressed): the frame's own `change A1 OLD` is the first verb LMS sees. No `pause 0`,
# one `playlist play` of A1.
{
    my $old    = Test::FakeSongC4->new(url => 'spoton://track:1bcCUnCiOttYRh7AfoihFH');
    my $client = Test::FakeClientSong->new(power => 1, isPlaying => 0, paused => 0, song => $old, elapsed => 0,
        controller => Test::FakeController->new());
    Plugins::SpotOn::Connect->bindConnectClaim($client, 'reconnect');
    c4_change($client);
    is(scalar(pause_unpause_dispatched()), 0, '90.1 WR-01 Connect (adopted, LMS restart): no `pause 0` on the player stopped on the stale entry');
    my @plays = c4_play_dispatched();
    is(scalar(@plays), 1, '90.1 WR-01 Connect (adopted, LMS restart): exactly one playlist play');
    is($plays[0] && $plays[0]{cmd}[2], 'spoton://track:5Awt99LSbIaTmWkoOFhP03', '90.1 WR-01 Connect (adopted, LMS restart): ... of the new title');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# 90.1 review WR-01 guard: the librespot path on a stopped (not paused) client keeps its unpause (its repeating
# `connect-<ts>` stream needs the re-open; connectEntry is not pertrack)
{
    my $old    = Test::FakeSongC4->new(url => 'spoton://connect-1790000000000');
    my $client = f242_client(song => $old, paused => 0);
    @Slim::Control::Request::EXECUTED = ();
    Plugins::SpotOn::Connect::_connectEvent(
        Test::FakeRequest->new($client, _cmd => 'change', _p2 => '5Awt99LSbIaTmWkoOFhP03', _p3 => '1bcCUnCiOttYRh7AfoihFH'));
    is(scalar(pause_unpause_dispatched()), 1, '90.1 WR-01 Connect guard: a stopped librespot client is unpaused as today');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# 90.1 review WR-03 (a): a Don't Stop the Music timer armed during Browse (DSTM's onPlaylistChange, half the remaining
# time of a one-title play) would fire into the Connect session: LMS's dontStopTheMusic does not ask the conflict hook,
# it calls the provider, and an empty answer appends `randomplay://track`. Every session entry binds the claim, so the
# bind kills DSTM's pending timer for the (master) client. Other timers of the client stay.
{
    no warnings 'once';
    *Slim::Plugin::DontStopTheMusic::Plugin::dontStopTheMusic = sub { 1 }
        unless defined &Slim::Plugin::DontStopTheMusic::Plugin::dontStopTheMusic;
    my $client = Test::FakeClientSong->new(power => 1, isPlaying => 0, paused => 0,
        song => Test::FakeSongC4->new(url => 'spoton://track:1bcCUnCiOttYRh7AfoihFH'), elapsed => 0,
        controller => Test::FakeController->new());
    my $other  = sub { 1 };
    @Slim::Utils::Timers::TIMERS = ();
    Slim::Utils::Timers::setTimer($client, time() + 90, \&Slim::Plugin::DontStopTheMusic::Plugin::dontStopTheMusic);
    Slim::Utils::Timers::setTimer($client, time() + 90, $other);
    Plugins::SpotOn::Connect->bindConnectClaim($client, 'app-wake');
    is(scalar(grep { $_->[0] == $client && $_->[2] == \&Slim::Plugin::DontStopTheMusic::Plugin::dontStopTheMusic } @Slim::Utils::Timers::TIMERS), 0,
        '90.1 WR-03 Connect: the claim bind kills the pending Don\'t Stop the Music timer of the player');
    is(scalar(grep { $_->[0] == $client && $_->[2] == $other } @Slim::Utils::Timers::TIMERS), 1,
        '90.1 WR-03 Connect: ... and no other timer of the player');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
    @Slim::Utils::Timers::TIMERS = ();
}

# Fall G3 (guard): a paused client but the stream is alive -- the unpause as today
{
    my $old    = Test::FakeSongC4->new(url => 'spoton://track:1bcCUnCiOttYRh7AfoihFH');
    my $client = f242_client(song => $old, ctl => { streaming => 1 });
    c4_change($client);
    is(scalar(pause_unpause_dispatched()), 1, '84-26 F-24-2 Connect Fall G3: a paused client with a live stream is unpaused as today');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# Fall G4 (guard): no new track id (empty _p2) -- no `playlist play` follows, so the unpause stays
{
    my $old    = Test::FakeSongC4->new(url => 'spoton://track:1bcCUnCiOttYRh7AfoihFH');
    my $client = f242_client(song => $old);
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Unified::DaemonManager::helperForClient = sub { $c4_soloist };
        @Slim::Control::Request::EXECUTED = ();
        Plugins::SpotOn::Connect::_connectEvent(
            Test::FakeRequest->new($client, _cmd => 'change', _p2 => '', _p3 => '1bcCUnCiOttYRh7AfoihFH'));
    }
    is(scalar(pause_unpause_dispatched()), 1, '84-26 F-24-2 Connect Fall G4: without a new track id the unpause stays');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# Fall G5 (guard): the librespot path (no Soloist helper) stays byte-identical -- its repeating stream needs the re-open
{
    my $old    = Test::FakeSongC4->new(url => 'spoton://connect-1790000000000');
    my $client = f242_client(song => $old);
    @Slim::Control::Request::EXECUTED = ();
    Plugins::SpotOn::Connect::_connectEvent(
        Test::FakeRequest->new($client, _cmd => 'change', _p2 => '5Awt99LSbIaTmWkoOFhP03', _p3 => '1bcCUnCiOttYRh7AfoihFH'));
    is(scalar(pause_unpause_dispatched()), 1, '84-26 F-24-2 Connect Fall G5: the librespot path unpauses as today');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- C4-c / C4-c2: transfer-in display half ---
for my $case ([ 'C4-c', 0 ], [ 'C4-c2', 61 ]) {
    my ($name, $elapsed) = @$case;
    my $client = c4_client(song => undef, elapsed => $elapsed);
    $client->pluginData(connectPrevPower => 0);
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Unified::DaemonManager::helperForClient = sub { $c4_soloist };
        @Slim::Control::Request::EXECUTED = ();
        Plugins::SpotOn::Connect::_connectEvent(
            Test::FakeRequest->new($client, _cmd => 'start', _p2 => '1G391cbiT3v3Cywg8T7DM1', _p3 => '44.600'));
    }
    is(scalar(c4_play_dispatched()), 1, "$name setup: the start dispatched exactly one playlist play");
    my $new = Test::FakeSongC4->new(url => 'spoton://track:1G391cbiT3v3Cywg8T7DM1');
    $client->{song} = $new;
    my $ctl = Test::FakeCtlD02->new(mode => 'connect', client => $client);
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Unified::DaemonManager::helperForClient = sub { $c4_soloist };
        local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl };
        Plugins::SpotOn::Connect::_onNewSong(Test::FakeRequestD02->new($client));
    }
    my $clock = $new->startOffset + 0;   # first LMS clock read: the new stream has played 0 s
    cmp_ok(abs($clock - 44.6), '<=', 1.0,
        "$name: first clock read equals the app position 44.6 within 1 s (got " . sprintf('%.2f', $clock) . "; pre-fix 0)");
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# ==================================================================
# 84-17 Task 1 (tracer): the audio shim's own classification of a title
# change (`via=live|departed|none|timeout|unknown`, read by Soloist::Control
# from the POST /boundary reply) arrives as the `change`'s 4th positional
# (`_p4`); Control marks the seek that echoes a just-changed item `deferred`
# (`_p4` of `seek`). In THIS task Connect only LOGS both and behaves exactly
# as before; the hold on `live` and the dropping of `deferred` positions
# are Task 2 (these cases flip there: C-a and C-c are marked below).
#
# C-a  (UPDATED in Task 2)           change with _p4=live logs `via=live`; it no longer
#                                    issues the immediate `playlist play` (the hold, H-a)
# C-b  (guard)                       change without _p4 (librespot path) logs
#                                    `via=none` and issues `playlist play`
# C-c  (updated in Task 2)           seek with _p4=deferred is logged as such; handled as
#                                    today while NO hold is open (dropped during a hold: H-e)
# ==================================================================
sub c84_17_lines { return grep { /Track change:|marked deferred/ } @Slim::Utils::Log::LINES; }

# --- C-a ---
{
    # 84-17 Task 2: this guard FLIPPED -- a `live` change is now held (no
    # immediate `playlist play`, see H-a); the via is logged as before.
    my $old    = Test::FakeSongH->new(url => 'spoton://track:1bcCUnCiOttYRh7AfoihFH', duration => 200);
    my $client = c4_client(song => $old, elapsed => 87.5);
    @Slim::Utils::Log::LINES = ();
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Unified::DaemonManager::helperForClient = sub { $c4_soloist };
        @Slim::Control::Request::EXECUTED = ();
        Plugins::SpotOn::Connect::_connectEvent(
            Test::FakeRequest->new($client, _cmd => 'change', _p2 => '5Awt99LSbIaTmWkoOFhP03', _p3 => '1bcCUnCiOttYRh7AfoihFH', _p4 => 'live'));
    }
    my @l = c84_17_lines();
    is(scalar(@l), 1, '84-17 C-a: exactly one `Track change:` line');
    like($l[0], qr/^Track change: 1bcCUnCiOttYRh7AfoihFH -> 5Awt99LSbIaTmWkoOFhP03 via=live$/,
        '84-17 C-a: a change with _p4=live logs the via');
    is(scalar(c4_play_dispatched()), 0,
        '84-17 C-a (updated in Task 2): a `live` change no longer issues the immediate `playlist play` (the hold, H-a)');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
    @Slim::Utils::Timers::TIMERS = () if @Slim::Utils::Timers::TIMERS;
}

# --- C-b ---
{
    my $old    = Test::FakeSongC4->new(url => 'spoton://track:1bcCUnCiOttYRh7AfoihFH');
    my $client = c4_client(song => $old, elapsed => 0.4);
    @Slim::Utils::Log::LINES = ();
    c4_change($client);    # no _p4: the librespot path / a nachziehen re-emit
    my @l = c84_17_lines();
    like($l[0] // '', qr/^Track change: 1bcCUnCiOttYRh7AfoihFH -> 5Awt99LSbIaTmWkoOFhP03 via=none$/,
        '84-17 C-b: a change without _p4 logs `via=none`');
    is(scalar(c4_play_dispatched()), 1, '84-17 C-b (guard): a change without _p4 issues `playlist play` (librespot path unchanged)');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- C-c ---
{
    my $song   = Test::FakeSongC4->new(so => 0);
    my $client = c4_client(song => $song, elapsed => 10);
    @Slim::Utils::Log::LINES = ();
    Plugins::SpotOn::Connect::_connectEvent(
        Test::FakeRequest->new($client, _cmd => 'seek', _p2 => '12.500', _p4 => 'deferred'));
    my @l = c84_17_lines();
    is(scalar(grep { /marked deferred/ } @l), 1, '84-17 C-c: a seek with _p4=deferred is logged as such');
    is(sprintf('%.2f', $song->startOffset), '2.50',
        '84-17 C-c (updated in Task 2): with NO hold open a `deferred` seek is still handled as today (startOffset = position - elapsed); dropping it needs an open hold, see H-e');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}


# ==================================================================
# 84-17 Task 2 -- the hold on `via=live` (shape B), driven against the REAL
# Connect.pm handlers. Shape and rules: 84-L1-ATTRIBUTION.md
# `## 84-17 hold design`.
#
# A `live` change (the audio shim saw the OLD title still streaming = a
# natural end) must NOT issue `playlist play` (that is what makes LMS `_Stop`
# and the player flush the 12-37 s tail it still holds): the new title is
# inserted as the NEXT playlist entry (`playlist insert`), LMS advances by
# itself, the newsong of the deferred item closes the hold and prunes the old
# entry by its recorded index. Everything else keeps today's immediate path.
#
# H-a  hold: no `playlist play`, `playlist insert <new>`, `hold opened` line,
#      the playing song's startOffset untouched (the change handler's own
#      reset is skipped), the newsong closes it: `playlist delete <idx>`,
#      new song at 0 untouched by anything seen during the hold
# H-b  (guard) departed/none/unknown/timeout/absent -> immediate `playlist play`
# H-c  cancellation set, and what does NOT cancel
# H-d  the safety timer: ONE rule, fixed precedence d1, d4, d3, d2 (the clock
#      is never read)
# H-e  a frame far ahead of the audible end also defers; every `seek ...
#      deferred` and `resume <deferredId> <pos>` is dropped, never written
# H-g  a `change` without via (a nachziehen re-emit) cancels the hold, no
#      second hold, immediate `playlist play`
# H-i  the hold only when LMS's own advance will open the deferred item
#
# The harness: a Timers recorder with fire helpers, a Time::HiRes::time
# override (the cap/re-check/ceiling tests advance time by firing the
# recorded timers), a Slim::Player::Playlist stub (settable repeat, entries),
# Slim::Player::Source::playingSongIndex/playmode, and a recording fake
# Control carrying the HOLD_* constants and clearHold.
# ==================================================================

# The Timers recorder is installed at RUNTIME below (the stub module is
# loaded by Connect.pm's `use` before this code runs; a compile-time sub
# here would be clobbered by it).
{
    no warnings 'redefine';
    @Slim::Utils::Timers::TIMERS = ();
    *Slim::Utils::Timers::setTimer   = sub { my ($obj, $when, $cb, @a) = @_; push @Slim::Utils::Timers::TIMERS, [ $obj, $when, $cb, @a ]; return; };
    *Slim::Utils::Timers::killTimers = sub { my ($obj, $cb) = @_; @Slim::Utils::Timers::TIMERS = grep { !($_->[0] == $obj && $_->[2] == $cb) } @Slim::Utils::Timers::TIMERS; return; };
}

{
    package Slim::Player::Playlist;
    our @ENTRIES;
    our $REPEAT = 0;
    sub repeat { return $REPEAT; }
    sub shuffle { return 0; }
    sub song {
        my ($c, $i) = @_;
        return undef unless defined $ENTRIES[$i];
        return Test::HoldEntry->new($ENTRIES[$i]);
    }

    package Test::HoldEntry;
    sub new { my ($class, $url) = @_; return bless { url => $url }, $class; }
    sub url { return $_[0]->{url}; }

    package Slim::Player::Source;
    our $INDEX = 0;
    our $STREAMING;
    sub playingSongIndex { return $INDEX; }
    sub streamingSongIndex { return defined $STREAMING ? $STREAMING : $INDEX; }
    sub songTime { return 0; }

    package Plugins::SpotOn::Soloist::Control;
    sub HOLD_CAP_S     () { 60 }
    sub HOLD_RECHECK_S () { 5 }
    sub HOLD_MAX_S     () { 180 }

    package Test::FakeSongH;
    sub new {
        my ($class, %a) = @_;
        return bless { so => ($a{so} // 0), url => $a{url}, duration => $a{duration} }, $class;
    }
    sub startOffset { my $self = shift; $self->{so} = shift if @_; return $self->{so}; }
    sub track       { return Test::FakeTrackC4->new($_[0]->{url}); }
    sub streamUrl   { return $_[0]->{url}; }
    sub pluginData  { return { title => 'live' }; }
    sub duration    { return $_[0]->{duration}; }

    package Test::FakeCtlH;
    our @ISA = ('Test::FakeCtlD02');
    sub new {
        my ($class, %a) = @_;
        my $self = Test::FakeCtlD02::new($class, %a);
        $self->{clearHoldCalls} = [];
        $self->{skipCalls}      = [];
        $self->{observed}       = { track => "spotify:track:5Awt99LSbIaTmWkoOFhP03" };
        return $self;
    }
    sub observed       { return $_[0]->{observed}; }
    sub clearHold      { my ($self, @a) = @_; push @{ $self->{clearHoldCalls} }, [ @a ]; return; }
    sub requestSkip    { my ($self, @a) = @_; push @{ $self->{skipCalls} }, [ @a ]; return 1; }
    sub requestRestart { return 0; }

    package Test::FakeRequestH;
    sub new {
        my ($class, $client, %p) = @_;
        return bless { client => $client, params => { %p }, source => undef }, $class;
    }
    sub client   { return $_[0]->{client}; }
    sub source   { return $_[0]->{source}; }
    sub getParam { return $_[0]->{params}{ $_[1] }; }
    sub isCommand { return 0; }
}

my $H_NOW = 1_790_000_000.0;
my $H_REAL_TIME = \&Time::HiRes::time;
{
    no warnings 'redefine';
    *Time::HiRes::time = sub { return $H_NOW; };
}

my $H_CTL;
my $H_OLD = '1bcCUnCiOttYRh7AfoihFH';
my $H_NEW = '5Awt99LSbIaTmWkoOFhP03';
my $H_NEX = '7jmHyHMEqm9MJWiMAneF05';

# h_setup(%o) -> ($client, $ctl, $old): a Connect session on a Soloist player,
# the OLD title playing (duration 200 s unless told otherwise).
sub h_setup {
    my (%o) = @_;
    my $old = Test::FakeSongH->new(
        url      => "spoton://track:$H_OLD",
        so       => ($o{so} // 12.34),
        duration => (exists $o{duration} ? $o{duration} : 200),
    );
    my $client = Test::FakeClientSong->new(power => 1, isPlaying => ($o{isPlaying} // 1), song => $old, elapsed => ($o{elapsed} // 10));
    Plugins::SpotOn::Connect->bindConnectClaim($client, 'transfer');
    $client->pluginData(connectPrevPower => 0);
    $client->pluginData(connectSessionPaused => 0);
    my $ctl = Test::FakeCtlH->new(mode => 'connect', client => $client);
    $H_CTL = $ctl;
    @Slim::Utils::Timers::TIMERS    = ();
    @Slim::Control::Request::EXECUTED = ();
    @Slim::Player::Playlist::ENTRIES  = ("spoton://track:$H_OLD");
    $Slim::Player::Playlist::REPEAT   = ($o{repeat} // 0);
    $Slim::Player::Source::INDEX      = 0;
    $Slim::Player::Source::STREAMING  = undef;
    $Slim::Player::Source::PLAYMODE   = 'play';
    @Slim::Utils::Log::LINES          = ();
    $H_NOW = 1_790_000_000.0;
    return ($client, $ctl, $old);
}

# h_event($client, $ctl, \&handler, %params) -- ONE real handler call with the
# Soloist helper and the fake Control in place.
sub h_event {
    my ($client, $ctl, $code, %p) = @_;
    no warnings 'redefine';
    local *Plugins::SpotOn::Unified::DaemonManager::helperForClient = sub { $c4_soloist };
    local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl };
    my $req = Test::FakeRequestH->new($client, %p);
    $code->($req);
}

sub h_connect { my ($c, $k, %p) = @_; h_event($c, $k, \&Plugins::SpotOn::Connect::_connectEvent, %p); }

sub h_change {
    my ($c, $k, $new, $via) = @_;
    h_connect($c, $k, _cmd => 'change', _p2 => $new, _p3 => $H_OLD, (defined $via ? (_p4 => $via) : ()));
}

sub h_cmds {
    my ($pred) = @_;
    return grep {
        $_->{cmd} && ref($_->{cmd}) eq 'ARRAY' && $pred->(@{ $_->{cmd} })
    } @Slim::Control::Request::EXECUTED;
}
sub h_plays   { return h_cmds(sub { ($_[0] // '') eq 'playlist' && ($_[1] // '') eq 'play' }); }
sub h_inserts { return h_cmds(sub { ($_[0] // '') eq 'playlist' && ($_[1] // '') eq 'insert' }); }
sub h_deletes { return h_cmds(sub { ($_[0] // '') eq 'playlist' && ($_[1] // '') eq 'delete' }); }
sub h_log     { my $re = shift; return grep { /$re/ } @Slim::Utils::Log::LINES; }

# the hold's own timer (the killTimers/setTimer identity is Connect::_holdCheck)
sub h_timers { return scalar(@Slim::Utils::Timers::TIMERS); }
sub h_fire_at {
    my ($t) = @_;
    $H_NOW = $t;
    my ($tm) = sort { $a->[1] <=> $b->[1] } @Slim::Utils::Timers::TIMERS;
    return 0 unless $tm;
    @Slim::Utils::Timers::TIMERS = grep { $_ != $tm } @Slim::Utils::Timers::TIMERS;
    my ($obj, undef, $cb, @a) = @$tm;
    no warnings 'redefine';
    local *Plugins::SpotOn::Soloist::Control::for_client = sub { $H_CTL };    # timer callbacks look Control up themselves
    $cb->($obj, @a);
    return 1;
}

# deferred item landed in the playlist as LMS would after `playlist insert`
sub h_lms_inserted { push @Slim::Player::Playlist::ENTRIES, "spoton://track:$H_NEW" if @Slim::Player::Playlist::ENTRIES == 1; }

# --- H-a ---
{
    my ($client, $ctl, $old) = h_setup();
    h_change($client, $ctl, $H_NEW, 'live');

    is(scalar(h_plays()), 0, '84-17 H-a: a `live` change issues NO `playlist play` (the immediate play is what cuts the tail)');
    my @ins = h_inserts();
    is(scalar(@ins), 1, '84-17 H-a: exactly one `playlist insert`');
    is_deeply($ins[0]{cmd}, [ 'playlist', 'insert', "spoton://track:$H_NEW" ],
        '84-17 H-a: the new title is inserted as the NEXT playlist entry (play-next insert)');
    is($ins[0]{source}, 'Plugins::SpotOn::Connect', '84-17 H-a: the insert is source-marked (our own request)');
    my @opened = h_log(qr/^Connect: hold opened uri=spoton:\/\/track:\Q$H_NEW\E cap_at=\d+ max_at=\d+ /);
    is(scalar(@opened), 1, '84-17 H-a: `Connect: hold opened uri=<new> cap_at=<t> max_at=<t>` is logged');
    like($opened[0] // '', qr/cap_at=1790000060 max_at=1790000180/, '84-17 H-a: cap_at = now + HOLD_CAP_S, max_at = now + HOLD_MAX_S');
    is($client->pluginData('connectOwnPlayUri'), "spoton://track:$H_NEW",
        '84.2-05 H-a: _holdOpen stamps the one-shot dispatch marker with the deferred uri (the LMS advance of the inserted item reads it as origin connect)');
    is(sprintf('%.2f', $old->startOffset), '12.34',
        '84-17 H-a: the playing song\'s startOffset is UNCHANGED (the change handler\'s own reset at the frame is skipped; pre-fix it became -10)');
    is(h_timers(), 1, '84-17 H-a: the cap re-check timer is armed');
    is($Slim::Utils::Timers::TIMERS[0][1], 1_790_000_060, '84-17 H-a: ... at HOLD_CAP_S');

    # LMS advanced by itself: the newsong of the deferred item
    h_lms_inserted();
    my $new = Test::FakeSongH->new(url => "spoton://track:$H_NEW", so => 0, duration => 180);
    $client->{song} = $new;
    $client->pluginData(progress => 77);    # stale progress must not reach the new song
    @Slim::Control::Request::EXECUTED = ();
    h_event($client, $ctl, \&Plugins::SpotOn::Connect::_onNewSong);

    is(scalar(h_log(qr/^Connect: hold closed by newsong /)), 1, '84-17 H-a: `Connect: hold closed by newsong` is logged');
    my @del = h_deletes();
    is(scalar(@del), 1, '84-17 H-a: the previous item is pruned (one `playlist delete`)');
    is_deeply($del[0]{cmd}, [ 'playlist', 'delete', 0 ], '84-17 H-a: ... by its recorded index (the playing index at insert time), I3');
    is(sprintf('%.2f', $new->startOffset), '0.00', '84-17 H-a: the new song starts at 0 -- nothing from the hold was applied to it');
    is($client->pluginData('progress'), 0, '84-17 H-a: no progress carried into the new song (N5)');
    is(h_timers(), 0, '84-17 H-a: the re-check timer is killed by the newsong');
    is_deeply($ctl->{clearHoldCalls}, [ [ $H_NEW ] ], '84-17 H-a: Control\'s clearHold ran for the deferred title');
    is(scalar(h_plays()), 0, '84-17 H-a: and still no `playlist play` anywhere');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- H-b (guard only) ---
for my $via ('departed', 'none', 'unknown', 'timeout', undef) {
    my ($client, $ctl, $old) = h_setup();
    h_change($client, $ctl, $H_NEW, $via);
    my $label = defined $via ? $via : 'absent';
    is(scalar(h_plays()), 1, "84-17 H-b (guard, passes pre- and post-fix): via=$label -> the immediate `playlist play`");
    is(scalar(h_inserts()), 0, "84-17 H-b (guard): via=$label -> no insert, no hold");
    is(h_timers(), 0, "84-17 H-b (guard): via=$label -> no hold timer");
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- H-c: cancellation set ---
# Each case opens a hold, lets LMS insert the deferred item, fires the event,
# then checks: the deferred entry was removed (`playlist delete <idx+1>`), the
# hold closed `cancel:<reason>`, Control's clearHold ran, the cap timer is
# gone and NO late `playlist play` ever fires.
my %h_cancel = (
    start       => sub { my ($c, $k) = @_; h_connect($c, $k, _cmd => 'start', _p2 => $H_NEX, _p3 => '1.000'); },
    session_end => sub { my ($c, $k) = @_; h_connect($c, $k, _cmd => 'stop', _p2 => 'inactive'); },
    lms_seek    => sub { my ($c, $k) = @_; h_event($c, $k, \&Plugins::SpotOn::Connect::_onSeek, _newvalue => 50); },
    lms_jump    => sub { my ($c, $k) = @_; h_event($c, $k, \&Plugins::SpotOn::Connect::_onPlaylistJump, _index => '+1'); },
    lms_stop    => sub { my ($c, $k) = @_; h_event($c, $k, \&Plugins::SpotOn::Connect::_onLmsStop); },
    'foreign-newsong' => sub {
        my ($c, $k) = @_;
        $c->{song} = Test::FakeSongH->new(url => "spoton://track:$H_NEX", so => 0, duration => 180);
        h_event($c, $k, \&Plugins::SpotOn::Connect::_onNewSong);
    },
);
for my $reason (sort keys %h_cancel) {
    my ($client, $ctl, $old) = h_setup();
    h_change($client, $ctl, $H_NEW, 'live');
    h_lms_inserted();
    @Slim::Control::Request::EXECUTED = ();
    $client->pluginData(connectStartTime => 0);
    $h_cancel{$reason}->($client, $ctl);
    my $plays_after_event = scalar(h_plays());

    is(scalar(h_log(qr/^Connect: hold closed by cancel:\Q$reason\E /)), 1,
        "84-17 H-c: $reason cancels the hold (`Connect: hold closed by cancel:$reason`)");
    my @del = h_deletes();
    is_deeply([ map { $_->{cmd}[2] } @del ], [ 1 ], "84-17 H-c: $reason removes the deferred playlist entry (index playing+1)");
    is(h_timers(), 0, "84-17 H-c: $reason kills the cap timer");
    is_deeply($ctl->{clearHoldCalls}, [ [ $H_NEW ] ], "84-17 H-c: $reason runs Control's clearHold");
    # 84.2-05: the real _holdClose clears the unconsumed hold marker. `start` is
    # VACUOUS (its new dispatch re-stamps its own url after the cancel; the isnt
    # documents the reason and pins nothing).
    my $hm = $client->pluginData('connectOwnPlayUri');
    if ($reason eq 'start') {
        isnt($hm // '', "spoton://track:$H_NEW", "84.2-05 H-c: $reason drops the cancelled hold's marker (the new start dispatch stamps its own url)");
    }
    else {
        is($hm, '', "84.2-05 H-c: $reason clears the unconsumed hold marker (the real _holdClose)");
    }
    h_fire_at(1_790_000_100);
    is(scalar(h_plays()), $plays_after_event, "84-17 H-c: no late `playlist play` fires after $reason (the hold timer is gone)");
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# a second change: non-live replaces the playlist (immediate play) and cancels
{
    my ($client, $ctl, $old) = h_setup();
    h_change($client, $ctl, $H_NEW, 'live');
    h_lms_inserted();
    @Slim::Control::Request::EXECUTED = ();
    h_change($client, $ctl, $H_NEX, 'departed');
    is(scalar(h_log(qr/^Connect: hold closed by cancel:change /)), 1, '84-17 H-c: a second (departed) change cancels the hold');
    is(scalar(h_plays()), 1, '84-17 H-c: ... and takes the immediate `playlist play` (which replaces the playlist, the deferred entry goes with it)');
    is(h_timers(), 0, '84-17 H-c: ... no hold timer left');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
# a second LIVE change replaces the deferred entry and re-arms the cap
{
    my ($client, $ctl, $old) = h_setup();
    h_change($client, $ctl, $H_NEW, 'live');
    h_lms_inserted();
    @Slim::Control::Request::EXECUTED = ();
    $H_NOW += 20;
    h_change($client, $ctl, $H_NEX, 'live');
    my @del = h_deletes();
    is_deeply([ map { $_->{cmd}[2] } @del ], [ 1 ], '84-17 H-c: a second live change removes the older deferred entry first');
    my @ins = h_inserts();
    is_deeply($ins[0]{cmd}, [ 'playlist', 'insert', "spoton://track:$H_NEX" ], '84-17 H-c: ... then inserts the new one');
    is(h_timers(), 1, '84-17 H-c: exactly one cap timer (re-armed, not doubled)');
    is($Slim::Utils::Timers::TIMERS[0][1], 1_790_000_080, '84-17 H-c: ... from the new change');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# what does NOT cancel: a plain stop (the app's pause), a daemon seek/resume,
# volume. Written so it fails on a naive hold that cancels on ANY seek.
{
    my ($client, $ctl, $old) = h_setup();
    h_change($client, $ctl, $H_NEW, 'live');
    h_lms_inserted();
    @Slim::Control::Request::EXECUTED = ();
    @Slim::Utils::Log::LINES = ();
    $client->pluginData(connectStartTime => 0);
    $client->pluginData(newTrack => 0);
    h_connect($client, $ctl, _cmd => 'stop');                                                        # the app's pause
    h_connect($client, $ctl, _cmd => 'seek', _p2 => '242.603', _p4 => 'deferred');                   # the daemon's end-of-write pair
    h_connect($client, $ctl, _cmd => 'resume', _p2 => $H_NEW, _p3 => '242.605', _p4 => 'deferred');
    h_connect($client, $ctl, _cmd => 'volume', _p2 => 33);
    is(scalar(h_log(qr/^Connect: hold closed by/)), 0,
        '84-17 H-c: a plain stop (the app\'s pause), a daemon seek/resume and a volume do NOT cancel the hold');
    is(h_timers(), 1, '84-17 H-c: the cap timer is still armed after them');
    is(scalar(h_deletes()), 0, '84-17 H-c: the deferred entry is still in the playlist');
    is_deeply($ctl->{clearHoldCalls}, [], '84-17 H-c: Control\'s record is untouched');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- 90.2-01 (GH #234, FIX-04): a foreign jump onto the deferred entry is the hold's own advance ---
# The rig showed (debug gh234 file, line 100): another LMS plugin answers the hold's
# `playlist insert` with an unsourced `playlist index 1`, and the old cancel then deleted
# the entry LMS had just started. LMS has already executed that jump (Play(1)) when its
# notification reaches _onPlaylistJump, so the handler sees LMS already on the deferred entry.

# h_landed($client, %o) -> the deferred entry B as LMS plays it after the jump
sub h_landed {
    my ($client) = @_;
    $Slim::Player::Source::INDEX = 1;
    $client->{song} = Test::FakeSongH->new(url => "spoton://track:$H_NEW", so => 0, duration => 180);
}
sub h_jump { my ($c, $k, $idx) = @_; h_event($c, $k, \&Plugins::SpotOn::Connect::_onPlaylistJump, _index => $idx); }

{
    my ($client, $ctl, $old) = h_setup();
    h_change($client, $ctl, $H_NEW, 'live');
    h_lms_inserted();
    @Slim::Control::Request::EXECUTED = ();
    @Slim::Utils::Log::LINES = ();
    my $marker_before = $client->pluginData('connectOwnPlayUri');
    h_landed($client);
    h_jump($client, $ctl, '1');

    is(scalar(h_deletes()), 0, '90.2-01 J-real: a foreign `playlist index 1` onto the deferred entry sends no `playlist delete`');
    is(scalar(h_log(qr/^Connect: hold advanced by foreign jump idx=1 \(/)), 1, '90.2-01 J-real: `Connect: hold advanced by foreign jump idx=1` is logged once');
    is(scalar(h_log(qr/^Connect: hold closed by/)), 0, '90.2-01 J-real: the hold is NOT closed by the jump (no `cancel:lms_jump`)');
    is_deeply($ctl->{clearHoldCalls}, [], '90.2-01 J-real: Control\'s clearHold has not run (the hold is still open)');
    is(h_timers(), 1, '90.2-01 J-real: the cap timer stays armed (safety net)');
    is(scalar(h_plays()), 0, '90.2-01 J-real: no `playlist play`');
    is_deeply($ctl->{skipCalls}, [], '90.2-01 J-real: no skip is sent to the daemon');
    is(scalar(@Slim::Control::Request::EXECUTED), 0, '90.2-01 J-real: no LMS request of any kind answers the jump (no ping-pong with a reacting plugin)');
    is($client->pluginData('connectOwnPlayUri'), $marker_before, '90.2-01 J-real: the dispatch marker is unchanged by the jump');

    # the deferred entry's newsong closes the hold the normal way and prunes only the old entry
    h_event($client, $ctl, \&Plugins::SpotOn::Connect::_onNewSong);
    is(scalar(h_log(qr/^Connect: hold closed by newsong \(/)), 1, '90.2-01 J-real: the newsong of the deferred entry closes the hold `newsong`');
    is_deeply([ map { $_->{cmd}[2] } h_deletes() ], [ 0 ], '90.2-01 J-real: only the OLD entry is pruned (`playlist delete 0`, never 1)');
    is_deeply($ctl->{clearHoldCalls}, [ [ $H_NEW ] ], '90.2-01 J-real: Control\'s clearHold ran once, for the deferred title');
    is(h_timers(), 0, '90.2-01 J-real: the cap timer is gone');
    is(scalar(h_plays()), 0, '90.2-01 J-real: still no `playlist play` anywhere');
    is(scalar(h_log(qr/cancel:lms_jump/)), 0, '90.2-01 J-real: no `cancel:lms_jump` over the whole case');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# h_open_hold(): a hold open on the OLD title with the deferred entry inserted; logs and requests cleared
sub h_open_hold {
    my ($client, $ctl) = @_;
    h_change($client, $ctl, $H_NEW, 'live');
    h_lms_inserted();
    @Slim::Control::Request::EXECUTED = ();
    @Slim::Utils::Log::LINES = ();
}

# --- 90.2-01 variants that ADVANCE the hold ---
{
    my ($client, $ctl) = h_setup();
    h_open_hold($client, $ctl);
    h_jump($client, $ctl, '1');    # LMS still on index 0: the literal absolute index decides
    is(scalar(h_log(qr/^Connect: hold advanced by foreign jump idx=1 \(/)), 1, '90.2-01 J-literal: an absolute jump to the deferred index advances the hold (LMS still on the old entry)');
    is(scalar(h_deletes()), 0, '90.2-01 J-literal: no delete');
    is(h_timers(), 1, '90.2-01 J-literal: the cap timer stays armed');
    is(scalar(h_log(qr/^Connect: hold closed by/)), 0, '90.2-01 J-literal: the hold stays open');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
{
    my ($client, $ctl) = h_setup();
    h_open_hold($client, $ctl);
    h_landed($client);
    h_jump($client, $ctl, '+1');    # relative jump after which LMS plays the deferred entry
    is(scalar(h_log(qr/^Connect: hold advanced by foreign jump idx=1 \(/)), 1, '90.2-01 J-landed: a `+1` jump after which LMS plays the deferred entry advances the hold');
    is(scalar(h_deletes()), 0, '90.2-01 J-landed: no delete of the entry LMS plays');
    is(scalar(h_log(qr/^Connect: hold closed by/)), 0, '90.2-01 J-landed: the hold stays open');
    is_deeply($ctl->{skipCalls}, [], '90.2-review J-landed: the landed `+1` sends no skip_next - the daemon is already on the deferred title (WR-01)');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
# 90.2-review J-wrap, LMS wrap, accepted (WR-01, WR-02, IN-01; review round 2 IN-01): LMS
# Previous during an open hold. On the hold's two-entry playlist real LMS resolves `-1` from
# index 0 as a wrap onto index 1 (Commands.pm playlistJumpCommand: (0 - 1 + 2) % 2), so LMS
# plays the deferred entry, i.e. the NEXT title, afterwards. That is LMS's own index wrap and
# accepted (90.2-REVIEW-FIX-R2.md IN-01, review round 2 fix run 2026-11-24): SpotOn follows LMS and
# keeps playback going; the old behaviour was the #234 failure (delete, LMS back to the old
# title in Browse). Only condition (b) of _holdJumpLanded can decide this case: `-1` is no
# plain index (a), and its own target 0 - 1 = -1 is not the deferred index (c).
{
    my ($client, $ctl) = h_setup();
    h_open_hold($client, $ctl);
    h_landed($client);
    h_jump($client, $ctl, '-1');
    is(scalar(h_log(qr/^Connect: hold advanced by foreign jump idx=1 \(/)), 1, '90.2-review J-wrap (LMS wrap, accepted): a `-1` that wraps onto the deferred entry advances the hold (condition (b))');
    is(scalar(h_log(qr/^Connect: hold closed by/)), 0, '90.2-review J-wrap (LMS wrap, accepted): the hold stays open (no `cancel:lms_jump`)');
    is(scalar(h_deletes()), 0, '90.2-review J-wrap (LMS wrap, accepted): no delete of the entry LMS plays');
    is(h_timers(), 1, '90.2-review J-wrap (LMS wrap, accepted): the cap timer stays armed');
    is_deeply($ctl->{skipCalls}, [], '90.2-review J-wrap (LMS wrap, accepted): the wrapped `-1` sends no skip_prev - the daemon is already on the deferred title (WR-01)');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
# J-plus0 (review round 2 IN-02): `+0` is never suppressed. LMS on the deferred entry with a
# not yet advanced hold (LMS's own start of B, its newsong not delivered yet); the user's rewind
# sends `+0`: the jump lands and advances the hold, and the restart route is still asked (the
# fake Control declines the restart, so the 1B fallback skip_prev follows as before).
{
    my ($client, $ctl) = h_setup();
    h_open_hold($client, $ctl);
    h_landed($client);
    @Plugins::SpotOn::Unified::DaemonManager::VERBS = ();
    h_jump($client, $ctl, '+0');
    is(scalar(h_log(qr/^Connect: hold advanced by foreign jump idx=1 \(/)), 1, '90.2-review2 J-plus0: a landed `+0` advances the hold');
    is(scalar(grep { $_ eq 'restart' } @Plugins::SpotOn::Unified::DaemonManager::VERBS), 1, '90.2-review2 J-plus0: the advancing `+0` still asks the restart route (never suppressed, IN-02)');
    is_deeply($ctl->{skipCalls}, [ [ 'prev', 'jump+0' ] ], '90.2-review2 J-plus0: a declined restart falls back to skip_prev as before (1B)');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
{
    my ($client, $ctl) = h_setup();
    h_open_hold($client, $ctl);
    $Slim::Player::Source::STREAMING = 1;    # LMS plays 0 and streams the deferred entry
    h_jump($client, $ctl, '+1');             # target 0+1 = the deferred index
    is(scalar(h_log(qr/^Connect: hold advanced by foreign jump idx=1 \(/)), 1, '90.2-01 J-streaming: LMS streaming the deferred entry and a jump whose target is that entry advances the hold');
    is(scalar(h_deletes()), 0, '90.2-01 J-streaming: no delete');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- 90.2-01 N-jump / N-streaming / N-replaced: not-landed jumps cancel exactly as before (SC3) ---
# 90.2-01 N-streaming: LMS plays the old entry and STREAMS the deferred one (STREAMING = 1) but the
# jump (`-1`) does not target it: condition (c) is defensive and needs a landing target, so it cancels.
# 90.2 review IN-01: the two `-1` rows are pure classification checks on a SYNTHETIC state (LMS left
# on index 0): real LMS wraps `-1` on the two-entry hold playlist onto the deferred entry (J-wrap).
# Their realistic counterparts are N-wrap3 and N-replaced +1 below.
for my $nj (
    [ 'N-jump -1 (synthetic state)',      '-1', undef ],
    [ 'N-jump 0',       '0',  undef ],
    [ 'N-jump +0',      '+0', undef ],
    [ 'N-jump 2',       '2',  undef ],
    [ 'N-streaming -1 (synthetic state)', '-1', 1 ],
) {
    my ($name, $idx, $streaming) = @$nj;
    my ($client, $ctl) = h_setup();
    h_open_hold($client, $ctl);
    $Slim::Player::Source::STREAMING = $streaming;
    $client->pluginData(connectStartTime => 0);
    h_jump($client, $ctl, $idx);
    my $plays_after = scalar(h_plays());
    is(scalar(h_log(qr/^Connect: hold closed by cancel:lms_jump /)), 1, "90.2-01 $name: a jump that did not land cancels the hold once");
    is_deeply([ map { $_->{cmd}[2] } h_deletes() ], [ 1 ], "90.2-01 $name: the deferred entry is deleted (LMS plays the old one)");
    is(scalar(h_log(qr/^Connect: hold advanced by/)), 0, "90.2-01 $name: no advance line");
    is(h_timers(), 0, "90.2-01 $name: the cap timer is gone");
    is_deeply($ctl->{clearHoldCalls}, [ [ $H_NEW ] ], "90.2-01 $name: Control's clearHold ran");
    is($client->pluginData('connectOwnPlayUri'), '', "90.2-01 $name: the dispatch marker is cleared");
    h_fire_at(1_790_000_100);
    is(scalar(h_plays()), $plays_after, "90.2-01 $name: no late `playlist play`");
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
{
    my ($client, $ctl) = h_setup();
    h_open_hold($client, $ctl);
    $Slim::Player::Playlist::ENTRIES[1] = "spoton://track:$H_NEX";    # the entry was replaced by someone else
    $Slim::Player::Source::INDEX = 1;
    h_jump($client, $ctl, '1');
    is(scalar(h_log(qr/^Connect: hold closed by cancel:lms_jump /)), 1, '90.2-01 N-replaced: a jump onto a REPLACED entry cancels the hold');
    is(scalar(h_deletes()), 0, '90.2-01 N-replaced: nothing is deleted (the entry is no longer the hold\'s)');
    is(scalar(h_log(qr/^Connect: hold advanced by/)), 0, '90.2-01 N-replaced: no advance line');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- 90.2 review IN-01: realistic not-landed `+1` / `-1` keep the skip route (84-07) ---
# N-replaced +1: someone replaced the deferred entry; LMS Next skips onto index 1, which is no
# longer the hold's uri -> not landed -> cancel, and skip_next goes out as before.
{
    my ($client, $ctl) = h_setup();
    h_open_hold($client, $ctl);
    $Slim::Player::Playlist::ENTRIES[1] = "spoton://track:$H_NEX";
    $Slim::Player::Source::INDEX = 1;
    $client->{song} = Test::FakeSongH->new(url => "spoton://track:$H_NEX", so => 0, duration => 180);
    h_jump($client, $ctl, '+1');
    is(scalar(h_log(qr/^Connect: hold closed by cancel:lms_jump /)), 1, '90.2-review N-replaced +1: a `+1` onto a replaced entry cancels the hold');
    is(scalar(h_log(qr/^Connect: hold advanced by/)), 0, '90.2-review N-replaced +1: no advance line');
    is_deeply($ctl->{skipCalls}, [ [ 'next', 'jump+1' ] ], '90.2-review N-replaced +1: a not-landed `+1` still sends skip_next (84-07)');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
# N-wrap3 -1: a third entry behind the deferred one; LMS Previous wraps `-1` from index 0 onto
# index 2 ((0 - 1 + 3) % 3), not onto the deferred entry -> not landed -> cancel, delete the
# deferred entry, and skip_prev goes out as before.
{
    my ($client, $ctl) = h_setup();
    h_open_hold($client, $ctl);
    push @Slim::Player::Playlist::ENTRIES, "spoton://track:$H_NEX";
    $Slim::Player::Source::INDEX = 2;
    $client->{song} = Test::FakeSongH->new(url => "spoton://track:$H_NEX", so => 0, duration => 180);
    $client->pluginData(connectStartTime => 0);
    h_jump($client, $ctl, '-1');
    is(scalar(h_log(qr/^Connect: hold closed by cancel:lms_jump /)), 1, '90.2-review N-wrap3 -1: a `-1` that wraps past the deferred entry cancels the hold');
    is_deeply([ map { $_->{cmd}[2] } h_deletes() ], [ 1 ], '90.2-review N-wrap3 -1: the deferred entry is deleted (LMS plays index 2)');
    is(scalar(h_log(qr/^Connect: hold advanced by/)), 0, '90.2-review N-wrap3 -1: no advance line');
    is_deeply($ctl->{skipCalls}, [ [ 'prev', 'jump-1' ] ], '90.2-review N-wrap3 -1: a not-landed `-1` still sends skip_prev (84-07)');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
# --- 90.2 review round 2 (CR-01, WR-01): the handlers in the order real LMS delivers them ---
# Every jump onto another entry runs StreamingController::_Stop, which queues LMS's own
# `playlist stop` BEHIND the jump's notification (Request.pm notification queue, one per idle
# loop): _onPlaylistJump first, then _onLmsStop, then the deferred entry's _onNewSong. At the
# stop LMS already plays the deferred entry (playmode `play`: TRACKWAIT/BUFFERING is neither
# STOPPED+IDLE nor PAUSED). h_lms_delete_model makes `playlist delete` act on the fake playlist
# the way Playlist.pm removeTrack does: an index below the playing one is a splice plus an index
# shift; a delete of the PLAYING entry (LMS stops and jumps back, the GH #234 failure) is counted.
my $H_DEL_PLAYING = 0;
sub h_lms_delete_model {
    my ($r) = @_;
    my $c = $r->{cmd};
    return unless ref($c) eq 'ARRAY' && ($c->[0] // '') eq 'playlist' && ($c->[1] // '') eq 'delete';
    my $i = $c->[2];
    if ($i == $Slim::Player::Source::INDEX) { $H_DEL_PLAYING++; return; }
    splice @Slim::Player::Playlist::ENTRIES, $i, 1;
    $Slim::Player::Source::INDEX-- if $Slim::Player::Source::INDEX > $i;
}
sub h_stop { my ($c, $k) = @_; h_event($c, $k, \&Plugins::SpotOn::Connect::_onLmsStop); }

# R2-order: a landed jump (`1` = another plugin's index, `+1` = LMS Next, `-1` = LMS Previous
# wrapping on the two-entry playlist), then the jump's own stop, then B's newsong.
for my $ji ('1', '+1', '-1') {
    my $n = "90.2-review2 R2-order $ji";
    my ($client, $ctl) = h_setup();
    local $Slim::Control::Request::ON_EXECUTE = \&h_lms_delete_model;
    $H_DEL_PLAYING = 0;
    h_open_hold($client, $ctl);
    h_landed($client);
    h_jump($client, $ctl, $ji);            # 1. the jump's own notification
    h_stop($client, $ctl);                 # 2. the `playlist stop` its _Stop queued (LMS plays B)
    is(scalar(h_log(qr/^Connect: hold closed by/)), 0, "$n: the jump's own LMS stop does not close the advanced hold");
    is(h_timers(), 1, "$n: the cap timer is still armed after that stop");
    is(scalar(h_log(qr/^Connect: hold advanced by foreign jump stays open on LMS stop \(/)), 1, "$n: the jump's own LMS stop logs exactly one `stays open` line");
    is(scalar(h_deletes()), 0, "$n: nothing is deleted before B's newsong");
    h_event($client, $ctl, \&Plugins::SpotOn::Connect::_onNewSong);    # 3. B's newsong
    is(scalar(h_log(qr/^Connect: hold closed by newsong \(/)), 1, "$n: B's newsong closes the hold `newsong`");
    is(scalar(h_log(qr/cancel:lms_stop/)), 0, "$n: no `cancel:lms_stop` over the whole case");
    is_deeply([ map { $_->{cmd}[2] } h_deletes() ], [ 0 ], "$n: exactly one prune, the OLD entry (`playlist delete 0`)");
    is($H_DEL_PLAYING, 0, "$n: the entry LMS plays is never deleted");
    is_deeply($ctl->{skipCalls}, [], "$n: no skip is sent to the daemon");
    is_deeply([ @Slim::Player::Playlist::ENTRIES ], [ "spoton://track:$H_NEW" ], "$n: the playlist ends as ONE entry, the new title");
    is($Slim::Player::Source::INDEX, 0, "$n: LMS is on index 0 = the new title");
    is_deeply($ctl->{clearHoldCalls}, [ [ $H_NEW ] ], "$n: Control's clearHold ran once, for the new title");
    is(h_timers(), 0, "$n: the cap timer is gone");
    is(scalar(h_plays()), 0, "$n: no `playlist play`");
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# R2-userstop: after the advance the USER stops LMS (playmode `stop`): the hold is cancelled as
# before (84-17 H-c), and the old entry is pruned on that close too (LMS stopped on B).
{
    my ($client, $ctl) = h_setup();
    local $Slim::Control::Request::ON_EXECUTE = \&h_lms_delete_model;
    $H_DEL_PLAYING = 0;
    h_open_hold($client, $ctl);
    h_landed($client);
    h_jump($client, $ctl, '1');
    $Slim::Player::Source::PLAYMODE = 'stop';
    h_stop($client, $ctl);
    is(scalar(h_log(qr/^Connect: hold closed by cancel:lms_stop \(/)), 1, '90.2-review2 R2-userstop: a user stop (playmode stop) still cancels the advanced hold');
    is_deeply([ map { $_->{cmd}[2] } h_deletes() ], [ 0 ], '90.2-review2 R2-userstop: the old entry is pruned on that close (`playlist delete 0`), B is kept');
    is($H_DEL_PLAYING, 0, '90.2-review2 R2-userstop: the entry LMS is on is never deleted');
    is_deeply([ @Slim::Player::Playlist::ENTRIES ], [ "spoton://track:$H_NEW" ], '90.2-review2 R2-userstop: the playlist ends as ONE entry, the new title');
    is(h_timers(), 0, '90.2-review2 R2-userstop: the cap timer is gone');
    is(scalar(h_plays()), 0, '90.2-review2 R2-userstop: no `playlist play`');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# R2-nonewsong: the advanced hold's newsong never arrives. The cap re-check finds LMS on B and
# closes `newsong reason=seen_by_check`; the old entry is pruned on that close.
{
    my ($client, $ctl) = h_setup();
    local $Slim::Control::Request::ON_EXECUTE = \&h_lms_delete_model;
    $H_DEL_PLAYING = 0;
    h_open_hold($client, $ctl);
    h_landed($client);
    h_jump($client, $ctl, '+1');
    h_stop($client, $ctl);
    is(h_fire_at(1_790_000_060), 1, '90.2-review2 R2-nonewsong: the cap re-check fires (the hold survived the jump\'s stop)');
    is(scalar(h_log(qr/^Connect: hold closed by newsong reason=seen_by_check \(/)), 1, '90.2-review2 R2-nonewsong: the re-check closes the hold `newsong reason=seen_by_check`');
    is_deeply([ map { $_->{cmd}[2] } h_deletes() ], [ 0 ], '90.2-review2 R2-nonewsong: the old entry is pruned on that close');
    is($H_DEL_PLAYING, 0, '90.2-review2 R2-nonewsong: the entry LMS plays is never deleted');
    is_deeply([ @Slim::Player::Playlist::ENTRIES ], [ "spoton://track:$H_NEW" ], '90.2-review2 R2-nonewsong: the playlist ends as ONE entry, the new title');
    is(h_timers(), 0, '90.2-review2 R2-nonewsong: no timer left');
    is(scalar(h_plays()), 0, '90.2-review2 R2-nonewsong: no `playlist play`');
    is_deeply($ctl->{skipCalls}, [], '90.2-review2 R2-nonewsong: no skip');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# R2-replace: a second `live` change arrives while the advanced hold waits for B's newsong. The
# replacing hold prunes the old entry first, then records LMS's (shifted) playing index.
{
    my ($client, $ctl) = h_setup();
    local $Slim::Control::Request::ON_EXECUTE = \&h_lms_delete_model;
    $H_DEL_PLAYING = 0;
    h_open_hold($client, $ctl);
    h_landed($client);
    h_jump($client, $ctl, '1');
    h_stop($client, $ctl);
    h_connect($client, $ctl, _cmd => 'change', _p2 => $H_NEX, _p3 => $H_NEW, _p4 => 'live');
    is_deeply([ map { $_->{cmd}[2] } h_deletes() ], [ 0 ], '90.2-review2 R2-replace: the replacing hold prunes the old entry (`playlist delete 0`), B is kept');
    is($H_DEL_PLAYING, 0, '90.2-review2 R2-replace: the entry LMS plays is never deleted');
    is_deeply([ @Slim::Player::Playlist::ENTRIES ], [ "spoton://track:$H_NEW" ], '90.2-review2 R2-replace: before the new insert the playlist is B alone');
    is(scalar(h_log(qr/^Connect: hold opened uri=spoton:\/\/track:\Q$H_NEX\E /)), 1, '90.2-review2 R2-replace: the new hold opens for the next title');
    # LMS lands the new insert behind B and advances by itself: the new hold's newsong prunes B (index 0)
    push @Slim::Player::Playlist::ENTRIES, "spoton://track:$H_NEX";
    $Slim::Player::Source::INDEX = 1;
    $client->{song} = Test::FakeSongH->new(url => "spoton://track:$H_NEX", so => 0, duration => 180);
    h_event($client, $ctl, \&Plugins::SpotOn::Connect::_onNewSong);
    is_deeply([ map { $_->{cmd}[2] } h_deletes() ], [ 0, 0 ], '90.2-review2 R2-replace: the new hold\'s newsong prunes B at its recorded (shifted) index 0');
    is_deeply([ @Slim::Player::Playlist::ENTRIES ], [ "spoton://track:$H_NEX" ], '90.2-review2 R2-replace: the playlist ends as ONE entry, the newest title');
    is($H_DEL_PLAYING, 0, '90.2-review2 R2-replace: no delete of a playing entry over the whole case');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# J-advanced +1 (review round 2 WR-01, rewritten to LMS's real sequence): what the user's NEXT
# key press meets after a hold was advanced. (a) Normally B's newsong has closed the hold and
# pruned the old entry: the playlist is ONE entry, LMS Next on it finds no index 1 and re-opens
# index 0 (StreamingController.pm nextsong/_getNextTrack), i.e. B itself; no hold is open, the
# `+1` routes like any Connect Next (84-07): skip_next once.
{
    my ($client, $ctl) = h_setup();
    local $Slim::Control::Request::ON_EXECUTE = \&h_lms_delete_model;
    $H_DEL_PLAYING = 0;
    h_open_hold($client, $ctl);
    h_landed($client);
    h_jump($client, $ctl, '1');
    h_stop($client, $ctl);
    h_event($client, $ctl, \&Plugins::SpotOn::Connect::_onNewSong);
    is_deeply($ctl->{skipCalls}, [], '90.2-review2 J-advanced +1 (a): the advancing `playlist index 1` sends no skip');
    @Slim::Utils::Log::LINES = ();
    h_jump($client, $ctl, '+1');           # LMS re-opened index 0 (= B) of the one-entry playlist
    is(scalar(h_log(qr/^Connect: hold /)), 0, '90.2-review2 J-advanced +1 (a): the Next meets no hold (closed and pruned by the newsong)');
    is_deeply($ctl->{skipCalls}, [ [ 'next', 'jump+1' ] ], '90.2-review2 J-advanced +1 (a): the Next routes as any Connect Next: skip_next once');
    is_deeply([ map { $_->{cmd}[2] } h_deletes() ], [ 0 ], '90.2-review2 J-advanced +1 (a): only the old entry\'s prune over the whole case');
    is_deeply([ @Slim::Player::Playlist::ENTRIES ], [ "spoton://track:$H_NEW" ], '90.2-review2 J-advanced +1 (a): no stale old entry to wrap onto');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
# (b) The remaining window, documented (90.2-REVIEW-FIX-R2.md CR-01): a Next BEFORE B's newsong
# (after the jump and its stop) still meets [old, B] with LMS on the last entry; LMS wraps onto
# index 0 and re-opens the OLD title. The handler reads that as a jump that did not land: cancel,
# B (not playing) is deleted, the old entry LMS now plays is kept. (In real LMS Control is in
# browse by then; the fake Control stays connect, so no skip assertion here.)
{
    my ($client, $ctl, $old) = h_setup();
    local $Slim::Control::Request::ON_EXECUTE = \&h_lms_delete_model;
    $H_DEL_PLAYING = 0;
    h_open_hold($client, $ctl);
    h_landed($client);
    h_jump($client, $ctl, '1');
    h_stop($client, $ctl);
    $Slim::Player::Source::INDEX = 0;      # LMS Next wrapped onto the old entry
    $client->{song} = $old;
    h_jump($client, $ctl, '+1');
    is(scalar(h_log(qr/^Connect: hold closed by cancel:lms_jump \(/)), 1, '90.2-review2 J-advanced +1 (b, window): a Next before B\'s newsong cancels the hold');
    is_deeply([ map { $_->{cmd}[2] } h_deletes() ], [ 1 ], '90.2-review2 J-advanced +1 (b, window): B (no longer playing) is deleted, the old entry LMS plays is kept');
    is($H_DEL_PLAYING, 0, '90.2-review2 J-advanced +1 (b, window): the entry LMS plays is never deleted');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- 90.2 review round 3 (WR-01): the conditions inside the hold helpers ---
# The R2 cases only drive states in which LMS plays the deferred entry, so the checks in
# _holdAdvancedPlaying (playing index, deferred url), in _holdPruneAdvanced (old url) and the
# `eq 'play'` in the _onLmsStop guard held with or without them. Each case below fails with
# exactly one of those checks loosened (90.2-REVIEW-FIX-R3.md, mutations M3, M1, M2, M5).

# R3-literal-stop (M3): a hold advanced by the literal index while LMS is still on the old entry
# (J-literal). The stop that follows is not the advanced hold's own: it cancels, and only the
# unplayed deferred entry is deleted, never the entry LMS is on.
{
    my ($client, $ctl) = h_setup();
    local $Slim::Control::Request::ON_EXECUTE = \&h_lms_delete_model;
    $H_DEL_PLAYING = 0;
    h_open_hold($client, $ctl);
    h_jump($client, $ctl, '1');            # LMS still on index 0
    h_stop($client, $ctl);                 # playmode play
    is(scalar(h_log(qr/^Connect: hold closed by cancel:lms_stop \(/)), 1, '90.2-review3 R3-literal-stop: a stop while LMS is NOT on the deferred entry cancels the advanced hold');
    is_deeply([ map { $_->{cmd}[2] } h_deletes() ], [ 1 ], '90.2-review3 R3-literal-stop: only the unplayed deferred entry is deleted (`playlist delete 1`)');
    is($H_DEL_PLAYING, 0, '90.2-review3 R3-literal-stop: the entry LMS is on is never deleted');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# R3-literal-cap (M3): same state, LMS then stops on the old entry. The cap re-check falls back
# (d1) and prunes nothing: the old entry is the one LMS is on.
{
    my ($client, $ctl) = h_setup();
    local $Slim::Control::Request::ON_EXECUTE = \&h_lms_delete_model;
    $H_DEL_PLAYING = 0;
    h_open_hold($client, $ctl);
    h_jump($client, $ctl, '1');
    $Slim::Player::Source::PLAYMODE = 'stop';
    h_fire_at(1_790_000_060);
    is(scalar(h_log(qr/^Connect: hold closed by cap reason=lms_stopped \(/)), 1, '90.2-review3 R3-literal-cap: the cap re-check closes `cap reason=lms_stopped`');
    is($H_DEL_PLAYING, 0, '90.2-review3 R3-literal-cap: the entry LMS is on is never deleted');
    is(scalar(h_deletes()), 0, '90.2-review3 R3-literal-cap: no delete at all (LMS never left the old entry)');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# R3-leave (M1): [old, B, X], the advanced hold kept through its stop, then the user jumps to X.
# The cancel deletes B and X shifts onto the deferred index; X is not the hold's uri, so the old
# entry is not pruned.
{
    my ($client, $ctl) = h_setup();
    local $Slim::Control::Request::ON_EXECUTE = \&h_lms_delete_model;
    $H_DEL_PLAYING = 0;
    h_open_hold($client, $ctl);
    h_landed($client);
    h_jump($client, $ctl, '1');
    h_stop($client, $ctl);
    push @Slim::Player::Playlist::ENTRIES, 'file:///x.flac';
    $Slim::Player::Source::INDEX = 2;
    $client->{song} = Test::FakeSongH->new(url => 'file:///x.flac', so => 0, duration => 180);
    h_jump($client, $ctl, '2');
    is(scalar(h_log(qr/^Connect: hold closed by cancel:lms_jump \(/)), 1, '90.2-review3 R3-leave: a jump past the deferred entry cancels the advanced hold');
    is_deeply([ map { $_->{cmd}[2] } h_deletes() ], [ 1 ], '90.2-review3 R3-leave: only B is deleted; the old entry is not pruned once the entry at the deferred index is no longer B');
    is_deeply([ @Slim::Player::Playlist::ENTRIES ], [ "spoton://track:$H_OLD", 'file:///x.flac' ], '90.2-review3 R3-leave: [old, X] remain');
    is($H_DEL_PLAYING, 0, '90.2-review3 R3-leave: the entry LMS plays is never deleted');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# R3-foreign-old (M2): the entry at the hold's playingIdx is no longer the old title (the
# playlist was edited under the hold). B's newsong closes the hold and deletes nothing.
{
    my ($client, $ctl) = h_setup();
    local $Slim::Control::Request::ON_EXECUTE = \&h_lms_delete_model;
    $H_DEL_PLAYING = 0;
    h_open_hold($client, $ctl);
    h_landed($client);
    h_jump($client, $ctl, '1');
    h_stop($client, $ctl);
    $Slim::Player::Playlist::ENTRIES[0] = 'file:///z.flac';
    h_event($client, $ctl, \&Plugins::SpotOn::Connect::_onNewSong);
    is(scalar(h_log(qr/^Connect: hold closed by newsong \(/)), 1, '90.2-review3 R3-foreign-old: B\'s newsong closes the hold');
    is(scalar(h_deletes()), 0, '90.2-review3 R3-foreign-old: an entry that is not the old title is not pruned');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# R3-pause-stop (M5): a stop notification while LMS reports playmode `pause` is not the jump's
# own stop (that one reads `play`): the advanced hold is cancelled.
{
    my ($client, $ctl) = h_setup();
    local $Slim::Control::Request::ON_EXECUTE = \&h_lms_delete_model;
    $H_DEL_PLAYING = 0;
    h_open_hold($client, $ctl);
    h_landed($client);
    h_jump($client, $ctl, '1');
    $Slim::Player::Source::PLAYMODE = 'pause';
    h_stop($client, $ctl);
    is(scalar(h_log(qr/^Connect: hold closed by cancel:lms_stop \(/)), 1, '90.2-review3 R3-pause-stop: a stop with playmode `pause` cancels the advanced hold');
    is(scalar(h_log(qr/^Connect: hold advanced by foreign jump stays open on LMS stop/)), 0, '90.2-review3 R3-pause-stop: no `stays open` line');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- 90.2 review round 3 (WR-02): LMS stops on B without a notification ---
# The advanced hold is kept through the jump's own stop. If B's open then fails without a
# `playlist stop` (StreamingController _Stream gets no stream, or a late _nextTrackError:
# _NextIfMore leaves STOPPED+IDLE with B still at the head of the song queue), only the cap
# re-check sees it. It must not close `newsong reason=seen_by_check` (nothing plays): a
# powered-on player that is stopped on B takes d1, the one fallback `playlist play` of B.
{
    my ($client, $ctl) = h_setup();
    local $Slim::Control::Request::ON_EXECUTE = \&h_lms_delete_model;
    $H_DEL_PLAYING = 0;
    h_open_hold($client, $ctl);
    h_landed($client);
    h_jump($client, $ctl, '1');
    h_stop($client, $ctl);                      # the jump's own stop: playmode play, hold kept
    $Slim::Player::Source::PLAYMODE = 'stop';   # B's open failed, no notification
    is(h_fire_at(1_790_000_060), 1, '90.2-review3 R3-silent-stop: the cap re-check fires');
    is(scalar(h_log(qr/^Connect: hold closed by cap reason=lms_stopped \(/)), 1, '90.2-review3 R3-silent-stop: LMS stopped on B closes `cap reason=lms_stopped`');
    is(scalar(h_log(qr/seen_by_check/)), 0, '90.2-review3 R3-silent-stop: not `newsong reason=seen_by_check` (nothing plays)');
    my @plays = h_plays();
    is(scalar(@plays), 1, '90.2-review3 R3-silent-stop: exactly one fallback `playlist play`');
    is_deeply($plays[0] ? $plays[0]{cmd} : undef, [ 'playlist', 'play', "spoton://track:$H_NEW" ], '90.2-review3 R3-silent-stop: the fallback plays B');
    is_deeply([ map { $_->{cmd}[2] } h_deletes() ], [ 0 ], '90.2-review3 R3-silent-stop: the old entry is pruned on that close');
    is($H_DEL_PLAYING, 0, '90.2-review3 R3-silent-stop: the entry LMS is on is never deleted');
    is_deeply($ctl->{clearHoldCalls}, [ [ $H_NEW ] ], '90.2-review3 R3-silent-stop: Control\'s clearHold ran once');
    is(h_timers(), 0, '90.2-review3 R3-silent-stop: no timer left');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
# R3-silent-poweroff: a powered-off player also reads playmode `stop` (Source.pm _returnPlayMode).
# There the re-check keeps `seen_by_check` and plays nothing (a `playlist play` would power it on).
{
    my ($client, $ctl) = h_setup();
    local $Slim::Control::Request::ON_EXECUTE = \&h_lms_delete_model;
    $H_DEL_PLAYING = 0;
    h_open_hold($client, $ctl);
    h_landed($client);
    h_jump($client, $ctl, '1');
    h_stop($client, $ctl);
    $Slim::Player::Source::PLAYMODE = 'stop';
    $client->{power} = 0;
    h_fire_at(1_790_000_060);
    is(scalar(h_log(qr/^Connect: hold closed by newsong reason=seen_by_check \(/)), 1, '90.2-review3 R3-silent-poweroff: a powered-off player on B closes `seen_by_check`');
    is(scalar(h_plays()), 0, '90.2-review3 R3-silent-poweroff: no `playlist play`');
    is_deeply([ map { $_->{cmd}[2] } h_deletes() ], [ 0 ], '90.2-review3 R3-silent-poweroff: the old entry is pruned on that close');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- 90.2 review round 3 (IN-01): a second Next before B's stream opens ---
# R3-trackwait: the advanced hold is kept through the jump's stop and LMS is still in
# STOPPED/TRACKWAIT on B. There LMS ignores a Skip (StreamingController Skip is _NoOp), so a
# second `+1` leaves LMS on index 1, no wrap. The hold is already advanced: the `+1` routes as a
# Connect Next (skip_next once) and the hold stays open. The daemon's change for the next title
# then cancels the hold, prunes the old entry and plays the next title once.
{
    my ($client, $ctl) = h_setup();
    local $Slim::Control::Request::ON_EXECUTE = \&h_lms_delete_model;
    $H_DEL_PLAYING = 0;
    h_open_hold($client, $ctl);
    h_landed($client);
    h_jump($client, $ctl, '1');
    h_stop($client, $ctl);
    h_jump($client, $ctl, '+1');           # LMS: Skip in STOPPED/TRACKWAIT is a no-op, index stays 1
    is_deeply($ctl->{skipCalls}, [ [ 'next', 'jump+1' ] ], '90.2-review3 R3-trackwait: the second Next routes as a Connect Next: skip_next once');
    is(scalar(h_log(qr/^Connect: hold closed by/)), 0, '90.2-review3 R3-trackwait: the hold stays open');
    is(scalar(h_log(qr/^Connect: hold advanced by foreign jump idx=/)), 1, '90.2-review3 R3-trackwait: no second advanced line');
    is(h_timers(), 1, '90.2-review3 R3-trackwait: the cap timer is still armed');
    is(scalar(h_deletes()), 0, '90.2-review3 R3-trackwait: nothing is deleted by the Next');
    h_change($client, $ctl, $H_NEX, 'departed');
    is(scalar(h_log(qr/^Connect: hold closed by cancel:change \(/)), 1, '90.2-review3 R3-trackwait: the daemon\'s change cancels the hold');
    is_deeply([ map { $_->{cmd}[2] } h_deletes() ], [ 0 ], '90.2-review3 R3-trackwait: the old entry is pruned on that close');
    is($H_DEL_PLAYING, 0, '90.2-review3 R3-trackwait: the entry LMS is on is never deleted');
    is(scalar(h_plays()), 1, '90.2-review3 R3-trackwait: the next title is played once');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- 90.2-01 idempotency ---
{
    my ($client, $ctl) = h_setup();
    h_open_hold($client, $ctl);
    h_landed($client);
    h_jump($client, $ctl, '1');
    h_jump($client, $ctl, '1');
    is(scalar(h_deletes()), 0, '90.2-01 I-repeat: a repeated jump deletes nothing');
    is(scalar(h_log(qr/^Connect: hold advanced by foreign jump/)), 1, '90.2-01 I-repeat: exactly ONE advanced line');
    is(h_timers(), 1, '90.2-01 I-repeat: the cap timer is still armed');
    is(scalar(h_log(qr/^Connect: hold closed by/)), 0, '90.2-01 I-repeat: no close line');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
{
    my ($client, $ctl) = h_setup();
    h_open_hold($client, $ctl);
    h_landed($client);
    h_jump($client, $ctl, '1');
    h_event($client, $ctl, \&Plugins::SpotOn::Connect::_onNewSong);
    @Slim::Control::Request::EXECUTED = ();
    @Slim::Utils::Log::LINES = ();
    h_jump($client, $ctl, '1');
    is(scalar(h_log(qr/^Connect: hold /)), 0, '90.2-01 I-after-close: a foreign jump after the close logs no hold line');
    is(scalar(@Slim::Control::Request::EXECUTED), 0, '90.2-01 I-after-close: ... and sends no request');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- 90.2-01 concurrency ---
{
    my ($client, $ctl) = h_setup();
    h_open_hold($client, $ctl);
    h_landed($client);
    h_jump($client, $ctl, '1');
    h_fire_at(1_790_000_060);
    is(scalar(h_log(qr/^Connect: hold closed by newsong reason=seen_by_check/)), 1, '90.2-01 C-timer: the cap re-check closes an advanced hold whose entry LMS plays (seen_by_check)');
    is(scalar(h_plays()), 0, '90.2-01 C-timer: no play');
    # 90.2 review R2 CR-01 (reverses round 1 IN-03): the close of an advanced hold prunes the OLD entry
    is_deeply([ map { $_->{cmd}[2] } h_deletes() ], [ 0 ], '90.2-01 C-timer: only the old entry is pruned (`playlist delete 0`), never the entry LMS plays (90.2-review2 CR-01)');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
{
    my ($client, $ctl) = h_setup();
    h_open_hold($client, $ctl);
    h_landed($client);
    h_event($client, $ctl, \&Plugins::SpotOn::Connect::_onNewSong);    # the newsong overtakes the jump notification
    is(scalar(h_log(qr/^Connect: hold closed by newsong \(/)), 1, '90.2-01 C-order: the newsong delivered first closes the hold');
    is_deeply([ map { $_->{cmd}[2] } h_deletes() ], [ 0 ], '90.2-01 C-order: and prunes index 0');
    @Slim::Control::Request::EXECUTED = ();
    @Slim::Utils::Log::LINES = ();
    h_jump($client, $ctl, '1');
    is(scalar(h_log(qr/^Connect: hold /)), 0, '90.2-01 C-order: the late jump notification adds no hold line');
    is(scalar(@Slim::Control::Request::EXECUTED), 0, '90.2-01 C-order: ... and no request');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- 90.2-01 G: no hold path deletes the entry LMS plays ---
{
    my ($client, $ctl) = h_setup();
    h_open_hold($client, $ctl);
    h_landed($client);
    h_jump($client, $ctl, '1');
    h_event($client, $ctl, \&Plugins::SpotOn::Connect::_onSeek, _newvalue => 50);
    is(scalar(grep { ($_->{cmd}[0] // '') eq 'playlist' && ($_->{cmd}[1] // '') eq 'delete' && ($_->{cmd}[2] // '') eq '1' } @Slim::Control::Request::EXECUTED), 0, '90.2-01 G-seek: a seek cancel after the advance sends no `playlist delete 1`');
    is(scalar(h_log(qr/^Connect: hold advanced by LMS idx=1, deferred entry kept \(/)), 1, '90.2-01 G-seek: `Connect: hold advanced by LMS idx=1, deferred entry kept` is logged once');
    is(scalar(h_log(qr/^Connect: hold closed by cancel:lms_seek /)), 1, '90.2-01 G-seek: the hold still closes cancel:lms_seek');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
{
    my ($client, $ctl) = h_setup();
    h_open_hold($client, $ctl);
    h_landed($client);
    h_jump($client, $ctl, '1');
    @Slim::Control::Request::EXECUTED = ();
    h_change($client, $ctl, $H_NEX, 'departed');
    is(scalar(grep { ($_->{cmd}[0] // '') eq 'playlist' && ($_->{cmd}[1] // '') eq 'delete' && ($_->{cmd}[2] // '') eq '1' } @Slim::Control::Request::EXECUTED), 0, '90.2-01 G-departed: a departed change after the advance sends no `playlist delete 1`');
    is(scalar(h_log(qr/^Connect: hold advanced by LMS idx=1, deferred entry kept \(/)), 1, '90.2-01 G-departed: the kept-entry line is logged once');
    is(scalar(h_log(qr/^Connect: hold closed by cancel:change /)), 1, '90.2-01 G-departed: the hold closes cancel:change');
    is(scalar(h_plays()), 1, '90.2-01 G-departed: the immediate `playlist play` follows');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- H-d: the safety timer -- ONE rule, fixed precedence d1, d4, d3, d2 ---
# d1: the player stopped (the tail drained, LMS did not advance) -> ONE fallback play at the cap
{
    my ($client, $ctl, $old) = h_setup();
    h_change($client, $ctl, $H_NEW, 'live');
    h_lms_inserted();
    @Slim::Control::Request::EXECUTED = ();
    $Slim::Player::Source::PLAYMODE = 'stop';
    h_fire_at(1_790_000_060);
    my @p = h_plays();
    is(scalar(@p), 1, '84-17 H-d d1: LMS stopped at the cap -> exactly ONE fallback `playlist play`');
    is_deeply($p[0]{cmd}, [ 'playlist', 'play', "spoton://track:$H_NEW" ], '84-17 H-d d1: ... of the deferred item');
    is(scalar(h_log(qr/^Connect: hold closed by cap reason=lms_stopped /)), 1, '84-17 H-d d1: `hold closed by cap reason=lms_stopped`');
    is_deeply($ctl->{clearHoldCalls}, [ [ $H_NEW ] ], '84-17 H-d d1: clearHold runs (before the fallback play)');
    is(h_timers(), 0, '84-17 H-d d1: no timer left');
    h_fire_at(1_790_000_200);
    is(scalar(h_plays()), 1, '84-17 H-d d1: and it never fires twice');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
# d2: LMS still plays the old url -> NO play at the cap, re-armed every HOLD_RECHECK_S
{
    my ($client, $ctl, $old) = h_setup();
    h_change($client, $ctl, $H_NEW, 'live');
    h_lms_inserted();
    @Slim::Control::Request::EXECUTED = ();
    h_fire_at(1_790_000_060);
    is(scalar(h_plays()), 0, '84-17 H-d d2: LMS still plays the old title at the cap -> NO play (pre-fix draft played blindly)');
    is(h_timers(), 1, '84-17 H-d d2: re-armed');
    is($Slim::Utils::Timers::TIMERS[0][1], 1_790_000_065, '84-17 H-d d2: ... every HOLD_RECHECK_S (5 s)');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
# d3: the ceiling -- 180 s of accumulated PLAYING time on the old url -> play (reason=ceiling)
{
    my ($client, $ctl, $old) = h_setup();
    h_change($client, $ctl, $H_NEW, 'live');
    h_lms_inserted();
    @Slim::Control::Request::EXECUTED = ();
    my $t = 1_790_000_060;
    my $played_at;
    while ($t <= 1_790_000_400) {
        h_fire_at($t);
        if (h_plays()) { $played_at = $t; last; }
        $t += 5;
    }
    is($played_at, 1_790_000_180, '84-17 H-d d3: the ceiling plays after 180 s of PLAYING time (not before)');
    is(scalar(h_log(qr/^Connect: hold closed by cap reason=ceiling /)), 1, '84-17 H-d d3: `hold closed by cap reason=ceiling`');
    is(scalar(h_plays()), 1, '84-17 H-d d3: exactly one play');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
# d4a: the app's pause (connectSessionPaused, GH #158) -- never plays, at the cap and past 180 s
{
    my ($client, $ctl, $old) = h_setup();
    h_change($client, $ctl, $H_NEW, 'live');
    h_lms_inserted();
    @Slim::Control::Request::EXECUTED = ();
    $client->pluginData(connectSessionPaused => 1);
    $Slim::Player::Source::PLAYMODE = 'pause';
    for (my $t = 1_790_000_060; $t <= 1_790_000_400; $t += 5) { h_fire_at($t); }
    is(scalar(h_plays()), 0, '84-17 H-d d4a: the app\'s pause at the cap and past 180 s NEVER plays');
    is(h_timers(), 1, '84-17 H-d d4a: the timer keeps re-arming indefinitely');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
# d4b: an LMS-side user pause (playmode pause, connectSessionPaused 0) -- never plays; after the resume the ceiling resumes its count
{
    my ($client, $ctl, $old) = h_setup();
    h_change($client, $ctl, $H_NEW, 'live');
    h_lms_inserted();
    @Slim::Control::Request::EXECUTED = ();
    h_fire_at(1_790_000_060);                      # playing: 60 s counted
    $Slim::Player::Source::PLAYMODE = 'pause';
    for (my $t = 1_790_000_065; $t <= 1_790_000_300; $t += 5) { h_fire_at($t); }
    is(scalar(h_plays()), 0, '84-17 H-d d4b: an LMS-side user pause at the cap and past 180 s NEVER plays (pre-fix: played at 180 s)');
    $Slim::Player::Source::PLAYMODE = 'play';      # resumed
    h_fire_at(1_790_000_305);
    is(scalar(h_plays()), 0, '84-17 H-d d4b: after the resume the ceiling continues with its OLD count (60 s + 5), no play yet');
    my $played_at;
    for (my $t = 1_790_000_310; $t <= 1_790_000_600; $t += 5) { h_fire_at($t); if (h_plays()) { $played_at = $t; last; } }
    is($played_at, 1_790_000_420, '84-17 H-d d4b: ... and plays only when 180 s of PLAYING time have accumulated');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- H-e: far ahead of the audible end, and dropped positions ---
{
    my ($client, $ctl, $old) = h_setup(elapsed => 42, duration => 200);    # the LMS clock 42 s into a 200 s title
    h_change($client, $ctl, $H_NEW, 'live');
    h_lms_inserted();
    is(scalar(h_plays()), 0, '84-17 H-e: a `live` frame far ahead of the audible end also defers (no `playlist play`)');
    @Slim::Control::Request::EXECUTED = ();
    h_fire_at(1_790_000_060);
    is(scalar(h_plays()), 0, '84-17 H-e: ... and the cap timer re-checks instead of playing while LMS still plays the old item');

    # every seek ... deferred and every resume <deferredId> <pos> is dropped
    @Slim::Utils::Log::LINES = ();
    $client->pluginData(connectStartTime => 0);
    h_connect($client, $ctl, _cmd => 'seek', _p2 => '242.603', _p4 => 'deferred');
    h_connect($client, $ctl, _cmd => 'resume', _p2 => $H_NEW, _p3 => '242.605', _p4 => 'deferred');
    h_connect($client, $ctl, _cmd => 'seek', _p2 => '12.000', _p4 => 'deferred');                     # a later re-anchor pair
    h_connect($client, $ctl, _cmd => 'resume', _p2 => $H_NEW, _p3 => '12.100');                       # a storm resume, unmarked id match
    is(sprintf('%.2f', $old->startOffset), '12.34',
        '84-17 H-e: the playing song\'s startOffset never changes during the hold (pre-fix: -10 .. +232)');
    is(scalar(h_log(qr/^Connect: deferred position dropped pos=/)), 4, '84-17 H-e: one `Connect: deferred position dropped pos=<p>` line each');
    is($client->pluginData('progress') // 0, 0, '84-17 H-e: nothing is stored for the new song');
    ok(scalar(grep { $_->{cmd}[0] eq 'pause' && $_->{cmd}[1] eq '0' } @Slim::Control::Request::EXECUTED),
        '84-17 H-e: the resume\'s [pause, 0] stays (a no-op on a playing player)');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
# the marker without a hold changes nothing (a deferred seek with no hold is handled as today)
{
    my ($client, $ctl, $old) = h_setup(so => 0, elapsed => 10);
    h_connect($client, $ctl, _cmd => 'seek', _p2 => '12.500', _p4 => 'deferred');
    is(sprintf('%.2f', $old->startOffset), '2.50', '84-17 H-e: a `seek ... deferred` while NO hold is open is applied as today');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- H-g: a change without via (a nachziehen re-emit) while a hold is open ---
{
    my ($client, $ctl, $old) = h_setup();
    h_change($client, $ctl, $H_NEW, 'live');
    h_lms_inserted();
    @Slim::Control::Request::EXECUTED = ();
    h_change($client, $ctl, $H_NEW, undef);
    is(scalar(h_log(qr/^Connect: hold closed by cancel:change /)), 1, '84-17 H-g: a change without via cancels the hold');
    is(scalar(h_plays()), 1, '84-17 H-g: ... and takes the immediate `playlist play` (the safe direction)');
    is(h_timers(), 0, '84-17 H-g: no second hold');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- H-i: the hold only when LMS's own advance will open the deferred item ---
{
    my ($client, $ctl, $old) = h_setup(repeat => 1);
    h_change($client, $ctl, $H_NEW, 'live');
    is(scalar(h_log(qr/^Connect: hold skipped reason=repeat_one /)), 1, '84-17 H-i: repeat-one -> `Connect: hold skipped reason=repeat_one`');
    is(scalar(h_plays()), 1, '84-17 H-i: repeat-one takes the immediate `playlist play` (LMS would re-open the OLD url)');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
for my $dur (undef, 0) {
    my ($client, $ctl, $old) = h_setup(duration => $dur);
    h_change($client, $ctl, $H_NEW, 'live');
    my $label = defined $dur ? $dur : 'undef';
    is(scalar(h_log(qr/^Connect: hold skipped reason=no_duration /)), 1, "84-17 H-i: duration $label -> `hold skipped reason=no_duration`");
    is(scalar(h_plays()), 1, "84-17 H-i: duration $label takes the immediate `playlist play` (the radio-retry branch would re-stream the OLD url)");
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
for my $rep (0, 2) {
    my ($client, $ctl, $old) = h_setup(repeat => $rep);
    h_change($client, $ctl, $H_NEW, 'live');
    is(scalar(h_plays()), 0, "84-17 H-i: repeat $rep with a duration > 0 holds");
    is(scalar(h_inserts()), 1, "84-17 H-i: repeat $rep inserts the deferred item");
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
{
    my ($client, $ctl, $old) = h_setup(isPlaying => 0);
    h_change($client, $ctl, $H_NEW, 'live');
    is(scalar(h_log(qr/^Connect: hold skipped reason=not_playing /)), 1, '84-17 H-i: a paused/stopped LMS has no tail -> `hold skipped reason=not_playing`');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- 79-51 D3 (runaway, E6): the hold is not taken for an LMS stream that has not started playing -------------
# The 094204 album start: `change ... via=live hold=1` landed on a Redbone stream that never got a byte. LMS counted as
# playing in the non-strict sense (BUFFERING is neither STOPPED nor PAUSED, StreamingController.pm:1676-1679), but a
# never-fed stream cannot leave BUFFERING. `_holdSkipReason` reads the pair `_stuckRebuffer` reads: non-strict isPlaying,
# strict isPlaying(1) false, StreamingController buffering() == 1 (initial buffering).
{
    package Test::FakeCtlBuf;
    our @ISA = ('Test::FakeController');
    sub buffering { return $_[0]->{buffering}; }

    package Test::FakeClientD3;
    our @ISA = ('Test::FakeClientSong');
    # non-strict isPlaying is {isPlaying}; the strict one is {strict}
    sub isPlaying { my ($self, $really) = @_; return $really ? ($self->{strict} ? 1 : 0) : ($self->{isPlaying} ? 1 : 0); }

    package main;

    sub d3_setup {
        my (%o) = @_;
        my ($client, $ctl, $old) = h_setup();
        bless $client, 'Test::FakeClientD3';
        $client->{isPlaying}  = 1;
        $client->{strict}     = $o{strict} ? 1 : 0;
        $client->{controller} = Test::FakeCtlBuf->new(buffering => $o{buffering});
        return ($client, $ctl, $old);
    }
}
{
    my ($client, $ctl, $old) = d3_setup(strict => 0, buffering => 1);
    h_change($client, $ctl, $H_NEW, 'live');
    is(scalar(h_log(qr/^Connect: hold skipped reason=not_started /)), 1,
        '79-51 D3-1: LMS in initial buffering (isPlaying, not isPlaying(1), buffering() 1) -> `Connect: hold skipped reason=not_started`');
    is(scalar(h_plays()), 1, '79-51 D3-1: ... exactly one `playlist play spoton://track:<new>`');
    is(scalar(h_inserts()), 0, '79-51 D3-1: ... and no insert (no hold)');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
{
    my ($client, $ctl, $old) = d3_setup(strict => 0, buffering => 2);
    h_change($client, $ctl, $H_NEW, 'live');
    is(scalar(h_log(qr/^Connect: hold skipped reason=not_started /)), 0, '79-51 D3-2: a rebuffer (buffering() 2) is not `not_started`');
    is(scalar(h_plays()), 0, '79-51 D3-2: ... the hold is taken (no immediate play)');
    is(scalar(h_inserts()), 1, '79-51 D3-2: ... the deferred item is inserted');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}
{
    my ($client, $ctl, $old) = d3_setup(strict => 1, buffering => 0);
    h_change($client, $ctl, $H_NEW, 'live');
    is(scalar(h_log(qr/^Connect: hold skipped reason=not_started /)), 0, '79-51 D3-3: a playing stream (isPlaying(1), buffering() 0) is not `not_started`');
    is(scalar(h_plays()), 0, '79-51 D3-3: ... the hold is taken (84-17 H-i unchanged)');
    is(scalar(h_inserts()), 1, '79-51 D3-3: ... the deferred item is inserted');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# --- 79-51 D1-C1: the Connect side of D1's empty position ------------------------------------------------------------
# A new-context resume names the album's first title and carries NO position (the resume is released for THAT title, never
# with the paused old title's figure). LMS plays spoton://track:<new> in a Connect session: `pause 0` executes, no
# startOffset write (Connect.pm `defined $position && $position ne ''`), no jumpToTime.
{
    my ($client, $ctl, $old) = h_setup();
    $client->{song}{url} = "spoton://track:$H_NEW";
    $client->pluginData(connectStartTime => 0);
    $client->pluginData(newTrack => 0);
    @Slim::Control::Request::EXECUTED = ();
    @Test::FakeController::JUMPS = ();
    my $so_before = $old->{so};
    h_connect($client, $ctl, _cmd => 'resume', _p2 => $H_NEW, _p3 => '');
    is(scalar(h_cmds(sub { ($_[0] // '') eq 'pause' && ($_[1] // '') eq '0' })), 1, "79-51 D1-C1: `resume <new id> ''` executes exactly one `pause 0`");
    is(scalar(h_plays()), 0, "79-51 D1-C1: ... no re-entry `playlist play` (LMS is on the new title already)");
    is($old->{so}, $so_before, "79-51 D1-C1: ... and no startOffset write (an empty position)");
    is(scalar(@Test::FakeController::JUMPS), 0, "79-51 D1-C1: ... and no jumpToTime");
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

{
    no warnings 'redefine';
    *Time::HiRes::time = $H_REAL_TIME;
}

# ==================================================================
# 84.3-01 (D-01..D-07, D-11): the Connect context-end settle. LMS discards the
# context-end pause while it rebuffers (StreamingController Pause row
# BUFFERING -> _NoOp, SC:133-139) and stays BUFFERING; Connect.pm must settle
# that state with ONE source-marked ['stop'] -- and only that state.
# Test::FakeLms is a small LMS state-table double: fake_lms_rows (installed as
# $Slim::Control::Request::ON_EXECUTE) turns a pause into PAUSED only when LMS
# was PLAYING, so "pause discarded" is modelled by construction, not by hand.
# ==================================================================
package Test::FakeLmsController;
sub new         { my ($class, $lms) = @_; return bless { lms => $lms }, $class; }
# SC:1697-1702: buffering() is 2 for a rebuffer, 1 for an initial buffering.
sub buffering   { my $l = $_[0]->{lms}; return $l->{state} eq 'BUFFERING' ? ($l->{rebuffering} ? 2 : 1) : 0; }
sub playingSongElapsed  { return $_[0]->{lms}->{elapsed}; }
sub playingSongDuration { return $_[0]->{lms}->{duration}; }

package Test::FakeLms;
our @ISA = ('Test::FakeClient');
our %REG;
sub new {
    my $class = shift;
    my $self  = $class->SUPER::new(power => 1, state => 'PLAYING', rebuffering => 0, fullness => 0,
        elapsed => 0, duration => 0, url => '', synced => 0, @_);
    $REG{ $self->{id} } = $self;
    return $self;
}
sub isPlaying {
    my ($self, $really) = @_;
    return ($self->{state} eq 'PLAYING' ? 1 : 0) if $really;
    return ($self->{state} ne 'STOPPED' && $self->{state} ne 'PAUSED') ? 1 : 0;
}
sub isPaused     { return $_[0]->{state} eq 'PAUSED'  ? 1 : 0; }
sub isStopped    { return $_[0]->{state} eq 'STOPPED' ? 1 : 0; }
sub isSynced     { return $_[0]->{synced} ? 1 : 0; }
sub bufferFullness { return $_[0]->{fullness}; }
sub controller   { return Test::FakeLmsController->new($_[0]); }
sub playingSong  { return length($_[0]->{url}) ? Test::FakeSongC4->new(url => $_[0]->{url}) : undef; }
sub songElapsedSeconds { return $_[0]->{elapsed}; }

package main;

sub fake_lms_rows {
    my ($req) = @_;
    my $lms = $Test::FakeLms::REG{ $req->{clientid} } or return;
    my $c = $req->{cmd} || [];
    if (($c->[0] // '') eq 'pause' && ($c->[1] // '') eq '1') {
        $lms->{state} = 'PAUSED' if $lms->{state} eq 'PLAYING';    # BUFFERING: Pause row _NoOp
    }
    elsif (($c->[0] // '') eq 'stop') {
        $lms->{state} = 'STOPPED';                                  # Stop row _Stop
    }
}

sub settle_stops {
    return grep { ref($_->{cmd}) eq 'ARRAY' && ($_->{cmd}[0] // '') eq 'stop' } @Slim::Control::Request::EXECUTED;
}
sub settle_warns { return grep { index($_, 'Connect: context-end settle -- ') == 0 } @Slim::Utils::Log::WARNS; }
sub check_infos  { return grep { index($_, 'Connect: context-end check -- ')  == 0 } @Slim::Utils::Log::LINES; }
sub settle_timers {
    my ($client) = @_;
    my $cb = Plugins::SpotOn::Connect->can('_settleFire');
    return () unless $cb;
    return grep { $_->[0] == $client && $_->[2] == $cb } @Slim::Utils::Timers::TIMERS;
}
sub n_settle_timers { my @t = settle_timers($_[0]); return scalar(@t); }
sub n_settle_stops  { my @t = settle_stops();       return scalar(@t); }

sub s_lms {
    my (%a) = @_;
    my $lms = Test::FakeLms->new(%a);
    start_session($lms);
    Plugins::SpotOn::Connect->bindConnectClaim($lms, 'transfer');
    $lms->pluginData(connectStartTime => 0);     # past CONNECT_START_GRACE
    $lms->pluginData(newTrack => 0);
    @Slim::Control::Request::EXECUTED = ();
    @Slim::Utils::Log::WARNS = ();
    @Slim::Utils::Log::LINES = ();
    @Slim::Utils::Timers::TIMERS = ();
    return $lms;
}

sub s_event {
    my ($lms, %p) = @_;
    local $Slim::Control::Request::ON_EXECUTE = \&fake_lms_rows;
    Plugins::SpotOn::Connect::_connectEvent(Test::FakeRequest->new($lms, %p));
}

sub s_idx {   # index of the first executed request matching cmd[0] (and cmd[1] when given), or -1
    my ($c0, $c1) = @_;
    for my $i (0 .. $#Slim::Control::Request::EXECUTED) {
        my $c = $Slim::Control::Request::EXECUTED[$i]{cmd};
        next unless ref($c) eq 'ARRAY' && ($c->[0] // '') eq $c0;
        next if defined $c1 && ($c->[1] // '') ne $c1;
        return $i;
    }
    return -1;
}

my $S_URL = 'spoton://track:5oiTnaEHK3OFDZIL8AIYwu';

# --- S1: the run13 race, real values (server.log.2026-10-13.gz lines 35083-35104:
# 01:14:41.0023 playerOutputUnderrun decoder 3896 / output 0, OutputUnderrun in
# PLAYING-STREAMING -> _Rebuffer, 01:14:41.0457 `Pause in BUFFERING-STREAMING ->
# _NoOp`; LMS clock 118.491 + 82.624 = 201.115, duration 201.142) ---
{
    my $lms = s_lms(state => 'BUFFERING', rebuffering => 1, fullness => 3896,
        elapsed => 201.115, duration => 201.142, url => $S_URL);
    s_event($lms, _cmd => 'stop');
    my @stops = settle_stops();
    my @w     = settle_warns();
    is(scalar(@stops), 1, '84.3 S1: real-run13 -- the stuck context end settles with exactly one stop');
    is($stops[0] ? $stops[0]->source : undef, 'Plugins::SpotOn::Connect',
        '84.3 S1: real-run13 -- the stop is source-marked (Plugins::SpotOn::Connect)');
    ok(s_idx('pause', '1') >= 0 && s_idx('stop') > s_idx('pause', '1'),
        '84.3 S1: real-run13 -- the stop comes after the [pause,1]');
    is(scalar(@w), 1, '84.3 S1: real-run13 -- exactly one settle warn line');
    like($w[0] // '', qr/via=immediate songTime=201\.115 duration=201\.142 fullness=3896/,
        '84.3 S1: real-run13 -- the warn line carries via/songTime/duration/fullness');
    is($lms->pluginData('connectSessionPaused'), 1, '84.3 S1: real-run13 -- connectSessionPaused stays 1');
    my @bad = grep {
        my $c = $_->{cmd};
        ref($c) eq 'ARRAY' && ( ($c->[0] // '') eq 'power'
            || (($c->[0] // '') eq 'playlist' && ($c->[1] // '') eq 'clear')
            || (($c->[0] // '') eq 'pause' && ($c->[1] // '') eq '0') )
    } @Slim::Control::Request::EXECUTED;
    is(scalar(@bad) + n_settle_timers($lms), 0,
        '84.3 S1: real-run13 -- no playlist clear, power or unpause request and no grace timer');
    ok($lms->{state} eq 'STOPPED' && Plugins::SpotOn::Connect->isSpotifyConnect($lms),
        '84.3 S1: real-run13 -- LMS ends STOPPED and the Connect claim stays bound');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}

# --- S2: the 2026-10-09 20:34 race, real values (server.log.2026-10-09.gz lines
# 84563-84583: 20:34:12.0035 playerOutputUnderrun decoder 848 / output 0,
# 20:34:12.4239 `Pause in BUFFERING-STREAMING -> _NoOp`; clock 140.1 + 63.581 =
# 203.681 capped by playingSongElapsed to the duration 201.142) ---
{
    my $lms = s_lms(state => 'BUFFERING', rebuffering => 1, fullness => 848,
        elapsed => 201.142, duration => 201.142, url => $S_URL);
    s_event($lms, _cmd => 'stop');
    my @w = settle_warns();
    is(n_settle_stops(), 1, '84.3 S2: real-2034 -- the capped-clock race settles with one stop');
    like($w[0] // '', qr/via=immediate songTime=201\.142 duration=201\.142 fullness=848/,
        '84.3 S2: real-2034 -- the warn line carries the capped clock and fullness 848');
    is($lms->pluginData('connectSessionPaused'), 1, '84.3 S2: real-2034 -- connectSessionPaused stays 1');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}

# --- S3: the honoured context-end pause, real values (run8: server.log.2026-10-09.gz
# lines 93726-93757: 21:09:27.9899 `Pause in PLAYING-STREAMING -> _Pause`, decoder
# 3800 / output 0; status series last row `pause 201.142`) ---
{
    my $lms = s_lms(state => 'PLAYING', rebuffering => 0, fullness => 3800,
        elapsed => 201.142, duration => 201.142, url => $S_URL);
    s_event($lms, _cmd => 'stop');
    my @ci = check_infos();
    is(n_settle_stops(), 0, '84.3 S3: real-run8 -- an honoured pause issues no stop');
    is(n_settle_timers($lms), 0, '84.3 S3: real-run8 -- an honoured pause arms no timer');
    ok(scalar(@ci) == 1 && $ci[0] =~ /no settle \(pause_honoured\)/,
        '84.3 S3: real-run8 -- exactly one check info `no settle (pause_honoured)`');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}

# ==================================================================
# 84.3-01 Task 2 (D-02, D-05): the grace re-check, the cancel sites and every
# must-NOT case. None of S4-S10 replays a real recording: every name carries
# `synthetic --` so a PASS cannot be read as real-material proof.
# ==================================================================
package Test::FakeStopReq93;
sub new    { my ($class, %a) = @_; return bless {%a}, $class; }
sub client { return $_[0]->{client}; }
sub source { return $_[0]->{source}; }

# Test::FakeCtlS93 -- FakeCtlD02 plus the `observed` accessor the backend role's state() reads
# (observedTrack / status): without it a connect-mode double never reports an observed track.
package Test::FakeCtlS93;
our @ISA = ('Test::FakeCtlD02');
sub observed { return $_[0]->{observed}; }

package main;

sub s_event_ctl {   # one event with a FakeCtlD02 behind Control->for_client
    my ($lms, $ctl, %p) = @_;
    no warnings 'redefine';
    local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl };
    s_event($lms, %p);
}

sub s_arm {   # the S5 grace state: BUFFERING (not rebuffering), clock near the end
    my $lms = s_lms(state => 'BUFFERING', rebuffering => 0, fullness => 3896,
        elapsed => 200.9, duration => 201.142, url => $S_URL);
    s_event($lms, _cmd => 'stop');
    return $lms;
}

sub s_stuck {   # what the seek echo + the lingering rebuffer look like at fire time
    my ($lms) = @_;
    $lms->{elapsed} = 0;
    $lms->{rebuffering} = 1;
}

sub s_fire { Slim::Utils::Timers::fire_due(Time::HiRes::time() + 2); }

sub n_infos { my ($re) = @_; my @i = grep { $_ =~ $re } check_infos(); return scalar(@i); }

# --- S4: a stuck rebuffer mid-title never settles (D-04) ---
{
    my $lms = s_lms(state => 'BUFFERING', rebuffering => 1, fullness => 3896,
        elapsed => 120.0, duration => 201.142, url => $S_URL);
    s_event($lms, _cmd => 'stop');
    is(n_settle_stops(), 0, '84.3 S4: synthetic -- a stuck rebuffer at 120.0 of 201.142 s sends no stop');
    is(n_settle_timers($lms), 0, '84.3 S4: synthetic -- ... and arms no grace timer');
    is(n_infos(qr/no settle \(not_context_end\)/), 1, '84.3 S4: synthetic -- ... check info `no settle (not_context_end)`');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}

# --- S5: playing-but-not-stuck at the context end -> ONE grace timer, then one stop from the snapshot ---
{
    my $t0  = Time::HiRes::time();
    my $lms = s_arm();
    my $t1  = Time::HiRes::time();
    my @tm  = settle_timers($lms);
    is(n_settle_stops(), 0, '84.3 S5: synthetic -- no stop at the immediate check (LMS not stuck yet)');
    is(scalar(@tm), 1, '84.3 S5: synthetic -- exactly one grace timer is armed');
    ok(@tm && $tm[0][1] >= $t0 + 1.5 && $tm[0][1] <= $t1 + 1.5,
        '84.3 S5: synthetic -- ... due SETTLE_GRACE_S = 1.5 s after the stop');
    s_stuck($lms);    # clock zeroed on purpose (KF-3), rebuffer now stuck
    s_fire();
    my @stops = settle_stops();
    my @w     = settle_warns();
    is(scalar(@stops), 1, '84.3 S5: synthetic -- the grace fire settles with exactly one stop');
    is($stops[0] ? $stops[0]->source : undef, 'Plugins::SpotOn::Connect', '84.3 S5: synthetic -- ... source-marked');
    like($w[0] // '', qr/via=grace songTime=200\.900 duration=201\.142 fullness=3896/,
        '84.3 S5: synthetic -- ... the warn line is `via=grace` with the SNAPSHOT clock 200.900, not the zeroed LMS clock');
    @Slim::Control::Request::EXECUTED = ();
    s_fire();
    is(n_settle_stops(), 0, '84.3 S5: synthetic -- a second fire settles nothing');
    ok(!$lms->pluginData('connectCtxEnd'), '84.3 S5: synthetic -- connectCtxEnd is cleared');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}

# --- S6a: a resume event cancels the armed grace timer (the timer-presence assertion is what turns red
# when the cancel site is missing -- the fire-time veto alone would hide it) ---
{
    my $lms = s_arm();
    my $ctl = Test::FakeCtlS93->new(mode => 'connect', client => $lms,
        observed => { track => 'spotify:track:5oiTnaEHK3OFDZIL8AIYwu', status => 'playing' });
    s_event_ctl($lms, $ctl, _cmd => 'resume', _p2 => '5oiTnaEHK3OFDZIL8AIYwu', _p3 => '0.000');
    is(n_settle_timers($lms), 0, '84.3 S6a: synthetic -- right after the resume event no grace timer is left');
    ok(!$lms->pluginData('connectCtxEnd'), '84.3 S6a: synthetic -- ... and the snapshot is cleared');
    s_stuck($lms);
    @Slim::Control::Request::EXECUTED = ();
    s_fire();
    is(n_settle_stops(), 0, '84.3 S6a: synthetic -- ... and a later fire sends no stop');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}

# --- S6b-e: the fire-time veto, each from the S5 armed state with exactly one thing changed ---
{
    my $lms = s_arm();
    s_stuck($lms);
    $lms->{url} = 'spoton://track:4iV5W9uYEdYUVa79Axb7Rh';
    s_fire();
    ok(n_settle_stops() == 0 && n_infos(qr/grace skipped \(url_changed\)/) == 1,
        '84.3 S6b: synthetic -- url changed before the fire: no stop, `grace skipped (url_changed)`');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}
{
    my $lms = s_arm();
    s_stuck($lms);
    $lms->{state} = 'PAUSED';
    s_fire();
    ok(n_settle_stops() == 0 && n_infos(qr/grace skipped \(not_stuck\)/) == 1,
        '84.3 S6c: synthetic -- LMS paused before the fire: no stop, `grace skipped (not_stuck)`');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}
{
    my $lms = s_arm();
    s_stuck($lms);
    $lms->pluginData(connectSessionPaused => 0);
    s_fire();
    ok(n_settle_stops() == 0 && n_infos(qr/grace skipped \(session_resumed\)/) == 1,
        '84.3 S6d: synthetic -- connectSessionPaused 0 before the fire: no stop, `grace skipped (session_resumed)`');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}
{
    my $lms = s_arm();
    s_stuck($lms);
    $lms->{fullness} = 9000;
    s_fire();
    # 84.3-rev WR-01: the FIRST data_arriving is a one-time re-arm, not a verdict (the terminal
    # `grace skipped (data_arriving)` is the second one, S11b)
    ok(n_settle_stops() == 0 && n_infos(qr/grace re-armed \(data_arriving\)/) == 1,
        '84.3 S6e: synthetic -- buffer fullness grew before the fire: no stop, `grace re-armed (data_arriving)`');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}

# --- S11 (84.3-REVIEW WR-01): the arm-time fullness is a small start-buffering reading, the fire sees
# the larger post-underrun residue. The first data_arriving re-arms ONCE with the current fullness as
# the new baseline; the second fire settles because the rebuffer persists with unchanged fullness ---
{
    my $lms = s_arm();                       # arm baseline 3896
    $lms->{fullness} = 9000;                 # grew arm -> fire 1
    s_stuck($lms);
    s_fire();                                # fire 1
    my $ctx = $lms->pluginData('connectCtxEnd');
    ok(n_settle_stops() == 0 && n_infos(qr/grace re-armed \(data_arriving\)/) == 1,
        '84.3 S11: synthetic -- fire 1 sees grown fullness: no stop, one `grace re-armed (data_arriving)`');
    # 84.3-rev IN-05: the re-arm line carries old and new fullness, so a re-armed settle keeps the
    # stop-instant reading in the log
    is(n_infos(qr/grace re-armed \(data_arriving\) fullness=3896->9000 /), 1,
        '84.3 S11: synthetic -- ... the re-arm line logs `fullness=3896->9000` (stop-instant -> fire 1)');
    is(n_settle_timers($lms), 1, '84.3 S11: synthetic -- ... exactly one timer is left (D-02: at most one per client)');
    ok(ref($ctx) eq 'HASH' && $ctx->{rearmed} && $ctx->{fullness} == 9000,
        '84.3 S11: synthetic -- ... the snapshot is re-armed with the current fullness 9000 as the new baseline');
    s_fire();                                # fire 2: unchanged, rebuffer persists
    my @stops = settle_stops();
    my @w     = settle_warns();
    is(scalar(@stops), 1, '84.3 S11: synthetic -- fire 2 (fullness unchanged, rebuffer persists) settles with exactly one stop');
    is($stops[0] ? $stops[0]->source : undef, 'Plugins::SpotOn::Connect', '84.3 S11: synthetic -- ... source-marked');
    like($w[0] // '', qr/via=grace songTime=200\.900 duration=201\.142 fullness=9000/,
        '84.3 S11: synthetic -- ... the warn line is `via=grace` with the snapshot clock and the re-armed fullness');
    is(n_settle_timers($lms), 0, '84.3 S11: synthetic -- ... no timer is left');
    ok(!$lms->pluginData('connectCtxEnd'), '84.3 S11: synthetic -- ... connectCtxEnd is cleared');
    @Slim::Control::Request::EXECUTED = ();
    s_fire();
    is(n_settle_stops(), 0, '84.3 S11: synthetic -- a further fire settles nothing');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}

# --- S11b: fullness grows again on fire 2 -> a second data_arriving stays terminal ("LMS is recovering") ---
{
    my $lms = s_arm();
    $lms->{fullness} = 9000;
    s_stuck($lms);
    s_fire();                                # fire 1: re-arm
    $lms->{fullness} = 12000;                # grew again fire 1 -> fire 2
    s_fire();                                # fire 2
    ok(n_settle_stops() == 0 && n_infos(qr/grace skipped \(data_arriving\)/) == 1,
        '84.3 S11b: synthetic -- fullness grows again on fire 2: no stop, terminal `grace skipped (data_arriving)`');
    is(n_infos(qr/grace re-armed/), 1, '84.3 S11b: synthetic -- ... and it was re-armed only once');
    is(n_settle_timers($lms), 0, '84.3 S11b: synthetic -- ... no timer is left');
    ok(!$lms->pluginData('connectCtxEnd'), '84.3 S11b: synthetic -- ... connectCtxEnd is cleared');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}

# --- S11c: a cancel site (the resume event) between fire 1 and fire 2 kills the RE-ARMED timer ---
{
    my $lms = s_arm();
    $lms->{fullness} = 9000;
    s_stuck($lms);
    s_fire();                                # fire 1: re-arm
    is(n_settle_timers($lms), 1, '84.3 S11c: synthetic -- (setup) the re-armed timer is pending');
    my $ctl = Test::FakeCtlS93->new(mode => 'connect', client => $lms,
        observed => { track => 'spotify:track:5oiTnaEHK3OFDZIL8AIYwu', status => 'playing' });
    s_event_ctl($lms, $ctl, _cmd => 'resume', _p2 => '5oiTnaEHK3OFDZIL8AIYwu', _p3 => '0.000');
    is(n_settle_timers($lms), 0, '84.3 S11c: synthetic -- the resume event cancels the re-armed timer');
    ok(!$lms->pluginData('connectCtxEnd'), '84.3 S11c: synthetic -- ... and clears the snapshot');
    s_stuck($lms);
    @Slim::Control::Request::EXECUTED = ();
    s_fire();
    is(n_settle_stops(), 0, '84.3 S11c: synthetic -- ... so a later fire sends no stop');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}

# --- S11d: the D-05 vetoes apply on the SECOND fire exactly as on the first (url changed, LMS paused) ---
{
    my $lms = s_arm();
    $lms->{fullness} = 9000;
    s_stuck($lms);
    s_fire();
    $lms->{url} = 'spoton://track:4iV5W9uYEdYUVa79Axb7Rh';
    s_fire();
    ok(n_settle_stops() == 0 && n_infos(qr/grace skipped \(url_changed\)/) == 1,
        '84.3 S11d: synthetic -- url changed before fire 2: no stop, `grace skipped (url_changed)`');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}
{
    my $lms = s_arm();
    $lms->{fullness} = 9000;
    s_stuck($lms);
    s_fire();
    $lms->{state} = 'PAUSED';
    s_fire();
    ok(n_settle_stops() == 0 && n_infos(qr/grace skipped \(not_stuck\)/) == 1,
        '84.3 S11d: synthetic -- LMS paused before fire 2: no stop, `grace skipped (not_stuck)`');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}

# --- S12 (84.3-REVIEW IN-02): a grace timer is armed, then a second stop event of the SAME title settles
# immediately (LMS now rebuffering, clock still at the title end). The immediate settle cancels the
# pending grace timer: no stray fire after STOPPED, no stale snapshot, no second skip line ---
{
    my $lms = s_arm();
    is(n_settle_timers($lms), 1, '84.3 S12: synthetic -- (setup) the first stop event armed one grace timer');
    $lms->{rebuffering} = 1;                 # LMS has meanwhile rebuffered; clock stays at 200.9
    s_event($lms, _cmd => 'stop');           # second stop event -> immediate settle
    is(n_settle_stops(), 1, '84.3 S12: synthetic -- the second stop event settles immediately with one stop');
    is(n_settle_timers($lms), 0, '84.3 S12: synthetic -- ... and the earlier-armed grace timer is cancelled');
    ok(!$lms->pluginData('connectCtxEnd'), '84.3 S12: synthetic -- ... and no stale snapshot is left');
    @Slim::Control::Request::EXECUTED = ();
    @Slim::Utils::Log::LINES = ();
    s_fire();
    ok(n_settle_stops() == 0 && n_infos(qr/grace skipped/) == 0,
        '84.3 S12: synthetic -- ... so a later fire sends no stop and logs no `grace skipped`');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}

# --- S13 (84.3-REVIEW IN-03): the armed snapshot carries ONE fullness field (the stop-instant
# value the settle warn line prints and the fire veto compares); no duplicate `fullnessAtArm` ---
{
    my $lms = s_arm();
    my $ctx = $lms->pluginData('connectCtxEnd');
    ok(ref($ctx) eq 'HASH', '84.3 S13: synthetic -- (setup) the grace arm stores a snapshot hashref');
    is(ref($ctx) eq 'HASH' ? $ctx->{fullness} : undef, 3896,
        '84.3 S13: synthetic -- the snapshot carries the stop-instant fullness 3896 in `fullness`');
    ok(ref($ctx) eq 'HASH' && !exists $ctx->{fullnessAtArm},
        '84.3 S13: synthetic -- ... and no duplicate `fullnessAtArm` field');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}

# --- S7: a second stop event after the settle does nothing (idempotence, KF-8/OQ-2) ---
{
    my $lms = s_lms(state => 'BUFFERING', rebuffering => 1, fullness => 3896,
        elapsed => 201.115, duration => 201.142, url => $S_URL);
    s_event($lms, _cmd => 'stop');
    is(n_settle_stops(), 1, '84.3 S7: synthetic -- (setup) the first stop event settled once');
    @Slim::Control::Request::EXECUTED = ();
    s_event($lms, _cmd => 'stop');
    is(n_settle_stops(), 0, '84.3 S7: synthetic -- a second stop event with LMS STOPPED sends no second stop');
    is(n_settle_timers($lms), 0, '84.3 S7: synthetic -- ... and arms no timer');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}

# --- S8 / S8b: only the duration (resp. the sync group) holds the settle back ---
for my $dur (undef, 0) {
    my $lms = s_lms(state => 'BUFFERING', rebuffering => 1, fullness => 3896,
        elapsed => 201.115, duration => $dur, url => $S_URL);
    s_event($lms, _cmd => 'stop');
    my $d = defined $dur ? $dur : 'undef';
    ok(n_settle_stops() == 0 && n_infos(qr/no settle \(duration_unknown\)/) == 1,
        "84.3 S8: synthetic -- duration $d at the title end: no stop, `no settle (duration_unknown)`");
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}
{
    my $lms = s_lms(state => 'BUFFERING', rebuffering => 1, fullness => 3896,
        elapsed => 201.115, duration => 201.142, url => $S_URL, synced => 1);
    s_event($lms, _cmd => 'stop');
    ok(n_settle_stops() == 0 && n_infos(qr/no settle \(synced\)/) == 1,
        '84.3 S8b: synthetic -- a synced player at the title end: no stop, `no settle (synced)`');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}

# --- S9 / S9b: the settle's own stop is invisible to _onLmsStop; the derived unmarked
# ['playlist','stop'] leaves Control in connect (KF-8). The second case shows the same double
# DOES react to an unmarked stop, so the first one is not vacuous. ---
{
    my $lms = s_lms(state => 'BUFFERING', rebuffering => 1, fullness => 3896,
        elapsed => 201.115, duration => 201.142, url => $S_URL);
    s_event($lms, _cmd => 'stop');
    my ($own) = settle_stops();
    my $ctl   = Test::FakeCtlD02->new(mode => 'connect', client => $lms);
    my $verbs = scalar(@Plugins::SpotOn::Unified::DaemonManager::VERBS);
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl };
        Plugins::SpotOn::Connect::_onLmsStop(Test::FakeStopReq93->new(client => $lms, source => ($own ? $own->source : undef)));
    }
    ok($own && $own->source eq 'Plugins::SpotOn::Connect', '84.3 S9: synthetic -- (setup) the settle stop is source-marked');
    is(scalar(@{ $ctl->{leaveConnectCalls} }) + scalar(@{ $ctl->{endForeignLeaveCalls} }) + scalar(@{ $ctl->{requestPauseCalls} }), 0,
        '84.3 S9: synthetic -- the own stop reaches _onLmsStop: no leaveConnect, endForeignLeave or requestPause');
    is(scalar(@Plugins::SpotOn::Unified::DaemonManager::VERBS), $verbs, '84.3 S9: synthetic -- ... and no backend verb is recorded');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}
{
    my $lms = s_lms(state => 'STOPPED', url => $S_URL);
    my $ctl = Test::FakeCtlD02->new(mode => 'connect', client => $lms);
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl };
        local $Slim::Player::Source::PLAYMODE = 'stop';
        Plugins::SpotOn::Connect::_onLmsStop(Test::FakeStopReq93->new(client => $lms, source => undef));
    }
    is(scalar(@{ $ctl->{leaveConnectCalls} }), 0, '84.3 S9b: synthetic -- the derived unmarked stop does not leaveConnect');
    is(scalar(@{ $ctl->{requestPauseCalls} }), 0, '84.3 S9b: synthetic -- ... nor requestPause from _onLmsStop');
    is($ctl->mode, 'connect', '84.3 S9b: synthetic -- ... Control stays in connect');
    ok(scalar(@{ $ctl->{endForeignLeaveCalls} }) <= 1, '84.3 S9b: synthetic -- ... endForeignLeave at most once (a marker delete)');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}

# --- S10 (KF-1): the app's Play on the STOPPED player takes the PLAIN resume path ---
{
    my $lms = s_lms(state => 'STOPPED', url => $S_URL);
    $lms->pluginData(connectSessionPaused => 1);
    my $ctl = Test::FakeCtlS93->new(mode => 'connect', client => $lms,
        observed => { track => 'spotify:track:5oiTnaEHK3OFDZIL8AIYwu', status => 'playing' });
    s_event_ctl($lms, $ctl, _cmd => 'resume', _p2 => '5oiTnaEHK3OFDZIL8AIYwu', _p3 => '0.000');
    my @un = grep { ref($_->{cmd}) eq 'ARRAY' && ($_->{cmd}[0] // '') eq 'pause' && ($_->{cmd}[1] // '') eq '0' } @Slim::Control::Request::EXECUTED;
    my @pl = grep { ref($_->{cmd}) eq 'ARRAY' && ($_->{cmd}[0] // '') eq 'playlist' && ($_->{cmd}[1] // '') eq 'play' } @Slim::Control::Request::EXECUTED;
    is(scalar(@un), 1, '84.3 S10: synthetic -- the app Play after a settled stop sends exactly one [pause,0]');
    is($un[0] ? $un[0]->source : undef, 'Plugins::SpotOn::Connect', '84.3 S10: synthetic -- ... source-marked');
    is(scalar(@pl), 0, '84.3 S10: synthetic -- ... and no `playlist play` re-entry');
    is($lms->pluginData('connectSessionPaused'), 0, '84.3 S10: synthetic -- ... connectSessionPaused is 0 again');
    Plugins::SpotOn::Connect->releaseConnectClaim($lms, 'test');
}

# ==================================================================
# 79-42 (D-33 FULL-2 CR-01): CONNECT_START_GRACE (12 s) is librespot's
# protection (its binary fires Stopped between TrackChanged and Playing).
# On the Soloist role (connectClaimGate 0) a stop 5 s after a start or a
# track change is a real app pause and must pause LMS; librespot
# (connectClaimGate 1) and an unknown role (backendFor undef) keep the
# grace. Each case binds the claim (Soloist start does not claim) and
# drives the stop through _connectEvent; the pause is read from EXECUTED.
# ==================================================================
sub grace_pause_dispatched {
    my ($client) = @_;
    return scalar grep {
        $_->{cmd} && ref($_->{cmd}) eq 'ARRAY'
            && ($_->{cmd}[0] // '') eq 'pause'
            && ($_->{cmd}[1] // '') eq '1'
            && ($_->{clientid} // '') eq $client->id
    } @Slim::Control::Request::EXECUTED;
}

sub grace_case {
    my (%a) = @_;
    local $Plugins::SpotOn::Unified::DaemonManager::GATE    = $a{gate} // 0;
    local $Plugins::SpotOn::Unified::DaemonManager::NO_ROLE = $a{no_role} // 0;
    my $client = Test::FakeClient->new(power => 1, isPlaying => 1, strict => $a{strict});
    start_session($client);
    Plugins::SpotOn::Connect->bindConnectClaim($client, 'transfer');
    if ($a{change}) {
        my $changeReq = Test::FakeRequest->new($client, _cmd => 'change', _p2 => 'newtrack79a', _p3 => 'oldtrack79b');
        Plugins::SpotOn::Connect::_connectEvent($changeReq);
        $client->pluginData(newTrack => 0);   # past the H7 window, as start_session does
    }
    # The writers of connectStartTime (start :2243, change :2467, ...) stamp
    # "now"; the stop arrives $a{age} seconds later.
    $client->pluginData(connectStartTime => Time::HiRes::time() - $a{age});
    $client->pluginData(connectSessionPaused => 0);
    @Slim::Control::Request::EXECUTED = ();
    my $stopReq = Test::FakeRequest->new($client, _cmd => 'stop', _p2 => undef);
    Plugins::SpotOn::Connect::_connectEvent($stopReq);
    my @r = ($client->pluginData('connectSessionPaused') // 0, grace_pause_dispatched($client));
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
    return @r;
}

{
    my ($paused, $n) = grace_case(gate => 0, age => 5);
    is($paused, 1, 'D-33 FULL-2 S5: Soloist role, stop 5 s after start -> connectSessionPaused is 1');
    is($n, 1, 'D-33 FULL-2 S5: Soloist role, stop 5 s after start -> one pause command for the player');
}
{
    my ($paused, $n) = grace_case(gate => 0, age => 5, change => 1);
    is($paused, 1, 'D-33 FULL-2 S5c: Soloist role, stop 5 s after a track change -> connectSessionPaused is 1');
    is($n, 1, 'D-33 FULL-2 S5c: Soloist role, stop 5 s after a track change -> one pause command for the player');
}
# GH #230 fix A: inside the grace the stop is forwarded once LMS REALLY plays
# (strict isPlaying(1)) and the claim is held. While LMS still buffers the grace
# keeps today's behaviour: LMS would discard a pause in BUFFERING anyway.
{
    my ($paused, $n) = grace_case(gate => 1, age => 5, strict => 1);
    is($paused, 1, 'GH230 L5p: librespot role, stop 5 s after start, LMS really playing -> connectSessionPaused is 1');
    is($n, 1, 'GH230 L5p: librespot role, stop 5 s after start, LMS really playing -> one pause command for the player');
}
{
    my ($paused, $n) = grace_case(gate => 1, age => 5, strict => 0);
    # 88-10 D-19: an app pause inside the start grace IS marked paused; only the
    # forwarding stays suppressed (the pause-command count below stays 0).
    is($paused, 1, 'GH230 L5b: librespot role, stop 5 s after start, LMS still buffering -> not forwarded, but connectSessionPaused is 1 (D-19)');
    is($n, 0, 'GH230 L5b: librespot role, stop 5 s after start, LMS still buffering -> no pause command');
}
{
    my ($paused, $n) = grace_case(gate => 1, age => 13);
    is($paused, 1, 'D-33 FULL-2 L13: librespot role, stop 13 s after start -> connectSessionPaused is 1');
    is($n, 1, 'D-33 FULL-2 L13: librespot role, stop 13 s after start -> one pause command for the player');
}
{
    my ($paused, $n) = grace_case(no_role => 1, age => 5, strict => 1);
    is($paused, 1, 'GH230 U5p: no role known, stop 5 s after start, LMS really playing -> connectSessionPaused is 1');
    is($n, 1, 'GH230 U5p: no role known, stop 5 s after start, LMS really playing -> one pause command for the player');
}
{
    my ($paused, $n) = grace_case(no_role => 1, age => 5, strict => 0);
    # 88-10 D-19: an app pause inside the start grace IS marked paused; only the
    # forwarding stays suppressed (the pause-command count below stays 0).
    is($paused, 1, 'GH230 U5b: no role known, stop 5 s after start, LMS still buffering -> not forwarded, but connectSessionPaused is 1 (D-19)');
    is($n, 0, 'GH230 U5b: no role known, stop 5 s after start, LMS still buffering -> no pause command');
}
{
    # GH #230: Soloist has no start grace ($needsStartGrace 0); fix A changes nothing
    # there - a stop 5 s after start pauses LMS even while it still buffers.
    my ($paused, $n) = grace_case(gate => 0, age => 5, strict => 0);
    is($paused, 1, 'GH230 S5b: Soloist role, stop 5 s after start, LMS still buffering -> connectSessionPaused is 1 (unchanged)');
    is($n, 1, 'GH230 S5b: Soloist role, stop 5 s after start, LMS still buffering -> one pause command (unchanged)');
}

# ==================================================================
# D-34 (79-48) P3: Browse forwarding. When the app pauses or plays during an
# LMS-started Browse, Control forwards it as an LMS pause with its source
# marker; the pause notification that request causes must not travel back to
# the daemon (the daemon already did it). A user pause without the marker
# still goes to the daemon through the role.
# ==================================================================
{
    package Test::FakePauseRequest;
    sub new {
        my ($class, $client, %a) = @_;
        return bless { client => $client, %a }, $class;
    }
    sub client   { return $_[0]->{client}; }
    sub source   { return $_[0]->{source}; }
    sub getParam { return $_[0]->{params}{ $_[1] }; }
    sub isCommand {
        my ($self, $spec) = @_;
        return (($spec->[0][0] // '') eq 'playlist' && ($spec->[1][0] // '') eq $self->{cmd}) ? 1 : 0;
    }
}
{
    my $CTL = 'spoton-browse-forward';    # Control's BROWSE_FORWARD_SOURCE (t/soloist/44 pins the two together)
    my $verbs = sub {
        my ($client, %a) = @_;
        @Plugins::SpotOn::Unified::DaemonManager::VERBS = ();
        Plugins::SpotOn::Connect::_onPause(Test::FakePauseRequest->new($client, %a));
        return [ @Plugins::SpotOn::Unified::DaemonManager::VERBS ];
    };
    my $client = Test::FakeClient->new();

    is_deeply($verbs->($client, cmd => 'pause', params => { _newvalue => 1 }, source => $CTL), [],
        "D-34 P3: a pause marked with Control's source sends nothing to the daemon");
    is_deeply($verbs->($client, cmd => 'pause', params => { _newvalue => 0 }, source => $CTL), [],
        "D-34 P3: an unpause marked with Control's source sends nothing to the daemon");
    is_deeply($verbs->($client, cmd => 'pause', params => { _newvalue => 1 }), [ 'pause' ],
        "D-34 P3: an unmarked user pause still goes to the daemon through the role");
    is_deeply($verbs->($client, cmd => 'pause', params => { _newvalue => 0 }), [ 'play' ],
        "D-34 P3: an unmarked user unpause still goes to the daemon through the role");
    is_deeply($verbs->($client, cmd => 'pause', params => { _newvalue => 1 }, source => 'Some::Other::Plugin'), [ 'pause' ],
        "D-34 P3: only Control's marker is skipped, any other source is a user pause");
}

# ==================================================================
# D-34 (79-48) K2: an app seek during LMS-started Browse. Control marks the
# event (_p4 'browse'); Connect rewrites the song's startOffset exactly like
# the connect seek (CON-13) -- no ['time', N], which would re-open the stream
# -- and only for a marked event while Control's mode is browse.
# ==================================================================
{
    my $browse_seek = sub {
        my (%a) = @_;
        my $song   = Test::FakeSongSO->new(0);
        my $client = Test::FakeClientSong->new(power => 1, isPlaying => 1, song => $song, elapsed => 20);
        $client->pluginData(pendingConnect => 1) if $a{pending};
        my $ctl = Test::FakeCtlD02->new(mode => $a{mode}, client => $client);
        @Slim::Control::Request::EXECUTED = ();
        {
            no warnings 'redefine';
            local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl };
            Plugins::SpotOn::Connect::_connectEvent(
                Test::FakeRequest->new($client, _cmd => 'seek', _p2 => '102.463', (defined $a{p4} ? (_p4 => $a{p4}) : ())));
        }
        return ($song, $client);
    };

    my ($song) = $browse_seek->(mode => 'browse', p4 => 'browse');
    is(sprintf('%.3f', $song->startOffset), '82.463',
        "D-34 K2: a browse-marked seek in Control mode browse sets startOffset = target - player elapsed (clock = 102.463)");
    is(scalar(@Slim::Control::Request::EXECUTED), 0,
        "D-34 K2: the rewrite sends no LMS request at all (no time command: the stream is not re-opened)");

    ($song) = $browse_seek->(mode => 'browse', p4 => 'browse', pending => 1);
    is(sprintf('%.3f', $song->startOffset), '82.463',
        "D-34 K2: a stale pendingConnect does not turn the browse seek into a stored connect progress");

    ($song) = $browse_seek->(mode => 'browse');
    is($song->startOffset, 0, "D-34 K2: an unmarked seek for a non-Connect player is still dropped (connect-guard unchanged)");

    ($song) = $browse_seek->(mode => 'connect', p4 => 'browse');
    is($song->startOffset, 0, "D-34 K2: the browse marker is only honoured while Control's mode is browse");
}

# ==================================================================
# 79-61 (79-REVIEW-FULL-2 WR-04): the newTrack gate ran BEFORE the stop
# 'inactive' handler, contradicting the handler's own comment ("handled
# BEFORE the newTrack/grace suppressions below"). A transfer away 1-2 s after
# the start (spclient round trip still open) was swallowed: no pause, no
# power restore, LMS kept playing a dead stream.
# ==================================================================
{
    set_power_pref(1);    # 79-69 (D-36): the power-off is an opt-in, 30 s after the session end
    my $client = Test::FakeClient->new(power => 0, isPlaying => 1);
    start_session($client);
    $client->{power} = 1;                  # the session's playlist play powers the player on
    $client->pluginData(newTrack => 1);    # the metadata fetch is still in flight
    my $ctl = Test::FakeCtlD02->new(client => $client, mode => 'connect');
    no warnings 'redefine';
    local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl };
    Plugins::SpotOn::Connect->bindConnectClaim($client, 'transfer');
    @Slim::Control::Request::EXECUTED = ();
    my $stopReq = Test::FakeRequest->new($client, _cmd => 'stop', _p2 => 'inactive');
    Plugins::SpotOn::Connect::_connectEvent($stopReq);
    my @pause = grep { $_->{cmd} && ref($_->{cmd}) eq 'ARRAY' && ($_->{cmd}[0] // '') eq 'pause' && ($_->{cmd}[1] // '') eq '1' } @Slim::Control::Request::EXECUTED;
    is(scalar(@pause), 1, '79-61 WR-04: a session end (stop inactive) inside the newTrack window still pauses the player');
    $client->{isPlaying} = 0;    # the pause took effect
    $ctl->{mode} = 'idle';       # Control leaves connect right after the stop 'inactive' emit
    fire_power_off($client, 31);
    is(power_off_dispatched(), 1, '79-61 WR-04: ... and restores the pre-session power state (after the 30 s wait)');
    set_power_pref(undef);

    # a plain (unmarked) stop inside the window is still ignored, as before - while LMS is not
    # strictly playing (92-06 WR-01: with strict PLAYING and the claim it is the app pause and passes)
    my $c2 = Test::FakeClient->new(power => 1, isPlaying => 1, strict => 0);
    start_session($c2);
    $c2->pluginData(newTrack => 1);
    @Slim::Control::Request::EXECUTED = ();
    Plugins::SpotOn::Connect::_connectEvent(Test::FakeRequest->new($c2, _cmd => 'stop'));
    is(scalar(grep { $_->{cmd} && ($_->{cmd}[0] // '') eq 'pause' } @Slim::Control::Request::EXECUTED), 0,
        '79-61 WR-04: an unmarked stop inside the newTrack window is still ignored');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test') if Plugins::SpotOn::Connect->can('releaseConnectClaim');
}

# ==================================================================
# 79-61 (79-REVIEW-FULL-2 WR-03): two-player transfer on one account. When
# the NEW player's claim (device_changed is_active:true) arrives before the
# OLD player's own is_active:false, bindConnectClaim moves the claim first;
# the old player's `stop inactive` then failed the isSpotifyConnect test and
# the old LMS player kept "playing" a stream its daemon no longer feeds.
# The loser is paused when its own Control was still in connect mode (D-D2
# unchanged: bindConnectClaim still emits no stop for it).
# ==================================================================
{
    my $old = Test::FakeClient->new(power => 1, isPlaying => 1);
    my $new = Test::FakeClient->new(power => 1, isPlaying => 0);
    my %ctl = (
        $old->id => Test::FakeCtlD02->new(client => $old, mode => 'connect', observed => { is_active => 1 }),
        $new->id => Test::FakeCtlD02->new(client => $new, mode => 'connect', observed => { is_active => 1 }),
    );
    no warnings 'redefine';
    local *Plugins::SpotOn::Soloist::Control::for_client = sub { $ctl{ ref $_[1] ? $_[1]->id : $_[1] } };
    start_session($old);
    Plugins::SpotOn::Connect->bindConnectClaim($old, 'transfer');
    ok(Plugins::SpotOn::Connect->isSpotifyConnect($old), '79-61 WR-03: harness -- the old player holds the claim');

    # B's claim first (frame order B-active, A-inactive)
    Plugins::SpotOn::Connect->bindConnectClaim($new, 'transfer');
    ok(!Plugins::SpotOn::Connect->isSpotifyConnect($old), '79-61 WR-03: harness -- the new player took the claim');
    my @stopsForOld = grep { ($_->{clientid} // '') eq $old->id && $_->{cmd} && ($_->{cmd}[0] // '') eq 'pause' } @Slim::Control::Request::EXECUTED;
    is(scalar(@stopsForOld), 0, '79-61 WR-03: bindConnectClaim itself still emits no pause for the loser (D-D2)');

    @Slim::Control::Request::EXECUTED = ();
    Plugins::SpotOn::Connect::_connectEvent(Test::FakeRequest->new($old, _cmd => 'stop', _p2 => 'inactive'));
    my @pause = grep { $_->{cmd} && ref($_->{cmd}) eq 'ARRAY' && ($_->{cmd}[0] // '') eq 'pause' && ($_->{cmd}[1] // '') eq '1' } @Slim::Control::Request::EXECUTED;
    is(scalar(@pause), 1, '79-61 WR-03: the old player is paused by its own stop inactive although the claim moved first');
    is(($pause[0] && $pause[0]->{clientid}) // 'none', $old->id,
        '79-61 WR-03: the pause goes to the old player');
    ok(Plugins::SpotOn::Connect->isSpotifyConnect($new), '79-61 WR-03: the new player keeps the claim');

    # the old player's Control already left connect mode -> nothing to pause (no stray pause)
    my $idle = Test::FakeClient->new(power => 1, isPlaying => 1);
    $ctl{ $idle->id } = Test::FakeCtlD02->new(client => $idle, mode => 'browse');
    @Slim::Control::Request::EXECUTED = ();
    Plugins::SpotOn::Connect::_connectEvent(Test::FakeRequest->new($idle, _cmd => 'stop', _p2 => 'inactive'));
    is(scalar(grep { $_->{cmd} && ($_->{cmd}[0] // '') eq 'pause' } @Slim::Control::Request::EXECUTED), 0,
        '79-61 WR-03: a player whose Control is not in connect mode and holds no claim is not paused');
    Plugins::SpotOn::Connect->releaseConnectClaim($new, 'test') if Plugins::SpotOn::Connect->can('releaseConnectClaim');
}

# ==================================================================
# 79-61 (79-REVIEW-FULL-2 WR-06): the Phase 76 restart gate only looked at
# the daemon's uptime (< RESTART_START_GRACE = 5 s); a Soloist daemon adopts
# a restored session up to 8.4 s after spawn (DaemonManager.pm:84-89), so a
# restored, playing session past the 5 s mark self-started LMS. A start that
# its backend marks 'restored' (_p4) is suppressed by provenance whatever
# the uptime; an unmarked start past the window still plays (user transfer).
# ==================================================================
{
    my $playCount = sub { scalar grep { $_->{cmd} && ref($_->{cmd}) eq 'ARRAY' && ($_->{cmd}[0] // '') eq 'playlist' && ($_->{cmd}[1] // '') eq 'play' } @Slim::Control::Request::EXECUTED };
    local $Plugins::SpotOn::Unified::DaemonManager::UPTIME = 7;    # past the 5 s window, inside the measured 8.4 s tail

    my $c1 = Test::FakeClient->new(power => 1, isPlaying => 0);
    @Slim::Control::Request::EXECUTED = ();
    Plugins::SpotOn::Connect::_connectEvent(Test::FakeRequest->new($c1, _cmd => 'start', _p2 => '', _p3 => '', _p4 => 'restored'));
    is($playCount->(), 0, '79-61 WR-06: a start marked restored at uptime 7 s with an idle player does not self-start LMS');

    my $c2 = Test::FakeClient->new(power => 1, isPlaying => 0);
    @Slim::Control::Request::EXECUTED = ();
    Plugins::SpotOn::Connect::_connectEvent(Test::FakeRequest->new($c2, _cmd => 'start', _p2 => '', _p3 => ''));
    is($playCount->(), 1, '79-61 WR-06: an unmarked start at uptime 7 s (a user transfer) still plays');

    my $c3 = Test::FakeClient->new(power => 1, isPlaying => 1);
    @Slim::Control::Request::EXECUTED = ();
    Plugins::SpotOn::Connect::_connectEvent(Test::FakeRequest->new($c3, _cmd => 'start', _p2 => '', _p3 => '', _p4 => 'restored'));
    is($playCount->(), 1, '79-61 WR-06: the isPlaying exception (daemon-crash recovery) also holds for a restored start');
    for my $c ($c1, $c2, $c3) { Plugins::SpotOn::Connect->releaseConnectClaim($c, 'test') if Plugins::SpotOn::Connect->can('releaseConnectClaim'); }
}

# ==================================================================
# 79-68 T1 (GH #167, D-35): the Connect event carries the item kind.
# `_p2` = spotify:episode:<id> -> an LMS entry spoton://episode:<id> (never
# spoton://track:<id>); a bare id stays a track; anything else is refused.
# ==================================================================
{
    my $EP = '6hDIr2Ngy8ijkGk3o77Li2';
    my $plays = sub {
        return map { $_->{cmd}[2] } grep {
            $_->{cmd} && ref($_->{cmd}) eq 'ARRAY'
                && ($_->{cmd}[0] // '') eq 'playlist' && ($_->{cmd}[1] // '') eq 'play'
        } @Slim::Control::Request::EXECUTED;
    };
    local $Plugins::SpotOn::Unified::DaemonManager::UPTIME = 60;
    no warnings 'redefine';
    local *Plugins::SpotOn::Unified::DaemonManager::helperForClient = sub { $c4_soloist };    # the Soloist shape: connectEntry pertrack

    # a: start of an episode
    {
        my $c = Test::FakeClient->new(power => 1, isPlaying => 0);
        @Slim::Control::Request::EXECUTED = ();
        # the wire as LMS hands it over: _p2 is the bare id, Control's extra tagged token `kind:episode` arrives as `kind`
        Plugins::SpotOn::Connect::_connectEvent(Test::FakeRequest->new($c, _cmd => 'start', _p2 => $EP, _p3 => '', kind => 'episode'));
        is_deeply([ $plays->() ], [ 'spoton://episode:6hDIr2Ngy8ijkGk3o77Li2' ], '79-68 T1 a: start of an episode plays spoton://episode:<id>');
        is($c->pluginData('eventTrackUri'), "spotify:episode:$EP", '79-68 T1 a: eventTrackUri is spotify:episode:<id>');
        is($c->pluginData('connectOwnPlayUri'), "spoton://episode:$EP", '79-68 T1 a: connectOwnPlayUri equals the URL');
        Plugins::SpotOn::Connect->releaseConnectClaim($c, 'test') if Plugins::SpotOn::Connect->can('releaseConnectClaim');
    }

    # b: start with the bare id stays a track
    {
        my $c = Test::FakeClient->new(power => 1, isPlaying => 0);
        @Slim::Control::Request::EXECUTED = ();
        Plugins::SpotOn::Connect::_connectEvent(Test::FakeRequest->new($c, _cmd => 'start', _p2 => $EP, _p3 => ''));
        is_deeply([ $plays->() ], [ "spoton://track:$EP" ], '79-68 T1 b: start with a bare id plays spoton://track:<id> (unchanged)');
        is($c->pluginData('eventTrackUri'), "spotify:track:$EP", '79-68 T1 b: eventTrackUri is spotify:track:<id> (unchanged)');
        Plugins::SpotOn::Connect->releaseConnectClaim($c, 'test') if Plugins::SpotOn::Connect->can('releaseConnectClaim');
    }

    # c: _connectItem table
    {
        my $f = Plugins::SpotOn::Connect->can('_connectItem');
        ok($f, '79-68 T1 c: Connect has _connectItem');
        my $row = sub { my @r = $f ? $f->($_[0]) : ('no-sub'); return \@r; };
        is_deeply($row->("spotify:episode:$EP"), [ 'episode', $EP, 1 ], '79-68 T1 c: spotify:episode:X -> (episode, X, 1)');
        is_deeply($row->("spotify:track:$EP"),   [ 'track',   $EP, 1 ], '79-68 T1 c: spotify:track:X -> (track, X, 1)');
        is_deeply($row->($EP),                   [ 'track',   $EP, 0 ], '79-68 T1 c: bare X -> (track, X, 0)');
        is_deeply($row->(''),                    [], '79-68 T1 c: the empty string -> ()');
        is_deeply($row->(undef),                 [], '79-68 T1 c: undef -> ()');
        is_deeply($row->("spotify:album:$EP"),   [], '79-68 T1 c: spotify:album:X -> ()');
        is_deeply($row->("spoton://track:$EP"),  [], '79-68 T1 c: spoton://track:X -> ()');
        is_deeply($row->('a' x 65),              [], '79-68 T1 c: a 65-char id -> ()');
    }

    # c2: _requestItem -- the item of a REQUEST (bare _p2 plus the optional `kind` parameter)
    {
        my $f = Plugins::SpotOn::Connect->can('_requestItem');
        ok($f, '79-68 T1 c2: Connect has _requestItem');
        my $row = sub { my %p = @_; my @r = $f ? $f->(Test::FakeRequest->new(Test::FakeClient->new, _cmd => 'start', %p)) : ('no-sub'); return \@r; };
        is_deeply($row->(_p2 => $EP, kind => 'episode'), [ 'episode', $EP, 1 ], '79-68 T1 c2: bare id + kind=episode -> (episode, id, 1)');
        is_deeply($row->(_p2 => $EP),                    [ 'track',   $EP, 0 ], '79-68 T1 c2: bare id alone (librespot, a Soloist track) -> (track, id, 0)');
        is_deeply($row->(_p2 => $EP, kind => 'track'),   [ 'track',   $EP, 0 ], '79-68 T1 c2: kind=track is no information -> (track, id, 0)');
        is_deeply($row->(_p2 => $EP, kind => 'album'),   [ 'track',   $EP, 0 ], '79-68 T1 c2: an unknown kind value is ignored');
        is_deeply($row->(_p2 => '',  kind => 'episode'), [], '79-68 T1 c2: no id -> () whatever the kind');
        is_deeply($row->(kind => 'episode'),             [], '79-68 T1 c2: absent _p2 -> ()');
        is_deeply($row->(_p2 => "spotify:album:$EP", kind => 'episode'), [], '79-68 T1 c2: a refused _p2 stays refused with a kind');
    }

    # d: refusal of a non-empty item outside the whitelist (six sub-cases)
    for my $cmd (qw(start change resume)) {
        for my $bad ('spotify:album:6hDIr2Ngy8ijkGk3o77Li2', 'A' x 65) {
            my $c = Test::FakeClient->new(power => 1, isPlaying => 0);
            @Slim::Control::Request::EXECUTED = ();
            @Slim::Utils::Log::WARNS = ();
            my $meta = 0;
            no warnings 'redefine';
            local *Plugins::SpotOn::Connect::_fetchTrackMetadata = sub { $meta++ };
            Plugins::SpotOn::Connect::_connectEvent(Test::FakeRequest->new($c, _cmd => $cmd, _p2 => $bad, _p3 => ''));
            my $len = length($bad);
            my $tag = "79-68 T1 d: $cmd with a $len-char refused item";
            is(scalar($plays->()), 0, "$tag - no playlist play");
            ok(!defined $c->pluginData('eventTrackUri'), "$tag - no eventTrackUri write");
            is($meta, 0, "$tag - no metadata fetch");
            ok(!$c->pluginData('pendingConnect'), "$tag - no pendingConnect");
            my @w = grep { /refused item/ } @Slim::Utils::Log::WARNS;
            is(scalar(@w), 1, "$tag - exactly one WARN line");
            is($w[0], "Connect: refused item ($len chars) for $cmd", "$tag - the WARN names the command and the length only");
            Plugins::SpotOn::Connect->releaseConnectClaim($c, 'test') if Plugins::SpotOn::Connect->can('releaseConnectClaim');
        }
    }

    # e: absent _p2 keeps the no-track-id path (regression cells, pass on the base too)
    for my $cmd (qw(change resume)) {
        my $c = Test::FakeClient->new(power => 1, isPlaying => 0);
        start_session($c);
        @Slim::Control::Request::EXECUTED = ();
        @Slim::Utils::Log::WARNS = ();
        Plugins::SpotOn::Connect::_connectEvent(Test::FakeRequest->new($c, _cmd => $cmd, _p2 => undef, _p3 => undef));
        is(scalar(grep { /refused item/ } @Slim::Utils::Log::WARNS), 0, "79-68 T1 e: $cmd without _p2 is not refused");
        is(scalar(grep { /^spoton:\/\/(?:track|episode):/ } $plays->()), 0,
            "79-68 T1 e: $cmd without _p2 issues no per-track play");
        Plugins::SpotOn::Connect->releaseConnectClaim($c, 'test') if Plugins::SpotOn::Connect->can('releaseConnectClaim');
    }
}

# ==================================================================
# 79-68 T3 (GH #167, D-35): the kind reaches every remaining Connect entry
# (change, resume, ready re-entry, deferred change) and the metadata fetch.
# ==================================================================
{
    my $EP  = '6hDIr2Ngy8ijkGk3o77Li2';
    my $URL = "spoton://episode:$EP";
    no warnings 'redefine';
    my @FETCH68;
    local *Plugins::SpotOn::Connect::_fetchTrackMetadata = sub { push @FETCH68, [ @_[1 .. $#_] ] };

    # change (immediate path)
    {
        my ($client, $ctl) = h_setup();
        @FETCH68 = ();
        h_connect($client, $ctl, _cmd => 'change', _p2 => $EP, _p3 => $H_OLD, _p4 => 'departed', kind => 'episode');
        is_deeply([ map { $_->{cmd}[2] } h_plays() ], [ $URL ], '79-68 T3 change: a change of an episode plays spoton://episode:<id>');
        is($client->pluginData('eventTrackUri'), "spotify:episode:$EP", '79-68 T3 change: eventTrackUri is spotify:episode:<id>');
        is($client->pluginData('connectOwnPlayUri'), $URL, '79-68 T3 change: connectOwnPlayUri equals the URL');
        is_deeply($FETCH68[0], [ $EP, 'episode', 1 ], '79-68 T3 change: the metadata fetch gets (id, episode, known)');
        Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
    }

    # resume (off-stream re-entry: no song)
    {
        my ($client, $ctl) = h_setup();
        $client->{song} = undef;
        @Slim::Control::Request::EXECUTED = ();
        h_connect($client, $ctl, _cmd => 'resume', _p2 => $EP, _p3 => '12.000', kind => 'episode');
        is_deeply([ map { $_->{cmd}[2] } h_plays() ], [ $URL ], '79-68 T3 resume: an off-stream resume of an episode re-enters with spoton://episode:<id>');
        is($client->pluginData('connectOwnPlayUri'), $URL, '79-68 T3 resume: the marker is stamped with the episode URL');
        Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
    }

    # ready replay of the last announced item
    {
        my ($client, $ctl) = h_setup();
        $client->pluginData(eventTrackUri => "spotify:episode:$EP");
        @Slim::Control::Request::EXECUTED = ();
        h_connect($client, $ctl, _cmd => 'ready');
        is_deeply([ map { $_->{cmd}[2] } h_plays() ], [ $URL ], '79-68 T3 ready: a ready replay of spotify:episode:<id> plays spoton://episode:<id>');
        Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
    }

    # deferred change (the hold) and its cap fallback
    {
        my ($client, $ctl) = h_setup();
        h_connect($client, $ctl, _cmd => 'change', _p2 => $EP, _p3 => $H_OLD, _p4 => 'live', kind => 'episode');
        my @ins = h_inserts();
        is_deeply([ map { $_->{cmd}[2] } @ins ], [ $URL ], '79-68 T3 deferred: a deferred change of an episode inserts spoton://episode:<id>');
        is($client->pluginData('connectOwnPlayUri'), $URL, '79-68 T3 deferred: the hold stamps the episode URL');
        h_lms_inserted();
        @Slim::Control::Request::EXECUTED = ();
        $Slim::Player::Source::PLAYMODE = 'stop';
        h_fire_at(1_790_000_060);
        is_deeply([ map { $_->{cmd}[2] } h_plays() ], [ $URL ], '79-68 T3 deferred: the cap fallback plays the episode URL');
        Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
    }

    # invariant: wire p2 -> LMS entry -> eventTrackUri keeps kind and id, for both kinds
    # (kind, the wire as Control sends it as an LMS request: p2 bare + optional `kind`, the id)
    for my $row ([ 'track',   { _p2 => '5Awt99LSbIaTmWkoOFhP03' },                        '5Awt99LSbIaTmWkoOFhP03' ],
                 [ 'track',   { _p2 => 'spotify:track:5Awt99LSbIaTmWkoOFhP03' },          '5Awt99LSbIaTmWkoOFhP03' ],
                 [ 'episode', { _p2 => $EP, kind => 'episode' },                          $EP ],
                 [ 'episode', { _p2 => "spotify:episode:$EP" },                           $EP ]) {
        my ($kind, $wire, $id) = @$row;
        my $label = join(',', map { "$_=$wire->{$_}" } sort keys %$wire);
        for my $cmd (qw(start change)) {
            my ($client, $ctl) = h_setup();
            @Slim::Control::Request::EXECUTED = ();
            h_connect($client, $ctl, _cmd => $cmd, %$wire, _p3 => ($cmd eq 'start' ? '' : $H_OLD), _p4 => 'departed');
            is_deeply([ map { $_->{cmd}[2] } h_plays() ], [ "spoton://$kind:$id" ], "79-68 T3 invariant: $cmd $label -> spoton://$kind:$id");
            is($client->pluginData('eventTrackUri'), "spotify:$kind:$id", "79-68 T3 invariant: $cmd $label -> eventTrackUri spotify:$kind:$id");
            Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
        }
    }
}

# 79-68 T3 librespot: the real _fetchTrackMetadata (kind-aware). SpClient, Slim::Music::Info and the Plugin helpers are
# faked here; a bare id (known 0 = librespot) whose getTrack answers a real not-found (code 404) asks getEpisode once
# (79-70 BR4-01: only that; a timeout, a 5xx, a 429 or a missing token is no proof that the id is no track).
{
    no warnings 'redefine';
    $INC{'Plugins/SpotOn/API/SpClient.pm'} ||= 'faked-79-68';
    $INC{'Slim/Music/Info.pm'}              ||= 'faked-79-68';
    my (@TRACK_CALLS, @EP_CALLS, $TRACK_REPLY, $TRACK_ERR, $EP_REPLY);
    local *Plugins::SpotOn::API::SpClient::TRACK_META_FORMAT = sub { 2 };
    local *Plugins::SpotOn::API::SpClient::getTrack   = sub { my ($c, $a, $id, $cb) = @_; push @TRACK_CALLS, $id; $cb->($TRACK_REPLY, $TRACK_ERR); };
    local *Plugins::SpotOn::API::SpClient::getEpisode = sub { my ($c, $a, $id, $cb) = @_; push @EP_CALLS, $id;    $cb->($EP_REPLY); };
    my @TITLES;
    local *Slim::Music::Info::setCurrentTitle = sub { push @TITLES, [ @_[0, 1] ] };
    local *Plugins::SpotOn::Plugin::_releaseYear       = sub { return '' };
    local *Plugins::SpotOn::Plugin::_extractTrackIds   = sub { return () };
    local *Plugins::SpotOn::Plugin::_largestImage      = sub { my $i = shift; return ref($i) eq 'ARRAY' && @$i ? $i->[-1]{url} : undef };
    local *Plugins::SpotOn::Plugin::_typeShortForClient    = sub { 'FLAC' };
    local *Plugins::SpotOn::Plugin::_bitrateLabelForClient = sub { '1411' };
    local *Slim::Control::Request::notifyFromArray = sub { };
    {
        package Test::LibSong68;
        sub new { bless { info => undef, dur => 0 }, shift }
        sub track { return bless { url => 'spoton://connect-1790000000001' }, 'Test::LibTrack68' }
        sub streamUrl { 'http://127.0.0.1:1/stream' }
        sub pluginData { my ($s, $k, $v) = @_; $s->{$k} = $v if @_ == 3; return $s->{$k}; }
        sub duration { my $s = shift; $s->{dur} = shift if @_; return $s->{dur}; }
        package Test::LibTrack68; sub url { $_[0]{url} }
        package Test::LibClient68; our @ISA = ('Test::FakeClientSong');
        sub streamingProgressBar { }
        sub currentPlaylistUpdateTime { }
    }
    my $EP = '6hDIr2Ngy8ijkGk3o77Li2';
    my $mk = sub { my $c = Test::LibClient68->new(power => 1, isPlaying => 1, song => Test::LibSong68->new); $c->pluginData(newTrack => 1); return $c; };

    # a bare id, getTrack answers 404: one getEpisode, eventTrackUri flipped to the episode, title/show/cover shown
    {
        my $c = $mk->();
        (@TRACK_CALLS, @EP_CALLS) = ();
        $TRACK_REPLY = undef;
        $TRACK_ERR   = { error => 'HTTP Error 404', code => 404 };
        $EP_REPLY = { uri => "spotify:episode:$EP", name => 'Vier Engel', duration_ms => 5174000, images => [ { url => 'https://i.scdn.co/ep.jpg' } ],
                      show => { name => 'Der Baetchcast', images => [ { url => 'https://i.scdn.co/show.jpg' } ] } };
        $c->pluginData(eventTrackUri => "spotify:track:$EP");
        Plugins::SpotOn::Connect::_fetchTrackMetadata($c, $EP, 'track', 0);
        is_deeply(\@TRACK_CALLS, [ $EP ], '79-68 T3 librespot: the bare id is asked as a track first');
        is_deeply(\@EP_CALLS, [ $EP ], '79-68 T3 librespot: a track miss for a bare id asks getEpisode exactly once');
        is($c->pluginData('eventTrackUri'), "spotify:episode:$EP", '79-68 T3 librespot: eventTrackUri is the episode URI before the mapping');
        my $info = $c->playingSong->pluginData('info') // {};
        is($info->{title},  'Vier Engel',     '79-68 T3 librespot: the episode title is shown');
        is($info->{artist}, 'Der Baetchcast', '79-68 T3 librespot: the show is shown as the artist');
        is($info->{album},  'Der Baetchcast', '79-68 T3 librespot: ... and as the album');
        is($info->{cover},  'https://i.scdn.co/ep.jpg', '79-68 T3 librespot: the episode cover wins over the show cover');
    }

    # a bare id whose getTrack yields a track never asks getEpisode
    {
        my $c = $mk->();
        (@TRACK_CALLS, @EP_CALLS) = ();
        $TRACK_ERR = undef;
        $TRACK_REPLY = { uri => "spotify:track:$EP", name => 'A Song', artists => [ { name => 'An Artist' } ], album => { name => 'An Album', images => [ { url => 'https://i.scdn.co/a.jpg' } ] }, duration_ms => 1000 };
        $c->pluginData(eventTrackUri => "spotify:track:$EP");
        Plugins::SpotOn::Connect::_fetchTrackMetadata($c, $EP, 'track', 0);
        is(scalar(@EP_CALLS), 0, '79-68 T3 librespot: a bare id that is a track never asks getEpisode');
        is(($c->playingSong->pluginData('info') // {})->{title}, 'A Song', '79-68 T3 librespot: the track is shown as before');
    }

    # 79-70 BR4-01: a getTrack miss that is NOT a definitive not-found never asks getEpisode and never flips
    # eventTrackUri: connect timeout / transport error (code 0), a 5xx, a 429, a missing token, an empty answer
    for my $row (
        [ 'timeout (code 0)',     { error => 'Connect timed out', code => 0 } ],
        [ '500',                  { error => 'HTTP Error 500', code => 500 } ],
        [ '503',                  { error => 'HTTP Error 503', code => 503 } ],
        [ 'rate_limited (429)',   { error => 'rate_limited', code => 429 } ],
        [ 'rate_limited_local',   { error => 'rate_limited_local', code => 429 } ],
        [ 'no_token (no code)',   { error => 'no_token' } ],
        [ 'unauthorized (401)',   { error => 'unauthorized', code => 401 } ],
        [ 'no data, no error',    undef ],
    ) {
        my ($label, $err) = @$row;
        my $c = $mk->();
        (@TRACK_CALLS, @EP_CALLS) = ();
        $TRACK_REPLY = undef;
        $TRACK_ERR   = $err;
        $EP_REPLY    = { uri => "spotify:episode:$EP", name => 'Never Asked', images => [], show => { name => 'S', images => [] } };
        $c->pluginData(eventTrackUri => "spotify:track:$EP");
        Plugins::SpotOn::Connect::_fetchTrackMetadata($c, $EP, 'track', 0);
        is(scalar(@EP_CALLS), 0, "79-70 BR4-01 $label: a bare id whose getTrack failed that way never asks getEpisode");
        is($c->pluginData('eventTrackUri'), "spotify:track:$EP", "79-70 BR4-01 $label: eventTrackUri stays the track URI");
    }
    $TRACK_ERR = undef;

    # kind episode goes straight to getEpisode (no getTrack)
    {
        my $c = $mk->();
        (@TRACK_CALLS, @EP_CALLS) = ();
        $EP_REPLY = { uri => "spotify:episode:$EP", name => 'Vier Engel', images => [], show => { name => 'Show', images => [ { url => 'https://i.scdn.co/show.jpg' } ] } };
        $c->pluginData(eventTrackUri => "spotify:episode:$EP");
        Plugins::SpotOn::Connect::_fetchTrackMetadata($c, $EP, 'episode', 1);
        is(scalar(@TRACK_CALLS), 0, '79-68 T3 librespot: kind episode never asks getTrack');
        is_deeply(\@EP_CALLS, [ $EP ], '79-68 T3 librespot: kind episode asks getEpisode once');
        is(($c->playingSong->pluginData('info') // {})->{cover}, 'https://i.scdn.co/show.jpg', '79-68 T3 librespot: no episode image -> the show image');
    }
}

# ==================================================================
# GH #201 (quick 261108-ubq): the two halves of the pause-then-tap contract.
# Connect.pm deliberately does NOT unpause on `change` while the Spotify
# session is paused (GH-158 above); only `resume` clears it. After a pause
# the app's tap produces TrackChanged -> Playing in the helper, which now
# notifies `stop`, `change`, `resume` (librespot-spoton/src/connect.rs,
# event_translation_tests). This drives that exact event sequence through
# the real _connectEvent: LMS must be unpaused by the `resume` that follows
# the `change`, with the new title's clock starting at 0. Before this test
# no case spanned both halves (debug connect-boundary-201-202-128 R1).
# The Perl side needed no change; this pins the contract the Rust fix relies on.
# ==================================================================
{
    my $song   = f242_song();
    my $client = f242_client(song => $song, ctl => { streaming => 1 });   # paused, stream still open
    $client->pluginData(connectStartTime => 0);                            # past CONNECT_START_GRACE

    @Slim::Control::Request::EXECUTED = ();
    Plugins::SpotOn::Connect::_connectEvent(Test::FakeRequest->new($client, _cmd => 'stop', _p2 => undef));
    is($client->pluginData('connectSessionPaused'), 1, 'GH-201: the post-grace stop records the Spotify-side pause');

    @Slim::Control::Request::EXECUTED = ();
    Plugins::SpotOn::Connect::_connectEvent(
        Test::FakeRequest->new($client, _cmd => 'change', _p2 => '5Awt99LSbIaTmWkoOFhP03', _p3 => '1bcCUnCiOttYRh7AfoihFH'));
    is(scalar(pause_unpause_dispatched()), 0, 'GH-201: `change` alone leaves LMS paused (the GH-158 contract)');
    is($client->pluginData('connectSessionPaused'), 1, 'GH-201: `change` does not clear the pause state');

    $client->pluginData(newTrack => 0);
    @Slim::Control::Request::EXECUTED = ();
    @Test::FakeController::JUMPS      = ();
    Plugins::SpotOn::Connect::_connectEvent(
        Test::FakeRequest->new($client, _cmd => 'resume', _p2 => '5Awt99LSbIaTmWkoOFhP03', _p3 => '0.000'));
    is(scalar(pause_unpause_dispatched()), 1, 'GH-201: the `resume` after the `change` unpauses LMS exactly once');
    is($client->pluginData('connectSessionPaused'), 0, 'GH-201: `resume` clears the pause state');
    is(scalar(@Test::FakeController::JUMPS), 0, 'GH-201: a position of 0.000 never jumps (live stream, nothing stale to override)');
    is(sprintf('%.3f', $song->startOffset), '-28.195',
        'GH-201: the new title\'s clock starts at 0 (startOffset = 0.000 - the stream\'s elapsed 28.195)');
    Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
}

# ==================================================================
# GH #201 round 2 (quick 261109-f4r), P1: the resume handler's clock pin.
# Squeezebox2::songElapsedSeconds returns the last STAT's elapsed raw while
# the player is PAUSED, but once `['pause', 0]` has put it into PLAYING it
# adds (now - the STAT's timestamp) -- the whole pause gap since the last
# paused heartbeat, although the player did not move (Squeezebox2.pm
# :454-456). The handler used to read the elapsed AFTER the unpause, so
# `startOffset = position - elapsed` carried that gap (measured 0.3-3.1 s
# in six rig runs, agreement to 0.01 s) and LMS's clamped clock sat at 0
# for exactly the gap. The elapsed is now read BEFORE the unpause.
# The fake below models the extrapolation faithfully: a client whose
# songElapsedSeconds is the raw STAT value until a ['pause', 0] executes,
# the raw value plus the heartbeat gap after it.
# ==================================================================
{
    package Test::FakeClientExtrap;
    our @ISA = ('Test::FakeClientSong');
    sub songElapsedSeconds {
        my $self = shift;
        return $self->{elapsed} + ($self->{unpaused} ? $self->{gap} : 0);
    }

    package main;

    my $mk = sub {
        my ($gap) = @_;
        my $song = f242_song();
        my $client = Test::FakeClientExtrap->new(
            power => 1, isPlaying => 0, paused => 1, song => $song, elapsed => 29.4, gap => $gap, unpaused => 0,
            controller => Test::FakeController->new(streaming => 1),
        );
        Plugins::SpotOn::Connect->bindConnectClaim($client, 'transfer');
        $client->pluginData(connectStartTime => 0);
        return ($client, $song);
    };
    my $unpauseHook = sub {
        my ($client) = @_;
        return sub {
            my $req = shift;
            my $cmd = $req->{cmd} || [];
            if (@$cmd >= 2 && $cmd->[0] eq 'pause' && $cmd->[1] eq '0') {
                $client->{unpaused} = 1;
                $client->{isPlaying} = 1;
                $client->{paused}    = 0;
            }
        };
    };

    # stop, change, resume 0.000 (the tap after a pause) with a 2.18 s heartbeat gap
    {
        my ($client, $song) = $mk->(2.18);
        local $Slim::Control::Request::ON_EXECUTE = $unpauseHook->($client);
        Plugins::SpotOn::Connect::_connectEvent(Test::FakeRequest->new($client, _cmd => 'stop', _p2 => undef));
        Plugins::SpotOn::Connect::_connectEvent(
            Test::FakeRequest->new($client, _cmd => 'change', _p2 => '5Awt99LSbIaTmWkoOFhP03', _p3 => '1bcCUnCiOttYRh7AfoihFH'));
        is(sprintf('%.3f', $song->startOffset), '-29.400',
            'GH-201 P1: the change reset (still paused) writes the raw elapsed (guard, true before and after)');
        $client->pluginData(newTrack => 0);
        @Slim::Control::Request::EXECUTED = ();
        Plugins::SpotOn::Connect::_connectEvent(
            Test::FakeRequest->new($client, _cmd => 'resume', _p2 => '5Awt99LSbIaTmWkoOFhP03', _p3 => '0.000'));
        is(scalar(pause_unpause_dispatched()), 1, 'GH-201 P1: the resume unpauses exactly once');
        is($client->{unpaused}, 1, 'GH-201 P1: the fake clock extrapolated after the unpause (the model is live)');
        is(sprintf('%.3f', $song->startOffset), '-29.400',
            'GH-201 P1: tap clock offset = 0 - the PRE-unpause elapsed 29.4 (pre-fix -31.580: the 2.18 s heartbeat gap pinned the clock)');
        Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
    }

    # plain resume at the daemon position 31.5 with a 3.12 s gap: the clock jumps forward to the daemon's figure
    {
        my ($client, $song) = $mk->(3.12);
        local $Slim::Control::Request::ON_EXECUTE = $unpauseHook->($client);
        @Slim::Control::Request::EXECUTED = ();
        Plugins::SpotOn::Connect::_connectEvent(
            Test::FakeRequest->new($client, _cmd => 'resume', _p2 => '5Awt99LSbIaTmWkoOFhP03', _p3 => '31.500'));
        is(scalar(@Test::FakeController::JUMPS), 0, 'GH-201 P1: a live stream (not PAUSED-IDLE) never jumps');
        is(sprintf('%.3f', $song->startOffset), '2.100',
            'GH-201 P1: resume 31.5 -> startOffset = 31.5 - pre-unpause elapsed 29.4 = 2.1 (pre-fix -1.020)');
        Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
    }

    # zero gap: both orders agree (the extrapolation adds nothing), the arithmetic is unchanged
    {
        my ($client, $song) = $mk->(0);
        local $Slim::Control::Request::ON_EXECUTE = $unpauseHook->($client);
        Plugins::SpotOn::Connect::_connectEvent(
            Test::FakeRequest->new($client, _cmd => 'resume', _p2 => '5Awt99LSbIaTmWkoOFhP03', _p3 => '0.000'));
        is(sprintf('%.3f', $song->startOffset), '-29.400', 'GH-201 P1 (guard): no heartbeat gap -> -29.4 before and after');
        Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
    }
}

# ==================================================================
# 261114-p4u (GH #216): the Connect claim ends with the session
# ==================================================================
{
    my $ready = sub {
        my ($c) = @_;
        Plugins::SpotOn::Connect::_connectEvent(Test::FakeRequest->new($c, _cmd => 'ready'));
    };

    # Cell 1: session end releases the claim, the GH #151 wait survives
    {
        set_power_pref(1);
        my $client = Test::FakeClient->new(power => 0);
        my $id = $client->id;
        @Slim::Control::Request::EXECUTED = ();
        raw_start($client);
        @Slim::Utils::Log::LINES = ();
        raw_end($client);
        ok(!Plugins::SpotOn::Connect->isSpotifyConnect($client), 'P4U-1: stop inactive releases the Connect claim');
        is(scalar(h_log(qr/Connect claim: released \Q$id\E source=inactive/)), 1, 'P4U-1: one release line with source=inactive');
        is(power_off_timers($client), 1, 'P4U-2: the GH #151 power-off wait is armed after the release');
        is(prev_power($client), 0, 'P4U-2: the saved pre-Connect state (off) is kept');
        fire_power_off($client, 31);
        is(scalar(power_off_dispatched()), 1, 'P4U-2: power 0 after the wait');
        $client->{power}     = 1;
        $client->{isPlaying} = 0;
        @Slim::Control::Request::EXECUTED = ();
        $ready->($client);
        is(scalar(h_plays()), 0, 'P4U-3: a ready after the session end does not play, even on a player switched on again');
        set_power_pref(undef);
    }

    # Cell 2: Soloist order - the handler releases, Control repeats the 'inactive' release
    {
        set_power_pref(1);
        my $client = Test::FakeClient->new(power => 0);
        @Slim::Control::Request::EXECUTED = ();
        raw_start($client);
        raw_end($client);
        Plugins::SpotOn::Connect->releaseConnectClaim($client, 'inactive');
        is(power_off_timers($client), 1, 'P4U-2: a second inactive release (Control) keeps the wait');
        is(prev_power($client), 0, 'P4U-2: and keeps the saved state');
        fire_power_off($client, 31);
        is(scalar(power_off_dispatched()), 1, 'P4U-2: power 0 after the wait (Soloist order)');
        set_power_pref(undef);
    }

    # GH #159 pass-through: only an unpause of a LIVE connect stream with no claim anywhere is forwarded
    {
        local $Plugins::SpotOn::Unified::DaemonManager::GATE = 1;
        my $unpause = sub {
            my ($c) = @_;
            @Plugins::SpotOn::Unified::DaemonManager::VERBS = ();
            @Slim::Utils::Log::LINES = ();
            Plugins::SpotOn::Connect::_onPause(Test::FakePauseRequest->new($c, cmd => 'pause', params => { _newvalue => 0 }));
            return [ @Plugins::SpotOn::Unified::DaemonManager::VERBS ];
        };

        # P4U-11: no claim, no live connect stream (a Browse pause/unpause): nothing forwarded, no D-16 line
        my $browse = Test::FakeClient->new(power => 1);
        is_deeply($unpause->($browse), [], 'P4U-11: no claim, no connect stream, LMS unpause: nothing forwarded');
        is(scalar(h_log(qr/D-16: stale Connect claim/)), 0, 'P4U-11: and no D-16 stale-claim line (a Browse pause is not a stale claim)');
        is(scalar(h_log(qr/after the Connect session ended - forwarding|stale stream after session end/)), 0, 'P4U-11: and no GH #159 forwarding line');

        # P4U-12: a LIVE connect stream on this player, but the claim is held by ANOTHER player. 88-06 (D-05, #159 WR-04):
        # the session moved from this player to the other one, and Play here is the gesture that pulls it back - the unpause
        # reaches this player's own daemon (its 409 ejects and reopens the entry). Before 88-06 nothing was forwarded.
        my $owner = Test::FakeClient->new(power => 1);
        Plugins::SpotOn::Connect->bindConnectClaim($owner, 'test');
        my $other = Test::FakeClientSong->new(power => 1, song => Test::FakeSongC4->new(url => 'spoton://connect-9'));
        is_deeply($unpause->($other), ['play'],
            'P4U-12: claim held by another player, LMS unpause on a live connect stream: forwarded to its own daemon (88-06 D-05)');
        is(scalar(h_log(qr/after the Connect session ended - forwarding|stale stream after session end/)), 1,
            'P4U-12: and the GH #159 pass-through line is written (88-06 D-05)');
        Plugins::SpotOn::Connect->releaseConnectClaim($owner, 'test');
    }

    # IN-04 (261114-p4u-r2): the pass-through text lives in the OUTCOME line, written only when control()
    # really ran. The connectPauseTs echo check and the connectStartTime grace return before control(); a
    # "forwarding" line written ahead of them would claim a forward that did not happen.
    {
        local $Plugins::SpotOn::Unified::DaemonManager::GATE = 1;
        my $stale = sub {
            my ($key) = @_;
            my $c = Test::FakeClientSong->new(power => 1, song => Test::FakeSongC4->new(url => 'spoton://connect-9'));
            $c->pluginData($key => Time::HiRes::time()) if $key;
            return $c;
        };
        my $unpause = sub {
            my ($c) = @_;
            @Plugins::SpotOn::Unified::DaemonManager::VERBS = ();
            @Slim::Utils::Log::LINES = ();
            Plugins::SpotOn::Connect::_onPause(Test::FakePauseRequest->new($c, cmd => 'pause', params => { _newvalue => 0 }));
            return [ @Plugins::SpotOn::Unified::DaemonManager::VERBS ];
        };
        my $any = qr/after the Connect session ended - forwarding|stale stream after session end/;

        is_deeply($unpause->($stale->('connectPauseTs')), [],
            'P4U-17: unpause inside the 1 s connectPauseTs echo window: nothing forwarded');
        is(scalar(h_log($any)), 0, 'P4U-17: and no pass-through line (the echo guard returned before control())');

        is_deeply($unpause->($stale->('connectStartTime')), [],
            'P4U-17: unpause inside the connectStartTime grace: nothing forwarded');
        is(scalar(h_log($any)), 0, 'P4U-17: and no pass-through line (the grace guard returned before control())');

        my $live = $stale->();
        my $id   = $live->id;
        is_deeply($unpause->($live), [ 'play' ], 'P4U-17: past both guards the unpause is forwarded (control play)');
        is(scalar(h_log(qr/_onPause: control\(play\) -> \w+ for \Q$id\E \(stale stream after session end, GH #159\)/)), 1,
            'P4U-17: one outcome line carries the pass-through marker');
        is(scalar(h_log(qr/after the Connect session ended - forwarding/)), 0, 'P4U-17: and no separate forwarding line');
    }

    # IN-06 (1) (261114-p4u-r2): Next/Previous on the stale stream pass through like the unpause, with the same
    # narrow conditions, and log once in the outcome line
    {
        local $Plugins::SpotOn::Unified::DaemonManager::GATE = 1;
        my $jump = sub {
            my ($c, $index) = @_;
            @Plugins::SpotOn::Unified::DaemonManager::VERBS = ();
            @Slim::Utils::Log::LINES = ();
            Plugins::SpotOn::Connect::_onPlaylistJump(Test::FakePauseRequest->new($c, cmd => 'jump', params => { _index => $index }));
            return [ @Plugins::SpotOn::Unified::DaemonManager::VERBS ];
        };
        my $stale = sub { return Test::FakeClientSong->new(power => 1, song => Test::FakeSongC4->new(url => 'spoton://connect-9')); };

        my $n = $stale->();
        my $nid = $n->id;
        is_deeply($jump->($n, '+1'), [ 'skip_next' ], 'P4U-18: no claim, live connect stream, LMS next: control skip_next');
        is(scalar(h_log(qr/_onPlaylistJump: control\(skip_next\) -> \w+ for \Q$nid\E \(stale stream after session end, GH #159\)/)), 1,
            'P4U-18: one outcome line with the pass-through marker (next)');
        my $p = $stale->();
        my $pid = $p->id;
        is_deeply($jump->($p, '-1'), [ 'skip_prev' ], 'P4U-18: no claim, live connect stream, LMS previous: control skip_prev');
        is(scalar(h_log(qr/_onPlaylistJump: control\(skip_prev\) -> \w+ for \Q$pid\E \(stale stream after session end, GH #159\)/)), 1,
            'P4U-18: one outcome line with the pass-through marker (previous)');

        is_deeply($jump->(Test::FakeClient->new(power => 1), '+1'), [],
            'P4U-18: no claim, no connect stream (Browse), LMS next: nothing forwarded');
        my $owner = Test::FakeClient->new(power => 1);
        Plugins::SpotOn::Connect->bindConnectClaim($owner, 'test');
        is_deeply($jump->($stale->(), '+1'), [], 'P4U-18: the claim sits on another player, LMS next: nothing forwarded');
        Plugins::SpotOn::Connect->releaseConnectClaim($owner, 'test');
    }
}

# ==================================================================
# 261114-p4u (GH #216): ready handler guards and log order
# ==================================================================
{
    my $ready = sub {
        my ($c) = @_;
        Plugins::SpotOn::Connect::_connectEvent(Test::FakeRequest->new($c, _cmd => 'ready'));
    };

    # P4U-7: claim held, player off: nothing is played, one power-off line, no re-issuing line
    {
        my $client = Test::FakeClient->new(power => 1);
        raw_start($client);
        $client->{power} = 0;
        @Slim::Control::Request::EXECUTED = ();
        @Slim::Utils::Log::LINES = ();
        $ready->($client);
        is(scalar(h_plays()), 0, 'P4U-7: claim held, player off: no play');
        is(scalar(h_log(qr/Spirc ready but player is off - not forcing playback, releasing the claim \(GH #216\)/)), 1, 'P4U-7: one power-off line');
        is(scalar(h_log(qr/re-issuing Connect play/)), 0, 'P4U-7: no re-issuing line');
        ok(!Plugins::SpotOn::Connect->isSpotifyConnect($client), 'P4U-7: the power-off guard released the claim (261114-p4u-r2 WR-05)');
        $client->{power}     = 1;
        $client->{isPlaying} = 0;
        @Slim::Control::Request::EXECUTED = ();
        @Slim::Utils::Log::LINES = ();
        $ready->($client);
        is(scalar(h_plays()), 0, 'P4U-7: a second ready on the switched-on, idle player sends no play (261114-p4u-r2 WR-05)');
        Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
    }

    # P4U-7b (261114-p4u-r3 WR-02): the ready power-off release also discards the saved
    # pre-Connect power state. Without it a stale "was off" survives, the next session's
    # start keeps it (first save wins) and its end powers off a player that was on.
    {
        set_power_pref(1);
        my $client = Test::FakeClient->new(power => 0);
        @Slim::Control::Request::EXECUTED = ();
        raw_start($client);
        is(prev_power($client), 0, 'P4U-7b: precondition: was-off saved at start');
        $client->{power} = 0;    # the user switches the player off while the claim is held
        @Slim::Control::Request::EXECUTED = ();
        $ready->($client);
        ok(!Plugins::SpotOn::Connect->isSpotifyConnect($client), 'P4U-7b: precondition: the claim is released');
        ok(!defined prev_power($client), 'P4U-7b: the ready power-off release discards the saved pre-Connect state');
        is(power_off_timers($client), 0, 'P4U-7b: the release leaves no power-off timer pending');
        is(scalar(power_off_dispatched()), 0, 'P4U-7b: no power request was executed');
        set_power_pref(undef);
    }

    # P4U-8: positive control - claim held, player on: one play, one re-issuing line
    {
        my $client = Test::FakeClient->new(power => 1);
        raw_start($client);
        @Slim::Control::Request::EXECUTED = ();
        @Slim::Utils::Log::LINES = ();
        $ready->($client);
        my @p = h_plays();
        is(scalar(@p), 1, 'P4U-8: claim held, player on: one play');
        like(@p ? $p[0]{cmd}[2] : '', qr/^spoton:\/\/connect-\d+$/, 'P4U-8: connect-<ts> url');
        is(scalar(h_log(qr/re-issuing Connect play/)), 1, 'P4U-8: exactly one re-issuing line');
        Plugins::SpotOn::Connect->releaseConnectClaim($client, 'test');
    }

    # P4U-9: no claim anywhere: ignored line with claim=none
    {
        my $client = Test::FakeClient->new(power => 1);
        @Slim::Control::Request::EXECUTED = ();
        @Slim::Utils::Log::LINES = ();
        $ready->($client);
        is(scalar(h_plays()), 0, 'P4U-9: no claim: no play');
        is(scalar(h_log(qr/ignored, not the active Connect player \(claim=none\)/)), 1, 'P4U-9: ignored line claim=none');
        is(scalar(h_log(qr/re-issuing Connect play/)), 0, 'P4U-9: no re-issuing line');
    }

    # P4U-10: the claim sits on another player: ignored line names it
    {
        my $owner  = Test::FakeClient->new(power => 1);
        my $client = Test::FakeClient->new(power => 1);
        Plugins::SpotOn::Connect->bindConnectClaim($owner, 'test');
        my $oid = $owner->id;
        @Slim::Control::Request::EXECUTED = ();
        @Slim::Utils::Log::LINES = ();
        $ready->($client);
        is(scalar(h_plays()), 0, 'P4U-10: claim on another player: no play');
        is(scalar(h_log(qr/ignored, not the active Connect player \(claim=\Q$oid\E\)/)), 1, 'P4U-10: ignored line names the owner');
        is(scalar(h_log(qr/re-issuing Connect play/)), 0, 'P4U-10: no re-issuing line');
        Plugins::SpotOn::Connect->releaseConnectClaim($owner, 'test');
    }
}

# ==================================================================
# 90.1-03 (GH #231, D-01 / D-02 / D-16): the Connect claim is kept per
# PLAYER and released only within one known ACCOUNT. The real
# bindConnectClaim / _connectEvent run against the mock role (account key
# per mac in %ACCOUNT, claimPerAccount in $PER_ACCOUNT) and the fake
# Control of the 84-17 harness above.
# ==================================================================
{
    package Test::FakeCtl9013;
    our @ISA = ('Test::FakeCtlH');
    sub _recordErrorOnce { my ($self, @a) = @_; push @{ $self->{errs} }, [ @a ]; return; }

    package main;

    my $DM = 'Plugins::SpotOn::Unified::DaemonManager';

    # a second Soloist player with a claim of its own account; the account
    # key is set BEFORE the bind (the group rule reads it at bind time)
    my $g_second = sub {
        my ($key, $ctl2) = @_;
        my $song = Test::FakeSongH->new(url => "spoton://track:$H_OLD", so => 0, duration => 200);
        my $p2 = Test::FakeClientSong->new(power => 1, isPlaying => 1, song => $song, elapsed => 10);
        $Plugins::SpotOn::Unified::DaemonManager::ACCOUNT{ $p2->id } = $key if defined $key;
        return $p2;
    };
    my $g_bind = sub {
        my ($p2, $ctl1, $p1) = @_;
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Control::for_client = sub { $_[1] eq $p1->id ? $ctl1 : undef };
        Plugins::SpotOn::Connect->bindConnectClaim($p2, 'transfer');
    };

    # --- G1: two accounts, the older player's `change` is handled (the #231 mechanism) ---
    {
        local $Plugins::SpotOn::Unified::DaemonManager::PER_ACCOUNT = 1;
        local %Plugins::SpotOn::Unified::DaemonManager::ACCOUNT;
        my ($p1, $ctl1) = h_setup();
        bless $ctl1, 'Test::FakeCtl9013';
        $ctl1->{observed}{is_active} = 1;
        $Plugins::SpotOn::Unified::DaemonManager::ACCOUNT{ $p1->id } = 'aaaaaaaa';
        my $p2 = $g_second->('bbbbbbbb');
        local %Slim::Player::Client::BY_ID = ($p1->id => $p1, $p2->id => $p2);
        @Plugins::SpotOn::Unified::DaemonManager::VERBS = ();
        @Slim::Utils::Log::WARNS = ();
        $g_bind->($p2, $ctl1, $p1);

        is(Plugins::SpotOn::Connect->isSpotifyConnect($p1), 1, '90.1-03 G1: the older player of account X keeps its claim');
        is(Plugins::SpotOn::Connect->isSpotifyConnect($p2), 1, '90.1-03 G1: the new player of account Y holds its own');
        is(scalar(grep { /claimLost|recordErrorOnce/ } @Plugins::SpotOn::Unified::DaemonManager::VERBS), 0,
            '90.1-03 G1: no claimLost and no claim-conflict recordErrorOnce was sent to the older player');
        is(scalar(grep { /Connect claim: last message wins/ } @Slim::Utils::Log::WARNS), 0, '90.1-03 G1: no last-message-wins warning');
        is(scalar(@{ $ctl1->{errs} || [] }), 0, '90.1-03 G1: no claim-conflict entry on the older player');
        is(scalar(grep { /^Connect claim: kept \Q@{[ $p1->id ]}\E \(other account\) while \Q@{[ $p2->id ]}\E binds$/ } @Slim::Utils::Log::LINES), 1,
            '90.1-03 G1: one INFO line says the older holder was kept (other account)');

        @Slim::Control::Request::EXECUTED = ();
        @Slim::Utils::Log::LINES = ();
        h_change($p1, $ctl1, $H_NEW, 'live');
        is(scalar(h_inserts()), 1, '90.1-03 G1: the older player\'s change is HANDLED, not dropped by the connect-guard (one playlist insert)');
        is(scalar(h_log(qr/^Connect: hold opened uri=spoton:\/\/track:\Q$H_NEW\E /)), 1, '90.1-03 G1: ... and its hold opened');

        # releasing the first player leaves the second one's claim (own entry only)
        Plugins::SpotOn::Connect->releaseConnectClaim($p1, 'test');
        is(Plugins::SpotOn::Connect->isSpotifyConnect($p1), 0, '90.1-03 G1b: release of P1 clears P1');
        is(Plugins::SpotOn::Connect->isSpotifyConnect($p2), 1, '90.1-03 G1b: ... and leaves P2 holding');
        Plugins::SpotOn::Connect->releaseConnectClaim($p2, 'test');
    }

    # --- G2: the seek guard (the second reader of the same store) ---
    {
        local $Plugins::SpotOn::Unified::DaemonManager::PER_ACCOUNT = 1;
        local %Plugins::SpotOn::Unified::DaemonManager::ACCOUNT;
        my ($p1, $ctl1, $song1) = h_setup(so => 5);
        bless $ctl1, 'Test::FakeCtl9013';
        $ctl1->{observed}{is_active} = 1;
        $Plugins::SpotOn::Unified::DaemonManager::ACCOUNT{ $p1->id } = 'aaaaaaaa';
        my $p2 = $g_second->('bbbbbbbb');
        $g_bind->($p2, $ctl1, $p1);
        @Slim::Utils::Log::LINES = ();
        h_connect($p1, $ctl1, _cmd => 'seek', _p2 => '50.000');
        is(scalar(h_log(qr/^Binary reported seek to: 50\.000$/)), 1,
            '90.1-03 G2: the older player\'s seek is HANDLED while a player of another account holds a claim');
        Plugins::SpotOn::Connect->releaseConnectClaim($p1, 'test');
        Plugins::SpotOn::Connect->releaseConnectClaim($p2, 'test');
    }

    # --- G3 (D-16): the SAME account keeps last-message-wins ---
    {
        local $Plugins::SpotOn::Unified::DaemonManager::PER_ACCOUNT = 1;
        local %Plugins::SpotOn::Unified::DaemonManager::ACCOUNT;
        my ($p1, $ctl1) = h_setup();
        bless $ctl1, 'Test::FakeCtl9013';
        $ctl1->{observed}{is_active} = 1;
        $Plugins::SpotOn::Unified::DaemonManager::ACCOUNT{ $p1->id } = 'aaaaaaaa';
        my $p2 = $g_second->('aaaaaaaa');
        local %Slim::Player::Client::BY_ID = ($p1->id => $p1, $p2->id => $p2);
        @Plugins::SpotOn::Unified::DaemonManager::VERBS = ();
        @Slim::Utils::Log::WARNS = ();
        $g_bind->($p2, $ctl1, $p1);

        is(Plugins::SpotOn::Connect->isSpotifyConnect($p1), 0, '90.1-03 G3: the older player of the SAME account is released');
        is(Plugins::SpotOn::Connect->isSpotifyConnect($p2), 1, '90.1-03 G3: the new player holds');
        is(scalar(grep { /^Connect claim: last message wins -- \Q@{[ $p2->id ]}\E replaces \Q@{[ $p1->id ]}\E while / } @Slim::Utils::Log::WARNS), 1,
            '90.1-03 G3: the last-message-wins warning (D-D2)');
        is_deeply([ grep { /^notify:/ } @Plugins::SpotOn::Unified::DaemonManager::VERBS ], [ 'notify:recordErrorOnce', 'notify:claimLost' ],
            '90.1-03 G3: recordErrorOnce + claimLost sent to the older player\'s role');
        is($ctl1->{errs}[0][0], 'claim-conflict:' . $p1->id, '90.1-03 G3: errors[] key claim-conflict:<old mac>');

        @Slim::Control::Request::EXECUTED = ();
        h_change($p1, $ctl1, $H_NEW, 'live');
        is(scalar(h_inserts()), 0, '90.1-03 G3: a later change of the released player is dropped as today');
        Plugins::SpotOn::Connect->releaseConnectClaim($p2, 'test');
    }
}

# ==================================================================
# 92-06 (84 review WR-02): shutdown leaves no hold behind
# A hold's _holdCheck timer outlived Connect->shutdown and its fallback could start a title after
# the subscribers were gone (closes 79 review IN-02/IN-03). Shutdown kills the timer of every open
# hold and empties the hold state.
# ==================================================================
{
    my ($client, $ctl, $old) = h_setup();
    Plugins::SpotOn::Connect->initConnectHandlers();      # earlier cells already shut Connect down once
    h_change($client, $ctl, $H_NEW, 'live');
    is(h_timers(), 1, '92-06 H84-pre: a hold is open and its _holdCheck timer is armed');

    my @killed;
    {
        no warnings 'redefine';
        my $orig = \&Slim::Utils::Timers::killTimers;
        local *Slim::Utils::Timers::killTimers = sub { push @killed, [@_]; $orig->(@_); };
        local %Slim::Player::Client::BY_ID = ($client->id => $client);
        Plugins::SpotOn::Connect->shutdown;
    }
    is(scalar(grep { $_->[0] == $client && $_->[1] == \&Plugins::SpotOn::Connect::_holdCheck } @killed), 1,
        '92-06 H84-1: shutdown kills the _holdCheck timer of the client with an open hold');
    is(h_timers(), 0, '92-06 H84-1: no timer is left armed');

    # the hold state is empty: a late _holdCheck (cap long passed) does nothing at all
    @Slim::Control::Request::EXECUTED = ();
    $H_NOW += 200;
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Control::for_client = sub { $H_CTL };
        Plugins::SpotOn::Connect::_holdCheck($client);
    }
    is(scalar(@Slim::Control::Request::EXECUTED), 0, '92-06 H84-2: after shutdown _holdCheck issues no request (no playlist play fallback)');
    is(h_timers(), 0, '92-06 H84-2: ... and re-arms no timer');
    Plugins::SpotOn::Connect->initConnectHandlers();
}

done_testing();
