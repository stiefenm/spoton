#!/usr/bin/perl
use strict;
use warnings;
no warnings 'once';
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Find ();
use File::Path ();
use Digest::MD5 ();
use Time::HiRes ();
use Cwd qw(abs_path);

# ============================================================
# 96.4-14 (D-C, UAT gap 2): unpair one Soloist player from the settings page.
#
# The role route handler (Backend::Soloist->routes, soloistUnpair) stops that
# player's daemon, waits until its process has exited, removes ONLY
# players/<mac without colons>/data/cache and data/settings/Users, and
# starts the daemon again unpaired.
#
# The real Soloist.pm, the real Backend/Soloist.pm and the real
# Unified/ProcStop.pm are loaded. Stubbed: Slim::* modules, the timers (a
# fire_due registry) and DaemonManager (records stop and start, and its
# stopHelper hands the instance's process to the REAL ProcStop like
# SoloistDaemon::stop does). Fixture "pairing" files hold dummy bytes only;
# the tests print file NAMES, never contents.
# ============================================================

my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

my $stub_dir = tempdir(CLEANUP => 1);

sub write_stub {
    my ($pkg, $code) = @_;
    my @parts = split /::/, $pkg;
    my $file  = pop @parts;
    my $path  = $stub_dir . '/' . join('/', @parts);
    make_path($path) unless -d $path;
    open(my $fh, '>', "$path/$file.pm") or die "Cannot write stub $pkg: $!";
    print $fh $code;
    close($fh);
}

write_stub('Slim::Utils::Log', <<'END');
package Slim::Utils::Log;
our (@INFO, @WARN, @ERROR);
sub import {
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::logger"} = \&logger;
}
sub logger   { return bless {}, 'Slim::Utils::Log' }
sub info     { shift; push @INFO,  join('', @_); }
sub warn     { shift; push @WARN,  join('', @_); }
sub error    { shift; push @ERROR, join('', @_); }
sub debug    { }
sub is_info  { 1 }
sub is_debug { 0 }
1;
END

write_stub('Slim::Utils::Prefs', <<'END');
package Slim::Utils::Prefs;
our %STORE;
sub import {
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::preferences"} = \&preferences;
}
sub preferences { my $ns = $_[0] eq 'Slim::Utils::Prefs' ? $_[1] : $_[0]; return bless { ns => $ns }, 'Slim::Utils::Prefs' }
sub get { my ($self, $key) = @_; return $STORE{ $self->{ns} }{$key}; }
sub set { my ($self, $key, $val) = @_; $STORE{ $self->{ns} }{$key} = $val; }
sub setChange { }
sub client { return bless {}, 'Slim::Utils::Prefs::Client' }
package Slim::Utils::Prefs::Client;
sub get { return undef }
1;
END

write_stub('Slim::Utils::OSDetect', <<'END');
package Slim::Utils::OSDetect;
sub details { return { osArch => 'x86_64' } }
1;
END

write_stub('Slim::Networking::SimpleAsyncHTTP', <<'END');
package Slim::Networking::SimpleAsyncHTTP;
sub new { bless {}, shift }
1;
END

write_stub('JSON::XS::VersionOneAndTwo', <<'END');
package JSON::XS::VersionOneAndTwo;
use parent 'Exporter';
our @EXPORT = qw(from_json to_json);
use JSON::PP ();
sub from_json { JSON::PP::decode_json($_[0]) }
sub to_json   { JSON::PP::encode_json($_[0]) }
1;
END

write_stub('Plugins::SpotOn::Plugin', <<'END');
package Plugins::SpotOn::Plugin;
sub _pluginDataFor { return 'test-basedir' }
1;
END

write_stub('Slim::Utils::Timers', <<'END');
package Slim::Utils::Timers;
our @TIMERS;
sub setTimer {
    my ($obj, $when, $cb, @args) = @_;
    push @TIMERS, [$obj, $when, $cb, @args];
}
sub killTimers {
    my ($obj, $cb) = @_;
    @TIMERS = grep { !($_->[0] == $obj && $_->[2] == $cb) } @TIMERS;
}
# fires (and removes) every timer whose $when <= $now, in order; a timer
# armed by a callback is NOT fired in the same call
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

# getClient knows exactly the MACs in %KNOWN
write_stub('Slim::Player::Client', <<'END');
package Slim::Player::Client;
our %KNOWN;
sub getClient { my ($id) = @_; return $KNOWN{ lc($id // '') } ? bless({ id => $id }, 'FakeClient') : undef; }
package FakeClient;
sub id { $_[0]{id} }
sub master { my $m = $Slim::Player::Sync::MASTER{ $_[0]{id} }; return $m ? bless({ id => $m }, 'FakeClient') : undef; }
1;
END

# 96.4-15 (WR-03): the slave rule of DaemonManager::initHelpers is isSlave(client) && client->master
write_stub('Slim::Player::Sync', <<'END');
package Slim::Player::Sync;
our (%SLAVE, %MASTER);
sub isSlave { my ($client) = @_; return $SLAVE{ $client->id } ? 1 : 0; }
1;
END

# DaemonManager stub: records stop/start, keeps the registry of instances
# under their exact registration key and mirrors the real sync fallback of
# helperForClient (DaemonManager.pm:4845-4864)
write_stub('Plugins::SpotOn::Unified::DaemonManager', <<'END');
package Plugins::SpotOn::Unified::DaemonManager;
our (%INSTANCES, %SYNC_PARTNER, $START_HOOK, $START_MODE, $STOP_DIES);
sub helperInstances { return values %INSTANCES }
sub helperForClient {
    my ($class, $id) = @_;
    my $own = $INSTANCES{$id};
    return $own if $own && $own->alive;
    for my $p (@{ $SYNC_PARTNER{$id} || [] }) {
        my $h = $INSTANCES{$p};
        return $h if $h && $h->alive;
    }
    return $own;
}
sub stopHelper {
    my ($class, $mac) = @_;
    push @main::EV, [ 'stop', $mac ];
    die "stop boom\n" if $STOP_DIES;
    my $inst = delete $INSTANCES{$mac} or return;
    require Plugins::SpotOn::Unified::ProcStop;
    Plugins::SpotOn::Unified::ProcStop->terminate($inst->_proc, key => $mac, label => 'Soloist daemon');
}
# 96.4-15 (WR-04): like the real one it returns the helper when it started one and nothing when it
# did not (START_MODE none: prerequisites, expiry, client gone), or dies (START_MODE die)
sub startHelper {
    my ($class, $mac) = @_;
    my $info = $START_HOOK ? $START_HOOK->($mac) : undef;
    push @main::EV, [ 'start', $mac, ($info ? $info : ()) ];
    die "start boom\n" if ($START_MODE // '') eq 'die';
    return if ($START_MODE // '') eq 'none';
    my $inst = FakeInstance->new(mac => $mac, proc => FakeProc->new(exitOn => 'TERM'));
    $INSTANCES{$mac} = $inst;
    return $inst;
}
1;
END

BEGIN {
    no warnings 'redefine';
    *main::TRANSCODING = sub () { 0 };
    *main::WEBUI       = sub () { 0 };
    *main::SCANNER     = sub () { 0 };
    *main::INFOLOG     = sub () { 0 };
    *main::DEBUGLOG    = sub () { 0 };
    *main::ISWINDOWS   = sub () { 0 };
    *main::ISMAC       = sub () { 0 };
    *main::PERFMON     = sub () { 0 };
}

unshift @INC, $stub_dir, $project_dir;

require Slim::Utils::Log;
require Slim::Utils::Prefs;
Slim::Utils::Prefs->import();
require Slim::Player::Client;
require Slim::Utils::Timers;
require Slim::Player::Sync;
require Plugins::SpotOn::Soloist;
require Plugins::SpotOn::Backend::Soloist;
require Plugins::SpotOn::Unified::ProcStop;
require Plugins::SpotOn::Unified::DaemonManager;

my $S  = 'Plugins::SpotOn::Backend::Soloist';
my $DM = 'Plugins::SpotOn::Unified::DaemonManager';
my $PS = 'Plugins::SpotOn::Unified::ProcStop';
our %INST;
*INST = \%Plugins::SpotOn::Unified::DaemonManager::INSTANCES;

my $MAC_A   = '02:00:00:00:0a:0a';
my $MAC_B   = '02:00:00:00:0b:0b';
my $CLEAN_A = '020000000a0a';
my $CLEAN_B = '020000000b0b';

# the order stop -> remove -> start is observed through one event list
our @EV;
if (defined &Plugins::SpotOn::Soloist::removePairingState) {
    no warnings 'redefine';
    my $orig = \&Plugins::SpotOn::Soloist::removePairingState;
    *Plugins::SpotOn::Soloist::removePairingState = sub {
        push @EV, [ 'remove', $_[0] ];
        return $orig->(@_);
    };
}

# ------------------------------------------------------------
# fixtures
# ------------------------------------------------------------
sub put {
    my ($path, $bytes) = @_;
    (my $dir = $path) =~ s{/[^/]+\z}{};
    make_path($dir) unless -d $dir;
    open(my $fh, '>', $path) or die "put $path: $!";
    print $fh $bytes;
    close($fh);
}

# returns ($cachedir, $soloistRoot); points the server pref at the cachedir
sub build_fixture {
    my $cache = tempdir(CLEANUP => 1);
    my $root  = "$cache/spoton/soloist";
    for my $p ($CLEAN_A, $CLEAN_B) {
        my $d = "$root/players/$p";
        put("$d/data/.device_id", "dummy-device-$p");
        put("$d/data/cache/Users/u/credentials.json", "dummy-credentials-$p");
        put("$d/data/settings/Users/u/prefs", "dummy-prefs-$p");
        put("$d/data/settings/keep.json", "{}");
        put("$d/data/crashpad/x", "x");
        put("$d/data/ws.port", "1234");
        put("$d/cache/cache/ab/abcd.file", "dummy-audio-$p");
    }
    put("$root/manual/x", "manual");
    put("$cache/prefs/plugin/spoton.prefs", "dummy-prefs-standin");
    $Slim::Utils::Prefs::STORE{server}{cachedir}          = $cache;
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{backend}  = 'soloist';
    %Slim::Player::Client::KNOWN = ( $MAC_A => 1, $MAC_B => 1 );
    return ($cache, $root);
}

# path => type marker (+ md5 for files, link target for symlinks); no content
sub snapshot {
    my ($top) = @_;
    my %snap;
    File::Find::find({
        no_chdir => 1,
        wanted   => sub {
            my $p = $File::Find::name;
            my @st = lstat($p) or return;
            if (-l _) { $snap{$p} = 'L:' . readlink($p); }
            elsif (-d _) { $snap{$p} = 'D'; }
            else {
                open(my $fh, '<', $p) or return;
                binmode($fh);
                $snap{$p} = 'F:' . Digest::MD5->new->addfile($fh)->hexdigest;
                close($fh);
            }
        },
    }, $top);
    return \%snap;
}

sub without_under {
    my ($snap, @prefixes) = @_;
    my %out;
    PATH: for my $p (keys %$snap) {
        for my $x (@prefixes) { next PATH if $p eq $x || index($p, "$x/") == 0; }
        $out{$p} = $snap->{$p};
    }
    return \%out;
}

sub reset_world {
    @EV = ();
    @Slim::Utils::Timers::TIMERS = ();
    %Plugins::SpotOn::Unified::DaemonManager::INSTANCES    = ();
    %Plugins::SpotOn::Unified::DaemonManager::SYNC_PARTNER = ();
    $Plugins::SpotOn::Unified::DaemonManager::START_HOOK   = undef;
    $Plugins::SpotOn::Unified::DaemonManager::START_MODE   = undef;
    $Plugins::SpotOn::Unified::DaemonManager::STOP_DIES    = undef;
    %Slim::Player::Sync::SLAVE  = ();
    %Slim::Player::Sync::MASTER = ();
    @Slim::Utils::Log::WARN = ();
    Plugins::SpotOn::Soloist::_setLifecycleInFlight(undef);
}

# fake daemon instance registered under its MAC
{
    package FakeInstance;
    sub new { my ($c, %a) = @_; return bless {%a}, $c }
    sub mac   { $_[0]{mac} }
    sub _proc { $_[0]{proc} }
    sub alive { my $p = $_[0]{proc}; return $p && $p->alive ? 1 : 0 }
}

# t/core/78 shape: a process that never reacts to TERM or KILL by itself;
# the test flips {alive} to let it exit
{
    package FakeProc;
    sub new { my ($c, %a) = @_; return bless { alive => 1, signals => [], autoterminate => 1, %a }, $c }
    sub alive { $_[0]{alive} }
    sub pid   { 4242 }
    sub autoterminate { my $s = shift; $s->{autoterminate} = $_[0] ? 1 : 0 if @_; $s->{autoterminate} }
    sub die {
        my ($s, @seq) = @_;
        push @{ $s->{signals} }, @seq;
        $s->{alive} = 0 if @seq && ($s->{exitOn} // '') eq $seq[0];
        return !$s->{alive};
    }
}

# t/soloist/30 shape: a REAL forked child that ignores TERM for N seconds
{
    package Test::RealTermProc;
    use POSIX ();
    sub spawn {
        my ($class, $ignoreTermSeconds) = @_;
        my $pid = fork();
        CORE::die("fork: $!") unless defined $pid;
        if (!$pid) {
            $SIG{TERM} = 'IGNORE';
            my $end = time() + $ignoreTermSeconds;
            sleep 1 while time() < $end;
            POSIX::_exit(0);
        }
        return bless { pid => $pid, autoterminate => 1 }, $class;
    }
    sub pid   { $_[0]{pid} }
    sub autoterminate { my $s = shift; $s->{autoterminate} = $_[0] ? 1 : 0 if @_; $s->{autoterminate} }
    sub _waitpid {
        my ($self) = @_;
        return 1 if $self->{reaped};
        my $r = waitpid($self->{pid}, POSIX::WNOHANG());
        if (defined $r && ($r == $self->{pid} || $r == -1)) { $self->{reaped} = 1; return 1; }
        return 0;
    }
    sub alive { my $self = shift; return $self->_waitpid() ? 0 : 1; }
    sub die {
        my ($self, @seq) = @_;
        return 1 unless $self->alive;
        kill($seq[0], $self->{pid}) if @seq;
        return !$self->alive;
    }
    sub DESTROY { my $s = shift; kill('KILL', $s->{pid}) unless $s->{reaped}; waitpid($s->{pid}, 0) unless $s->{reaped}; }
}

sub unpair_route {
    my ($r) = grep { $_->{path} eq 'plugins/SpotOn/settings/soloistUnpair' } @{ $S->routes };
    return $r;
}

# fires every timer due within the next 0.3 s (the unpair tick is 0.25 s;
# ProcStop's first step is 2 s away)
sub tick { Slim::Utils::Timers::fire_due(Time::HiRes::time() + 0.3); }

# ============================================================
# 1. removePairingState: exactly the two pairing dirs of one player
# ============================================================
{
    reset_world();
    my ($cache, $root) = build_fixture();
    my $A      = "$root/players/$CLEAN_A";
    my $before = snapshot($cache);

    my @removed = Plugins::SpotOn::Soloist::removePairingState($MAC_A);
    is_deeply(\@removed, [ 'data/cache', 'data/settings/Users' ],
        '96.4-14 unpair: removePairingState returns the two removed names in order');

    ok(!-e "$A/data/cache" && !-e "$A/data/settings/Users" && -d "$A/data/settings",
        "96.4-14 unpair: only A's two pairing dirs are gone");

    my $after    = snapshot($cache);
    my $expected = without_under($before, "$A/data/cache", "$A/data/settings/Users");
    is_deeply($after, $expected, '96.4-14 unpair: every other file is byte-identical');

    is_deeply([ sort grep { m{/(\.device_id|keep\.json|ws\.port)\z|/crashpad/|/cache/cache/} } keys %$after ]
              , [ sort grep { m{/(\.device_id|keep\.json|ws\.port)\z|/crashpad/|/cache/cache/} } keys %$expected ],
        "96.4-14 unpair: A's .device_id, keep.json, crashpad, ws.port and audio cache survive");

    my @again = Plugins::SpotOn::Soloist::removePairingState($MAC_A);
    is_deeply(\@again, [], '96.4-14 unpair: a second removal finds nothing and removes nothing');
}

# ============================================================
# 2. the role route: stop -> wait for the process -> remove -> start
# ============================================================
{
    reset_world();
    my ($cache, $root) = build_fixture();
    my $A      = "$root/players/$CLEAN_A";
    my $before = snapshot($cache);

    my $proc = FakeProc->new();
    $INST{$MAC_A} = FakeInstance->new(mac => $MAC_A, proc => $proc);

    my $route = unpair_route();
    ok($route && $route->{method} eq 'POST' && ref $route->{handler} eq 'CODE',
        '96.4-14 unpair: the soloistUnpair POST route is registered with a handler');
    my $answer = $route->{handler}->({ mac => $MAC_A });
    is_deeply($answer, { status => 'started' }, '96.4-14 unpair: the route answers started');
    is_deeply([ grep { $_->[0] eq 'stop' } @EV ], [ [ 'stop', $MAC_A ] ], '96.4-14 unpair: stopHelper(A) was called once');

    tick();
    ok(-d "$A/data/cache" && -d "$A/data/settings/Users", '96.4-14 unpair: after the first tick (process alive) nothing is removed');
    is(scalar(grep { $_->[0] eq 'start' } @EV), 0, '96.4-14 unpair: ... and the daemon is not started yet');
    is(Plugins::SpotOn::Soloist::unpairStatus($MAC_A)->{state}, 'stopping', '96.4-14 unpair: unpairStatus reads stopping while the process lives');

    $proc->{alive} = 0;
    tick();
    ok(!-e "$A/data/cache" && !-e "$A/data/settings/Users", "96.4-14 unpair: after the second tick A's two dirs are gone");
    is_deeply([ grep { $_->[0] eq 'start' } @EV ], [ [ 'start', $MAC_A ] ], '96.4-14 unpair: startHelper(A) was called once');
    is_deeply([ map { $_->[0] } @EV ], [ 'stop', 'remove', 'start' ], '96.4-14 unpair: the recorded order is stop, remove, start');

    my $st = $S->unpairStatus({ mac => $MAC_A });
    is_deeply([ $st->{state}, $st->{removed} ], [ 'done', [ 'data/cache', 'data/settings/Users' ] ],
        '96.4-14 unpair: unpairStatus reads done with the two names');

    my $after = snapshot($cache);
    is_deeply($after, without_under($before, "$A/data/cache", "$A/data/settings/Users"),
        '96.4-14 unpair: the route left every other path of the fixture byte-identical');

    Slim::Utils::Timers::fire_due(Time::HiRes::time() + 60);    # ProcStop's pending step finds the process gone
    is(scalar(@Slim::Utils::Timers::TIMERS), 0, '96.4-14 unpair: no timer is left behind');
}

# ============================================================
# 3. "real child": a REAL forked child through the REAL ProcStop
# ============================================================
{
    reset_world();
    my ($cache, $root) = build_fixture();
    my $A      = "$root/players/$CLEAN_A";
    my $before = snapshot($cache);

    my $child = Test::RealTermProc->spawn(2);
    select(undef, undef, undef, 0.2);    # the child has installed its TERM trap
    $INST{$MAC_A} = FakeInstance->new(mac => $MAC_A, proc => $child);
    my %atStart;
    $Plugins::SpotOn::Unified::DaemonManager::START_HOOK = sub {
        my $dirs_gone = (!-e "$A/data/cache" && !-e "$A/data/settings/Users") ? 1 : 0;
        $atStart{dirs_gone}   = $dirs_gone;
        $atStart{child_gone}  = $child->alive ? 0 : 1;
        $atStart{reaped}      = $child->{reaped} ? 1 : 0;
        return;
    };

    my $answer = unpair_route()->{handler}->({ mac => $MAC_A });
    is($answer->{status}, 'started', '96.4-14 unpair: "real child" the route answers started');
    ok($child->alive, '96.4-14 unpair: "real child" the child ignores TERM and is still running after the stop');

    my ($ticks_running, $ticks_running_bad) = (0, 0);
    my $deadline = Time::HiRes::time() + 6;
    while (!(grep { $_->[0] eq 'start' } @EV) && Time::HiRes::time() < $deadline) {
        tick();
        if ($child->alive) {
            # the child was running during that tick: it must have changed nothing
            $ticks_running++;
            $ticks_running_bad++ unless -d "$A/data/cache" && -d "$A/data/settings/Users" && !(grep { $_->[0] eq 'start' } @EV);
        }
        select(undef, undef, undef, 0.1);
    }
    cmp_ok($ticks_running, '>=', 3, "96.4-14 unpair: \"real child\" ticks fired while the child still ran ($ticks_running)");
    is($ticks_running_bad, 0, '96.4-14 unpair: "real child" no tick that saw the child running removed or started anything');
    is_deeply([ grep { $_->[0] eq 'start' } @EV ], [ [ 'start', $MAC_A ] ], '96.4-14 unpair: "real child" startHelper(A) was called once');
    is_deeply(\%atStart, { dirs_gone => 1, child_gone => 1, reaped => 1 },
        '96.4-14 unpair: "real child" at the start the dirs were gone and the child was reaped');
    is_deeply([ map { $_->[0] } @EV ], [ 'stop', 'remove', 'start' ], '96.4-14 unpair: "real child" order is process gone, remove, start');
    is_deeply(snapshot($cache), without_under($before, "$A/data/cache", "$A/data/settings/Users"),
        '96.4-14 unpair: "real child" nothing else on disk changed');

    Slim::Utils::Timers::fire_due(Time::HiRes::time() + 60);
    is(scalar(@Slim::Utils::Timers::TIMERS), 0, '96.4-14 unpair: "real child" no timer of ProcStop or of the unpair is left');
    ok(!$PS->terminatingFor($MAC_A), '96.4-14 unpair: "real child" ProcStop no longer reports the player as terminating');
}

# ------------------------------------------------------------
# 96.4-14 Task 2: refusals and bounds
# ------------------------------------------------------------
sub nothing_happened {
    my ($label, $cache, $before) = @_;
    is_deeply([ grep { $_->[0] =~ /\A(?:stop|start|remove)\z/ } @EV ], [], "$label: nothing stopped, started or removed");
    is(scalar(@Slim::Utils::Timers::TIMERS), 0, "$label: no timer armed");
    is_deeply(snapshot($cache), $before, "$label: the whole fixture is byte-identical");
}

# --- "bad mac" ---
for my $bad ('../../x', "$MAC_A/../b", 'zz:zz:zz:zz:zz:zz', '', undef, "$MAC_A\n", '02:00:00:00:0A:0A/x') {
    reset_world();
    my ($cache) = build_fixture();
    my $before = snapshot($cache);
    my $label  = '96.4-14 unpair: "bad mac" ' . (defined $bad ? "'" . ($bad =~ s/\n/\\n/gr) . "'" : 'undef');
    is(Plugins::SpotOn::Soloist::unpairPlayer($bad), 'bad_mac', "$label answers bad_mac");
    nothing_happened($label, $cache, $before);
}
{
    reset_world();
    my ($cache) = build_fixture();
    is(unpair_route()->{handler}->(undef)->{status}, 'bad_mac', '96.4-14 unpair: "bad mac" an undef params hashref answers bad_mac');
    is(unpair_route()->{handler}->({})->{status},    'bad_mac', '96.4-14 unpair: "bad mac" a params hashref without mac answers bad_mac');
}

# --- "not soloist" ---
{
    reset_world();
    my ($cache) = build_fixture();
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{backend} = 'librespot';
    my $before = snapshot($cache);
    is(Plugins::SpotOn::Soloist::unpairPlayer($MAC_A), 'not_soloist', '96.4-14 unpair: "not soloist" with backend librespot the answer is not_soloist');
    nothing_happened('96.4-14 unpair: "not soloist"', $cache, $before);
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{backend} = 'soloist';
}

# --- "unknown player" ---
{
    reset_world();
    my ($cache, $root) = build_fixture();
    delete $Slim::Player::Client::KNOWN{$MAC_A};
    my $before = snapshot($cache);
    is(Plugins::SpotOn::Soloist::unpairPlayer($MAC_A), 'unknown_player', '96.4-14 unpair: "unknown player" an unknown client answers unknown_player');
    nothing_happened('96.4-14 unpair: "unknown player" unknown client', $cache, $before);
}
{
    reset_world();
    my ($cache, $root) = build_fixture();
    File::Path::remove_tree("$root/players/$CLEAN_A");
    my $before = snapshot($cache);
    is(Plugins::SpotOn::Soloist::unpairPlayer($MAC_A), 'unknown_player', '96.4-14 unpair: "unknown player" a missing player dir answers unknown_player');
    nothing_happened('96.4-14 unpair: "unknown player" missing dir', $cache, $before);
}
{
    reset_world();
    my ($cache, $root) = build_fixture();
    File::Path::remove_tree("$root/players/$CLEAN_A");
    symlink("$root/players/$CLEAN_B", "$root/players/$CLEAN_A") or die "symlink: $!";
    my $before = snapshot($cache);
    is(Plugins::SpotOn::Soloist::unpairPlayer($MAC_A), 'unknown_player', '96.4-14 unpair: "unknown player" a player dir that is a symlink to B answers unknown_player');
    nothing_happened('96.4-14 unpair: "unknown player" symlinked dir, B', $cache, $before);
    my @r = Plugins::SpotOn::Soloist::removePairingState($MAC_A);
    is_deeply(\@r, [ undef, 'unknown_player' ], '96.4-14 unpair: "unknown player" removePairingState refuses the symlinked player dir directly');
    is_deeply(snapshot($cache), $before, '96.4-14 unpair: "unknown player" ... and B stays byte-identical');
}

# --- "symlink": a symlinked target or intermediate dir ends failed unsafe, the daemon restarts ---
for my $case (['data/cache', 'target'], ['data/settings', 'intermediate dir']) {
    my ($rel, $what) = @$case;
    reset_world();
    my ($cache, $root) = build_fixture();
    my $A = "$root/players/$CLEAN_A";
    my $B = "$root/players/$CLEAN_B";
    File::Path::remove_tree("$A/$rel");
    symlink("$B/$rel", "$A/$rel") or die "symlink: $!";
    my $proc = FakeProc->new(exitOn => 'TERM');
    $INST{$MAC_A} = FakeInstance->new(mac => $MAC_A, proc => $proc);
    my $before = snapshot($cache);

    is(unpair_route()->{handler}->({ mac => $MAC_A })->{status}, 'started', "96.4-14 unpair: \"symlink\" ($what) the unpair starts");
    tick() for 1 .. 3;
    my $st = Plugins::SpotOn::Soloist::unpairStatus($MAC_A);
    is_deeply([ $st->{state}, $st->{reason}, $st->{removed} ], [ 'failed', 'unsafe', [] ], "96.4-14 unpair: \"symlink\" ($what) the state ends failed unsafe");
    is_deeply([ grep { $_->[0] eq 'start' } @EV ], [ [ 'start', $MAC_A ] ], "96.4-14 unpair: \"symlink\" ($what) the daemon is restarted once");
    is_deeply(snapshot($cache), $before, "96.4-14 unpair: \"symlink\" ($what) nothing is removed anywhere, B is byte-identical");
}

# --- "busy" ---
{
    reset_world();
    my ($cache, $root) = build_fixture();
    my $proc = FakeProc->new();
    $INST{$MAC_A} = FakeInstance->new(mac => $MAC_A, proc => $proc);
    is(Plugins::SpotOn::Soloist::unpairPlayer($MAC_A), 'started', '96.4-14 unpair: "busy" the first unpair starts');
    my $timersBefore = scalar(@Slim::Utils::Timers::TIMERS);    # the unpair tick plus ProcStop's escalation step
    is(Plugins::SpotOn::Soloist::unpairPlayer($MAC_A), 'busy',    '96.4-14 unpair: "busy" a second unpair of A while the first waits answers busy');
    is(scalar(grep { $_->[0] eq 'stop' } @EV), 1, '96.4-14 unpair: "busy" the busy answer stopped nothing more');
    is(scalar(@Slim::Utils::Timers::TIMERS), $timersBefore, '96.4-14 unpair: "busy" the busy answer armed no second timer');
    $proc->{alive} = 0;
    tick() for 1 .. 2;
    is(Plugins::SpotOn::Soloist::unpairStatus($MAC_A)->{state}, 'done', '96.4-14 unpair: "busy" the first unpair still ends done');
    is(Plugins::SpotOn::Soloist::unpairPlayer($MAC_A), 'started', '96.4-14 unpair: "busy" after done a new unpair is accepted');
    tick() for 1 .. 2;
    Slim::Utils::Timers::fire_due(Time::HiRes::time() + 60);
}
{
    reset_world();
    my ($cache) = build_fixture();
    my $before = snapshot($cache);
    Plugins::SpotOn::Soloist::_setLifecycleInFlight('renewal');
    is(Plugins::SpotOn::Soloist::unpairPlayer($MAC_A), 'busy', '96.4-14 unpair: "busy" any unpair while a lifecycle is in flight answers busy');
    nothing_happened('96.4-14 unpair: "busy" lifecycle', $cache, $before);
    Plugins::SpotOn::Soloist::_setLifecycleInFlight(undef);
}

# --- "stop timeout": the process never exits ---
{
    reset_world();
    my ($cache, $root) = build_fixture();
    my $proc = FakeProc->new();    # never exits
    $INST{$MAC_A} = FakeInstance->new(mac => $MAC_A, proc => $proc);
    my $before = snapshot($cache);
    is(unpair_route()->{handler}->({ mac => $MAC_A })->{status}, 'started', '96.4-14 unpair: "stop timeout" the unpair starts');
    my $loops = 0;
    while (Plugins::SpotOn::Soloist::unpairStatus($MAC_A)->{state} eq 'stopping' && $loops < 150) {
        $loops++;
        # +30 s: also fires ProcStop's escalation steps (TERM, KILL, KILL, give up)
        Slim::Utils::Timers::fire_due(Time::HiRes::time() + 30);
    }
    my $st = Plugins::SpotOn::Soloist::unpairStatus($MAC_A);
    is($loops, 100, '96.4-14 unpair: "stop timeout" the wait ends after exactly 100 ticks');
    is_deeply([ $st->{state}, $st->{reason}, $st->{removed} ], [ 'failed', 'stop_timeout', [] ], '96.4-14 unpair: "stop timeout" the state is failed stop_timeout');
    ok($proc->alive && !$PS->terminatingFor($MAC_A), '96.4-14 unpair: "stop timeout" ProcStop gave up (not terminating) while the process still lives');
    is_deeply([ grep { $_->[0] =~ /\A(?:start|remove)\z/ } @EV ], [], '96.4-14 unpair: "stop timeout" nothing removed and nothing started');
    is_deeply(snapshot($cache), $before, '96.4-14 unpair: "stop timeout" the fixture is byte-identical');
    is(scalar(@Slim::Utils::Timers::TIMERS), 0, '96.4-14 unpair: "stop timeout" no timer is left');
}

# --- "synced": the sync fallback of helperForClient must not decide ---
for my $case ([ $MAC_A, $MAC_B, $CLEAN_A ], [ $MAC_B, $MAC_A, $CLEAN_B ]) {
    my ($me, $partner, $clean) = @$case;
    reset_world();
    my ($cache, $root) = build_fixture();
    my $mine    = FakeProc->new(exitOn => 'TERM');
    my $theirs  = FakeProc->new();    # the sync partner's daemon stays alive throughout
    $INST{$me}      = FakeInstance->new(mac => $me,      proc => $mine);
    $INST{$partner} = FakeInstance->new(mac => $partner, proc => $theirs);
    $Plugins::SpotOn::Unified::DaemonManager::SYNC_PARTNER{$me}      = [ $partner ];
    $Plugins::SpotOn::Unified::DaemonManager::SYNC_PARTNER{$partner} = [ $me ];
    ok($DM->helperForClient($me) && $DM->helperForClient($me)->mac eq $me, '96.4-14 unpair: "synced" (precondition) helperForClient answers the own daemon while it lives');
    my $before = snapshot($cache);
    (my $partnerClean = $partner) =~ s/://g;

    is(unpair_route()->{handler}->({ mac => $me })->{status}, 'started', "96.4-14 unpair: \"synced\" $me: the unpair starts");
    ok($DM->helperForClient($me) && $DM->helperForClient($me)->mac eq $partner, '96.4-14 unpair: "synced" (precondition) after the stop helperForClient answers the partner');
    tick() for 1 .. 3;
    my $st = Plugins::SpotOn::Soloist::unpairStatus($me);
    is($st->{state}, 'done', "96.4-14 unpair: \"synced\" $me: ends done although the partner's daemon lives");
    is_deeply([ grep { $_->[0] eq 'stop' } @EV ],  [ [ 'stop',  $me ] ], "96.4-14 unpair: \"synced\" $me: stopHelper only with the own MAC");
    is_deeply([ grep { $_->[0] eq 'start' } @EV ], [ [ 'start', $me ] ], "96.4-14 unpair: \"synced\" $me: startHelper only with the own MAC");
    ok($theirs->{alive} && !@{ $theirs->{signals} }, "96.4-14 unpair: \"synced\" $me: the partner's daemon was never signalled");
    ok(!-e "$root/players/$clean/data/cache" && !-e "$root/players/$clean/data/settings/Users", "96.4-14 unpair: \"synced\" $me: its two dirs are gone");
    is_deeply(snapshot($cache), without_under($before, "$root/players/$clean/data/cache", "$root/players/$clean/data/settings/Users"),
        "96.4-14 unpair: \"synced\" $me: the partner's tree and everything else is byte-identical");
}

# --- "restart guard": the daemon comes back on every tick ---
{
    reset_world();
    my ($cache, $root) = build_fixture();
    $INST{$MAC_A} = FakeInstance->new(mac => $MAC_A, proc => FakeProc->new(exitOn => 'TERM'));
    my $before = snapshot($cache);
    is(unpair_route()->{handler}->({ mac => $MAC_A })->{status}, 'started', '96.4-14 unpair: "restart guard" the unpair starts');
    for my $n (1 .. 4) {
        $INST{$MAC_A} = FakeInstance->new(mac => $MAC_A, proc => FakeProc->new(exitOn => 'TERM'));    # a daemon is back
        tick();
    }
    my $st = Plugins::SpotOn::Soloist::unpairStatus($MAC_A);
    is(scalar(grep { $_->[0] eq 'stop' } @EV), 4, '96.4-14 unpair: "restart guard" stopHelper was called four times in all');
    is_deeply([ $st->{state}, $st->{reason}, $st->{removed} ], [ 'failed', 'restarted', [] ], '96.4-14 unpair: "restart guard" the state is failed restarted');
    is_deeply([ grep { $_->[0] =~ /\A(?:start|remove)\z/ } @EV ], [], '96.4-14 unpair: "restart guard" nothing removed');
    is_deeply(snapshot($cache), $before, '96.4-14 unpair: "restart guard" the fixture is byte-identical');
    is(scalar(@Slim::Utils::Timers::TIMERS), 0, '96.4-14 unpair: "restart guard" no timer is left');
}

# ============================================================
# 96.4-15 (Fable review of 96.4-14): WR-03, WR-04, IN-01, IN-04
# ============================================================
use Scalar::Util ();

# --- WR-03 "slave": a sync slave has no daemon of its own (initHelpers); unpair removes its pairing state and starts nothing ---
{
    reset_world();
    my ($cache, $root) = build_fixture();
    my $A = "$root/players/$CLEAN_A";
    $Slim::Player::Sync::SLAVE{$MAC_A}  = 1;
    $Slim::Player::Sync::MASTER{$MAC_A} = $MAC_B;
    my $mine   = FakeProc->new(exitOn => 'TERM');
    my $theirs = FakeProc->new();
    $INST{$MAC_A} = FakeInstance->new(mac => $MAC_A, proc => $mine);
    $INST{$MAC_B} = FakeInstance->new(mac => $MAC_B, proc => $theirs);
    is(unpair_route()->{handler}->({ mac => $MAC_A })->{status}, 'started', '96.4-15 WR-03 slave: the unpair of a sync slave starts');
    tick() for 1 .. 3;
    my $st = Plugins::SpotOn::Soloist::unpairStatus($MAC_A);
    is_deeply([ $st->{state}, $st->{daemon}, $st->{removed} ], [ 'done', 'slave', [ 'data/cache', 'data/settings/Users' ] ],
        '96.4-15 WR-03 slave: the state is done, daemon slave, the two names removed');
    ok(!-e "$A/data/cache" && !-e "$A/data/settings/Users", "96.4-15 WR-03 slave: the slave's two dirs are gone");
    is(scalar(grep { $_->[0] eq 'start' } @EV), 0, '96.4-15 WR-03 slave: no daemon is started for a slave (nothing to start, none registered)');
    ok(!$INST{$MAC_A}, '96.4-15 WR-03 slave: no instance is registered under the slave afterwards');
    ok($theirs->{alive} && !@{ $theirs->{signals} }, "96.4-15 WR-03 slave: the master's daemon was never signalled");
}
# isSlave without a master is not a slave by the lifecycle rule: the daemon is started
{
    reset_world();
    my ($cache, $root) = build_fixture();
    $Slim::Player::Sync::SLAVE{$MAC_A} = 1;     # no MASTER entry
    $INST{$MAC_A} = FakeInstance->new(mac => $MAC_A, proc => FakeProc->new(exitOn => 'TERM'));
    unpair_route()->{handler}->({ mac => $MAC_A });
    tick() for 1 .. 3;
    my $st = Plugins::SpotOn::Soloist::unpairStatus($MAC_A);
    is_deeply([ $st->{state}, $st->{daemon} ], [ 'done', 'started' ], '96.4-15 WR-03 slave: isSlave without a master follows the standalone rule (daemon started)');
    is(scalar(grep { $_->[0] eq 'start' } @EV), 1, '96.4-15 WR-03 slave: ... and startHelper was called once');
}

# --- WR-04 "not started": done only when a daemon runs afterwards ---
for my $mode ('none', 'die') {
    reset_world();
    my ($cache, $root) = build_fixture();
    my $A = "$root/players/$CLEAN_A";
    $Plugins::SpotOn::Unified::DaemonManager::START_MODE = $mode;
    $INST{$MAC_A} = FakeInstance->new(mac => $MAC_A, proc => FakeProc->new(exitOn => 'TERM'));
    unpair_route()->{handler}->({ mac => $MAC_A });
    tick() for 1 .. 3;
    my $st = Plugins::SpotOn::Soloist::unpairStatus($MAC_A);
    is_deeply([ $st->{state}, $st->{reason}, $st->{daemon} ], [ 'failed', 'not_started', 'none' ],
        "96.4-15 WR-04 not started ($mode): the state is failed not_started, daemon none");
    is_deeply($st->{removed}, [ 'data/cache', 'data/settings/Users' ], "96.4-15 WR-04 not started ($mode): the removal is still reported");
    ok(!-e "$A/data/cache" && !-e "$A/data/settings/Users", "96.4-15 WR-04 not started ($mode): the pairing state is gone");
    ok(scalar(grep { /the daemon was not started/ } @Slim::Utils::Log::WARN) == 1, "96.4-15 WR-04 not started ($mode): one WARN line says so");
    ok(scalar(grep { /startHelper failed/ } @Slim::Utils::Log::WARN) == ($mode eq 'die' ? 1 : 0), "96.4-15 WR-04 not started ($mode): a die of startHelper is logged");
    $Plugins::SpotOn::Unified::DaemonManager::START_MODE = undef;
}
{
    # a removal failure keeps its own reason when the start fails as well
    reset_world();
    my ($cache, $root) = build_fixture();
    my $A = "$root/players/$CLEAN_A";
    File::Path::remove_tree("$A/data/cache");
    symlink("$root/players/$CLEAN_B/data/cache", "$A/data/cache") or die "symlink: $!";
    $Plugins::SpotOn::Unified::DaemonManager::START_MODE = 'none';
    $INST{$MAC_A} = FakeInstance->new(mac => $MAC_A, proc => FakeProc->new(exitOn => 'TERM'));
    unpair_route()->{handler}->({ mac => $MAC_A });
    tick() for 1 .. 3;
    my $st = Plugins::SpotOn::Soloist::unpairStatus($MAC_A);
    is_deeply([ $st->{state}, $st->{reason} ], [ 'failed', 'unsafe' ], '96.4-15 WR-04 not started: a removal failure keeps its own reason');
}

# --- IN-01 "finalizer": a die never leaves the state at stopping, the kept process object is dropped at the end ---
{
    reset_world();
    my ($cache, $root) = build_fixture();
    $INST{$MAC_A} = FakeInstance->new(mac => $MAC_A, proc => FakeProc->new(exitOn => 'TERM'));
    $Plugins::SpotOn::Unified::DaemonManager::STOP_DIES = 1;
    is(Plugins::SpotOn::Soloist::unpairPlayer($MAC_A), 'started', '96.4-15 IN-01 finalizer: a stopHelper that dies still answers started');
    my $st = Plugins::SpotOn::Soloist::unpairStatus($MAC_A);
    is_deeply([ $st->{state}, $st->{reason} ], [ 'failed', 'internal' ], '96.4-15 IN-01 finalizer: ... and the state is failed internal, not stopping');
    $Plugins::SpotOn::Unified::DaemonManager::STOP_DIES = undef;
    tick() for 1 .. 2;
    is(Plugins::SpotOn::Soloist::unpairPlayer($MAC_A), 'started', '96.4-15 IN-01 finalizer: the next unpair of that MAC is accepted, not busy');
    tick() for 1 .. 3;
    Slim::Utils::Timers::fire_due(Time::HiRes::time() + 60);
}
{
    reset_world();
    my ($cache, $root) = build_fixture();
    $INST{$MAC_A} = FakeInstance->new(mac => $MAC_A, proc => FakeProc->new(exitOn => 'TERM'));
    no warnings 'redefine';
    local *Plugins::SpotOn::Soloist::removePairingState = sub { die "remove boom\n" };
    unpair_route()->{handler}->({ mac => $MAC_A });
    tick() for 1 .. 3;
    my $st = Plugins::SpotOn::Soloist::unpairStatus($MAC_A);
    is_deeply([ $st->{state}, $st->{reason} ], [ 'failed', 'internal' ], '96.4-15 IN-01 finalizer: a die inside a tick ends failed internal');
    ok(scalar(grep { /internal error: remove boom/ } @Slim::Utils::Log::WARN) == 1, '96.4-15 IN-01 finalizer: ... with one WARN line');
    is(Plugins::SpotOn::Soloist::unpairPlayer($MAC_A), 'started', '96.4-15 IN-01 finalizer: the next unpair after a die is accepted');
    tick() for 1 .. 2;
    Slim::Utils::Timers::fire_due(Time::HiRes::time() + 60);
}
{
    reset_world();
    my ($cache, $root) = build_fixture();
    my $proc = FakeProc->new(exitOn => 'TERM');
    my $weak = $proc;
    Scalar::Util::weaken($weak);
    $INST{$MAC_A} = FakeInstance->new(mac => $MAC_A, proc => $proc);
    undef $proc;
    unpair_route()->{handler}->({ mac => $MAC_A });
    tick() for 1 .. 3;
    Slim::Utils::Timers::fire_due(Time::HiRes::time() + 60);    # ProcStop lets go of the process
    is(Plugins::SpotOn::Soloist::unpairStatus($MAC_A)->{state}, 'done', '96.4-15 IN-01 finalizer: (precondition) the unpair ended done');
    ok(!defined $weak, '96.4-15 IN-01 finalizer: after the end the unpair no longer holds the old process object');
}

# --- IN-04 "refusal log": bad_mac, not_soloist and unknown_player write one log line with the reason token ---
for my $c (
    [ 'bad_mac',        sub { Plugins::SpotOn::Soloist::unpairPlayer('../../x') }, qr/\bbad_mac\b/ ],
    [ 'not_soloist',    sub { $Slim::Utils::Prefs::STORE{'plugin.spoton'}{backend} = 'librespot'; my $r = Plugins::SpotOn::Soloist::unpairPlayer($MAC_A); $Slim::Utils::Prefs::STORE{'plugin.spoton'}{backend} = 'soloist'; $r }, qr/\bnot_soloist\b/ ],
    [ 'unknown_player', sub { delete $Slim::Player::Client::KNOWN{$MAC_A}; Plugins::SpotOn::Soloist::unpairPlayer($MAC_A) }, qr/\bunknown_player\b/ ],
) {
    my ($tok, $run, $re) = @$c;
    reset_world();
    my ($cache) = build_fixture();
    is($run->(), $tok, "96.4-15 IN-04 refusal log: the answer is $tok");
    is(scalar(@Slim::Utils::Log::WARN), 1, "96.4-15 IN-04 refusal log: $tok writes exactly one WARN line");
    like($Slim::Utils::Log::WARN[0] // '', $re, "96.4-15 IN-04 refusal log: the line names $tok");
    unlike($Slim::Utils::Log::WARN[0] // '', qr{\.\./}, "96.4-15 IN-04 refusal log: a bad MAC is never echoed into the log");
}
{
    reset_world();
    my ($cache, $root) = build_fixture();
    File::Path::remove_tree("$root/players/$CLEAN_A");
    is(Plugins::SpotOn::Soloist::unpairPlayer($MAC_A), 'unknown_player', '96.4-15 IN-04 refusal log: a missing player dir answers unknown_player');
    is(scalar(grep { /\bunknown_player\b/ } @Slim::Utils::Log::WARN), 1, '96.4-15 IN-04 refusal log: ... with one WARN line');
}

done_testing();
