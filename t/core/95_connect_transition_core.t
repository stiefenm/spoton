#!/usr/bin/perl
use strict;
use warnings;
use Test::More;
use File::Basename qw(dirname);
use Cwd qw(abs_path);

# ============================================================
# 95.1-04 (WR-02): ProtocolHandler->transitionType, the LMS hook
# (Slim/Player/Squeezebox.pm "Bug 10567") that lets a protocol handler
# replace the player's transition (crossfade, fade) for the stream LMS is
# about to start. A live Spotify Connect entry returns 0 (no transition), so
# a crossfade cannot take lead away at a Connect title change and trip the
# 95.1 lead budget. Browse and the Connect-to-Browse fallback return undef
# and keep the player's own transition. User decision 2026-12-04.
#
# Revised after 95.1-04-REVIEW.md CR-01: Soloist Connect enqueues one
# spoton://track|episode:<id> entry per title (Connect.pm _playUrlFor,
# connectEntry 'pertrack'), the same URL form Browse uses. Rule (a): a
# spoton://connect-* entry is Connect whatever the mode. Rule (b): a
# spoton://track|episode:<id> entry is Connect only while the backend role
# reports mode connect (helper _inConnectMode; the same Control mode that
# gates the lead top-up). TT-12 to TT-17 pin that.
#
# The test reads the REAL source of `sub transitionType` out of
# ProtocolHandler.pm (idiom of t/core/37_connect_lifecycle_core.t) and
# compiles it in a scratch package that imports only Scalar::Util::blessed.
# No Slim:: and no Plugins:: module is loaded: CI has no LMS tree, and the
# local suite sees /usr/share/perl5/Slim, which would hide a missing stub
# (TT-11 pins that).
# ============================================================

my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));   # t/<group>/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

my $handler_file = "$project_dir/Plugins/SpotOn/ProtocolHandler.pm";
die "ProtocolHandler.pm not present in this checkout\n" unless -f $handler_file;

sub slurp {
    my ($file) = @_;
    open(my $fh, '<', $file) or die "Cannot read $file: $!";
    local $/;
    my $src = <$fh>;
    close($fh);
    return $src;
}

my $handler = slurp($handler_file);

# ---- song and track stubs (plain packages, no Slim) ----
{
    package TT::Track;
    sub new { my ($c, $url) = @_; return bless { url => $url }, $c }
    sub url { return $_[0]{url} }

    package TT::Song;                       # track + streamUrl
    sub new { my ($c, $track, $stream) = @_; return bless { track => $track, stream => $stream }, $c }
    sub track     { return $_[0]{track} }
    sub streamUrl { return $_[0]{stream} }

    package TT::SongNoStream;               # track only, no streamUrl method
    sub new { my ($c, $track) = @_; return bless { track => $track }, $c }
    sub track { return $_[0]{track} }
}

sub song {
    my ($url, $stream) = @_;
    return TT::Song->new(TT::Track->new($url), $stream);
}

# ---- TT-1: one sub, extracted and compiled in a scratch package ----
my $count = () = $handler =~ /^sub transitionType \{$/mg;
is($count, 1, 'TT-1: ProtocolHandler.pm holds exactly one "sub transitionType {" line');

my $count_h = () = $handler =~ /^sub _inConnectMode \{$/mg;
is($count_h, 1, 'TT-1: ProtocolHandler.pm holds exactly one "sub _inConnectMode {" line');

my ($src) = $handler =~ /(sub transitionType \{.*?\n\})\n/s;
ok(defined $src, 'TT-1: the source of sub transitionType is extractable');

my $ok = defined $src && eval(
    "package Test::TransitionHarness;\n"
    . "use strict; use warnings; use Scalar::Util qw(blessed);\n"
    . $src . "\n1;"
);
ok($ok, 'TT-1: the real sub transitionType compiles in the scratch package') or diag($@);

# Every behavior assertion goes through this guard: a missing sub makes the
# assertion fail (undef result), never die.
sub tt {
    my ($song, $type) = @_;
    return undef unless $ok && Test::TransitionHarness->can('transitionType');   ## no critic
    my $r = Test::TransitionHarness->transitionType('client', $song, $type);
    return $r;
}

# ---- seam (CR-01): the Connect-mode predicate of the scratch package ----
# The real _inConnectMode is pinned by TT-16 in its own package; here the
# method under test sees a stub that answers $IN_CONNECT (default 0: outside
# Connect mode, which is also all the librespot role ever answers).
our ($IN_CONNECT, $ROLE, $CAPS, $STATE_CALLS);
our (@IN_ARGS, @BE_ARGS);
$IN_CONNECT = 0;
{
    package Test::TransitionHarness;
    # 96.4 RR1-IN-02: the stub records every call's arguments, so a call that drops the client
    # argument is visible (the answer alone cannot tell: the stub ignores its arguments).
    sub _inConnectMode { push @main::IN_ARGS, [@_]; return $main::IN_CONNECT ? 1 : 0 }
    # 97.1-14 (todo soloist-browse-lms-transition-off): the backend predicate, $SOLOIST (default 0: librespot)
    sub _soloistBackend { push @main::SB_ARGS, [@_]; return $main::SOLOIST ? 1 : 0 }
}
our ($SOLOIST, $BACKEND_NAME, $BACKEND_DIES);
our @SB_ARGS;
$SOLOIST = 0;

my $CONNECT = 'spoton://connect-1733300000';
my $TRACK   = '4JOyMhad5dD81uGYLGgKrS';
my $EPISODE = '1234567890abcdefghijkl';

# ---- TT-2: live Connect entry, every incoming type -> defined 0 ----
for my $t (0 .. 5) {
    my $r = tt(song($CONNECT, $CONNECT), $t);
    ok(defined $r && $r eq '0', "TT-2: live Connect entry, incoming type $t -> 0");
}

# ---- TT-3: relay streamUrl ----
{
    my $r = tt(song($CONNECT, 'http://127.0.0.1:12345/stream'), 1);
    ok(defined $r && $r eq '0', 'TT-3: live Connect entry with relay streamUrl -> 0');
}

# ---- TT-4: streamUrl undef ----
{
    my $r = tt(song($CONNECT, undef), 1);
    ok(defined $r && $r eq '0', 'TT-4: live Connect entry with streamUrl undef -> 0');
}

# ---- TT-5: Connect entry translated to Browse -> undef ----
{
    my $r = tt(song($CONNECT, "spoton://track:$TRACK"), 1);
    ok($ok && !defined $r, 'TT-5: Connect entry translated to spoton://track:<id> -> undef');
    $r = tt(song($CONNECT, "spoton://episode:$EPISODE"), 1);
    ok($ok && !defined $r, 'TT-5: Connect entry translated to spoton://episode:<id> -> undef');
}

# ---- TT-6: streamUrl form new() does not accept -> still live ----
{
    my $r = tt(song($CONNECT, 'spoton://track:abc/def'), 1);
    ok(defined $r && $r eq '0', 'TT-6: streamUrl spoton://track:abc/def (not accepted by new()) -> 0');
}

# ---- TT-7: Browse titles keep the player's transition ----
{
    my $r = tt(song("spoton://track:$TRACK", "spoton://track:$TRACK"), 1);
    ok($ok && !defined $r, 'TT-7: outside Connect mode, Browse spoton://track:<id> with incoming type 1 -> undef');
    $r = tt(song("spoton://episode:$EPISODE", "spoton://episode:$EPISODE"), 1);
    ok($ok && !defined $r, 'TT-7: outside Connect mode, Browse spoton://episode:<id> with incoming type 1 -> undef');
    # A Browse song whose streamUrl is unset or differs from its url must not be
    # taken for a live Connect entry (kills a Connect test that is always true).
    $r = tt(song("spoton://track:$TRACK", undef), 1);
    ok($ok && !defined $r, 'TT-7: outside Connect mode, Browse spoton://track:<id> with streamUrl undef -> undef');
    $r = tt(song("spoton://episode:$EPISODE", 'http://127.0.0.1:12345/stream'), 1);
    ok($ok && !defined $r, 'TT-7: outside Connect mode, Browse spoton://episode:<id> with a relay streamUrl -> undef');
}

# ---- TT-8: anchored match ----
{
    my $r = tt(song('http://host/?u=spoton://connect-1', undef), 1);
    ok($ok && !defined $r, 'TT-8: connect- not at the start of the URL -> undef');
}

# ---- TT-9: degenerate songs, undef and no warning ----
{
    my @warn;
    local $SIG{__WARN__} = sub { push @warn, @_ };
    my @cases = (
        [ 'undef song',               undef ],
        [ 'unblessed hash',           { track => TT::Track->new($CONNECT) } ],
        [ 'song whose track is undef', TT::Song->new(undef, undef) ],
        [ 'song whose track url is undef', TT::Song->new(TT::Track->new(undef), undef) ],
    );
    for my $c (@cases) {
        my $r = tt($c->[1], 1);
        ok($ok && !defined $r, "TT-9: $c->[0] -> undef");
    }
    is(scalar(@warn), 0, 'TT-9: no warning raised by the degenerate songs') or diag(join '', @warn);
}

# ---- TT-10: song without a streamUrl method ----
{
    my $r = tt(TT::SongNoStream->new(TT::Track->new($CONNECT)), 1);
    ok(defined $r && $r eq '0', 'TT-10: song without streamUrl method and a Connect url -> 0');
}

# ---- TT-12 (CR-01): Soloist per-track entry in Connect mode -> 0 ----
{
    local $IN_CONNECT = 1;
    for my $u ("spoton://track:$TRACK", "spoton://episode:$EPISODE") {
        for my $sv ([ 'streamUrl equal to its url', $u ], [ 'streamUrl undef', undef ],
                    [ 'relay streamUrl', 'http://127.0.0.1:12345/stream' ]) {
            my $r = tt(song($u, $sv->[1]), 1);
            ok(defined $r && $r eq '0', "TT-12: in Connect mode, $u with $sv->[0] -> 0");
        }
    }
    # 96.4 RR1-IN-02: the Connect-mode predicate is asked exactly once per per-track url, with the
    # client transitionType got (tt() passes the string 'client'). A call without the client reads
    # the wrong player's backend in production and still answers in this stub.
    @IN_ARGS = ();
    my $r = tt(song("spoton://track:$TRACK", undef), 1);
    is_deeply(\@IN_ARGS, [ [ 'client' ] ],
        '96.4 RR1-IN-02: transitionType asks _inConnectMode once, with exactly the client it was given');
    @IN_ARGS = ();
    $r = tt(song($CONNECT, $CONNECT), 1);
    is(scalar(@IN_ARGS), 0, '96.4 RR1-IN-02: rule (a) (spoton://connect-*) does not ask the mode at all');
}

# ---- TT-13: in Connect mode, anything that is not exactly a SpotOn item -> undef ----
{
    local $IN_CONNECT = 1;
    for my $u ('spoton://track:abc/def', 'spoton://album:6QaVfG1pHYl1z15ZxkvVDW',
               'http://host/?u=spoton://track:abc', 'spotify:track:abc') {
        my $r = tt(song($u, $u), 1);
        ok($ok && !defined $r, "TT-13: in Connect mode, $u -> undef");
    }
}

# ---- TT-14: in Connect mode, rule (a) and the fallback are unchanged ----
{
    local $IN_CONNECT = 1;
    my $r = tt(song($CONNECT, $CONNECT), 1);
    ok(defined $r && $r eq '0', 'TT-14: in Connect mode, live Connect entry -> 0');
    $r = tt(song($CONNECT, "spoton://track:$TRACK"), 1);
    ok($ok && !defined $r, 'TT-14: in Connect mode, translated Connect entry -> undef');
}

# ---- TT-15 (WR-01): entry shapes taken from the real Connect.pm ----
{
    my $connect_src = slurp("$project_dir/Plugins/SpotOn/Connect.pm");
    my ($iu) = $connect_src =~ /(sub _itemUrl \{.*?\n\})\n/s;
    my ($pu) = $connect_src =~ /(sub _playUrlFor \{.*?\n\})\n/s;
    ok(defined $iu && defined $pu, 'TT-15: _itemUrl and _playUrlFor are extractable from Connect.pm');
    my $cok = defined $iu && defined $pu && eval(
        "package Test::ConnectEntryHarness;\n"
        . "use strict; use warnings; use Time::HiRes ();\n"
        . "sub _liveCaps { return \$main::CAPS }\n"
        . $iu . "\n" . $pu . "\n1;"
    );
    ok($cok, 'TT-15: the real _itemUrl and _playUrlFor compile in a scratch package') or diag($@);
    my $entry = sub {
        my ($caps, @args) = @_;
        return undef unless $cok;
        local $CAPS = $caps;
        return Test::ConnectEntryHarness::_playUrlFor('client', @args);
    };

    # Soloist: connectEntry pertrack
    my $turl = $entry->({ connectEntry => 'pertrack' }, $TRACK, 'track');
    my $eurl = $entry->({ connectEntry => 'pertrack' }, $EPISODE, 'episode');
    is($turl, "spoton://track:$TRACK",     'TT-15: pertrack track entry is spoton://track:<id>');
    is($eurl, "spoton://episode:$EPISODE", 'TT-15: pertrack episode entry is spoton://episode:<id>');
    for my $u ($turl, $eurl) {
        next unless defined $u;
        my ($r1, $r0);
        { local $IN_CONNECT = 1; $r1 = tt(song($u, $u), 1); }
        { local $IN_CONNECT = 0; local $SOLOIST = 1; $r0 = tt(song($u, $u), 1); }
        ok(defined $r1 && $r1 eq '0', "TT-15: pertrack entry $u in Connect mode -> 0");
        ok(defined $r0 && $r0 eq '0', "TT-15: pertrack entry $u outside Connect mode on Soloist -> 0 (97.1-14 ST: was undef)");
    }

    # Soloist without an item id
    my $nid = $entry->({ connectEntry => 'pertrack' }, undef, 'track');
    like($nid // '', qr{^spoton://connect-\d+$}, 'TT-15: pertrack entry without an item id is spoton://connect-<ms>');
    { local $IN_CONNECT = 0; my $r = tt(song($nid // 'none', $nid), 1);
      ok(defined $r && $r eq '0', 'TT-15: pertrack entry without an item id outside Connect mode -> 0'); }

    # librespot: connectEntry repeating
    my $rep = $entry->({ connectEntry => 'repeating' }, $TRACK, 'track');
    like($rep // '', qr{^spoton://connect-\d+$}, 'TT-15: repeating entry is spoton://connect-<ms>');
    { local $IN_CONNECT = 0; my $r = tt(song($rep // 'none', 'http://127.0.0.1:12345/stream'), 1);
      ok(defined $r && $r eq '0', 'TT-15: repeating entry with relay streamUrl outside Connect mode -> 0'); }
}

# ---- TT-16: the real _inConnectMode over a stubbed DaemonManager ----
{
    package Plugins::SpotOn::Unified::DaemonManager;
    sub backendFor { push @main::BE_ARGS, [@_]; return $main::ROLE }
    $INC{'Plugins/SpotOn/Unified/DaemonManager.pm'} = 1;

    package TT::Role;                       # state returns a value, or dies
    sub new { my ($c, %a) = @_; return bless {%a}, $c }
    sub state { my $s = shift; $main::STATE_CALLS++; die "state died\n" if $s->{die}; return $s->{state} }

    package TT::RoleNoState;                # a role without state()
    sub new { return bless {}, shift }
}
{
    my ($hsrc) = $handler =~ /(sub _inConnectMode \{.*?\n\})\n/s;
    ok(defined $hsrc, 'TT-16: the source of sub _inConnectMode is extractable');
    my $hok = defined $hsrc && eval(
        "package Test::InConnectHarness;\n"
        . "use strict; use warnings; use Scalar::Util qw(blessed);\n"
        . $hsrc . "\n1;"
    );
    ok($hok, 'TT-16: the real sub _inConnectMode compiles in a scratch package') or diag($@);
    my $inc = sub {
        my ($role) = @_;
        return 'absent' unless $hok && Test::InConnectHarness->can('_inConnectMode');   ## no critic
        local $ROLE = $role;
        my $r = eval { Test::InConnectHarness::_inConnectMode('client') };
        return $@ ? "died: $@" : $r;
    };
    is($inc->(undef),                                         0, 'TT-16: no role -> 0');
    is($inc->(TT::Role->new(state => { mode => 'connect' })), 1, 'TT-16: mode connect -> 1');
    is($inc->(TT::Role->new(state => { mode => 'browse' })),  0, 'TT-16: mode browse -> 0');
    is($inc->(TT::Role->new(state => { mode => 'idle' })),    0, 'TT-16: mode idle -> 0');
    is($inc->(TT::Role->new(state => { mode => undef })),     0, 'TT-16: mode undef -> 0');
    is($inc->(TT::Role->new(state => 'connect')),             0, 'TT-16: state not a hash -> 0');
    is($inc->(TT::Role->new(die => 1)),                       0, 'TT-16: state dies -> 0');
    is($inc->(TT::RoleNoState->new),                          0, 'TT-16: role without state() -> 0');

    # 96.4 RR1-IN-02: what _inConnectMode hands the backend lookup, and how often it reads state.
    # The answer rows above cannot see either: the lookup stub ignores its argument and a second
    # state() read returns the same value.
    @BE_ARGS     = ();
    $STATE_CALLS = 0;
    is($inc->(TT::Role->new(state => { mode => 'connect' })), 1, '96.4 RR1-IN-02: mode connect -> 1 (counted run)');
    is(scalar(@BE_ARGS), 1, '96.4 RR1-IN-02: the backend lookup ran once');
    is_deeply([ @{ $BE_ARGS[0] || [] }[ 1 .. $#{ $BE_ARGS[0] || [] } ] ], [ 'client' ],
        '96.4 RR1-IN-02: the backend lookup got the helper\'s own client argument (not undef, not nothing)');
    is($STATE_CALLS, 1, '96.4 RR1-IN-02: the mode connect row reads TT::Role::state exactly once');
}

# ---- 97.1-14 ST-1..ST-6 (todo soloist-browse-lms-transition-off, user 2026-12-16 "Übernimm das"):
# on the Soloist backend every spoton://track|episode:<id> title returns 0 (no LMS transition) in Browse
# as in Connect, so no LMS transition (crossfade, fade-in, fade-out) lies on top of Soloist's change (app
# crossfade on: Soloist's fade only; off: Soloist's own change, between albums with a pause of about half a
# second, WR-11). librespot Browse keeps the player's transition (undef). ----
{
    local $SOLOIST = 1;
    for my $u ("spoton://track:$TRACK", "spoton://episode:$EPISODE") {
        for my $t (0 .. 5) {
            my $r = tt(song($u, $u), $t);
            ok(defined $r && $r eq '0', "ST-1: Soloist, Browse $u outside Connect mode, incoming type $t -> 0");
        }
        for my $sv ([ 'streamUrl undef', undef ], [ 'relay streamUrl', 'http://127.0.0.1:12345/stream' ]) {
            my $r = tt(song($u, $sv->[1]), 1);
            ok(defined $r && $r eq '0', "ST-1: Soloist, Browse $u with $sv->[0] -> 0");
        }
    }
    # a Connect entry translated to Browse plays on Soloist as well
    my $r = tt(song($CONNECT, "spoton://track:$TRACK"), 1);
    ok(defined $r && $r eq '0', 'ST-2: Soloist, Connect entry translated to spoton://track:<id> -> 0');
    $r = tt(song($CONNECT, "spoton://episode:$EPISODE"), 1);
    ok(defined $r && $r eq '0', 'ST-2: Soloist, Connect entry translated to spoton://episode:<id> -> 0');
    { local $IN_CONNECT = 1; $r = tt(song($CONNECT, "spoton://track:$TRACK"), 1); }
    ok(defined $r && $r eq '0', 'ST-2: Soloist, translated Connect entry in Connect mode -> 0');
    # anything that is not exactly a SpotOn item keeps undef, on Soloist as well
    for my $u ('spoton://track:abc/def', 'spoton://album:6QaVfG1pHYl1z15ZxkvVDW',
               'http://host/?u=spoton://track:abc', 'spotify:track:abc') {
        my $r2 = tt(song($u, $u), 1);
        ok($ok && !defined $r2, "ST-3: Soloist, $u -> undef");
    }
    # the predicate gets the client transitionType got, once, and only for SpotOn items
    @SB_ARGS = ();
    tt(song("spoton://track:$TRACK", undef), 1);
    is_deeply(\@SB_ARGS, [ [ 'client' ] ], 'ST-4: transitionType asks _soloistBackend once, with exactly the client it was given');
    @SB_ARGS = ();
    tt(song('spoton://album:6QaVfG1pHYl1z15ZxkvVDW', undef), 1);
    is(scalar(@SB_ARGS), 0, 'ST-4: a url that is no track or episode does not ask the backend');
}
{
    local $SOLOIST = 0;    # librespot: Browse keeps the player's transition, Connect stays 0
    my $r = tt(song("spoton://track:$TRACK", "spoton://track:$TRACK"), 1);
    ok($ok && !defined $r, 'ST-5: librespot, Browse spoton://track:<id> outside Connect mode -> undef');
    $r = tt(song($CONNECT, "spoton://track:$TRACK"), 1);
    ok($ok && !defined $r, 'ST-5: librespot, Connect entry translated to Browse -> undef');
    $r = tt(song($CONNECT, $CONNECT), 1);
    ok(defined $r && $r eq '0', 'ST-5: librespot, live Connect entry -> 0');
}

# ---- ST-6: the real _soloistBackend over the stubbed DaemonManager ----
{
    package Plugins::SpotOn::Unified::DaemonManager;
    no warnings 'redefine';
    sub backendName { push @main::BN_ARGS, [@_]; die "backendName died\n" if $main::BACKEND_DIES; return $main::BACKEND_NAME }
}
our @BN_ARGS;
{
    my $count_s = () = $handler =~ /^sub _soloistBackend \{$/mg;
    is($count_s, 1, 'ST-6: ProtocolHandler.pm holds exactly one "sub _soloistBackend {" line');
    my ($ssrc) = $handler =~ /(sub _soloistBackend \{.*?\n\})\n/s;
    ok(defined $ssrc, 'ST-6: the source of sub _soloistBackend is extractable');
    my $sok = defined $ssrc && eval(
        "package Test::SoloistBackendHarness;\n"
        . "use strict; use warnings; use Scalar::Util qw(blessed);\n"
        . $ssrc . "\n1;"
    );
    ok($sok, 'ST-6: the real sub _soloistBackend compiles in a scratch package') or diag($@);
    my @warn;
    local $SIG{__WARN__} = sub { push @warn, @_ };
    my $sb = sub {
        my ($name, $dies) = @_;
        return 'absent' unless $sok && Test::SoloistBackendHarness->can('_soloistBackend');   ## no critic
        local $BACKEND_NAME = $name;
        local $BACKEND_DIES = $dies;
        my $r = eval { Test::SoloistBackendHarness::_soloistBackend('client') };
        return $@ ? "died: $@" : $r;
    };
    is($sb->('soloist'),   1, 'ST-6: backendName soloist -> 1');
    is($sb->('librespot'), 0, 'ST-6: backendName librespot -> 0');
    is($sb->(undef),       0, 'ST-6: backendName undef -> 0');
    is($sb->('Soloist'),   0, 'ST-6: backendName compared exactly (Soloist -> 0)');
    is($sb->('soloist', 1), 0, 'ST-6: backendName dies -> 0');
    is(scalar(@warn), 0, 'ST-6: no warning raised') or diag(join '', @warn);
    @BN_ARGS = ();
    $sb->('soloist');
    is(scalar(@BN_ARGS), 1, 'ST-6: backendName is read once per call');
}

# ---- ST-7: TROUBLESHOOTING says the LMS player crossfade is not used for Soloist titles ----
{
    my $ts = -f "$project_dir/TROUBLESHOOTING.md" ? slurp("$project_dir/TROUBLESHOOTING.md") : '';
    my ($para) = $ts =~ /^(\*\*Crossfade per player:\*\*[^\n]*)$/m;
    ok(defined $para && $para =~ /SpotOn switches LMS's own player transition \(crossfade, fade-in, fade-out\) off for Soloist titles/,
        'ST-7: the "Crossfade per player" paragraph says SpotOn switches every LMS player transition off for Soloist titles');
    # 97.1-14 WR-11: with the app's Crossfade off, Soloist's own change between albums measured about half a second
    # of silence (rig lt0, 5/5); no text may promise gapless for that case.
    ok(defined $para && $para =~ /about half a second/ && $para !~ /off: gapless/,
        'ST-7 (WR-11): the paragraph names the short pause with Crossfade off and does not promise gapless');
    # 97.3-03 (D-01 item 3): documented limit - a paused session from earlier on the account can make the first
    # title changes of a new Browse session play without crossfade; no test may let that sentence vanish.
    ok(defined $para && $para =~ /paused session from earlier/ && $para =~ /without crossfade/ && $para =~ /later changes crossfade again/,
        'ST-7 (97.3-03 item 3): the paragraph names the missing crossfade after a paused session from earlier and that later changes crossfade again');
    my ($tsrc) = $handler =~ /((?:^#[^\n]*\n)+)sub transitionType \{/m;
    ok(defined $tsrc && $tsrc !~ /plays gapless when the app setting is off/ && $tsrc !~ /turn a gapless change into a fade/,
        'ST-7 (WR-11): the comment above transitionType does not promise gapless with the app Crossfade off');
}

# ---- TT-17 (IN-01): package of the two subs, anchored fallback ----
{
    for my $name (qw(transitionType _inConnectMode _soloistBackend)) {
        my $pkg = 'none';
        pos($handler) = 0;    # 96.4 RR1-IN-01: a /g match in scalar context resumes at pos(); without the reset the second sub is missed when it stands before the first
        if ($handler =~ /^sub \Q$name\E \{$/mg) {
            my $before = substr($handler, 0, $-[0]);
            my @p = $before =~ /^package\s+([\w:]+)\s*;/mg;
            $pkg = $p[-1] // 'none';
        }
        is($pkg, 'Plugins::SpotOn::ProtocolHandler', "TT-17: sub $name stands in package Plugins::SpotOn::ProtocolHandler");
    }
    my $r = tt(song($CONNECT, 'http://h/?u=spoton://track:abc'), 1);
    ok(defined $r && $r eq '0', 'TT-17: live Connect entry with streamUrl http://h/?u=spoton://track:abc -> 0 (fallback anchored)');
}

# ---- TT-11: no Slim:: module was loaded (checked last) ----
{
    my @slim = grep { m{^Slim/} } sort keys %INC;
    is(scalar(@slim), 0, 'TT-11: no key of %INC starts with Slim/ (stubs do not rely on the LMS tree)')
        or diag("loaded: @slim");
}

done_testing();
