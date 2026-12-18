#!/usr/bin/perl
use strict;
use warnings;
use utf8;
no warnings 'once';
use Test::More;
use File::Basename qw(dirname);
use Cwd qw(abs_path);
use POSIX ();

# 97.1.1-01: Plugins::SpotOn::ChristmasGreeting, the Christmas greeting of 4.1.1
# (D-02 to D-05). A SpotOn title start inside 20-26 December shows a short
# player message: Christmas titles always, any other title about every fifth
# time. Titles, artwork and metadata are never written (D-02).
#
# The cells run the real module against doubles: the only LMS module it loads
# at compile time is Slim::Utils::Log, defined right here; every other LMS call
# sits behind a package seam the cells replace. The file reads nothing from an
# LMS tree of the host, so CI (without /usr/share/perl5/Slim) sees the same.

binmode(Test::More->builder->$_, ':encoding(UTF-8)') for qw(output failure_output todo_output);

my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));   # t/<group>/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

our (@LOG, $INFO_OFF);

BEGIN {
    package Slim::Utils::Log;
    sub logger   { return bless {}, 'Slim::Utils::Log' }
    sub info     { shift; push @main::LOG, [ 'info',  join('', @_) ]; return }
    sub warn     { shift; push @main::LOG, [ 'warn',  join('', @_) ]; return }
    sub error    { shift; push @main::LOG, [ 'error', join('', @_) ]; return }
    sub debug    { shift; push @main::LOG, [ 'debug', join('', @_) ]; return }
    sub is_info  { return $main::INFO_OFF ? 0 : 1 }
    sub is_debug { return 0 }
    sub import {
        my $caller = caller;
        no strict 'refs';
        *{"${caller}::logger"} = \&logger;
    }
    $INC{'Slim/Utils/Log.pm'} = __FILE__;
}

unshift @INC, $project_dir;

my $have = eval { require Plugins::SpotOn::ChristmasGreeting; 1 };
ok($have, 'require Plugins::SpotOn::ChristmasGreeting;') or diag($@);
our $DEFAULT_RAND = $Plugins::SpotOn::ChristmasGreeting::RAND;    # BH-13 runs the production draw

# --- doubles -----------------------------------------------------------------

{
    package FakeTrack;
    sub new   { my ($c, %a) = @_; return bless { calls => [], %a }, $c }
    sub url   { my $s = shift; push @{ $s->{calls} }, [ 'url', @_ ] if @_; return $s->{url} }
    sub title { my $s = shift; push @{ $s->{calls} }, [ 'title', @_ ] if @_; return $s->{title} }
    sub setAttributes { my $s = shift; push @{ $s->{calls} }, [ 'setAttributes', @_ ]; return }
}
{
    package FakeSong;
    sub new   { my ($c, %a) = @_; return bless { calls => [], %a }, $c }
    sub track { my $s = shift; push @{ $s->{calls} }, [ 'track', @_ ] if @_; return $s->{track} }
    sub title { my $s = shift; push @{ $s->{calls} }, [ 'title', @_ ] if @_; return $s->{title} }
    sub duration   { my $s = shift; push @{ $s->{calls} }, [ 'duration', @_ ] if @_; return $s->{duration} }
    sub pluginData { my $s = shift; push @{ $s->{calls} }, [ 'pluginData', @_ ] if @_ > 1; return }
}
{
    package FakeClient;
    sub new  { my ($c, %a) = @_; return bless { id => 'aa:bb:cc:dd:ee:01', %a }, $c }
    sub id   { return $_[0]{id} }
    sub master { return $_[0]{master} || $_[0] }
    sub playingSong {
        my $s = shift;
        die $s->{song_dies} if $s->{song_dies};
        return ($s->{master} || $s)->{song};
    }
    sub syncGroupActiveMembers { my $s = shift; return @{ $s->{members} || [$s] } }
    sub isStopped { return $_[0]{stopped} ? 1 : 0 }
    sub isPaused  { return $_[0]{paused} ? 1 : 0 }
    sub pluginData { my ($s, $k) = @_; return ($s->{pd} || {})->{$k} }    # getter only (Connect.pm's eventTrackUri)
}
{
    package FakeRequest;
    sub new    { my ($c, $client, @cmd) = @_; return bless { client => $client, cmd => [@cmd] }, $c }
    sub client { return $_[0]{client} }
    sub getRequest { return $_[0]{cmd}[ $_[1] ] }
    sub getRequestString { return join(' ', @{ $_[0]{cmd} }) }
}

# --- seams --------------------------------------------------------------------

our ($NOW, $PREF, $DRAW, @DRAWS, @SHOWS, @TIMERS, @RTIMERS, @STRINGS, $MATERIAL_ON, %TITLE_DIES);
my $REPEAT_CODE = \&Plugins::SpotOn::ChristmasGreeting::_repeat;    # D-10: repeat timers are kept apart from @TIMERS

sub local_epoch {    # local wall time, like the module reads it through localtime
    my ($y, $m, $d, $H, $M, $S) = @_;
    return POSIX::mktime($S // 0, $M // 0, $H // 0, $d, $m - 1, $y - 1900, 0, 0, -1);
}

my %STR = (PLUGIN_SPOTON_XMAS_GREETING => 'Merry Christmas from SpotOn!');

sub install_seams {
    no strict 'refs';
    my $p = 'Plugins::SpotOn::ChristmasGreeting::';
    ${"${p}NOW"}         = sub { return $NOW };
    ${"${p}RAND"}        = sub { push @DRAWS, 1; die "draw seam called\n" unless defined $DRAW; return $DRAW };
    ${"${p}SET_TIMER"}   = sub {
        my ($obj, $when, $code, @args) = @_;
        push @{ $code == $REPEAT_CODE ? \@RTIMERS : \@TIMERS }, { obj => $obj, when => $when, code => $code, args => [@args] };
        return;
    };
    ${"${p}KILL_TIMERS"} = sub {
        my ($obj, $code) = @_;
        @TIMERS  = grep { !($_->{obj} == $obj && $_->{code} == $code) } @TIMERS;
        @RTIMERS = grep { !($_->{obj} == $obj && $_->{code} == $code) } @RTIMERS;
        return;
    };
    ${"${p}PREF_ON"}     = sub { return !defined $PREF || $PREF ? 1 : 0 };
    ${"${p}STRING"}      = sub { my ($client, $token) = @_; push @STRINGS, [ $client->id, $token ]; return $STR{$token} // $token };
    ${"${p}TITLE_OF"}    = sub { my ($client, $song) = @_; return $song->{title} };
    ${"${p}SHOW"}        = sub { my ($client, $text, $opts) = @_; push @SHOWS, { id => $client->id, text => $text, opts => $opts }; return };
    ${"${p}MATERIAL"}    = sub { return $MATERIAL_ON ? 1 : 0 };
}

sub reset_world {
    @LOG = (); @SHOWS = (); @TIMERS = (); @RTIMERS = (); @STRINGS = (); @DRAWS = ();
    $NOW  = local_epoch(2026, 12, 20, 12, 0, 0);
    $PREF = 1; $DRAW = undef; $MATERIAL_ON = 0;
    $INFO_OFF = 0;
    eval { Plugins::SpotOn::ChristmasGreeting::shutdown(); 1 };
    @LOG = ();
    install_seams();
}

sub fire_all {    # fire every armed timer once, in arming order; re-armed ones wait for the next call
    my @due = @TIMERS;
    @TIMERS = ();
    for my $t (@due) { eval { $t->{code}->($t->{obj}, @{ $t->{args} }); 1 } or push @LOG, [ 'died', "$@" ] }
    return scalar @due;
}

sub fire_repeat {    # D-10: fire every armed repeat timer once, after moving the clock to its time
    my @due = @RTIMERS;
    @RTIMERS = ();
    for my $t (@due) {
        $NOW = $t->{when} if $t->{when} > $NOW;
        eval { $t->{code}->($t->{obj}, @{ $t->{args} }); 1 } or push @LOG, [ 'died', "$@" ];
    }
    return scalar @due;
}

sub new_song {
    my ($url, $title) = @_;
    return FakeSong->new(track => FakeTrack->new(url => $url, title => $title), title => $title);
}

sub on_new_song  { my $c = shift; my $r = eval { Plugins::SpotOn::ChristmasGreeting::onNewSong(FakeRequest->new($c, 'playlist', 'newsong')); 1 }; push @LOG, [ 'died', "$@" ] unless $r; return }
sub on_new_meta  { my $c = shift; my $r = eval { Plugins::SpotOn::ChristmasGreeting::onNewMetadata(FakeRequest->new($c, 'newmetadata')); 1 }; push @LOG, [ 'died', "$@" ] unless $r; return }

sub infos { return map { $_->[1] } grep { $_->[0] eq 'info' } @LOG }
sub warns { return map { $_->[1] } grep { $_->[0] eq 'warn' } @LOG }
sub dies  { return map { $_->[1] } grep { $_->[0] eq 'died' } @LOG }

my $MAC = 'aa:bb:cc:dd:ee:01';

# ============================================================================
# TR: the tracer - one keyword title on 20 December reaches the show seam
# ============================================================================

# TR-01 / TR-02: newsong, spoton://track:, "Last Christmas"
{
    reset_world();
    my $c = FakeClient->new(song => new_song('spoton://track:x', 'Last Christmas'));
    on_new_song($c);
    my $armed = scalar @TIMERS;
    fire_all();
    ok($armed == 1 && @SHOWS == 1 && !dies()
        && ($SHOWS[0]{text}[0] // '') eq 'Merry Christmas from SpotOn!'
        && ($SHOWS[0]{opts}{type} // '') eq 'info' && ($SHOWS[0]{opts}{line} // 0) == 1 && ($SHOWS[0]{opts}{duration} // 0) == 5
        && !@DRAWS,
        '97.1.1 TR-01 newsong on a keyword title on 20 December arms one timer and shows the greeting once, without a draw')
        or diag(explain({ armed => $armed, shows => \@SHOWS, log => \@LOG, draws => scalar @DRAWS }));

    my @i = infos();
    is_deeply(\@i, [ qq{Christmas greeting: shown reason=keyword date=2026-12-20 pref=1 keyword=1 draw=- members=1 material=0 reached=1 title="Last Christmas" ($MAC)} ],
        '97.1.1 TR-02 one INFO line in the decision shape');
}

# TR-03 / TR-05: the wiring in Plugin.pm
my $plugin_src = do {
    open(my $fh, '<:encoding(UTF-8)', "$project_dir/Plugins/SpotOn/Plugin.pm") or die "Plugin.pm: $!";
    local $/; my $t = <$fh>; close($fh);
    join("\n", grep { !/^\s*#/ } split /\n/, $t);
};
sub sub_body {
    my ($name) = @_;
    my ($b) = $plugin_src =~ /^sub \Q$name\E \{\n(.*?)^\}/ms;
    return $b // '';
}
{
    my $init = sub_body('initPlugin');
    my $shut = sub_body('shutdownPlugin');
    my ($prefs_init) = $init =~ /\$prefs->init\(\{(.*?)\}\);/s;
    ok(index($init, q{Slim::Control::Request::subscribe(\&Plugins::SpotOn::ChristmasGreeting::onNewSong, [['playlist'], ['newsong']]);}) >= 0
        && index($shut, q{Slim::Control::Request::unsubscribe(\&Plugins::SpotOn::ChristmasGreeting::onNewSong);}) >= 0
        && $shut =~ /Plugins::SpotOn::ChristmasGreeting::shutdown\(\)/
        && ($prefs_init // '') =~ /^\s*christmasGreeting\s*=>\s*1\s*,/m,
        '97.1.1 TR-03 Plugin.pm subscribes onNewSong in initPlugin, unsubscribes it and calls shutdown in shutdownPlugin, christmasGreeting defaults to 1');
    ok(index($init, q{Slim::Control::Request::subscribe(\&Plugins::SpotOn::ChristmasGreeting::onNewMetadata, [['newmetadata']]);}) >= 0
        && index($shut, q{Slim::Control::Request::unsubscribe(\&Plugins::SpotOn::ChristmasGreeting::onNewMetadata);}) >= 0,
        '97.1.1 TR-05 Plugin.pm subscribes onNewMetadata to newmetadata in initPlugin and unsubscribes it in shutdownPlugin');
}

# TR-07 (97.1.1-02 review WR-05): the cosmetic module is loaded at run time; a load failure must not take the plugin down
{
    my $init = sub_body('initPlugin');
    my $shut = sub_body('shutdownPlugin');
    my $load = q~if (eval { require Plugins::SpotOn::ChristmasGreeting; 1 }) {~;
    my ($then, $else) = $init =~ /\Q$load\E\n(.*?)^\s*\}\s*else \{\n(.*?)^\s*\}\n/ms;
    my $guard = q~if ($INC{'Plugins/SpotOn/ChristmasGreeting.pm'}) {~;
    my @guarded = $shut =~ /\Q$guard\E\n(.*?)^\s*\}\n/msg;
    my $g = join("\n", @guarded);
    ok($plugin_src !~ /^\s*use\s+Plugins::SpotOn::ChristmasGreeting\b/m
        && defined $then && index($then, q{Slim::Control::Request::subscribe(\&Plugins::SpotOn::ChristmasGreeting::onNewSong, [['playlist'], ['newsong']]);}) >= 0
        && index($then, q{Slim::Control::Request::subscribe(\&Plugins::SpotOn::ChristmasGreeting::onNewMetadata, [['newmetadata']]);}) >= 0
        && ($else // '') =~ /\$log->warn\('Christmas greeting: failed stage=load error=' \. /
        && (() = $init =~ /ChristmasGreeting::on/g) == 2
        && index($g, q{Slim::Control::Request::unsubscribe(\&Plugins::SpotOn::ChristmasGreeting::onNewSong);}) >= 0
        && index($g, q{Slim::Control::Request::unsubscribe(\&Plugins::SpotOn::ChristmasGreeting::onNewMetadata);}) >= 0
        && $g =~ /Plugins::SpotOn::ChristmasGreeting::shutdown\(\)/
        && (() = $shut =~ /ChristmasGreeting::/g) == (() = $g =~ /ChristmasGreeting::/g),
        '97.1.1 TR-07 Plugin.pm requires ChristmasGreeting in initPlugin inside eval, subscribes only on success, warns stage=load otherwise; shutdownPlugin touches it only when loaded')
        or diag(explain({ then => $then, else => $else, guarded => \@guarded }));
}

# TR-04: the greeting string
my %langs_of;
{
    open(my $fh, '<:encoding(UTF-8)', "$project_dir/Plugins/SpotOn/strings.txt") or die "strings.txt: $!";
    my $cur;
    while (my $line = <$fh>) {
        chomp $line;
        if ($line =~ /^(PLUGIN_SPOTON\w*)\s*$/) { $cur = $1; next; }
        $langs_of{$cur}{$1} = $2 if defined $cur && $line =~ /^\t([A-Z]{2})\t(.+)$/;
    }
    close($fh);
    my @langs = qw(CS DA DE EN ES FR IT NL NO PL SV);
    my @have  = grep { defined $langs_of{PLUGIN_SPOTON_XMAS_GREETING}{$_} && length $langs_of{PLUGIN_SPOTON_XMAS_GREETING}{$_} } @langs;
    ok(@have == 11 && scalar(keys %{ $langs_of{PLUGIN_SPOTON_XMAS_GREETING} || {} }) == 11
        && ($langs_of{PLUGIN_SPOTON_XMAS_GREETING}{EN} // '') eq 'Merry Christmas from SpotOn!',
        '97.1.1 TR-04 PLUGIN_SPOTON_XMAS_GREETING exists in the eleven languages, EN "Merry Christmas from SpotOn!"');
}

# TR-06: newmetadata on a Connect song reaches the same decision
{
    reset_world();
    my $c = FakeClient->new(song => new_song("spoton://connect-$MAC", 'Last Christmas'));
    on_new_meta($c);
    my $armed = scalar @TIMERS;
    my $keyed = $armed == 1 && $TIMERS[0]{obj} == $c ? 1 : 0;
    fire_all();
    my @i = infos();
    ok($armed == 1 && $keyed && @SHOWS == 1 && !dies() && @i == 1 && $i[0] =~ /^Christmas greeting: shown reason=keyword /,
        '97.1.1 TR-06 newmetadata on a Connect song arms one timer on the master and shows once with reason=keyword')
        or diag(explain({ armed => $armed, shows => \@SHOWS, log => \@LOG }));
}

# ============================================================================
# BH: the decision behavior (D-02 to D-05)
# ============================================================================

sub decide_one {    # one title start on a fresh single player, fired to the end (retries included)
    my (%a) = @_;
    my $c = $a{client} || FakeClient->new(song => new_song($a{url} // 'spoton://track:x', $a{title} // 'Last Christmas'));
    on_new_song($c);
    fire_all() for 1 .. 4;
    return $c;
}

# --- window (D-05, server local date) ---------------------------------------
{
    my @cases = (
        [ 'BH-01 2026-12-19 23:59:59 is outside',   [ 2026, 12, 19, 23, 59, 59 ], 'skipped reason=window' ],
        [ 'BH-02 2026-12-20 00:00:00 is inside',    [ 2026, 12, 20, 0, 0, 0 ],    'shown reason=keyword' ],
        [ 'BH-03 2026-12-26 23:59:59 is inside',    [ 2026, 12, 26, 23, 59, 59 ], 'shown reason=keyword' ],
        [ 'BH-04 2026-12-27 00:00:00 is outside',   [ 2026, 12, 27, 0, 0, 0 ],    'skipped reason=window' ],
        [ 'BH-05 2026-11-22 is outside (month)',    [ 2026, 11, 22, 12, 0, 0 ],   'skipped reason=window' ],
        [ 'BH-06 2027-01-22 is outside (month)',    [ 2027, 1, 22, 12, 0, 0 ],    'skipped reason=window' ],
    );
    for my $case (@cases) {
        my ($name, $t, $want) = @$case;
        reset_world();
        $NOW = local_epoch(@$t);
        decide_one(title => 'Last Christmas');
        my @i = infos();
        my $shows = $want =~ /^shown/ ? 1 : 0;
        ok(@i == 1 && index($i[0], "Christmas greeting: $want ") == 0 && @SHOWS == $shows && !@DRAWS && !dies(),
            "97.1.1 $name: $want") or diag(explain(\@LOG));
    }
}

# --- pref (D-05) ---------------------------------------------------------------
{
    reset_world();
    $PREF = 0; $DRAW = 0.01;
    decide_one(title => 'Last Christmas');
    my @i = infos();
    ok(@i == 1 && $i[0] =~ /^Christmas greeting: skipped reason=pref_off date=2026-12-20 pref=0 keyword=1 draw=- / && !@SHOWS && !@DRAWS,
        '97.1.1 BH-07 pref off: skipped reason=pref_off, no show, no draw') or diag(explain(\@LOG));

    reset_world();
    $PREF = undef;
    decide_one(title => 'Last Christmas');
    @i = infos();
    ok(@i == 1 && $i[0] =~ /^Christmas greeting: shown reason=keyword .* pref=1 / && @SHOWS == 1,
        '97.1.1 BH-08 pref undef counts as on') or diag(explain(\@LOG));
}

# --- rate (D-03) ---------------------------------------------------------------
{
    my @cases = (
        [ 'BH-09 draw 0.19 shows', 0.19, qr/^Christmas greeting: shown reason=random .* keyword=0 draw=0\.190 /, 1 ],
        [ 'BH-10 draw 0.2 skips',  0.2,  qr/^Christmas greeting: skipped reason=draw .* keyword=0 draw=0\.200 /, 0 ],
        [ 'BH-11 draw 0.5 skips',  0.5,  qr/^Christmas greeting: skipped reason=draw .* keyword=0 draw=0\.500 /, 0 ],
    );
    for my $case (@cases) {
        my ($name, $draw, $re, $shows) = @$case;
        reset_world();
        $DRAW = $draw;
        decide_one(title => 'Mr. Brightside');
        my @i = infos();
        ok(@i == 1 && $i[0] =~ $re && @SHOWS == $shows && @DRAWS == 1, "97.1.1 $name") or diag(explain(\@LOG));
    }

    reset_world();
    $DRAW = 0.01;
    decide_one(title => 'Jingle Bells');
    ok(!@DRAWS && @SHOWS == 1 && (infos())[0] =~ /reason=keyword .* draw=- /,
        '97.1.1 BH-12 a keyword title never calls the draw seam') or diag(explain(\@LOG));

    reset_world();
    {
        no strict 'refs';
        ${'Plugins::SpotOn::ChristmasGreeting::RAND'} = $main::DEFAULT_RAND;
    }
    srand(9711);
    my $shown = 0;
    for (1 .. 5000) {
        @SHOWS = ();
        decide_one(title => 'Mr. Brightside');
        $shown++ if @SHOWS;
        @LOG = ();
    }
    my $pct = 100 * $shown / 5000;
    ok($pct >= 18 && $pct <= 22, "97.1.1 BH-13 srand(9711): 5000 ordinary title starts show between 18 and 22 percent (got $pct)");
}

# --- repeat (one decision per title start) ------------------------------------
{
    reset_world();
    my $c = decide_one(title => 'Last Christmas');
    on_new_song($c); fire_all() for 1 .. 3;
    my @i = infos();
    ok(@SHOWS == 1 && @i == 2 && $i[1] =~ /^Christmas greeting: skipped reason=repeat .* title="Last Christmas" /,
        '97.1.1 BH-14 a second newsong for the same song and title (a seek) gives skipped reason=repeat, no second show') or diag(explain(\@LOG));

    reset_world();
    $DRAW = 0.5;
    $c = decide_one(title => 'Mr. Brightside');
    $DRAW = 0.01;
    on_new_song($c); fire_all() for 1 .. 3;
    ok(@DRAWS == 1 && !@SHOWS && (infos())[1] =~ /reason=repeat/,
        '97.1.1 BH-15 a repeat never draws again (a seek does not re-roll)') or diag(explain(\@LOG));

    # 97.1.1-02 review IN-09: the resume paths that reach the module keep the Song: newmetadata of a Connect title and a
    # newsong of the same Song (an LMS pause/resume itself sends neither and is covered by the rig run R2)
    reset_world();
    $DRAW = 0.5;
    $c = decide_one(title => 'Mr. Brightside', url => "spoton://connect-$MAC");
    my $armed = scalar @TIMERS;
    on_new_meta($c); fire_all() for 1 .. 3;
    on_new_song($c); fire_all() for 1 .. 3;
    my @r16 = infos();
    ok($armed == 0 && @DRAWS == 1 && !@SHOWS && @r16 == 3 && $r16[0] =~ /reason=draw/ && $r16[1] =~ /reason=repeat/ && $r16[2] =~ /reason=repeat/,
        '97.1.1 BH-16 a resume on the same Song (newmetadata or newsong of the same Song and title) is a repeat: no timer left armed, no second draw, no show')
        or diag(explain(\@LOG));

    reset_world();
    $c = decide_one(title => 'Last Christmas');
    $c->{song} = new_song('spoton://track:x', 'Last Christmas');
    on_new_song($c); fire_all() for 1 .. 3;
    ok(@SHOWS == 2 && (infos())[1] =~ /^Christmas greeting: shown reason=keyword/,
        '97.1.1 BH-17 a new song object with the same title decides again') or diag(explain(\@LOG));

    reset_world();
    $c = decide_one(title => 'Last Christmas', url => "spoton://connect-$MAC");
    $c->{song}{title} = 'Jingle Bells';
    on_new_song($c); fire_all() for 1 .. 3;
    ok(@SHOWS == 2 && (infos())[1] =~ /^Christmas greeting: shown reason=keyword .* title="Jingle Bells"/,
        '97.1.1 BH-18 the same song object with a changed title (a Connect stream) decides again') or diag(explain(\@LOG));

    reset_world();
    $c = decide_one(title => 'Last Christmas');
    delete $c->{song};    # the last strong ref: the weak ref of the module turns undef
    $c->{song} = new_song('spoton://track:x', 'Last Christmas');
    on_new_song($c); fire_all() for 1 .. 3;
    ok(@SHOWS == 2, '97.1.1 BH-19 a freed song (weak ref undef) decides again') or diag(explain(\@LOG));
}

# --- sync groups -----------------------------------------------------------------
{
    reset_world();
    my $m  = FakeClient->new(song => new_song('spoton://track:x', 'Last Christmas'));
    my $s1 = FakeClient->new(id => 'aa:bb:cc:dd:ee:02', master => $m);
    my $s2 = FakeClient->new(id => 'aa:bb:cc:dd:ee:03', master => $m);
    $m->{members} = [ $m, $s1, $s2 ];
    on_new_song($_) for $m, $s1, $s2;
    my $armed = scalar @TIMERS;
    fire_all() for 1 .. 3;
    my @i = infos();
    ok($armed == 1 && @i == 1 && $i[0] =~ / members=3 / && $i[0] =~ /\($MAC\)$/
        && join(',', map { $_->{id} } @SHOWS) eq 'aa:bb:cc:dd:ee:01,aa:bb:cc:dd:ee:02,aa:bb:cc:dd:ee:03',
        '97.1.1 BH-20 a sync group gives one decision (members=3) and one show per active member') or diag(explain({ log => \@LOG, shows => \@SHOWS }));

    reset_world();
    on_new_song($s1);
    ok(@TIMERS == 1 && $TIMERS[0]{obj} == $m, '97.1.1 BH-21 a newsong with a slave as client is keyed on the master');
}

# --- timers ------------------------------------------------------------------------
{
    reset_world();
    my $c = FakeClient->new(song => new_song('spoton://track:x', 'Last Christmas'));
    on_new_song($c);
    on_new_song($c);
    my $armed = scalar @TIMERS;
    fire_all() for 1 .. 3;
    ok($armed == 1 && @SHOWS == 1 && scalar(infos()) == 1,
        '97.1.1 BH-22 a second newsong before the timer fires kills the pending timer and arms one new one');

    reset_world();
    my $d = FakeClient->new(id => 'aa:bb:cc:dd:ee:09', song => new_song('spoton://track:y', 'Last Christmas'));
    $c = decide_one(title => 'Last Christmas');
    on_new_song($d);
    my $before = scalar @TIMERS;
    Plugins::SpotOn::ChristmasGreeting::shutdown();
    my $after = scalar @TIMERS;
    on_new_song($c); fire_all() for 1 .. 3;
    ok($before == 1 && $after == 0 && @SHOWS == 2 && (infos())[-1] =~ /reason=keyword/,
        '97.1.1 BH-23 shutdown kills every armed timer and clears the state') or diag(explain({ before => $before, after => $after, log => \@LOG }));
}

# --- title retry -------------------------------------------------------------------
{
    reset_world();
    $DRAW = 0.5;
    my $c = FakeClient->new(song => new_song('spoton://track:x', ''));
    on_new_song($c);
    my @when;
    for (1 .. 4) { push @when, map { $_->{when} - $NOW } @TIMERS; fire_all() }
    my @i = infos();
    ok("@when" eq '2 3 3' && @i == 1 && $i[0] =~ /^Christmas greeting: skipped reason=draw .* keyword=0 .* title="" /,
        '97.1.1 BH-24 an empty title is looked at again twice after RETRY_S, then decided with title=""') or diag(explain({ when => \@when, log => \@LOG }));

    reset_world();
    $c = FakeClient->new(song => new_song('spoton://track:x', 'Loading...'));
    on_new_song($c);
    fire_all();
    $c->{song}{title} = 'Feliz Navidad';
    fire_all() for 1 .. 3;
    @i = infos();
    ok(@i == 1 && $i[0] =~ /^Christmas greeting: shown reason=keyword .* title="Feliz Navidad" / && @SHOWS == 1,
        '97.1.1 BH-25 the interim title Loading... is looked at again and the known title decides') or diag(explain(\@LOG));

    reset_world();
    $DRAW = 0.5;
    $c = FakeClient->new(song => new_song('spoton://track:x', 'Loading...'));
    on_new_song($c);
    fire_all() for 1 .. 4;
    @i = infos();
    ok(@i == 1 && $i[0] =~ /title="" / && @DRAWS == 1, '97.1.1 BH-26 Loading... after the retries counts as an unknown title') or diag(explain(\@LOG));
}

# --- url -------------------------------------------------------------------------------
{
    for my $case ([ 'BH-27', 'file:///music/last-christmas.flac' ], [ 'BH-28', 'http://radio.example/stream' ]) {
        reset_world();
        my $c = FakeClient->new(song => new_song($case->[1], 'Last Christmas'));
        on_new_song($c);
        my $armed = scalar @TIMERS;
        fire_all() for 1 .. 3;
        ok($armed == 0 && !@SHOWS && !infos() && !warns(), "97.1.1 $case->[0] a $case->[1] song arms no timer, shows nothing, logs nothing");
    }

    reset_world();
    decide_one(url => "spoton://connect-$MAC", title => 'Last Christmas');
    ok(@SHOWS == 1 && (infos())[0] =~ /^Christmas greeting: shown reason=keyword/, '97.1.1 BH-29 a spoton://connect- song decides like spoton://track:');

    reset_world();
    my $c = FakeClient->new(song => new_song('spoton://track:x', 'Last Christmas'));
    on_new_song($c);
    $c->{song} = new_song('file:///music/x.flac', 'Last Christmas');
    fire_all() for 1 .. 3;
    ok(!@SHOWS && !infos(), '97.1.1 BH-30 a timer that finds a non-SpotOn song at firing time decides nothing');
}

# --- never dies --------------------------------------------------------------------------
{
    my $n = 31;
    for my $entry ([ 'onNewSong', \&on_new_song, 'spoton://track:x' ], [ 'onNewMetadata', \&on_new_meta, "spoton://connect-$MAC" ]) {
        my ($ep, $call, $url) = @$entry;
        for my $seam (qw(TITLE_OF SHOW STRING SET_TIMER PREF_ON NOW)) {
            reset_world();
            {
                no strict 'refs';
                ${"Plugins::SpotOn::ChristmasGreeting::$seam"} = sub { die "$seam boom\n" };
            }
            my $c = FakeClient->new(song => new_song($url, 'Last Christmas'));
            my $lived = eval { $call->($c); fire_all() for 1 .. 3; 1 };
            my @w = warns();
            my $stage = $seam =~ /^(?:SET_TIMER|NOW)$/ ? $ep : $seam =~ /^(?:SHOW|STRING)$/ ? 'show' : 'fire';
            ok($lived && !dies() && @w == 1 && $w[0] =~ /^Christmas greeting: failed stage=\Q$stage\E error=\Q$seam\E boom \(\Q$MAC\E\)$/,
                sprintf('97.1.1 BH-%02d %s with %s dying: no exception, one WARN failed stage=%s', $n++, $ep, $seam, $stage))
                or diag(explain(\@LOG));
        }
        reset_world();
        my $lived = eval { $call->(undef); fire_all(); 1 };
        ok($lived && !dies() && !warns() && !@TIMERS, sprintf('97.1.1 BH-%02d %s with a request without client: no exception, nothing armed', $n++, $ep))
            or diag(explain(\@LOG));
    }
}

# --- no alteration (D-02) and the texts (D-04) ------------------------------------------
{
    reset_world();
    $MATERIAL_ON = 1;
    my $song = new_song('spoton://track:x', 'Last Christmas');
    my $m  = FakeClient->new(song => $song);
    my $s1 = FakeClient->new(id => 'aa:bb:cc:dd:ee:02', master => $m);
    $m->{members} = [ $m, $s1 ];
    on_new_song($m); fire_all() for 1 .. 3;
    my @set = (@{ $song->{calls} }, @{ $song->{track}{calls} });
    ok(@SHOWS == 2 && !@set, '97.1.1 BH-45 a shown decision writes nothing: no setter call on song or track') or diag(explain(\@set));

    my $greet = 'Merry Christmas from SpotOn!';
    ok(!(grep { !(@{ $_->{text} } == 1 && $_->{text}[0] eq $greet) } @SHOWS),
        '97.1.1 BH-46 the show seam gets the plain greeting as the only text line');
    ok(!(grep { ($_->{opts}{material_text} // '') ne "$greet \x{1F384}" } @SHOWS)
        && !(grep { ($_->{opts}{material_seconds} // 0) != 5 } @SHOWS),
        '97.1.1 BH-47 material_text is the greeting, one space, U+1F384; material_seconds 5');
    ok(!(grep { join('', @{ $_->{text} }) =~ /[\x{1F000}-\x{10FFFF}]/ } @SHOWS),
        '97.1.1 BH-48 no character at or above U+1F000 in the display text');
    is_deeply(\@STRINGS, [ [ 'aa:bb:cc:dd:ee:01', 'PLUGIN_SPOTON_XMAS_GREETING' ], [ 'aa:bb:cc:dd:ee:02', 'PLUGIN_SPOTON_XMAS_GREETING' ] ],
        '97.1.1 BH-49 STRING is asked once per member, in that member\'s language');
    ok((infos())[0] =~ / members=2 material=1 reached=2 title=/, '97.1.1 BH-50 the INFO line names material=1 when Material is on, reached=2 of members=2');

    reset_world();
    my $c = FakeClient->new(song => new_song('spoton://track:x', 'Say "Christmas"'));
    on_new_song($c); fire_all() for 1 .. 3;
    ok((infos())[0] =~ /title="Say 'Christmas'" \(/, '97.1.1 BH-51 a double quote inside the title is written as a single quote');

    reset_world();
    my $s2 = FakeClient->new(id => 'aa:bb:cc:dd:ee:03', master => $m);
    $m->{members} = [ $m, $s1, $s2 ];
    $s1->{brief_dies} = 1;
    {
        no strict 'refs';
        my $orig = ${'Plugins::SpotOn::ChristmasGreeting::SHOW'};
        ${'Plugins::SpotOn::ChristmasGreeting::SHOW'} = sub { die "show boom\n" if $_[0]{brief_dies}; return $orig->(@_) };
    }
    $m->{song} = new_song('spoton://track:x', 'Last Christmas');
    on_new_song($m); fire_all() for 1 .. 3;
    ok(@SHOWS == 2 && scalar(warns()) == 1 && scalar(infos()) == 1,
        '97.1.1 BH-52 one member failing never blocks the others') or diag(explain({ log => \@LOG, shows => \@SHOWS }));
    ok((infos())[0] =~ / members=3 material=[-01] reached=2 title=/,
        '97.1.1 BH-52b re-review R2-IN-02: the shown line says reached=2 of members=3') or diag(explain(\@LOG));
}

# --- 97.1.1-02 review WR-01 / IN-04: a show that reached no member is no "shown" ---------
{
    my $m2  = FakeClient->new(song => new_song('spoton://track:x', 'Last Christmas'));
    my $sl2 = FakeClient->new(id => 'aa:bb:cc:dd:ee:02', master => $m2);
    $m2->{members} = [ $m2, $sl2 ];

    reset_world();
    {
        no strict 'refs';
        ${'Plugins::SpotOn::ChristmasGreeting::SHOW'} = sub { die "show boom\n" };
    }
    on_new_song($m2); fire_all() for 1 .. 3;
    my @i = infos();
    my @w = warns();
    ok(@i == 1 && $i[0] =~ /^Christmas greeting: failed reason=show date=2026-12-20 pref=1 keyword=1 draw=- members=2 / && !(grep { /: shown / } @i)
        && @w == 1 && $w[0] =~ /^Christmas greeting: failed stage=show error=show boom /,
        '97.1.1 BH-55 every member failing: the decision line says failed reason=show (members=2), never shown; one WARN')
        or diag(explain(\@LOG));

    reset_world();
    {
        no strict 'refs';
        ${'Plugins::SpotOn::ChristmasGreeting::SHOW'} = sub { return "display boom at X line 1.\n" };
    }
    my $c = FakeClient->new(song => new_song('spoton://track:x', 'Last Christmas'));
    on_new_song($c); fire_all() for 1 .. 3;
    @i = infos();
    @w = warns();
    ok(@i == 1 && $i[0] =~ /^Christmas greeting: failed reason=show / && @w == 1
        && $w[0] eq "Christmas greeting: failed stage=show error=display boom at X line 1. ($MAC)",
        '97.1.1 BH-56 an error text returned by the show seam (PlayerMessage does not die) counts as a failed show')
        or diag(explain(\@LOG));

    # BH-57: the entry of a failed show is not "shown": a late Christmas title within LATE_S is shown then
    reset_world();
    $DRAW = 0.1;
    my $fail = 1;
    {
        no strict 'refs';
        my $orig = ${'Plugins::SpotOn::ChristmasGreeting::SHOW'};
        ${'Plugins::SpotOn::ChristmasGreeting::SHOW'} = sub { die "show boom\n" if $fail; return $orig->(@_) };
    }
    $c = FakeClient->new(song => new_song("spoton://connect-$MAC", ''));
    on_new_meta($c); fire_all() for 1 .. 4;
    $fail = 0;
    $NOW += 10;
    $c->{song}{title} = 'Last Christmas';
    on_new_meta($c); fire_all() for 1 .. 3;
    @i = infos();
    ok(@i == 2 && $i[0] =~ /^Christmas greeting: failed reason=show .* draw=0\.100 / && $i[1] =~ /^Christmas greeting: shown reason=keyword / && @SHOWS == 1,
        '97.1.1 BH-57 after a failed show on an unknown title a late Christmas title is shown (the failed entry is not "shown")')
        or diag(explain(\@LOG));

    # BH-58 (IN-04): the same failure stage warns once per LMS run, the rest goes to debug; shutdown starts over
    reset_world();
    {
        no strict 'refs';
        ${'Plugins::SpotOn::ChristmasGreeting::SHOW'} = sub { die "show boom\n" };
    }
    for my $t ('Last Christmas', 'Jingle Bells', 'Feliz Navidad') {
        $c->{song} = new_song('spoton://track:x', $t);
        on_new_song($c); fire_all() for 1 .. 3;
    }
    my $w1 = scalar(warns());
    my $d1 = scalar(grep { $_->[0] eq 'debug' && $_->[1] =~ /^Christmas greeting: failed stage=show / } @LOG);
    Plugins::SpotOn::ChristmasGreeting::shutdown();
    $c->{song} = new_song('spoton://track:x', 'Last Christmas');
    on_new_song($c); fire_all() for 1 .. 3;
    ok($w1 == 1 && $d1 == 2 && scalar(warns()) == 2,
        '97.1.1 BH-58 a repeated failure of one stage warns once per LMS run, later ones at debug; shutdown resets it')
        or diag(explain({ warns => $w1, debugs => $d1, log => \@LOG }));
}

# --- 97.1.1-02 review WR-04 / IN-03: switch and window first, the master and play state at firing time ---------
{
    my $count_titles = sub {
        no strict 'refs';
        my $orig = ${'Plugins::SpotOn::ChristmasGreeting::TITLE_OF'};
        my $n = 0;
        ${'Plugins::SpotOn::ChristmasGreeting::TITLE_OF'} = sub { $n++; return $orig->(@_) };
        return \$n;
    };

    reset_world();
    $NOW = local_epoch(2026, 7, 14, 12, 0, 0);
    my $n = $count_titles->();
    my $c = FakeClient->new(song => new_song('spoton://track:x', ''));
    on_new_song($c);
    my $fired = 0;
    $fired += fire_all() for 1 .. 4;
    my @i = infos();
    ok($$n == 1 && $fired == 1 && @i == 1 && $i[0] =~ /^Christmas greeting: skipped reason=window date=2026-07-14 pref=1 keyword=0 draw=- / && !@DRAWS,
        '97.1.1 BH-59 outside the window a title start costs one timer and one title read: no retry, no draw')
        or diag(explain({ titles => $$n, fired => $fired, log => \@LOG }));

    reset_world();
    $PREF = 0;
    $n = $count_titles->();
    $c = FakeClient->new(song => new_song('spoton://track:x', ''));
    on_new_song($c);
    $fired = 0;
    $fired += fire_all() for 1 .. 4;
    @i = infos();
    ok($$n == 1 && $fired == 1 && @i == 1 && $i[0] =~ /^Christmas greeting: skipped reason=pref_off date=2026-12-20 pref=0 keyword=0 / && !@DRAWS,
        '97.1.1 BH-60 with the switch off a title start costs one timer and one title read: no retry, no draw')
        or diag(explain({ titles => $$n, fired => $fired, log => \@LOG }));

    # re-review R2-IN-01: at the default level (WARN) the line is not written, so the title is not read either
    for my $case ([ 'BH-59b outside the window', sub { $NOW = local_epoch(2026, 7, 14, 12, 0, 0) } ],
                  [ 'BH-60b with the switch off', sub { $PREF = 0 } ]) {
        reset_world();
        $case->[1]->();
        $INFO_OFF = 1;
        $n = $count_titles->();
        $c = FakeClient->new(song => new_song('spoton://track:x', 'Last Christmas'));
        on_new_song($c);
        $fired = 0;
        $fired += fire_all() for 1 .. 4;
        ok($$n == 0 && $fired == 1 && !@LOG && !@DRAWS && !@SHOWS,
            "97.1.1 $case->[0] below INFO a title start costs one timer and no title read")
            or diag(explain({ titles => $$n, fired => $fired, log => \@LOG }));
    }

    reset_world();
    $NOW = local_epoch(2026, 12, 19, 23, 59, 50);
    $c = FakeClient->new(song => new_song('spoton://track:x', 'Last Christmas'));
    on_new_song($c); fire_all() for 1 .. 3;
    $NOW = local_epoch(2026, 12, 20, 0, 0, 10);
    on_new_song($c); fire_all() for 1 .. 3;
    @i = infos();
    ok(@i == 2 && $i[0] =~ /skipped reason=window/ && $i[1] =~ /^Christmas greeting: shown reason=keyword / && @SHOWS == 1,
        '97.1.1 BH-61 a skip outside the window or switched off leaves no dedupe state: the same song in the window decides')
        or diag(explain(\@LOG));

    # IN-03: the player joined another group inside the delay - the decision is keyed on the new master
    reset_world();
    my $old = FakeClient->new(song => new_song('spoton://track:x', 'Last Christmas'));
    on_new_song($old);
    my $new = FakeClient->new(id => 'aa:bb:cc:dd:ee:05', song => new_song('spoton://track:y', 'Jingle Bells'));
    $new->{members} = [ $new, $old ];
    $old->{master} = $new;
    fire_all() for 1 .. 3;
    @i = infos();
    ok(@i == 1 && $i[0] =~ /title="Jingle Bells" \(aa:bb:cc:dd:ee:05\)$/ && $i[0] =~ / members=2 /,
        '97.1.1 BH-62 a timer whose player became a slave inside the delay decides for the new master and its group')
        or diag(explain(\@LOG));

    # IN-03: stopped or powered off inside the delay - no decision, no message
    reset_world();
    $c = FakeClient->new(song => new_song('spoton://track:x', 'Last Christmas'));
    on_new_song($c);
    $c->{stopped} = 1;
    fire_all() for 1 .. 3;
    ok(!infos() && !@SHOWS && !warns(), '97.1.1 BH-63 a player stopped inside the delay gets no decision and no message')
        or diag(explain(\@LOG));
}


# --- D-10 (user 2026-12-16): a title that got the greeting shows it again every 60 s while it keeps playing -------
{
    my $greet = 'Merry Christmas from SpotOn!';
    my $shown_line = sub { my ($re) = @_; return scalar(grep { $_ =~ $re } infos()) };

    reset_world();
    my $m  = FakeClient->new(song => new_song('spoton://track:x', 'Last Christmas'));
    my $sl = FakeClient->new(id => 'aa:bb:cc:dd:ee:02', master => $m);
    $m->{members} = [ $m, $sl ];
    my $t0 = $NOW;
    on_new_song($m); fire_all() for 1 .. 3;
    my $armed = @RTIMERS == 1 && $RTIMERS[0]{obj} == $m && $RTIMERS[0]{when} == $t0 + 60 ? 1 : 0;
    ok(@SHOWS == 2 && $armed, '97.1.1 RP-01 a shown keyword title arms one repeat timer 60 s after the decision, on the master')
        or diag(explain({ shows => scalar @SHOWS, rtimers => [ map { $_->{when} - $t0 } @RTIMERS ] }));
    @SHOWS = (); @LOG = ();
    fire_repeat();
    my $same = !(grep { join('', @{ $_->{text} }) ne $greet || ($_->{opts}{material_text} // '') ne "$greet \x{1F384}"
        || ($_->{opts}{duration} // 0) != 5 || ($_->{opts}{material_seconds} // 0) != 5 } @SHOWS);
    my @i = infos();
    ok(@SHOWS == 2 && $same && @i == 1
        && $i[0] =~ /^Christmas greeting: repeat shown n=1 date=2026-12-20 members=2 material=[01] reached=2 title="Last Christmas" \(aa:bb:cc:dd:ee:01\)$/
        && @RTIMERS == 1 && $RTIMERS[0]{when} == $t0 + 120,
        '97.1.1 RP-02 the repeat shows the same greeting on every member (~5 s), one repeat line, re-armed 60 s later')
        or diag(explain({ shows => \@SHOWS, log => \@LOG, rtimers => [ map { $_->{when} - $t0 } @RTIMERS ] }));
    @SHOWS = (); @LOG = ();
    fire_repeat();
    ok(@SHOWS == 2 && (infos())[0] =~ /repeat shown n=2 /, '97.1.1 RP-03 the second repeat 120 s after the decision counts n=2');
    ok(!$shown_line->(qr/^Christmas greeting: (?:shown|skipped|failed) /),
        '97.1.1 RP-04 a repeat writes no decision line (shown/skipped/failed counts stay the start decisions)');

    # a drawn title repeats too, without a second draw
    reset_world();
    $DRAW = 0.1;
    my $c = FakeClient->new(song => new_song('spoton://track:x', 'Mr. Brightside'));
    on_new_song($c); fire_all() for 1 .. 3;
    fire_repeat();
    ok(@SHOWS == 2 && @DRAWS == 1 && (infos())[1] =~ /repeat shown n=1 /,
        '97.1.1 RP-05 a title shown by the draw repeats too, the draw is not taken again')
        or diag(explain({ shows => scalar @SHOWS, draws => scalar @DRAWS, log => \@LOG }));

    # titles not selected get nothing
    reset_world();
    $DRAW = 0.5;
    $c = FakeClient->new(song => new_song('spoton://track:x', 'Mr. Brightside'));
    on_new_song($c); fire_all() for 1 .. 3;
    my $n_draw = scalar @RTIMERS;
    reset_world();
    $PREF = 0;
    $c = FakeClient->new(song => new_song('spoton://track:x', 'Last Christmas'));
    on_new_song($c); fire_all() for 1 .. 3;
    my $n_pref = scalar @RTIMERS;
    reset_world();
    $NOW = local_epoch(2026, 12, 19, 12, 0, 0);
    $c = FakeClient->new(song => new_song('spoton://track:x', 'Last Christmas'));
    on_new_song($c); fire_all() for 1 .. 3;
    my $n_win = scalar @RTIMERS;
    ok($n_draw == 0 && $n_pref == 0 && $n_win == 0 && !@SHOWS,
        '97.1.1 RP-06 a title skipped by the draw, switched off or outside the window arms no repeat')
        or diag(explain({ draw => $n_draw, pref => $n_pref, window => $n_win }));

    # a show that reached nobody arms no repeat
    reset_world();
    {
        no strict 'refs';
        ${'Plugins::SpotOn::ChristmasGreeting::SHOW'} = sub { return "no display\n" };
    }
    $c = FakeClient->new(song => new_song('spoton://track:x', 'Last Christmas'));
    on_new_song($c); fire_all() for 1 .. 3;
    ok(!@RTIMERS && (infos())[0] =~ /^Christmas greeting: failed reason=show /, '97.1.1 RP-07 a failed show arms no repeat');

    # stop reasons: title change, stop, switch off, window, group
    my $setup = sub {
        my ($url) = @_;
        reset_world();
        my $p = FakeClient->new(song => new_song($url // 'spoton://track:x', 'Last Christmas'));
        on_new_song($p); fire_all() for 1 .. 3;
        @SHOWS = (); @LOG = ();
        return $p;
    };
    my @stops = (
        [ 'RP-08 another song',              'title',    sub { $_[0]{song} = new_song('spoton://track:y', 'Last Christmas') } ],
        [ 'RP-09 a Connect title change on the same song', 'title', sub { $_[0]{song}{title} = 'Mr. Brightside' }, "spoton://connect-$MAC" ],
        [ 'RP-10 a stopped player',          'stopped',  sub { $_[0]{stopped} = 1 } ],
        [ 'RP-11 the switch turned off',     'pref_off', sub { $PREF = 0 } ],
        [ 'RP-12 the window ended',          'window',   sub { $NOW = local_epoch(2026, 12, 27, 0, 0, 30) } ],
        [ 'RP-13 the player joined another group', 'group', sub { $_[0]{master} = FakeClient->new(id => 'aa:bb:cc:dd:ee:09') } ],
    );
    for my $st (@stops) {
        my ($name, $reason, $change, $url) = @$st;
        my $p = $setup->($url);
        $change->($p);
        fire_repeat();
        @i = infos();
        ok(!@SHOWS && !@RTIMERS && !warns() && @i == 1 && $i[0] =~ /^Christmas greeting: repeat ended reason=$reason n=0 /,
            "97.1.1 $name ends the repeats: no message, nothing re-armed, one line reason=$reason")
            or diag(explain({ shows => scalar @SHOWS, rtimers => scalar @RTIMERS, log => \@LOG }));
    }

    # paused: no message, the cadence goes on, after resume the next tick shows
    $c = $setup->();
    $c->{paused} = 1;
    fire_repeat();
    my $held = !@SHOWS && @RTIMERS == 1 && (infos())[0] =~ /^Christmas greeting: repeat held reason=paused n=0 /;
    fire_repeat();
    $held &&= !@SHOWS && @RTIMERS == 1;
    $c->{paused} = 0;
    @LOG = ();
    fire_repeat();
    ok($held && @SHOWS == 1 && (infos())[0] =~ /repeat shown n=1 / && @RTIMERS == 1,
        '97.1.1 RP-14 while paused no repeat is shown and the timer stays; after the resume the next tick shows')
        or diag(explain({ held => $held, shows => scalar @SHOWS, log => \@LOG }));

    # seek / pause / resume: the newsong of the same song is a repeat decision, the repeat cadence is untouched
    $c = $setup->();
    my $when = $RTIMERS[0]{when};
    $NOW += 20;
    on_new_song($c); fire_all() for 1 .. 3;
    ok(!@SHOWS && @RTIMERS == 1 && $RTIMERS[0]{when} == $when && (infos())[0] =~ /skipped reason=repeat/,
        '97.1.1 RP-15 a seek, pause or resume newsong adds no start greeting and leaves the repeat timer as it was')
        or diag(explain({ shows => scalar @SHOWS, rtimers => [ map { $_->{when} } @RTIMERS ], log => \@LOG }));

    # one repeat timer per master: a new shown title replaces the old chain
    $c = $setup->();
    $c->{song} = new_song('spoton://track:y', 'Jingle Bells');
    $NOW += 10;
    on_new_song($c); fire_all() for 1 .. 3;
    ok(@RTIMERS == 1 && $RTIMERS[0]{when} == $NOW + 60, '97.1.1 RP-16 a new shown title replaces the repeat timer: one per master')
        or diag(explain([ map { $_->{when} - $NOW } @RTIMERS ]));
    $c->{song} = new_song('spoton://track:z', 'Mr. Brightside');
    $DRAW = 0.9;
    on_new_song($c); fire_all() for 1 .. 3;
    ok(!@RTIMERS, '97.1.1 RP-17 a new decision that is not shown kills the repeat timer');

    # shutdown (plugin shutdown and unsubscribe) kills the repeat timers
    $c = $setup->();
    Plugins::SpotOn::ChristmasGreeting::shutdown();
    ok(!@RTIMERS && !@TIMERS, '97.1.1 RP-18 shutdown kills the repeat timer');

    # never dies
    for my $seam (qw(SHOW TITLE_OF PREF_ON)) {
        $c = $setup->($seam eq 'TITLE_OF' ? "spoton://connect-$MAC" : undef);    # R3-IN-03: the title is read for Connect only
        {
            no strict 'refs';
            ${"Plugins::SpotOn::ChristmasGreeting::$seam"} = sub { die "$seam boom\n" };
        }
        fire_repeat();
        ok(!dies() && (grep { /^Christmas greeting: failed stage=repeat / } warns()) == 1 && !@SHOWS,
            "97.1.1 RP-19 a dying $seam seam in a repeat: no exception, one failed stage=repeat WARN, no message")
            or diag(explain(\@LOG));
    }

    # below INFO the repeat still shows, it writes no line
    $c = $setup->();
    $INFO_OFF = 1;
    fire_repeat();
    ok(@SHOWS == 1 && !@LOG && @RTIMERS == 1, '97.1.1 RP-20 below INFO the repeat shows and writes no line');
}


# --- 97.1.1-02 re-review round 3 -----------------------------------------------------------------------------
{
    my $setup = sub {
        my (%a) = @_;
        reset_world();
        my $song = new_song($a{url} // 'spoton://track:x', $a{title} // 'Last Christmas');
        $song->{duration} = $a{duration} if defined $a{duration};
        my $p = FakeClient->new(song => $song, pd => { eventTrackUri => $a{ev} });
        on_new_song($p); fire_all() for 1 .. 3;
        @SHOWS = (); @LOG = (); @DRAWS = ();
        return $p;
    };

    # R3-WR-01: the master goes inactive inside the group, the same Song plays on, LMS re-elects the master
    my $regroup = sub {
        reset_world();
        my $m  = FakeClient->new(song => new_song('spoton://track:x', 'Last Christmas'));
        my $sl = FakeClient->new(id => 'aa:bb:cc:dd:ee:02', master => $m);
        $m->{members} = [ $m, $sl ];
        on_new_song($m); fire_all() for 1 .. 3;
        @SHOWS = (); @LOG = (); @DRAWS = ();
        my $song = $m->{song};
        delete $sl->{master};
        $sl->{song}    = $song;
        $sl->{members} = [$sl];
        $m->{master}   = $sl;
        return ($m, $sl);
    };
    my ($m, $sl) = $regroup->();
    fire_repeat();
    my @i = infos();
    ok(@SHOWS == 1 && $SHOWS[0]{id} eq 'aa:bb:cc:dd:ee:02' && @i == 1
        && $i[0] =~ /^Christmas greeting: repeat shown n=1 .* \(aa:bb:cc:dd:ee:02\)$/ && @RTIMERS == 1 && $RTIMERS[0]{obj} == $sl,
        '97.1.1 RG-01 R3-WR-01 a master re-elected inside the group with the same Song keeps the repeat, now on the new master')
        or diag(explain({ shows => \@SHOWS, log => \@LOG, rtimers => scalar @RTIMERS }));
    @LOG = (); @SHOWS = ();
    $NOW += 5;
    on_new_song($sl); fire_all() for 1 .. 3;
    ok(!@SHOWS && !@DRAWS && (infos())[0] =~ /^Christmas greeting: skipped reason=repeat .* \(aa:bb:cc:dd:ee:02\)$/,
        '97.1.1 RG-02 R3-WR-01 after the re-election a seek of the same Song is a repeat, no second start greeting')
        or diag(explain(\@LOG));

    ($m, $sl) = $regroup->();
    $NOW += 5;
    on_new_song($sl); fire_all() for 1 .. 3;
    my $moved = @RTIMERS == 1 && $RTIMERS[0]{obj} == $sl ? 1 : 0;
    ok(!@SHOWS && $moved && (infos())[0] =~ /skipped reason=repeat/,
        '97.1.1 RG-03 R3-WR-01 a seek before the next tick adopts the decision of the Song and moves the repeat timer to the new master')
        or diag(explain({ log => \@LOG, rtimers => [ map { $_->{obj}->id } @RTIMERS ] }));
    fire_repeat();
    ok(@SHOWS == 1 && $SHOWS[0]{id} eq 'aa:bb:cc:dd:ee:02', '97.1.1 RG-04 R3-WR-01 the moved repeat shows on the new master')
        or diag(explain(\@LOG));

    # R3-IN-01: a Connect track change the metadata has not caught up with
    my $c = $setup->(url => "spoton://connect-$MAC", ev => 'spotify:track:aaaaaaaaaaaaaaaaaaaaaa');
    $c->{pd}{eventTrackUri} = 'spotify:track:bbbbbbbbbbbbbbbbbbbbbb';
    fire_repeat();
    ok(!@SHOWS && !@RTIMERS && (infos())[0] =~ /^Christmas greeting: repeat ended reason=track n=0 /,
        '97.1.1 RG-05 R3-IN-01 another eventTrackUri than at the decision ends the repeat (old title still in the metadata)')
        or diag(explain(\@LOG));
    $c = $setup->(url => "spoton://connect-$MAC", ev => 'spotify:track:aaaaaaaaaaaaaaaaaaaaaa');
    fire_repeat();
    ok(@SHOWS == 1 && @RTIMERS == 1, '97.1.1 RG-06 R3-IN-01 the same eventTrackUri repeats');

    # R3-IN-01: the chain ends after the title's duration (playing ticks only)
    $c = $setup->(duration => 100);
    fire_repeat();
    my $first = scalar @SHOWS;
    fire_repeat();
    ok($first == 1 && @SHOWS == 1 && !@RTIMERS && (infos())[1] =~ /^Christmas greeting: repeat ended reason=duration n=1 /,
        '97.1.1 RG-07 R3-IN-01 a 100 s title repeats at 60 s and ends at the 120 s tick (reason=duration)')
        or diag(explain(\@LOG));
    $c = $setup->(duration => 100);
    $c->{paused} = 1;
    fire_repeat();
    $c->{paused} = 0;
    fire_repeat();
    ok(@SHOWS == 1 && @RTIMERS == 1, '97.1.1 RG-08 R3-IN-01 a paused tick does not count towards the duration')
        or diag(explain(\@LOG));

    # R3-IN-02: one held line per pause
    $c = $setup->();
    $c->{paused} = 1;
    fire_repeat() for 1 .. 3;
    my $held1 = scalar(grep { /repeat held reason=paused/ } infos());
    $c->{paused} = 0;
    fire_repeat();
    $c->{paused} = 1;
    fire_repeat() for 1 .. 2;
    my $held2 = scalar(grep { /repeat held reason=paused/ } infos());
    ok($held1 == 1 && $held2 == 2 && @RTIMERS == 1,
        '97.1.1 RG-09 R3-IN-02 a pause writes the held line once, the next pause after a shown tick once more')
        or diag(explain({ h1 => $held1, h2 => $held2, log => \@LOG }));

    # R3-IN-03: a dying $MATERIAL feeds material=0, the chain goes on; the title is read for Connect songs only
    $c = $setup->();
    {
        no strict 'refs';
        ${'Plugins::SpotOn::ChristmasGreeting::MATERIAL'} = sub { die "material boom\n" };
    }
    fire_repeat();
    ok(@SHOWS == 1 && !warns() && @RTIMERS == 1 && (infos())[0] =~ / material=0 reached=1 /,
        '97.1.1 RG-10 R3-IN-03 a dying MATERIAL seam in a repeat gives material=0, no WARN, the chain goes on')
        or diag(explain(\@LOG));
    my $reads = sub {
        no strict 'refs';
        my $orig = ${'Plugins::SpotOn::ChristmasGreeting::TITLE_OF'};
        my $n = 0;
        ${'Plugins::SpotOn::ChristmasGreeting::TITLE_OF'} = sub { $n++; return $orig->(@_) };
        return \$n;
    };
    $c = $setup->();
    my $n = $reads->();
    fire_repeat();
    my $track_reads = $$n;
    $c = $setup->(url => "spoton://connect-$MAC");
    $n = $reads->();
    fire_repeat();
    ok($track_reads == 0 && $$n == 1 && @SHOWS == 1,
        '97.1.1 RG-11 R3-IN-03 a repeat tick reads the title for a spoton://connect- song only')
        or diag(explain({ track => $track_reads, connect => $$n }));
}

# --- newmetadata (Connect title changes inside one librespot session entry) ---------
{
    my $CONNECT = "spoton://connect-$MAC";

    reset_world();
    my $c = FakeClient->new(song => new_song($CONNECT, 'Last Christmas'));
    on_new_meta($c);
    my $armed = scalar @TIMERS;
    my $keyed = $armed == 1 && $TIMERS[0]{obj} == $c ? 1 : 0;
    fire_all() for 1 .. 3;
    ok($armed == 1 && $keyed && scalar(infos()) == 1 && @SHOWS == 1,
        '97.1.1 BH-NM-01 newmetadata on a Connect song arms one timer on the master and decides once');

    reset_world();
    $DRAW = 0.1;
    $c = FakeClient->new(song => new_song($CONNECT, 'Mr. Brightside'));
    on_new_meta($c); fire_all() for 1 .. 3;
    on_new_meta($c); fire_all() for 1 .. 3;
    my @i = infos();
    ok(@i == 2 && $i[1] =~ /reason=repeat/ && @SHOWS == 1 && @DRAWS == 1,
        '97.1.1 BH-NM-02 the same song and title again: skipped reason=repeat, no show, no draw') or diag(explain(\@LOG));

    reset_world();
    $c = FakeClient->new(song => new_song($CONNECT, 'Last Christmas'));
    on_new_meta($c); fire_all() for 1 .. 3;
    $c->{song}{title} = 'Feliz Navidad';
    on_new_meta($c); fire_all() for 1 .. 3;
    @i = infos();
    ok(@i == 2 && $i[1] =~ /^Christmas greeting: shown reason=keyword .* title="Feliz Navidad"/ && @SHOWS == 2,
        '97.1.1 BH-NM-03 the same song object with a changed title decides again (one Song per Connect session)') or diag(explain(\@LOG));

    reset_world();
    $c = FakeClient->new(song => new_song('spoton://track:x', 'Last Christmas'));
    on_new_meta($c);
    ok(!@TIMERS && !@LOG, '97.1.1 BH-NM-04 newmetadata on a Browse song arms no timer and writes no line');

    reset_world();
    my $f = FakeClient->new(song => new_song('file:///music/x.flac', 'Last Christmas'));
    my $h = FakeClient->new(id => 'aa:bb:cc:dd:ee:07', song => new_song('http://radio.example/stream', 'Last Christmas'));
    on_new_meta($f); on_new_meta($h);
    ok(!@TIMERS && !@LOG, '97.1.1 BH-NM-05 newmetadata on file:// and http:// songs arms no timer and writes no line');

    reset_world();
    $c = FakeClient->new(song => new_song($CONNECT, 'Last Christmas'));
    on_new_song($c); on_new_meta($c);
    $armed = scalar @TIMERS;
    fire_all() for 1 .. 3;
    ok($armed == 1 && scalar(infos()) == 1 && @SHOWS == 1,
        '97.1.1 BH-NM-06 newsong then newmetadata before the timer fires: one timer, one decision');

    reset_world();
    my $m  = FakeClient->new(song => new_song($CONNECT, 'Last Christmas'));
    my $s1 = FakeClient->new(id => 'aa:bb:cc:dd:ee:02', master => $m);
    my $s2 = FakeClient->new(id => 'aa:bb:cc:dd:ee:03', master => $m);
    $m->{members} = [ $m, $s1, $s2 ];
    on_new_meta($s1);
    $keyed = @TIMERS == 1 && $TIMERS[0]{obj} == $m ? 1 : 0;
    fire_all() for 1 .. 3;
    @i = infos();
    ok($keyed && @i == 1 && $i[0] =~ / members=3 / && @SHOWS == 3,
        '97.1.1 BH-NM-07 newmetadata with a slave as client is normalized to the master (members=3)');

    # NM-08: decided on an unknown title, the known title 10 s later is the same start
    reset_world();
    $DRAW = 0.5;
    $c = FakeClient->new(song => new_song($CONNECT, ''));
    on_new_meta($c); fire_all() for 1 .. 4;
    my $draws = scalar @DRAWS;
    $NOW += 10;
    $c->{song}{title} = 'Mr. Brightside';
    $DRAW = 0.01;
    on_new_meta($c); fire_all() for 1 .. 3;
    @i = infos();
    my $late_ok = @i == 2 && $i[0] =~ /skipped reason=draw .* title="" / && $i[1] =~ /skipped reason=repeat .* title="Mr\. Brightside"/
        && $draws == 1 && @DRAWS == 1 && !@SHOWS;
    on_new_meta($c); fire_all() for 1 .. 3;    # same known title again: the entry took it, still a repeat
    my $again = (infos())[2] // '';
    $c->{song}{title} = 'Wonderwall';
    on_new_meta($c); fire_all() for 1 .. 3;
    my $next = (infos())[3] // '';
    ok($late_ok && $again =~ /reason=repeat/ && $next =~ /^Christmas greeting: shown reason=random .* title="Wonderwall"/ && @DRAWS == 2,
        '97.1.1 BH-NM-08 a known title within LATE_S of an unknown decision is the same start: repeat, no draw, then a further change decides again')
        or diag(explain(\@LOG));

    # NM-09: never dies
    reset_world();
    my $lived = eval { Plugins::SpotOn::ChristmasGreeting::onNewMetadata(FakeRequest->new(undef, 'newmetadata')); 1 };
    my $d = FakeClient->new(song_dies => "song boom\n");
    my $lived2 = eval { on_new_meta($d); 1 };
    my @w = warns();
    ok($lived && $lived2 && !dies() && @w == 1 && $w[0] =~ /^Christmas greeting: failed stage=onNewMetadata error=song boom \(aa:bb:cc:dd:ee:01\)$/,
        '97.1.1 BH-NM-09 newmetadata without client or with a dying playingSong: no exception, one WARN stage=onNewMetadata') or diag(explain(\@LOG));

    # NM-10: a late Christmas title is still shown, never twice
    reset_world();
    $DRAW = 0.5;
    $m  = FakeClient->new(song => new_song($CONNECT, ''));
    $s1 = FakeClient->new(id => 'aa:bb:cc:dd:ee:02', master => $m);
    $m->{members} = [ $m, $s1 ];
    on_new_meta($m); fire_all() for 1 .. 4;
    $NOW += 10;
    $m->{song}{title} = 'Last Christmas';
    on_new_meta($m); fire_all() for 1 .. 3;
    @i = infos();
    my $first = @i == 2 && $i[1] =~ /^Christmas greeting: shown reason=keyword .* draw=- members=2 / && @DRAWS == 1 && @SHOWS == 2;

    reset_world();
    $DRAW = 0.1;
    $c = FakeClient->new(song => new_song($CONNECT, ''));
    on_new_meta($c); fire_all() for 1 .. 4;
    $NOW += 10;
    $c->{song}{title} = 'Last Christmas';
    on_new_meta($c); fire_all() for 1 .. 3;
    @i = infos();
    my $second = @i == 2 && $i[0] =~ /shown reason=random/ && $i[1] =~ /skipped reason=repeat/ && @SHOWS == 1;
    ok($first && $second,
        '97.1.1 BH-NM-10 a late Christmas title after an unknown decision that did not show is shown (keyword, no draw); after one that showed it is a repeat')
        or diag(explain({ first => $first, second => $second, log => \@LOG }));

    # NM-11: the late bound
    reset_world();
    $DRAW = 0.5;
    $c = FakeClient->new(song => new_song($CONNECT, ''));
    on_new_meta($c); fire_all() for 1 .. 4;
    $NOW += 29;
    $c->{song}{title} = 'Mr. Brightside';
    on_new_meta($c); fire_all() for 1 .. 3;
    my $at29 = (infos())[1] // '';
    my $draws29 = scalar @DRAWS;

    reset_world();
    $DRAW = 0.5;
    $c = FakeClient->new(song => new_song($CONNECT, ''));
    on_new_meta($c); fire_all() for 1 .. 4;
    $NOW += 31;
    $c->{song}{title} = 'Mr. Brightside';
    on_new_meta($c); fire_all() for 1 .. 3;
    my $at31 = (infos())[1] // '';
    ok($at29 =~ /reason=repeat/ && $draws29 == 1 && $at31 =~ /^Christmas greeting: skipped reason=draw .* draw=0\.500 / && @DRAWS == 2,
        '97.1.1 BH-NM-11 a known title 29 s after an unknown decision is a repeat, 31 s after it is a new decision with one draw')
        or diag(explain({ at29 => $at29, at31 => $at31, log => \@LOG }));
}

# --- keywords (D-03) --------------------------------------------------------------------
my @KW_POS = (
    'Last Christmas', 'All I Want for Christmas Is You', 'Christmastime Is Here', 'Merry Xmas Everybody',
    'Happy Xmas (War Is Over)', 'X-Mas Time', 'Jingle Bell Rock', 'Jingle Bells', "Santa Claus Is Comin' to Town",
    'Santa Baby', 'Santa Tell Me', "Santa's Coming for Us", 'Rudolph the Red-Nosed Reindeer', 'Sleigh Ride',
    'Silent Night', 'O Holy Night', 'Little Drummer Boy', 'Deck the Halls', 'Frosty the Snowman',
    'Hark! The Herald Angels Sing', 'Away in a Manger', 'Adeste Fideles', 'Mistletoe', 'The Nutcracker Suite',
    'O Little Town of Bethlehem', 'Yuletide', 'In der Weihnachtsbäckerei', 'Stille Nacht, heilige Nacht',
    'O Tannenbaum', 'Das Christkind kommt', 'Petit Papa Noël', 'Noël blanc', 'Douce nuit', 'Feliz Navidad',
    'Noche de paz', 'Villancico de la nochebuena', 'Buon Natale', 'Astro del ciel', 'Kerstmis', 'Kerstavond',
    'Jul, jul, strålande jul', 'Nu tändas tusen juleljus', 'Julen er her', 'Julsång', 'Stilla natt',
    'Wesołych Świąt', 'Cicha noc', 'Tichá noc', 'Vánoce hrají glórijá', 'Wigilijny wieczór', 'Kolędy polskie',
    'Carol of the Bells', 'God Rest Ye Merry Gentlemen', 'Fairytale of New York', 'O Come, All Ye Faithful',
    'Good King Wenceslas', 'The Holly and the Ivy', 'O du fröhliche', 'Alle Jahre wieder', 'Leise rieselt der Schnee',
    'Kling, Glöckchen, klingelingeling', 'Ihr Kinderlein, kommet', 'Es ist ein Ros entsprungen',
    'Süßer die Glocken nie klingen', 'Il est né le divin enfant', 'Mon beau sapin', 'Vive le vent',
    'Los peces en el río', 'Campana sobre campana', 'Tu scendi dalle stelle', 'Midden in de winternacht',
    'Bóg się rodzi', 'Nesem vám noviny', 'Højt fra træets grønne top', 'Mitt hjerte alltid vanker',
    'Staffan var en stalledräng', 'Hej tomtegubbar', 'Fairytale of New York (feat. Kirsty MacColl)', 'Last Christmas (feat. JuL)',
    # 97.1.1-02 review IN-02: the unbracketed featuring segment is cut only up to the next " - "
    'Snowman feat. Sia - Christmas Version', 'Jul i Skagen',
    # 97.1.1-02 re-review R2-WR-01: a remaster suffix, a version or a year after a bare "jul" is no date
    'God Jul 2020', 'God Jul - 2015 Remaster', 'Mer jul - 2012 Remaster', 'En rigtig glædelig jul - 2007 Remaster',
    'Det är jul - 2020', 'Jul (2019 Version)', 'Jul 2', 'Min jul 2', 'Glædelig jul', 'Mer jul - Remastered 2012',
);
my @KW_NEG = (
    'July Morning', 'Juli', 'Julia', 'Hey Julie', 'Julian', 'Romeo and Juliet', 'Julius Caesar', 'Jules', 'Mint Julep',
    'Kerstin', 'Santa Monica', 'Santa Fe', 'Santa Maria', 'Holiday', 'Joy to the World', 'Sinterklaas kapoentje',
    'Nikolaus', 'Adventure of a Lifetime', 'Natalie', 'Noelle', 'Manger', 'Mr. Brightside', 'Ma ville (feat. JuL)',
    'Wonderwall (with Noel Gallagher)', 'Mon soleil ft. JuL', 'Sunday (featuring Noël)', 'Oh Carol', 'God Only Knows',
    'New York, New York', 'Vive la fête', 'Il est cinq heures', 'Kling Klang', 'Alle meine Entchen', 'Midden in de nacht',
    # 97.1.1-02 review IN-02: a date-like Jul, names that start like a Christmas word
    'Live at Montreux, Jul 1976', '8 Jul', 'Recorded 12 Jul', 'Live, Jul 12, 1970', 'Julez', 'Julee Cruise', 'Juleka', 'Kersti', 'Kersten', "Noel's Lament",
);
sub is_xmas { my $r = eval { Plugins::SpotOn::ChristmasGreeting::isChristmasTitle($_[0]) }; return $@ ? "DIED: $@" : $r }
for my $t (@KW_POS) { is(is_xmas($t), 1, "97.1.1 BH-KW+ $t") }
{
    my $bytes = 'Kling, Glöckchen, klingelingeling';
    utf8::encode($bytes);
    is(is_xmas($bytes), 1, '97.1.1 BH-KW+ bytes Kling, Glöckchen, klingelingeling');
}
for my $t (@KW_NEG) { is(is_xmas($t), 0, "97.1.1 BH-KW- $t") }
note('KEYWORDS positives=' . (@KW_POS + 1) . ' negatives=' . scalar(@KW_NEG));

# --- decide() is pure -------------------------------------------------------------------
{
    my $calls = 0;
    my $draw  = sub { $calls++; return 0.1 };
    my @r = map { [ Plugins::SpotOn::ChristmasGreeting::decide(@$_, $draw) ] } [ 0, 1, 1 ], [ 1, 0, 1 ], [ 1, 1, 1 ];
    is_deeply(\@r, [ [ 'skipped', 'pref_off', '-' ], [ 'skipped', 'window', '-' ], [ 'shown', 'keyword', '-' ] ],
        '97.1.1 BH-53 decide: pref off, then window, then keyword, none of them draws');
    my @d = Plugins::SpotOn::ChristmasGreeting::decide(1, 1, 0, $draw);
    ok($calls == 1 && $d[0] eq 'shown' && $d[1] eq 'random', '97.1.1 BH-54 decide: only an ordinary title in the window draws, once');
}

# ============================================================================
# WR: the settings switch and the strings (D-04, D-05)
# ============================================================================

sub read_text {
    my ($rel) = @_;
    open(my $fh, '<:encoding(UTF-8)', "$project_dir/$rel") or return '';
    local $/; my $t = <$fh>; close($fh);
    return $t;
}
sub strip_comments { return join("\n", grep { !/^\s*#/ } split /\n/, $_[0]) }
sub block_after {    # the brace block that opens on the first line matching $re (comment lines excluded)
    my ($text, $re) = @_;
    return '' unless $text =~ $re;
    my $start = $+[0];
    my $open  = index($text, '{', $start - 1);
    return '' if $open < 0;
    my $depth = 0;
    for my $i ($open .. length($text) - 1) {
        my $ch = substr($text, $i, 1);
        $depth++ if $ch eq '{';
        $depth-- if $ch eq '}';
        return substr($text, $open, $i - $open + 1) if $depth == 0;
    }
    return '';
}
{
    my $settings = strip_comments(read_text('Plugins/SpotOn/Settings.pm'));
    my $handler  = block_after($settings, qr/^sub handler \{/m);
    my $save     = block_after($handler, qr/^\s*if \(\$paramRef->\{saveSettings\}\) \{/m);
    my $outside  = $handler;
    $outside =~ s/\Q$save\E//;
    my $guard    = block_after($save, qr/^\s*if \(defined \$paramRef->\{'has_christmasGreeting'\}\) \{/m);
    ok(length $save && $guard =~ /\$prefs->set\('christmasGreeting', \$paramRef->\{'pref_christmasGreeting'\} \? 1 : 0\);/
        && $outside !~ /christmasGreeting'\s*,/ && (() = $settings =~ /set\('christmasGreeting'/g) == 1,
        '97.1.1 WR-01 Settings.pm saves christmasGreeting only inside saveSettings and only when has_christmasGreeting is defined, as 1 or 0');

    my ($list) = $settings =~ /^sub prefs \{.*?return \((.*?)\);/ms;
    ok(defined $list && $list =~ /'diagnosticMode'/ && $list !~ /christmasGreeting/,
        '97.1.1 WR-02 christmasGreeting is not in the prefs() list (an unchecked box would come back as the default after a restart)');

    ok($outside =~ /\$paramRef->\{christmasGreetingEnabled\} = \(\$prefs->get\('christmasGreeting'\) \/\/ 1\) \? 1 : 0;/,
        '97.1.1 WR-03 the handler sets christmasGreetingEnabled from the pref');

    my $html = read_text('Plugins/SpotOn/HTML/EN/plugins/SpotOn/settings/basic.html');
    my ($wrap) = $html =~ /(\[% WRAPPER setting title="PLUGIN_SPOTON_XMAS_SETTING" desc="PLUGIN_SPOTON_XMAS_SETTING_DESC" %\].*?\n\t\[% END %\])/s;
    $wrap //= '';
    ok($wrap =~ /<input type="checkbox" class="stdedit" name="pref_christmasGreeting"\s+id="pref_christmasGreeting"\s+value="1" \[% IF christmasGreetingEnabled %\]checked\[% END %\]\/>/,
        '97.1.1 WR-04 basic.html has the checkbox pref_christmasGreeting, value 1, checked by christmasGreetingEnabled');
    ok($wrap =~ /<input type="hidden" name="has_christmasGreeting" value="1">/,
        '97.1.1 WR-05 basic.html has the hidden field has_christmasGreeting');
    ok(length $wrap && $wrap =~ /<label for="pref_christmasGreeting">\[% 'PLUGIN_SPOTON_XMAS_SETTING_LABEL' \| string %\]<\/label>/,
        '97.1.1 WR-06 basic.html wraps it in a setting with title PLUGIN_SPOTON_XMAS_SETTING, desc _DESC and the _LABEL label');

    my @langs = qw(CS DA DE EN ES FR IT NL NO PL SV);
    my @missing;
    for my $key (qw(PLUGIN_SPOTON_XMAS_SETTING PLUGIN_SPOTON_XMAS_SETTING_DESC PLUGIN_SPOTON_XMAS_SETTING_LABEL)) {
        push @missing, "$key:all" unless scalar(keys %{ $langs_of{$key} || {} }) == 11;
        push @missing, map { "$key:$_" } grep { !(defined $langs_of{$key}{$_} && length $langs_of{$key}{$_}) } @langs;
    }
    ok(!@missing && ($langs_of{PLUGIN_SPOTON_XMAS_SETTING}{EN} // '') eq 'Christmas greeting'
        && ($langs_of{PLUGIN_SPOTON_XMAS_SETTING_LABEL}{DE} // '') eq 'Weihnachtsgruß anzeigen',
        '97.1.1 WR-07 PLUGIN_SPOTON_XMAS_SETTING, _DESC and _LABEL exist in the eleven languages') or diag("@missing");

    my %greeting = (
        CS => 'Veselé Vánoce přeje SpotOn!', DA => 'Glædelig jul fra SpotOn!', DE => 'Frohe Weihnachten von SpotOn!',
        EN => 'Merry Christmas from SpotOn!', ES => '¡Feliz Navidad de parte de SpotOn!', FR => 'Joyeux Noël de la part de SpotOn !',
        IT => 'Buon Natale da SpotOn!', NL => 'Fijne kerstdagen van SpotOn!', NO => 'God jul fra SpotOn!',
        PL => 'Wesołych Świąt od SpotOn!', SV => 'God jul från SpotOn!',
    );
    my $n = 8;
    for my $lang (@langs) {
        is($langs_of{PLUGIN_SPOTON_XMAS_GREETING}{$lang} // '', $greeting{$lang},
            sprintf('97.1.1 WR-%02d PLUGIN_SPOTON_XMAS_GREETING %s is the plain greeting', $n++, $lang));
    }

    my @wide = map { my $k = $_; map { "$k:$_" } grep { $langs_of{$k}{$_} =~ /[\x{1F000}-\x{10FFFF}]/ } keys %{ $langs_of{$k} || {} } }
        qw(PLUGIN_SPOTON_XMAS_GREETING PLUGIN_SPOTON_XMAS_SETTING PLUGIN_SPOTON_XMAS_SETTING_DESC PLUGIN_SPOTON_XMAS_SETTING_LABEL);
    ok(!@wide, '97.1.1 WR-19 no character at or above U+1F000 in the four keys (emoji only for Material)') or diag("@wide");

    my @dash = map { my $k = $_; map { "$k:$_" } grep { $langs_of{$k}{$_} =~ /[\x{2013}\x{2014}]/ } keys %{ $langs_of{$k} || {} } }
        qw(PLUGIN_SPOTON_XMAS_GREETING PLUGIN_SPOTON_XMAS_SETTING PLUGIN_SPOTON_XMAS_SETTING_DESC PLUGIN_SPOTON_XMAS_SETTING_LABEL);
    ok(!@dash, '97.1.1 WR-20 no em or en dash in the four keys') or diag("@dash");

    # 97.3-02 (D-07, todo 2026-12-16-christmas-greeting-help-text-repeat; 97.1.1-04-REVIEW IN-05): the setting's help
    # text tells that a greeted title shows the greeting again every REPEAT_S (60) seconds while it plays (D-10 of
    # 97.1.1), as a number of its own in every language; the module header names the 4.2 line, not 4.1.1.
    open(my $xh_fh, '<:encoding(UTF-8)', "$project_dir/Plugins/SpotOn/ChristmasGreeting.pm") or die "ChristmasGreeting.pm: $!";
    my @xh_lines = <$xh_fh>;
    close($xh_fh);
    my ($xh_repeat) = join('', @xh_lines) =~ /use constant REPEAT_S\s*=>\s*(\d+);/;
    my @xh_no = grep { my $d = $langs_of{PLUGIN_SPOTON_XMAS_SETTING_DESC}{$_} // ''; !(defined $xh_repeat && $d =~ /(?<![0-9])\Q$xh_repeat\E(?![0-9])/) } @langs;
    ok(($xh_repeat // '') eq '60' && !@xh_no && scalar(keys %{ $langs_of{PLUGIN_SPOTON_XMAS_SETTING_DESC} || {} }) == 11,
        '97.3-02 XMAS-HELP-1 every PLUGIN_SPOTON_XMAS_SETTING_DESC line names the 60 s repeat (REPEAT_S)') or diag("REPEAT_S=" . ($xh_repeat // 'none') . " missing: @xh_no");
    # 100-03 (review A3-WR-02): the switch is also the only control of the Christmas logo (D-03) and a change of the
    # logo shows after an LMS restart: the help text says both in every language, and the covers sentence names
    # ALBUM covers (the logo is the fallback cover of titles without a picture).
    my %xl_restart = (CS => qr/restart/i, DA => qr/genstart/i, DE => qr/Neustart/i, EN => qr/restart/i, ES => qr/reinicio/i,
        FR => qr/red\x{e9}marrage/i, IT => qr/riavvio/i, NL => qr/herstart/i, NO => qr/omstart/i, PL => qr/restar(?:t|c)/i, SV => qr/omstart/i);
    my @xl_no_logo    = grep { ($langs_of{PLUGIN_SPOTON_XMAS_SETTING_DESC}{$_} // '') !~ /logo/i } @langs;
    my @xl_no_restart = grep { my $re = $xl_restart{$_}; ($langs_of{PLUGIN_SPOTON_XMAS_SETTING_DESC}{$_} // '') !~ $re } @langs;
    ok(!@xl_no_logo, '100-03 A3-WR-02 XMAS-LOGO-1 every PLUGIN_SPOTON_XMAS_SETTING_DESC line names the Christmas logo') or diag("missing: @xl_no_logo");
    ok(!@xl_no_restart, '100-03 A3-WR-02 XMAS-LOGO-2 every PLUGIN_SPOTON_XMAS_SETTING_DESC line names the restart after a change') or diag("missing: @xl_no_restart");
    # 100-03 re-review A3-IN-05: the album word in every language (the logo is the cover of titles without a picture)
    my %xl_album = (CS => qr/obaly alb/i, DA => qr/albumcovers/i, DE => qr/Albumcover/i, EN => qr/album covers/i, ES => qr/portadas de los .lbumes/i,
        FR => qr/pochettes d'album/i, IT => qr/copertine degli album/i, NL => qr/albumhoezen/i, NO => qr/albumomslag/i, PL => qr/ok.adki album/i, SV => qr/albumomslag/i);
    my @xl_no_album = grep { my $re = $xl_album{$_}; ($langs_of{PLUGIN_SPOTON_XMAS_SETTING_DESC}{$_} // '') !~ $re } @langs;
    ok(!@xl_no_album && ($langs_of{PLUGIN_SPOTON_XMAS_SETTING_DESC}{EN} // '') !~ /titles and covers stay unchanged/i,
        '100-03 A3-WR-02 XMAS-LOGO-3 every help text says ALBUM covers (not "covers") stay unchanged') or diag("missing: @xl_no_album");
    my $xh_head = join('', @xh_lines[0 .. 4]);
    ok($xh_head !~ /of 4\.1\.1/ && $xh_head =~ /\b4\.2\b/,
        '97.3-02 XMAS-HELP-2 the ChristmasGreeting.pm header names 4.2, no longer 4.1.1');
}

done_testing();
