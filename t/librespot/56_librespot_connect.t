#!/usr/bin/perl
use strict;
use warnings;
no warnings 'once';
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Cwd qw(abs_path);
use Digest::MD5 qw(md5_hex);
use Time::HiRes ();

# ============================================================
# Phase 84 Plan 06 (D-08): librespot Connect characterization.
#
# t/37_connect_lifecycle.t pins Connect.pm with source-level regexes ("Connect.pm
# has no isolated unit harness", Phase 73-03 D4). This file is the first
# behavioural harness: the real Connect.pm is loaded against stubs and the
# librespot paths are DRIVEN -- the five /control/* endpoints reached
# through _sendControlCommand, the spoton://connect-<ts> URL choice on
# start / resume / ready, and the seven-verb spottyconnect dispatch.
# The current code is the oracle; the backend seam (84-07..84-09) must keep
# exactly this.
#
# Never skipped (characterization of existing code: a missing module
# dies). SPOTON_MODULE_ROOT points the test at a mutated copy of
# Plugins/SpotOn for the mutation proofs recorded in the 84-06 SUMMARY.
# Root resolution is two levels while flat under t/ (84-09 moves it).
# ============================================================

my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));   # t/<group>/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";
my $module_root = $ENV{SPOTON_MODULE_ROOT} || $project_dir;

die "t/56: $module_root/Plugins/SpotOn/Connect.pm is missing -- "
  . "characterization tests of existing code must not skip\n"
    unless -f "$module_root/Plugins/SpotOn/Connect.pm";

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

# ------------------------------------------------------------
# LMS stubs
# ------------------------------------------------------------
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
our @INFO;
sub info  { shift; push @INFO, join('', @_); }   # 92-06: info lines recorded (read only while $main::INFO_ON)
our (@WARN, @DEBUG);
sub warn  { shift; push @WARN, join('', @_); }   # 98-08: warn lines recorded (cells reset the array)
sub error { }
sub debug { shift; push @DEBUG, join('', @_); }  # 98-08: debug lines recorded (read only while $main::DEBUG_ON)
sub is_info  { 1 }
sub is_debug { $main::DEBUG_ON ? 1 : 0 }
sub is_warn  { 1 }
sub AUTOLOAD { }
sub can { 1 }
1;
END

write_stub($stub_dir, 'Slim::Utils::Prefs', <<'END');
package Slim::Utils::Prefs;
our %FAKE;
our %CLIENT;
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::preferences"} = \&preferences;
}
sub preferences { return bless { _ns => $_[0] }, 'Slim::Utils::Prefs' }
sub get    { my ($self, $key) = @_; return $FAKE{$key}; }
sub set    { my ($self, $key, $val) = @_; $FAKE{$key} = $val; }
sub client { return bless {}, 'Slim::Utils::Prefs::Client' }
package Slim::Utils::Prefs::Client;
sub get { my ($self, $key) = @_; return $Slim::Utils::Prefs::CLIENT{$key}; }
1;
END

write_stub($stub_dir, 'Slim::Utils::Cache', <<'END');
package Slim::Utils::Cache;
our %STORE;
sub new    { return bless {}, shift }
sub get    { my ($self, $key) = @_; return $STORE{$key}; }
sub set    { my ($self, $key, $val) = @_; $STORE{$key} = $val; }
sub remove { my ($self, $key) = @_; delete $STORE{$key}; }
1;
END

# 79-28 D-23: _seekPositionFromRequest resolves a relative seek against
# Slim::Player::Source::songTime; the test sets $SONGTIME.
{
    package Slim::Player::Source;
    our $SONGTIME = 0;
    sub songTime { return $SONGTIME; }
}

# Call recorder: Connect.pm arms/kills timers for the volume debounce and
# the newTrack fallback.
write_stub($stub_dir, 'Slim::Utils::Timers', <<'END');
package Slim::Utils::Timers;
our (@SET, @KILL, @TIMERS);
# 79-69: @TIMERS is the live view (setTimer adds, killTimers removes) the
# power-off wait cells fire from; @SET / @KILL stay the call recorders.
sub killTimers { push @KILL, [@_]; my ($o, $cb) = @_; @TIMERS = grep { !($_->[0] == $o && $_->[2] == $cb) } @TIMERS; }
sub setTimer   { push @SET,  [@_]; push @TIMERS, [@_]; }
1;
END

# The control channel under test: records every instance with its two
# callbacks, its options, and the post() arguments.
write_stub($stub_dir, 'Slim::Networking::SimpleAsyncHTTP', <<'END');
package Slim::Networking::SimpleAsyncHTTP;
our @POSTS;
sub new {
    my ($class, $ok, $err, $opts) = @_;
    return bless { ok => $ok, err => $err, opts => $opts }, $class;
}
sub post {
    my ($self, $url, @rest) = @_;
    $self->{url}  = $url;
    $self->{rest} = [@rest];
    push @POSTS, $self;
    return $self;
}
sub fire_ok    { my $s = shift; $s->{ok}->($s); }
sub fire_error { my ($s, $error, $response) = @_; $s->{err}->($s, $error, $response); }
1;
END

# JSON::XS is not installed in the sandbox (t/28 stubs it as '{}'); the
# body of /control/volume is part of what is characterized, so this stub
# encodes for real, canonically.
write_stub($stub_dir, 'JSON::XS::VersionOneAndTwo', <<'END');
package JSON::XS::VersionOneAndTwo;
use JSON::PP ();
sub import {
    my $caller = caller;
    no strict 'refs';
    my $j = JSON::PP->new->canonical;
    *{"${caller}::to_json"}   = sub { $j->encode($_[0]) };
    *{"${caller}::from_json"} = sub { $j->decode($_[0]) };
}
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::Plugin', <<'END');
package Plugins::SpotOn::Plugin;
use constant SPOTON_CACHE_VERSION => 4;
sub _pluginDataFor { return 'test-basedir' }
sub _largestImage { return undef }
1;
END

# Outgoing requests (Connect.pm creates, source-marks and executes them)
# land in @SENT; subscribe/addDispatch registrations land in their lists.
write_stub($stub_dir, 'Slim::Control::Request', <<'END');
package Slim::Control::Request;
our (@SENT, @DISPATCH, @SUBSCRIBED, @UNSUBSCRIBED, @NOTIFIED);
sub new {
    my ($class, $id, $args) = @_;
    return bless { id => $id, args => [@{ $args || [] }], source => undef }, $class;
}
sub source  { my $s = shift; $s->{source} = shift if @_; return $s->{source}; }
sub execute { my $s = shift; push @SENT, { id => $s->{id}, args => [@{ $s->{args} }], source => $s->{source} }; }
sub addDispatch   { push @DISPATCH, [@_]; }
sub subscribe     { push @SUBSCRIBED, [@_]; }
sub unsubscribe   { push @UNSUBSCRIBED, [@_]; }
sub notifyFromArray { push @NOTIFIED, [@_]; }
1;
END

write_stub($stub_dir, 'Slim::Player::Client', <<'END');
package Slim::Player::Client;
sub getClient { return undef }
1;
END

# DaemonManager: only the calls Connect.pm's librespot paths make. 84-07:
# backendFor hands out the REAL Backend::Librespot role (the HTTP control
# sender moved there), so the POSTs below are now captured at the role --
# the assertions themselves are unchanged.
write_stub($stub_dir, 'Plugins::SpotOn::Unified::DaemonManager', <<'END');
package Plugins::SpotOn::Unified::DaemonManager;
# 96.4-09 WR-01: Connect::_onLmsStop frees a track request that waits before Control exists.
sub releaseTrackRequestOnStop { return; }
our $HELPER;
our $PORT   = 4242;
our $UPTIME = 0;
our @STOPPED;
sub helperForClient     { return $HELPER; }
sub streamPortForClient { return $PORT; }
sub uptime              { return $UPTIME; }
sub stopHelper          { shift; push @STOPPED, [@_]; }
sub backendFor {
    my ($class, $c) = @_;
    require Plugins::SpotOn::Backend::Librespot;
    my $be = Plugins::SpotOn::Backend::Librespot->new(ref $c ? $c->id : $c);
    $be->client($c) if ref $c;
    return $be;
}
1;
END

# Control: a librespot player has NO Control instance -- for_client returns
# undef, which is what routes every handler into its librespot fallthrough.
write_stub($stub_dir, 'Plugins::SpotOn::Soloist::Control', <<'END');
package Plugins::SpotOn::Soloist::Control;
our $CALLS = 0;
sub for_client { $CALLS++; return undef; }
sub HOLD_CAP_S     { 30 }
sub HOLD_RECHECK_S { 1 }
sub HOLD_MAX_S     { 60 }
1;
END

# Web API fallback (D-15) recorder.
write_stub($stub_dir, 'Plugins::SpotOn::API::Client', <<'END');
package Plugins::SpotOn::API::Client;
our @CALLS;
sub playerPause  { my ($c, @a) = @_; push @CALLS, ['playerPause',  @a[0 .. $#a - 1]]; }
sub playerPlay   { my ($c, @a) = @_; push @CALLS, ['playerPlay',   @a[0 .. $#a - 1]]; }
sub playerVolume { my ($c, @a) = @_; push @CALLS, ['playerVolume', @a[0 .. $#a - 1]]; }
sub playerSeek   { my ($c, @a) = @_; push @CALLS, ['playerSeek',   @a[0 .. $#a - 1]]; }
1;
END

# 85-07 D-10 (T-85-26): the status page ring -- recorder for the "Daemon nicht erreichbar" entry.
write_stub($stub_dir, 'Plugins::SpotOn::Status', <<'END');
package Plugins::SpotOn::Status;
our (@RECORDED, @CLEARED, %HAS);
sub recordError {
    my ($class, $level, $module, $message, $key) = @_;
    push @RECORDED, [ $level, $module, $message, $key ];
    $HAS{ $module . '|' . ($key // '') } = 1;
}
sub clearError {
    my ($class, $module, $key) = @_;
    push @CLEARED, [ $module, $key ];
    delete $HAS{ $module . '|' . ($key // '') };
}
sub hasError {
    my ($class, $module, $key) = @_;
    return $HAS{ $module . '|' . ($key // '') } ? 1 : 0;
}
1;
END

BEGIN {
    no warnings 'redefine';
    *main::TRANSCODING = sub () { 0 };
    *main::WEBUI       = sub () { 0 };
    *main::SCANNER     = sub () { 0 };
    # 92-06: INFOLOG is off unless a cell sets $main::INFO_ON (a non-constant body, so it is not
    # inlined at compile time); only the cells that assert an info line switch it on
    *main::INFOLOG     = sub () { $main::INFO_ON };
    *main::DEBUGLOG    = sub () { $main::DEBUG_ON };   # 98-08: off unless a cell sets $main::DEBUG_ON
    *main::PERFMON     = sub () { 0 };
    *main::ISWINDOWS   = sub () { 0 };
    *main::ISMAC       = sub () { 0 };
}

unshift @INC, $stub_dir, $module_root;

require_ok('Plugins::SpotOn::Plugin')
    or BAIL_OUT("Failed to load the Plugins::SpotOn::Plugin stub");
# Connect.pm calls these LMS packages without loading them itself (LMS has
# them resident); the stubs must be loaded before the first handler runs.
for my $stub (qw(Slim::Control::Request Slim::Player::Client Plugins::SpotOn::Unified::DaemonManager
                 Plugins::SpotOn::Soloist::Control Plugins::SpotOn::API::Client Plugins::SpotOn::Status)) {
    require_ok($stub) or BAIL_OUT("Failed to load the $stub stub");
}
require_ok('Plugins::SpotOn::Connect')
    or BAIL_OUT("Failed to load Plugins::SpotOn::Connect");

my $CONNECT = 'Plugins::SpotOn::Connect';

# _fetchTrackMetadata talks to the Web API; its call (who asked for which
# track) is what the handlers' contract is, not its body.
my @FETCH;
my $REAL_FETCH_META = \&Plugins::SpotOn::Connect::_fetchTrackMetadata;   # 101.1-04 (D-15): the metadata INFO line cell runs the real one
{
    no warnings 'redefine';
    *Plugins::SpotOn::Connect::_fetchTrackMetadata = sub { push @FETCH, [ $_[1] ]; };
}

# ------------------------------------------------------------
# Test doubles
# ------------------------------------------------------------
{
    package MockSong;
    sub new {
        my ($class, %a) = @_;
        return bless { url => $a{url}, info => $a{info}, startOffset => undef, streamUrl => $a{streamUrl}, duration => $a{duration} }, $class;
    }
    sub track       { return $_[0]; }          # ->track->url
    sub url         { return $_[0]->{url}; }
    sub streamUrl   { return $_[0]->{streamUrl} // $_[0]->{url}; }
    sub pluginData  { my ($s, $k) = @_; return $k eq 'info' ? $s->{info} : undef; }
    sub startOffset { my $s = shift; $s->{startOffset} = shift if @_; return $s->{startOffset}; }
    sub duration    { my $s = shift; $s->{duration} = shift if @_; return $s->{duration}; }   # 101.1-04 (D-15)

    package MockController;
    sub new { return bless {}, shift }
    sub isStreaming  { 1 }
    sub isStreamout  { 0 }
    sub streamingSong { undef }
    sub playingSong   { undef }
    sub jumpToTime    { }

    package MockClient;
    my $seq = 0;
    sub new {
        my ($class, %a) = @_;
        $seq++;
        return bless {
            id      => sprintf('aa:bb:cc:dd:ee:%02x', $seq),
            playing => ($a{playing} // 0),
            strict  => $a{strict},      # GH #230: isPlaying(1); undef = follows {playing}
            paused  => ($a{paused} // 0),
            power   => ($a{power} // 1),
            elapsed => ($a{elapsed} // 0),
            volume  => ($a{volume} // 55),
            song    => $a{song},
            data    => {},
            playPointCalls => [],
        }, $class;
    }
    sub id        { return $_[0]->{id}; }
    sub master    { return $_[0]; }
    sub isPlaying { my ($s, $really) = @_; return ($really && defined $s->{strict}) ? $s->{strict} : $s->{playing}; }
    sub isPaused  { return $_[0]->{paused}; }
    sub power     { return $_[0]->{power}; }
    sub volume    { return $_[0]->{volume}; }
    sub songElapsedSeconds { return $_[0]->{elapsed}; }
    sub playingSong { return $_[0]->{song}; }
    sub controller  { return MockController->new; }
    sub playPoint   { my $s = shift; push @{ $s->{playPointCalls} }, [@_]; }
    sub pluginData {
        my $s = shift;
        return $s->{data}{ $_[0] } if @_ == 1;
        # 79-69 (GH #151): LMS's real rule, Slim/Player/Client.pm:1253 -
        # `if ( defined $value )`: an undef value does NOT write.
        while (@_) { my ($k, $v) = splice(@_, 0, 2); $s->{data}{$k} = $v if defined $v; }
        return;
    }

    package MockHelper;        # a librespot helper: not a SoloistDaemon
    sub new   { return bless {}, shift }
    sub alive { 1 }
    sub _streamPort { 4242 }

    package Test::Req;         # an incoming LMS request handed to a handler
    sub new {
        my ($class, %a) = @_;
        return bless { client => $a{client}, cmd => ($a{cmd} || []), params => ($a{params} || {}),
                       source => $a{source} }, $class;
    }
    sub client   { return $_[0]->{client}; }
    sub source   { my $s = shift; $s->{source} = shift if @_; return $s->{source}; }
    sub getParam { return $_[0]->{params}{ $_[1] }; }
    sub isCommand {
        my ($s, $spec) = @_;
        for my $i (0 .. $#$spec) {
            my $c = $s->{cmd}[$i];
            return 0 unless defined $c && grep { $_ eq $c } @{ $spec->[$i] };
        }
        return 1;
    }
}

my $C;                   # the client of the current scenario
my $DM = 'Plugins::SpotOn::Unified::DaemonManager';

sub fresh {
    my (%a) = @_;
    $CONNECT->releaseConnectClaim($C) if $C;      # no claim leaks across scenarios
    @Slim::Control::Request::SENT = ();
    @Slim::Control::Request::NOTIFIED = ();
    @Slim::Networking::SimpleAsyncHTTP::POSTS = ();
    @Plugins::SpotOn::API::Client::CALLS = ();
    @Plugins::SpotOn::Status::RECORDED = ();
    @Plugins::SpotOn::Status::CLEARED  = ();
    %Plugins::SpotOn::Status::HAS      = ();
    @Slim::Utils::Timers::SET = ();
    @Slim::Utils::Timers::KILL = ();
    @Slim::Utils::Timers::TIMERS = ();
    @FETCH = ();
    %Slim::Utils::Cache::STORE = ();
    %Slim::Utils::Prefs::CLIENT = ();
    $Slim::Utils::Prefs::FAKE{backend} = 'librespot';
    $Plugins::SpotOn::Unified::DaemonManager::HELPER = MockHelper->new;
    $Plugins::SpotOn::Unified::DaemonManager::PORT   = 4242;
    $Plugins::SpotOn::Unified::DaemonManager::UPTIME = 0;
    $C = MockClient->new(%a);
    return $C;
}

sub sent  { return @Slim::Control::Request::SENT; }
sub posts { return @Slim::Networking::SimpleAsyncHTTP::POSTS; }
sub cmds  { return map { join(' ', @{ $_->{args} }) } sent(); }

# 79-69: the saved pre-Connect power state through Connect.pm's reader (a
# cleared state is a sentinel); at RED the sub is absent and the raw value is read.
sub prev_power {
    my ($client) = @_;
    my $f = Plugins::SpotOn::Connect->can('_prevPowerGet');
    return $f ? $f->($client) : $client->pluginData('connectPrevPower');
}

# 79-69: fire the due _powerOffDue timers of the client at (now + $after_s)
sub fire_power_off {
    my ($client, $after_s) = @_;
    my $now = Time::HiRes::time() + $after_s;
    my $cb  = \&Plugins::SpotOn::Connect::_powerOffDue;
    my @due = grep { $_->[2] == $cb && $_->[0] == $client && $_->[1] <= $now } @Slim::Utils::Timers::TIMERS;
    my %gone = map { ("$_" => 1) } @due;
    @Slim::Utils::Timers::TIMERS = grep { !$gone{"$_"} } @Slim::Utils::Timers::TIMERS;
    for my $t (@due) { my ($obj, undef, $f, @extra) = @$t; $f->($obj, @extra); }
    return scalar(@due);
}

my $CONNECT_SRC = 'Plugins::SpotOn::Connect';

# ============================================================
# 0. Registration: the spottyconnect dispatch and the subscribers
# ============================================================
$CONNECT->initConnectHandlers();

my @dispatch = @Slim::Control::Request::DISPATCH;
is(scalar(@dispatch), 1, 'initConnectHandlers registers exactly one dispatch entry');
is_deeply($dispatch[0][0], ['spottyconnect', '_cmd'], "dispatch command is ['spottyconnect', '_cmd']");
is_deeply([ @{ $dispatch[0][1] }[0 .. 2] ], [1, 0, 1], 'dispatch flags are [1, 0, 1, ...]');
is($dispatch[0][1][3], \&Plugins::SpotOn::Connect::_connectEvent, 'dispatch handler is _connectEvent');
my $DISPATCH_CB = $dispatch[0][1][3];

# 84.2-02: the eighth subscriber is _onLmsPlaylistChanged (CAUSE-2 prefetch wish).
# 79-70 BR4-02: the ninth is _onPower (a manual power-on inside the power-off wait cancels it).
# 96.3 (GH #247): the tenth is _onLmsPlay (a play after a seek while paused reaches the daemon).
is(scalar(@Slim::Control::Request::SUBSCRIBED), 10, 'initConnectHandlers subscribes ten LMS-side handlers (incl. _onLmsPlaylistChanged, _onPower, _onLmsPlay)');
is_deeply([ sort { $a cmp $b } map { $_->[0] } @Slim::Control::Request::SUBSCRIBED ],
          [ sort { $a cmp $b } (\&Plugins::SpotOn::Connect::_onNewSong, \&Plugins::SpotOn::Connect::_onPause,
                  \&Plugins::SpotOn::Connect::_onVolume,  \&Plugins::SpotOn::Connect::_onSeek,
                  \&Plugins::SpotOn::Connect::_onPlaylistJump, \&Plugins::SpotOn::Connect::_onLmsStop,
                  \&Plugins::SpotOn::Connect::_onLmsClear, \&Plugins::SpotOn::Connect::_onLmsPlaylistChanged,
                  \&Plugins::SpotOn::Connect::_onPower, \&Plugins::SpotOn::Connect::_onLmsPlay) ],
          'the ten subscribers are _onNewSong/_onPause/_onVolume/_onSeek/_onPlaylistJump/_onLmsStop/_onLmsClear/_onLmsPlaylistChanged/_onPower/_onLmsPlay');

# Drive one spottyconnect verb through the registered dispatch coderef.
sub ev {
    my ($verb, $p2, $p3, $p4, %extra) = @_;
    my $req = Test::Req->new(
        client => $C,
        cmd    => ['spottyconnect', $verb],
        params => { _cmd => $verb, _p2 => $p2, _p3 => $p3, _p4 => $p4 },
        %extra,
    );
    $DISPATCH_CB->($req);
}

# ============================================================
# 1. Verb 'start' -- spoton://connect-<ts>
# ============================================================
{
    fresh(playing => 0, power => 0);
    my $t0 = Time::HiRes::time();
    ev('start', 'TRK111');
    my @s = sent();
    is(scalar(@s), 1, 'start: exactly one request is issued');
    is_deeply([ @{ $s[0]{args} }[0, 1] ], ['playlist', 'play'], 'start: the request is playlist play');
    like($s[0]{args}[2], qr/^spoton:\/\/connect-\d+$/, 'start: librespot play URL is spoton://connect-<ts>');
    my ($ms) = $s[0]{args}[2] =~ /connect-(\d+)$/;
    ok(defined $ms && $ms / 1000 >= $t0 - 1 && $ms / 1000 <= Time::HiRes::time() + 1,
        'start: <ts> is the current time in milliseconds');
    is($s[0]{source}, $CONNECT_SRC, 'start: the play request is source-marked (loop prevention T-05-13)');
    is($s[0]{id}, $C->id, 'start: the request targets the event player');
    ok($CONNECT->isSpotifyConnect($C), 'start: the Connect claim is bound to the player');
    is($C->pluginData('pendingConnect'), 0, 'start: pendingConnect is cleared after the play request');
    is($C->pluginData('eventTrackUri'), 'spotify:track:TRK111', 'start: eventTrackUri carries the announced track');
    is_deeply(\@FETCH, [['TRK111']], 'start: metadata is fetched for the announced track');
    is(prev_power($C), 0, 'start: the pre-Connect power state is saved (GH #151)');
    is($C->pluginData('newTrack'), 1, 'start: newTrack is set (suppresses the transitional stop)');
}

# start with an empty track id: URL choice is independent of the id
{
    fresh();
    ev('start', '');
    my @c = cmds();
    like($c[0], qr/^playlist play spoton:\/\/connect-\d+$/, 'start without a track id still plays spoton://connect-<ts>');
    is_deeply(\@FETCH, [], 'start without a track id fetches no metadata');
}

# start while a Browse song plays: D-08 mutual exclusion stops it first
{
    fresh(playing => 1, song => MockSong->new(url => 'spoton://track:BRW1'));
    ev('start', 'TRK112');
    my @c = cmds();
    is($c[0], 'stop', 'start over Browse playback: a source-marked stop comes first (D-08)');
    like($c[1], qr/^playlist play spoton:\/\/connect-\d+$/, 'start over Browse playback: then the connect-<ts> play');
}

# restart gate (Phase 76): a start right after the daemon's spawn with an idle player is suppressed
{
    fresh(playing => 0);
    $Plugins::SpotOn::Unified::DaemonManager::UPTIME = 4;
    ev('start', 'TRK113');
    is_deeply([ cmds() ], [], 'start 4s after daemon spawn with an idle player: no playlist play (restart gate)');
    is_deeply(\@FETCH, [['TRK113']], 'restart gate: metadata is still fetched');
    is($C->pluginData('pendingConnect'), 0, 'restart gate: pendingConnect is cleared');

    fresh(playing => 0);
    $Plugins::SpotOn::Unified::DaemonManager::UPTIME = 5;
    ev('start', 'TRK114');
    like(join('|', cmds()), qr/^playlist play spoton:\/\/connect-\d+$/, 'start at 5s after daemon spawn: the gate is open (RESTART_START_GRACE = 5)');

    fresh(playing => 1);
    $Plugins::SpotOn::Unified::DaemonManager::UPTIME = 1;
    ev('start', 'TRK115');
    like(join('|', cmds()), qr/^playlist play spoton:\/\/connect-\d+$/, 'start 1s after spawn with a PLAYING player: not suppressed (crash recovery)');
}

# ============================================================
# 2. Verb 'resume'
# ============================================================
{
    # not on a Connect stream -> re-entry via playlist play connect-<ts>
    fresh(playing => 0, power => 1, song => undef);
    ev('resume', 'TRK201', '12.5');
    my @s = sent();
    is(scalar(@s), 1, 'resume off-stream: one request (re-entry)');
    like(join(' ', @{ $s[0]{args} }), qr/^playlist play spoton:\/\/connect-\d+$/, 'resume off-stream: re-enters via playlist play spoton://connect-<ts>');
    is($s[0]{source}, $CONNECT_SRC, 'resume off-stream: the play request is source-marked');
    ok($CONNECT->isSpotifyConnect($C), 'resume off-stream: the Connect claim is re-established');
    is($C->pluginData('eventTrackUri'), 'spotify:track:TRK201', 'resume off-stream: eventTrackUri carries the track');
    is_deeply(\@FETCH, [['TRK201']], 'resume off-stream: metadata is fetched');
}

{
    # on a live Connect stream -> plain unpause + startOffset sync
    my $song = MockSong->new(url => 'spoton://connect-5', info => { live => 1 });
    fresh(playing => 1, elapsed => 2, song => $song);
    ev('resume', 'TRK202', '12.5');
    is_deeply([ cmds() ], ['pause 0'], 'resume on a live Connect stream: only a source-marked [pause, 0], never a play (Pitfall 1)');
    is((sent())[0]{source}, $CONNECT_SRC, 'resume on-stream: the pause request is source-marked');
    is($song->startOffset, 10.5, 'resume on-stream: startOffset = position - elapsed (CON-13)');
    is($C->pluginData('connectSessionPaused'), 0, 'resume on-stream: connectSessionPaused is cleared (GH #158)');
}

{
    # dead history URL -> dropped
    my $url = 'spoton://connect-77';
    my $song = MockSong->new(url => $url, info => undef);
    fresh(playing => 1, song => $song);
    $Slim::Utils::Cache::STORE{ 'spoton_meta_' . md5_hex($url) } = { spotifyUri => 'spotify:track:OLD' };
    ev('resume', 'TRK203', '3.0');
    is_deeply([ cmds() ], [], 'resume with a dead history URL on the player: dropped, nothing sent');
}

# ============================================================
# 3. Verb 'ready'
# ============================================================
{
    fresh(playing => 1);
    ev('start', 'TRK301');          # binds the claim, as in production
    @Slim::Control::Request::SENT = ();
    ev('ready');
    my @s = sent();
    is(scalar(@s), 1, 'ready (claim held, not paused): one request');
    like(join(' ', @{ $s[0]{args} }), qr/^playlist play spoton:\/\/connect-\d+$/, 'ready: re-issues playlist play spoton://connect-<ts>');
    is($s[0]{source}, $CONNECT_SRC, 'ready: the play request is source-marked');
}

{
    fresh(paused => 1);
    $CONNECT->bindConnectClaim($C, 'test');
    ev('ready');
    is_deeply([ cmds() ], [], 'ready with the player paused: playback is not forced (M11)');
}

{
    fresh();
    ev('ready');
    is_deeply([ cmds() ], [], 'ready without a Connect claim: ignored (T-05.3-06)');
}

# ============================================================
# 4. Verb 'change'
# ============================================================
{
    my $song = MockSong->new(url => 'spoton://connect-9', info => { live => 1 });
    fresh(playing => 1, elapsed => 12.5, song => $song);
    $CONNECT->bindConnectClaim($C, 'test');
    ev('change', 'NEWTRK', 'OLDTRK');
    is_deeply([ cmds() ], [], 'change (librespot): no playlist play -- the repeating stream continues');
    is($song->startOffset, -12.5, 'change: startOffset resets the progress bar (0 - elapsed)');
    is($C->pluginData('eventTrackUri'), 'spotify:track:NEWTRK', 'change: eventTrackUri carries the new track');
    is_deeply(\@FETCH, [['NEWTRK']], 'change: metadata is fetched for the new track');
    is_deeply($C->{playPointCalls}, [[undef]], 'change: playPoint is cleared');
}

{
    fresh(playing => 0, paused => 0, song => MockSong->new(url => 'spoton://connect-9', info => 1));
    $CONNECT->bindConnectClaim($C, 'test');
    ev('change', 'NEWTRK', 'OLDTRK');
    is_deeply([ cmds() ], ['pause 0'], 'change on a stopped-looking player: a source-marked [pause, 0] ensures playback');
}

{
    fresh(playing => 0, song => MockSong->new(url => 'spoton://connect-9', info => 1));
    $CONNECT->bindConnectClaim($C, 'test');
    $C->pluginData(connectSessionPaused => 1);
    ev('change', 'NEWTRK', 'OLDTRK');
    is_deeply([ cmds() ], [], 'change while the Spotify session is paused: no force-unpause (GH #158)');
}

{
    fresh(playing => 1, song => MockSong->new(url => 'spoton://track:BRW', info => undef));
    ev('change', 'NEWTRK', 'OLDTRK');
    is_deeply(\@FETCH, [], 'change for a non-Connect player: dropped (connect-guard)');
}

# 101.1-04 (D-15, GH #252): the reset and metadata INFO lines carry the ids and durations the #252 trace lacked.
{
    local $main::INFO_ON = 1;
    my $song = MockSong->new(url => 'spoton://connect-9', info => { live => 1 }, duration => 200.5);
    fresh(playing => 1, elapsed => 12.34, song => $song);
    $CONNECT->bindConnectClaim($C, 'test');
    @Slim::Utils::Log::INFO = ();
    ev('change', 'NEWTRK', 'OLDTRK');
    my @r = grep { index($_, 'Stream mode change reset: ') >= 0 } @Slim::Utils::Log::INFO;
    is(scalar(@r), 1, '101.1-04 D-15: a change writes one Stream mode change reset line');
    my $mac = $C->id;
    like($r[0] // '', qr/Stream mode change reset: startOffset=-12\.34 elapsed=12\.340 \(\Q$mac\E\) old=OLDTRK new=NEWTRK old_dur=200\.5 new_dur=pending$/,
        '101.1-04 D-15: the reset line ends with old=<id> new=<id> old_dur=<s> new_dur=pending');
}

{
    local $main::INFO_ON = 1;
    fresh(playing => 1, elapsed => 3, song => MockSong->new(url => 'spoton://connect-9', info => { live => 1 }));
    $CONNECT->bindConnectClaim($C, 'test');
    @Slim::Utils::Log::INFO = ();
    ev('change', 'NEWTRK', 'OLDTRK');
    my ($r) = grep { index($_, 'Stream mode change reset: ') >= 0 } @Slim::Utils::Log::INFO;
    like($r // '', qr/ old=OLDTRK new=NEWTRK old_dur=none new_dur=pending$/, '101.1-04 D-15: a song without a duration reads old_dur=none');
    like($r // '', qr/^Stream mode change reset: startOffset=-3 elapsed=3\.000 \(\S+\) old=/,
        '101.1-04 D-15: the text before the appended fields is unchanged (the extract-run category prefix)');
}

# 101.1-07 (A2-WR-01, A2-IN-01): the fallbacks and the rounding of the reset line, each pinned by its own cell (a mutation run of the review left
# the `none` branches, the %.3f rounding and the duration=none branch of the metadata line unpinned).
{
    my $reset = sub {
        my ($new, $old, $song) = @_;
        local $main::INFO_ON = 1;
        fresh(playing => 1, elapsed => 5, song => $song // MockSong->new(url => 'spoton://connect-9', info => { live => 1 }, duration => 100));
        $CONNECT->bindConnectClaim($C, 'test');
        @Slim::Utils::Log::INFO = ();
        ev('change', $new, $old);
        my ($r) = grep { index($_, 'Stream mode change reset: ') >= 0 } @Slim::Utils::Log::INFO;
        return $r // '';
    };
    like($reset->('NEWTRK', undef), qr/ old=none new=NEWTRK old_dur=100 new_dur=pending$/, '101.1-07 A2-WR-01: a change without an old id reads old=none');
    like($reset->(undef, 'OLDTRK'), qr/ old=OLDTRK new=none old_dur=100 new_dur=pending$/, '101.1-07 A2-WR-01: a change without a new id reads new=none');
    like($reset->('NEWTRK', ''), qr/ old=none new=NEWTRK /, '101.1-07 A2-IN-01: an EMPTY old id reads old=none, not an empty field');
    like($reset->('', 'OLDTRK'), qr/ old=OLDTRK new=none /, '101.1-07 A2-IN-01: an EMPTY new id reads new=none');
    like($reset->('NEWTRK', 'OLDTRK', MockSong->new(url => 'spoton://connect-9', info => { live => 1 }, duration => 213.5734999)), qr/ old_dur=213\.573 new_dur=pending$/,
        '101.1-07 A2-WR-01: the old duration is rounded to three decimals (213.5734999 -> 213.573)');
    like($reset->('NEWTRK', 'OLDTRK', MockSong->new(url => 'spoton://connect-9', info => { live => 1 }, duration => 0)), qr/ old_dur=none new_dur=pending$/,
        '101.1-07 A2-WR-01: a duration of 0 reads old_dur=none');
}

# the real _fetchTrackMetadata success path with a stubbed SpClient: the INFO line names the track id and the duration
{
    local $main::INFO_ON = 1;
    no warnings 'redefine';
    local $INC{'Plugins/SpotOn/API/SpClient.pm'} = 1;
    local *Plugins::SpotOn::API::SpClient::TRACK_META_FORMAT = sub { 1 };
    local *Plugins::SpotOn::Plugin::_releaseYear  = sub { '1987' };
    local *Plugins::SpotOn::Plugin::_largestImage = sub { undef };
    local *Plugins::SpotOn::Plugin::_extractTrackIds = sub { () };
    local *Plugins::SpotOn::Plugin::_typeShortForClient = sub { 'ogg' };
    local *Plugins::SpotOn::Plugin::_bitrateLabelForClient = sub { '320' };
    local *Slim::Music::Info::setCurrentTitle = sub { };
    local *MockClient::streamingProgressBar = sub { };
    local *Plugins::SpotOn::API::SpClient::getTrack = sub {
        my ($class, $account, $id, $cb) = @_;
        $cb->({ name => 'Never Gonna Give You Up', uri => "spotify:track:$id", duration_ms => 213573,
                artists => [ { name => 'Rick Astley' } ], album => { name => 'Whenever You Need Somebody', images => [] } });
    };
    local *Plugins::SpotOn::Connect::_fetchTrackMetadata = $REAL_FETCH_META;
    my $song = MockSong->new(url => 'spoton://connect-9', info => { live => 1 });
    fresh(playing => 1, song => $song);
    $C->pluginData(eventTrackUri => 'spotify:track:0yNttAVwMr39qyODHNIkrY');
    @Slim::Utils::Log::INFO = ();
    my $ok = eval { Plugins::SpotOn::Connect::_fetchTrackMetadata($C, '0yNttAVwMr39qyODHNIkrY', 'track', 1); 1 };
    diag("real _fetchTrackMetadata died: $@") unless $ok;
    my @m = grep { index($_, 'Track metadata updated: ') >= 0 } @Slim::Utils::Log::INFO;
    is(scalar(@m), 1, '101.1-04 D-15: the metadata success path writes one Track metadata updated line');
    is($m[0] // '', 'Track metadata updated: Never Gonna Give You Up - Rick Astley track=0yNttAVwMr39qyODHNIkrY duration=213.573',
        '101.1-04 D-15: the metadata line ends with track=<id> duration=<s>');
}

# 101.1-07 (A2-WR-01): a track the API reports without a duration (duration_ms 0) is written as duration=none, not as an empty field or 0
{
    local $main::INFO_ON = 1;
    no warnings 'redefine';
    local $INC{'Plugins/SpotOn/API/SpClient.pm'} = 1;
    local *Plugins::SpotOn::API::SpClient::TRACK_META_FORMAT = sub { 1 };
    local *Plugins::SpotOn::Plugin::_releaseYear  = sub { '1987' };
    local *Plugins::SpotOn::Plugin::_largestImage = sub { undef };
    local *Plugins::SpotOn::Plugin::_extractTrackIds = sub { () };
    local *Plugins::SpotOn::Plugin::_typeShortForClient = sub { 'ogg' };
    local *Plugins::SpotOn::Plugin::_bitrateLabelForClient = sub { '320' };
    local *Slim::Music::Info::setCurrentTitle = sub { };
    local *MockClient::streamingProgressBar = sub { };
    local *Plugins::SpotOn::API::SpClient::getTrack = sub {
        my ($class, $account, $id, $cb) = @_;
        $cb->({ name => 'No Length', uri => "spotify:track:$id", duration_ms => 0,
                artists => [ { name => 'Rick Astley' } ], album => { name => 'Whenever You Need Somebody', images => [] } });
    };
    local *Plugins::SpotOn::Connect::_fetchTrackMetadata = $REAL_FETCH_META;
    fresh(playing => 1, song => MockSong->new(url => 'spoton://connect-9', info => { live => 1 }));
    $C->pluginData(eventTrackUri => 'spotify:track:0yNttAVwMr39qyODHNIkrY');
    @Slim::Utils::Log::INFO = ();
    my $ok = eval { Plugins::SpotOn::Connect::_fetchTrackMetadata($C, '0yNttAVwMr39qyODHNIkrY', 'track', 1); 1 };
    diag("real _fetchTrackMetadata died: $@") unless $ok;
    my ($m) = grep { index($_, 'Track metadata updated: ') >= 0 } @Slim::Utils::Log::INFO;
    is($m // '', 'Track metadata updated: No Length - Rick Astley track=0yNttAVwMr39qyODHNIkrY duration=none',
        '101.1-07 A2-WR-01: a duration of 0 ms is written as duration=none');
}

# ============================================================
# 5. Verb 'stop'
# ============================================================
{
    fresh(playing => 1, song => MockSong->new(url => 'spoton://connect-9', info => 1));
    $CONNECT->bindConnectClaim($C, 'test');
    ev('stop');
    is_deeply([ cmds() ], ['pause 1'], 'stop (post-grace, claim held, playing): source-marked [pause, 1]');
    is((sent())[0]{source}, $CONNECT_SRC, 'stop: the pause request is source-marked');
    is($C->pluginData('connectSessionPaused'), 1, 'stop: the Spotify-side pause is remembered (GH #158)');
}

# GH #230 fix A: inside the 12 s start grace an app pause is forwarded once LMS
# really plays (strict isPlaying(1)) and the claim is held; while LMS still
# buffers the grace keeps ignoring it (LMS discards a pause in BUFFERING).
{
    fresh(playing => 1, strict => 1, song => MockSong->new(url => 'spoton://connect-9', info => 1));
    $CONNECT->bindConnectClaim($C, 'test');
    $C->pluginData(connectStartTime => Time::HiRes::time());
    ev('stop');
    is_deeply([ cmds() ], ['pause 1'], 'GH230: stop inside the 12s start grace, LMS really playing: source-marked [pause, 1]');
    is($C->pluginData('connectSessionPaused'), 1, 'GH230: ... and the Spotify-side pause is remembered');
}

{
    fresh(playing => 1, strict => 0, song => MockSong->new(url => 'spoton://connect-9', info => 1));
    $CONNECT->bindConnectClaim($C, 'test');
    $C->pluginData(connectStartTime => Time::HiRes::time());
    ev('stop');
    is_deeply([ cmds() ], [], 'GH230: stop inside the 12s start grace, LMS still buffering: ignored');
    is($C->pluginData('connectSessionPaused'), 1, 'GH230: ... but the Spotify-side pause is remembered (D-19)');
}

{
    # 92-06 WR-01: ignored only while LMS is not strictly playing (rewritten from `playing => 1`
    # alone: strict follows `playing`, so the stop now passes the filter and the old cell would pause)
    fresh(playing => 1, strict => 0);
    $CONNECT->bindConnectClaim($C, 'test');
    $C->pluginData(newTrack => 1);
    ev('stop');
    is_deeply([ cmds() ], [], 'stop while newTrack is set and LMS is not strictly playing: ignored (92-06 WR-01)');
}

# 92-06 (GH #230 R3 WR-01/WR-02): an app pause inside the start window reaches LMS
# WR-01: the H7 newTrack filter lets a stop through when LMS strictly plays and this player holds the claim
{
    fresh(playing => 1, strict => 1, song => MockSong->new(url => 'spoton://connect-9', info => 1));
    $CONNECT->bindConnectClaim($C, 'test');
    $C->pluginData(newTrack => 1);
    ev('stop');
    is_deeply([ cmds() ], ['pause 1'], '92-06 WR01-1: newTrack set, LMS strictly playing, claim held: one pause');
    is(((sent())[0] || {})->{source}, $CONNECT_SRC, '92-06 WR01-1: the pause is source-marked');
}
{
    fresh(playing => 1, strict => 1, song => MockSong->new(url => 'spoton://connect-9', info => 1));
    $C->pluginData(newTrack => 1);
    ev('stop');
    is_deeply([ cmds() ], [], '92-06 WR01-3: newTrack set, LMS strictly playing, no claim: ignored');
}
# WR-02: a stop only marked while LMS buffers is followed by one pause when the stream reaches PLAYING
sub wr02_marked {
    fresh(playing => 1, strict => 0, song => MockSong->new(url => 'spoton://connect-9', info => 1));
    $CONNECT->bindConnectClaim($C, 'test');
    $C->pluginData(connectStartTime => Time::HiRes::time() - 3);
    ev('stop');
}
sub newsong_req { return Test::Req->new(client => $C, cmd => ['playlist', 'newsong']); }
{
    wr02_marked();
    is_deeply([ cmds() ], [], '92-06 WR02-1: the stop in the start grace while LMS buffers sends nothing yet');
    is($C->pluginData('connectSessionPaused'), 1, '92-06 WR02-1: ... and marks the session paused');
    $C->{strict} = 1;                         # LMS reaches PLAYING
    Plugins::SpotOn::Connect::_onNewSong(newsong_req());
    is_deeply([ cmds() ], ['pause 1'], '92-06 WR02-1: the newsong of the playing stream sends exactly one pause');
    is(((sent())[0] || {})->{source}, $CONNECT_SRC, '92-06 WR02-1: the follow-up pause is source-marked');
    Plugins::SpotOn::Connect::_onNewSong(newsong_req());
    is_deeply([ cmds() ], ['pause 1'], '92-06 WR02-1: a second newsong does not pause again');
}
{
    wr02_marked();
    ev('resume', 'TRK1', '2.0');
    @Slim::Control::Request::SENT = ();
    $C->{strict} = 1;
    Plugins::SpotOn::Connect::_onNewSong(newsong_req());
    is_deeply([ cmds() ], [], '92-06 WR02-2: a resume before the newsong cancels the follow-up pause');
    # the mark itself is gone, not only hidden behind connectSessionPaused: a later ordinary pause
    # of the session (marks it paused again, no grace involved) must not revive the follow-up
    $C->pluginData(connectSessionPaused => 1);
    Plugins::SpotOn::Connect::_onNewSong(newsong_req());
    is_deeply([ cmds() ], [], '92-06 WR02-2: ... and a later pause mark does not revive it (the resume cleared the one-shot mark)');
}
{
    # an ordinary paused session that changes title: no grace mark, no follow-up
    fresh(playing => 1, strict => 1, song => MockSong->new(url => 'spoton://connect-9', info => 1));
    $CONNECT->bindConnectClaim($C, 'test');
    $C->pluginData(connectSessionPaused => 1);
    Plugins::SpotOn::Connect::_onNewSong(newsong_req());
    is_deeply([ cmds() ], [], '92-06 WR02-3: connectSessionPaused without the grace mark: no follow-up pause');
}

{
    fresh(playing => 1, song => MockSong->new(url => 'spoton://connect-9', info => 1));
    $CONNECT->bindConnectClaim($C, 'test');
    $C->pluginData(connectPrevPower => 0);
    $C->pluginData(connectSessionPaused => 1);
    ev('stop', 'inactive');
    # 79-69 (D-36): the power-off is an opt-in with a 30 s wait; the default sends only the pause
    is_deeply([ cmds() ], ['pause 1'], "stop 'inactive' (session end): the default (setting off) only pauses (GH #151, D-36)");
    is($C->pluginData('connectSessionPaused'), 0, "stop 'inactive': the remembered pause state is dropped");
    is(prev_power($C), undef, "stop 'inactive': the saved power state is consumed");
}

# 79-69 T1 i: the setting on - pause now, power 0 from the timer callback after the wait
{
    fresh(playing => 1, song => MockSong->new(url => 'spoton://connect-9', info => 1));
    $Slim::Utils::Prefs::CLIENT{connectPowerOff} = 1;
    $CONNECT->bindConnectClaim($C, 'test');
    $C->pluginData(connectPrevPower => 0);
    ev('stop', 'inactive');
    is_deeply([ cmds() ], ['pause 1'], "79-69 T1 i: stop 'inactive' with the setting on - pause 1 now, no power 0 yet");
    fire_power_off($C, 29);
    is_deeply([ cmds() ], ['pause 1'], '79-69 T1 i: no power 0 at +29 s');
    fire_power_off($C, 31);
    is_deeply([ cmds() ], ['pause 1', 'power 0'], '79-69 T1 i: power 0 from the timer callback after the wait');
    is(prev_power($C), undef, '79-69 T1 i: the saved power state is consumed after the wait');
}

# 92-06 (GH #151 T6): a lost connection never switches the player off
# `stop inactive <n> lost` is the helper's failed or given-up recovery (92-05): LMS still pauses
# and releases the claim, but no power-off wait is armed and the saved power state is cleared.
sub t6_on_player {
    fresh(playing => 1, song => MockSong->new(url => 'spoton://connect-9', info => 1));
    $Slim::Utils::Prefs::CLIENT{connectPowerOff} = 1;
    $CONNECT->bindConnectClaim($C, 'test');
    $C->pluginData(connectPrevPower => 0);
    @Slim::Utils::Log::INFO = ();
}
sub power_off_timers {
    my $cb = \&Plugins::SpotOn::Connect::_powerOffDue;
    return scalar(grep { $_->[2] == $cb } @Slim::Utils::Timers::TIMERS);
}
{
    local $main::INFO_ON = 1;
    t6_on_player();
    ev('stop', 'inactive', '', 'lost');
    is_deeply([ cmds() ], ['pause 1'], "92-06 T6-1: stop 'inactive' marked lost still pauses");
    is(power_off_timers(), 0, '92-06 T6-1: no power-off wait is armed');
    fire_power_off($C, 31);
    is_deeply([ cmds() ], ['pause 1'], '92-06 T6-1: no power 0 after the wait either');
    is(prev_power($C), undef, '92-06 T6-1: the saved power state is cleared');
    ok(!$CONNECT->isSpotifyConnect($C), '92-06 T6-1: the claim is released');
    ok((grep { /connection to Spotify lost/ } @Slim::Utils::Log::INFO), '92-06 T6-1: one INFO line says the connection was lost and the player stays on');
}
# T6-2: unmarked end is the deliberate device switch: the 30 s wait as before
{
    t6_on_player();
    ev('stop', 'inactive', '');
    is(power_off_timers(), 1, '92-06 T6-2: unmarked stop inactive arms the power-off wait');
    fire_power_off($C, 31);
    is_deeply([ cmds() ], ['pause 1', 'power 0'], '92-06 T6-2: the unmarked end still powers off after the wait (T1 unchanged)');
}
# T6-3: any marker other than exactly `lost` is unmarked
{
    t6_on_player();
    ev('stop', 'inactive', '', 'lostx');
    fire_power_off($C, 31);
    is_deeply([ cmds() ], ['pause 1', 'power 0'], "92-06 T6-3: marker 'lostx' is treated as unmarked");
}
# T6-4: the counter check runs first; a stale counter ignores the marked stop
{
    t6_on_player();
    $C->pluginData(connectSessionCounter => 5);
    ev('stop', 'inactive', '4', 'lost');
    is_deeply([ cmds() ], [], '92-06 T6-4: a lost marker with a stale counter does not pause');
    is(prev_power($C), 0, '92-06 T6-4: ... and keeps the saved power state');
    ok($CONNECT->isSpotifyConnect($C), '92-06 T6-4: ... and keeps the claim');
}
# T6-5: lost without saved state: pause only, nothing to clear
{
    t6_on_player();
    $C->pluginData(connectPrevPower => Plugins::SpotOn::Connect::PREV_POWER_NONE());
    ev('stop', 'inactive', '', 'lost');
    is_deeply([ cmds() ], ['pause 1'], '92-06 T6-5: lost on a player without saved power state pauses only');
    is(power_off_timers(), 0, '92-06 T6-5: ... and arms no wait');
}
# T6-6: the player was on before the session: the leave-on line is at INFO (maintainer promise 2026-11-14)
{
    local $main::INFO_ON = 1;
    t6_on_player();
    $C->pluginData(connectPrevPower => 1);
    ev('stop', 'inactive', '');
    ok((grep { /was on before Connect - leaving on/ } @Slim::Utils::Log::INFO), "92-06 T6-6: 'was on before Connect - leaving on' is logged at INFO");
}

# 92-06 (GH #230 paused transfer): `stop paused-start` and a plain stop on a never-started stream
# send an LMS `stop` (LMS discards `pause 1` while BUFFERING) - only on the player's OWN live
# Connect stream; the app's Play afterwards re-enters through the resume re-entry branch.
{
    package PstController;
    our @ISA = ('MockController');
    sub buffering { return $_[0]{b} // 0; }

    package PstClient;
    our @ISA = ('MockClient');
    sub new {
        my ($class, %a) = @_;
        my $self = MockClient::new($class, %a);
        $self->{ctl} = PstController->new;
        $self->{ctl}{b} = $a{buffering} // 0;
        return $self;
    }
    sub controller { return $_[0]{ctl}; }
}
# $a{claim}: bind the claim; $a{age}: seconds since connectStartTime (default 5: past the 3 s
# _onPause start grace, inside the 12 s Connect start grace)
sub pst_setup {
    my (%a) = @_;
    my $claim = exists $a{claim} ? delete $a{claim} : 1;
    my $age   = exists $a{age}   ? delete $a{age}   : 5;
    my $nt    = delete $a{newTrack};
    fresh(%a);
    $C = PstClient->new(%a);
    $CONNECT->bindConnectClaim($C, 'test') if $claim;
    $Slim::Utils::Prefs::CLIENT{activeAccount} = 'acct1234';
    $C->pluginData(connectStartTime => Time::HiRes::time() - $age);
    $C->pluginData(newTrack => 1) if $nt;
    $C->pluginData(connectSessionCounter => 7);
    return $C;
}
sub own_song { return MockSong->new(url => 'spoton://connect-9', info => { live => 1 }); }
sub never_started_args { return (playing => 1, strict => 0, buffering => 1, song => own_song()); }

{
    # PST-1: paused transfer, LMS never started, own live Connect stream: stop, echo suppressed
    pst_setup(never_started_args(), newTrack => 1);
    ev('stop', 'paused-start');
    is_deeply([ cmds() ], ['stop'], '92-06 PST-1: stop paused-start on a never-started own stream sends an LMS stop');
    is(((sent())[0] || {})->{source}, $CONNECT_SRC, '92-06 PST-1: the stop is source-marked');
    ok(Time::HiRes::time() - ($C->pluginData('connectPauseTs') || 0) < 2, '92-06 PST-1: connectPauseTs is stamped (echo suppression)');
    is($C->pluginData('connectSessionPaused'), 1, '92-06 PST-1: the session is remembered as paused');
    ok($CONNECT->isSpotifyConnect($C), '92-06 PST-1: the claim is kept');
    is($C->pluginData('connectSessionCounter'), 7, '92-06 PST-1: the session counter is kept');
    @Slim::Networking::SimpleAsyncHTTP::POSTS = ();
    Plugins::SpotOn::Connect::_onPause(pause_req('stop', undef));      # the unmarked LMS echo of that stop
    is_deeply([ control_urls() ], [], '92-06 PST-1: the unmarked echo of the LMS stop reaches no daemon (PST-1 echo)');
}
{
    # PST-2: LMS strictly playing: the normal pause path
    pst_setup(playing => 1, strict => 1, buffering => 0, song => own_song(), newTrack => 1);
    ev('stop', 'paused-start');
    is_deeply([ cmds() ], ['pause 1'], '92-06 PST-2: stop paused-start with LMS strictly playing takes the normal pause path');
}
{
    # PST-3: no claim
    pst_setup(never_started_args(), claim => 0, newTrack => 1);
    ev('stop', 'paused-start');
    is_deeply([ cmds() ], [], '92-06 PST-3: stop paused-start without the claim does nothing');
}
{
    # PST-4: a plain app stop after the grace while LMS never started: stop instead of the discarded pause
    pst_setup(never_started_args(), age => 20);
    ev('stop');
    is_deeply([ cmds() ], ['stop'], '92-06 PST-4: plain stop after the grace, LMS never started on its own stream: LMS stop, not pause 1');
    ok(Time::HiRes::time() - ($C->pluginData('connectPauseTs') || 0) < 2, '92-06 PST-4: connectPauseTs is stamped');
}
{
    # PST-5: the app's Play after the stop re-enters through the re-entry branch, never `pause 0`
    pst_setup(never_started_args(), newTrack => 1);
    ev('stop', 'paused-start');
    $C->{playing} = 0; $C->{strict} = 0; $C->{paused} = 0;             # LMS now reads stopped
    @Slim::Control::Request::SENT = ();
    ev('resume', 'TRK9', '0.000');
    my @c = cmds();
    ok((grep { m{^playlist play spoton://connect-\d+$} } @c), '92-06 PST-5: Play on the stopped own entry re-enters via playlist play spoton://connect-<ts>');
    ok(!(grep { $_ eq 'pause 0' } @c), '92-06 PST-5: ... and never sends pause 0 (a playlist jump on a stopped player)');
    is($C->pluginData('newTrack'), 1, '92-06 PST-5: newTrack is set again');
    ok(Time::HiRes::time() - ($C->pluginData('connectStartTime') || 0) < 2, '92-06 PST-5: connectStartTime is fresh');
    is($C->pluginData('connectSessionPaused'), 0, '92-06 PST-5: connectSessionPaused is cleared');
}
{
    # PST-5b: LMS paused (not stopped) on its own entry: the plain pause 0 as today
    pst_setup(playing => 0, strict => 0, paused => 1, buffering => 0, song => own_song());
    ev('resume', 'TRK9', '12.000');
    my @c = cmds();
    ok((grep { $_ eq 'pause 0' } @c), '92-06 PST-5b: a paused LMS keeps the plain pause 0');
    ok(!(grep { m{^playlist play} } @c), '92-06 PST-5b: ... and no playlist play');
}
{
    # PST-6: an unknown _p2 keeps today's plain-stop behaviour
    pst_setup(playing => 1, strict => 1, buffering => 0, song => own_song(), age => 20);
    ev('stop', 'something');
    is_deeply([ cmds() ], ['pause 1'], "92-06 PST-6: an unknown stop marker behaves as a plain stop");
}
{
    # PST-7: a Browse title buffering while the claim is still held is never stopped
    for my $song (MockSong->new(url => 'spoton://track:BRW1', info => undef),
                  MockSong->new(url => 'spoton://connect-9', info => { live => 1 }, streamUrl => 'spoton://track:XYZ')) {
        pst_setup(playing => 1, strict => 0, buffering => 1, song => $song);
        ev('stop', 'paused-start');
        is_deeply([ cmds() ], [], '92-06 PST-7: stop paused-start on a buffering Browse title sends nothing');
        pst_setup(playing => 1, strict => 0, buffering => 1, song => $song, age => 20);
        ev('stop');
        is_deeply([ cmds() ], ['pause 1'], '92-06 PST-7: a plain stop on a buffering Browse title keeps today\'s pause 1, no LMS stop');
    }
}

{
    # PST-8 (92-08 WR-04): paused-start on the own stream while LMS REBUFFERS (buffering() == 2, not the
    # INITIAL buffering of PST-1): LMS would discard `pause 1`, so the stop is an LMS stop, the pause is
    # remembered, the echo is suppressed - the signal is not dropped as "not on its own Connect stream"
    pst_setup(playing => 1, strict => 0, buffering => 2, song => own_song());
    ev('stop', 'paused-start');
    is_deeply([ cmds() ], ['stop'], '92-08 PST-8: stop paused-start while LMS rebuffers on its own stream sends an LMS stop');
    is(((sent())[0] || {})->{source}, $CONNECT_SRC, '92-08 PST-8: the stop is source-marked');
    ok(Time::HiRes::time() - ($C->pluginData('connectPauseTs') || 0) < 2, '92-08 PST-8: connectPauseTs is stamped (echo suppression)');
    is($C->pluginData('connectSessionPaused'), 1, '92-08 PST-8: the session is remembered as paused');
    ok($CONNECT->isSpotifyConnect($C), '92-08 PST-8: the claim is kept');
    is($C->pluginData('connectSessionCounter'), 7, '92-08 PST-8: the session counter is kept');
    @Slim::Networking::SimpleAsyncHTTP::POSTS = ();
    Plugins::SpotOn::Connect::_onPause(pause_req('stop', undef));
    is_deeply([ control_urls() ], [], '92-08 PST-8: the unmarked echo of the LMS stop reaches no daemon');
}
{
    # PST-9 (92-08 WR-04): LMS already PAUSED on its own stream: nothing to send, the pause is remembered
    pst_setup(playing => 0, strict => 0, paused => 1, buffering => 0, song => own_song());
    ev('stop', 'paused-start');
    is_deeply([ cmds() ], [], '92-08 PST-9: stop paused-start with LMS already paused on its own stream sends nothing');
    is($C->pluginData('connectSessionPaused'), 1, '92-08 PST-9: ... and remembers the session as paused');

    # PST-10: LMS STOPPED on its own entry
    pst_setup(playing => 0, strict => 0, paused => 0, buffering => 0, song => own_song());
    ev('stop', 'paused-start');
    is_deeply([ cmds() ], [], '92-08 PST-10: stop paused-start with LMS stopped on its own entry sends nothing');
    is($C->pluginData('connectSessionPaused'), 1, '92-08 PST-10: ... and remembers the session as paused');
}
{
    # PST-11: a Browse title that rebuffers while the claim is held is still left alone, nothing is remembered
    for my $song (MockSong->new(url => 'spoton://track:BRW1', info => undef),
                  MockSong->new(url => 'spoton://connect-9', info => { live => 1 }, streamUrl => 'spoton://track:XYZ')) {
        pst_setup(playing => 1, strict => 0, buffering => 2, song => $song);
        ev('stop', 'paused-start');
        is_deeply([ cmds() ], [], '92-08 PST-11: stop paused-start on a rebuffering Browse title sends nothing');
        ok(!$C->pluginData('connectSessionPaused'), '92-08 PST-11: ... and records no pause');
    }
}

# ============================================================
# 6. Verb 'volume'
# ============================================================
{
    fresh();
    $Plugins::SpotOn::Unified::DaemonManager::UPTIME = 10;
    ev('volume', '33');    # the volume value travels in _p2
    is_deeply([ cmds() ], ['mixer volume 33'], 'volume: a binary-reported change becomes [mixer, volume, N]');
    is((sent())[0]{source}, $CONNECT_SRC, 'volume: the mixer request is source-marked (no echo back, T-05-13)');

    fresh();
    $Plugins::SpotOn::Unified::DaemonManager::UPTIME = 1;
    ev('volume', '33');
    is_deeply([ cmds() ], [], 'volume within VOLUME_GRACE_PERIOD of the daemon start: ignored (CON-11)');

    fresh();
    $Plugins::SpotOn::Unified::DaemonManager::UPTIME = 10;
    ev('volume', '33', undef, undef, source => $CONNECT_SRC);
    is_deeply([ cmds() ], [], 'volume from a source-marked request: ignored');
}

# ============================================================
# 7. Verb 'seek'
# ============================================================
{
    my $song = MockSong->new(url => 'spoton://connect-9', info => 1);
    fresh(playing => 1, elapsed => 3, song => $song);
    $CONNECT->bindConnectClaim($C, 'test');
    ev('seek', '30.5');
    is($song->startOffset, 27.5, 'seek: startOffset = position - elapsed, never a [time, N] (CON-13)');
    is_deeply([ cmds() ], [], 'seek: no LMS request is issued');
    is_deeply($Slim::Control::Request::NOTIFIED[-1][1], ['newmetadata'], 'seek: clients are nudged with newmetadata');
}

{
    my $song = MockSong->new(url => 'spoton://connect-9', info => 1);
    fresh(playing => 1, elapsed => 3, song => $song);
    $C->pluginData(pendingConnect => 1);
    ev('seek', '30.5');
    is($C->pluginData('progress'), '30.5', 'seek before playlist play: stored as progress (CON-17)');
    is($C->pluginData('pendingConnect'), 0, 'seek before playlist play: pendingConnect is cleared');
    is($song->startOffset, undef, 'seek before playlist play: the song is untouched');
}

{
    my $song = MockSong->new(url => 'spoton://track:BRW', info => undef);
    fresh(playing => 1, elapsed => 3, song => $song);
    ev('seek', '30.5');
    is($song->startOffset, undef, 'seek for a non-Connect player: dropped (connect-guard)');
}

# ============================================================
# 8. Unknown verb: ignored, never dies
# ============================================================
{
    fresh(playing => 1);
    $CONNECT->bindConnectClaim($C, 'test');
    my $died = !eval { ev('frobnicate', 'x'); 1 };
    ok(!$died, 'an unknown verb does not die');
    is_deeply([ cmds() ], [], 'an unknown verb issues no LMS request');
    is(scalar(posts()), 0, 'an unknown verb posts no control command');
}

# ============================================================
# 9. The five /control/* endpoints (_sendControlCommand)
# ============================================================
sub connect_player {
    fresh(playing => 1, song => MockSong->new(url => 'spoton://connect-9', info => { live => 1 }));
    $CONNECT->bindConnectClaim($C, 'test');
    $Slim::Utils::Prefs::CLIENT{activeAccount} = 'acct1234';
}

sub pause_req {
    my ($cmd, $newvalue, %extra) = @_;
    return Test::Req->new(client => $C, cmd => ['playlist', $cmd],
                          params => { _newvalue => $newvalue }, %extra);
}

sub jump_req {
    my ($index, %extra) = @_;
    return Test::Req->new(client => $C, cmd => ['playlist', 'jump'], params => { _index => $index }, %extra);
}

sub one_post {
    my ($label, $endpoint, $body) = @_;
    my @p = posts();
    is(scalar(@p), 1, "$label: exactly one control POST");
    return unless @p;
    is($p[0]{url}, "http://127.0.0.1:4242$endpoint", "$label: POST goes to http://127.0.0.1:<port>$endpoint");
    is_deeply($p[0]{rest}, ['Content-Type', 'application/json', $body], "$label: JSON content type and body $body");
    is_deeply($p[0]{opts}, { timeout => 5 }, "$label: 5s timeout");
    return $p[0];
}

{
    connect_player();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    my $p = one_post('pause', '/control/pause', '{}');
}

{
    connect_player();
    Plugins::SpotOn::Connect::_onPause(pause_req('stop', undef));
    one_post('stop', '/control/pause', '{}');
}

{
    connect_player();
    $C->pluginData(connectSessionPaused => 1);
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    one_post('unpause', '/control/play', '{}');
    is($C->pluginData('connectSessionPaused'), 0, 'unpause: connectSessionPaused is cleared before the POST (GH #158)');
}

{
    connect_player();
    Plugins::SpotOn::Connect::_bufferedSetVolume($C, 55.7);
    one_post('volume', '/control/volume', '{"volume":55}');
}

{
    connect_player();
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('+1'));
    one_post('jump +1', '/control/next', '{}');
    ok(Time::HiRes::time() - $C->pluginData('connectPauseTs') < 2, 'jump +1: connectPauseTs is stamped (suppresses the echoed stop)');
}

{
    connect_player();
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('-1'));
    one_post('jump -1', '/control/prev', '{}');
}

{
    connect_player();
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('+0'));
    one_post('jump +0', '/control/prev', '{}');
}


# ------------------------------------------------------------
# GH #219: LMS Next (`playlist jump +1`) while a LIVE Connect session is
# paused. LMS' own Skip leaves PAUSED by itself (StreamingController
# _Skip/_StopGetNext: _Stop, clone of the repeating connect song, new
# stream -> BUFFERING, mode play) and LMS discards every pause while
# BUFFERING (state table row Pause = _NoOp). The Spotify session has to
# follow: after skip_next, resume it (mirror of the GH #158 unpause).
# LmsModel models only the LMS rows these cells need (Pause, Resume,
# Skip); Connect.pm and Backend::Librespot are the REAL modules.
# ------------------------------------------------------------
{
    package LmsModel;
    sub new {
        my ($c, %a) = @_;
        return bless { ps => 'PLAYING', ss => 'STREAMING', notif => [], song => $a{song} }, $c;
    }
    sub isStopped   { $_[0]{ps} eq 'STOPPED' && $_[0]{ss} eq 'IDLE' }
    sub isPaused    { $_[0]{ps} eq 'PAUSED' }
    sub isPlaying   { my ($s, $really) = @_; return $really ? ($s->{ps} eq 'PLAYING' ? 1 : 0) : ((!$s->isStopped && !$s->isPaused) ? 1 : 0); }
    sub buffering   { my $s = shift; return ($s->{ps} eq 'BUFFERING' || $s->{ps} eq 'WAITING_TO_SYNC') ? 1 : 0; }
    sub isStreaming { $_[0]{ss} eq 'STREAMING' }
    sub isStreamout { $_[0]{ss} eq 'STREAMOUT' }
    sub streamingSong { undef }
    sub playingSong   { $_[0]{song} }
    sub jumpToTime    { }
    sub playingSongDuration { undef }
    sub playingSongElapsed  { 0 }
    # row Pause: PLAYING -> _Pause (notifies `playlist pause 1`), BUFFERING -> _NoOp, PAUSED -> _Resume
    sub pause {
        my $s = shift;
        if    ($s->{ps} eq 'PLAYING') { $s->{ps} = 'PAUSED'; push @{ $s->{notif} }, ['playlist', 'pause', 1]; }
        elsif ($s->{ps} eq 'PAUSED')  { $s->{ps} = 'PLAYING'; push @{ $s->{notif} }, ['playlist', 'pause', 0]; }
    }
    sub resume {
        my $s = shift;
        if ($s->{ps} eq 'PAUSED') { $s->{ps} = 'PLAYING'; push @{ $s->{notif} }, ['playlist', 'pause', 0]; }
    }
    # row Skip -> _Skip/_StopGetNext: _Stop (`playlist stop` unless neither playing nor paused),
    # _getNextTrack -> _Stream: BUFFERING/STREAMING with the cloned song
    sub skip {
        my ($s, $newSong) = @_;
        push @{ $s->{notif} }, ['playlist', 'stop'] if $s->isPlaying || $s->isPaused;
        $s->{ps} = 'BUFFERING'; $s->{ss} = 'STREAMING'; $s->{song} = $newSong;
    }
    sub stop { my $s = shift; $s->{ps} = 'STOPPED'; $s->{ss} = 'IDLE'; }
    # 96.3 (GH #247) row Jump(time N) x PAUSED: StreamingController _JumpPaused closes the stream
    # (_pauseStreaming) and stores the resume time; the player stays PAUSED with the stream gone
    # (PAUSED-IDLE) and no notification is queued. Only from PAUSED.
    sub seekWhilePaused {
        my $s = shift;
        return unless $s->{ps} eq 'PAUSED';
        $s->{ss} = 'IDLE';
    }
    # 96.3 (GH #247) row Resume x PAUSED-IDLE -> _JumpOrResume -> _JumpToTime(restartIfNoSeek): librespot's
    # getSeekData is undef, so _Stop(..., 'suppressNotification') + _Stream open the title again: BUFFERING
    # (or PLAYING when the player reports no track start, flag $noTrackStart), stream STREAMING, one
    # `playlist open` notification and never a pause notification. Only from PAUSED with the stream gone.
    sub resumeAfterSeek {
        my ($s, $noTrackStart) = @_;
        return unless $s->{ps} eq 'PAUSED' && $s->{ss} eq 'IDLE';
        $s->{ps} = $noTrackStart ? 'PLAYING' : 'BUFFERING';
        $s->{ss} = 'STREAMING';
        push @{ $s->{notif} }, ['playlist', 'open', $s->{song}->url];
    }
    # 96.4 (D-03, GH #247 family) row Play x PAUSED-IDLE with the resume time 0 (a relative seek that clamped
    # to 0:00): _JumpOrResume -> _JumpToTime(0) asks the protocol handler canDoAction('rew') (the callback $ask)
    # BEFORE it restarts. Refused: it returns, LMS stays PAUSED with the stream gone and queues nothing.
    # Allowed: _Stop(suppressNotification) + _Stream open the title again, as resumeAfterSeek. Only from
    # PAUSED with the stream gone.
    sub resumeAfterSeekToZero {
        my ($s, $ask) = @_;
        return unless $s->{ps} eq 'PAUSED' && $s->{ss} eq 'IDLE';
        return unless $ask->();
        $s->{ps} = 'BUFFERING';
        $s->{ss} = 'STREAMING';
        push @{ $s->{notif} }, ['playlist', 'open', $s->{song}->url];
    }
    # 96.3 (GH #247) row Play x STOPPED: _Stream opens the title: BUFFERING, STREAMING, `playlist open`.
    sub playFromStopped {
        my $s = shift;
        return unless $s->{ps} eq 'STOPPED';
        $s->{ps} = 'BUFFERING'; $s->{ss} = 'STREAMING';
        push @{ $s->{notif} }, ['playlist', 'open', $s->{song}->url];
    }

    package ModelClient;
    our @ISA = ('MockClient');
    sub new {
        my ($class, %a) = @_;
        my $self = MockClient::new($class, %a);
        $self->{lms} = $a{lms};
        return $self;
    }
    sub isPlaying   { my $s = shift; return $s->{lms}->isPlaying(@_); }
    sub isPaused    { return $_[0]{lms}->isPaused ? 1 : 0; }
    sub isStopped   { return $_[0]{lms}->isStopped ? 1 : 0; }
    sub playingSong { return $_[0]{lms}{song}; }
    sub controller  { return $_[0]{lms}; }
}

my $LMS;
my $gh219_applied = 0;
sub gh219_setup {
    my $url  = 'spoton://connect-1794684238324';
    $LMS = LmsModel->new(song => MockSong->new(url => $url, info => { live => 1 }));
    fresh();
    $C = ModelClient->new(lms => $LMS);
    $C->{playing} = 1;
    $CONNECT->bindConnectClaim($C, 'test');
    $Slim::Utils::Prefs::CLIENT{activeAccount} = 'acct1234';
    # _fetchTrackMetadata caches spotifyUri for every live Connect track (reads as "dead history")
    $Slim::Utils::Cache::STORE{ 'spoton_meta_' . md5_hex($url) } = { spotifyUri => 'spotify:track:0tk8p69r1Ed2OuqiXxHdAQ', duration => 112 };
    $C->pluginData(connectStartTime => 1);     # session started long ago: grace expired
    $gh219_applied = 0;
    return;
}
# apply the source-marked requests Connect.pm sent to LMS, once each
sub gh219_apply_sent {
    my @s = sent();
    for my $i ($gh219_applied .. $#s) {
        my $line = join(' ', @{ $s[$i]{args} });
        if    ($line eq 'pause 1') { $LMS->pause; }
        elsif ($line eq 'pause 0') { $LMS->resume; }
        elsif ($line eq 'stop')    { $LMS->stop; }
    }
    $gh219_applied = scalar(@s);
}
# deliver the notifications LMS queued, in order
sub gh219_deliver {
    while (my $n = shift @{ $LMS->{notif} }) {
        my (undef, $what, $val) = @$n;
        if    ($what eq 'pause') { Plugins::SpotOn::Connect::_onPause(pause_req('pause', $val)); }
        elsif ($what eq 'stop')  { Plugins::SpotOn::Connect::_onPause(pause_req('stop', undef)); }
    }
}
sub gh219_material_pause { $LMS->pause; gh219_deliver(); }
sub gh219_material_next {
    # clonePlaylistSong shares _pluginData with the old song (Song.pm:50, 172-174)
    $LMS->skip(MockSong->new(url => 'spoton://connect-1794684238324', info => $LMS->{song}{info}));
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('+1'));   # the jump notification is queued first
    gh219_deliver();                                              # then `playlist stop` from _Stop
}
sub gh219_reset_wire {
    @Slim::Networking::SimpleAsyncHTTP::POSTS = ();
    @Slim::Control::Request::SENT = ();
    $gh219_applied = 0;
}
sub gh219_post_urls { return map { $_->{url} =~ s{^http://127\.0\.0\.1:4242}{}r } posts(); }

# 96.3 (GH #247) helpers.
# the LMS `play`/`pause` command as the handler sees it (cmd [verb], _newvalue when given)
sub gh247_req {
    my ($verb, $value, %extra) = @_;
    return Test::Req->new(client => $C, cmd => [$verb], params => (defined $value ? { _newvalue => $value } : {}), %extra);
}
# the real delivery order (Request.pm:1873-1878): the command's own notification first (the handler
# sees the post-command state), then what the command queued (`playlist pause 0` ...). The handler
# is called unconditionally: a renamed or removed handler must fail every cell, not pass the "posts nothing" ones.
sub gh247_play {
    my ($req, $transition, @arg) = @_;
    $LMS->$transition(@arg) if $transition ne 'none';
    Plugins::SpotOn::Connect::_onLmsPlay($req);
    gh219_deliver();
}
# pause is in effect, then a seek while paused: LMS _JumpPaused, then the debounced /control/seek fires
sub gh247_paused_seek {
    my ($secs) = @_;
    $LMS->seekWhilePaused;
    Plugins::SpotOn::Connect::_onSeek(seek_req($secs));
    my ($tm) = reverse grep { $_->[2] == \&Plugins::SpotOn::Connect::_forwardLibrespotSeek } @Slim::Utils::Timers::SET;
    $tm->[2]->($tm->[0], $tm->[3]) if $tm;
    return;
}
sub gh247_info_hits {
    my $id = $C->id;
    return scalar grep { index($_, 'forwarding play to daemon (GH #247, ') >= 0 && index($_, $id) >= 0 } @Slim::Utils::Log::INFO;
}
# 96.4 D-01: the stale forward (session left this player) writes its own INFO line, never the GH #247 one
sub gh247_stale_hits {
    my $id = $C->id;
    return scalar grep { index($_, 'sending play to daemon for eject and pull-back (GH #159/#247 stale, ') >= 0 && index($_, $id) >= 0 } @Slim::Utils::Log::INFO;
}

# GH219-C1: LMS paused (daemon echo seen), then Next in LMS
gh219_setup();
gh219_material_pause();
ev('stop');
gh219_apply_sent();
gh219_reset_wire();
gh219_material_next();
gh219_apply_sent();
is_deeply([ gh219_post_urls() ], ['/control/next', '/control/play'],
    'GH219-C1: Next in LMS while the session is paused: /control/next then /control/play');
is($C->pluginData('connectSessionPaused'), 0, 'GH219-C1: the remembered pause state is cleared (GH #158 mirror)');
is($CONNECT->isSpotifyConnect($C), 1, 'GH219-C1: the claim is still held');

# GH219-C2: the daemon change that follows sends nothing
gh219_reset_wire();
ev('change', 'NEWTRK', 'OLDTRK');
gh219_apply_sent();
is_deeply([ cmds() ], [], 'GH219-C2: the change after the resumed skip issues no LMS request');
is(scalar(gh219_post_urls()), 0, 'GH219-C2: ... and no POST');

# GH219-C3: Next in the Spotify app while paused (GH #158/#201 B): unchanged
gh219_setup();
gh219_material_pause();
ev('stop');
gh219_apply_sent();
gh219_reset_wire();
ev('change', 'NEWTRK', 'OLDTRK');
gh219_apply_sent();
is_deeply([ cmds() ], [], 'GH219-C3: app Next while paused: no LMS request');
is(scalar(gh219_post_urls()), 0, 'GH219-C3: ... no POST');
is($LMS->{ps}, 'PAUSED', 'GH219-C3: LMS stays PAUSED with the new title');
is($C->pluginData('connectSessionPaused'), 1, 'GH219-C3: the pause state is kept');

# GH219-C4: Next while playing: /control/next only
gh219_setup();
gh219_reset_wire();
gh219_material_next();
gh219_apply_sent();
is_deeply([ gh219_post_urls() ], ['/control/next'], 'GH219-C4: Next while playing: /control/next only, no /control/play');

# GH219-C5: Previous while paused stays paused (decision for #219: no change). LMS `jump -1` / `jump +0`
# on the one-entry connect playlist is jumpToTime(0) -> _JumpPaused, and ProtocolHandler::canDoAction('rew')
# vetoes the restart while the claim is held, so LMS does not leave PAUSED and the session must not resume.
gh219_setup();
gh219_material_pause();
ev('stop');
gh219_apply_sent();
gh219_reset_wire();
Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('-1'));
is_deeply([ gh219_post_urls() ], ['/control/prev'], 'GH219-C5: Previous (jump -1) while paused: /control/prev only, no /control/play');
is($C->pluginData('connectSessionPaused'), 1, 'GH219-C5: jump -1 keeps the pause state');
gh219_reset_wire();
Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('+0'));
is_deeply([ gh219_post_urls() ], ['/control/prev'], 'GH219-C5: Previous (jump +0) while paused: /control/prev only, no /control/play');
is($C->pluginData('connectSessionPaused'), 1, 'GH219-C5: jump +0 keeps the pause state');

# GH219-C6: GH #159 pass-through (claim gone, live connect stream): Next never sends /control/play
gh219_setup();
gh219_material_pause();
ev('stop');
gh219_apply_sent();
$C->pluginData(connectSessionPaused => 1);
$CONNECT->releaseConnectClaim($C, 'inactive');
gh219_reset_wire();
Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('+1'));
is_deeply([ gh219_post_urls() ], ['/control/next'], 'GH219-C6: GH #159 pass-through (no claim): /control/next only, no /control/play');

# GH219-C7: Next before the daemon's stop echo reached Perl
gh219_setup();
gh219_material_pause();
is($C->pluginData('connectSessionPaused'), 1, 'GH219-C7: an LMS pause marks the session paused at once');
gh219_apply_sent();
gh219_reset_wire();
gh219_material_next();
gh219_apply_sent();
is_deeply([ gh219_post_urls() ], ['/control/next', '/control/play'],
    'GH219-C7: Next inside the echo window (pause forwarded, daemon stop not yet seen) resumes too');

# GH219-C8: Play in LMS after Pause (GH #158): unchanged
gh219_setup();
gh219_material_pause();
ev('stop');
gh219_apply_sent();
gh219_reset_wire();
$LMS->resume;
gh219_deliver();
is_deeply([ gh219_post_urls() ], ['/control/play'], 'GH219-C8: Play in LMS after Pause: /control/play only');
is($C->pluginData('connectSessionPaused'), 0, 'GH219-C8: the pause state is cleared by the unpause');

# GH219-C9: an LMS `playlist stop` (not a pause) on a claim-held live session must NOT mark
# the session paused (pins the `!$isStop` guard of the early pause marking in _onPause)
gh219_setup();
gh219_reset_wire();
Plugins::SpotOn::Connect::_onPause(pause_req('stop', undef));
is_deeply([ gh219_post_urls() ], ['/control/pause'], 'GH219-C9: LMS stop on a live claim-held session is forwarded as /control/pause (the path under test was reached)');
ok(!$C->pluginData('connectSessionPaused'), 'GH219-C9: LMS stop does NOT mark the session paused (!$isStop guard)');

# 88-10 (D-19, #219 residual IN-03): an app pause INSIDE the start grace is still a pause of the
# Spotify session. Only the echo forwarding to LMS stays suppressed (the daemon's Stopped between
# TrackChanged and Playing is spurious at that moment); the session is remembered as paused so that
# a later Next in LMS follows it (/control/next, then /control/play).
# GH219-C10: the app stop arrives 3 s after the start
gh219_setup();
$C->pluginData(connectStartTime => Time::HiRes::time() - 3);   # inside CONNECT_START_GRACE (12 s)
$LMS->{ps} = 'BUFFERING';   # GH #230 fix A: the echo suppression holds only while LMS still buffers
gh219_reset_wire();
ev('stop');
gh219_apply_sent();
is($C->pluginData('connectSessionPaused'), 1, 'GH219-C10: an app stop inside the start grace marks the session paused');
is_deeply([ cmds() ], [], 'GH219-C10: ... and forwards no pause to LMS (the echo suppression stays)');
is(scalar(gh219_post_urls()), 0, 'GH219-C10: ... and posts nothing to the daemon');

# GH219-C11: Next in LMS after that remembered pause
gh219_reset_wire();
gh219_material_next();
gh219_apply_sent();
is_deeply([ gh219_post_urls() ], ['/control/next', '/control/play'],
    'GH219-C11: Next in LMS after an app pause inside the start grace: /control/next then /control/play');

# ------------------------------------------------------------
# 96.3 (GH #247): Play in LMS after a seek while the session is paused. Path B: pause -> `time N`
# (stream closed, PAUSED-IDLE) -> play re-opens the title with no unpause notification, so the daemon
# stays paused and LMS shows 0:00. Path A (plain pause -> play, `_Resume`) already reaches the daemon
# through _onPause and must stay exactly once, in the real delivery order (command first).
# ------------------------------------------------------------
# GH247-B1: pause, daemon stop echo, seek while paused (timer fired), then LMS `play`
{
    local $main::INFO_ON = 1;
    gh219_setup();
    gh219_material_pause();
    ev('stop');
    gh219_apply_sent();
    is($C->pluginData('connectSessionPaused'), 1, 'GH247-B1 precondition: the session is paused');
    gh247_paused_seek(60);
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    gh247_play(gh247_req('play'), 'resumeAfterSeek');
    is_deeply([ gh219_post_urls() ], ['/control/play'], 'GH247-B1: play after a paused seek posts exactly /control/play');
    is_deeply([ map { $C->pluginData($_) // 0 } qw(connectSessionPaused connectFollowUpPause connectPausedSeek) ], [0, 0, 0],
        'GH247-B1: the three marks (session paused, follow-up pause, paused seek) are cleared');
    is(gh247_info_hits(), 1, 'GH247-B1: exactly one forwarding INFO line with the player id');
}

# GH247-A1: plain pause -> play, real order (play command delivered before `playlist pause 0`)
{
    local $main::INFO_ON = 1;
    gh219_setup();
    gh219_material_pause();
    ev('stop');
    gh219_apply_sent();
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    gh247_play(gh247_req('play'), 'resume');
    is_deeply([ gh219_post_urls() ], ['/control/play'], 'GH247-A1: plain pause -> play posts /control/play exactly once');
    is(gh247_info_hits(), 0, 'GH247-A1: ... and writes no GH #247 INFO line');
}

# the paused-seek start state of the cells below: paused (daemon echo seen), then `time 60` while paused
sub gh247_after_paused_seek {
    gh219_setup();
    gh219_material_pause();
    ev('stop');
    gh219_apply_sent();
    gh247_paused_seek(60);
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
}

# GH247-B2: `pause 0` (explicit unpause) after the paused seek
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    gh247_play(gh247_req('pause', 0), 'resumeAfterSeek');
    is_deeply([ gh219_post_urls() ], ['/control/play'], 'GH247-B2: pause 0 after a paused seek posts exactly /control/play');
}

# GH247-B3: the pause toggle (no value) after the paused seek
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    gh247_play(gh247_req('pause'), 'resumeAfterSeek');
    is_deeply([ gh219_post_urls() ], ['/control/play'], 'GH247-B3: pause toggle after a paused seek posts exactly /control/play');
}

# GH247-A2: `pause 1` after the paused seek: LMS stays PAUSED, no play (mutant M3: without the state gate)
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    gh247_play(gh247_req('pause', 1), 'none');
    is_deeply([ gh219_post_urls() ], [], 'GH247-A2: pause 1 after a paused seek posts nothing');
    is($C->pluginData('connectPausedSeek'), 1, 'GH247-A2: ... and the paused-seek mark is untouched');
}

# GH247-A3: SpotOn's own requests (source marks) never forward a play
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    $LMS->resumeAfterSeek;     # the state in which an unmarked pause 0 would forward (BUFFERING, mark 1)
    gh247_play(gh247_req('pause', 0, source => 'Plugins::SpotOn::Connect'), 'none');
    is_deeply([ gh219_post_urls() ], [], 'GH247-A3: a pause 0 sourced by Plugins::SpotOn::Connect posts nothing');
    gh247_play(gh247_req('pause', 0, source => 'spoton-browse-forward'), 'none');
    is_deeply([ gh219_post_urls() ], [], 'GH247-A3: a pause 0 sourced spoton-browse-forward posts nothing');
}

# GH247-A6: paused session, no seek, LMS stopped, play from STOPPED (mutant M2: without the mark gate)
{
    local $main::INFO_ON = 1;
    gh219_setup();
    gh219_material_pause();
    ev('stop');
    gh219_apply_sent();
    $LMS->stop;
    is($C->pluginData('connectSessionPaused'), 1, 'GH247-A6 precondition: the session still reads paused');
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    gh247_play(gh247_req('play'), 'playFromStopped');
    is_deeply([ gh219_post_urls() ], [], 'GH247-A6: play from STOPPED with a paused session posts nothing');
    is(gh247_info_hits(), 0, 'GH247-A6: ... and writes no GH #247 INFO line');
}

# GH247-A7: pause -> seek -> stop -> play: the stop ends the mark (mutant M4: without the stop clear)
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    is($C->pluginData('connectPausedSeek'), 1, 'GH247-A7 precondition: the paused seek set the mark');
    $LMS->stop;
    Plugins::SpotOn::Connect::_onPause(pause_req('stop', undef));   # the `playlist stop` LMS's _Stop emits from PAUSED
    is($C->pluginData('connectPausedSeek'), 0, 'GH247-A7: the stop clears the paused-seek mark');
    is($C->pluginData('connectSessionPaused'), 1, 'GH247-A7: ... while the session still reads paused');
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    gh247_play(gh247_req('play'), 'playFromStopped');
    is_deeply([ gh219_post_urls() ], [], 'GH247-A7: play from STOPPED after pause -> seek -> stop posts nothing');
    is(gh247_info_hits(), 0, 'GH247-A7: ... and writes no GH #247 INFO line');
}

# GH247-S1: a role without the Connect claim gate (Soloist) forwards nothing
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    $C->pluginData(connectSessionPaused => 1);
    $C->pluginData(connectPausedSeek => 1);
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Unified::DaemonManager::backendFor = sub { NoTransferRole->new };
        local *Plugins::SpotOn::Unified::DaemonManager::backendClass = sub { 'NoTransferRole' };
        gh247_play(gh247_req('play'), 'resumeAfterSeek');
    }
    is_deeply([ gh219_post_urls() ], [], 'GH247-S1: a role without connectClaimGate posts nothing');
}

# ------------------------------------------------------------
# 101-04 (GH #250, D-06): the player's own live Connect entry without metadata. After an app pause LMS
# re-fetched the entry (_StopGetNext -> _getNextTrack -> Slim::Player::Song->new): the new Song carries no
# `info` pluginData, the URL has a cached spotifyUri, so the `info` heuristic read it as a dead history entry.
# _onPause's D-16 block then released the claim and the resume handler dropped the app's Play. The own live
# entry (url eq lastConnectPlayUrl, claim held, not a per-track URL) keeps both; a genuine history entry
# (another URL with a cached spotifyUri) is still dropped (the guard stays).
# ------------------------------------------------------------
my $GH250_URL = 'spoton://connect-1794684238324';
sub gh250_setup {
    gh219_setup();
    $Slim::Utils::Cache::STORE{ 'spoton_connect_last_' . $C->id } = $GH250_URL;   # _rememberConnectPlayUrl
    return;
}
# LMS re-creates the entry: a fresh Song without `info` (StreamingController.pm _getNextTrack)
sub gh250_refetch { my (%a) = @_; $LMS->{song} = MockSong->new(url => $GH250_URL, info => undef, %a); return; }
sub gh250_lit_hits {
    my ($lit) = @_;
    my $id = $C->id;
    return scalar grep { index($_, $lit) >= 0 && index($_, $id) >= 0 } @Slim::Utils::Log::INFO;
}
# the predicate through can(): at RED the sub is absent and the cells fail on their assertion (-1), not on a die
sub gh250_own { my $f = Plugins::SpotOn::Connect->can('_isOwnLiveConnectEntry'); return $f ? $f->($C) : -1; }
sub gh250_info_has { my ($lit) = @_; return scalar grep { index($_, $lit) >= 0 } @Slim::Utils::Log::INFO, @Slim::Utils::Log::WARN; }   # 98-08: INFO or WARN (the spurious resume line is WARN)
# LMS's playmode as Slim::Player::Source reports it (the D-16 block reads it)
sub gh250_playmode { my ($c) = @_; return $c->isStopped ? 'stop' : $c->isPaused ? 'pause' : 'play'; }
# the #250 state: app pause (source-marked pause 1 applied, its echo delivered), then the re-fetch
sub gh250_paused_refetched {
    gh250_setup();
    ev('stop');            # "Spotify told us to pause": connectPauseTs stamped, source-marked pause 1
    gh219_apply_sent();
    gh219_deliver();       # the echo of that pause, still on the old song with `info`
    gh250_refetch();
    return;
}

# GH250-1: the `playlist stop` of the re-fetch inside the echo window keeps the claim
{
    local $main::INFO_ON = 1;
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    gh250_paused_refetched();
    @Slim::Utils::Log::INFO = ();
    Plugins::SpotOn::Connect::_onPause(pause_req('stop', undef));
    ok($CONNECT->isSpotifyConnect($C), 'GH250-1: the stop of the re-fetched own entry keeps the Connect claim');
    is(gh250_lit_hits('Connect claim kept: own live Connect entry without metadata ('), 1,
        'GH250-1: ... with one claim-kept INFO line naming the player');
    is(gh250_info_has('D-16: stale Connect claim on'), 0, 'GH250-1: ... and no D-16 stale-claim line');
}

# GH250-2: the app's Play on that entry is not dropped (LMS paused: plain pause 0; LMS stopped: the GH #230 re-entry)
{
    local $main::INFO_ON = 1;
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    gh250_paused_refetched();
    Plugins::SpotOn::Connect::_onPause(pause_req('stop', undef));
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = (); @Slim::Utils::Log::WARN = ();
    ev('resume', 'TRK250', '12.000');
    my @c = cmds();
    is(gh250_info_has('Dropping spurious resume'), 0, 'GH250-2: the resume on the own entry without metadata is not dropped');
    is(gh250_lit_hits('resume on own live Connect entry without metadata - not dropped ('), 1,
        'GH250-2: ... with one not-dropped INFO line naming the player');
    is_deeply(\@c, ['pause 0'], 'GH250-2: ... LMS paused gets the plain pause 0, no playlist play');

    gh250_paused_refetched();
    Plugins::SpotOn::Connect::_onPause(pause_req('stop', undef));
    $LMS->stop;
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = (); @Slim::Utils::Log::WARN = ();
    ev('resume', 'TRK250', '12.000');
    @c = cmds();
    is(gh250_info_has('Dropping spurious resume'), 0, 'GH250-2: LMS stopped on the own entry: the resume is not dropped either');
    ok((grep { m{^playlist play spoton://connect-\d+$} } @c), 'GH250-2: ... it re-enters via playlist play (GH #230 stopped own entry)');
}

# GH250-3 (D-06: the guard stays): another connect URL with a cached spotifyUri, not lastConnectPlayUrl
{
    local $main::INFO_ON = 1;
    gh250_setup();
    my $old = 'spoton://connect-77';
    $Slim::Utils::Cache::STORE{ 'spoton_meta_' . md5_hex($old) } = { spotifyUri => 'spotify:track:OLD' };
    $LMS->{song} = MockSong->new(url => $old, info => undef);
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = (); @Slim::Utils::Log::WARN = ();
    ev('resume', 'TRK203', '3.0');
    is_deeply([ cmds() ], [], 'GH250-3: a genuine history entry (other URL, cached spotifyUri) is still dropped, nothing sent');
    is(gh250_info_has('Dropping spurious resume for dead history URL'), 1, 'GH250-3: ... with the dead-history line');
}

# GH250-4: own URL without metadata but the claim released: the predicate is 0 and the old drop holds
{
    local $main::INFO_ON = 1;
    gh250_setup();
    gh250_refetch();
    $CONNECT->releaseConnectClaim($C, 'test');
    is(gh250_own(), 0, 'GH250-4: own URL with the claim released: not the own live entry');
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = (); @Slim::Utils::Log::WARN = ();
    ev('resume', 'TRK250', '12.000');
    is(gh250_info_has('Dropping spurious resume for dead history URL'), 1, 'GH250-4: ... the resume is dropped as before');
}

# GH250-5: own URL with a per-track streamUrl (a Browse translation): predicate 0
{
    gh250_setup();
    gh250_refetch(streamUrl => 'spoton://track:XYZ');
    is(gh250_own(), 0, 'GH250-5: own URL with a per-track streamUrl: not the own live entry');
    $LMS->{song} = MockSong->new(url => $GH250_URL, info => undef);
    is(gh250_own(), 1, 'GH250-5: ... the same entry with the connect streamUrl is');
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Unified::DaemonManager::backendFor = sub { NoTransferRole->new };
        is(gh250_own(), 0, 'GH250-5: ... and never for a role without connectClaimGate');
    }
}

# GH250-6 (the pause path goes on): an unmarked LMS pause 1 on the own entry outside the echo window
{
    local $main::INFO_ON = 1;
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    gh250_setup();
    gh250_refetch();
    $C->pluginData(connectPauseTs => 1);       # the last plugin pause was long ago
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    $LMS->pause;
    gh219_deliver();
    ok($CONNECT->isSpotifyConnect($C), 'GH250-6: an LMS pause on the own entry without metadata keeps the claim');
    is_deeply([ gh219_post_urls() ], ['/control/pause'], 'GH250-6: ... and posts exactly one /control/pause');
}

# GH250-7: an LMS unpause on that entry is not skipped as a history replay
{
    local $main::INFO_ON = 1;
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    gh250_setup();
    gh250_refetch();
    $LMS->{ps} = 'PAUSED';
    $C->pluginData(connectPauseTs => 1);
    $C->pluginData(connectSessionPaused => 1);
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    $LMS->pause;               # PAUSED -> PLAYING, `playlist pause 0`
    gh219_deliver();
    is(gh250_info_has('Skipping daemon unpause - history replay URL detected'), 0, 'GH250-7: the LMS unpause on the own entry is not skipped as a history replay');
    is_deeply([ gh219_post_urls() ], ['/control/play'], 'GH250-7: ... and posts exactly one /control/play');
}

# GH250-8: _playsOwnLiveConnectStream sees the own entry without metadata (never-started and stop-inactive reads)
{
    gh250_setup();
    gh250_refetch();
    is(Plugins::SpotOn::Connect::_playsOwnLiveConnectStream($C), 1, 'GH250-8: _playsOwnLiveConnectStream reads 1 for the own live entry without metadata');
    $CONNECT->releaseConnectClaim($C, 'test');
    is(Plugins::SpotOn::Connect::_playsOwnLiveConnectStream($C), 0, 'GH250-8: ... and 0 after the claim is released');
}

# ------------------------------------------------------------
# 101-04 (GH #247, D-08): Play from LMS after the GH #230 guard stop. The paused transfer stopped LMS with the
# plugin's own source-marked `stop` (paused-start, stuck rebuffer, never-started app pause); a `play` from STOPPED
# re-opens the entry (`playlist jump <index>`, a new Song without `info`) and must reach the daemon as ONE
# /control/play. A user stop after the guard stop (outside the 1 s echo window) clears the guard mark, so A7's
# shape stays silent. The guard branch keeps the 96.3 state gate (BUFFERING at delivery only).
# ------------------------------------------------------------
sub gd_hits { my ($lit) = @_; my $id = $C->id; return scalar grep { index($_, $lit) >= 0 && index($_, $id) >= 0 } @Slim::Utils::Log::INFO; }
sub gd_mark { return ($C->pluginData('connectGuardStop') // 0) ? 1 : 0; }
# the GH #230 paused transfer on the own entry: LMS opened it and never started (INITIAL buffering), the daemon
# reports `stop paused-start`, Connect stops LMS (source-marked) and the echo of that stop arrives inside 1 s
sub gd_guard_stop {
    my (%a) = @_;
    gh250_setup();
    $LMS->{ps} = 'BUFFERING';
    if ($a{site} && $a{site} eq 'never') { ev('stop'); }            # app pause while LMS never started
    else                                  { ev('stop', 'paused-start'); }
    gh219_apply_sent();
    Plugins::SpotOn::Connect::_onPause(pause_req('stop', undef));   # the unmarked LMS echo of the guard stop (inside 1 s)
    return;
}
# LMS `play` from STOPPED: playcontrolCommand executes `playlist jump <index>` (Commands.pm), _StopGetNext creates a
# new Song without `info`; delivery order: the `play` notification first, then the jump's
sub gd_play_from_stopped {
    gh250_refetch();
    gh247_play(gh247_req('play'), 'playFromStopped');
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('0'));
    return;
}

# GH247-GD1: guard stop (paused-start), then LMS play from STOPPED: one /control/play, marks cleared
{
    local $main::INFO_ON = 1;
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    local *Slim::Player::Source::playingSongIndex = sub { 0 };
    gd_guard_stop();
    is(gd_mark(), 1, 'GH247-GD1: the paused-start guard stop sets the guard-stop mark');
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    gd_play_from_stopped();
    is_deeply([ gh219_post_urls() ], ['/control/play'], 'GH247-GD1: play from STOPPED after the guard stop posts exactly one /control/play');
    is(gd_hits('forwarding play to daemon after the guard stop ('), 1, 'GH247-GD1: ... with one guard-forward INFO line naming the player');
    is(gd_mark(), 0, 'GH247-GD1: ... the guard-stop mark is cleared');
    is($C->pluginData('connectSessionPaused'), 0, 'GH247-GD1: ... and connectSessionPaused is cleared');
}
# GH247-GD1 (stuck-rebuffer site): LMS rebuffers on its own entry at the paused start, Connect stops it
{
    local $main::INFO_ON = 1;
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    local *Slim::Player::Source::playingSongIndex = sub { 0 };
    local *LmsModel::buffering = sub { 2 };
    gd_guard_stop();
    is(gd_mark(), 1, 'GH247-GD1: the stuck-rebuffer guard stop sets the guard-stop mark too');
    gh219_reset_wire();
    gd_play_from_stopped();
    is_deeply([ gh219_post_urls() ], ['/control/play'], 'GH247-GD1: ... and the play from STOPPED after it posts exactly one /control/play');
}

# GH247-GD2: Material's `playlist jump 0` (index == the current index) after the guard stop
{
    local $main::INFO_ON = 1;
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    local *Slim::Player::Source::playingSongIndex = sub { 0 };
    gd_guard_stop();
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    gh250_refetch();
    $LMS->playFromStopped;
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('0'));
    gh219_deliver();
    is_deeply([ gh219_post_urls() ], ['/control/play'], 'GH247-GD2: playlist jump 0 to the current index after the guard stop posts one /control/play');
    is(gd_hits('forwarding play to daemon after the guard stop ('), 1, 'GH247-GD2: ... with one guard-forward INFO line');
}

# GH247-GD3 (A7 shape, 101-08 A1-WR-01): guard stop, then the user's stop 2 s later, then play: nothing. After the
# guard stop LMS is STOPPED: a user `stop` (or power off) there is a no-op in playcontrolCommand and _Stop suppresses
# the `playlist stop` notification, so the ONLY notification is the bare `stop` command itself (_onLmsStop).
{
    local $main::INFO_ON = 1;
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    local *Slim::Player::Source::playingSongIndex = sub { 0 };
    gd_guard_stop();
    $C->pluginData(connectPauseTs => Time::HiRes::time() - 2);
    @Slim::Utils::Log::INFO = ();
    Plugins::SpotOn::Connect::_onLmsStop(Test::Req->new(client => $C, cmd => ['stop']));   # the user's own stop
    is(gd_mark(), 0, 'GH247-GD3: a bare user stop on the STOPPED player after the echo window clears the guard-stop mark');
    is(scalar(grep { index($_, 'guard-stop mark cleared (user_stop)') >= 0 } @Slim::Utils::Log::INFO), 1, 'GH247-GD3: ... with reason user_stop');
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    gd_play_from_stopped();
    is_deeply([ gh219_post_urls() ], [], 'GH247-GD3: the play after guard stop + user stop posts nothing');
    is(gd_hits('forwarding play to daemon after the guard stop ('), 0, 'GH247-GD3: ... and writes no guard-forward line');
}
# GH247-GD3-PS: the same user stop delivered as `playlist stop` (_onPause) clears the mark too
{
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    local *Slim::Player::Source::playingSongIndex = sub { 0 };
    gd_guard_stop();
    $C->pluginData(connectPauseTs => Time::HiRes::time() - 2);
    Plugins::SpotOn::Connect::_onPause(pause_req('stop', undef));
    is(gd_mark(), 0, 'GH247-GD3-PS: a user `playlist stop` after the echo window clears the guard-stop mark');
}
# GH247-GD3-EW: a bare `stop` inside the 1 s echo window, and the plugin's own source-marked `stop`, keep the mark
{
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    gd_guard_stop();
    Plugins::SpotOn::Connect::_onLmsStop(Test::Req->new(client => $C, cmd => ['stop']));
    is(gd_mark(), 1, 'GH247-GD3-EW: a bare stop inside the 1 s echo window keeps the guard-stop mark');
    $C->pluginData(connectPauseTs => Time::HiRes::time() - 2);
    Plugins::SpotOn::Connect::_onLmsStop(Test::Req->new(client => $C, cmd => ['stop'], source => 'Plugins::SpotOn::Connect'));
    is(gd_mark(), 1, 'GH247-GD3-EW: ... and so does the plugin\'s own source-marked stop outside it');
    Plugins::SpotOn::Connect::_onLmsClear(Test::Req->new(client => $C, cmd => ['playlist', 'clear']));
    is(gd_mark(), 1, 'GH247-GD3-EW: ... and a `playlist clear` (not a stop) leaves it');
    {
        local *Slim::Player::Source::playmode = sub { 'play' };   # LMS's own stop inside a jump
        Plugins::SpotOn::Connect::_onLmsStop(Test::Req->new(client => $C, cmd => ['stop']));
    }
    is(gd_mark(), 1, 'GH247-GD3-EW: ... and a stop delivered with playmode play (a jump\'s own) leaves it');
}

# GH247-GD4: the guard stop's own echo inside 1 s does not clear the mark
{
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    gd_guard_stop();
    Plugins::SpotOn::Connect::_onPause(pause_req('stop', undef));   # a second echo, still inside 1 s
    is(gd_mark(), 1, 'GH247-GD4: the echo of the guard stop inside 1 s keeps the guard-stop mark');
}

# GH247-GD5: the never-started site (app pause while LMS never started) behaves like GD1
{
    local $main::INFO_ON = 1;
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    local *Slim::Player::Source::playingSongIndex = sub { 0 };
    gd_guard_stop(site => 'never');
    is(gd_mark(), 1, 'GH247-GD5: the never-started stop sets the guard-stop mark');
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    gd_play_from_stopped();
    is_deeply([ gh219_post_urls() ], ['/control/play'], 'GH247-GD5: play from STOPPED after the never-started stop posts exactly one /control/play');
}

# GH247-GD6 (101-08 A1-WR-02): `playlist jump 1` onto another entry after the guard stop: no play forwarded. LMS runs
# the handler after the jump (_getNextTrack queued the new Song), so playingSongIndex IS the jump target (1) and the
# playing song is the jumped-to entry: here a foreign Connect entry that still carries `info` (an older session's).
{
    local $main::INFO_ON = 1;
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    local *Slim::Player::Source::playingSongIndex = sub { 1 };
    gd_guard_stop();
    gh219_reset_wire();
    $LMS->{song} = MockSong->new(url => 'spoton://connect-1794684200000', info => { spotifyUri => 'spotify:track:OLDSESS' });
    $LMS->playFromStopped;
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('1'));
    gh219_deliver();
    is_deeply([ gh219_post_urls() ], [], 'GH247-GD6: playlist jump onto a foreign Connect entry after the guard stop posts nothing');
    is(gd_hits('forwarding play to daemon after the guard stop ('), 0, 'GH247-GD6: ... writes no guard-forward line');
    is(gd_mark(), 1, 'GH247-GD6: ... and the guard-stop mark stays');
}
# GH247-GD11 (101-08 RR1-IN-A1-4): Next (`playlist jump +1`) from STOPPED after the guard stop is never the guard
# forward (the absolute-index gate): it stays skip_next plus the paused-session play
{
    local $main::INFO_ON = 1;
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    local *Slim::Player::Source::playingSongIndex = sub { 0 };
    gd_guard_stop();
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    gh250_refetch();
    $LMS->playFromStopped;
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('+1'));
    gh219_deliver();
    is_deeply([ gh219_post_urls() ], ['/control/next', '/control/play'], 'GH247-GD11: playlist jump +1 after the guard stop posts /control/next then /control/play');
    is(gd_hits('forwarding play to daemon after the guard stop ('), 0, 'GH247-GD11: ... and writes no guard-forward line');
}

# GH247-GD6-OWN: an absolute jump onto the own entry at another index forwards once (the index is not the gate)
{
    local $main::INFO_ON = 1;
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    local *Slim::Player::Source::playingSongIndex = sub { 2 };
    gd_guard_stop();
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    gh250_refetch();
    $LMS->playFromStopped;
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('2'));
    gh219_deliver();
    is_deeply([ gh219_post_urls() ], ['/control/play'], 'GH247-GD6-OWN: playlist jump 2 onto the own entry after the guard stop posts one /control/play');
}
# GH247-GD8: guard-stop mark set but the session no longer paused: the play from STOPPED is not guard-forwarded
{
    local $main::INFO_ON = 1;
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    local *Slim::Player::Source::playingSongIndex = sub { 0 };
    gd_guard_stop();
    $C->pluginData(connectSessionPaused => 0);
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    gh250_refetch();
    $LMS->playFromStopped;
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('0'));
    gh219_deliver();
    is(gd_hits('forwarding play to daemon after the guard stop ('), 0, 'GH247-GD8: a jump after the guard stop with the session not paused writes no guard-forward line');
    is(gd_mark(), 1, 'GH247-GD8: ... and leaves the guard-stop mark');
}
# GH247-GD9: the `play` notification alone (no jump) while the playing song is a foreign Connect entry: not forwarded
{
    local $main::INFO_ON = 1;
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    local *Slim::Player::Source::playingSongIndex = sub { 0 };
    gd_guard_stop();
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    $LMS->{song} = MockSong->new(url => 'spoton://connect-1794684200000', info => undef);
    gh247_play(gh247_req('play'), 'playFromStopped');
    is(gd_hits('forwarding play to daemon after the guard stop ('), 0, 'GH247-GD9: a play onto a foreign dead Connect entry after the guard stop writes no guard-forward line');
    is(gd_mark(), 1, 'GH247-GD9: ... and leaves the guard-stop mark');
}

# GH247-GD7 (state gate kept): the play delivered with LMS still STOPPED, and with LMS strictly PLAYING
{
    local $main::INFO_ON = 1;
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    local *Slim::Player::Source::playingSongIndex = sub { 0 };
    gd_guard_stop();
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    gh250_refetch();
    gh247_play(gh247_req('play'), 'none');
    is_deeply([ gh219_post_urls() ], [], 'GH247-GD7: guard mark set, play delivered while LMS still reads STOPPED: posts nothing');
    $LMS->{ps} = 'PLAYING'; $LMS->{ss} = 'STREAMING';
    gh247_play(gh247_req('play'), 'none');
    is_deeply([ gh219_post_urls() ], [], 'GH247-GD7: ... and while LMS reads strictly PLAYING: posts nothing');
    is(gd_hits('forwarding play to daemon after the guard stop ('), 0, 'GH247-GD7: ... and no guard-forward line');
}

# ------------------------------------------------------------
# 101-04 (GH #247, D-09): an LMS seek while the session is moved away (claim released by `stop inactive`, LMS paused
# on the player's own last Connect entry, no peer holds the claim) is remembered and applied ONCE after the pull-back
# is confirmed (`transfer-back confirmed by`), one tick later, through the librespot seek path. Dropped after 60 s
# (ttl), when another session starts instead (session_change) or on the user's own stop (user_stop).
# ------------------------------------------------------------
sub rs_hits { my ($lit) = @_; my $id = $C->id; return scalar grep { index($_, $lit) >= 0 && index($_, $id) >= 0 } @Slim::Utils::Log::INFO; }
# the session moved away while paused: LMS paused on its own entry, then `stop inactive` released the claim
sub rs_moved_away {
    gh250_setup();
    $LMS->pause;
    $LMS->{notif} = [];
    ev('stop', 'inactive', '');
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    @Slim::Utils::Timers::SET = ();
    return;
}
# the pull-back: ProtocolHandler armed it (connectTransferPending), the session arrives as `start`, then one tick
sub rs_pullback {
    my (%a) = @_;
    $C->pluginData(connectTransferPending => { started => Time::HiRes::time(), waiters => [] }) unless $a{no_pending};
    ev('start', $a{track} // 'TRK247', '0.000');
    run_timers(\&Plugins::SpotOn::Connect::_applyPendingSeek) if Plugins::SpotOn::Connect->can('_applyPendingSeek');
    return;
}
sub rs_seek_bodies { return map { $_->{rest}[2] } grep { $_->{url} =~ m{/control/seek$} } posts(); }
sub rs_debounced { return scalar grep { $_->[2] == \&Plugins::SpotOn::Connect::_forwardLibrespotSeek } @Slim::Utils::Timers::SET; }

# GH247-RS1: the seek while moved away is remembered, nothing is sent now
{
    local $main::INFO_ON = 1;
    rs_moved_away();
    ok(!$CONNECT->isSpotifyConnect($C), 'GH247-RS1 precondition: the claim is released');
    Plugins::SpotOn::Connect::_onSeek(seek_req(42));
    is(scalar(posts()), 0, 'GH247-RS1: an LMS seek while the session is moved away posts nothing now');
    is(rs_debounced(), 0, 'GH247-RS1: ... and arms no debounced seek');
    is(rs_hits('seek remembered for the pull-back: 42000 ms ('), 1, 'GH247-RS1: ... it is remembered once (42000 ms, player id)');
}

# GH247-RS1-T (101-08 A1-WR-03): the Browse translation of the own entry (streamUrl spoton://track:) is not the moved-away
# session: a seek there, playing or paused, is not remembered and stamps no paused-seek mark
{
    local $main::INFO_ON = 1;
    rs_moved_away();
    $LMS->{song} = MockSong->new(url => $GH250_URL, info => undef, streamUrl => 'spoton://track:XYZ');
    $LMS->{ps} = 'PLAYING'; $LMS->{ss} = 'STREAMING';
    Plugins::SpotOn::Connect::_onSeek(seek_req(42));
    is(rs_hits('seek remembered for the pull-back: '), 0, 'GH247-RS1-T: a seek on the Browse translation of the own entry (LMS playing) is not remembered');
    is(ref($C->pluginData('connectPendingSeek')) || 0, 0, 'GH247-RS1-T: ... and leaves no pending seek');
    $LMS->{ps} = 'PLAYING';
    $LMS->pause;
    $LMS->seekWhilePaused;
    Plugins::SpotOn::Connect::_onSeek(seek_req(50));
    is(rs_hits('seek remembered for the pull-back: '), 0, 'GH247-RS1-T: ... nor a paused seek there');
    is($C->pluginData('connectPausedSeek') // 0, 0, 'GH247-RS1-T: ... which stamps no paused-seek mark');
}
# GH247-RS1-F: a seek on another Connect entry (not the last play URL) while moved away is not remembered
{
    local $main::INFO_ON = 1;
    rs_moved_away();
    $LMS->{song} = MockSong->new(url => 'spoton://connect-1794684200000', info => undef);
    Plugins::SpotOn::Connect::_onSeek(seek_req(42));
    is(rs_hits('seek remembered for the pull-back: '), 0, 'GH247-RS1-F: a seek on a foreign Connect entry while moved away is not remembered');
    is(ref($C->pluginData('connectPendingSeek')) || 0, 0, 'GH247-RS1-F: ... and leaves no pending seek');
}

# GH247-RS2: the confirmed pull-back applies it once, one tick later
{
    local $main::INFO_ON = 1;
    rs_moved_away();
    Plugins::SpotOn::Connect::_onSeek(seek_req(42));
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    rs_pullback();
    is_deeply([ rs_seek_bodies() ], ['{"position_ms":42000}'], 'GH247-RS2: the confirmed pull-back posts exactly one /control/seek with 42000');
    is(rs_hits('pending seek applied after transfer-back: 42000 ms ('), 1, 'GH247-RS2: ... with one applied INFO line');
    is($C->pluginData('connectPendingSeek') || 0, 0, 'GH247-RS2: ... and the pending seek is cleared');
    gh219_reset_wire();
    rs_pullback();
    is(scalar(rs_seek_bodies()), 0, 'GH247-RS2: a second confirmation applies nothing');
}

# GH247-RS3: a second seek before the pull-back replaces the first
{
    local $main::INFO_ON = 1;
    rs_moved_away();
    Plugins::SpotOn::Connect::_onSeek(seek_req(42));
    Plugins::SpotOn::Connect::_onSeek(seek_req(77));
    gh219_reset_wire();
    rs_pullback();
    is_deeply([ rs_seek_bodies() ], ['{"position_ms":77000}'], 'GH247-RS3: only the last seek (77000) is applied');
}

# GH247-RS4: the pull-back 61 s after the seek applies nothing (ttl)
{
    local $main::INFO_ON = 1;
    rs_moved_away();
    Plugins::SpotOn::Connect::_onSeek(seek_req(42));
    my $p = $C->pluginData('connectPendingSeek');
    $p->{at} -= 61 if ref $p eq 'HASH';
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    rs_pullback();
    is(scalar(rs_seek_bodies()), 0, 'GH247-RS4: a pull-back 61 s after the seek posts no /control/seek');
    is(scalar(grep { index($_, 'pending seek dropped (ttl') >= 0 } @Slim::Utils::Log::INFO), 1, 'GH247-RS4: ... the pending seek is dropped with reason ttl');
}

# GH247-RS5: another session starts before the pull-back (no transfer pending): dropped, session_change
{
    local $main::INFO_ON = 1;
    rs_moved_away();
    Plugins::SpotOn::Connect::_onSeek(seek_req(42));
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    rs_pullback(no_pending => 1);
    is(scalar(rs_seek_bodies()), 0, 'GH247-RS5: a start that is not the pull-back applies no seek');
    is(scalar(grep { index($_, 'pending seek dropped (session_change') >= 0 } @Slim::Utils::Log::INFO), 1, 'GH247-RS5: ... the pending seek is dropped with reason session_change');

    # a pull-back confirmed by `change` (no own playlist play) after another entry became the last play URL
    rs_moved_away();
    Plugins::SpotOn::Connect::_onSeek(seek_req(42));
    $C->pluginData(connectTransferPending => { started => Time::HiRes::time(), waiters => [] });
    $Slim::Utils::Cache::STORE{ 'spoton_connect_last_' . $C->id } = 'spoton://connect-1794684299999';
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    Plugins::SpotOn::Connect::_transferConfirmed($DM->backendFor($C), $C, 'change', 0);
    run_timers(\&Plugins::SpotOn::Connect::_applyPendingSeek);
    is(scalar(rs_seek_bodies()), 0, 'GH247-RS5: a confirmation for another entry (last play URL changed) applies no seek');
    is(scalar(grep { index($_, 'pending seek dropped (session_change') >= 0 } @Slim::Utils::Log::INFO), 1, 'GH247-RS5: ... and drops it with reason session_change');
}

# GH247-RS8 (101-08 A1-CR-01): the seek was made on title OLDTRK; the pull-back brings title OTHERTRK. The seek
# belongs to the old title and is dropped (session_change), nothing is posted.
{
    local $main::INFO_ON = 1;
    rs_moved_away();
    $C->pluginData(eventTrackUri => 'spotify:track:OLDTRK');
    Plugins::SpotOn::Connect::_onSeek(seek_req(142));
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    rs_pullback(track => 'OTHERTRK');
    is(scalar(rs_seek_bodies()), 0, 'GH247-RS8: a pull-back that brings another title posts no /control/seek');
    is(scalar(grep { index($_, 'pending seek dropped (session_change') >= 0 } @Slim::Utils::Log::INFO), 1, 'GH247-RS8: ... and drops the seek with reason session_change');
}

# GH247-RS9 (101-08 A1-CR-01, guard): the pull-back brings the title the seek was made on: applied once
{
    local $main::INFO_ON = 1;
    rs_moved_away();
    $C->pluginData(eventTrackUri => 'spotify:track:TRK247');
    Plugins::SpotOn::Connect::_onSeek(seek_req(142));
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    rs_pullback(track => 'TRK247');
    is_deeply([ rs_seek_bodies() ], ['{"position_ms":142000}'], 'GH247-RS9: a pull-back of the same title applies the seek once');
}

# GH247-RS10 (101-08 A1-CR-01): a pull-back confirmed by `change` to another title drops the seek too
{
    local $main::INFO_ON = 1;
    rs_moved_away();
    $C->pluginData(eventTrackUri => 'spotify:track:OLDTRK');
    Plugins::SpotOn::Connect::_onSeek(seek_req(142));
    $C->pluginData(connectTransferPending => { started => Time::HiRes::time(), waiters => [] });
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    ev('change', 'OTHERTRK', '0.000');
    run_timers(\&Plugins::SpotOn::Connect::_applyPendingSeek);
    is(scalar(rs_seek_bodies()), 0, 'GH247-RS10: a change-confirmed pull-back to another title posts no /control/seek');
}

# GH247-RS15 (101-08 RR1-WR-A1-1): the seek was made on a podcast episode. librespot sends the bare id, so the
# confirming item is spotify:track:<id>, while _fetchTrackMetadata flipped eventTrackUri to spotify:episode:<id> after
# the getTrack 404. The pull-back of the same id applies the seek once (ids are compared, not URIs); another id drops it.
{
    local $main::INFO_ON = 1;
    rs_moved_away();
    $C->pluginData(eventTrackUri => 'spotify:episode:EP247');
    Plugins::SpotOn::Connect::_onSeek(seek_req(142));
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    rs_pullback(track => 'EP247');
    is_deeply([ rs_seek_bodies() ], ['{"position_ms":142000}'], 'GH247-RS15: the pull-back of the same episode id applies the seek remembered on the episode once');

    rs_moved_away();
    $C->pluginData(eventTrackUri => 'spotify:episode:EP247');
    Plugins::SpotOn::Connect::_onSeek(seek_req(142));
    $C->pluginData(connectTransferPending => { started => Time::HiRes::time(), waiters => [] });
    gh219_reset_wire();
    ev('change', 'EP247', '0.000');
    run_timers(\&Plugins::SpotOn::Connect::_applyPendingSeek);
    is_deeply([ rs_seek_bodies() ], ['{"position_ms":142000}'], 'GH247-RS15: ... and so does a change-confirmed pull-back of the same episode id');

    rs_moved_away();
    $C->pluginData(eventTrackUri => 'spotify:episode:EP247');
    Plugins::SpotOn::Connect::_onSeek(seek_req(142));
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    rs_pullback(track => 'OTHEREP');
    is(scalar(rs_seek_bodies()), 0, 'GH247-RS15: a pull-back of another id after a seek on an episode posts no /control/seek');
    is(scalar(grep { index($_, 'pending seek dropped (session_change') >= 0 } @Slim::Utils::Log::INFO), 1, 'GH247-RS15: ... and drops the seek with reason session_change');
}

# GH247-RS16 (101-08 RR1-WR-A1-2): a pull-back confirmed by `change` to the title the seek was made on applies it once
# (the apply direction of the change site; RS10 asks for the drop only)
{
    local $main::INFO_ON = 1;
    rs_moved_away();
    $C->pluginData(eventTrackUri => 'spotify:track:OLDTRK');
    Plugins::SpotOn::Connect::_onSeek(seek_req(142));
    $C->pluginData(connectTransferPending => { started => Time::HiRes::time(), waiters => [] });
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    ev('change', 'OLDTRK', 'OLDTRK');
    run_timers(\&Plugins::SpotOn::Connect::_applyPendingSeek);
    is_deeply([ rs_seek_bodies() ], ['{"position_ms":142000}'], 'GH247-RS16: a change-confirmed pull-back of the same title applies the seek once');
    is(rs_hits('pending seek applied after transfer-back: 142000 ms ('), 1, 'GH247-RS16: ... with one applied INFO line');
}

# GH247-RS17 (101-08 RR1-WR-A1-2): the pull-back's start suppressed by the restart gate (daemon spawned 4 s ago, LMS
# idle; issuedPlay 0, the open continues on the live stream): the same title applies the seek once, another title
# drops it (session_change)
{
    local $main::INFO_ON = 1;
    local $Plugins::SpotOn::Unified::DaemonManager::UPTIME;
    rs_moved_away();
    $Plugins::SpotOn::Unified::DaemonManager::UPTIME = 4;   # after the setup (fresh resets it)
    $C->pluginData(eventTrackUri => 'spotify:track:OLDTRK');
    Plugins::SpotOn::Connect::_onSeek(seek_req(142));
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    rs_pullback(track => 'OLDTRK');
    is(scalar(grep { index($_, 'Suppressing Connect autoplay for ') >= 0 } @Slim::Utils::Log::INFO), 1, 'GH247-RS17: setup: the restart gate suppressed the pull-back start');
    is_deeply([ rs_seek_bodies() ], ['{"position_ms":142000}'], 'GH247-RS17: a restart-suppressed pull-back start of the same title applies the seek once');

    rs_moved_away();
    $Plugins::SpotOn::Unified::DaemonManager::UPTIME = 4;
    $C->pluginData(eventTrackUri => 'spotify:track:OLDTRK');
    Plugins::SpotOn::Connect::_onSeek(seek_req(142));
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    rs_pullback(track => 'OTHERTRK');
    is(scalar(grep { index($_, 'Suppressing Connect autoplay for ') >= 0 } @Slim::Utils::Log::INFO), 1, 'GH247-RS17: setup: ... also for the other title');
    is(scalar(rs_seek_bodies()), 0, 'GH247-RS17: a restart-suppressed pull-back start of another title posts no /control/seek');
    is(scalar(grep { index($_, 'pending seek dropped (session_change') >= 0 } @Slim::Utils::Log::INFO), 1, 'GH247-RS17: ... and drops the seek with reason session_change');
}

# 101-09 (rig sm247, 2026-12-21 17:29:17 and 17:32:56, V2 FAIL seek_not_applied): a relinked title has two ids under
# librespot. The helper sends `start` from PlayerEvent::TrackChanged with the id of the LOADED file (0yNtt...) and,
# when PlayerEvent::Playing names another id, `change <title id> <loaded id>` (4uLU6..., 15-51 ms later); eventTrackUri
# holds the title id, so that is the title the seek was made on. A start with another id therefore cannot tell
# "the same relinked title" from "another title"; the change that follows can.
# rs_tick: one main-loop tick - only the _applyPendingSeek timers that are due now (rs_pullback's run_timers fires
# every one, whatever its time).
sub rs_tick {
    my $cb  = \&Plugins::SpotOn::Connect::_applyPendingSeek;
    my $now = Time::HiRes::time();
    my @due = grep { $_->[2] == $cb && $_->[1] <= $now } @Slim::Utils::Timers::TIMERS;
    @Slim::Utils::Timers::TIMERS = grep { !($_->[2] == $cb && $_->[1] <= $now) } @Slim::Utils::Timers::TIMERS;
    for my $t (@due) { my ($obj, undef, $f, @extra) = @$t; $f->($obj, @extra); }
    return scalar(@due);
}
my ($RS_TITLE, $RS_LOADED) = ('4uLU6hMCjMI75M1A2tKUQC', '0yNttAVwMr39qyODHNIkrY');   # server.log of the rig run
# the seek of the rig row (1 s) made on the title id while the session is moved away, then the pull-back's start
# with the LOADED id (`start <loaded> 0 <counter>`) and one tick
sub rs_relinked_start {
    my (%a) = @_;
    rs_moved_away();
    $C->pluginData(eventTrackUri => "spotify:track:$RS_TITLE");
    Plugins::SpotOn::Connect::_onSeek(seek_req(1));
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    $C->pluginData(connectTransferPending => { started => Time::HiRes::time(), waiters => [] });
    ev('start', $a{loaded} // $RS_LOADED, '0', '2');
    rs_tick();
    return;
}
sub rs_drop_lines { return scalar grep { index($_, 'pending seek dropped (') >= 0 } @Slim::Utils::Log::INFO; }
sub rs_title_wait { my $f = Plugins::SpotOn::Connect->can('PENDING_SEEK_TITLE_WAIT_S'); return $f ? $f->() : 3; }

# GH247-RS18: order and values of server.log 17:29:11.5587-17:29:17.4232: seek 1 s while moved away, start <loaded id>,
# change <title id> <loaded id>, resume <title id> 0.000, one tick after each. The seek is applied once.
{
    local $main::INFO_ON = 1;
    rs_relinked_start();
    is(scalar(rs_seek_bodies()), 0, 'GH247-RS18: the start with the loaded id of a relinked title posts no /control/seek by itself');
    ev('change', $RS_TITLE, $RS_LOADED);
    rs_tick();
    ev('resume', $RS_TITLE, '0.000');
    rs_tick();
    is_deeply([ rs_seek_bodies() ], ['{"position_ms":1000}'], 'GH247-RS18: the pull-back of a relinked title (start <loaded id>, change <title id> <loaded id>) applies the seek once');
    is(rs_hits('pending seek applied after transfer-back: 1000 ms ('), 1, 'GH247-RS18: ... with one applied INFO line');
    is(rs_drop_lines(), 0, 'GH247-RS18: ... and no drop line');
    is($C->pluginData('connectPendingSeek') || 0, 0, 'GH247-RS18: ... and the pending seek is cleared');
    gh219_reset_wire();
    is(run_timers(\&Plugins::SpotOn::Connect::_applyPendingSeek), 0, 'GH247-RS18: ... and no timer of the seek is left');
    is(scalar(rs_seek_bodies()), 0, 'GH247-RS18: ... so nothing more is posted');
}

# GH247-RS19 (A1-CR-01 on the relinked path): the pull-back brings ANOTHER relinked title (start <its loaded id>,
# change <its title id> <its loaded id>): no seek, dropped (session_change) by that change, not later
{
    local $main::INFO_ON = 1;
    rs_relinked_start(loaded => 'OTHERLOADED');
    ev('change', 'OTHERTITLE', 'OTHERLOADED');
    rs_tick();
    is(scalar(rs_seek_bodies()), 0, 'GH247-RS19: a pull-back of another relinked title posts no /control/seek');
    is(scalar(grep { index($_, 'pending seek dropped (session_change') >= 0 } @Slim::Utils::Log::INFO), 1, 'GH247-RS19: ... and drops the seek with reason session_change');
    is(ref($C->pluginData('connectPendingSeek')) || 0, 0, 'GH247-RS19: ... at that change (nothing waits any longer)');
    run_timers(\&Plugins::SpotOn::Connect::_applyPendingSeek);
    is(scalar(rs_seek_bodies()), 0, 'GH247-RS19: ... and a later tick posts nothing either');
    is(rs_drop_lines(), 1, 'GH247-RS19: ... nor a second drop line');
}

# GH247-RS20: the change must name the title inside the wait (PENDING_SEEK_TITLE_WAIT_S after the start): 0.5 s before
# its end the seek is applied, 0.5 s after it is dropped (a later change back to the title is not the pull-back)
for my $case (['inside', -0.5, 1], ['outside', 0.5, 0]) {
    my ($name, $off, $want) = @$case;
    local $main::INFO_ON = 1;
    rs_relinked_start();
    my $p = $C->pluginData('connectPendingSeek');
    $p->{wait} -= rs_title_wait() + $off if ref $p eq 'HASH' && $p->{wait};
    ev('change', $RS_TITLE, $RS_LOADED);
    rs_tick();
    is(scalar(rs_seek_bodies()), $want, "GH247-RS20 ($name): a change to the title " . abs($off) . " s " . ($off < 0 ? 'before' : 'after') . " the end of the wait posts $want /control/seek");
    is(ref($C->pluginData('connectPendingSeek')) || 0, 0, "GH247-RS20 ($name): ... and nothing waits any longer");
}

# GH247-RS21: only a `change` on the entry the pull-back was confirmed on decides for the title: another entry as
# the last play URL, or a second `start` of the title id, drops the waiting seek. That start is one the restart gate
# suppresses (daemon spawned 4 s ago, LMS idle, as RS17): it issues no play, so the entry stays and only the `change`
# term can drop it.
{
    local $main::INFO_ON = 1;
    local $Plugins::SpotOn::Unified::DaemonManager::UPTIME;
    rs_relinked_start();
    $Slim::Utils::Cache::STORE{ 'spoton_connect_last_' . $C->id } = 'spoton://connect-1794684299999';
    ev('change', $RS_TITLE, $RS_LOADED);
    rs_tick();
    is(scalar(rs_seek_bodies()), 0, 'GH247-RS21: a change to the title after another entry became the last play URL posts no /control/seek');
    is(scalar(grep { index($_, 'pending seek dropped (session_change') >= 0 } @Slim::Utils::Log::INFO), 1, 'GH247-RS21: ... and drops the seek with reason session_change');

    rs_relinked_start();
    $Plugins::SpotOn::Unified::DaemonManager::UPTIME = 4;   # after the setup (fresh resets it)
    my $entry = $CONNECT->lastConnectPlayUrl($C);
    ev('start', $RS_TITLE, '0', '3');
    rs_tick();
    is(scalar(grep { index($_, 'Suppressing Connect autoplay for ') >= 0 } @Slim::Utils::Log::INFO), 1, 'GH247-RS21: setup: the restart gate suppressed the second start');
    is($CONNECT->lastConnectPlayUrl($C), $entry, 'GH247-RS21: setup: ... so the entry is the one the pull-back was confirmed on');
    is(scalar(rs_seek_bodies()), 0, 'GH247-RS21: a second start (no pull-back in flight) that names the title posts no /control/seek');
    is(scalar(grep { index($_, 'pending seek dropped (session_change') >= 0 } @Slim::Utils::Log::INFO), 1, 'GH247-RS21: ... and drops the seek with reason session_change');
}

# GH247-RS22: no change names the title: the end of the wait drops the seek (session_change); the end of an EARLIER
# wait (another stamp) leaves a seek that waits now alone
{
    local $main::INFO_ON = 1;
    rs_relinked_start();
    is(rs_drop_lines(), 0, 'GH247-RS22: the start with another id drops nothing by itself');
    my $p = $C->pluginData('connectPendingSeek');
    my $stamp = ref $p eq 'HASH' ? ($p->{wait} // 0) : 0;
    ok($stamp > 0, 'GH247-RS22: ... the seek waits for the title (stamped)');
    Plugins::SpotOn::Connect::_applyPendingSeek($C, undef, $stamp - 10);
    is(ref($C->pluginData('connectPendingSeek')) || 0, 'HASH', 'GH247-RS22: the end of an earlier wait leaves the waiting seek alone');
    is(rs_drop_lines(), 0, 'GH247-RS22: ... and logs no drop');
    is(run_timers(\&Plugins::SpotOn::Connect::_applyPendingSeek), 1, 'GH247-RS22: one timer is armed for the end of the wait');
    is(ref($C->pluginData('connectPendingSeek')) || 0, 0, 'GH247-RS22: the end of its own wait drops the seek');
    is(scalar(grep { index($_, 'pending seek dropped (session_change') >= 0 } @Slim::Utils::Log::INFO), 1, 'GH247-RS22: ... with reason session_change');
    ev('change', $RS_TITLE, $RS_LOADED);
    rs_tick();
    is(scalar(rs_seek_bodies()), 0, 'GH247-RS22: ... and a change to the title after that posts no /control/seek');
}

# GH247-RS23 (101-08 RR6-WR-A1-1): the start's own `playlist play` queues a `playlist stop` (the 4th notification of
# the start on the rig, 3-26 ms after the change). When it reaches _onPause BEFORE the change that names the title
# (a late helper POST), it is the start's transitional stop-before-play (newTrack still set), not the user's: the
# waiting seek stays and the change applies it once. A real user stop inside the wait (the start's metadata is done,
# newTrack cleared) still drops it (user_stop) and the change applies nothing.
{
    local $main::INFO_ON = 1;
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    rs_relinked_start();
    ok($C->pluginData('newTrack'), "GH247-RS23: setup: the start's new-track mark is still set (its metadata is pending)");
    Plugins::SpotOn::Connect::_onPause(pause_req('stop', undef));
    is(rs_drop_lines(), 0, "GH247-RS23: the start's own playlist stop inside the title wait drops nothing");
    is(ref($C->pluginData('connectPendingSeek')) || 0, 'HASH', 'GH247-RS23: ... and the seek still waits for the title');
    ev('change', $RS_TITLE, $RS_LOADED);
    rs_tick();
    is_deeply([ rs_seek_bodies() ], ['{"position_ms":1000}'], "GH247-RS23: ... so the change to the title after the start's own stop applies the seek once");
    is(rs_hits('pending seek applied after transfer-back: 1000 ms ('), 1, 'GH247-RS23: ... with one applied INFO line');

    rs_relinked_start();
    Plugins::SpotOn::Connect::_finishNewTrack($C);   # the start's metadata callback ran
    Plugins::SpotOn::Connect::_onPause(pause_req('stop', undef));
    is(ref($C->pluginData('connectPendingSeek')) || 0, 0, 'GH247-RS23: a user stop inside the title wait (new-track mark cleared) drops the waiting seek');
    is(scalar(grep { index($_, 'pending seek dropped (user_stop') >= 0 } @Slim::Utils::Log::INFO), 1, 'GH247-RS23: ... with reason user_stop');
    ev('change', $RS_TITLE, $RS_LOADED);
    rs_tick();
    is(scalar(rs_seek_bodies()), 0, 'GH247-RS23: ... and the change to the title after it posts no /control/seek');

    # only a WAITING record is exempt: a seek remembered while moved away (no wait) goes with the user's stop even
    # while a new-track mark of an earlier start is still set
    rs_moved_away();
    Plugins::SpotOn::Connect::_onSeek(seek_req(42));
    $C->pluginData(newTrack => 1);
    $C->pluginData(connectPauseTs => Time::HiRes::time() - 2);
    @Slim::Utils::Log::INFO = ();
    Plugins::SpotOn::Connect::_onPause(pause_req('stop', undef));
    is(ref($C->pluginData('connectPendingSeek')) || 0, 0, 'GH247-RS23: a user stop drops a seek that does not wait, also with the new-track mark set');
    $C->pluginData(newTrack => 0);
}

# GH247-RS11 (101-08 A1-WR-04): the user's own LMS stop while moved away (LMS PAUSED -> STOPPED: `playlist stop`, outside
# the 1 s window) drops the remembered seek (user_stop); the stop of the pull-back's own open (transfer pending) keeps it
{
    local $main::INFO_ON = 1;
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    rs_moved_away();
    Plugins::SpotOn::Connect::_onSeek(seek_req(42));
    $C->pluginData(connectPauseTs => Time::HiRes::time() - 2);
    @Slim::Utils::Log::INFO = ();
    Plugins::SpotOn::Connect::_onPause(pause_req('stop', undef));
    is(ref($C->pluginData('connectPendingSeek')) || 0, 0, 'GH247-RS11: a user stop while moved away drops the remembered seek');
    is(scalar(grep { index($_, 'pending seek dropped (user_stop') >= 0 } @Slim::Utils::Log::INFO), 1, 'GH247-RS11: ... with reason user_stop');

    rs_moved_away();
    Plugins::SpotOn::Connect::_onSeek(seek_req(42));
    $C->pluginData(connectPauseTs => Time::HiRes::time() - 2);
    $C->pluginData(connectTransferPending => { started => Time::HiRes::time(), waiters => [] });
    Plugins::SpotOn::Connect::_onPause(pause_req('stop', undef));
    is(ref($C->pluginData('connectPendingSeek')) || 0, 'HASH', 'GH247-RS11: the LMS stop while the pull-back is in flight keeps the remembered seek');
    $C->pluginData(connectTransferPending => 0);
}
# GH247-RS12: the session end (`stop inactive`) on another entry drops the seek remembered for the old one; on the
# same entry it stays
{
    local $main::INFO_ON = 1;
    rs_moved_away();
    Plugins::SpotOn::Connect::_onSeek(seek_req(42));
    ev('stop', 'inactive', '');
    is(ref($C->pluginData('connectPendingSeek')) || 0, 'HASH', 'GH247-RS12: a session end on the same entry keeps the remembered seek');
    $LMS->{song} = MockSong->new(url => 'spoton://connect-1794684299999', info => undef);
    @Slim::Utils::Log::INFO = ();
    ev('stop', 'inactive', '');
    is(ref($C->pluginData('connectPendingSeek')) || 0, 0, 'GH247-RS12: a session end on another entry drops it');
    is(scalar(grep { index($_, 'pending seek dropped (session_change') >= 0 } @Slim::Utils::Log::INFO), 1, 'GH247-RS12: ... with reason session_change');
}
# GH247-RS13: the claim is gone again when the zero-delay apply fires: nothing is posted (no_claim)
{
    local $main::INFO_ON = 1;
    rs_moved_away();
    Plugins::SpotOn::Connect::_onSeek(seek_req(42));
    $C->pluginData(connectTransferPending => { started => Time::HiRes::time(), waiters => [] });
    ev('start', 'TRK247', '0.000');
    $CONNECT->releaseConnectClaim($C, 'test');
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    run_timers(\&Plugins::SpotOn::Connect::_applyPendingSeek);
    is(scalar(rs_seek_bodies()), 0, 'GH247-RS13: the apply after the claim went posts no /control/seek');
    is(scalar(grep { index($_, 'pending seek dropped (no_claim') >= 0 } @Slim::Utils::Log::INFO), 1, 'GH247-RS13: ... and logs no_claim');
}

# GH247-RS6: a peer of the sync group holds the claim: not remembered (the old return)
{
    local $main::INFO_ON = 1;
    rs_moved_away();
    my $peer = MockClient->new(playing => 1);
    $CONNECT->bindConnectClaim($peer, 'test');
    @Slim::Utils::Log::INFO = ();
    Plugins::SpotOn::Connect::_onSeek(seek_req(42));
    is(rs_hits('seek remembered for the pull-back: '), 0, 'GH247-RS6: with a peer holding the claim the seek is not remembered');
    is($C->pluginData('connectPendingSeek') || 0, 0, 'GH247-RS6: ... and no pending seek is stored');
    $CONNECT->releaseConnectClaim($peer, 'test');
}

# GH247-RS7 (rig sm247 after-run 2026-12-20 12:51, V1 FAIL: no /control/play): the seek while the session is moved away
# closes LMS's paused stream (_JumpPaused, PAUSED-IDLE) like the paused seek of 96.3, so it stamps the paused-seek mark too;
# the LMS play then re-opens the stream (BUFFERING) and takes the 96.4 D-01 stale forward: exactly one /control/play with
# the stale INFO line (the pull-back follows from the 409 eject or the open). LMS still PAUSED at delivery sends nothing.
{
    local $main::INFO_ON = 1;
    rs_moved_away();
    $LMS->seekWhilePaused;
    Plugins::SpotOn::Connect::_onSeek(seek_req(1));
    is($C->pluginData('connectPausedSeek') // 0, 1, 'GH247-RS7: the seek while moved away into PAUSED-IDLE stamps the paused-seek mark');
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    gh247_play(gh247_req('play'), 'resumeAfterSeek');
    is_deeply([ gh219_post_urls() ], ['/control/play'], 'GH247-RS7: ... the LMS play posts exactly one /control/play');
    is(gh247_stale_hits(), 1, 'GH247-RS7: ... with exactly one stale INFO line');
    ok(ref $C->pluginData('connectPendingSeek') eq 'HASH', 'GH247-RS7: ... and the remembered seek waits for the pull-back');

    rs_moved_away();
    $LMS->seekWhilePaused;
    Plugins::SpotOn::Connect::_onSeek(seek_req(1));
    gh219_reset_wire();
    gh247_play(gh247_req('play'), 'none');
    is_deeply([ gh219_post_urls() ], [], 'GH247-RS7: LMS still PAUSED at delivery: nothing is posted');
}

# ------------------------------------------------------------
# 101-07 (GH #247, D-11): an app Play after a change during an app pause (Previous in Material: the daemon
# seeks to 0:00 or changes to the previous title while paused) restarts the stream (the re-entry `playlist
# play`) instead of the strm-u unpause, so the player's buffer of the old title or position is not played.
# A pause with nothing changed keeps the plain `pause 0`. LmsModel PAUSED with the stream alive.
# ------------------------------------------------------------
sub cp_hits {
    my ($lit) = @_;
    my $id = $C->id;
    return scalar grep { index($_, $lit) >= 0 && index($_, $id) >= 0 } @Slim::Utils::Log::INFO;
}
sub cp_mark { return ($C->pluginData('connectChangedWhilePaused') // 0) ? 1 : 0; }
# the app pause at 0:42 on the live Connect stream: source-marked pause 1 applied, its echo delivered
sub cp_app_paused {
    gh219_setup();
    $C->pluginData(eventTrackUri => 'spotify:track:OLDTRK');
    $Slim::Player::Source::SONGTIME = 42;
    ev('stop');
    gh219_apply_sent();
    gh219_deliver();
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    return;
}
my $CP_RESTART = 'unpause after a change during pause - restarting the stream (';
my $CP_SET     = 'changed-while-paused mark set (';

# GH247-CP1: daemon seek to 0:00 while paused (Previous), then the app play: restart, no strm-u
{
    local $main::INFO_ON = 1;
    cp_app_paused();
    ok($LMS->isPaused && $LMS->isStreaming, 'GH247-CP1: setup: LMS PAUSED with the stream alive');
    ev('seek', '0.000');
    is(cp_hits($CP_SET), 1, 'GH247-CP1: the seek to 0:00 while paused sets the changed-while-paused mark once');
    gh219_reset_wire();
    ev('resume', 'OLDTRK', '0.000');
    my @c = cmds();
    is(cp_hits($CP_RESTART), 1, 'GH247-CP1: the resume writes the restart line once, naming the player');
    is(scalar(grep { /^playlist play spoton:\/\/connect-\d+$/ } @c), 1, 'GH247-CP1: ... and re-enters with one playlist play of a connect entry');
    is(scalar(grep { $_ eq 'pause 0' } @c), 0, 'GH247-CP1: ... and sends no pause 0 (no strm-u of the old buffer)');
}

# GH247-CP2: daemon change to another title while paused (Previous to the previous title), then the app play
{
    local $main::INFO_ON = 1;
    cp_app_paused();
    ev('change', 'PREVTRK', 'OLDTRK');
    is(cp_hits($CP_SET), 1, 'GH247-CP2: the change while paused sets the changed-while-paused mark once');
    gh219_reset_wire();
    ev('resume', 'PREVTRK', '0.000');
    my @c = cmds();
    is(cp_hits($CP_RESTART), 1, 'GH247-CP2: the resume writes the restart line once');
    is(scalar(grep { /^playlist play spoton:\/\/connect-\d+$/ } @c), 1, 'GH247-CP2: ... and re-enters with one playlist play');
    is(scalar(grep { $_ eq 'pause 0' } @c), 0, 'GH247-CP2: ... and sends no pause 0');
}

# GH247-CP7 (101-08 A1-CR-02): pause, Previous in Material (daemon seek to 0:00 while paused), then Play in Material:
# LMS runs its own unpause (strm-u of the old buffer) before any handler, _onPause forwards /control/play, and the
# daemon's resume finds LMS playing. The stream is still restarted once, and the mark is gone after it.
{
    local $main::INFO_ON = 1;
    cp_app_paused();
    ev('seek', '0.000');
    is(cp_mark(), 1, 'GH247-CP7: setup: the seek to 0:00 while paused set the mark');
    gh219_reset_wire();
    $C->pluginData(connectPauseTs => Time::HiRes::time() - 2);   # the Play comes later than the 1 s echo window
    $LMS->resume;
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    ev('resume', 'OLDTRK', '0.000');
    my @c = cmds();
    is(cp_hits($CP_RESTART), 1, 'GH247-CP7: the LMS Play after a change during pause restarts the stream once');
    is(scalar(grep { /^playlist play spoton:\/\/connect-\d+$/ } @c), 1, 'GH247-CP7: ... with one playlist play of a connect entry');
    is(cp_mark(), 0, 'GH247-CP7: ... and the mark is cleared');
}

# GH247-CP15 (101-08 RR1-WR-A1-3): the whole Material gesture inside 1 s: pause, Previous (the real _onPlaylistJump
# '-1', which stamps the 1 s echo window for the jump's own pause/stop), daemon seek to 0:00, Play 0.x s later. The
# jump's echo stamp does not swallow the unpause: /control/play is sent, the mark is carried, the resume restarts.
{
    local $main::INFO_ON = 1;
    cp_app_paused();
    $C->pluginData(connectPauseTs => Time::HiRes::time() - 30);
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('-1'));
    ok(Time::HiRes::time() - ($C->pluginData('connectPauseTs') || 0) < 1, 'GH247-CP15: setup: the Previous stamped the 1 s echo window');
    ev('seek', '0.000');
    is(cp_mark(), 1, 'GH247-CP15: setup: the seek to 0:00 while paused set the mark');
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    $LMS->resume;
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    is_deeply([ gh219_post_urls() ], ['/control/play'], 'GH247-CP15: an LMS Play inside 1 s of the Previous posts one /control/play');
    ok(($C->pluginData('connectChangedLmsUnpauseTs') || 0) > 0, 'GH247-CP15: ... and carries the changed-while-paused mark');
    ev('resume', 'OLDTRK', '0.000');
    my @c = cmds();
    is(cp_hits($CP_RESTART), 1, 'GH247-CP15: ... and the daemon resume restarts the stream once');
    is(scalar(grep { /^playlist play spoton:\/\/connect-\d+$/ } @c), 1, 'GH247-CP15: ... with one playlist play of a connect entry');
}
# GH247-CP16 (101-08 RR1-WR-A1-3, guard): the real echoes inside 1 s of the Previous stay suppressed - the jump's own
# `playlist stop` and `playlist pause 1` - and so does an unpause after a later stamp of the plugin's own pause/play
{
    local $main::INFO_ON = 1;
    cp_app_paused();
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('-1'));
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    Plugins::SpotOn::Connect::_onPause(pause_req('stop', undef));
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    is_deeply([ gh219_post_urls() ], [], 'GH247-CP16: the stop and the pause 1 inside 1 s of the Previous post nothing');
    is(scalar(grep { index($_, 'Suppressing _onPause echo from _connectEvent (within 1s)') >= 0 } @Slim::Utils::Log::INFO), 2, 'GH247-CP16: ... both by the echo window');
    $C->pluginData(connectPauseTs => Time::HiRes::time() + 0.001);   # a later stamp: the plugin's own pause/play
    $LMS->resume;
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    is_deeply([ gh219_post_urls() ], [], 'GH247-CP16: an unpause inside the window of a later own stamp posts nothing');
}

# GH247-CP17 (101-08 RR1-IN-A1-4): the carry is bounded by CHANGED_UNPAUSE_CARRY_S: a carry older than 5 s (LMS
# playing) restarts nothing, the resume takes the plain pause 0
{
    local $main::INFO_ON = 1;
    cp_app_paused();
    ev('seek', '0.000');
    is(cp_mark(), 1, 'GH247-CP17: setup: the seek to 0:00 while paused set the mark');
    gh219_reset_wire();
    $C->pluginData(connectPauseTs => Time::HiRes::time() - 2);
    $LMS->resume;
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    $C->pluginData(connectChangedLmsUnpauseTs => Time::HiRes::time() - 6);   # the daemon resume 6 s after the LMS Play
    @Slim::Utils::Log::INFO = ();
    ev('resume', 'OLDTRK', '0.000');
    is(cp_hits($CP_RESTART), 0, 'GH247-CP17: a carry older than 5 s writes no restart line');
    is_deeply([ cmds() ], ['pause 0'], 'GH247-CP17: ... and the resume takes the plain pause 0');
}
# GH247-CP18 (101-08 RR1-IN-A1-4): the carry needs LMS playing: a fresh carry while LMS is paused with the stream
# gone (path B) keeps the existing jumpToTime path, no restart
{
    local $main::INFO_ON = 1;
    cp_app_paused();
    $LMS->seekWhilePaused;
    ev('change', 'PREVTRK', 'OLDTRK');
    is(cp_mark(), 1, 'GH247-CP18: setup: the change while paused set the mark');
    $C->pluginData(connectChangedLmsUnpauseTs => Time::HiRes::time());
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    ev('resume', 'PREVTRK', '30.000');
    is(cp_hits($CP_RESTART), 0, 'GH247-CP18: a fresh carry with LMS paused (stream gone) writes no restart line');
    is(cp_hits('resume while LMS paused with the stream gone'), 1, 'GH247-CP18: ... and takes the existing jumpToTime path');
}
# GH247-CP19 (101-08 RR2-WR-A1-1, probe E2c): pause, Previous in Material onto the previous title, Play in Material
# BEFORE the daemon's `change` arrives (librespot sends it at TrackChanged, after the load). The LMS unpause of the
# paused session is stamped without a mark; the later change finds that stamp fresh, sets the mark, and the resume
# restarts the stream instead of the plain pause 0 (D-11: the old title's buffer).
{
    local $main::INFO_ON = 1;
    cp_app_paused();
    $C->pluginData(connectPauseTs => Time::HiRes::time() - 30);
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('-1'));
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    $LMS->resume;
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    is_deeply([ gh219_post_urls() ], ['/control/play'], 'GH247-CP19: setup: the LMS Play inside 1 s of the Previous posts one /control/play');
    is(cp_mark(), 0, 'GH247-CP19: setup: no mark yet (the change has not arrived)');
    ev('change', 'PREVTRK', 'OLDTRK');
    is(cp_mark(), 1, 'GH247-CP19: a change arriving after the LMS Play of the paused session sets the mark');
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    ev('resume', 'PREVTRK', '0.000');
    my @c = cmds();
    is(cp_hits($CP_RESTART), 1, 'GH247-CP19: ... and the daemon resume restarts the stream once');
    is(scalar(grep { /^playlist play spoton:\/\/connect-\d+$/ } @c), 1, 'GH247-CP19: ... with one playlist play of a connect entry');
    is(scalar(grep { $_ eq 'pause 0' } @c), 0, 'GH247-CP19: ... and no pause 0 (no strm-u of the old buffer)');
}
# GH247-CP20 (101-08 RR2-WR-A1-1, probe E2): the same with the daemon's seek to 0:00 arriving after the LMS Play
{
    local $main::INFO_ON = 1;
    cp_app_paused();
    $C->pluginData(connectPauseTs => Time::HiRes::time() - 30);
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('-1'));
    gh219_reset_wire();
    $LMS->resume;
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    is(cp_mark(), 0, 'GH247-CP20: setup: no mark before the seek');
    ev('seek', '0.000');
    is(cp_mark(), 1, 'GH247-CP20: a seek to 0:00 arriving after the LMS Play of the paused session sets the mark');
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    ev('resume', 'OLDTRK', '0.000');
    my @c = cmds();
    is(cp_hits($CP_RESTART), 1, 'GH247-CP20: ... and the daemon resume restarts the stream once');
    is(scalar(grep { $_ eq 'pause 0' } @c), 0, 'GH247-CP20: ... and sends no pause 0');
}
# GH247-CP21 (101-08 RR2-WR-A1-1, guard): the unpause stamp counts for CHANGED_UNPAUSE_CARRY_S only, and only for a
# real change: a change 6 s after the LMS Play, and a same-title change or a seek to the pause position right after
# it, set no mark; the resume takes the plain pause 0
for my $case (['stale change', sub { $C->pluginData(connectChangedLmsUnpauseTs => Time::HiRes::time() - 6); ev('change', 'PREVTRK', 'OLDTRK') }, 'PREVTRK'],
              ['same title',   sub { ev('change', 'OLDTRK', 'OLDTRK') }, 'OLDTRK'],
              ['same position', sub { ev('seek', '42.000') }, 'OLDTRK']) {
    my ($label, $act, $resumeTrk) = @$case;
    local $main::INFO_ON = 1;
    cp_app_paused();
    $C->pluginData(connectPauseTs => Time::HiRes::time() - 30);
    $LMS->resume;
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    $act->();
    is(cp_mark(), 0, "GH247-CP21 ($label): no mark after the LMS Play");
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    ev('resume', $resumeTrk, '42.000');
    is(cp_hits($CP_RESTART), 0, "GH247-CP21 ($label): ... and the resume writes no restart line");
}
# GH247-CP22 (101-08 RR2-IN-A1-2): the jump stamp exempts only the user's Play after a Previous (-1 or +0) of a PAUSED
# session. Previous while playing (probe E5) and Next while paused (probe E4: the jump resumes the session itself)
# keep the 1 s echo window for an unpause; +0 while paused (Material's previous button >= 5 s into the title) is exempt
for my $case (['-1 while playing', 0, '-1', []],
              ['+1 while paused',  1, '+1', []],
              ['+0 while paused',  1, '+0', ['/control/play']]) {
    my ($label, $paused, $idx, $want) = @$case;
    local $main::INFO_ON = 1;
    if ($paused) { cp_app_paused(); } else { gh219_setup(); $C->pluginData(eventTrackUri => 'spotify:track:OLDTRK'); }
    $C->pluginData(connectPauseTs => Time::HiRes::time() - 30);
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req($idx));
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    $LMS->resume if $paused;
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    is_deeply([ gh219_post_urls() ], $want, "GH247-CP22 ($label): an unpause inside 1 s of the jump posts " . (@$want ? 'one /control/play' : 'nothing'));
}
# GH247-CP23 (101-08 RR2-IN-A1-3): the item at the pause is unknown (no eventTrackUri when the pause was stamped): a
# change still marks
{
    local $main::INFO_ON = 1;
    cp_app_paused();
    $C->pluginData(connectPausedAt => { pos => 42, track => '' });
    ev('change', 'PREVTRK', 'OLDTRK');
    is(cp_mark(), 1, 'GH247-CP23: a change while paused with an unknown pause item sets the changed-while-paused mark');
}
# GH247-CP24 (101-08 RR3-WR-A1-1, guard): the unpause stamp is cleared at the daemon's resume. Pause, Play in LMS,
# the daemon's resume, then a Next in the app (or a natural title end) inside CHANGED_UNPAUSE_CARRY_S: the change
# finds a playing session and no window, so it sets no mark (a surviving stamp would mark it, and the next pause and
# play would restart the stream instead of the plain pause 0)
{
    local $main::INFO_ON = 1;
    cp_app_paused();
    $C->pluginData(connectPauseTs => Time::HiRes::time() - 30);
    $LMS->resume;
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    ev('resume', 'OLDTRK', '42.000');
    ev('change', 'NEXTTRK', 'OLDTRK');
    is(cp_mark(), 0, 'GH247-CP24: a change after the daemon resume of the LMS Play sets no mark (the stamp went with the resume)');
}
# GH247-CP25 (101-08 RR3-WR-A1-1, guard): only an unpause of the PAUSED session is stamped. An unpause that reaches
# _onPause while the session plays (a rebuffer-end _Resume) opens no window: a title change right after it sets no mark
{
    local $main::INFO_ON = 1;
    gh219_setup();
    $C->pluginData(eventTrackUri => 'spotify:track:OLDTRK');
    $C->pluginData(connectPauseTs => Time::HiRes::time() - 30);
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    ev('change', 'NEXTTRK', 'OLDTRK');
    is(cp_mark(), 0, 'GH247-CP25: a change after an unpause of the playing session sets no mark (no stamp, no window)');
}
# GH247-CP26 (101-08 RR4-IN-A1-1, the mark arm of the unpause stamp): a second unpause while the mark is set re-stamps.
# Pause, Previous in the app (change: mark), Play in LMS (stamp), then a rebuffer-end _Resume of the playing session
# more than 5 s later while the daemon still loads: the mark arm stamps again, so the daemon's resume still restarts
# the stream (without it the carry would have ended 5 s after the first Play)
{
    local $main::INFO_ON = 1;
    cp_app_paused();
    ev('change', 'PREVTRK', 'OLDTRK');
    is(cp_mark(), 1, 'GH247-CP26: setup: the change while paused set the mark');
    $C->pluginData(connectPauseTs => Time::HiRes::time() - 2);
    $LMS->resume;
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    $C->pluginData(connectChangedLmsUnpauseTs => Time::HiRes::time() - 6);   # the first Play's stamp 6 s old
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));               # the second unpause (rebuffer end)
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    ev('resume', 'PREVTRK', '0.000');
    is(cp_hits($CP_RESTART), 1, 'GH247-CP26: a second unpause while the mark is set re-stamps: the daemon resume restarts the stream once');
}

# ------------------------------------------------------------
# 101-08 SM247-FIX (the sibling of 55f0958c, debug session sm247-pending-seek-dropped, Evidence 19:02): a relinked
# title has two ids under librespot. A reload of the paused title (the app plays it again) arrives as
# `change <loaded id> <title id>` (TrackChanged, the loaded file) and right after it `change <title id> <loaded id>`
# plus `resume` (Playing, the title id; connect.rs handle_track_changed and the Playing arm). The paused item
# (connectPausedAt, eventTrackUri) is the title id. A title that is not relinked sends no change at all (same id),
# so the pair must not leave the changed-while-paused mark either: the resume keeps the plain pause 0 (101-08
# RR6-WR-A1-2: only when it resumes within SEEK_THRESHOLD of the pause position, see CP27).
# The ids of the rig title (sm247: 4uLU6hMCjMI75M1A2tKUQC relinked to 0yNttAVwMr39qyODHNIkrY).
# ------------------------------------------------------------
my ($CP_TITLE, $CP_LOADED) = ('4uLU6hMCjMI75M1A2tKUQC', '0yNttAVwMr39qyODHNIkrY');
sub cp_relinked_paused {
    cp_app_paused();
    $C->pluginData(eventTrackUri => "spotify:track:$CP_TITLE");
    $C->pluginData(connectPausedAt => { pos => 42, track => "spotify:track:$CP_TITLE" });
    return;
}
my $CP_WITHDRAWN = 'changed-while-paused mark withdrawn (';

# GH247-CP27: the reload pair of the paused relinked title, then the resume. 101-08 RR6-WR-A1-2: the withdrawal is
# provisional, the resume's position decides: a reload at the pause position (0:42, within SEEK_THRESHOLD) takes the
# plain pause 0; a reload with play from 0:00 (the user taps the same title in the app: change, change, resume 0.000)
# is a changed position (D-11) and restarts the stream as before the withdrawal. 2.5 s and 3.5 s off pin the
# threshold from both sides.
for my $case (['at the pause position', '42.000', 0], ['2.5 s after the pause position', '44.500', 0],
              ['3.5 s after the pause position', '45.500', 1], ['at 0:00', '0.000', 1]) {
    my ($name, $pos, $restart) = @$case;
    local $main::INFO_ON = 1;
    cp_relinked_paused();
    ev('change', $CP_LOADED, $CP_TITLE);
    ev('change', $CP_TITLE, $CP_LOADED);
    is(cp_mark(), 0, "GH247-CP27 ($name): the reload pair of a paused relinked title (change <loaded> <title>, change <title> <loaded>) leaves no changed-while-paused mark");
    is(cp_hits($CP_WITHDRAWN), 1, "GH247-CP27 ($name): ... with one withdrawn INFO line naming the player");
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    ev('resume', $CP_TITLE, $pos);
    is(cp_hits($CP_RESTART), $restart, "GH247-CP27 ($name): ... the resume at $pos writes $restart restart line(s)");
    if ($restart) {
        my @c = cmds();
        ok((grep { m{^playlist play spoton://connect-\d+$} } @c), "GH247-CP27 ($name): ... and restarts the stream via playlist play spoton://connect-<ts>");
        ok(!(grep { $_ eq 'pause 0' } @c), "GH247-CP27 ($name): ... not the plain pause 0");
    }
    else {
        is_deeply([ cmds() ], ['pause 0'], "GH247-CP27 ($name): ... and takes the plain pause 0");
    }
    is(cp_mark(), 0, "GH247-CP27 ($name): ... and no mark is left after the resume");
}
# GH247-CP28 (guard, A1 D-11 on the relinked path): the change after the loaded id names ANOTHER title: the mark stays
# and the resume restarts the stream; that change decided, so a later change back to the paused title keeps it too
{
    local $main::INFO_ON = 1;
    cp_relinked_paused();
    ev('change', $CP_LOADED, $CP_TITLE);
    ev('change', 'PREVTRK', $CP_LOADED);
    is(cp_mark(), 1, 'GH247-CP28: a change to another title after the loaded id keeps the changed-while-paused mark');
    ev('change', $CP_TITLE, 'PREVTRK');
    is(cp_mark(), 1, 'GH247-CP28: ... and a later change back to the paused title keeps it (the change after the loaded id decided)');
    is(cp_hits($CP_WITHDRAWN), 0, 'GH247-CP28: ... no withdrawn line');
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    ev('resume', $CP_TITLE, '0.000');
    is(cp_hits($CP_RESTART), 1, 'GH247-CP28: ... and the resume restarts the stream once');
}
# GH247-CP29 (guard): the title id must follow inside CHANGE_MARK_RELINK_WAIT_S of the loaded id: 0.5 s before the end
# of the wait it withdraws the mark, 0.5 s after it the mark stays
for my $case ([ 'inside', -0.5, 0 ], [ 'outside', 0.5, 1 ]) {
    my ($name, $off, $want) = @$case;
    local $main::INFO_ON = 1;
    cp_relinked_paused();
    ev('change', $CP_LOADED, $CP_TITLE);
    my $at = $C->pluginData('connectPausedAt');
    ok(ref $at && ref $at->{relink}, "GH247-CP29 ($name): setup: the change to the loaded id waits for the title id");
    $at->{relink}{at} = Time::HiRes::time() - Plugins::SpotOn::Connect::CHANGE_MARK_RELINK_WAIT_S() - $off if ref $at && ref $at->{relink};
    ev('change', $CP_TITLE, $CP_LOADED);
    is(cp_mark(), $want, "GH247-CP29 ($name): the title id " . abs($off) . ' s ' . ($off < 0 ? 'before' : 'after') . " the end of the wait leaves the mark at $want");
}
# GH247-CP30 (guard): a seek away from the pause position is a second reason: before the loaded id or after it, the
# reload pair does not withdraw the mark the seek set
{
    local $main::INFO_ON = 1;
    cp_relinked_paused();
    ev('seek', '0.000');
    ev('change', $CP_LOADED, $CP_TITLE);
    ev('change', $CP_TITLE, $CP_LOADED);
    is(cp_mark(), 1, 'GH247-CP30: a seek to 0:00 BEFORE the reload pair keeps the changed-while-paused mark');
    cp_relinked_paused();
    ev('change', $CP_LOADED, $CP_TITLE);
    ev('seek', '0.000');
    ev('change', $CP_TITLE, $CP_LOADED);
    is(cp_mark(), 1, 'GH247-CP30: a seek to 0:00 BETWEEN the two changes of the reload pair keeps the mark');
    is(cp_hits($CP_WITHDRAWN), 0, 'GH247-CP30: ... no withdrawn line');
    cp_relinked_paused();
    ev('change', $CP_TITLE, $CP_LOADED);   # names the paused title: sets no mark, so nothing waits
    ev('seek', '0.000');
    ev('change', $CP_TITLE, $CP_LOADED);
    is(cp_mark(), 1, 'GH247-CP30: a seek after a change that set no mark keeps the mark at the next change to the title');
}

# GH247-CP8 (101-08 A1-CR-02, guard): pause with nothing changed, then Play in Material: no restart
{
    local $main::INFO_ON = 1;
    cp_app_paused();
    gh219_reset_wire();
    $C->pluginData(connectPauseTs => Time::HiRes::time() - 2);   # the Play comes later than the 1 s echo window
    $LMS->resume;
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    ev('resume', 'OLDTRK', '42.000');
    my @c = cmds();
    is(cp_hits($CP_RESTART), 0, 'GH247-CP8: an LMS Play with nothing changed writes no restart line');
    is(scalar(grep { /^playlist play / } @c), 0, 'GH247-CP8: ... and issues no playlist play');
}

# GH247-CP3: pause with nothing changed, then the app play: the plain strm-u unpause stays
{
    local $main::INFO_ON = 1;
    cp_app_paused();
    ev('resume', 'OLDTRK', '42.000');
    is_deeply([ cmds() ], ['pause 0'], 'GH247-CP3: an unchanged pause resumes with the plain pause 0 only');
    is(cp_hits($CP_RESTART), 0, 'GH247-CP3: ... and writes no restart line');
    is(cp_mark(), 0, 'GH247-CP3: ... and no changed-while-paused mark is set');
}

# GH247-CP4: paused with the stream gone (path B), a change, then the app play: the existing jumpToTime path
{
    local $main::INFO_ON = 1;
    cp_app_paused();
    $LMS->seekWhilePaused;
    ev('change', 'PREVTRK', 'OLDTRK');
    gh219_reset_wire();
    ev('resume', 'PREVTRK', '30.000');
    is_deeply([ cmds() ], ['pause 0'], 'GH247-CP4: stream gone: the resume keeps the plain pause 0 (no new restart branch)');
    is(cp_hits($CP_RESTART), 0, 'GH247-CP4: ... writes no restart line');
    is(cp_hits('resume while LMS paused with the stream gone'), 1, 'GH247-CP4: ... and takes the existing jumpToTime path');
}

# GH247-CP5: the mark is cleared by the resume, by a session end and by a new start; a second resume plain
{
    local $main::INFO_ON = 1;
    cp_app_paused();
    ev('seek', '0.000');
    ev('resume', 'OLDTRK', '0.000');
    is(cp_mark(), 0, 'GH247-CP5: the restarting resume clears the mark');
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    ev('resume', 'OLDTRK', '0.000');
    is_deeply([ cmds() ], ['pause 0'], 'GH247-CP5: a second resume after the restart takes the plain pause 0');
    is(cp_hits($CP_RESTART), 0, 'GH247-CP5: ... with no second restart line');

    cp_app_paused();
    ev('seek', '0.000');
    is(cp_mark(), 1, 'GH247-CP5: setup: the seek while paused set the mark');
    ev('stop', 'inactive');
    is(cp_mark(), 0, 'GH247-CP5: the session end clears the mark');

    cp_app_paused();
    ev('change', 'PREVTRK', 'OLDTRK');
    is(cp_mark(), 1, 'GH247-CP5: setup: the change while paused set the mark');
    ev('start', 'NEWSESSTRK');
    is(cp_mark(), 0, 'GH247-CP5: a new start clears the mark');
}

# GH247-CP6: a seek while paused to the pause position (within SEEK_THRESHOLD) sets no mark
{
    local $main::INFO_ON = 1;
    cp_app_paused();
    ev('seek', '42.500');
    is(cp_hits($CP_SET), 0, 'GH247-CP6: a seek to the pause position while paused writes no mark line');
    is(cp_mark(), 0, 'GH247-CP6: ... sets no mark');
    gh219_reset_wire();
    ev('resume', 'OLDTRK', '42.500');
    is_deeply([ cmds() ], ['pause 0'], 'GH247-CP6: ... and the resume keeps the plain pause 0');
}
# GH247-CP9 (101-08 A1-WR-05): the pause position is the one stamped at the pause (connectPausedAt), not LMS's time
# now: paused at 0:42, LMS's time then reads 0:00 (a seek's startOffset adjust), a daemon seek back to 0:42 sets no mark
{
    local $main::INFO_ON = 1;
    cp_app_paused();
    is(ref($C->pluginData('connectPausedAt')) || 0, 'HASH', 'GH247-CP9: setup: the app pause stamps the pause position and item');
    $Slim::Player::Source::SONGTIME = 0;
    ev('seek', '42.000');
    is(cp_mark(), 0, 'GH247-CP9: a seek back to the stamped pause position sets no mark although LMS time reads 0:00');
    $Slim::Player::Source::SONGTIME = 42;
}
# GH247-CP10: a change to the SAME item while paused (the item stamped at the pause) sets no mark
{
    local $main::INFO_ON = 1;
    cp_app_paused();
    ev('change', 'OLDTRK', 'OLDTRK');
    is(cp_mark(), 0, 'GH247-CP10: a same-item change while paused sets no changed-while-paused mark');
}
# GH247-CP14 (101-08 RR1-WR-A1-1): an episode paused (eventTrackUri flipped to spotify:episode:<id>, stamped at the
# pause); librespot's `change` carries the bare id: the same id sets no mark, another id sets it
{
    local $main::INFO_ON = 1;
    cp_app_paused();
    $C->pluginData(connectPausedAt => { pos => 42, track => 'spotify:episode:EPI247' });
    ev('change', 'EPI247', 'EPI247');
    is(cp_mark(), 0, 'GH247-CP14: a same-id change on a paused episode sets no changed-while-paused mark');
    ev('change', 'OTHEREP', 'EPI247');
    is(cp_mark(), 1, 'GH247-CP14: ... a change to another id on the paused episode sets it');
}
# GH247-CP11: the LMS pause (Material) stamps the pause position too; a seek back to it sets no mark
{
    local $main::INFO_ON = 1;
    gh219_setup();
    $C->pluginData(eventTrackUri => 'spotify:track:OLDTRK');
    $Slim::Player::Source::SONGTIME = 42;
    $C->pluginData(connectPausedAt => 0);
    $C->pluginData(connectPauseTs => 1);
    $LMS->pause;
    gh219_deliver();
    is(ref($C->pluginData('connectPausedAt')) || 0, 'HASH', 'GH247-CP11: the LMS pause stamps the pause position and item');
    $Slim::Player::Source::SONGTIME = 0;
    ev('seek', '42.000');
    is(cp_mark(), 0, 'GH247-CP11: ... and a seek back to it sets no mark although LMS time reads 0:00');
    $Slim::Player::Source::SONGTIME = 42;
}
# GH247-CP13: the other sites that remember the session pause stamp the pause position too: the app pause inside
# the start grace, the paused start (never started, stuck rebuffer)
{
    local $main::INFO_ON = 1;
    gh219_setup();
    $C->pluginData(connectPausedAt => 0);
    $C->pluginData(connectStartTime => Time::HiRes::time());
    $LMS->{ps} = 'BUFFERING';
    ev('stop');
    is($C->pluginData('connectSessionPaused') // 0, 1, 'GH247-CP13: setup: the app pause inside the start grace is remembered');
    is(ref($C->pluginData('connectPausedAt')) || 0, 'HASH', 'GH247-CP13: ... and stamps the pause position and item');
}
for my $case (['never started', undef], ['stuck rebuffer', 2]) {
    my ($label, $buf) = @$case;
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    local *LmsModel::buffering = sub { $buf } if defined $buf;
    gd_guard_stop();
    is(gd_mark(), 1, "GH247-CP13 (paused start, $label): setup: the guard stop ran");
    is(ref($C->pluginData('connectPausedAt')) || 0, 'HASH', "GH247-CP13 (paused start, $label): the paused start stamps the pause position and item");
}
# GH247-CP12: a seek and a change while PLAYING set no mark ("set only while paused"): the later unchanged pause
# resumes with the plain pause 0
for my $case (['seek', sub { ev('seek', '10.000') }, '10.000', 'OLDTRK'],
              ['change', sub { ev('change', 'NEXTTRK', 'OLDTRK') }, '0.000', 'NEXTTRK']) {
    my ($label, $act, $resumePos, $resumeTrk) = @$case;
    local $main::INFO_ON = 1;
    gh219_setup();
    $C->pluginData(eventTrackUri => 'spotify:track:OLDTRK');
    $C->pluginData(connectPausedAt => 0);
    $Slim::Player::Source::SONGTIME = 42;
    $act->();
    is(cp_mark(), 0, "GH247-CP12 ($label): a $label while playing sets no changed-while-paused mark");
    $Slim::Player::Source::SONGTIME = $resumePos + 0;
    ev('stop');
    gh219_apply_sent();
    gh219_deliver();
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    ev('resume', $resumeTrk, $resumePos);
    is_deeply([ cmds() ], ['pause 0'], "GH247-CP12 ($label): ... the unchanged pause after it resumes with the plain pause 0");
    is(cp_hits($CP_RESTART), 0, "GH247-CP12 ($label): ... and writes no restart line");
    $Slim::Player::Source::SONGTIME = 42;
}
$Slim::Player::Source::SONGTIME = 0;

# ------------------------------------------------------------
# 101-07 (GH #236, D-15): after ONE Material Previous (LMS `jump -1` -> /control/prev, the daemon seeks to
# 0:00) LMS's own time is right (D15_101 reading=lms_time_right); the status push is the late part. The
# plugin re-announces the position once more when the offset is final (one more `['newmetadata']`), and
# never through a request it subscribes to (`time`, `playlist pause`, `playlist newsong`).
# ------------------------------------------------------------
sub pb_newmeta { return scalar grep { ref $_->[1] eq 'ARRAY' && join(' ', @{ $_->[1] }) eq 'newmetadata' } @Slim::Control::Request::NOTIFIED; }
sub pb_reentry {
    my @n = grep { my $a = join(' ', @{ $_->[1] || [] }); $a =~ /^(?:time\b|playlist (?:pause|newsong)\b)/ } @Slim::Control::Request::NOTIFIED;
    my @s = grep { /^(?:time\b|playlist (?:pause|newsong)\b)/ } cmds();
    return scalar(@n) + scalar(@s);
}
sub pb_fire_renotify {
    my $cb = Plugins::SpotOn::Connect->can('_posbarRenotify');
    my @due = $cb ? grep { $_->[2] == $cb } @Slim::Utils::Timers::TIMERS : ();
    @Slim::Utils::Timers::TIMERS = grep { !$cb || $_->[2] != $cb } @Slim::Utils::Timers::TIMERS;
    $_->[2]->($_->[0]) for @due;
    return scalar(@due);
}

# GH236-PB1: one Material Previous while playing: the seek's newmetadata, then exactly one more once the offset is final
# GH236-PB2: ... and no request the plugin subscribes to
{
    local $main::INFO_ON = 1;
    connect_player();
    $C->{elapsed} = 30;
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('-1'));
    is(scalar(grep { $_->{url} =~ m{/control/prev$} } posts()), 1, 'GH236-PB1: setup: jump -1 posts /control/prev');
    @Slim::Utils::Log::INFO = ();
    ev('seek', '0.000');
    is($C->playingSong->startOffset, -30, 'GH236-PB1: the seek after the Previous sets startOffset = 0 - elapsed');
    is(pb_newmeta(), 1, 'GH236-PB1: ... with the one immediate newmetadata');
    is(pb_fire_renotify(), 1, 'GH236-PB1: one re-announce is armed for when the offset is final');
    is(pb_newmeta(), 2, 'GH236-PB1: ... which sends exactly one more newmetadata');
    is(pb_fire_renotify(), 0, 'GH236-PB1: ... and nothing is armed after it (one per Previous)');
    is(pb_newmeta(), 2, 'GH236-PB1: ... so the total stays two');
    is(pb_reentry(), 0, 'GH236-PB2: no time, playlist pause or playlist newsong request or notification (no re-entry into _onSeek, _onPause, _onNewSong)');
}

# GH236-PB3: a plain stream-mode seek (no Previous) keeps the phase-base behaviour
{
    connect_player();
    $C->{elapsed} = 10;
    ev('seek', '42.000');
    is($C->playingSong->startOffset, 32, 'GH236-PB3: a plain seek sets startOffset = position - elapsed as before');
    is(pb_newmeta(), 1, 'GH236-PB3: ... with exactly one newmetadata');
    is(pb_fire_renotify(), 0, 'GH236-PB3: ... and no re-announce is armed');
    is(pb_reentry(), 0, 'GH236-PB3: ... and no re-entering request');
}

# GH236-PB4 (101-08 A1-WR-05): a seek 6 s after the Previous is outside the 5 s window: no re-announce
{
    connect_player();
    $C->{elapsed} = 30;
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('-1'));
    $C->pluginData(connectPrevSentTs => Time::HiRes::time() - 6);
    ev('seek', '0.000');
    is(pb_fire_renotify(), 0, 'GH236-PB4: a seek 6 s after the Previous arms no re-announce (PREV_SEEK_WINDOW_S)');
}
# GH236-PB5: one re-announce per Previous: a second seek after the re-announce fired arms nothing
{
    connect_player();
    $C->{elapsed} = 30;
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('-1'));
    ev('seek', '0.000');
    is(pb_fire_renotify(), 1, 'GH236-PB5: setup: the seek after the Previous arms one re-announce, fired');
    ev('seek', '20.000');
    is(pb_fire_renotify(), 0, 'GH236-PB5: a second seek after the re-announce (still inside 5 s) arms none');
}
# GH236-PB6: a second seek inside the window before the re-announce fired moves it: still exactly one armed
{
    connect_player();
    $C->{elapsed} = 30;
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('-1'));
    ev('seek', '0.000');
    ev('seek', '0.500');
    is(pb_fire_renotify(), 1, 'GH236-PB6: two seeks inside the window before it fired leave exactly one re-announce armed');
}
# GH236-PB7..PB9 (101-08 A1-IN-01): the Previous stamp is written only for a sent /control/prev under the claim gate with
# the claim held - never on the stale pass-through, never when the send failed, never for a role without the gate
{
    stale_connect_stream();
    $C->pluginData(connectPrevSentTs => 0);
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('-1'));
    is(scalar(grep { $_->{url} =~ m{/control/prev$} } posts()), 1, 'GH236-PB7: setup: the stale pass-through posts /control/prev');
    ok(!$C->pluginData('connectPrevSentTs'), 'GH236-PB7: a Previous on the stale pass-through (no claim) writes no Previous stamp');
}
{
    connect_player();
    $C->{elapsed} = 30;
    no warnings 'redefine';
    local *Plugins::SpotOn::Backend::Librespot::_sendControlCommand = sub { return 0 };
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('-1'));
    ok(!$C->pluginData('connectPrevSentTs'), 'GH236-PB8: a Previous whose /control/prev could not be sent (down) writes no Previous stamp');
}
{
    package PB9Role;
    sub new { return bless { sent => [] }, shift; }
    sub capabilities { return { connectClaimGate => 0 }; }
    sub capabilitiesDefault { return { samplesize => 32 }; }
    sub state { return { mode => 'connect' }; }
    sub control { my ($s, $verb) = @_; push @{ $s->{sent} }, $verb; return 'ok'; }
    package main;
    connect_player();
    my $role = PB9Role->new;
    no warnings 'redefine';
    local *Plugins::SpotOn::Unified::DaemonManager::backendFor = sub { $role };
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('-1'));
    is_deeply($role->{sent}, ['skip_prev'], 'GH236-PB9: setup: a role without connectClaimGate gets skip_prev');
    ok(!$C->pluginData('connectPrevSentTs'), 'GH236-PB9: ... and writes no Previous stamp (the re-announce is the librespot role only)');
}

# GH247-GD10 (101-08 A1-WR-05): the guard-stop mark goes at the daemon's resume, at a new start and at the session end
for my $case (['resume', sub { ev('resume', 'TRK247', '0.000') }],
              ['start', sub { ev('start', 'NEWSESSTRK') }],
              ['session_end', sub { ev('stop', 'inactive') }]) {
    my ($label, $act) = @$case;
    local $main::INFO_ON = 1;
    no warnings 'redefine';
    local *Slim::Player::Source::playmode = \&gh250_playmode;
    local *Slim::Player::Source::playingSongIndex = sub { 0 };
    gd_guard_stop();
    is(gd_mark(), 1, "GH247-GD10 ($label): setup: the guard stop set the mark");
    @Slim::Utils::Log::INFO = ();
    $act->();
    is(gd_mark(), 0, "GH247-GD10 ($label): the $label clears the guard-stop mark");
    is(scalar(grep { index($_, "guard-stop mark cleared ($label)") >= 0 } @Slim::Utils::Log::INFO), 1, "GH247-GD10 ($label): ... with reason $label");
}

# GH247-N1 (regression pin; _onLmsPlay is not called, there is no play command): an app-side change after
# a paused seek posts no play
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    ev('change', 'NEWTRK', 'OLDTRK');
    gh219_deliver();
    is(scalar(grep { $_ eq '/control/play' } gh219_post_urls()), 0, 'GH247-N1: a change event after a paused seek posts no /control/play');
}

# GH247-P1: a player that reports no track start reads PLAYING at delivery: silent (the documented limit)
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    gh247_play(gh247_req('play'), 'resumeAfterSeek', 1);
    is_deeply([ gh219_post_urls() ], [], 'GH247-P1: play that reads PLAYING at delivery posts nothing');
    is(gh247_info_hits(), 0, 'GH247-P1: ... and writes no GH #247 INFO line');
}

# GH247-C1: _onPause ends the paused-seek mark on pause and on unpause
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    is($C->pluginData('connectPausedSeek'), 1, 'GH247-C1 precondition: the paused seek set the mark');
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    is($C->pluginData('connectPausedSeek'), 0, 'GH247-C1: playlist pause 1 clears the paused-seek mark');
    gh247_paused_seek(30);
    is($C->pluginData('connectPausedSeek'), 1, 'GH247-C1 precondition: a second paused seek sets it again');
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    is($C->pluginData('connectPausedSeek'), 0, 'GH247-C1: playlist pause 0 clears the paused-seek mark');
}

# GH247-G1..G4 (review WR-02): the four gates of _onLmsPlay that no other cell pins, each from the
# forwarding state (paused seek done, LMS BUFFERING after the re-open: B1 posts one play from exactly there).
# Mutants M5-M8 delete one tagged line each (isCommand, connect, session, live gate); M9 (96.4 D-01) is run by
# the cell at the end of this file (a mutated copy of Connect.pm in a child run).
# GH247-G1 was one cell "claim released posts nothing" (96.3). User decision 2026-12-08 (96.3-REVIEW WR-01, 96.4 D-01)
# turned it around: with the Connect claim gone and the paused-seek mark set, LMS re-opened the stream (BUFFERING) and
# the daemon is the authority (409 -> Backend::Librespot ejects and pulls the session back, as for GH #159/#223), so
# the play is sent once. Without the mark nothing is sent (G1b); LMS still PAUSED sends nothing.
# G1a: session ended (connectSessionPaused 0), G1c: session moved away (flag still 1), G1b: no mark.
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    $CONNECT->releaseConnectClaim($C, 'test');
    $C->pluginData(connectSessionPaused => 0);
    $C->pluginData(connectPausedSeek => 1);
    gh247_play(gh247_req('play'), 'resumeAfterSeek');
    is_deeply([ gh219_post_urls() ], ['/control/play'], '96.4 D-01 G1a: claim released, session ended, paused-seek mark set: play posts exactly /control/play');
    is(gh247_info_hits(), 0, '96.4 D-01 G1a: ... and writes no GH #247 forwarding INFO line');
    is(gh247_stale_hits(), 1, '96.4 D-01 G1a: ... but exactly one stale INFO line with the player id');
    is($C->pluginData('connectPausedSeek'), 0, '96.4 D-01 G1a: ... and the paused-seek mark is cleared');
}
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    $CONNECT->releaseConnectClaim($C, 'test');
    $C->pluginData(connectSessionPaused => 0);
    $C->pluginData(connectPausedSeek => 0);
    gh247_play(gh247_req('play'), 'resumeAfterSeek');
    is_deeply([ gh219_post_urls() ], [], '96.4 D-01 G1b: claim released, no paused-seek mark: posts nothing');
    is(gh247_stale_hits(), 0, '96.4 D-01 G1b: ... and writes no stale INFO line');
}
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    $CONNECT->releaseConnectClaim($C, 'test');
    $C->pluginData(connectSessionPaused => 1);
    $C->pluginData(connectPausedSeek => 1);
    gh247_play(gh247_req('play'), 'resumeAfterSeek');
    is_deeply([ gh219_post_urls() ], ['/control/play'], '96.4 D-01 G1c: claim released, session flag still paused, mark set: play posts exactly /control/play');
    is(gh247_stale_hits(), 1, '96.4 D-01 G1c: ... with exactly one stale INFO line');
}
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    $CONNECT->releaseConnectClaim($C, 'test');
    $C->pluginData(connectSessionPaused => 0);
    $C->pluginData(connectPausedSeek => 1);
    gh247_play(gh247_req('play'), 'none');   # LMS is still PAUSED at delivery (no resume transition)
    is_deeply([ gh219_post_urls() ], [], '96.4 D-01 paused: stale case but LMS still PAUSED at delivery posts nothing');
    is(gh247_stale_hits(), 0, '96.4 D-01 paused: ... and writes no stale INFO line');
}
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    $C->pluginData(connectSessionPaused => 0);
    gh247_play(gh247_req('play'), 'resumeAfterSeek');
    is_deeply([ gh219_post_urls() ], [], 'GH247-G2: session not paused (connectSessionPaused 0) posts nothing');
    is(gh247_info_hits(), 0, 'GH247-G2: ... and writes no GH #247 INFO line');
}
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    $LMS->{song} = MockSong->new(url => 'spoton://track:0tk8p69r1Ed2OuqiXxHdAQ', info => {});
    gh247_play(gh247_req('play'), 'resumeAfterSeek');
    is_deeply([ gh219_post_urls() ], [], 'GH247-G3: playing song is not a live Connect entry: posts nothing');
    is(gh247_info_hits(), 0, 'GH247-G3: ... and writes no GH #247 INFO line');
}
{
    # LMS calls the listener for every `playlist pause` notification too (unanchored word match, Request.pm:2398-2415)
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    gh247_play(Test::Req->new(client => $C, cmd => ['playlist', 'pause'], params => { _newvalue => 0 }), 'resumeAfterSeek');
    is_deeply([ gh219_post_urls() ], [], 'GH247-G4: a `playlist pause 0` request handed to _onLmsPlay posts nothing');
    is(gh247_info_hits(), 0, 'GH247-G4: ... and writes no GH #247 INFO line');
}

# 96.4 D-02 (96.3-REVIEW IN-01): the paused-seek mark lives from a paused seek to the play, pause, stop, resume or
# start that ends it. `pause 1` is never a play (returns early in _onLmsPlay), `stop inactive` keeps the mark (the
# stale forward of D-01 needs it), an app resume and a Connect start clear it through one setter.
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    gh247_play(gh247_req('pause', 1), 'resumeAfterSeek');   # LMS reads BUFFERING at delivery: only the pause gate stops it
    is_deeply([ gh219_post_urls() ], [], '96.4 D-02 pause 1: pause 1 never forwards a play (claim held, LMS BUFFERING)');
    is($C->pluginData('connectPausedSeek'), 1, '96.4 D-02 pause 1: ... and the paused-seek mark stays set');
    $CONNECT->releaseConnectClaim($C, 'test');
    gh247_play(gh247_req('pause', 1), 'none');
    is_deeply([ gh219_post_urls() ], [], '96.4 D-02 pause 1: ... also in the stale case (claim gone)');
    is($C->pluginData('connectPausedSeek'), 1, '96.4 D-02 pause 1: ... the mark still set');
}
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    is($C->pluginData('connectPausedSeek'), 1, '96.4 D-02 stop inactive precondition: the paused seek set the mark');
    ev('stop', 'inactive');
    is($C->pluginData('connectSessionPaused'), 0, '96.4 D-02 stop inactive: the session pause flag is dropped');
    is($C->pluginData('connectPausedSeek'), 1, '96.4 D-02 stop inactive: ... but the paused-seek mark stays (the stale forward needs it)');
}
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    ev('resume', 'TRK401', '12.5');
    is($C->pluginData('connectPausedSeek'), 0, '96.4 D-02 resume: an app resume after a paused seek clears the mark');
}
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    ev('start', 'TRK402');
    is($C->pluginData('connectPausedSeek'), 0, '96.4 D-02 start: a new Connect start after a paused seek clears the mark');
}

# GH247-O1/O2 (review IN-04): the forwarding line is written before the send; the outcome of control('play') gets its own INFO line
# (`ok` or `down`), so a user log never reads a forward that did not leave
sub gh247_outcome_lines {
    my $id = $C->id;
    return grep { index($_, 'LMS play on paused Connect session - control(play) -> ') >= 0 && index($_, $id) >= 0 } @Slim::Utils::Log::INFO;
}
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    gh247_play(gh247_req('play'), 'resumeAfterSeek');
    my @o = gh247_outcome_lines();
    is(scalar(@o), 1, 'GH247-O1: the forward writes exactly one outcome INFO line');
    like($o[0] // '', qr/control\(play\) -> ok \(/, 'GH247-O1: ... reading ok when the command was sent');
}
{
    local $main::INFO_ON = 1;
    gh247_after_paused_seek();
    no warnings 'redefine';
    local *Plugins::SpotOn::Backend::Librespot::_sendControlCommand = sub { return 0 };
    gh247_play(gh247_req('play'), 'resumeAfterSeek');
    my @o = gh247_outcome_lines();
    like($o[0] // '', qr/control\(play\) -> down \(/, 'GH247-O2: ... reading down when the daemon could not be reached');
}

# GH247-W1 (review WR-01): a relative seek while PAUSED. LMS _JumpPaused has already stored old + N as the
# resume time and songTime returns it while paused (StreamingController.pm:1077-1088, :1722-1724), so the
# daemon must be seeked to songTime itself, not songTime + N again. Here: old position 15, `time +30` and
# `time -10` leave resume times 45 and 5.
{
    local $main::INFO_ON = 1;
    gh219_setup();
    gh219_material_pause();
    ev('stop');
    gh219_apply_sent();
    gh219_reset_wire();
    local $Slim::Player::Source::SONGTIME = 45;
    gh247_paused_seek('+30');
    my @p = posts();
    is(scalar(@p), 1, 'GH247-W1: pause -> time +30 posts exactly one control command');
    is($p[0] && $p[0]{url}, 'http://127.0.0.1:4242/control/seek', 'GH247-W1: ... to /control/seek');
    is($p[0] && $p[0]{rest}[2], '{"position_ms":45000}',
        'GH247-W1: pause at 0:15 -> time +30 seeks the daemon to 0:45 (the delta is not applied twice)');
    gh219_reset_wire();
    gh247_play(gh247_req('play'), 'resumeAfterSeek');
    is_deeply([ gh219_post_urls() ], ['/control/play'], 'GH247-W1: the play after the relative seek posts exactly /control/play');
}
{
    local $main::INFO_ON = 1;
    gh219_setup();
    gh219_material_pause();
    ev('stop');
    gh219_apply_sent();
    gh219_reset_wire();
    local $Slim::Player::Source::SONGTIME = 5;
    gh247_paused_seek('-10');
    my @p = posts();
    is($p[0] && $p[0]{rest}[2], '{"position_ms":5000}',
        'GH247-W1: pause at 0:15 -> time -10 seeks the daemon to 0:05 (not clamped to 0:00)');
}

# 79-28 D-23: LMS seek -> debounced POST /control/seek (GH #129 behaviour behind the capability)
sub seek_req {
    my ($newvalue, %extra) = @_;
    return Test::Req->new(client => $C, cmd => ['time'], params => { _newvalue => $newvalue }, %extra);
}
{
    connect_player();
    my $t0 = Time::HiRes::time();
    Plugins::SpotOn::Connect::_onSeek(seek_req(42));
    is(scalar(@Slim::Utils::Timers::SET), 1, '79-28 D-23 seek: time 42 arms exactly one debounce timer');
    my $tm = $Slim::Utils::Timers::SET[0];
    is($tm && $tm->[2], \&Plugins::SpotOn::Connect::_forwardLibrespotSeek, '79-28 D-23 seek: the timer calls _forwardLibrespotSeek');
    is($tm && $tm->[3], 42000, '79-28 D-23 seek: the timer carries 42000 ms');
    ok($tm && $tm->[1] - $t0 > 0.2 && $tm->[1] - $t0 < 0.5, '79-28 D-23 seek: debounce is 0.3 s (SEEK_DEBOUNCE)');
    is(scalar(posts()), 0, '79-28 D-23 seek: nothing is posted before the timer fires');
    $tm->[2]->($tm->[0], $tm->[3]) if $tm;
    my @p = posts();
    is(scalar(@p), 1, '79-28 D-23 seek: firing the timer posts exactly one control command');
    is($p[0] && $p[0]{url}, 'http://127.0.0.1:4242/control/seek', '79-28 D-23 seek: POST goes to /control/seek');
    is_deeply($p[0] && $p[0]{rest}, ['Content-Type', 'application/json', '{"position_ms":42000}'], '79-28 D-23 seek: body {"position_ms":42000}');
}
{
    connect_player();
    local $Slim::Player::Source::SONGTIME = 30;
    Plugins::SpotOn::Connect::_onSeek(seek_req('+10'));
    my $tm = $Slim::Utils::Timers::SET[0];
    is($tm && $tm->[3], 40000, '79-28 D-23 seek: time +10 at songTime 30 resolves to 40000 ms (no LMS restart, songTime is the old position)');
}
{
    connect_player();
    Plugins::SpotOn::Connect::_onSeek(seek_req(10));
    Plugins::SpotOn::Connect::_onSeek(seek_req(20));
    is(scalar(@Slim::Utils::Timers::KILL), 2, '79-28 D-23 seek: every seek kills the pending debounce timer first');
    is($Slim::Utils::Timers::KILL[-1][1], \&Plugins::SpotOn::Connect::_forwardLibrespotSeek, '79-28 D-23 seek: the killed timer is _forwardLibrespotSeek');
    is($Slim::Utils::Timers::SET[-1][3], 20000, '79-28 D-23 seek: the surviving timer carries the last position');
    my $tm = $Slim::Utils::Timers::SET[-1];
    $tm->[2]->($tm->[0], $tm->[3]);
    is(scalar(posts()), 1, '79-28 D-23 seek: two seeks inside the window produce one POST');
}
{
    fresh(playing => 1, song => MockSong->new(url => 'spoton://connect-9', info => 1));
    Plugins::SpotOn::Connect::_onSeek(seek_req(42));
    is(scalar(@Slim::Utils::Timers::SET), 0, '79-28 D-23 seek: a player without the Connect claim arms no timer');
    connect_player();
    Plugins::SpotOn::Connect::_onSeek(seek_req(42, source => $CONNECT_SRC));
    is(scalar(@Slim::Utils::Timers::SET), 0, '79-28 D-23 seek: a source-marked request arms no timer (T-79-92)');
}

# _onVolume: debounced into _bufferedSetVolume with the player's current volume
{
    connect_player();
    my $t0 = Time::HiRes::time();
    Plugins::SpotOn::Connect::_onVolume(Test::Req->new(client => $C, cmd => ['mixer', 'volume']));
    is(scalar(@Slim::Utils::Timers::SET), 1, '_onVolume: one debounce timer is armed');
    my $tm = $Slim::Utils::Timers::SET[0];
    is($tm->[2], \&Plugins::SpotOn::Connect::_bufferedSetVolume, '_onVolume: the timer calls _bufferedSetVolume');
    is($tm->[3], 55, '_onVolume: the timer carries the player volume');
    ok($tm->[1] - $t0 > 0.4 && $tm->[1] - $t0 < 0.7, '_onVolume: debounce is 0.5s (VOLUME_DEBOUNCE)');
    is(scalar(posts()), 0, '_onVolume: nothing is posted before the timer fires');
}

# Gates in front of the POST
{
    fresh(playing => 1, song => MockSong->new(url => 'spoton://connect-9', info => 1));
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    is(scalar(posts()), 0, 'pause without a Connect claim: nothing is posted (isSpotifyConnect gate)');
}

{
    connect_player();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1, source => $CONNECT_SRC));
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('+1', source => $CONNECT_SRC));
    is(scalar(posts()), 0, 'source-marked pause / jump requests are skipped (T-05-13)');
}

{
    connect_player();
    $Plugins::SpotOn::Unified::DaemonManager::PORT = undef;
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    is(scalar(posts()), 0, 'no stream port: no POST is sent');
    is(scalar(@Plugins::SpotOn::API::Client::CALLS), 0, 'no stream port: no Web API fallback either (the call is skipped)');
}

# Failure paths: 85-07 D-10 -- a dead control endpoint is reported on the
# status page ("Daemon nicht erreichbar"), never replayed against the Web API.
# The 409 rule (GH #159) is unchanged.
sub unreachable_entries { return grep { $_->[1] eq 'Connect' && ($_->[3] // '') =~ /^daemon_unreachable:/ } @Plugins::SpotOn::Status::RECORDED; }

{
    connect_player();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    (posts())[0]->fire_ok;
    pass('control POST ok callback runs without dying');
    is(scalar(@Plugins::SpotOn::Status::RECORDED), 0, 'pause POST ok: nothing is recorded');
    (posts())[0]->fire_error('500 Internal Server Error', undef);
    is(scalar(@Plugins::SpotOn::API::Client::CALLS), 0,
        'pause POST failed: no Web API call (D-10, the remote-control fallback is gone)');
    my @e = unreachable_entries();
    is(scalar(@e), 1, 'pause POST failed: exactly one "Daemon nicht erreichbar" status entry');
    is($e[0][0], 'warn', 'pause POST failed: the entry is a warn');
    is($e[0][2], $C->id . ': Daemon nicht erreichbar (/control/pause)', 'pause POST failed: message names the player and the endpoint');
    is($e[0][3], 'daemon_unreachable:' . $C->id, 'pause POST failed: dedupe key daemon_unreachable:<mac>');
}

{
    connect_player();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    (posts())[0]->fire_error('503 Service Unavailable', undef);
    is(scalar(@Plugins::SpotOn::API::Client::CALLS), 0, 'play POST failed: no Web API call');
    my @e = unreachable_entries();
    is(scalar(@e), 1, 'play POST failed: one status entry');
    like($e[0][2], qr{Daemon nicht erreichbar \(/control/play\)}, 'play POST failed: message names /control/play');
}

{
    connect_player();
    Plugins::SpotOn::Connect::_bufferedSetVolume($C, 55);
    (posts())[0]->fire_error('500 Internal Server Error', undef);
    is(scalar(@Plugins::SpotOn::API::Client::CALLS), 0, 'volume POST failed: no Web API call');
    my @e = unreachable_entries();
    is(scalar(@e), 1, 'volume POST failed: one status entry');
    like($e[0][2], qr{Daemon nicht erreichbar \(/control/volume\)}, 'volume POST failed: message names /control/volume');
}

{
    # a transport error without a status code (connection refused) is the typical dead endpoint
    connect_player();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    (posts())[0]->fire_error('Connection refused', undef);
    is(scalar(@Plugins::SpotOn::API::Client::CALLS), 0, 'connection refused: no Web API call');
    is(scalar(unreachable_entries()), 1, 'connection refused: one status entry');
}

{
    connect_player();
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('+1'));
    (posts())[0]->fire_error('500 Internal Server Error', undef);
    is(scalar(@Plugins::SpotOn::API::Client::CALLS), 0, 'next POST failed: no Web API call');
    my @e = unreachable_entries();
    is(scalar(@e), 1, 'next POST failed: the dead endpoint is reported as well');
    like($e[0][2], qr{Daemon nicht erreichbar \(/control/next\)}, 'next POST failed: message names /control/next');
}

{
    # dedupe (T-85-26): repeated failures keep ONE entry; the next success clears it
    connect_player();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    my @p = posts();
    $p[0]->fire_error('500 Internal Server Error', undef);
    $p[1]->fire_error('500 Internal Server Error', undef);
    is(scalar(unreachable_entries()), 1, 'two failures in a row: still exactly one status entry (dedupe key)');
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    my @p2 = posts();
    $p2[-1]->fire_ok;
    is_deeply(\@Plugins::SpotOn::Status::CLEARED, [ [ 'Connect', 'daemon_unreachable:' . $C->id ] ],
        'a following successful control POST clears the entry (Status->clearError Connect daemon_unreachable:<mac>)');
}

{
    connect_player();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    (posts())[0]->fire_error('409 Conflict', undef);
    is(scalar(@Plugins::SpotOn::API::Client::CALLS), 0, '409 Conflict: no Web API fallback (it would act on the wrong device, GH #159)');
    is(scalar(unreachable_entries()), 0, '409 Conflict: no status entry (the device was deselected, the daemon is fine)');
    is_deeply([ cmds() ], ['stop'], '409 Conflict: the stale stream is ejected with a source-marked [stop]');
    is((sent())[-1]{source}, $CONNECT_SRC, '409 Conflict: the stop request is source-marked');
}

{
    connect_player();
    $Plugins::SpotOn::Unified::DaemonManager::PORT = undef;
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    is(scalar(posts()), 0, 'no stream port: no POST');
    is(scalar(unreachable_entries()), 0, 'no stream port: no status entry either (unchanged)');
}

# ============================================================
# 261114-p4u (GH #216): the Connect claim ends with the session
# (this file runs with INFOLOG off: no log assertions here)
# ============================================================
{
    # P4U-4: the real Backend::Librespot role - stop 'inactive' releases the claim
    fresh(playing => 1, song => MockSong->new(url => 'spoton://connect-9', info => { live => 1 }));
    $CONNECT->bindConnectClaim($C, 'test');
    ev('stop', 'inactive');
    ok(!$CONNECT->isSpotifyConnect($C), "P4U-4: stop 'inactive' releases the claim (librespot role)");
    @Slim::Control::Request::SENT = ();
    $C->{playing} = 0;
    $C->{power}   = 0;
    ev('ready');
    # IN-07: this runs AFTER the release, so it reaches the "ignored, no claim" branch and not the
    # power-off guard (it would pass with power => 1 as well). The power guard is P4U-13 below.
    is_deeply([ cmds() ], [], 'P4U-4: ready after the session end (no claim): nothing sent');
}

{
    # P4U-5: GH #159 stays intact - an LMS unpause of the paused stale connect
    # stream after the session end still reaches the daemon, its 409 ejects it
    fresh(playing => 0, paused => 1, song => MockSong->new(url => 'spoton://connect-9', info => { live => 1 }));
    $CONNECT->bindConnectClaim($C, 'test');
    ev('stop', 'inactive');
    is_deeply([ cmds() ], [], 'P4U-5: deselect while paused sends nothing');
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    my @p = posts();
    is(scalar(@p), 1, 'P4U-5: LMS unpause after the session end: one control POST');
    ok(@p && $p[0]{url} eq 'http://127.0.0.1:4242/control/play', 'P4U-5: the POST is /control/play');
    $p[0]->fire_error('409 Conflict', undef) if @p;
    is_deeply([ cmds() ], ['stop', 'play'], 'P4U-5: the 409 on play ejects and reopens the entry (stop, play; 88-06 D-03)');
    # 88-06: the 409 on /control/play also reopens the entry (GH223-C1); its source mark is checked below
    my @sent = sent();
    ok(@sent && $sent[-1]{source} eq $CONNECT_SRC, 'P4U-5: the stop is source-marked');
}

{
    # P4U-6: no claim, live connect stream, LMS pause: nothing goes to the daemon
    fresh(playing => 1, song => MockSong->new(url => 'spoton://connect-9', info => { live => 1 }));
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    is(scalar(posts()), 0, 'P4U-6: no claim, LMS pause on a connect stream: no control POST');
}

# ============================================================
# 261114-p4u-r2 (GH #216 review, WR-05 + IN-07): the ready power-off guard releases the claim
# ============================================================
{
    # P4U-13: the real power-off guard on the real librespot role. The claim outlived its session (the
    # session ended WITHOUT a `stop inactive`), the player is off: ready sends nothing and drops the
    # claim, so the next ready - player switched on again and idle - cannot replace its playlist either.
    fresh(playing => 0, power => 0, song => MockSong->new(url => 'spoton://connect-9', info => { live => 1 }));
    $CONNECT->bindConnectClaim($C, 'test');
    ok($CONNECT->isSpotifyConnect($C), 'P4U-13: precondition, the claim is bound');
    ev('ready');
    is_deeply([ cmds() ], [], 'P4U-13: claim bound, player off, ready without a preceding stop inactive: nothing sent');
    ok(!$CONNECT->isSpotifyConnect($C), 'P4U-13: the power-off guard released the claim');
    $C->{power}   = 1;
    $C->{playing} = 0;
    @Slim::Control::Request::SENT = ();
    ev('ready');
    is_deeply([ cmds() ], [], 'P4U-13: player switched on again and idle, second ready: still nothing sent');
}

{
    # P4U-14: positive control - same claim, player on: ready re-issues playlist play
    fresh(playing => 0, power => 1, song => MockSong->new(url => 'spoton://connect-9', info => { live => 1 }));
    $CONNECT->bindConnectClaim($C, 'test');
    ev('ready');
    my @c = cmds();
    is(scalar(@c), 1, 'P4U-14: claim bound, player on, ready: one request');
    like($c[0] // '', qr/^playlist play spoton:\/\/connect-\d+$/, 'P4U-14: ready re-issues playlist play spoton://connect-<ts>');
    ok($CONNECT->isSpotifyConnect($C), 'P4U-14: the claim stays bound');
}

# ============================================================
# 261114-p4u-r2 (GH #216 review, IN-06 (1)): Next/Previous on the stale connect stream eject like Play
# ============================================================
sub stale_connect_stream {
    fresh(playing => 0, paused => 1, song => MockSong->new(url => 'spoton://connect-9', info => { live => 1 }));
    $CONNECT->bindConnectClaim($C, 'test');
    ev('stop', 'inactive');                 # the session ends: the claim is released
    @Slim::Control::Request::SENT = ();
    @Slim::Networking::SimpleAsyncHTTP::POSTS = ();
}

for my $case ([ 'next', '+1', '/control/next' ], [ 'prev', '-1', '/control/prev' ], [ 'jump +0', '+0', '/control/prev' ]) {
    my ($label, $index, $endpoint) = @$case;
    stale_connect_stream();
    ok(!$CONNECT->isSpotifyConnect($C), "P4U-15 $label: precondition, no claim after the session end");
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req($index));
    my @p = posts();
    is(scalar(@p), 1, "P4U-15 $label: LMS jump on the stale stream: one control POST to the player's own daemon");
    is($p[0] && $p[0]{url}, "http://127.0.0.1:4242$endpoint", "P4U-15 $label: the POST is $endpoint");
    $p[0]->fire_error('409 Conflict', undef) if @p;
    is_deeply([ cmds() ], ['stop'], "P4U-15 $label: the daemon's 409 ejects the stale stream with one stop");
    my @sent = sent();
    ok(@sent && $sent[-1]{source} eq $CONNECT_SRC, "P4U-15 $label: the stop is source-marked");
}

{
    # P4U-16: negatives - the pass-through stays as narrow as the unpause one
    fresh(playing => 1, song => MockSong->new(url => 'spoton://track:BRW1', info => undef));
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('+1'));
    is(scalar(posts()), 0, 'P4U-16: Browse stream, no claim, LMS next: nothing forwarded');

    fresh(playing => 0, paused => 1, song => MockSong->new(url => 'spoton://connect-9', info => undef));
    $Slim::Utils::Cache::STORE{ 'spoton_meta_' . md5_hex('spoton://connect-9') } = { spotifyUri => 'spotify:track:OLD' };
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('+1'));
    is(scalar(posts()), 0, 'P4U-16: dead history URL, no claim, LMS next: nothing forwarded');

    # another player holds the claim: this player's jump is not forwarded either
    my $owner = MockClient->new(playing => 1);
    fresh(playing => 0, paused => 1, song => MockSong->new(url => 'spoton://connect-9', info => { live => 1 }));
    $CONNECT->bindConnectClaim($owner, 'test');
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('+1'));
    is(scalar(posts()), 0, 'P4U-16: the claim sits on another player, LMS next: nothing forwarded');
    $CONNECT->releaseConnectClaim($owner, 'test');
}

# ============================================================
# 88-06 Task 1 (D-03, GH #223): every Play on a moved Connect session tries the
# pull-back first, else plays the last track through Browse. The open path
# (ProtocolHandler::getNextTrack) is the ONLY transfer site; the 409 on
# /control/play ejects the stale stream and reopens the entry (stop + play).
# ProtocolHandler and the REAL Connect.pm / Backend::Librespot run against the
# stubs above; the stubs below are the LMS classes ProtocolHandler loads.
# Every stub exists here (CI has no LMS tree).
# ============================================================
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
write_stub($stub_dir, 'Slim::Utils::Versions', <<'END');
package Slim::Utils::Versions;
sub compareVersions { return 1 }
1;
END
write_stub($stub_dir, 'Slim::Utils::Network', <<'END');
package Slim::Utils::Network;
sub serverAddr { return '192.0.2.7' }
1;
END
write_stub($stub_dir, 'Slim::Music::Info', <<'END');
package Slim::Music::Info;
sub setCurrentTitle { }
1;
END
write_stub($stub_dir, 'Slim::Formats::RemoteStream', <<'END');
package Slim::Formats::RemoteStream;
sub new      { return bless {}, shift }
sub AUTOLOAD { }
sub can      { 1 }
1;
END
write_stub($stub_dir, 'Slim::Player::Protocols::HTTP', <<'END');
package Slim::Player::Protocols::HTTP;
sub new { my ($class, $args) = @_; return bless { %$args }, $class; }
sub requestString { return ''; }
sub canEnhanceHTTP { return 1; }
1;
END
{
    # ProtocolHandler asks the DaemonManager for the role class (the stub above has no backendClass)
    no warnings 'once';
    *Plugins::SpotOn::Unified::DaemonManager::backendClass = sub {
        require Plugins::SpotOn::Backend::Librespot;
        return 'Plugins::SpotOn::Backend::Librespot';
    };
}
require_ok('Plugins::SpotOn::ProtocolHandler')
    or BAIL_OUT("Failed to load Plugins::SpotOn::ProtocolHandler");
# the stream class new() returns inherits from it (GH219-W1/W2 call new())
require_ok('Slim::Player::Protocols::HTTP')
    or BAIL_OUT("Failed to load the Slim::Player::Protocols::HTTP stub");

{
    # a song as LMS hands it to getNextTrack: master, track->url, a settable streamUrl, duration
    package GNSong;
    sub new {
        my ($class, %a) = @_;
        return bless { client => $a{client}, url => $a{url}, streamUrl => undef, duration => undef,
                       samplesize => undef, samplerate => undef, channels => undef }, $class;
    }
    sub master      { return $_[0]{client}; }
    sub track       { return $_[0]; }
    sub url         { return $_[0]{url}; }
    sub streamUrl   { my $s = shift; $s->{streamUrl} = shift if @_; return $s->{streamUrl} // $s->{url}; }
    sub rawStreamUrl { return $_[0]{streamUrl}; }
    sub duration    { my $s = shift; $s->{duration} = shift if @_; return $s->{duration}; }
    sub samplesize  { my $s = shift; $s->{samplesize} = shift if @_; return $s->{samplesize}; }
    sub samplerate  { my $s = shift; $s->{samplerate} = shift if @_; return $s->{samplerate}; }
    sub channels    { my $s = shift; $s->{channels} = shift if @_; return $s->{channels}; }
    sub pluginData  { return undef; }

    # a 503 response as LMS passes it to the error callback (SimpleAsyncHTTP.pm:96)
    package Resp503;
    sub new { my ($class, %h) = @_; return bless { h => { map { lc($_) => $h{$_} } keys %h } }, $class; }
    sub code   { return 503; }
    sub header { my ($s, $n) = @_; return $s->{h}{ lc $n }; }

    # a backend role without transferBack (Soloist)
    package NoTransferRole;
    sub new { return bless {}, shift; }
    sub capabilities { return { connectClaimGate => 0 }; }
    sub capabilitiesDefault { return { samplesize => 32 }; }
    sub state { return { mode => undef }; }
}

my $PH = 'Plugins::SpotOn::ProtocolHandler';
my $LB = 'Plugins::SpotOn::Backend::Librespot';

sub transfer_posts { return grep { $_->{url} =~ m{/control/transfer$} } posts(); }
sub meta_for {
    my ($url, $id) = @_;
    $Slim::Utils::Cache::STORE{ 'spoton_meta_' . md5_hex($url) } = { spotifyUri => "spotify:track:$id" };
    $Slim::Utils::Cache::STORE{ 'spoton_meta_' . md5_hex("spoton://track:$id") } = { duration => 120 };
}
# run (and remove) every pending timer that calls $cb
sub run_timers {
    my ($cb) = @_;
    my @due = grep { $_->[2] == $cb } @Slim::Utils::Timers::TIMERS;
    @Slim::Utils::Timers::TIMERS = grep { $_->[2] != $cb } @Slim::Utils::Timers::TIMERS;
    for my $t (@due) { my ($obj, undef, $f, @extra) = @$t; $f->($obj, @extra); }
    return scalar(@due);
}
sub tick    { return run_timers(\&Plugins::SpotOn::Backend::Librespot::_deliverConfirmed); }
sub timeout { return run_timers(\&Plugins::SpotOn::Backend::Librespot::_transferTimeout); }
sub wire_reset {
    @Slim::Control::Request::SENT = ();
    @Slim::Networking::SimpleAsyncHTTP::POSTS = ();
    @Slim::Utils::Timers::TIMERS = ();
}
# LMS opens a song: the result of one getNextTrack
sub gnt {
    my ($song) = @_;
    my $r = { ok => 0, err => 0, song => $song, eargs => undef };
    $PH->getNextTrack($song, sub { $r->{ok}++ }, sub { $r->{err}++; $r->{eargs} = [@_]; });
    return $r;
}
sub play_urls { return grep { /^playlist play / } cmds(); }

# P1 had a Connect session (its own `start` issued `playlist play connect-<ts>`), the session then moved away
sub moved_session {
    fresh(playing => 0, paused => 0);
    ev('start', 'TRK1');
    my ($url) = map { $_->{args}[2] } grep { ($_->{args}[0] // '') eq 'playlist' && ($_->{args}[1] // '') eq 'play' } sent();
    $CONNECT->releaseConnectClaim($C, 'inactive');
    $C->pluginData(connectStartTime => 1);
    wire_reset();
    return $url;
}
# ... and P1 sits PAUSED on the stale entry (Play there is an unpause)
sub stale_paused {
    my $url = moved_session();
    $C->{song}   = MockSong->new(url => $url, info => { live => 1 });
    $C->{paused} = 1;
    return $url;
}
sub paused_play_409 {
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    my @p = posts();
    $p[0]->fire_error('409 Conflict', undef) if @p;
    # whatever the 409 branch started would be answered by the helper before the reopen
    # (the helper refuses a second transfer inside 3 s: 503 + Retry-After); a transfer sent
    # here therefore cannot hide as "the same transfer" when the reopen asks again
    $_->fire_error('503 Service Unavailable', Resp503->new('Retry-After' => 2)) for transfer_posts();
    return @p;
}

# --- GH223-C1: the 409 on /control/play ejects and reopens; the control path never transfers
{
    my $url = stale_paused();
    my @p = paused_play_409();
    is(scalar(@p), 1, 'GH223-C1: the unpause reaches the daemon (one POST)');
    is_deeply([ cmds() ], ['stop', 'play'], 'GH223-C1: the 409 on /control/play ejects (stop) and reopens (play) the entry');
    ok((grep { ($_->{source} // '') eq $CONNECT_SRC } sent()) == scalar(sent()), 'GH223-C1: both requests are source-marked (no echo to the daemon)');
    is(scalar(transfer_posts()), 0, 'GH223-C1: the 409 branch itself sends no /control/transfer (single transfer site)');
}

# --- GH223-C2: the whole gesture through the reopen: exactly one transfer, then Browse
{
    my $url = stale_paused();
    paused_play_409();
    meta_for($url, 'DEADTRK');
    my $song = GNSong->new(client => $C, url => $url);
    $C->{song} = $song;                                  # the reopen is the explicit Play: playingSong
    my $r = gnt($song);
    my @t = transfer_posts();
    is(scalar(@t), 1, 'GH223-C2: the reopen of the entry sends the one transfer');
    $t[0]->fire_ok if @t;
    is("$r->{ok}/$r->{err}", '0/0', 'GH223-C2: the open waits for the outcome');
    timeout();
    is("$r->{ok}/$r->{err}", '1/0', 'GH223-C2: no start/change within TRANSFER_WAIT_S -> Browse result, successCb once');
    is($song->rawStreamUrl, 'spoton://track:DEADTRK', 'GH223-C2: the Browse URL is the translation of the cached spotifyUri');
    is(scalar(transfer_posts()), 1, 'GH223-C2: POST /control/transfer over the WHOLE gesture is exactly 1');
    is_deeply([ cmds() ], ['stop', 'play'], 'GH223-C2: no second stop, no second play');
}

# --- GH223-C3: the transfer is refused -> Browse at once, still exactly one transfer
for my $case (['404 old helper', '404 Not Found', undef],
              ['503 with Retry-After', '503 Service Unavailable', Resp503->new('Retry-After' => 2)],
              ['503 without a response object', '503 Service Unavailable', undef]) {
    my ($label, $err, $resp) = @$case;
    my $url = stale_paused();
    paused_play_409();
    meta_for($url, 'DEADTRK');
    my $song = GNSong->new(client => $C, url => $url);
    $C->{song} = $song;
    my $r = gnt($song);
    my @t = transfer_posts();
    $t[0]->fire_error($err, $resp) if @t;
    is("$r->{ok}/$r->{err}", '1/0', "GH223-C3 ($label): Browse result at once, successCb once");
    is($song->rawStreamUrl, 'spoton://track:DEADTRK', "GH223-C3 ($label): the Browse URL is set");
    is(scalar(transfer_posts()), 1, "GH223-C3 ($label): exactly one /control/transfer over the gesture");
    is_deeply([ cmds() ], ['stop', 'play'], "GH223-C3 ($label): no further stop/play");
    is(scalar(unreachable_entries()), 0, "GH223-C3 ($label): a refused transfer raises no daemon-unreachable entry");
}

# --- GH223-C4: a recovering helper (503 + Retry-After) neither ejects nor reports nor transfers
{
    connect_player();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    my @p = posts();
    $p[0]->fire_error('503 Service Unavailable', Resp503->new('Retry-After' => 2)) if @p;
    is(scalar(@p), 1, 'GH223-C4: the unpause POST went out');
    is_deeply([ cmds() ], [], 'GH223-C4: 503 + Retry-After: no eject, no reopen');
    is(scalar(unreachable_entries()), 0, 'GH223-C4: no daemon-unreachable entry');
    is(scalar(transfer_posts()), 0, 'GH223-C4: no transfer');
    is(scalar(@Plugins::SpotOn::API::Client::CALLS), 0, 'GH223-C4: no Web API call');
}

# --- WR01 (88 review WR-01): LMS has already applied the user's Play / Pause when the recovering
# helper refuses the command (503 + Retry-After). Dropped, LMS and Spotify diverge (LMS paused while
# the recovery plays on, or LMS streaming a paused session). The transport pair play/pause is retried
# through an LMS timer after the Retry-After: bounded, the newest intent wins, never for a player
# that moved on to other content.
sub retry_cb     { return \&Plugins::SpotOn::Backend::Librespot::_controlRetryDue; }
sub retry_timers { my $cb = retry_cb(); return grep { $_->[2] == $cb } @Slim::Utils::Timers::TIMERS; }
sub retry_run    { return run_timers(retry_cb()); }
sub control_urls { return map { $_->{url} =~ s{^http://127\.0\.0\.1:4242}{}r } posts(); }
sub r503         { return ('503 Service Unavailable', Resp503->new('Retry-After' => $_[0])); }
# the wire (SENT, POSTS) is emptied, the timers stay: what the later timer does is the question
sub wire_reset_keep_retry {
    @Slim::Control::Request::SENT = ();
    @Slim::Networking::SimpleAsyncHTTP::POSTS = ();
    return;
}

{
    # WR01-1: a pause during the recovery reaches the daemon after the Retry-After
    connect_player();
    my $t0 = Time::HiRes::time();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    (posts())[0]->fire_error(r503(2));
    my $t1 = Time::HiRes::time();
    my @t = retry_timers();
    is(scalar(@t), 1, 'WR01-1: 503 + Retry-After on /control/pause arms exactly one retry timer');
    ok(@t && $t[0][0] == $C, 'WR01-1: ... on the player (an LMS timer, nothing blocks)');
    ok(@t && $t[0][1] >= $t0 + 2 && $t[0][1] <= $t1 + 2, 'WR01-1: ... due after the Retry-After (2 s)');
    is(scalar(posts()), 1, 'WR01-1: nothing is resent before the timer');
    retry_run();
    is_deeply([ control_urls() ], ['/control/pause', '/control/pause'], 'WR01-1: the timer resends the pause');
    is_deeply((posts())[-1]{rest}, (posts())[0]{rest}, 'WR01-1: ... with the same content type and body');
    (posts())[-1]->fire_ok;
    is(scalar(retry_timers()), 0, 'WR01-1: delivered - no further retry');
    is_deeply([ cmds() ], [], 'WR01-1: no eject, no reopen');
    is(scalar(unreachable_entries()), 0, 'WR01-1: no daemon-unreachable entry');
}

{
    # WR01-2: the newest intent wins - pause (503), then play: only the play is retried
    connect_player();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    (posts())[0]->fire_error(r503(2));
    is(scalar(retry_timers()), 1, 'WR01-2: precondition, the pause retry is armed');
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    is(scalar(retry_timers()), 0, 'WR01-2: a newer transport command voids the pending retry');
    (posts())[-1]->fire_error(r503(2));
    is(scalar(retry_timers()), 1, 'WR01-2: the play is retried in its place');
    retry_run();
    is_deeply([ control_urls() ], ['/control/pause', '/control/play', '/control/play'],
        'WR01-2: the pause is never resent, the play is (last intent wins)');
}

{
    # WR01-3: the 503 of an OLDER command that arrives after a newer one was accepted arms nothing
    connect_player();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    my @p = posts();
    $p[1]->fire_ok;
    $p[0]->fire_error(r503(2));
    is(scalar(retry_timers()), 0, 'WR01-3: a superseded pause is not retried over the accepted play');
    is(scalar(posts()), 2, 'WR01-3: no further POST');
}

{
    # WR01-4: bounded - a helper that keeps answering 503 is not asked forever
    connect_player();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    my $max = $LB->can('CONTROL_RETRY_MAX') ? $LB->CONTROL_RETRY_MAX : -1;
    my $n = 0;
    while ($n < 100) {
        (posts())[-1]->fire_error(r503(2));
        last unless retry_run();
        $n++;
    }
    is($n, $max, 'WR01-4: exactly CONTROL_RETRY_MAX retries, then the command is given up');
    cmp_ok($max, '<=', 20, 'WR01-4: the bound is small');
    is(scalar(retry_timers()), 0, 'WR01-4: no timer left');
    is_deeply([ cmds() ], [], 'WR01-4: giving up ejects nothing');
    is(scalar(unreachable_entries()), 0, 'WR01-4: ... and raises no daemon-unreachable entry (the helper answers)');
}

{
    # WR01-5: the player moved on to other content - a late retry must not touch it
    connect_player();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    (posts())[0]->fire_error(r503(2));
    is(scalar(retry_timers()), 1, 'WR01-5: precondition, the play retry is armed');
    $C->{song} = MockSong->new(url => 'spoton://track:OTHER');
    retry_run();
    is(scalar(posts()), 1, 'WR01-5: another song plays at retry time: nothing is resent');
    is(scalar(retry_timers()), 0, 'WR01-5: ... and nothing is re-armed');
}

{
    # WR01-6: only play/pause are retried; volume keeps today's drop (no timer, no status entry)
    connect_player();
    Plugins::SpotOn::Connect::_bufferedSetVolume($C, 55);
    (posts())[0]->fire_error(r503(2));
    is(scalar(retry_timers()), 0, 'WR01-6: a refused /control/volume arms no retry');
    is(scalar(unreachable_entries()), 0, 'WR01-6: ... and no daemon-unreachable entry');
}

for my $case ([4, 4], ['abc', 2], [0, 2], [600, 2]) {
    # WR01-7: the delay is the Retry-After when it is 1..5 s, else 2 s
    my ($ra, $want) = @$case;
    connect_player();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    my $t0 = Time::HiRes::time();
    (posts())[0]->fire_error(r503($ra));
    my $t1 = Time::HiRes::time();
    my @t = retry_timers();
    ok(@t == 1 && $t[0][1] >= $t0 + $want && $t[0][1] <= $t1 + $want, "WR01-7: Retry-After '$ra' -> retry after $want s");
}

{
    # WR01-8: the retried play of a CLAIMED player that meets a 409 (the recovery failed, the device is
    # inactive, helper replaced) ejects and does NOT reopen. RE-PINNED on purpose in 88 review round 3
    # (R3-WR-01, user decision 2026-11-18 "Lueckenlos fixen"): it used to pin eject + reopen
    # (['stop', 'play']), which is the late pull-back the user decided against. The stale pass-through
    # (no claim) keeps eject + reopen: R3-D2.
    connect_player();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    (posts())[0]->fire_error(r503(2));
    retry_run();
    is_deeply([ control_urls() ], ['/control/play', '/control/play'], 'WR01-8: precondition, the play was resent');
    (posts())[-1]->fire_error('409 Conflict', undef) if posts() == 2;
    is_deeply([ cmds() ], ['stop'], 'WR01-8: a 409 on the retried play (armed under a claim) ejects and does not reopen');
    is(scalar(retry_timers()), 0, 'WR01-8: no retry after a 409');
}

{
    # WR01-9 (88 review round 2 R2-WR-01, user decision 2026-11-18 option (a) "Verwerfen"): the retry
    # belongs to the Connect session it was issued in. The session ended meanwhile (`stop inactive`:
    # pause + claim release, the Song object stays) - the late retried Play must be dropped, never
    # reach the helper (a 409 there would reopen the entry = /control/transfer = pull the session back
    # from the device the user moved to). IN-02 (round 3): a real `start` session, and a `play` the
    # eject issued is honoured by LMS as a reopen, so the transfer cell can fail on the defective code
    my $url = r3_live_session();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    (posts())[0]->fire_error(r503(2));
    is(scalar(retry_timers()), 1, 'WR01-9: precondition, the play retry is armed while the claim is held');
    ev('stop', 'inactive');
    ok(!$CONNECT->isSpotifyConnect($C), 'WR01-9: precondition, the session end released the claim');
    wire_reset_keep_retry();
    retry_run();
    # the recovery is over and the device deselected: whatever the helper is asked now answers 409
    (posts())[-1]->fire_error('409 Conflict', undef) if posts();
    is_deeply([ control_urls() ], [], 'WR01-9: the timer is due after the session end: nothing is resent');
    is_deeply([ cmds() ], [], 'WR01-9: ... and no eject, no reopen');
    is(r3_reopen_transfers($url), 0, 'WR01-9: ... and no /control/transfer (the session is not pulled back)');
    is(scalar(retry_timers()), 0, 'WR01-9: ... and nothing is re-armed');
}

{
    # WR01-10: the stale pass-through keeps its retry - no claim at either time (the unpause of a
    # stale stream while the helper recovers)
    my $url = stale_paused();
    ok(!$CONNECT->isSpotifyConnect($C), 'WR01-10: precondition, the player holds no claim');
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    (posts())[0]->fire_error(r503(2));
    is(scalar(retry_timers()), 1, 'WR01-10: the play retry is armed without a claim');
    retry_run();
    is_deeply([ control_urls() ], ['/control/play', '/control/play'], 'WR01-10: ... and resent (no claim at either time)');
}

# --- R3-WR-01 (88 review round 3, user decision 2026-11-18 "Lueckenlos fixen"): the retry must not
# cross the end of its Connect session through the 409 branch either. A 409 that answers a retried Play
# armed under a claim is the helper's own statement that the session ended meanwhile (recovery over,
# device deselected, helper replaced): eject and release, NEVER reopen (the reopen is the
# /control/transfer that pulls the session back from the device the user moved to). The claim state is
# taken when the command is ISSUED, not when its 503 arrives. Accepted cost: a player whose claim was
# already dormant before the press needs a second Play (the stale pass-through below keeps its reopen).
sub r3_live_session {
    fresh(playing => 0, paused => 0);
    ev('start', 'TRK1');
    my ($url) = map { $_->{args}[2] } grep { ($_->{args}[0] // '') eq 'playlist' && ($_->{args}[1] // '') eq 'play' } sent();
    $C->pluginData(connectStartTime => 1);
    $C->pluginData(newTrack => 0);
    $C->{song}    = MockSong->new(url => $url, info => { live => 1 });
    $C->{playing} = 1;
    wire_reset();
    return $url;
}
# LMS honours a `play` the 409 branch issued: it reopens the entry (the one place that transfers)
sub r3_reopen_transfers {
    my ($url) = @_;
    if (grep { $_ eq 'play' } cmds()) {
        meta_for($url, 'DEADTRK');
        my $song = GNSong->new(client => $C, url => $url);
        $C->{song} = $song;
        gnt($song);
    }
    return scalar(transfer_posts());
}
# a Play pressed while the helper recovers (503), the retry due and sent while LMS still holds the claim
sub r3_play_retried {
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    (posts())[0]->fire_error(r503(2));
    wire_reset_keep_retry();
    retry_run();
    return;
}

{
    # R3-A: the helper left `recovering` but LMS has not yet seen `stop inactive`: the retry is sent
    # while the claim is held; `stop inactive` is processed first, then the 409 answers the retry
    my $url = r3_live_session();
    r3_play_retried();
    is_deeply([ control_urls() ], ['/control/play'], 'R3-A: precondition, the retry is sent while the claim is held');
    ev('stop', 'inactive');
    ok(!$CONNECT->isSpotifyConnect($C), 'R3-A: precondition, the session end released the claim');
    (posts())[-1]->fire_error('409 Conflict', undef);
    is_deeply([ cmds() ], ['pause 1', 'stop'], 'R3-A: the 409 on the retried play ejects and does NOT reopen');
    is(r3_reopen_transfers($url), 0, 'R3-A: no /control/transfer (the session is not pulled back)');
    is(scalar(retry_timers()), 0, 'R3-A: no retry after the 409');
}

{
    # R3-A2: the 409 is processed BEFORE `stop inactive` reaches LMS
    my $url = r3_live_session();
    r3_play_retried();
    (posts())[-1]->fire_error('409 Conflict', undef);
    is_deeply([ cmds() ], ['stop'], 'R3-A2: the 409 on the retried play (claim still held) ejects and does NOT reopen');
    ok(!$CONNECT->isSpotifyConnect($C), 'R3-A2: ... and the stale claim is released (CR-01)');
    is(r3_reopen_transfers($url), 0, 'R3-A2: no /control/transfer');
    ev('stop', 'inactive');
    is(scalar(transfer_posts()), 0, 'R3-A2: the `stop inactive` afterwards causes none either');
}

{
    # R3-B: the helper process was replaced while the chain ran: nothing releases the claim, the new
    # helper answers 409 to the retried play
    my $url = r3_live_session();
    r3_play_retried();
    ok($CONNECT->isSpotifyConnect($C), 'R3-B: precondition, the claim is still held (no `stop inactive` came)');
    (posts())[-1]->fire_error('409 Conflict', undef);
    is_deeply([ cmds() ], ['stop'], 'R3-B: a 409 on the retried play ejects only');
    ok(!$CONNECT->isSpotifyConnect($C), 'R3-B: ... and releases the claim');
    is(r3_reopen_transfers($url), 0, 'R3-B: no /control/transfer');
}

{
    # R3-E: the session ended between the command and its 503 (the claim must be sampled when the
    # command is issued, not when the 503 arrives)
    my $url = r3_live_session();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    ev('stop', 'inactive');
    ok(!$CONNECT->isSpotifyConnect($C), 'R3-E: precondition, the session ended after the command was issued');
    my ($first) = grep { $_->{url} =~ m{/control/play$} } posts();
    $first->fire_error(r503(2)) if $first;
    my $rec = $C->pluginData('connectControlRetry');
    is(ref $rec eq 'HASH' ? $rec->{claimed} : 'none', 1, 'R3-E: the record carries the claim state of the ISSUE time');
    wire_reset_keep_retry();
    retry_run();
    # answer a resent play with 409, so defective code (a resend) shows as an eject/reopen too
    $_->fire_error('409 Conflict') for grep { $_->{url} =~ m{/control/play$} } posts();
    is_deeply([ control_urls() ], [], 'R3-E: the timer is due: nothing is resent (the session ended)');
    is_deeply([ cmds() ], [], 'R3-E: ... no eject, no reopen');
    is(r3_reopen_transfers($url), 0, 'R3-E: ... no /control/transfer');
}

{
    # R3-G1 (IN-02): the claim state of the FIRST attempt travels through a chain: 503, retry, 503
    # again, `stop inactive`, the timer is due - nothing is resent and nothing is re-armed
    my $url = r3_live_session();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    (posts())[0]->fire_error(r503(2));
    retry_run();
    (posts())[-1]->fire_error(r503(2));
    my $rec = $C->pluginData('connectControlRetry');
    is(ref $rec eq 'HASH' ? "$rec->{retries}/$rec->{claimed}" : 'none', '2/1', 'R3-G1: precondition, the second arm keeps the claim of the first attempt');
    ev('stop', 'inactive');
    wire_reset_keep_retry();
    retry_run();
    is_deeply([ control_urls() ], [], 'R3-G1: the chain\'s timer is due after the session end: nothing is resent');
    is(scalar(retry_timers()), 0, 'R3-G1: ... and nothing is re-armed');
}

{
    # R3-G2 (IN-02): the 409 on the SECOND retry of a chain armed under a claim is also eject-only
    my $url = r3_live_session();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    (posts())[0]->fire_error(r503(2));
    retry_run();
    (posts())[-1]->fire_error(r503(2));
    wire_reset_keep_retry();
    retry_run();
    is_deeply([ control_urls() ], ['/control/play'], 'R3-G2: precondition, the second retry is sent');
    (posts())[-1]->fire_error('409 Conflict', undef);
    is_deeply([ cmds() ], ['stop'], 'R3-G2: the 409 on the second retry ejects only (the claim state travels the chain)');
    is(r3_reopen_transfers($url), 0, 'R3-G2: no /control/transfer');
}

{
    # R3-G3 (IN-02): the session ends between a retry being SENT and its own 503: the record keeps
    # the claim of the first attempt (it is neither re-sampled nor lost), the next due timer drops
    my $url = r3_live_session();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    (posts())[0]->fire_error(r503(2));
    retry_run();
    ev('stop', 'inactive');
    (grep { $_->{url} =~ m{/control/play$} } posts())[-1]->fire_error(r503(2));
    my $rec = $C->pluginData('connectControlRetry');
    is(ref $rec eq 'HASH' ? $rec->{claimed} : 'none', 1, 'R3-G3: the re-armed record keeps the claim state of the first attempt');
    wire_reset_keep_retry();
    retry_run();
    is_deeply([ control_urls() ], [], 'R3-G3: the timer is due after the session end: nothing is resent');
}

{
    # R3-D2: the stale pass-through (no claim when the Play was pressed) keeps the designed GH #223
    # gesture, late by the recovery: its 409 ejects, reopens and transfers once
    my $url = stale_paused();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    (posts())[0]->fire_error(r503(2));
    wire_reset_keep_retry();
    retry_run();
    (posts())[-1]->fire_error('409 Conflict', undef) if posts();
    is_deeply([ cmds() ], ['stop', 'play'], 'R3-D2: the 409 on a retried stale pass-through ejects and reopens');
    is(r3_reopen_transfers($url), 1, 'R3-D2: ... and the reopen sends the one /control/transfer');
}

# --- GH223-C5: the 409 on pause/next/prev stays eject-only
{
    connect_player();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    (posts())[0]->fire_error('409 Conflict', undef);
    is_deeply([ cmds() ], ['stop'], 'GH223-C5 pause: the 409 ejects only (no reopen play)');
    is(scalar(transfer_posts()), 0, 'GH223-C5 pause: no transfer');
    for my $case (['next', '+1'], ['prev', '-1']) {
        connect_player();
        Plugins::SpotOn::Connect::_onPlaylistJump(jump_req($case->[1]));
        (posts())[0]->fire_error('409 Conflict', undef);
        is_deeply([ cmds() ], ['stop'], "GH223-C5 $case->[0]: the 409 ejects only (no reopen play)");
        is(scalar(transfer_posts()), 0, "GH223-C5 $case->[0]: no transfer");
    }
}

# --- GH223-C6: one transfer in flight per player; a second request shares the outcome
{
    my $url = moved_session();
    meta_for($url, 'DEADTRK');
    my $s1 = GNSong->new(client => $C, url => $url);
    $C->{song} = $s1;
    my $r1 = gnt($s1);
    my $s2 = GNSong->new(client => $C, url => $url);
    $C->{song} = $s2;
    my $r2 = gnt($s2);
    my @t = transfer_posts();
    is(scalar(@t), 1, 'GH223-C6: a second open while a transfer is pending sends no second POST');
    $t[0]->fire_ok if @t;
    timeout();
    is("$r1->{ok}/$r1->{err} $r2->{ok}/$r2->{err}", '1/0 1/0', 'GH223-C6: both waiters receive the one outcome');
}

# --- GH223-C7 (88 review CR-01): the claim is STILL HELD when the daemon answers 409 on /control/play
# (the helper process was replaced - health restart, crash backoff - and nothing released the claim).
# The 409 is the daemon's statement that the session is not on this device: the claim goes before the
# reopen, so the reopen takes the pull-back path and never the dead /stream relay of the claim holder.
{
    fresh(playing => 0, paused => 0);
    ev('start', 'TRK1');
    my ($url) = map { $_->{args}[2] } grep { ($_->{args}[0] // '') eq 'playlist' && ($_->{args}[1] // '') eq 'play' } sent();
    ok($CONNECT->isSpotifyConnect($C), 'GH223-C7: precondition, the start bound the claim and nothing released it');
    $C->pluginData(connectStartTime => 1);
    wire_reset();
    $C->{song}   = MockSong->new(url => $url, info => { live => 1 });
    $C->{paused} = 1;
    my @p = paused_play_409();
    is(scalar(@p), 1, 'GH223-C7: the unpause reaches the daemon (one POST)');
    is_deeply([ cmds() ], ['stop', 'play'], 'GH223-C7: the 409 on /control/play ejects and reopens the entry');
    ok(!$CONNECT->isSpotifyConnect($C), 'GH223-C7: the 409 releases the stale claim before the reopen');
    is(scalar(transfer_posts()), 0, 'GH223-C7: the 409 branch itself sends no /control/transfer');
    meta_for($url, 'DEADTRK');
    my $song = GNSong->new(client => $C, url => $url);
    $C->{song} = $song;                                  # the reopen is the explicit Play: playingSong
    my $r = gnt($song);
    my @t = transfer_posts();
    is(scalar(@t), 1, 'GH223-C7: the reopen sends exactly one /control/transfer (pull-back first)');
    is("$r->{ok}/$r->{err}", '0/0', 'GH223-C7: the open waits for the outcome, it does not answer on the dead /stream relay');
    $t[0]->fire_ok if @t;
    timeout();
    is("$r->{ok}/$r->{err}", '1/0', 'GH223-C7: no start/change -> Browse result, successCb once');
    is($song->rawStreamUrl, 'spoton://track:DEADTRK', 'GH223-C7: the Browse URL is the translation of the cached spotifyUri');
    my $stream = $PH->new({ url => $url, client => $C, song => $song });
    is($stream && $stream->{url}, 'http://127.0.0.1:4242/track/DEADTRK', 'GH223-C7: new() opens the Browse /track/<id>, never the dead /stream relay');
}

# --- GH223-C8 (88 review CR-01): the 409 on pause releases a held claim as well (eject only, no reopen).
# Another player's claim is never touched by this player's 409: GH159-C2.
{
    connect_player();
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    (posts())[0]->fire_error('409 Conflict', undef);
    is_deeply([ cmds() ], ['stop'], 'GH223-C8: the 409 on pause ejects only');
    ok(!$CONNECT->isSpotifyConnect($C), 'GH223-C8: ... and releases the stale claim');
}

# --- GH223-O1: the open of P1's own last Connect entry transfers first and waits
{
    my $url = moved_session();
    meta_for($url, 'DEADTRK');
    my $song = GNSong->new(client => $C, url => $url);
    $C->{song} = $song;
    my $r = gnt($song);
    my @t = transfer_posts();
    is(scalar(@t), 1, 'GH223-O1: exactly one POST /control/transfer');
    is($t[0] && $t[0]{url}, 'http://127.0.0.1:4242/control/transfer', 'GH223-O1: it goes to the player\'s own helper port');
    is("$r->{ok}/$r->{err}", '0/0', 'GH223-O1: neither callback has run before the outcome');
    is($song->rawStreamUrl, undef, 'GH223-O1: the song is not translated while waiting');
}

# --- GH223-O2: refused / unconfirmed -> today's dead-URL result
for my $case (['404', sub { $_[0]->fire_error('404 Not Found', undef) }],
              ['503', sub { $_[0]->fire_error('503 Service Unavailable', Resp503->new('Retry-After' => 2)) }],
              ['timeout', sub { $_[0]->fire_ok; timeout(); }]) {
    my ($label, $outcome) = @$case;
    my $url = moved_session();
    meta_for($url, 'DEADTRK');
    my $song = GNSong->new(client => $C, url => $url);
    $C->{song} = $song;
    my $r = gnt($song);
    my ($t) = transfer_posts();
    $outcome->($t) if $t;
    is("$r->{ok}/$r->{err}", '1/0', "GH223-O2 ($label): today's dead-URL result, successCb once");
    is($song->rawStreamUrl, 'spoton://track:DEADTRK', "GH223-O2 ($label): streamUrl is the Browse URL");
    is($song->duration, 120, "GH223-O2 ($label): the cached duration is set");
}
{
    my $url = moved_session();
    my $song = GNSong->new(client => $C, url => $url);      # no cached spotifyUri
    $C->{song} = $song;
    my $r = gnt($song);
    my ($t) = transfer_posts();
    $t->fire_error('404 Not Found', undef) if $t;
    is("$r->{ok}/$r->{err}", '0/1', 'GH223-O2 (no cached spotifyUri): errorCb once, as today');
    is($r->{eargs} && $r->{eargs}[0], 'PROBLEM_OPENING', 'GH223-O2 (no cached spotifyUri): PROBLEM_OPENING');
}

# --- GH247-RS14 (101-08 A1-WR-04): a pull-back that is refused or times out drops the remembered seek, so a later
# explicit Play of the entry (inside the 60 s ttl, after the 30 s Browse fallback hold) cannot apply a seek made before
# a full Browse playback
for my $case (['404', sub { $_[0]->fire_error('404 Not Found', undef) }],
              ['timeout', sub { $_[0]->fire_ok; timeout(); }]) {
    my ($label, $outcome) = @$case;
    local $main::INFO_ON = 1;
    my $url = moved_session();
    meta_for($url, 'DEADTRK');
    Plugins::SpotOn::Connect::_setPendingSeek($C, 42000, $url);
    my $song = GNSong->new(client => $C, url => $url);
    $C->{song} = $song;
    @Slim::Utils::Log::INFO = ();
    my $r = gnt($song);
    my ($t) = transfer_posts();
    $outcome->($t) if $t;
    is("$r->{ok}/$r->{err}", '1/0', "GH247-RS14 ($label): precondition, the Browse fallback ran");
    is(ref($C->pluginData('connectPendingSeek')) || 0, 0, "GH247-RS14 ($label): the failed pull-back drops the remembered seek");
    is(scalar(grep { index($_, 'pending seek dropped (pullback_fallback') >= 0 } @Slim::Utils::Log::INFO), 1, "GH247-RS14 ($label): ... with reason pullback_fallback");
}

# --- GH223-O3: the session arrives with a start that issues its own playlist play -> the open is superseded
{
    my $url = moved_session();
    meta_for($url, 'DEADTRK');
    my $song = GNSong->new(client => $C, url => $url);
    $C->{song} = $song;
    my $r = gnt($song);
    my ($t) = transfer_posts();
    $t->fire_ok if $t;
    ev('start', 'TRK1');
    tick();
    is("$r->{ok}/$r->{err}", '0/0', 'GH223-O3: neither callback of the pending open runs (superseded)');
    my @pl = play_urls();
    is(scalar(@pl), 1, 'GH223-O3: exactly one playlist play (the start handler\'s)');
    like($pl[0] // '', qr{^playlist play spoton://connect-\d+$}, 'GH223-O3: ... and it is the live connect entry, no Browse play');
    is(scalar(transfer_posts()), 1, 'GH223-O3: still one transfer');
}

# --- GH223-O4: a change, or a start that issued no play -> the open continues on the live stream
{
    my $url = moved_session();
    meta_for($url, 'DEADTRK');
    my $song = GNSong->new(client => $C, url => $url);
    $C->{song} = $song;
    my $r = gnt($song);
    my ($t) = transfer_posts();
    $t->fire_ok if $t;
    ev('change', 'NEWTRK', 'OLDTRK');
    is("$r->{ok}/$r->{err}", '0/0', 'GH223-O4 (change): the confirmation is delivered on the next main-loop tick, not inside the handler');
    tick();
    is("$r->{ok}/$r->{err}", '1/0', 'GH223-O4 (change): successCb once');
    is($song->rawStreamUrl, undef, 'GH223-O4 (change): streamUrl NOT set, new() serves the live /stream');
    # 88 review WR-05: the player now plays the live session - it must hold the claim, or later
    # change events are dropped, an app pause is not applied and LMS pause/stop are not forwarded
    ok($CONNECT->isSpotifyConnect($C), 'GH223-O4 (change): the change that confirms the pull-back binds the Connect claim');
    is(scalar(play_urls()), 0, 'GH223-O4 (change): ... and still issues no playlist play (the pending open continues)');
    # LMS turns `pause 0` on a stopped player into a second `playlist jump` (Commands::playcontrolCommand)
    is_deeply([ cmds() ], [], 'GH223-O4 (change): ... and no forced unpause of the player that waits in TRACKWAIT');
    is($FETCH[-1] && $FETCH[-1][0], 'NEWTRK', 'GH223-O4 (change): the metadata of the new title is fetched (the handler goes on)');
    wire_reset();
    # the stream runs; the real _fetchTrackMetadata (stubbed here) tags the playing song as live ('info')
    $C->{playing} = 1;
    $C->{song}    = MockSong->new(url => $url, info => { live => 1 });
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    is_deeply([ map { $_->{url} =~ s{^http://127\.0\.0\.1:4242}{}r } posts() ], ['/control/pause'],
        'GH223-O4 (change): an LMS pause of the pulled-back session reaches the daemon');

    # ... and ONLY then: a change with no pull-back pending and no claim is still dropped (connect-guard)
    $url = moved_session();
    ev('change', 'NEWTRK', 'OLDTRK');
    ok(!$CONNECT->isSpotifyConnect($C), 'GH223-O4 (change, nothing pending): no claim is bound');
    is_deeply([ cmds() ], [], 'GH223-O4 (change, nothing pending): the event is dropped as before');

    $url = moved_session();
    meta_for($url, 'DEADTRK');
    $song = GNSong->new(client => $C, url => $url);
    $C->{song} = $song;
    $r = gnt($song);
    ($t) = transfer_posts();
    $t->fire_ok if $t;
    $Plugins::SpotOn::Unified::DaemonManager::UPTIME = 3;       # RESTART_START_GRACE: the start handler issues no play
    ev('start', 'TRK1');
    tick();
    is("$r->{ok}/$r->{err}", '1/0', 'GH223-O4 (start without play): successCb once');
    is($song->rawStreamUrl, undef, 'GH223-O4 (start without play): streamUrl NOT set');
    is(scalar(play_urls()), 0, 'GH223-O4 (start without play): the handler issued no playlist play');
}

# --- GH223-O4 (superseded): the pull-back's open was superseded by other content (88 review round 2 R2-WR-02)
# The connectTransferPending record outlives the open that asked for it (until the session arrives or
# TRANSFER_WAIT_S). A radio station started inside that window, then the session arrives as `change`:
# the claim must NOT be bound (the player does not play the session), and the Spotify title must not
# be fetched against the foreign song (connect-metadata-bleed)
{
    my $url = moved_session();
    meta_for($url, 'DEADTRK');
    my $song = GNSong->new(client => $C, url => $url);
    $C->{song} = $song;
    my $r = gnt($song);
    my ($t) = transfer_posts();
    $t->fire_ok if $t;
    # the user starts a radio station inside the wait window: the player plays something else now
    $C->{playing} = 1;
    $C->{song}    = MockSong->new(url => 'http://radio.example.test/stream.mp3');
    @FETCH = ();
    wire_reset();
    ev('change', 'NEWTRK', 'OLDTRK');
    tick();
    ok(!$CONNECT->isSpotifyConnect($C), 'GH223-O4 (superseded): no claim is bound for a player that plays other content');
    is(scalar(@FETCH), 0, 'GH223-O4 (superseded): no Spotify metadata fetch against the foreign song');
    is_deeply([ cmds() ], [], 'GH223-O4 (superseded): the change is dropped (connect-guard), nothing sent');
}

# --- GH223-O5: P1 IS the active Connect player -> no transfer, and its OWN live entry is not translated
# GH #219 WR-01 (88-08 rig, debug gh219-wr01-next-after-pause): this cell used to pin the translation of
# the claim holder's own last Connect entry as "today's order". That translation was only harmless while
# new() ignored it; with 88-06's streamUrl adoption it made an LMS jump (Next) on a live session open the
# helper's /track/<id> Browse endpoint, which shuts the player's own Spirc down (D-10), so the following
# /control/next + /control/play answered 409 (rig run 0031: V2 FAIL, 21 of 21 rows). A live title's record
# carries a spotifyUri too (Connect.pm _isDeadHistoryUrl note), so the cached record cannot tell live from history.
{
    my $url = moved_session();
    meta_for($url, 'LIVETRK');
    $CONNECT->bindConnectClaim($C, 'test');
    my $song = GNSong->new(client => $C, url => $url);
    $C->{song} = $song;
    my $r = gnt($song);
    is(scalar(posts()), 0, 'GH223-O5: the active Connect player sends no transfer');
    is("$r->{ok}/$r->{err}", '1/0', 'GH223-O5: the open of the live entry answers at once, successCb once');
    is($song->rawStreamUrl, undef, 'GH223-O5 / GH219-W1: the live entry is NOT translated to Browse');
    is($song->duration, undef, 'GH219-W1: no Browse duration is written onto the live entry');
    my $stream = $PH->new({ url => $url, client => $C, song => $song });
    is($stream && $stream->{url}, 'http://127.0.0.1:4242/stream',
        'GH219-W1: new() serves the live /stream relay, never a /track/<id> Browse URL that would preempt Spirc');
}

# --- GH219-W2: the claim holder opening a HISTORY entry (not its own last URL) still translates to Browse
{
    moved_session();
    $CONNECT->bindConnectClaim($C, 'test');
    my $hist = 'spoton://connect-777';
    meta_for($hist, 'HISTTRK');
    my $song = GNSong->new(client => $C, url => $hist);
    $C->{song} = $song;
    my $r = gnt($song);
    is(scalar(posts()), 0, 'GH219-W2: a history entry under a claim sends no POST');
    is("$r->{ok}/$r->{err}", '1/0', 'GH219-W2: the cached translation answers at once');
    is($song->rawStreamUrl, 'spoton://track:HISTTRK', 'GH219-W2: a history entry keeps the Browse translation (today\'s order)');
    my $stream = $PH->new({ url => $hist, client => $C, song => $song });
    is($stream && $stream->{url}, 'http://127.0.0.1:4242/track/HISTTRK', 'GH219-W2: new() builds the /track/<id> Browse URL for it (88-06 repair kept)');
}

# --- GH219-W3: a role without transferBack (Soloist) keeps today's translation under a claim (D-06)
{
    my $url = moved_session();
    meta_for($url, 'LIVETRK');
    $CONNECT->bindConnectClaim($C, 'test');
    my $song = GNSong->new(client => $C, url => $url);
    $C->{song} = $song;
    my $r;
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Unified::DaemonManager::backendFor = sub { NoTransferRole->new };
        local *Plugins::SpotOn::Unified::DaemonManager::backendClass = sub { 'NoTransferRole' };
        $r = gnt($song);
    }
    is("$r->{ok}/$r->{err}", '1/0', 'GH219-W3: a role without transferBack answers at once');
    is($song->rawStreamUrl, 'spoton://track:LIVETRK', 'GH219-W3: Soloist behaviour unchanged (D-06): translation as before');
}

# --- GH219-W4: the claim is gone (session moved away): the own last entry is still the dead-URL path (88-06 unchanged)
{
    my $url = moved_session();
    meta_for($url, 'DEADTRK');
    my $song = GNSong->new(client => $C, url => $url);
    $C->{song} = $song;
    my $r = gnt($song);
    is(scalar(transfer_posts()), 1, 'GH219-W4: without the claim the own last entry still pulls back first (one transfer)');
    is("$r->{ok}/$r->{err}", '0/0', 'GH219-W4: and waits for the outcome');
}

# --- GH223-O6: a role without transferBack (Soloist) keeps today's path
{
    my $url = moved_session();
    meta_for($url, 'DEADTRK');
    my $song = GNSong->new(client => $C, url => $url);
    $C->{song} = $song;
    my $r;
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Unified::DaemonManager::backendFor = sub { NoTransferRole->new };
        local *Plugins::SpotOn::Unified::DaemonManager::backendClass = sub { 'NoTransferRole' };
        $r = gnt($song);
    }
    is(scalar(posts()), 0, 'GH223-O6: a role without transferBack sends no transfer');
    is("$r->{ok}/$r->{err}", '1/0', 'GH223-O6: today\'s path answers at once');
}

# --- GH223-O7: another dead connect-* URL (a history entry) translates at once
{
    moved_session();
    my $hist = 'spoton://connect-777';
    meta_for($hist, 'HISTTRK');
    my $song = GNSong->new(client => $C, url => $hist);
    $C->{song} = $song;
    my $r = gnt($song);
    is(scalar(posts()), 0, 'GH223-O7: a history entry that is not the last Connect URL sends no POST');
    is("$r->{ok}/$r->{err}", '1/0', 'GH223-O7: the cached translation answers at once');
    is($song->rawStreamUrl, 'spoton://track:HISTTRK', 'GH223-O7: ... with the Browse translation');
}

# --- GH223-O8: a look-ahead open (another song is playing) translates at once
{
    my $url = moved_session();
    meta_for($url, 'DEADTRK');
    $C->{song} = MockSong->new(url => 'spoton://track:PLAYING');
    my $song = GNSong->new(client => $C, url => $url);
    my $r = gnt($song);
    is(scalar(posts()), 0, 'GH223-O8: a look-ahead open sends no POST');
    is("$r->{ok}/$r->{err}", '1/0', 'GH223-O8: today\'s immediate translation');
    is($song->rawStreamUrl, 'spoton://track:DEADTRK', 'GH223-O8: ... with the Browse translation');
}

# --- GH223-O9 (88 review WR-04): the Browse fallback is terminal for LMS's own failure retry.
# When the fallback stream fails to start (404 from /track/<id>, PROBLEM_OPENING), LMS retries by
# itself (StreamingController::_StopNextIfMore: _Stop, then _getNextTrack) with a FRESH Song for the
# same entry as the only queued song - the same shape as an explicit Play, with no user gesture.
# That retry must not send a second /control/transfer (T-88-12).
{
    my $url = moved_session();
    meta_for($url, 'DEADTRK');
    my $song = GNSong->new(client => $C, url => $url);
    $C->{song} = $song;
    my $r = gnt($song);
    my ($t) = transfer_posts();
    $t->fire_ok if $t;
    timeout();
    is("$r->{ok}/$r->{err}", '1/0', 'GH223-O9: precondition, the first open fell back to Browse');
    is(scalar(transfer_posts()), 1, 'GH223-O9: precondition, one transfer for the gesture');

    my $retry = GNSong->new(client => $C, url => $url);      # LMS's retry: a fresh Song, playingSong
    $C->{song} = $retry;
    my $r2 = gnt($retry);
    is(scalar(transfer_posts()), 1, 'GH223-O9: the retry open of the fallen-back entry sends NO second /control/transfer');
    is("$r2->{ok}/$r2->{err}", '1/0', 'GH223-O9: ... it answers at once');
    is($retry->rawStreamUrl, 'spoton://track:DEADTRK', 'GH223-O9: ... with the Browse translation');

    # the mark is bounded in time: a Play after the hold is a new gesture and pulls again (D-03)
    my $hold = $PH->can('PULLBACK_FALLBACK_HOLD_S') ? $PH->PULLBACK_FALLBACK_HOLD_S : undef;
    ok(defined $hold && $hold >= 10 && $hold <= 60, 'GH223-O9: PULLBACK_FALLBACK_HOLD_S exists and is short (10..60 s)');
    my $mark = $C->pluginData('connectPullbackFellBack');
    ok(ref $mark eq 'HASH' && ($mark->{url} // '') eq $url, 'GH223-O9: the fallback is recorded for the entry');
    $mark->{at} -= ($hold // 30) + 1 if ref $mark eq 'HASH';
    my $later = GNSong->new(client => $C, url => $url);
    $C->{song} = $later;
    my $r3 = gnt($later);
    is(scalar(transfer_posts()), 2, 'GH223-O9: a Play after the hold tries the pull-back again');
    is("$r3->{ok}/$r3->{err}", '0/0', 'GH223-O9: ... and waits for its outcome');
}
{
    # a refused transfer marks the entry as well; a new Connect entry clears the mark
    my $url = moved_session();
    meta_for($url, 'DEADTRK');
    my $song = GNSong->new(client => $C, url => $url);
    $C->{song} = $song;
    my $r = gnt($song);
    my ($t) = transfer_posts();
    $t->fire_error('503 Service Unavailable', Resp503->new('Retry-After' => 2)) if $t;
    my $retry = GNSong->new(client => $C, url => $url);
    $C->{song} = $retry;
    my $r2 = gnt($retry);
    is(scalar(transfer_posts()), 1, 'GH223-O9 (refused): the retry open sends no second transfer either');
    is("$r2->{ok}/$r2->{err}", '1/0', 'GH223-O9 (refused): ... and answers at once');
    ev('start', 'TRK2');
    ok(!ref $C->pluginData('connectPullbackFellBack'), 'GH223-O9: a new Connect entry (start -> playlist play) clears the mark');
}

# ============================================================
# 88-06 Task 2 (D-05, GH #159): the session moved from LMS player P1 to P2. Play on P1
# (paused: _onPause pass-through; stopped: the open path) pulls it back the same way, and
# P2 stops in BOTH arrival orders. The two players have their own helper ports.
# ============================================================
{
    package PortHelper;        # a helper with its own stream port
    sub new { my ($c, $port) = @_; return bless { port => $port }, $c; }
    sub alive { 1 }
    sub _streamPort { $_[0]{port} }
}
my ($P1, $P2);
my %PORT_OF;
{
    no warnings 'redefine';
    my $orig_helper = \&Plugins::SpotOn::Unified::DaemonManager::helperForClient;
    my $orig_port   = \&Plugins::SpotOn::Unified::DaemonManager::streamPortForClient;
    *Plugins::SpotOn::Unified::DaemonManager::helperForClient = sub {
        my ($class, $id) = @_;
        $id = $id->id if ref $id;
        return PortHelper->new($PORT_OF{$id}) if defined $id && exists $PORT_OF{$id};
        return $orig_helper->(@_);
    };
    *Plugins::SpotOn::Unified::DaemonManager::streamPortForClient = sub {
        my ($class, $id) = @_;
        $id = $id->id if ref $id;
        return $PORT_OF{$id} if defined $id && exists $PORT_OF{$id};
        return $orig_port->(@_);
    };
}

# P1 had the session (its own `start` issued playlist play connect-<ts>), P2 holds the claim now
sub two_players {
    $CONNECT->releaseConnectClaim($P2) if $P2;
    fresh(playing => 0);
    $P1 = $C;
    ev('start', 'TRK1');
    my ($url) = map { $_->{args}[2] } grep { ($_->{args}[0] // '') eq 'playlist' && ($_->{args}[1] // '') eq 'play' } sent();
    $P2 = MockClient->new(playing => 1, song => MockSong->new(url => 'spoton://connect-8', info => { live => 1 }));
    $CONNECT->bindConnectClaim($P2, 'test');
    %PORT_OF = ($P1->id => 4251, $P2->id => 4252);
    $P1->pluginData(connectStartTime => 1);
    wire_reset();
    return $url;
}
sub p1_posts { return map { $_->{url} =~ s{^http://127\.0\.0\.1:}{}r } posts(); }

# --- GH159-C1: P2 holds the claim; Play (unpause) on P1's stale live stream reaches P1's daemon
{
    my $url = two_players();
    $P1->{song}   = MockSong->new(url => $url, info => { live => 1 });
    $P1->{paused} = 1;
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    is_deeply([ p1_posts() ], ['4251/control/play'], "GH159-C1: unpause on P1's stale stream while P2 holds the claim: /control/play to P1's own daemon port");
    is($CONNECT->isSpotifyConnect($P2), 1, 'GH159-C1: P2 keeps the claim until the session really moves');
}

# --- GH159-C2: P1's daemon answers 409 -> eject + reopen on P1, and the reopen transfers to P1's port
{
    my $url = two_players();
    $P1->{song}   = MockSong->new(url => $url, info => { live => 1 });
    $P1->{paused} = 1;
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    my ($play) = posts();
    $play->fire_error('409 Conflict', undef) if $play;
    is_deeply([ cmds() ], ['stop', 'play'], 'GH159-C2: the 409 ejects and reopens (stop, play)');
    is_deeply([ map { $_->{id} } sent() ], [ $P1->id, $P1->id ], 'GH159-C2: both requests address P1, not the claim holder');
    is($CONNECT->isSpotifyConnect($P2), 1, "GH159-C2: P1's 409 does not touch P2's claim (88 review CR-01)");
    meta_for($url, 'DEADTRK');
    my $song = GNSong->new(client => $P1, url => $url);
    $P1->{song} = $song;                                   # the reopen: P1's playingSong
    my $r = gnt($song);
    my @t = grep { $_ =~ m{/control/transfer$} } p1_posts();
    is_deeply(\@t, ['4251/control/transfer'], 'GH159-C2: the reopen sends exactly one /control/transfer, to P1\'s port');
    is("$r->{ok}/$r->{err}", '0/0', 'GH159-C2: the open waits for the outcome');
}

# --- GH159-C3: P1's start arrives first (pull-back worked), then P2's stop inactive pauses P2
{
    two_players();
    ev('start', 'TRK1');                                   # P1 (= $C): the claim moves to P1
    ok($CONNECT->isSpotifyConnect($P1), 'GH159-C3: precondition, the claim moved to P1');
    wire_reset();
    $C = $P2;
    ev('stop', 'inactive');                                # P2's own session end, P2 plays its live connect stream
    $C = $P1;
    is_deeply([ cmds() ], ['pause 1'], "GH159-C3: P2's stop inactive pauses P2 although the claim sits on P1");
    my @c3 = sent();
    is($c3[0] && $c3[0]{id}, $P2->id, 'GH159-C3: the pause addresses P2');
    is($c3[0] && $c3[0]{source}, $CONNECT_SRC, 'GH159-C3: the pause is source-marked');
    ok($CONNECT->isSpotifyConnect($P1), 'GH159-C3: the claim stays with P1');
}

# --- GH159-C6: the other arrival order - P2's stop inactive first (P2 holds the claim), then P1's start
{
    two_players();
    wire_reset();
    $C = $P2;
    ev('stop', 'inactive');
    $C = $P1;
    is_deeply([ cmds() ], ['pause 1'], 'GH159-C6: P2 holding the claim: its stop inactive pauses it');
    ok(!$CONNECT->isSpotifyConnect($P2), 'GH159-C6: ... and the claim is released');
    wire_reset();
    ev('start', 'TRK1');
    ok($CONNECT->isSpotifyConnect($P1), 'GH159-C6: then P1\'s start takes the claim');
}

# --- GH159-C7: a translated Browse fallback is not the Connect session
{
    two_players();
    $P2->{song} = MockSong->new(url => 'spoton://connect-8', streamUrl => 'spoton://track:ID1', info => { live => 1 });
    $CONNECT->releaseConnectClaim($P2);                    # no claim anywhere
    wire_reset();
    $C = $P2;
    ev('stop', 'inactive');
    $C = $P1;
    is_deeply([ cmds() ], [], 'GH159-C7: stop inactive on a player playing a translated Browse entry does not pause it');
}

# --- GH159-C4: a plain pause/stop/unpause from P1 stays ignored while P2 holds the claim and P1 has no stale stream
{
    two_players();
    $P1->{song}   = MockSong->new(url => 'spoton://track:BRW1', info => undef);
    $P1->{playing} = 1;
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    Plugins::SpotOn::Connect::_onPause(pause_req('stop', undef));
    $P1->{paused} = 1; $P1->{playing} = 0;
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 0));
    is(scalar(posts()), 0, 'GH159-C4: pause / stop / unpause of a Browse stream on P1 while P2 holds the claim: nothing forwarded');

    two_players();
    $P1->{song}    = MockSong->new(url => 'spoton://connect-9', info => { live => 1 });
    $P1->{playing} = 1;
    Plugins::SpotOn::Connect::_onPause(pause_req('pause', 1));
    Plugins::SpotOn::Connect::_onPause(pause_req('stop', undef));
    is(scalar(posts()), 0, 'GH159-C4: a plain pause / stop of P1\'s live stream while P2 holds the claim: still ignored (only the unpause passes)');
}

# --- GH159-C5: P2 holds the claim, P1 is stopped and LMS opens P1's last Connect entry -> the transfer goes to P1's port
{
    my $url = two_players();
    $CONNECT->_rememberConnectPlayUrl($P2, 'spoton://connect-555') if $CONNECT->can('_rememberConnectPlayUrl');
    meta_for($url, 'DEADTRK');
    my $song = GNSong->new(client => $P1, url => $url);
    $P1->{song} = $song;
    my $r = gnt($song);
    is_deeply([ p1_posts() ], ['4251/control/transfer'], "GH159-C5: the open of P1's last Connect entry transfers via P1's port (P2's claim does not block it)");
    is("$r->{ok}/$r->{err}", '0/0', 'GH159-C5: the open waits for the outcome');
}
$CONNECT->releaseConnectClaim($P2) if $P2;

# ============================================================
# 88-10 (D-20, IN-05 of the #216 review): a stale `stop inactive` cannot end the current
# Connect session. The 88-05 helper numbers its sessions: `start <id> 0 <counter>` (_p4) and
# `stop inactive <counter>` (_p3). Perl stores the counter at `start` and compares it at the
# session end; an absent counter (Soloist, old helper) counts as a match (D-06).
# (This file runs with INFOLOG off, so the info line itself is not asserted: the observable
# contract is the behaviour - pause, power restore, claim and the stored counter.)
# ============================================================
sub in05_session {
    my ($counter) = @_;
    fresh(playing => 0, power => 1);
    ev('start', 'TRK111', 0, $counter);
    $C->{playing} = 1;
    $C->{song}    = MockSong->new(url => 'spoton://connect-9', info => { live => 1 });
    @Slim::Control::Request::SENT = ();
    return;
}

# IN05-C1: the counter of the session is 2, a late `stop inactive` of session 1 arrives
in05_session('2');
ok($CONNECT->isSpotifyConnect($C), 'IN05-C1: precondition, the start bound the claim');
is($C->pluginData('connectSessionCounter'), '2', 'IN05-C1: precondition, start _p4 "2" is stored as the session counter');
ev('stop', 'inactive', '1');
is_deeply([ cmds() ], [], 'IN05-C1: stale stop inactive (counter 1, current 2): no pause');
is(prev_power($C), 1, 'IN05-C1: ... no power restore (the saved pre-Connect state is untouched)');
ok($CONNECT->isSpotifyConnect($C), 'IN05-C1: ... the claim is kept');
is($C->pluginData('connectSessionCounter'), '2', 'IN05-C1: ... the stored counter is kept');

# IN05-C2: the matching counter ends the session as today
in05_session('2');
ev('stop', 'inactive', '2');
is_deeply([ cmds() ], ['pause 1'], 'IN05-C2: stop inactive with the matching counter: pause as today');
is(prev_power($C), undef, 'IN05-C2: ... the saved power state is consumed (restore ran)');
ok(!$CONNECT->isSpotifyConnect($C), 'IN05-C2: ... the claim is released');
is($C->pluginData('connectSessionCounter'), '', 'IN05-C2: ... the stored counter is cleared');

# IN05-C3: no counter on the stop (Soloist / old helper) = match (D-06)
in05_session('2');
ev('stop', 'inactive');
is_deeply([ cmds() ], ['pause 1'], 'IN05-C3: stop inactive without a counter: pause as today (absence = match)');
ok(!$CONNECT->isSpotifyConnect($C), 'IN05-C3: ... the claim is released');
# ... and a non-digit counter is no counter either (digits-only parse)
in05_session('2');
ev('stop', 'inactive', 'abc');
is_deeply([ cmds() ], ['pause 1'], 'IN05-C3: a non-digit counter on the stop counts as absent: pause as today');

# IN05-C4: Soloist's 'restored' marker in _p4 keeps its meaning and stores no counter
fresh(playing => 0, power => 1);
ev('start', 'TRK111', 0, 'restored');
is_deeply([ cmds() ], [], "IN05-C4: start with _p4 'restored' still suppresses the autoplay (no playlist play)");
ok(!defined $C->pluginData('connectSessionCounter'), "IN05-C4: ... and stores no counter");
# a start without any counter stores nothing and today's stop inactive still ends it
fresh(playing => 0, power => 1);
ev('start', 'TRK111');
ok(!defined $C->pluginData('connectSessionCounter'), 'IN05-C4: a start without _p4 stores no counter');

# IN05-C5: `start <id> 0 <n>` - the start position 0 is ignored (no progress), the counter is read from _p4, not _p3
fresh(playing => 0, power => 1);
ev('start', 'TRK111', 0, '7');
ok(!defined $C->pluginData('progress'), 'IN05-C5: start <id> 0 <n> sets no progress (start position 0 ignored)');
is($C->pluginData('connectSessionCounter'), '7', 'IN05-C5: the counter comes from _p4 (a 0 in _p3 is the position)');

# IN05-C6: a start suppressed by the restart gate still stores its counter, so the current
# session's own `stop inactive` is not ignored as stale (round-3 finding: the store sits ABOVE the suppression return)
fresh(playing => 0, power => 1);
$Plugins::SpotOn::Unified::DaemonManager::UPTIME = 1.5;       # daemon respawned 1.5 s ago, idle player
ev('start', 'TRK333', 0, '3');
is_deeply([ cmds() ], [], 'IN05-C6: precondition, the restart gate suppressed the start (no playlist play)');
is($C->pluginData('connectSessionCounter'), '3', 'IN05-C6: a suppressed start still stores its counter');
$C->{playing} = 1;
$C->{song}    = MockSong->new(url => 'spoton://connect-9', info => { live => 1 });
$CONNECT->bindConnectClaim($C, 'test');
@Slim::Control::Request::SENT = ();
ev('stop', 'inactive', '3');
is_deeply([ cmds() ], ['pause 1'], 'IN05-C6: the following stop inactive of the SAME counter is not stale: pause as today');
is($C->pluginData('connectSessionCounter'), '', 'IN05-C6: ... and clears the stored counter');
$Plugins::SpotOn::Unified::DaemonManager::UPTIME = 0;

# ============================================================
# 90.1-03 L1 (D-03, T-90.1-07): the librespot role (claimPerAccount 0) keeps ONE
# claim: a second start, resume or bind drops the first, exactly as the old
# scalar did; a release of the player that lost it leaves the holder alone.
# ============================================================
{
    fresh(playing => 0, power => 1, song => undef);
    my $p1 = $C;
    is($Plugins::SpotOn::Unified::DaemonManager::HELPER ? 1 : 0, 1, '90.1-03 L1: a librespot helper is in place');
    is(Plugins::SpotOn::Backend::Librespot->new($p1->id)->capabilities->{claimPerAccount}, 0, '90.1-03 L1: the real librespot role declares claimPerAccount 0');
    ev('start', 'TRK901');
    ok($CONNECT->isSpotifyConnect($p1), '90.1-03 L1: start binds P1');

    my $p2 = MockClient->new(playing => 0, power => 1);
    $C = $p2;
    ev('start', 'TRK902');
    ok($CONNECT->isSpotifyConnect($p2), '90.1-03 L1: start on P2 binds P2');
    ok(!$CONNECT->isSpotifyConnect($p1), '90.1-03 L1: ... and drops P1 (one claim, as the scalar did)');

    $C = $p1;
    ev('resume', 'TRK903', '12.5');
    ok($CONNECT->isSpotifyConnect($p1), '90.1-03 L1: resume on P1 re-establishes P1');
    ok(!$CONNECT->isSpotifyConnect($p2), '90.1-03 L1: ... and drops P2');

    $CONNECT->bindConnectClaim($p2, 'transfer');
    ok($CONNECT->isSpotifyConnect($p2), '90.1-03 L1: a bind of P2 holds P2');
    ok(!$CONNECT->isSpotifyConnect($p1), '90.1-03 L1: ... and drops P1');

    $CONNECT->releaseConnectClaim($p1, 'test');
    ok($CONNECT->isSpotifyConnect($p2), '90.1-03 L1: the release of P1 (not a holder) leaves P2 holding');
    $CONNECT->releaseConnectClaim($p2, 'test');
    ok(!$CONNECT->isSpotifyConnect($p2), '90.1-03 L1: the release of P2 clears P2');
}

# ------------------------------------------------------------
# 96.4 D-03 (GH #247 family): a relative seek to 0:00 while the session is paused. LMS _JumpPaused stores
# resumeTime 0 without asking the protocol handler; the Play then runs _JumpToTime(0), which asks
# ProtocolHandler::canDoAction('rew') before it restarts. The real ProtocolHandler and the real Connect.pm
# answer here (the claim is held, the marks come from the real _onSeek); the librespot role has no restart
# allowance of its own (query returns undef), so a veto here left LMS PAUSED and _onLmsPlay saw lms_paused.
# The count of consumeRestartAllowance questions shows the one-shot allowance of `jump +0` stays untouched.
# ------------------------------------------------------------
{
    my @asked;
    my $orig_query = \&Plugins::SpotOn::Backend::Librespot::query;
    no warnings 'redefine';
    local *Plugins::SpotOn::Backend::Librespot::query = sub { push @asked, $_[1] // ''; goto &$orig_query; };
    local $main::INFO_ON = 1;

    # D-03a: pause, relative seek that lands on 0 (the real _onSeek stamps the mark), then LMS `play`
    gh219_setup();
    gh219_material_pause();
    ev('stop');
    gh219_apply_sent();
    gh247_paused_seek('-79');
    is_deeply([ map { $C->pluginData($_) // 0 } qw(connectSessionPaused connectPausedSeek) ], [1, 1],
        '96.4 D-03 precondition: the session is paused and the paused seek stamped the mark');
    my $url = $LMS->{song}->url;
    my $allowed;
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    @asked = ();
    gh247_play(gh247_req('play'), 'resumeAfterSeekToZero', sub { $allowed = $PH->canDoAction($C, $url, 'rew'); return $allowed; });
    ok($allowed, '96.4 D-03 a: canDoAction(rew) allows the LMS restart after a paused seek to 0:00');
    is($LMS->{ps}, 'BUFFERING', '96.4 D-03 a: ... LMS leaves PAUSED (BUFFERING, the state the GH #247 forward handles)');
    is_deeply([ gh219_post_urls() ], ['/control/play'], '96.4 D-03 a: exactly one /control/play is posted');
    is(gh247_info_hits(), 1, '96.4 D-03 a: ... with exactly one forwarding INFO line');
    is($C->pluginData('connectPausedSeek'), 0, '96.4 D-03 a: the paused-seek mark is cleared by the forwarded play');
    is(scalar(grep { $_ eq 'consumeRestartAllowance' } @asked), 0, '96.4 D-03 a: the one-shot restart allowance is not consumed');

    # D-03b: no paused seek (mark 0): the veto stays, GH219-C5 style (Previous while paused stays paused)
    gh219_setup();
    gh219_material_pause();
    ev('stop');
    gh219_apply_sent();
    is($C->pluginData('connectPausedSeek') // 0, 0, '96.4 D-03 b precondition: no paused seek, mark 0');
    $url = $LMS->{song}->url;
    @asked = ();
    is($PH->canDoAction($C, $url, 'rew'), 0, '96.4 D-03 b: paused session without the mark: canDoAction(rew) still blocks');
    is(scalar(grep { $_ eq 'consumeRestartAllowance' } @asked), 1, '96.4 D-03 b: ... and the allowance question is still asked once');

    # D-03c: mark set but the session is not paused (the app resumed): the veto stays
    gh219_setup();
    gh219_material_pause();
    ev('stop');
    gh219_apply_sent();
    gh247_paused_seek('-79');
    $C->pluginData(connectSessionPaused => 0);
    $url = $LMS->{song}->url;
    is($C->pluginData('connectPausedSeek'), 1, '96.4 D-03 c precondition: the mark is set');
    is($PH->canDoAction($C, $url, 'rew'), 0, '96.4 D-03 c: mark set but session not paused: canDoAction(rew) blocks');

    # D-03d: both marks set, but the action is not 'rew': unchanged (allowed), and no side effect on the marks
    gh219_setup();
    gh219_material_pause();
    ev('stop');
    gh219_apply_sent();
    gh247_paused_seek('-79');
    $url = $LMS->{song}->url;
    is($PH->canDoAction($C, $url, 'pause'), 1, '96.4 D-03 d: other actions stay allowed');
    is($C->pluginData('connectPausedSeek'), 1, '96.4 D-03 d: ... and canDoAction never touches the mark');
}

# 96.4 D-01 M9 (mutant on the stale gate): the statement tagged `# 96.4 stale gate` is neutralized in a COPY of
# Connect.pm (it declares $stale, so a bare deletion would not compile under strict; the replacement is
# `my $stale = 0;`, i.e. the stale case never exists) and this file is run against that copy in a child
# process (SPOTON_MODULE_ROOT, as the 84-06 mutation proofs do). G1a must fail there; the live run above is
# the control that G1a passes with the real file.
unless ($ENV{SPOTON_T56_M9_CHILD}) {
    my $src_root = "$project_dir/Plugins/SpotOn";
    open(my $in, '<', "$src_root/Connect.pm") or die "M9: cannot read Connect.pm: $!";
    my $orig = do { local $/; <$in> };
    close($in);
    my $mutant = $orig;
    my $n = ($mutant =~ s/^[^\n]*# 96\.4 stale gate[^\n]*$/    my \$stale = 0;   # M9 mutant/mg);
    is($n, 1, '96.4 D-01 M9: exactly one statement carries the stale-gate tag in Connect.pm');

    my $m9 = tempdir(CLEANUP => 1);
    make_path("$m9/Plugins/SpotOn");
    for my $e (glob("$project_dir/Plugins/*"), glob("$src_root/*")) {
        my ($dir, $name) = $e =~ m{^(.*)/([^/]+)$};
        next if $dir eq $src_root && $name eq 'Connect.pm';
        next if $dir ne $src_root && $name eq 'SpotOn';
        my $dest = ($dir eq $src_root ? "$m9/Plugins/SpotOn/$name" : "$m9/Plugins/$name");
        symlink($e, $dest) or die "M9: symlink $e: $!";
    }
    open(my $out, '>', "$m9/Plugins/SpotOn/Connect.pm") or die "M9: cannot write mutant: $!";
    print $out $mutant;
    close($out);

    my $tap = do {
        local $ENV{SPOTON_MODULE_ROOT} = $m9;
        local $ENV{SPOTON_T56_M9_CHILD} = 1;
        # stderr is folded in so the child's expected failure diagnostics stay out of this run's output
        open(my $ph, '-|', "'$^X' '$0' 2>&1") or die "M9: cannot run the child: $!";
        local $/;
        my $o = <$ph>;
        close($ph);
        $o;
    };
    like($tap, qr/^not ok \d+ - 96\.4 D-01 G1a: claim released, session ended/m,
        '96.4 D-01 M9: with the stale gate neutralized G1a fails (the gate is load-bearing)');
    unlike($tap, qr/^not ok \d+ - 96\.4 D-01 G1b/m,
        '96.4 D-01 M9: ... while G1b still passes (the mutant only removes the stale forward)');
}

# ============================================================
# 98-04 (HARD-02): Connect::_connectItem anchors the spotify: form AND the bare id with \z, so an
# item string with a newline directly after the id yields no item.
# ============================================================
{
    my $f  = Plugins::SpotOn::Connect->can('_connectItem');
    my $id = 'e' x 22;
    my @w;
    local $SIG{__WARN__} = sub { push @w, @_ };
    ok($f, 'HARD-02 Connect: _connectItem is there');
    my $row = sub { my @r = $f ? $f->($_[0]) : ('no-sub'); return \@r };
    is_deeply($row->("spotify:track:$id"), [ 'track', $id, 1 ], 'HARD-02 Connect: a plain spotify:track: item is accepted');
    is_deeply($row->($id), [ 'track', $id, 0 ], 'HARD-02 Connect: a plain bare id is accepted');
    is_deeply($row->("spotify:track:$id\n"), [], 'HARD-02 Connect: a spotify:track: item with a newline directly after the id gives no item');
    is_deeply($row->("spotify:episode:$id\n"), [], 'HARD-02 Connect: a spotify:episode: item with a trailing newline gives no item');
    is_deeply($row->("$id\n"), [], 'HARD-02 Connect: a bare id with a trailing newline gives no item');
    is_deeply($row->(''), [], 'HARD-02 Connect: the empty item gives no item');
    is_deeply($row->(undef), [], 'HARD-02 Connect: an undef item gives no item');
    is(scalar(grep { /uninitialized/ } @w), 0, 'HARD-02 Connect: no uninitialized-value warning') or diag(join('', @w));
}

# ============================================================
# 98-08 (D-09, GH #237): the ignored-stop lines say how far into the start grace the stop came.
# since_start_ms / grace_left_ms are appended at the END of the INFO line and of both [DIAG] stop forms
# (grace_left_ms=0 outside the grace); the seam is connectStartTime (CONNECT_START_GRACE is 12 s).
# ============================================================
sub d09_stop {
    my (%a) = @_;
    fresh(playing => 1, strict => 0, song => MockSong->new(url => 'spoton://connect-9', info => 1));
    $CONNECT->bindConnectClaim($C, 'test');
    $C->pluginData(connectStartTime => $a{start});
    local $main::INFO_ON = 1;
    local $Slim::Utils::Prefs::FAKE{diagnosticMode} = 1;
    @Slim::Utils::Log::INFO = ();
    @Slim::Utils::Log::WARN = ();
    ev('stop');
    return;
}
sub d09_line {
    my ($lit, @lines) = @_;
    return (grep { index($_, $lit) >= 0 } @lines)[0] // '';
}
{
    d09_stop(start => Time::HiRes::time() - 1.2);
    my $info = d09_line('Ignoring spurious stop during Connect session setup grace period', @Slim::Utils::Log::INFO);
    my ($since, $left) = $info =~ /grace period since_start_ms=(\d+) grace_left_ms=(\d+)$/ ? ($1, $2) : (-1, -1);
    ok($since >= 1200 && $since < 2500, "D-09 grace: the INFO line ends with since_start_ms of a stop 1.2 s into the grace ($since)")
        or diag("INFO: $info");
    is($left, 12000 - $since, 'D-09 grace: ... and grace_left_ms is the rest of the 12 s window');
    my $diag = d09_line('stop: player=' . $C->id, @Slim::Utils::Log::WARN);
    like($diag, qr/ gracePeriod=1 elapsed=-?\d+\.\d+ since_start_ms=\d+ grace_left_ms=[1-9]\d*$/,
        'D-09 grace: the [DIAG] gracePeriod=1 line ends with both fields, grace_left_ms above 0');
}
{
    d09_stop(start => 1);
    my $diag = d09_line('stop: player=' . $C->id, @Slim::Utils::Log::WARN);
    like($diag, qr/ gracePeriod=0 elapsed=-?\d+\.\d+ since_start_ms=\d+ grace_left_ms=0$/,
        'D-09 grace: after the grace the [DIAG] gracePeriod=0 line ends with grace_left_ms=0');
    is(d09_line('Ignoring spurious stop', @Slim::Utils::Log::INFO), '', 'D-09 grace: ... and no ignored-stop INFO line');
}

# ============================================================
# 98-08 (D-10, Perl side): single-line diagnostics of the 2026-12-19 candidates. Cells are named `D-10 ...`.
# ============================================================
sub d10_lines { my ($lit, @lines) = @_; return grep { index($_, $lit) >= 0 } @lines; }

# D-10 spurious resume: the dead-history drop is a WARN (the GH250-3 shape)
{
    local $main::INFO_ON = 1;
    gh250_setup();
    my $old = 'spoton://connect-77';
    $Slim::Utils::Cache::STORE{ 'spoton_meta_' . md5_hex($old) } = { spotifyUri => 'spotify:track:OLD' };
    $LMS->{song} = MockSong->new(url => $old, info => undef);
    gh219_reset_wire();
    @Slim::Utils::Log::INFO = ();
    @Slim::Utils::Log::WARN = ();
    ev('resume', 'TRK203', '3.0');
    is(scalar(d10_lines('Dropping spurious resume for dead history URL', @Slim::Utils::Log::WARN)), 1,
        'D-10 spurious resume: the dead-history drop is logged once as WARN');
    is(scalar(d10_lines('Dropping spurious resume for dead history URL', @Slim::Utils::Log::INFO)), 0,
        'D-10 spurious resume: ... and no longer as INFO');
}

# D-10 no claim: a daemon change / seek event dropped by the connect-guard logs ONE INFO per player and title
{
    local $main::INFO_ON = 1;
    my $ida = 'a' x 22;
    my $idb = 'b' x 22;
    fresh(playing => 1, song => MockSong->new(url => 'spoton://track:BRW', info => undef));
    @Slim::Utils::Log::INFO = ();
    ev('change', $ida, '', '');
    ev('change', $ida, '', '');
    my $mac = $C->id;
    my @h = d10_lines('daemon change event ignored without a claim', @Slim::Utils::Log::INFO);
    is(scalar(@h), 1, 'D-10 no claim: two change events for the same player and title give one INFO line');
    is($h[0] // '', "SpotOn Connect: daemon change event ignored without a claim (mac=$mac title=$ida)",
        'D-10 no claim: ... naming the player and the title, nothing else');
    ev('change', $idb, '', '');
    is(scalar(d10_lines('daemon change event ignored without a claim', @Slim::Utils::Log::INFO)), 2,
        'D-10 no claim: another title gives one more line');
    @Slim::Utils::Log::INFO = ();
    $C->pluginData(eventTrackUri => "spotify:track:$ida");
    ev('seek', '30.5');
    ev('seek', '31.5');
    my @s = d10_lines('daemon seek event ignored without a claim', @Slim::Utils::Log::INFO);
    is(scalar(@s), 1, 'D-10 no claim: two seek events for the same player and title give one INFO line');
    is($s[0] // '', "SpotOn Connect: daemon seek event ignored without a claim (mac=$mac title=$ida)",
        'D-10 no claim: ... the seek line names the player and the title');
}

# D-10 _onSeek: one DEBUG decision line per LMS seek
{
    local $main::DEBUG_ON = 1;
    connect_player();
    @Slim::Utils::Log::DEBUG = ();
    Plugins::SpotOn::Connect::_onSeek(seek_req(42));
    my @d = d10_lines('_onSeek: ', @Slim::Utils::Log::DEBUG);
    is(scalar(@d), 1, 'D-10 _onSeek: a claimed seek logs one decision line');
    is($d[0] // '', '_onSeek: target_ms=42000 claimed=1 connectSessionPaused=0 pausedStreamGone=0 pausedSeek=0',
        'D-10 _onSeek: ... with target, claim, session pause, stream gone and the paused-seek mark');
    fresh(playing => 1, song => MockSong->new(url => 'spoton://connect-9', info => { live => 1 }));
    @Slim::Utils::Log::DEBUG = ();
    Plugins::SpotOn::Connect::_onSeek(seek_req(7));
    is_deeply([ d10_lines('_onSeek: ', @Slim::Utils::Log::DEBUG) ], ['_onSeek: no claim - seek not forwarded target_ms=7000'],
        'D-10 _onSeek: a seek without a claim logs the no-claim form');
}

# D-10 unpause of a changed title: the plain unpause of a paused title that differs from the one the app resumes
{
    my $ta = 'a' x 22;
    my $tb = 'b' x 22;
    my $run = sub {
        my ($resume_id) = @_;
        gh219_setup();
        $C->pluginData(eventTrackUri => "spotify:track:$ta");
        ev('stop');
        gh219_apply_sent();
        gh219_deliver();
        gh219_reset_wire();
        @Slim::Utils::Log::WARN = ();
        ev('resume', $resume_id, '5.000');
        return d10_lines('unpause resumes buffered data of a changed title', @Slim::Utils::Log::WARN);
    };
    my @w = $run->($tb);
    my $mac = $C->id;
    is(scalar(@w), 1, 'D-10 unpause: a resume of another title than the paused one logs one WARN');
    is($w[0] // '', "SpotOn Connect: unpause resumes buffered data of a changed title (mac=$mac paused_title=$ta current_title=$tb)",
        'D-10 unpause: ... with both title ids and the player');
    is(scalar($run->($ta)), 0, 'D-10 unpause: a resume of the paused title logs nothing');
}

# D-10 _onPlaylistJump: an index the chain does not handle logs one DEBUG line
{
    local $main::DEBUG_ON = 1;
    connect_player();
    @Slim::Utils::Log::DEBUG = ();
    Plugins::SpotOn::Connect::_onPlaylistJump(jump_req('+2'));
    my $mac = $C->id;
    is_deeply([ d10_lines('_onPlaylistJump: index', @Slim::Utils::Log::DEBUG) ], ["_onPlaylistJump: index +2 not handled (mac=$mac)"],
        'D-10 playlist jump: index +2 logs the not-handled line');
    for my $idx ('+1', '-1') {
        connect_player();
        @Slim::Utils::Log::DEBUG = ();
        Plugins::SpotOn::Connect::_onPlaylistJump(jump_req($idx));
        is(scalar(d10_lines('not handled', @Slim::Utils::Log::DEBUG)), 0, "D-10 playlist jump: index $idx logs no not-handled line");
    }
}

# D-10 _onLmsPlay: the not-forwarded line carries the four state fields
{
    local $main::DEBUG_ON = 1;
    gh219_setup();
    ev('stop');
    gh219_apply_sent();
    gh219_deliver();
    @Slim::Utils::Log::DEBUG = ();
    my $mac = $C->id;
    gh247_play(gh247_req('play'), 'none');
    is_deeply([ d10_lines('not forwarded', @Slim::Utils::Log::DEBUG) ],
        ["LMS play on paused Connect session - not forwarded: no_paused_seek ($mac) connectSessionPaused=1 connectPausedStart=0 connectPausedSeek=0 isStopped=0"],
        'D-10 not forwarded: the line ends with connectSessionPaused, connectPausedStart, connectPausedSeek and isStopped');
}

# D-10 Stream mode seek: the line carries songTime and the status push result
{
    local $main::INFO_ON = 1;
    local $Slim::Player::Source::SONGTIME = 29.5;
    my $song = MockSong->new(url => 'spoton://connect-9', info => 1);
    fresh(playing => 1, elapsed => 3, song => $song);
    $CONNECT->bindConnectClaim($C, 'test');
    @Slim::Utils::Log::INFO = ();
    ev('seek', '30.5');
    is_deeply([ d10_lines('Stream mode seek: adjusted startOffset', @Slim::Utils::Log::INFO) ],
        ['Stream mode seek: adjusted startOffset to 27.5 songTime=29.500 status_push=ok'],
        'D-10 stream seek: the line ends with songTime and status_push=ok');
    {
        no warnings 'redefine';
        local *Slim::Control::Request::notifyFromArray = sub { die "push down\n" };
        fresh(playing => 1, elapsed => 3, song => MockSong->new(url => 'spoton://connect-9', info => 1));
        $CONNECT->bindConnectClaim($C, 'test');
        @Slim::Utils::Log::INFO = ();
        eval { ev('seek', '30.5'); 1 };   # RED: the push dies through the handler
        like((d10_lines('Stream mode seek: adjusted startOffset', @Slim::Utils::Log::INFO))[0] // '', qr/ status_push=failed$/,
            'D-10 stream seek: a status push that dies reads status_push=failed');
    }
}

done_testing();
