#!/usr/bin/perl
use strict;
use warnings;
no warnings 'once';
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Cwd qw(abs_path);
use Time::HiRes ();

# ============================================================
# 97.3-02 (D-01 item 2, todo 2026-12-15-soloist-paused-transfer-lms-plays-at-zero):
# a paused hand-over to a Soloist player, end to end. The REAL
# Plugins::SpotOn::Soloist::Control gets the daemon's frames; every verb it
# emits goes through the player's execute (Control::_emit) straight into the
# REAL Plugins::SpotOn::Connect event handler (_connectEvent), the way LMS
# dispatches `spottyconnect` synchronously. The LMS side is a stub client,
# seeded as the pairing archive 97.1-14-pairing-261215-1928 had it at the 8 s
# deadline: the stream headers at 19:08:31.35 and no track start before the
# flush at 19:17:08.03 (squeezelite-flac.log.zst) -- LMS "playing" (isPlaying),
# not strictly playing (isPlaying(1) = 0), the controller in INITIAL buffering
# (buffering() == 1): Connect.pm's _neverStarted case.
#   PT-E2E-1 the paused-start reaches Connect.pm -> LMS `stop` (not `pause 1`),
#            connectSessionPaused = 1, the claim stays
#   PT-E2E-2 then the app's Play -> the resume re-enters through `playlist play`
#            of the session's own entry (the GH #230 re-entry), no `pause 0`
# Harness: the stubs of t/librespot/56 (Connect side) and t/soloist/44
# (Control side) in one process; Backend::Soloist is the real role.
# SPOTON_MODULE_ROOT points it at a mutated copy (97.3-02-MUTANTS.sh).
# ============================================================

my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));   # t/<group>/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";
my $module_root = $ENV{SPOTON_MODULE_ROOT} || $project_dir;
for my $m (qw(Connect.pm Soloist/Control.pm Backend/Soloist.pm)) {
    die "t/98: $module_root/Plugins/SpotOn/$m is missing -- never skipped\n" unless -f "$module_root/Plugins/SpotOn/$m";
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
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::logger"} = \&logger;
}
sub logger { return bless {}, 'Slim::Utils::Log' }
our @INFO;
sub info  { shift; push @INFO, join('', @_); }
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
sub set { my ($self, $key, $val) = @_; $Slim::Utils::Prefs::CLIENT{$key} = $val; }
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

# fire_due($now) fires (and removes) every timer whose time is <= $now, in order (t/soloist/44).
write_stub($stub_dir, 'Slim::Utils::Timers', <<'END');
package Slim::Utils::Timers;
our @TIMERS;
sub setTimer   { push @TIMERS, [@_]; }
sub killTimers { my ($o, $cb) = @_; @TIMERS = grep { !($_->[0] == $o && $_->[2] == $cb) } @TIMERS; }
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
        if ($type eq 'weak') {
            *{"${class}::${name}"} = sub {
                my $self = shift;
                if (@_) {
                    $self->[$n] = shift;
                    weaken($self->[$n]) if ref $self->[$n];
                }
                return $self->[$n];
            };
        }
        else {
            *{"${class}::${name}"} = sub {
                my $self = shift;
                $self->[$n] = shift if @_;
                return $self->[$n];
            };
        }
    }
}
1;
END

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
1;
END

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

# Requests Connect.pm (and Control's Browse forwards) execute towards LMS land in @SENT.
write_stub($stub_dir, 'Slim::Control::Request', <<'END');
package Slim::Control::Request;
our (@SENT, @DISPATCH, @SUBSCRIBED, @UNSUBSCRIBED, @NOTIFIED);
sub new {
    my ($class, $id, $args) = @_;
    return bless { id => $id, args => [@{ $args || [] }], source => undef }, $class;
}
sub source  { my $s = shift; $s->{source} = shift if @_; return $s->{source}; }
sub execute { my $s = shift; push @SENT, { id => $s->{id}, args => [@{ $s->{args} }], source => $s->{source} }; }
sub addDispatch     { push @DISPATCH, [@_]; }
sub subscribe       { push @SUBSCRIBED, [@_]; }
sub unsubscribe     { push @UNSUBSCRIBED, [@_]; }
sub notifyFromArray { push @NOTIFIED, [@_]; }
1;
END

write_stub($stub_dir, 'Slim::Player::Client', <<'END');
package Slim::Player::Client;
our %REG;
sub getClient { my ($id) = @_; return defined $id ? $REG{$id} : undef; }
1;
END

write_stub($stub_dir, 'Slim::Player::Source', <<'END');
package Slim::Player::Source;
our $PLAYMODE = 'play';
our $SONGTIME = 0;
our $INDEX    = 0;
sub playmode {
    my ($client, @rest) = @_;
    return if @rest;
    return $PLAYMODE;
}
sub songTime           { return $SONGTIME; }
sub streamingSongIndex { return $INDEX; }
sub playingSongIndex   { return $INDEX; }
1;
END

write_stub($stub_dir, 'Slim::Player::Playlist', <<'END');
package Slim::Player::Playlist;
our @ENTRIES;
sub song    { my ($c, $i) = @_; return $ENTRIES[$i]; }
sub track   { $ENTRIES[$_[1]] }
sub count   { return scalar @ENTRIES; }
sub repeat  { 0 }
sub shuffle { 0 }
1;
END

# DaemonManager: backendFor hands out the REAL Soloist role (its state() reads the real Control).
write_stub($stub_dir, 'Plugins::SpotOn::Unified::DaemonManager', <<'END');
package Plugins::SpotOn::Unified::DaemonManager;
our $HELPER;
our $UPTIME = 0;
sub releaseTrackRequestOnStop { return; }
sub helperForClient     { return $HELPER; }
sub streamPortForClient { return 4242; }
sub uptime              { return $UPTIME; }
sub stopHelper          { return; }
sub bumpPlaylistUpdateTime { return; }
sub backendFor {
    my ($class, $c) = @_;
    require Plugins::SpotOn::Backend::Soloist;
    my $be = Plugins::SpotOn::Backend::Soloist->new(ref $c ? $c->id : $c);
    $be->client($c) if ref $c;
    return $be;
}
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::API::Client', <<'END');
package Plugins::SpotOn::API::Client;
our @CALLS;
sub AUTOLOAD { our $AUTOLOAD; push @CALLS, $AUTOLOAD; return; }
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::Status', <<'END');
package Plugins::SpotOn::Status;
our (@RECORDED, %HAS);
sub recordError { my ($class, $level, $module, $message, $key) = @_; push @RECORDED, [ $level, $module, $message, $key ]; $HAS{ $module . '|' . ($key // '') } = 1; }
sub clearError  { my ($class, $module, $key) = @_; delete $HAS{ $module . '|' . ($key // '') }; }
sub hasError    { my ($class, $module, $key) = @_; return $HAS{ $module . '|' . ($key // '') } ? 1 : 0; }
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::API::AccountMigration', <<'END');
package Plugins::SpotOn::API::AccountMigration;
use Digest::MD5 qw(md5_hex);
sub accountIdFor {
    my ($class, $username) = @_;
    return undef unless defined $username && length $username;
    return substr(md5_hex($username), 0, 8);
}
1;
END

# Control's loopback POSTs to the audio shim (boundary, seek-arm, keeps): a scalar-backed socket.
write_stub($stub_dir, 'IO::Socket::INET', <<'END');
package IO::Socket::INET;
our @WRITES;
sub new {
    my ($class, %args) = @_;
    my $buf = '';
    open(my $fh, '>', \$buf) or return undef;
    return bless $fh, $class;
}
sub syswrite { my ($self, $data) = @_; push @WRITES, $data; print { $self } $data; return length($data); }
sub sysread  { $_[1] = ''; return 0; }
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::Soloist', <<'END');
package Plugins::SpotOn::Soloist;
sub isPairedForClient { return 1; }
1;
END

write_stub($stub_dir, 'Slim::Utils::Strings', <<'END');
package Slim::Utils::Strings;
sub cstring { return "STR($_[1])"; }
sub string  { return "STR($_[0])"; }
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::Helper', <<'END');
package Plugins::SpotOn::Helper;
sub getCapability { return 0; }
1;
END

BEGIN {
    no warnings 'redefine';
    *main::TRANSCODING = sub () { 0 };
    *main::WEBUI       = sub () { 0 };
    *main::SCANNER     = sub () { 0 };
    *main::INFOLOG     = sub () { 1 };
    *main::DEBUGLOG    = sub () { 0 };
    *main::PERFMON     = sub () { 0 };
    *main::ISWINDOWS   = sub () { 0 };
    *main::ISMAC       = sub () { 0 };
}

unshift @INC, $stub_dir, $module_root;

for my $stub (qw(Plugins::SpotOn::Plugin Slim::Control::Request Slim::Player::Client Slim::Player::Source
                 Slim::Player::Playlist Slim::Networking::SimpleAsyncHTTP Plugins::SpotOn::Unified::DaemonManager
                 Plugins::SpotOn::API::Client Plugins::SpotOn::Status Plugins::SpotOn::Soloist)) {
    require_ok($stub) or BAIL_OUT("Failed to load the $stub stub");
}
require_ok('Plugins::SpotOn::Soloist::Control') or BAIL_OUT('Failed to load Plugins::SpotOn::Soloist::Control');
require_ok('Plugins::SpotOn::Connect')          or BAIL_OUT('Failed to load Plugins::SpotOn::Connect');
require_ok('Plugins::SpotOn::Backend::Soloist') or BAIL_OUT('Failed to load Plugins::SpotOn::Backend::Soloist');

my $CONNECT = 'Plugins::SpotOn::Connect';
my $CONTROL = 'Plugins::SpotOn::Soloist::Control';

# The metadata fetch talks to the Web API; who asked for which track is all that matters here.
my @FETCH;
{
    no warnings 'redefine';
    *Plugins::SpotOn::Connect::_fetchTrackMetadata = sub { push @FETCH, [ $_[1] ]; };
}

$CONNECT->initConnectHandlers();
my ($dispatch) = grep { ref $_->[0] eq 'ARRAY' && ($_->[0][0] // '') eq 'spottyconnect' } @Slim::Control::Request::DISPATCH;
ok($dispatch, 'Connect.pm registers its spottyconnect dispatch');
my $DISPATCH_CB = $dispatch->[1][3];

# ------------------------------------------------------------
# Test doubles
# ------------------------------------------------------------
{
    package T98::Song;
    sub new { my ($class, %a) = @_; return bless { url => $a{url}, startOffset => undef }, $class; }
    sub track       { return $_[0]; }
    sub url         { return $_[0]->{url}; }
    sub streamUrl   { return $_[0]->{url}; }
    sub pluginData  { return undef; }
    sub startOffset { my $s = shift; $s->{startOffset} = shift if @_; return $s->{startOffset}; }

    package T98::Controller;
    sub new          { my ($class, $c) = @_; return bless { c => $c }, $class; }
    sub buffering    { return $_[0]{c}{buffering} // 0; }
    sub isPlaying    { return $_[0]{c}->isPlaying($_[1]); }
    sub isPaused     { return $_[0]{c}{paused}; }
    sub isStopped    { return $_[0]{c}->isStopped; }
    sub isStreaming  { 1 }
    sub isStreamout  { 0 }
    sub streamingSong { return $_[0]{c}{song}; }
    sub playingSong   { return $_[0]{c}{song}; }
    sub jumpToTime   { }
    sub play         { }

    # The LMS player. execute() is the player's command entry: a `spottyconnect` verb from Control goes to
    # Connect.pm's handler at once (LMS dispatches it synchronously), everything else is recorded.
    package T98::Client;
    sub new {
        my ($class, %a) = @_;
        my $self = bless {
            id => $a{id}, playing => 0, strict => 0, paused => 0, buffering => 0, power => 1,
            song => undef, data => {}, volume => 50, elapsed => 0,
        }, $class;
        $self->{ctl} = T98::Controller->new($self);
        return $self;
    }
    sub id        { return $_[0]->{id}; }
    sub master    { return $_[0]; }
    sub isPlaying { my ($s, $really) = @_; return $really ? $s->{strict} : $s->{playing}; }
    sub isPaused  { return $_[0]->{paused}; }
    sub isStopped { return (!$_[0]->{playing} && !$_[0]->{paused}) ? 1 : 0; }
    sub power     { my $s = shift; $s->{power} = shift if @_; return $s->{power}; }
    sub volume    { my $s = shift; $s->{volume} = shift if @_; return $s->{volume}; }
    sub outputBufferFullness { return undef; }
    sub songElapsedSeconds { return $_[0]->{elapsed}; }
    sub playingSong   { return $_[0]->{song}; }
    sub streamingSong { return $_[0]->{song}; }
    sub controller    { return $_[0]->{ctl}; }
    sub playPoint     { }
    sub pluginData {
        my $s = shift;
        return $s->{data}{ $_[0] } if @_ == 1;
        while (@_) { my ($k, $v) = splice(@_, 0, 2); $s->{data}{$k} = $v if defined $v; }
        return;
    }
    our @WIRE;
    sub execute {
        my ($self, $wire) = @_;
        push @WIRE, [ @$wire ];
        return unless ($wire->[0] // '') eq 'spottyconnect';
        my @pos = grep { !/^[a-z]+:/ } @{$wire}[1 .. $#$wire];    # Control's tagged token (kind:episode) is not positional
        my $req = T98::Req->new(client => $self, cmd => [ 'spottyconnect', $pos[0] ],
            params => { _cmd => $pos[0], _p2 => $pos[1], _p3 => $pos[2], _p4 => $pos[3] });
        $main::DISPATCH_CB->($req);
        return;
    }

    package T98::Daemon;    # the Soloist daemon object Control and the role see
    sub new {
        my ($class, %a) = @_;
        return bless { %a }, $class;
    }
    sub mac         { return $_[0]->{mac}; }
    sub _ws         { return $_[0]->{ws}; }
    sub _streamPort { return 4242; }
    sub uptime      { return 100; }
    sub alive       { return 1; }
    sub _stderrFile        { return undef; }
    sub _stderrStartOffset { return undef; }
    sub _spawnTime         { return undef; }

    package T98::Ws;
    sub new         { return bless { sent => [] }, shift; }
    sub connected   { 1 }
    sub sendCommand { my ($self, $cmd, %p) = @_; push @{ $self->{sent} }, [ $cmd, \%p ]; return 1; }

    package T98::Req;
    sub new {
        my ($class, %a) = @_;
        return bless { client => $a{client}, cmd => ($a{cmd} || []), params => ($a{params} || {}) }, $class;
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
$main::DISPATCH_CB = $DISPATCH_CB;

my $PT_URI = 'spotify:track:4oQIk7g86Y9Ma4ngSsILc0';
my $PT_ID  = '4oQIk7g86Y9Ma4ngSsILc0';
my $MAC    = '02:00:00:86:00:02';

sub lms_cmds  { return map { join(' ', @{ $_->{args} }) } @Slim::Control::Request::SENT; }
sub wire_verbs { return map { join(' ', @{$_}[1 .. $#$_]) } grep { ($_->[0] // '') eq 'spottyconnect' } @T98::Client::WIRE; }
sub fire { Slim::Utils::Timers::fire_due(Time::HiRes::time() + $_[0]); }
sub paused_state {
    return {
        type      => 'playback_state',
        status    => 'paused',
        is_active => 1,
        item      => { uri => $PT_URI },
        position  => { position_ms => 50733, timestamp_ms => int(Time::HiRes::time() * 1000), speed => 0 },
    };
}

# ------------------------------------------------------------
# The rig sequence (97.1-14 pairing 261215-1928)
# ------------------------------------------------------------
$Slim::Utils::Prefs::FAKE{enableSpotifyConnect} = 1;    # the per-player Connect switch (84-21) is on
my $client = T98::Client->new(id => $MAC);
$Slim::Player::Client::REG{$MAC} = $client;
my $ws     = T98::Ws->new;
my $daemon = T98::Daemon->new(mac => $MAC, ws => $ws);
$Plugins::SpotOn::Unified::DaemonManager::HELPER = $daemon;
my $ctl = $CONTROL->new(daemon => $daemon, mac => $MAC);
$ctl->observed({ wsConnected => 1, paired => 1, meta => {}, is_active => 0 });

# the hand-over: device_changed (no track known yet), then the item frame that says paused
$ctl->onEvent({ type => 'device_changed', is_active => 1, device_name => 'spoton-vm-b' });
ok($CONNECT->isSpotifyConnect($client), '97.3-02 PT-E2E setup: the transfer-in binds the Connect claim');
# 97.3-06 (review WR-04): the archive's server.log has a spottyconnect `stop` at 19:08:30.9901 between the transfer-in
# (30.9879) and the `start` (31.2327): the daemon's paused report before the item is known
$ctl->onEvent({ type => 'playback_changed', status => 'paused' });
$ctl->onEvent(paused_state());
is(scalar(grep { /^start \Q$PT_ID\E/ } wire_verbs()), 1, '97.3-02 PT-E2E setup: Control emits the start of the handed-over title');
ok((grep { $_ eq "playlist play spoton://track:$PT_ID" } lms_cmds()), '97.3-02 PT-E2E setup: Connect.pm opens the per-track entry (playlist play)');

# LMS as the archive had it at the deadline: the entry opened, the stream never started (paused daemon)
$client->{song}      = T98::Song->new(url => "spoton://track:$PT_ID");
$client->{playing}   = 1;
$client->{strict}    = 0;
$client->{buffering} = 1;
@Slim::Control::Request::SENT = ();

fire(9);    # past the 8 s settle deadline, before Control's 10 s Connect watchdog

{
    my @lms = lms_cmds();
    is(scalar(grep { /^stop paused-start\b/ } wire_verbs()), 1, '97.3-02 PT-E2E-1: Control emits stop paused-start at the deadline');
    is_deeply(\@lms, ['stop'], '97.3-02 PT-E2E-1: LMS gets a stop (not pause 1) for the never-started entry');
    is(($Slim::Control::Request::SENT[0] || {})->{source}, $CONNECT, '97.3-02 PT-E2E-1: the LMS stop is source-marked');
    is($client->pluginData('connectSessionPaused'), 1, '97.3-02 PT-E2E-1: the session is remembered as paused');
    ok($CONNECT->isSpotifyConnect($client), '97.3-02 PT-E2E-1: the Connect claim stays');
    is($ctl->mode, 'connect', '97.3-02 PT-E2E-1: Control stays in connect');
    ok((grep { /^Control: transfer-in of a paused session - sending stop paused-start \(/ } @Slim::Utils::Log::INFO),
        '97.3-06 IN-04: Control logs what it does (sending stop paused-start), not an LMS state it does not check');
}

# 97.3-06 (review CR-01 part 2, WR-04): LMS's own `playlist stop` notification of that stop is not source-marked
# (StreamingController _Stop -> _notifyStopped). It reaches _onPause; on the per-track role it must reach no daemon
# (T-92-42), or the paused-start of a hand-over that is about to play would pause Spotify.
{
    local $Slim::Player::Source::PLAYMODE = 'stop';    # LMS stands stopped when the notification is delivered
    my $sentBefore = scalar @{ $ws->{sent} };
    my $wantedBefore = $ctl->wanted->{playing};
    Plugins::SpotOn::Connect::_onPause(T98::Req->new(client => $client, cmd => [ 'playlist', 'stop' ]));
    my @after = map { $_->[0] } @{ $ws->{sent} }[ $sentBefore .. $#{ $ws->{sent} } ];
    ok(!(grep { $_ eq 'pause' } @after), '97.3-06 PT-E2E-ECHO: the unmarked echo of the paused-start stop sends no pause to the daemon');
    is($ctl->wanted->{playing}, $wantedBefore, '97.3-06 PT-E2E-ECHO: ... and Control\'s wanted play state is untouched');
}

# LMS reads stopped now; the app's Play
$client->{playing}   = 0;
$client->{strict}    = 0;
$client->{buffering} = 0;
$client->pluginData(newTrack => 0);    # LMS's newsong of the opened entry cleared the start protection long ago
@Slim::Control::Request::SENT = ();
@T98::Client::WIRE = ();
$ctl->onEvent({ type => 'playback_changed', status => 'playing' });
fire(0.5);    # the 79-51 resume decision window

{
    my @lms = lms_cmds();
    is(scalar(grep { /^resume \Q$PT_ID\E/ } wire_verbs()), 1, '97.3-02 PT-E2E-2 setup: Control emits the resume of the session title');
    ok((grep { $_ eq "playlist play spoton://track:$PT_ID" } @lms),
        '97.3-02 PT-E2E-2: Play re-enters through playlist play of the own entry (GH #230 re-entry)');
    ok(!(grep { $_ eq 'pause 0' } @lms), '97.3-02 PT-E2E-2: ... never pause 0 (a jump from 0:00 on a stopped player)');
    is($client->pluginData('connectSessionPaused'), 0, '97.3-02 PT-E2E-2: the paused mark is cleared');
    is($client->pluginData('newTrack'), 1, '97.3-02 PT-E2E-2: the re-entry is start-protected (newTrack)');
    is($client->pluginData('connectPausedStart'), 0, '97.3-06 IN-01: the resume ends the paused-start episode (marker cleared)');
}

# 97.3-06 (review CR-01 part 2): the echo guard is a 1 s window after the paused-start's own stop. A user's LMS stop
# later in the same episode is a real command and reaches the daemon.
{
    $client->pluginData(connectPausedStart => 1);
    $client->pluginData(connectPauseTs => Time::HiRes::time() - 2);
    local $Slim::Player::Source::PLAYMODE = 'stop';
    my $sentBefore = scalar @{ $ws->{sent} };
    Plugins::SpotOn::Connect::_onPause(T98::Req->new(client => $client, cmd => [ 'playlist', 'stop' ]));
    my @after = map { $_->[0] } @{ $ws->{sent} }[ $sentBefore .. $#{ $ws->{sent} } ];
    ok((grep { $_ eq 'pause' } @after), '97.3-06 PT-E2E-ECHO-2: an LMS stop 2 s after the paused-start reaches the daemon');
    # outside a paused-start episode the window alone is no echo
    $client->pluginData(connectPausedStart => 0);
    $client->pluginData(connectPauseTs => Time::HiRes::time());
    $sentBefore = scalar @{ $ws->{sent} };
    Plugins::SpotOn::Connect::_onPause(T98::Req->new(client => $client, cmd => [ 'playlist', 'stop' ]));
    @after = map { $_->[0] } @{ $ws->{sent} }[ $sentBefore .. $#{ $ws->{sent} } ];
    ok((grep { $_ eq 'pause' } @after), '97.3-06 PT-E2E-ECHO-3: without a paused-start episode an LMS stop inside 1 s reaches the daemon');
}

# 97.3-06 (review IN-01): the two other clears of the marker -- a new session's start and the session end.
{
    $client->pluginData(connectPausedStart => 1);
    $client->execute([ 'spottyconnect', 'start', $PT_ID ]);
    is($client->pluginData('connectPausedStart'), 0, '97.3-06 IN-01: a new start ends the paused-start episode (marker cleared)');
    $client->pluginData(connectPausedStart => 1);
    $client->execute([ 'spottyconnect', 'stop', 'inactive' ]);
    is($client->pluginData('connectPausedStart'), 0, '97.3-06 IN-01: the session end (stop inactive) clears the marker');
}

# 97.3-06 (review IN-03): the per-track own-entry test compares the entry's id with the session's title.
{
    package T98::FakeBe;
    sub new   { my ($c, %st) = @_; return bless { st => {%st} }, $c; }
    sub state { return $_[0]{st}; }
    package main;
    my $c2 = T98::Client->new(id => '02:00:00:86:00:99');
    $c2->{song} = T98::Song->new(url => "spoton://track:$PT_ID");
    my $own = Plugins::SpotOn::Connect->can('_playsOwnPerTrackConnectEntry');
    is($own->($c2, T98::FakeBe->new(mode => 'connect', observedTrack => $PT_URI)), 1,
        '97.3-06 IN-03: the session title as LMS entry, role in connect -> own entry');
    is($own->($c2, T98::FakeBe->new(mode => 'connect', observedTrack => 'spotify:track:0Other0Title00000000000')), 0,
        '97.3-06 IN-03: another title as LMS entry -> not the own entry');
    is($own->($c2, T98::FakeBe->new(mode => 'browse', observedTrack => $PT_URI)), 0,
        '97.3-06 IN-03: the same title while the role is in browse (a Browse title, T-92-41) -> not the own entry');
}

# ------------------------------------------------------------
# 97.3-06 re-review round 1
#   RR-E5 (R1-WR-01): the start is suppressed by the restart gate (daemon 2 s old, LMS idle) while LMS stands
#         stopped on an OLDER per-track Browse entry; the app's Play must re-enter the session's own title
#         (stop + playlist play), never `pause 0` (= `playlist jump` to the old entry, Commands.pm:737-764)
#   X1 (R1-IN-03): the "already not playing" arm marks the paused-start too -> the resume re-enters
#   X2 (R1-IN-03): the echo guard holds only for a stop; an LMS pause inside the window reaches the daemon
# ------------------------------------------------------------
my $fresh = sub {
    my ($tail) = @_;
    my $mac = "02:00:00:86:00:$tail";
    my $c = T98::Client->new(id => $mac);
    $Slim::Player::Client::REG{$mac} = $c;
    my $w = T98::Ws->new;
    my $d = T98::Daemon->new(mac => $mac, ws => $w);
    $Plugins::SpotOn::Unified::DaemonManager::HELPER = $d;
    my $k = $CONTROL->new(daemon => $d, mac => $mac);
    $k->observed({ wsConnected => 1, paired => 1, meta => {}, is_active => 0 });
    @Slim::Control::Request::SENT = ();
    @T98::Client::WIRE = ();
    return ($c, $w, $k);
};

{
    my ($c5, $w5, $k5) = $fresh->('51');
    local $Plugins::SpotOn::Unified::DaemonManager::UPTIME = 2;
    $c5->{song} = T98::Song->new(url => 'spoton://track:0Older0Browse0Title0000000');    # LMS stopped on an old entry
    $k5->onEvent({ type => 'device_changed', is_active => 1, device_name => 'spoton-vm-b' });
    $k5->onEvent(paused_state());
    ok(!(grep { /^playlist play/ } lms_cmds()), '97.3-06 RR-E5 setup: the restart gate suppresses the start (no playlist play)');
    fire(9);
    @Slim::Control::Request::SENT = ();
    $k5->onEvent({ type => 'playback_changed', status => 'playing' });
    fire(0.5);
    my @lms = lms_cmds();
    ok((grep { $_ eq "playlist play spoton://track:$PT_ID" } @lms),
        '97.3-06 RR-E5: the app Play re-enters the session title (playlist play), not the old Browse entry');
    ok(!(grep { $_ eq 'pause 0' } @lms), '97.3-06 RR-E5: ... and sends no pause 0');
}

{
    my ($c6, $w6, $k6) = $fresh->('52');
    $k6->onEvent({ type => 'device_changed', is_active => 1, device_name => 'spoton-vm-b' });
    $k6->onEvent(paused_state());
    # LMS opened the entry and already stands stopped on it (past INITIAL buffering, not the never-started case)
    $c6->{song} = T98::Song->new(url => "spoton://track:$PT_ID");
    $c6->{playing} = 0; $c6->{strict} = 0; $c6->{buffering} = 0;
    $c6->pluginData(newTrack => 0);
    { no warnings 'redefine'; local *Plugins::SpotOn::Connect::_neverStarted = sub { 0 }; fire(9); }
    is($c6->pluginData('connectPausedStart'), 1, '97.3-06 X1: the "already not playing" arm marks the paused-start episode');
    @Slim::Control::Request::SENT = ();
    $k6->onEvent({ type => 'playback_changed', status => 'playing' });
    fire(0.5);
    ok((grep { $_ eq "playlist play spoton://track:$PT_ID" } lms_cmds()), '97.3-06 X1: ... so the app Play re-enters through playlist play');
}

{
    my ($c7, $w7, $k7) = $fresh->('53');
    $k7->onEvent({ type => 'device_changed', is_active => 1, device_name => 'spoton-vm-b' });
    $k7->onEvent({ %{ paused_state() }, status => 'playing', position => { position_ms => 50733, timestamp_ms => int(Time::HiRes::time() * 1000), speed => 1 } });
    $c7->{song} = T98::Song->new(url => "spoton://track:$PT_ID");
    $c7->{playing} = 1; $c7->{strict} = 1;
    $c7->pluginData(connectPausedStart => 1);
    $c7->pluginData(connectPauseTs => Time::HiRes::time());
    local $Slim::Player::Source::PLAYMODE = 'pause';
    my $before = scalar @{ $w7->{sent} };
    Plugins::SpotOn::Connect::_onPause(T98::Req->new(client => $c7, cmd => [ 'playlist', 'pause' ], params => { _newvalue => 1 }));
    my @after = map { $_->[0] } @{ $w7->{sent} }[ $before .. $#{ $w7->{sent} } ];
    ok((grep { $_ eq 'pause' } @after), '97.3-06 X2: an LMS pause inside the echo window still reaches the daemon (the guard is for a stop only)');
}

# 97.3-06 re-review R2-IN-02: role in connect, LMS PAUSED on another title's per-track entry -> the plain pause 0,
# no re-entry (the `!isPaused` half of the stopped-only condition)
{
    my ($c, $w, $k) = $fresh->('54');
    $k->onEvent({ type => 'device_changed', is_active => 1, device_name => 'spoton-vm-b' });
    $k->onEvent({ %{ paused_state() }, status => 'playing', position => { position_ms => 50733, timestamp_ms => int(Time::HiRes::time() * 1000), speed => 1 } });
    $c->{song} = T98::Song->new(url => "spoton://track:$PT_ID");
    $c->{playing} = 1; $c->{strict} = 1;
    $c->pluginData(newTrack => 0);
    fire(3);
    $k->onEvent({ type => 'playback_changed', status => 'paused' });
    fire(1);
    $c->{playing} = 0; $c->{strict} = 0; $c->{paused} = 1;
    $c->{song} = T98::Song->new(url => 'spoton://track:0Another0Title0In0The0Queue');
    @Slim::Control::Request::SENT = (); @T98::Client::WIRE = ();
    $k->onEvent({ type => 'playback_changed', status => 'playing' });
    fire(0.5);
    my @lms = lms_cmds();
    ok((grep { $_ eq 'pause 0' } @lms), '97.3-06 R2-PAUSEDFOREIGN: a PAUSED LMS on another title keeps the plain pause 0');
    ok(!(grep { /^playlist play/ } @lms), '97.3-06 R2-PAUSEDFOREIGN: ... and no playlist play re-entry');
}

# 100-03 (review A1-WR-01): the `played` latch of the paused-start rule (Control::_pausedStartNote). A hand-over that
# PLAYED and is then paused by the user is an ordinary Connect pause: past the 8 s settle deadline no
# `stop paused-start` goes out (without the latch the rule read the paused report as a hand-over that never played).
{
    my ($c, $w, $k) = $fresh->('55');
    $k->onEvent({ type => 'device_changed', is_active => 1, device_name => 'spoton-vm-b' });
    $k->onEvent({ %{ paused_state() }, status => 'playing', position => { position_ms => 50733, timestamp_ms => int(Time::HiRes::time() * 1000), speed => 1 } });
    $c->{song} = T98::Song->new(url => "spoton://track:$PT_ID");
    $c->{playing} = 1; $c->{strict} = 1;
    fire(3);
    $k->onEvent({ type => 'playback_changed', status => 'paused' });
    $k->onEvent({ %{ paused_state() }, status => 'paused' });
    @Slim::Control::Request::SENT = (); @T98::Client::WIRE = ();
    fire(9);    # past the 8 s settle deadline
    ok(!(grep { /^stop paused-start\b/ } wire_verbs()),
        '100-03 A1-WR-01 PT-LATCH: a hand-over that played and is then paused sends no stop paused-start at the deadline');
    # 100-03 re-review A1-IN-03: LMS strictly playing takes the `pause 1` path, so the empty list is the claim (a stop AND a pause 1)
    is_deeply([ lms_cmds() ], [], '100-03 A1-WR-01 PT-LATCH: ... and LMS gets no command at all from the paused-start rule (no stop, no pause 1)');
}

done_testing();
