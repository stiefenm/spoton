#!/usr/bin/perl

# t/soloist/99_format_guard.t
#
# 98-06 (HARD-04, D-05..D-07, D-19): the delivered-format safety net.
# Plugins::SpotOn::Soloist::FormatGuard counts titles in a row that Soloist
# delivered below the tier of the player's quality setting and logs one WARN;
# Plugins::SpotOn::Soloist::Quality->onDeliveredMismatch decides, from a
# read-back, whether our level is re-pushed (once per daemon start).
#
# Offline: no LMS, no daemon, no network. Every Slim::* module is a stub in a
# tempdir, so the file also passes under `perl -M-lib=/usr/share/perl5`.

use strict;
use warnings;
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Cwd qw(abs_path);

my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));    # t/soloist/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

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

# ------------------------------------------------------------
# LMS stubs (the minimum Quality.pm, DeliveredFormat.pm, FormatGuard.pm and
# Backend/Soloist.pm need to load and run)
# ------------------------------------------------------------

# Slim::Utils::Log: collects every line; warn() also fills @warned so a test
# can tell a WARN from an INFO.
write_stub($stub_dir, 'Slim::Utils::Log', <<'END');
package Slim::Utils::Log;
our @logged = ();
our @warned = ();
our @infos  = ();
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::logger"} = \&logger;
}
sub logger { return bless {}, 'Slim::Utils::Log' }
sub info  { push @logged, $_[1] if defined $_[1]; push @infos,  $_[1] if defined $_[1]; }
sub warn  { push @logged, $_[1] if defined $_[1]; push @warned, $_[1] if defined $_[1]; }
sub error { push @logged, $_[1] if defined $_[1]; }
sub debug { push @logged, $_[1] if defined $_[1]; }
sub is_info  { 1 }
sub is_debug { 0 }
sub AUTOLOAD { }
sub can { 1 }
1;
END

# Slim::Utils::Prefs: keyed by the player id like the real Namespace::client.
write_stub($stub_dir, 'Slim::Utils::Prefs', <<'END');
package Slim::Utils::Prefs;
my %_store;
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::preferences"} = \&preferences;
}
sub preferences {
    my $ns = ($_[0] eq 'Slim::Utils::Prefs') ? $_[1] : $_[0];
    return bless { _ns => $ns }, 'Slim::Utils::Prefs';
}
sub get { my ($self, $key) = @_; return $_store{$self->{_ns}}{$key}; }
sub set { my ($self, $key, $val) = @_; $_store{$self->{_ns}}{$key} = $val; }
sub client {
    my ($self, $client) = @_;
    my $id = ref $client ? $client->id : ($client // 'default');
    return bless { _ns => $self->{_ns} . '_client_' . $id }, 'Slim::Utils::Prefs';
}
sub allClients { return (); }
sub reset_store { %_store = (); }
sub setChange { }
sub AUTOLOAD { }
1;
END

write_stub($stub_dir, 'Slim::Utils::Cache', <<'END');
package Slim::Utils::Cache;
my %_store;
sub new    { bless {}, shift }
sub get    { $_store{$_[1]} }
sub set    { $_store{$_[1]} = $_[2]; 1 }
sub remove { delete $_store{$_[1]} }
sub clear  { %_store = () }
1;
END

write_stub($stub_dir, 'Slim::Utils::Timers', <<'END');
package Slim::Utils::Timers;
sub setTimer { my ($obj, $time, $cb, @args) = @_; $cb->(@args); }
sub killTimers { }
1;
END

write_stub($stub_dir, 'Slim::Networking::SimpleAsyncHTTP', <<'END');
package Slim::Networking::SimpleAsyncHTTP;
sub new  { bless {}, shift }
sub post { die "a test reached the network (SimpleAsyncHTTP->post)\n" }
1;
END

write_stub($stub_dir, 'Slim::Player::Client', <<'END');
package Slim::Player::Client;
our %clients;    # mac => client object
sub getClient { my ($mac) = @_; return $clients{$mac || ''}; }
sub clients   { return values %clients; }
1;
END

# Control: Backend::Soloist::_trackFromOnStream asks for it after the guard hook;
# no instance -> 'down'.
write_stub($stub_dir, 'Plugins::SpotOn::Soloist::Control', <<'END');
package Plugins::SpotOn::Soloist::Control;
sub for_client { return undef }
1;
END

# Unified::DaemonManager: only helperForClient (Quality::_loggedInNow).
write_stub($stub_dir, 'Plugins::SpotOn::Unified::DaemonManager', <<'END');
package Plugins::SpotOn::Unified::DaemonManager;
our %login_state;    # mac => 'own' (default, logged in) | 'out' | 'none'
sub deviceNameForClient { return $_[1]->name }
sub helperForClient {
    my ($class, $c) = @_;
    my $mac  = ref $c ? $c->id : $c;
    my $mode = $login_state{$mac} // 'own';
    return undef if $mode eq 'none';
    return bless { mac => $mac, logged_in => ($mode eq 'out' ? 0 : 1) }, 'Plugins::SpotOn::Unified::DaemonManager::StubHelper';
}
package Plugins::SpotOn::Unified::DaemonManager::StubHelper;
sub alive { 1 }
sub mac   { $_[0]->{mac} }
sub _ws   { return bless { logged_in => $_[0]->{logged_in} }, 'Plugins::SpotOn::Unified::DaemonManager::StubWS' }
package Plugins::SpotOn::Unified::DaemonManager::StubWS;
sub authState { return { logged_in => $_[0]->{logged_in} } }
1;
END

# Plugins::SpotOn::Soloist: dataDirForClient (Quality::deviceIdForMac, reached by onDaemonReady).
write_stub($stub_dir, 'Plugins::SpotOn::Soloist', <<'END');
package Plugins::SpotOn::Soloist;
use File::Temp qw(tempdir);
our %datadirs;
sub dataDirForClient {
    my ($mac) = @_;
    (my $clean = $mac || '') =~ s/://g;
    $datadirs{$clean} ||= tempdir(CLEANUP => 1);
    return $datadirs{$clean};
}
sub isPairedForClient { return 0 }
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::API::SpClient', <<'END');
package Plugins::SpotOn::API::SpClient;
our @gate_calls;
sub gate { my ($class, $label, $run, $blocked) = @_; push @gate_calls, $label; $blocked->('stub') if $blocked; }
1;
END

# Plugin.pm's cache-version constant (Quality.pm reads it at load).
BEGIN {
    package Plugins::SpotOn::Plugin;
    use constant SPOTON_CACHE_VERSION => 4;
}

BEGIN {
    no warnings 'redefine';
    *main::TRANSCODING = sub () { 0 };
    *main::WEBUI       = sub () { 0 };
    *main::SCANNER     = sub () { 0 };
    *main::INFOLOG     = sub () { 1 };
    *main::DEBUGLOG    = sub () { 0 };
    *main::ISWINDOWS   = sub () { 0 };
    *main::ISMAC       = sub () { 0 };
    *main::PERFMON     = sub () { 0 };
}

unshift @INC, $stub_dir, $project_dir;

{
    package Slim::Utils::Log;
    our (@logged, @warned, @infos);
    package Plugins::SpotOn::Unified::DaemonManager;
    our %login_state;
    package Slim::Player::Client;
    our %clients;
}

my $FG = 'Plugins::SpotOn::Soloist::FormatGuard';
my $Q  = 'Plugins::SpotOn::Soloist::Quality';
my $DF = 'Plugins::SpotOn::Soloist::DeliveredFormat';
my $BE = 'Plugins::SpotOn::Backend::Soloist';

require_ok('Plugins::SpotOn::Soloist::Quality')         or BAIL_OUT('Quality.pm does not load');
require_ok('Plugins::SpotOn::Soloist::DeliveredFormat') or BAIL_OUT('DeliveredFormat.pm does not load');
require_ok('Plugins::SpotOn::Backend::Soloist')         or BAIL_OUT('Backend/Soloist.pm does not load');
my $fg_loaded = eval { require Plugins::SpotOn::Soloist::FormatGuard; 1 };
ok($fg_loaded, 'FormatGuard loads') or diag($@);

my $P = Slim::Utils::Prefs::preferences('plugin.spoton');
Slim::Utils::Prefs::preferences('server')->set('cachedir', $cache_dir);

# ------------------------------------------------------------
# helpers
# ------------------------------------------------------------
{
    package MockClient;
    sub new  { my ($c, $mac) = @_; my $s = bless { mac => $mac }, $c; $Slim::Player::Client::clients{$mac} = $s; return $s; }
    sub id   { $_[0]->{mac} }
    sub name { 'Player ' . $_[0]->{mac} }
}

my $macSeq = 0;
# a fresh player per cell: no state leaks between cells (FormatGuard and Quality keep per-mac state)
sub new_player {
    my ($level) = @_;
    $macSeq++;
    my $mac = sprintf('02:00:00:98:06:%02x', $macSeq);
    my $c   = MockClient->new($mac);
    $P->set('soloistQuality', $level) if defined $level;
    $P->client($c)->set('soloistQuality', 'global');
    return ($mac, $c);
}

sub uri_n { my ($n) = @_; return sprintf('spotify:track:T%021d', $n); }    # 22 chars like a real id
sub warns { return scalar grep { /delivered format below setting/ } @Slim::Utils::Log::warned; }
sub infos { return [ grep { /delivered format read-back/ } @Slim::Utils::Log::infos ]; }
my @ALL_LINES;    # every guard line any cell produced, for the privacy cell
sub clear_logs {
    push @ALL_LINES, grep { /delivered format/ } @Slim::Utils::Log::logged;
    @Slim::Utils::Log::logged = (); @Slim::Utils::Log::warned = (); @Slim::Utils::Log::infos = ();
}

# a scripted DeliveredFormat->deliveredFor: uri => { codec, bitrate } | undef
my %REC;
my $REAL_DELIVERED = \&Plugins::SpotOn::Soloist::DeliveredFormat::deliveredFor;
my $SCRIPTED = sub {
    my ($class, $clientOrMac, $uri) = @_;
    return $REC{$uri} ? { %{ $REC{$uri} } } : undef;
};
{
    no warnings 'redefine';
    *Plugins::SpotOn::Soloist::DeliveredFormat::deliveredFor = $SCRIPTED;
}

# judge titles: each element is [ uri_number, codec|undef, bitrate ]; observe() is called with each
# title as the PREVIOUS uri (the call onStream makes when the next title starts).
sub judge {
    my ($mac, @titles) = @_;
    for my $t (@titles) {
        my ($n, $codec, $br) = @$t;
        $REC{ uri_n($n) } = defined $codec ? { codec => $codec, bitrate => $br } : undef;
        $FG->observe($mac, uri_n($n));
    }
}
my $V320 = sub { [ $_[0], 'vorbis', 320000 ] };
my $FLAC = sub { [ $_[0], 'flac',   1400000 ] };

# Quality->onDeliveredMismatch is exercised for real in the read-back cells below;
# the streak cells only count the hand-over.
my @MISMATCH;
{
    no warnings qw(redefine once);
    local *Plugins::SpotOn::Soloist::Quality::onDeliveredMismatch = sub { push @MISMATCH, $_[1]; return; };

# ============================================================
# Task 1 - streak and WARN
# ============================================================
subtest 'FORMAT_STREAK_N is 3' => sub {
    is($FG->FORMAT_STREAK_N, 3, 'the streak length constant');
};

subtest 'level 5: 2 below-tier titles are silent, the 3rd logs one WARN (adjacency)' => sub {
    clear_logs(); @MISMATCH = ();
    my ($mac) = new_player(5);
    judge($mac, $V320->(1), $V320->(2));
    is(warns(), 0, 'two below-tier titles: no WARN');
    is(scalar @MISMATCH, 0, 'no hand-over to Quality yet');
    judge($mac, $V320->(3));
    is(warns(), 1, 'the third: one WARN');
    is_deeply(\@MISMATCH, [$mac], 'the streak hands over to Quality->onDeliveredMismatch once');
    like($Slim::Utils::Log::warned[-1],
        qr/^SpotOn Soloist delivered format below setting: mac=\Q$mac\E level=PLUGIN_SPOTON_SOLOIST_QUALITY_LOSSLESS streak=3 last=vorbis\/320000$/,
        'WARN carries mac, setting label, streak and last codec/bitrate');
};

subtest 'a matching title resets the streak' => sub {
    clear_logs();
    my ($mac) = new_player(5);
    judge($mac, $V320->(11), $FLAC->(12), $V320->(13), $V320->(14));
    is(warns(), 0, 'below, match, below, below: 0 WARN (the flac title reset)');
    judge($mac, $V320->(15));
    is(warns(), 1, 'below x3 after the reset: one WARN');
};

subtest 'one lossy title under Lossless alone logs nothing' => sub {
    clear_logs();
    my ($mac) = new_player(5);
    judge($mac, $V320->(21), $FLAC->(22), $FLAC->(23), $FLAC->(24));
    is(warns(), 0, 'one lossy title between lossless ones: 0 WARN');
};

subtest 'level 4: three titles at vorbis 320000 are a match (equal tier)' => sub {
    clear_logs();
    my ($mac) = new_player(4);
    judge($mac, $V320->(31), $V320->(32), $V320->(33), $V320->(34));
    is(warns(), 0, 'delivered tier == expected tier: no WARN');
};

subtest 'level 3 and 2: tier mapping at the boundaries' => sub {
    clear_logs();
    my ($mac3) = new_player(3);
    judge($mac3, [41, 'vorbis', 160000], [42, 'vorbis', 160000], [43, 'vorbis', 160000]);
    is(warns(), 0, 'level 3 (160k tier 2) with 160000: a match');
    my ($mac3b) = new_player(3);
    judge($mac3b, [44, 'vorbis', 96000], [45, 'vorbis', 96000], [46, 'vorbis', 96000]);
    is(warns(), 1, 'level 3 with 96000 (tier 1): below');
    my ($mac2) = new_player(2);
    judge($mac2, [47, 'vorbis', 96000], [48, 'vorbis', 96000], [49, 'vorbis', 96000]);
    is(warns(), 1, 'level 2 with 96000 (tier 1) is a match: no further WARN');
};

# ============================================================
# Task 1 - end to end from onStream (real DeliveredFormat, real Backend::Soloist)
# ============================================================
{
    no warnings 'redefine';
    *Plugins::SpotOn::Soloist::DeliveredFormat::deliveredFor = $REAL_DELIVERED;
}

subtest 'end to end: three below-tier titles from onStream log one WARN' => sub {
    clear_logs();
    my ($mac) = new_player(5);
    (my $id = $mac) =~ s/://g;
    my $logf = "$cache_dir/spoton/$id-soloist.log";
    open(my $fh, '>', $logf) or die $!;
    for my $n (1 .. 3) {
        printf $fh "12:00:0%d.000 I [x] track_uri: %s\n12:00:0%d.001 I [x] Opening sink for playback.\n12:00:0%d.002 I [x]     codec: vorbis\n12:00:0%d.003 I [x]     bitrate: 320000 bits/s\n",
            $n, uri_n(100 + $n), $n, $n, $n;
    }
    close $fh;
    my $be = $BE->new($mac);
    $DF->_reset;
    my @url = map { 'spoton://track:' . substr(uri_n(100 + $_), length('spotify:track:')) } 1 .. 4;
    for my $i (0 .. 2) {
        $be->_trackFromOnStream(url => $url[$i]);
        is(warns(), 0, "title " . ($i + 1) . " started: no WARN yet");
    }
    $be->_trackFromOnStream(url => $url[3]);
    is(warns(), 1, 'the fourth title starts: the third is judged, one WARN');
    $be->_trackFromOnStream(url => $url[3]);
    is(warns(), 1, 'a repeated onStream for the same title does not add one');
};

}

# back to the scripted delivered records for the read-back cells
{
    no warnings 'redefine';
    *Plugins::SpotOn::Soloist::DeliveredFormat::deliveredFor = $SCRIPTED;
}

# ============================================================
# Task 2 - the read-back decides (real Quality->onDeliveredMismatch; read and
# _writeAndVerify are seams: what they receive is what goes to the server)
# ============================================================
my (@READS, @WRITES, @DEFER);
my $READ_ANSWER = [ 'ok', 5 ];    # [ ok => level ] | [ err => class ] | 'defer'
{
    no warnings qw(redefine once);
    *Plugins::SpotOn::Soloist::Quality::read = sub {
        my ($class, $mac, $cb) = @_;
        push @READS, $mac;
        if (!ref $READ_ANSWER) { push @DEFER, $cb; return; }
        my ($kind, $v) = @$READ_ANSWER;
        if ($kind eq 'ok') { $cb->($v, undef) } else { $cb->(undef, { class => $v }) }
        return;
    };
    *Plugins::SpotOn::Soloist::Quality::_writeAndVerify = sub {
        my ($class, $mac, $level, $scope, $cb, $opts) = @_;
        push @WRITES, { mac => $mac, level => $level, scope => $scope, opts => $opts, cb => $cb };
        return;
    };
}

my $TN = 1000;
# three below-tier titles in a row (the streak), each a fresh uri
sub streak3 {
    my ($mac) = @_;
    judge($mac, map { $V320->(++$TN) } 1 .. 3);
}
sub reset_io { @READS = (); @WRITES = (); @DEFER = (); $READ_ANSWER = [ 'ok', 5 ]; clear_logs(); %Plugins::SpotOn::Unified::DaemonManager::login_state = (); }
sub info_lines { return join("\n", @{ infos() }); }

subtest 'read-back equals our level: exactly one re-push, reconcile mode, global scope' => sub {
    reset_io();
    my ($mac) = new_player(5);
    streak3($mac);
    is(scalar @READS, 1, 'one read-back');
    is(scalar @WRITES, 1, 'one write');
    is($WRITES[0]{level}, 5, 'our wanted level');
    is_deeply($WRITES[0]{scope}, { kind => 'global' }, 'global scope (no player override)');
    is_deeply($WRITES[0]{opts}, { reconcile => 1 }, 'reconcile mode: a rejection resets no pref');
    like(info_lines(), qr/^SpotOn Soloist delivered format read-back: mac=\Q$mac\E outcome=rewrite readback=PLUGIN_SPOTON_SOLOIST_QUALITY_LOSSLESS$/m, 'INFO outcome=rewrite');
};

subtest 'a player override is re-pushed in client scope' => sub {
    reset_io();
    my ($mac, $c) = new_player(2);    # global Normal, but this player holds its own Lossless
    $P->client($c)->set('soloistQuality', 5);
    $READ_ANSWER = [ 'ok', 5 ];
    streak3($mac);
    is(scalar @WRITES, 1, 'one write');
    is($WRITES[0]{level}, 5, 'the override level');
    is($WRITES[0]{scope}{kind}, 'client', 'client scope');
    is($WRITES[0]{scope}{client}, $c, 'for this player');
};

subtest 'read-back differs: the user chose it in the app, nothing written' => sub {
    reset_io();
    my ($mac) = new_player(5);
    $READ_ANSWER = [ 'ok', 3 ];
    streak3($mac);
    is(scalar @READS, 1, 'one read');
    is(scalar @WRITES, 0, 'no write');
    like(info_lines(), qr/mac=\Q$mac\E outcome=app_choice readback=PLUGIN_SPOTON_SOLOIST_QUALITY_HIGH$/m, 'INFO outcome=app_choice');
};

subtest 'failed or unparsable read-back writes nothing (every error class)' => sub {
    for my $class (qw(no_device_id parse_error unreachable no_token rejected)) {
        reset_io();
        my ($mac) = new_player(5);
        $READ_ANSWER = [ 'err', $class ];
        streak3($mac);
        is(scalar @WRITES, 0, "$class: no write");
        like(info_lines(), qr/mac=\Q$mac\E outcome=no_readback readback=none$/m, "$class: INFO outcome=no_readback");
    }
};

subtest 'not logged in: no read, no write' => sub {
    for my $state (qw(out none)) {
        reset_io();
        my ($mac) = new_player(5);
        $Plugins::SpotOn::Unified::DaemonManager::login_state{$mac} = $state;
        streak3($mac);
        is(scalar @READS, 0, "$state: no read");
        is(scalar @WRITES, 0, "$state: no write");
        like(info_lines(), qr/mac=\Q$mac\E outcome=not_logged_in readback=none$/m, "$state: INFO outcome=not_logged_in");
    }
};

subtest 'a level we never write (6 and 1 as a player override): no read, no write' => sub {
    # level 6 reaches the net through a streak (expected tier 4) ...
    reset_io();
    my ($mac6, $c6) = new_player(5);
    $P->client($c6)->set('soloistQuality', 6);
    streak3($mac6);
    is(scalar @READS, 0, 'level 6: no read');
    is(scalar @WRITES, 0, 'level 6: no write');
    like(info_lines(), qr/mac=\Q$mac6\E outcome=not_writable readback=none$/m, 'level 6: INFO outcome=not_writable');
    # ... level 1 can never be below its own tier, so it is called directly
    reset_io();
    my ($mac1, $c1) = new_player(5);
    $P->client($c1)->set('soloistQuality', 1);
    $Q->onDeliveredMismatch($mac1);
    is(scalar @READS, 0, 'level 1: no read');
    is(scalar @WRITES, 0, 'level 1: no write');
    like(info_lines(), qr/mac=\Q$mac1\E outcome=not_writable readback=none$/m, 'level 1: INFO outcome=not_writable');
};

subtest 'once per daemon start: a second streak acts zero times; a new start re-arms' => sub {
    reset_io();
    my ($mac, $c) = new_player(5);
    streak3($mac);
    is(scalar @WRITES, 1, 'first streak: one write');
    my $w = warns();
    streak3($mac);
    streak3($mac);
    is(scalar @READS, 1, 'second and third streak: no further read');
    is(scalar @WRITES, 1, 'no further write');
    is(warns(), $w, 'no second WARN');

    # a new daemon start (onDaemonReady): the net may act again
    $P->set('backend', 'soloist');
    $Q->onDaemonReady($mac);
    $P->client($c)->set('soloistQualityPending', 0);    # onDaemonReady opens a reconcile; this start is already reconciled
    streak3($mac);
    is(scalar @READS, 2, 'after onDaemonReady: a new read');
    is(scalar @WRITES, 2, 'after onDaemonReady: a new write');
    is(warns(), $w + 1, 'after onDaemonReady: a new WARN');
};

subtest 'a reply after a new daemon start writes nothing (generation)' => sub {
    reset_io();
    my ($mac, $c) = new_player(5);
    $READ_ANSWER = 'defer';
    streak3($mac);
    is(scalar @DEFER, 1, 'the read-back is on its way');
    $P->set('backend', 'soloist');
    $Q->onDaemonReady($mac);    # daemon restarted before the reply came
    $DEFER[0]->(5, undef);
    is(scalar @WRITES, 0, 'the stale reply wrote nothing');
    is(scalar @{ infos() }, 0, 'and logged no outcome');
};

subtest 'two players keep separate streaks and separate once-guards (concurrency)' => sub {
    reset_io();
    my ($m1) = new_player(5);
    my ($m2) = new_player(5);
    judge($m1, $V320->(++$TN), $V320->(++$TN));
    judge($m2, $V320->(++$TN), $V320->(++$TN));
    is(warns(), 0, 'two titles each: nothing');
    judge($m1, $V320->(++$TN));
    is(warns(), 1, 'P1 reaches 3: one WARN');
    is(scalar @WRITES, 1, 'P1 re-pushed');
    judge($m2, $V320->(++$TN));
    is(warns(), 2, 'P2 reaches 3: its own WARN (not suppressed by P1)');
    is(scalar @WRITES, 2, 'P2 re-pushed');
    is_deeply([ map { $_->{mac} } @WRITES ], [ $m1, $m2 ], 'one write per player, in order');
};

subtest 'D-07: the re-push uses the existing push path and no network of its own' => sub {
    my $src = do { local $/; open(my $fh, '<', "$project_dir/Plugins/SpotOn/Soloist/Quality.pm") or die $!; <$fh> };
    my ($body) = $src =~ /(^sub onDeliveredMismatch \{.*?^\})/ms;
    ok(defined $body, 'onDeliveredMismatch found');
    like($body, qr/\$class->read\(/, 'reads through Quality->read (SpClient->gate)');
    like($body, qr/\$class->_writeAndVerify\(.*\{ reconcile => 1 \}/, 'writes through _writeAndVerify with reconcile => 1');
    unlike($body, qr/SimpleAsyncHTTP|->post\(|->_request\(|Plugins::SpotOn::Soloist::Prefs/, 'no HTTP and no prefs-file access of its own');
};

# ============================================================
# Task 3 - neutral titles, edges, privacy
# ============================================================

sub judge_uri {    # judge an explicit uri (episode) with a scripted record
    my ($mac, $uri, $codec, $br) = @_;
    $REC{$uri} = defined $codec ? { codec => $codec, bitrate => $br } : undef;
    $FG->observe($mac, $uri);
}

subtest 'neutral: an episode neither counts nor resets' => sub {
    reset_io();
    my ($mac) = new_player(5);
    judge($mac, $V320->(++$TN));
    judge_uri($mac, 'spotify:episode:E' . sprintf('%021d', ++$TN), 'flac', 1400000);    # would reset if judged
    judge($mac, $V320->(++$TN));
    is(warns(), 0, 'below, episode, below: 0 WARN');
    judge($mac, $V320->(++$TN));
    is(warns(), 1, 'the third below title logs (the episode did not reset)');
    reset_io();
    my ($mac2) = new_player(5);
    judge_uri($mac2, 'spotify:episode:E' . sprintf('%021d', ++$TN), 'vorbis', 96000) for 1 .. 4;
    is(warns(), 0, 'low-bitrate episodes never count');
};

subtest 'neutral: setting 0 (Automatic) has no expectation' => sub {
    reset_io();
    my ($mac) = new_player(0);
    judge($mac, map { [ ++$TN, 'vorbis', 96000 ] } 1 .. 5);
    is(warns(), 0, 'five 96k titles under Automatic: 0 WARN');
    is(scalar @READS, 0, 'no read');
};

subtest 'neutral: a reconcile still pending neither counts nor resets' => sub {
    reset_io();
    my ($mac, $c) = new_player(5);
    judge($mac, $V320->(++$TN));
    $P->client($c)->set('soloistQualityPending', 1);
    judge($mac, $V320->(++$TN), $FLAC->(++$TN));    # neither the below title nor the flac one is judged
    $P->client($c)->set('soloistQualityPending', 0);
    judge($mac, $V320->(++$TN));
    is(warns(), 0, 'below, (pending: below, flac), below: only two counted');
    judge($mac, $V320->(++$TN));
    is(warns(), 1, 'the third counted below title logs; the pending flac did not reset');
};

subtest 'neutral: a title without a delivered record (cached title)' => sub {
    reset_io();
    my ($mac) = new_player(5);
    judge($mac, $V320->(++$TN), [ ++$TN, undef, 0 ], $V320->(++$TN));
    is(warns(), 0, 'below, no record, below: 0 WARN');
    judge($mac, $V320->(++$TN));
    is(warns(), 1, 'the third counted below title logs; the missing record did not reset');
};

subtest 'empty: no previous uri does nothing' => sub {
    reset_io();
    my ($mac) = new_player(5);
    my $before = $FG->_stateCount;
    $FG->observe($mac, undef);
    $FG->observe($mac, '');
    $FG->observe(undef, uri_n(1));
    $FG->observe('', uri_n(1));
    is_deeply($FG->_stateCount, $before, 'no state created');
    is(warns(), 0, 'no WARN');
};

subtest 'idempotency: a repeated uri is counted once' => sub {
    reset_io();
    my ($mac) = new_player(5);
    my $u = ++$TN;
    judge($mac, $V320->($u), $V320->($u), $V320->($u));
    is(warns(), 0, 'the same title three times is one below title');
    judge($mac, $V320->(++$TN));
    is(warns(), 0, 'two distinct below titles');
    judge($mac, $V320->(++$TN));
    is(warns(), 1, 'the third distinct one logs');
};

subtest 'ordering: titles are judged in the order they ended' => sub {
    reset_io();
    my ($mac) = new_player(5);
    judge($mac, $V320->(++$TN), $V320->(++$TN), $FLAC->(++$TN), $V320->(++$TN), $V320->(++$TN));
    is(warns(), 0, 'below, below, match, below, below: the match in the middle resets');
    my ($mac2) = new_player(5);
    judge($mac2, $V320->(++$TN), $V320->(++$TN), $V320->(++$TN), $FLAC->(++$TN));
    is(warns(), 1, 'below x3, match: the WARN came at the third, the match later does not undo it');
};

subtest 'state stays bounded: 30 alternating titles keep one entry per player' => sub {
    reset_io();
    my ($m1) = new_player(5);
    my ($m2) = new_player(5);
    my $base = $FG->_stateCount;
    for my $i (1 .. 30) {
        judge($m1, $i % 2 ? $V320->(++$TN) : $FLAC->(++$TN));
        judge($m2, $i % 2 ? $FLAC->(++$TN) : $V320->(++$TN));
    }
    my $now = $FG->_stateCount;
    is($now->{lastJudged} - $base->{lastJudged}, 2, 'one last-judged uri per player, not one per title');
    is($now->{streak} - $base->{streak}, 2, 'one streak counter per player');
};

subtest 'reset($mac) deletes streak, last-judged uri and WARN guard' => sub {
    reset_io();
    my ($mac) = new_player(5);
    my $base = $FG->_stateCount;
    streak3($mac);
    my $mid = $FG->_stateCount;
    is($mid->{warned} - $base->{warned}, 1, 'the WARN guard is set');
    $FG->reset($mac);
    is_deeply($FG->_stateCount, $base, 'reset: back to the state before this player');
    $FG->reset(undef);    # no crash
    pass('reset(undef) is harmless');
};

subtest 'Quality keeps its own once-per-start guard (independent of FormatGuard)' => sub {
    reset_io();
    my ($mac) = new_player(5);
    $Q->onDeliveredMismatch($mac);
    $Q->onDeliveredMismatch($mac);
    $Q->onDeliveredMismatch($mac);
    is(scalar @READS, 1, 'three direct calls: one read');
    is(scalar @WRITES, 1, 'one write');
};

subtest 'the net is log-only: nothing reaches the player display or notifications (D-05)' => sub {
    for my $f (qw(Soloist/FormatGuard.pm)) {
        my $src = do { local $/; open(my $fh, '<', "$project_dir/Plugins/SpotOn/$f") or die $!; <$fh> };
        $src =~ s/^\s*#.*$//mg;    # comments may talk about it
        unlike($src, qr/showBriefly|Slim::Control::Request|Slim::Buttons|notify|display\(|->display|popup/i, "$f: no display or notification call");
    }
    my $q = do { local $/; open(my $fh, '<', "$project_dir/Plugins/SpotOn/Soloist/Quality.pm") or die $!; <$fh> };
    my ($body) = $q =~ /(^sub onDeliveredMismatch \{.*?^\})/ms;
    unlike($body, qr/_setNotice|showBriefly|notify|display/, 'onDeliveredMismatch sets no notice');
    reset_io();
    my ($mac) = new_player(5);
    streak3($mac);
    is(scalar @{ [ grep { /notice|showBriefly/i } @Slim::Utils::Log::logged ] }, 0, 'no notice logged');
};

subtest 'privacy: the lines carry mac, label, codec/bitrate only' => sub {
    reset_io();    # flushes the lines of every earlier cell into @ALL_LINES
    my @lines = @ALL_LINES;
    cmp_ok(scalar @lines, '>=', 10, 'a good number of real guard lines to check (' . scalar(@lines) . ')');
    my $idrx = qr/\b[0-9A-Za-z]{22}\b/;
    ok(( grep { /^SpotOn Soloist delivered format (?:below setting|read-back): mac=/ } @lines ) == @lines, 'every line has the stable prefix');
    is(scalar(grep { /$idrx/ } @lines), 0, 'no 22-char base62 id (uri, account, device)');
    is(scalar(grep { /device_id|deviceId|token|bearer|spotify:/i } @lines), 0, 'no device id, token or uri');
    # the checks can fail: a line that carries a uri or a token is caught
    like('x spotify:track:' . uri_n(1), qr/spotify:/, 'sanity: the uri check sees a uri');
    like('mac=02:00:00:00:00:01 id=' . substr(uri_n(1), 14), $idrx, 'sanity: the id pattern sees a 22-char id');
};

subtest '98-11 A2-WR-1: a level saved while the read-back is on its way is not overwritten' => sub {
    reset_io();
    my ($mac) = new_player(5);
    $READ_ANSWER = 'defer';
    streak3($mac);
    is(scalar @DEFER, 1, 'the read-back is still on its way');
    $P->set('soloistQuality', 3);    # the user saves High meanwhile
    $DEFER[0]->(5, undef);           # the server answers with what it held when asked
    is(scalar @WRITES, 0, 'the old level 5 is not written over the new setting');
    like(info_lines(), qr/mac=\Q$mac\E outcome=setting_changed readback=PLUGIN_SPOTON_SOLOIST_QUALITY_LOSSLESS$/m,
        'INFO outcome=setting_changed');
};

subtest '98-11 A2-WR-1: the re-push takes the scope of the setting as it is when the answer arrives' => sub {
    reset_io();
    my ($mac, $c) = new_player(5);
    $READ_ANSWER = 'defer';
    streak3($mac);
    $P->client($c)->set('soloistQuality', 5);    # the player gets its own Lossless meanwhile
    $DEFER[0]->(5, undef);
    is(scalar @WRITES, 1, 'same level: one write');
    is($WRITES[0]{scope}{kind}, 'client', 'in the scope that holds the level now');
};

subtest '98-11 RR1-IN-2: the save from LMS landed before the answer: setting_changed, not app_choice' => sub {
    reset_io();
    my ($mac) = new_player(5);
    $READ_ANSWER = 'defer';
    streak3($mac);
    $P->set('soloistQuality', 3);    # the user saves High meanwhile ...
    $DEFER[0]->(3, undef);           # ... and the server already holds it
    is(scalar @WRITES, 0, 'nothing written');
    like(info_lines(), qr/mac=\Q$mac\E outcome=setting_changed readback=PLUGIN_SPOTON_SOLOIST_QUALITY_HIGH$/m,
        'INFO outcome=setting_changed');
    unlike(info_lines(), qr/outcome=app_choice/, 'not blamed on the Spotify app');
};

subtest '98-11 RR1-IN-2: a player that left before the answer is player_gone' => sub {
    reset_io();
    my ($mac) = new_player(5);
    $READ_ANSWER = 'defer';
    streak3($mac);
    delete $Slim::Player::Client::clients{$mac};
    $DEFER[0]->(5, undef);
    is(scalar @WRITES, 0, 'nothing written');
    like(info_lines(), qr/mac=\Q$mac\E outcome=player_gone readback=PLUGIN_SPOTON_SOLOIST_QUALITY_LOSSLESS$/m,
        'INFO outcome=player_gone');
};

# ============================================================
# noteSongStart return value (also pinned in t/soloist/71)
# ============================================================
subtest 'noteSongStart returns the previous uri on a new window' => sub {
    my ($mac) = new_player(5);
    $DF->_reset;
    is(scalar $DF->noteSongStart($mac, uri_n(201)), undef, 'first title: no previous');
    is(scalar $DF->noteSongStart($mac, uri_n(202)), uri_n(201), 'next title: the previous uri');
    is(scalar $DF->noteSongStart($mac, uri_n(202)), undef, 'same uri again: undef');
};

done_testing();
