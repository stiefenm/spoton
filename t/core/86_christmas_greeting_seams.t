#!/usr/bin/perl
use strict;
use warnings;
use utf8;
no warnings 'once';
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use Cwd qw(abs_path);
use POSIX ();

# 97.1.1-02 (review CR-01, WR-02, WR-03): the PRODUCTION seam defaults of
# Plugins::SpotOn::ChristmasGreeting, run against recording stubs of the real
# callees. t/core/85 replaces every seam, so it could not see that the module
# never loaded Plugins::SpotOn::PlayerMessage (rig T0 2026-12-16: "Undefined
# subroutine &Plugins::SpotOn::PlayerMessage::show"). This file must not load
# PlayerMessage or ProtocolHandler itself: the module has to do it.
#
# Stubs: Slim::Utils::Log, ::Timers, ::Prefs, ::Strings, ::PluginManager and
# Slim::Control::Request are defined here; Plugins::SpotOn::ProtocolHandler is a
# stub FILE in a temp dir ahead of the project dir on @INC (so `require` finds
# it and the real one, with its LMS dependencies, is never compiled); the real
# Plugins::SpotOn::PlayerMessage comes from the project dir.

binmode(Test::More->builder->$_, ':encoding(UTF-8)') for qw(output failure_output todo_output);

my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));   # t/<group>/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

our (@LOG, @TIMERS, @KILLS, @PREFNS, @PREFGET, $PREFVAL, @CSTRING, @NOTIFY, @META, $META_TITLE);

BEGIN {
    package Slim::Utils::Log;
    sub logger   { return bless {}, 'Slim::Utils::Log' }
    sub info     { shift; push @main::LOG, [ 'info',  join('', @_) ]; return }
    sub warn     { shift; push @main::LOG, [ 'warn',  join('', @_) ]; return }
    sub error    { shift; push @main::LOG, [ 'error', join('', @_) ]; return }
    sub debug    { shift; push @main::LOG, [ 'debug', join('', @_) ]; return }
    sub is_info  { return 1 }
    sub is_debug { return 0 }
    sub import {
        my $caller = caller;
        no strict 'refs';
        *{"${caller}::logger"} = \&logger;
    }
    $INC{'Slim/Utils/Log.pm'} = __FILE__;
}
{
    package Slim::Utils::Timers;
    sub setTimer   { push @main::TIMERS, [@_]; return 1 }
    sub killTimers { push @main::KILLS,  [@_]; return 0 }
}
{
    package Slim::Utils::Prefs;
    sub preferences { push @main::PREFNS, $_[0]; return bless {}, 'StubPrefs' }
}
{
    package StubPrefs;
    sub get { push @main::PREFGET, $_[1]; return $main::PREFVAL }
}
{
    package Slim::Utils::Strings;
    sub cstring { push @main::CSTRING, [ $_[0]->id, $_[1] ]; return 'Merry Christmas from SpotOn!' }
}
{
    package Slim::Utils::PluginManager;
    sub isEnabled { return $_[1] eq 'Plugins::MaterialSkin::Plugin' ? { version => '6.4.9' } : undef }
}
{
    package Slim::Control::Request;
    sub notifyFromArray { push @main::NOTIFY, $_[1]; return }
}

my $stub_dir = tempdir(CLEANUP => 1);
mkdir "$stub_dir/Plugins";
mkdir "$stub_dir/Plugins/SpotOn";
{
    open(my $fh, '>', "$stub_dir/Plugins/SpotOn/ProtocolHandler.pm") or die "stub: $!";
    print $fh <<'STUB';
package Plugins::SpotOn::ProtocolHandler;
sub getMetadataFor { my ($class, @args) = @_; push @main::META, [ $class, @args ]; return { title => $main::META_TITLE } }
1;
STUB
    close($fh);
}

unshift @INC, $project_dir;
unshift @INC, $stub_dir;

my $have = eval { require Plugins::SpotOn::ChristmasGreeting; 1 };
ok($have, 'require Plugins::SpotOn::ChristmasGreeting;') or diag($@);

ok(!exists $INC{'Plugins/SpotOn/PlayerMessage.pm'} && !exists $INC{'Plugins/SpotOn/ProtocolHandler.pm'},
    '97.1.1 S-00 neither PlayerMessage nor ProtocolHandler is loaded before a seam runs (as on a real LMS without an error path)');

# --- doubles -----------------------------------------------------------------
{
    package SeamTrack;
    sub new   { my ($c, %a) = @_; return bless {%a}, $c }
    sub url   { return $_[0]{url} }
    sub title { return $_[0]{title} }
}
{
    package SeamSong;
    sub new   { my ($c, %a) = @_; return bless {%a}, $c }
    sub track { return $_[0]{track} }
}
{
    package SeamClient;
    sub new  { my ($c, %a) = @_; return bless { id => 'aa:bb:cc:dd:ee:01', briefs => [], %a }, $c }
    sub id   { return $_[0]{id} }
    sub master { return $_[0] }
    sub playingSong { return $_[0]{song} }
    sub isStopped { return 0 }
    sub syncGroupActiveMembers { return ($_[0]) }
    sub showBriefly { my $s = shift; push @{ $s->{briefs} }, [@_]; return }
}
{
    package SeamRequest;
    sub new    { my ($c, $client) = @_; return bless { client => $client }, $c }
    sub client { return $_[0]{client} }
}

my $CG = 'Plugins::SpotOn::ChristmasGreeting';
sub seam { no strict 'refs'; return ${"${CG}::$_[0]"} }
sub warns { return map { $_->[1] } grep { $_->[0] eq 'warn' } @LOG }
sub infos { return map { $_->[1] } grep { $_->[0] eq 'info' } @LOG }

my $SONG_URL = 'spoton://track:4uLU6hMCjMI75M1A2tKUQC';
sub new_client {
    my ($title) = @_;
    # re-review R2-IN-03: a remote LMS track has a title only when one was supplied (SpotOn writes
    # "Title - Artist" there); the fixture carries such a plain title, the URL forms are S-04b/S-04c
    $title = 'Driving Home for Christmas - Chris Rea' unless defined $title;
    return SeamClient->new(song => SeamSong->new(track => SeamTrack->new(url => $SONG_URL, title => $title)));
}

# --- S-01: $MATERIAL first (it runs before the first $SHOW in _fire) -------------
{
    @LOG = (); @NOTIFY = ();
    my $m = eval { seam('MATERIAL')->() };
    my $err = $@;
    ok(!$err && defined $m && $m == 1 && !warns(),
        '97.1.1 S-01 default $MATERIAL loads PlayerMessage itself and reports an enabled Material (1)')
        or diag(explain({ got => $m, err => $err, log => \@LOG }));
}

# --- S-02: $SHOW against the real PlayerMessage ----------------------------------
{
    @LOG = (); @NOTIFY = ();
    my $c = new_client();
    my $r = eval { seam('SHOW')->($c, ['Merry Christmas from SpotOn!'],
        { type => 'info', line => 1, duration => 5, material_text => "Merry Christmas from SpotOn! \x{1F384}", material_seconds => 5 }) };
    my $err = $@;
    my $b = $c->{briefs}[0] || [];
    ok(!$err && !defined $r && @{ $c->{briefs} } == 1 && ($b->[0]{line}[0] // '') eq 'Merry Christmas from SpotOn!'
        && ($b->[1]{duration} // 0) == 5 && @NOTIFY == 1 && ($NOTIFY[0][3] // '') eq "Merry Christmas from SpotOn! \x{1F384}" && !warns(),
        '97.1.1 S-02 default $SHOW reaches the client\'s showBriefly through the real PlayerMessage (one call) and Material once')
        or diag(explain({ ret => $r, err => $err, briefs => $c->{briefs}, notify => \@NOTIFY, log => \@LOG }));
}

# --- S-03: $TITLE_OF against ProtocolHandler->getMetadataFor ------------------------
{
    @META = ();
    $META_TITLE = 'Last Christmas';
    my $c = new_client();
    my $t = eval { seam('TITLE_OF')->($c, $c->{song}, $SONG_URL) };
    my $err = $@;
    my $a = $META[0] || [];
    ok(!$err && ($t // '') eq 'Last Christmas' && @META == 1 && $a->[0] eq 'Plugins::SpotOn::ProtocolHandler'
        && $a->[1] == $c && $a->[2] eq $SONG_URL && !defined $a->[3] && $a->[4] == $c->{song},
        '97.1.1 S-03 default $TITLE_OF loads ProtocolHandler and asks getMetadataFor($client, $url, undef, $song)')
        or diag(explain({ got => $t, err => $err, meta => scalar @META }));

    $META_TITLE = '';
    $t = eval { seam('TITLE_OF')->($c, $c->{song}, $SONG_URL) };
    ok(($t // 'x') eq 'Driving Home for Christmas - Chris Rea', '97.1.1 S-04 default $TITLE_OF falls back to the track title when the metadata has none');

    # re-review R2-IN-03: a fallback title that is the URL itself or a spoton: URI is no known title
    $c = new_client($SONG_URL);
    $t = eval { seam('TITLE_OF')->($c, $c->{song}, $SONG_URL) };
    ok(defined $t && $t eq '', '97.1.1 S-04b a fallback title equal to the URL counts as unknown (empty)')
        or diag(explain({ got => $t, err => $@ }));
    $c = new_client('spoton://connect-02:00:00:86:00:01');
    $t = eval { seam('TITLE_OF')->($c, $c->{song}, $SONG_URL) };
    ok(defined $t && $t eq '', '97.1.1 S-04c a fallback title starting with spoton: counts as unknown (empty)')
        or diag(explain({ got => $t, err => $@ }));
}

# --- S-05 .. S-08: the Slim seams ----------------------------------------------------------
{
    @PREFNS = (); @PREFGET = ();
    my @v;
    for my $val (undef, 0, 1, '') { $PREFVAL = $val; push @v, seam('PREF_ON')->() }
    ok("@v" eq '1 0 1 0' && !(grep { $_ ne 'plugin.spoton' } @PREFNS) && !(grep { $_ ne 'christmasGreeting' } @PREFGET) && @PREFGET == 4,
        '97.1.1 S-05 default $PREF_ON reads plugin.spoton christmasGreeting: undef counts as on, 0 and "" as off')
        or diag("@v");

    @CSTRING = ();
    my $c = new_client();
    my $s = seam('STRING')->($c, 'PLUGIN_SPOTON_XMAS_GREETING');
    ok($s eq 'Merry Christmas from SpotOn!' && @CSTRING == 1 && $CSTRING[0][1] eq 'PLUGIN_SPOTON_XMAS_GREETING',
        '97.1.1 S-06 default $STRING asks Slim::Utils::Strings::cstring for the client and token');

    @TIMERS = (); @KILLS = ();
    my $code = sub { 1 };
    seam('SET_TIMER')->($c, 123, $code, 7);
    seam('KILL_TIMERS')->($c, $code);
    ok(@TIMERS == 1 && $TIMERS[0][0] == $c && $TIMERS[0][1] == 123 && $TIMERS[0][2] == $code && $TIMERS[0][3] == 7
        && @KILLS == 1 && $KILLS[0][0] == $c && $KILLS[0][1] == $code,
        '97.1.1 S-07 default $SET_TIMER and $KILL_TIMERS pass their arguments to Slim::Utils::Timers');

    my $now = seam('NOW')->();
    my $r   = seam('RAND')->();
    ok(abs($now - time()) <= 2 && $r >= 0 && $r < 1, '97.1.1 S-08 default $NOW is time(), default $RAND is in [0, 1)');
}

# --- S-09: one title start end to end with every production default except $NOW -----------
{
    @LOG = (); @TIMERS = (); @KILLS = (); @NOTIFY = (); @META = (); @CSTRING = ();
    $PREFVAL = undef;
    $META_TITLE = 'Last Christmas';
    {
        no strict 'refs';
        my $noon = POSIX::mktime(0, 0, 12, 20, 11, 126, 0, 0, -1);    # 2026-12-20 12:00 local
        ${"${CG}::NOW"} = sub { return $noon };
    }
    my $c = new_client();
    my $ok = eval { Plugins::SpotOn::ChristmasGreeting::onNewSong(SeamRequest->new($c)); 1 };
    my $armed = scalar @TIMERS;
    if ($armed) { my ($obj, $when, $code, @args) = @{ $TIMERS[0] }; eval { $code->($obj, @args); 1 } }
    my @i = infos();
    ok($ok && $armed == 1 && @{ $c->{briefs} } == 1 && @NOTIFY == 1 && !warns() && @i == 1
        && $i[0] eq 'Christmas greeting: shown reason=keyword date=2026-12-20 pref=1 keyword=1 draw=- members=1 material=1 reached=1 title="Last Christmas" (aa:bb:cc:dd:ee:01)',
        '97.1.1 S-09 with the production seams a keyword title on 20 December is shown once on the player and in Material, no WARN, material=1')
        or diag(explain({ armed => $armed, briefs => $c->{briefs}, notify => \@NOTIFY, log => \@LOG }));
}

# --- S-10: static - every Plugins::SpotOn module the module calls by name is required there -----
{
    open(my $fh, '<:encoding(UTF-8)', "$project_dir/Plugins/SpotOn/ChristmasGreeting.pm") or die "module: $!";
    my $src = join("\n", grep { !/^\s*#/ } map { chomp; $_ } <$fh>);
    close($fh);
    my %used = map { $_ => 1 } grep { $_ ne 'ChristmasGreeting' } ($src =~ /Plugins::SpotOn::(\w+)(?:::|->)/g);
    my @missing = grep { $src !~ /\b(?:require|use)\s+Plugins::SpotOn::\Q$_\E\b/ } sort keys %used;
    ok(%used && !@missing,
        '97.1.1 S-10 every Plugins::SpotOn::<Module> that ChristmasGreeting.pm calls by name is required or used in that file')
        or diag("used: @{[ sort keys %used ]}; missing: @missing");
}

done_testing();
