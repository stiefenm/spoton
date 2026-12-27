#!/usr/bin/perl
use strict;
use warnings;
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Cwd qw(abs_path);

# Resolve project root (84-09: core half of t/15_streaming_mode.t -- COMPAT-01,
# the 84-21 presence-marker cells over a mocked role, i18n. COMPAT-02 is in
# t/librespot/15_streaming_mode_librespot.t, the 83.3-02/84-13 Soloist quality
# cells in t/soloist/15_streaming_mode_soloist.t)
my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));   # t/<group>/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

# Create temporary directories for LMS stubs and cache
my $stub_dir  = tempdir(CLEANUP => 1);
my $cache_dir = tempdir(CLEANUP => 1);

# ============================================================
# Helper: write a stub Perl module
# ============================================================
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

# ============================================================
# LMS Module Stubs (copied from t/11_track_history.t — the canonical
# analog for loading ProtocolHandler.pm with a complete stub set)
# ============================================================

# Stub: Log::Log4perl::Logger
write_stub($stub_dir, 'Log::Log4perl::Logger', <<'END');
package Log::Log4perl::Logger;
sub new     { bless {}, shift }
sub AUTOLOAD { }
sub can     { 1 }
1;
END

# Stub: Log::Log4perl
write_stub($stub_dir, 'Log::Log4perl', <<'END');
package Log::Log4perl;
sub get_logger { return bless {}, 'Log::Log4perl::Logger' }
sub init { }
1;
END

# Stub: Slim::Utils::Log
write_stub($stub_dir, 'Slim::Utils::Log', <<'END');
package Slim::Utils::Log;
use parent 'Exporter';
our @EXPORT_OK = qw(logger addLogCategory);
my $_noop_logger = bless {}, 'Slim::Utils::Log';

sub addLogCategory { return $_noop_logger }
sub logger         { return $_noop_logger }
sub info  { }
sub warn  { }
sub error { }
sub debug { }
sub is_info  { 0 }
sub is_debug { 0 }
sub AUTOLOAD { }
sub can { 1 }

sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::logger"}         = \&logger;
    *{"${caller}::addLogCategory"} = \&addLogCategory;
}
1;
END

# Stub: Slim::Utils::Prefs (with client() support for per-player prefs)
my $prefs_cache_dir = $cache_dir;
write_stub($stub_dir, 'Slim::Utils::Prefs', <<"END");
package Slim::Utils::Prefs;
use parent 'Exporter';
our \@EXPORT_OK = qw(preferences);
my %_store;
my %_ns_store = ( server => { cachedir => '$prefs_cache_dir' } );

sub import {
    my \$class = shift;
    my \$caller = caller;
    no strict 'refs';
    *{"\${caller}::preferences"} = \\&preferences;
}

sub preferences {
    my \$ns = \$_[0] eq 'Slim::Utils::Prefs' ? \$_[1] : \$_[0];
    return bless { _ns => \$ns }, 'Slim::Utils::Prefs';
}

sub init {
    my (\$self, \$defaults) = \@_;
    for my \$k (keys \%{\$defaults}) {
        \$_store{ \$self->{_ns} }{\$k} //= \$defaults->{\$k};
    }
}

sub get {
    my (\$self, \$key) = \@_;
    if (exists \$_ns_store{ \$self->{_ns} }) {
        return \$_ns_store{ \$self->{_ns} }{\$key};
    }
    return \$_store{ \$self->{_ns} }{\$key};
}

sub set {
    my (\$self, \$key, \$val) = \@_;
    \$_store{ \$self->{_ns} }{\$key} = \$val;
}

sub client {
    my (\$self, \$client) = \@_;
    my \$client_id = ref \$client ? \$client->id : (\$client // 'default');
    return bless { _ns => \$self->{_ns} . '_client_' . \$client_id }, 'Slim::Utils::Prefs';
}

# reset_store: wipe every namespace, put the seeded server namespace back to its seed (98-01, D-21)
sub reset_store {
    %_store = ();
    %_ns_store = ( server => { cachedir => '$prefs_cache_dir' } );
}

sub setChange { }
sub AUTOLOAD  { }
1;
END

# Stub: Slim::Utils::Cache
write_stub($stub_dir, 'Slim::Utils::Cache', <<'END');
package Slim::Utils::Cache;
my %_store;
my %_ttl;
sub new    { bless {}, shift }
sub get    { $_store{$_[1]} }
sub set    { $_store{$_[1]} = $_[2]; $_ttl{$_[1]} = $_[3]; 1 }
sub remove { delete $_store{$_[1]}; delete $_ttl{$_[1]} }
sub ttl    { $_ttl{$_[1]} }
sub clear  { %_store = (); %_ttl = () }
1;
END

# Stub: Slim::Utils::Timers
write_stub($stub_dir, 'Slim::Utils::Timers', <<'END');
package Slim::Utils::Timers;
sub setTimer   { }
sub killTimers { }
1;
END

# Stub: Slim::Utils::Strings
write_stub($stub_dir, 'Slim::Utils::Strings', <<'END');
package Slim::Utils::Strings;
use parent 'Exporter';
our @EXPORT_OK = qw(string cstring);
sub string  { join(' ', grep { defined } @_[1..$#_]) }
sub cstring { join(' ', grep { defined } @_[1..$#_]) }
1;
END

# Stub: Slim::Utils::Unicode
write_stub($stub_dir, 'Slim::Utils::Unicode', <<'END');
package Slim::Utils::Unicode;
sub utf8toLatin1Transliterate { $_[1] }
1;
END

# Stub: JSON::XS (Plugin.pm uses 'use JSON::XS qw(encode_json)')
write_stub($stub_dir, 'JSON::XS', <<'END');
package JSON::XS;
use parent 'Exporter';
our @EXPORT_OK = qw(encode_json decode_json);
use JSON::PP ();
sub encode_json { JSON::PP::encode_json($_[0]) }
sub decode_json { JSON::PP::decode_json($_[0]) }
1;
END

# Stub: JSON::XS::VersionOneAndTwo
write_stub($stub_dir, 'JSON::XS::VersionOneAndTwo', <<'END');
package JSON::XS::VersionOneAndTwo;
use parent 'Exporter';
our @EXPORT = qw(from_json to_json);
use JSON::PP ();
sub from_json { JSON::PP::decode_json($_[0]) }
sub to_json   { JSON::PP::encode_json($_[0]) }
1;
END

# Stub: Time::HiRes
write_stub($stub_dir, 'Time::HiRes', <<'END');
package Time::HiRes;
use POSIX qw();
sub time  { POSIX::floor(CORE::time()) + 0 }
sub sleep { CORE::sleep($_[1]) }
1;
END

# Stub: Slim::Plugin::OPMLBased
write_stub($stub_dir, 'Slim::Plugin::OPMLBased', <<'END');
package Slim::Plugin::OPMLBased;
sub new        { bless {}, shift }
sub initPlugin { }
sub _pluginDataFor { }
sub AUTOLOAD   { }
sub can        { 1 }
1;
END

# Stub: Slim::Player::ProtocolHandlers
write_stub($stub_dir, 'Slim::Player::ProtocolHandlers', <<'END');
package Slim::Player::ProtocolHandlers;
sub registerHandler { }
1;
END

# Stub: Slim::Player::TranscodingHelper
write_stub($stub_dir, 'Slim::Player::TranscodingHelper', <<'END');
package Slim::Player::TranscodingHelper;
our %commandTable;
sub getConvertCommand2 { return ('command', 'type', 'F', 'T', 0, 1) }
sub Conversions { return \%commandTable }
1;
END

# Stub: Slim::Formats::RemoteStream
write_stub($stub_dir, 'Slim::Formats::RemoteStream', <<'END');
package Slim::Formats::RemoteStream;
sub new      { bless {}, shift }
sub AUTOLOAD { }
sub can      { 1 }
1;
END

# Stub: Slim::Utils::Network (needed by ProtocolHandler.pm)
write_stub($stub_dir, 'Slim::Utils::Network', <<'END');
package Slim::Utils::Network;
sub serverAddr { '127.0.0.1' }
1;
END

# Stub: Slim::Utils::Versions (needed by ProtocolHandler.pm)
write_stub($stub_dir, 'Slim::Utils::Versions', <<'END');
package Slim::Utils::Versions;
sub compareVersions { 0 }
1;
END

# Stub: Slim::Utils::Misc (needed by ProtocolHandler.pm)
write_stub($stub_dir, 'Slim::Utils::Misc', <<'END');
package Slim::Utils::Misc;
sub crackURL { ('127.0.0.1', 80, '/stream') }
1;
END

# Stub: Slim::Control::Request
write_stub($stub_dir, 'Slim::Control::Request', <<'END');
package Slim::Control::Request;
our $notify_count = 0;
sub notifyFromArray { $notify_count++ }
sub subscribe   { }
sub unsubscribe { }
sub addDispatch { }
1;
END

# Stub: Slim::Music::Info
write_stub($stub_dir, 'Slim::Music::Info', <<'END');
package Slim::Music::Info;
sub setCurrentTitle { }
1;
END

# Stub: Slim::Player::Protocols::HTTP
write_stub($stub_dir, 'Slim::Player::Protocols::HTTP', <<'END');
package Slim::Player::Protocols::HTTP;
sub new { bless {}, shift }
sub AUTOLOAD { }
sub can { 1 }
1;
END

# Stub: Plugins::SpotOn::API::SpClient with controllable $mock_track
# (re-pointed from a Plugins::SpotOn::API::Client stub in Phase 75 Plan 06 --
# ProtocolHandler.pm's _asyncRefetch now calls SpClient->getTrack, D-08)
write_stub($stub_dir, 'Plugins::SpotOn::API::SpClient', <<'END');
package Plugins::SpotOn::API::SpClient;
our $mock_track = undef;
sub getTrack {
    my ($class, $account_id, $track_id, $cb) = @_;
    $cb->($mock_track);
}
sub AUTOLOAD { }
1;
END

# Stub: Plugins::SpotOn::Helper with controllable getCapability
write_stub($stub_dir, 'Plugins::SpotOn::Helper', <<'END');
package Plugins::SpotOn::Helper;
our $helperCapabilities = {};
sub get { return '/usr/bin/false' }
sub init { }
sub getCapability {
    my ($class, $key) = @_;
    return $helperCapabilities->{$key} if $helperCapabilities && defined $helperCapabilities->{$key};
    return undef;
}
1;
END

# Stub: URI::Escape — not Perl core, bundled by LMS
write_stub($stub_dir, 'URI::Escape', <<'END');
package URI::Escape;
use Exporter 'import';
our @EXPORT_OK = qw(uri_escape);
sub uri_escape { my ($s) = @_; $s =~ s/([^A-Za-z0-9\-._~])/sprintf("%%%02X", ord($1))/ge; return $s; }
1;
END

# Stub: Plugins::SpotOn::Unified::DaemonManager (COMPAT-02 — new for canDirectStream coverage)
# helperForClient always returns a live mock helper on a fixed stream port so the
# Browse/Connect branches in canDirectStream() construct a daemon HTTP URL.
write_stub($stub_dir, 'Plugins::SpotOn::Unified::DaemonManager', <<'END');
package Plugins::SpotOn::Unified::DaemonManager;
sub helperForClient { return bless {}, 'MockDaemonHelper' }
sub scheduleInit { }
# 92-03 (D-06): the predicate the player page reads on every render; the cells set $PENDING
# (undef = nothing pending, the real predicate returns an empty list then)
our $PENDING;
sub pendingRestartReasons { return $PENDING ? $PENDING : () }
sub resolvePassthroughForClient { return 0 }
# 84-08: ProtocolHandler reaches the backend through the role. The backend
# pref is unset here (librespot), so the factory hands out the REAL
# Backend::Librespot over helperForClient above -- the COMPAT-02 cells keep
# exercising the production URL logic, not a copy.
# 84-13: $BACKEND switches the factory to the real Soloist role for the
# Settings::Player cells (default librespot, as before).
our $BACKEND = 'Plugins::SpotOn::Backend::Librespot';
sub backendClass { (my $f = "$BACKEND.pm") =~ s{::}{/}g; require $f; return $BACKEND }
sub backendFor {
    my ($class, $c) = @_;
    return undef unless defined $c;
    return backendClass()->new(ref $c ? $c->id : $c);
}

package MockDaemonHelper;
sub alive       { 1 }
sub _streamPort { 39755 }
1;
END

# ============================================================
# 83.3-02: stubs needed to load and exercise Settings::Player->handler()'s
# real soloistQuality save block (Quality.pm's applyChange is glob-overridden
# in the test itself, so none of these are ever hit by a real network call --
# they only need to make Settings::Player.pm and Quality.pm LOADABLE).
# ============================================================

write_stub($stub_dir, 'Slim::Web::Settings', <<'END');
package Slim::Web::Settings;
sub new     { bless {}, shift }
sub handler { }
sub AUTOLOAD { }
sub can     { 1 }
1;
END

write_stub($stub_dir, 'Slim::Web::HTTP::CSRF', <<'END');
package Slim::Web::HTTP::CSRF;
sub protectCommand { $_[1] }
sub protectName    { $_[1] }
sub protectURI     { $_[1] }
1;
END

write_stub($stub_dir, 'Slim::Utils::PluginManager', <<'END');
package Slim::Utils::PluginManager;
sub isEnabled { 0 }
1;
END

# Minimal -- Quality.pm's `use Slim::Player::Client;` only needs the module to
# be loadable; getClient/clients are never invoked by the applyChange-
# overridden test path below.
write_stub($stub_dir, 'Slim::Player::Client', <<'END');
package Slim::Player::Client;
our %clients;
sub getClient { my ($mac) = @_; return $clients{$mac || ''}; }
sub clients   { return values %clients; }
1;
END

# Minimal -- same reasoning: Quality.pm's `use` only needs it loadable.
write_stub($stub_dir, 'Slim::Networking::SimpleAsyncHTTP', <<'END');
package Slim::Networking::SimpleAsyncHTTP;
sub new  { return bless {}, shift }
sub post { }
1;
END

# 84-09 (W9): the two backend ROLE classes are per-file mocks in this core
# half -- it never loads the real Backend/Librespot.pm or Backend/Soloist.pm.
# The registry Plugins::SpotOn::Backend itself stays real: its classFor()
# `require`s these files from $stub_dir (first in @INC). Cells that need the
# real role logic live in the t/librespot and t/soloist halves.
write_stub($stub_dir, 'Plugins::SpotOn::Backend::Librespot', <<'END');
package Plugins::SpotOn::Backend::Librespot;
sub new { my ($class, $mac) = @_; return bless { mac => (ref $mac ? $mac->id : $mac) }, $class }
sub mac { return $_[0]->{mac} }
# Settings::Player asks the role for its quality table and capabilities;
# librespot has no Spotify quality control (supported => 0).
sub qualityInfo  { return { supported => 0, validLevels => [] } }
sub quality      { return 'unsupported' }
sub capabilities { return {} }
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::Backend::Soloist', <<'END');
package Plugins::SpotOn::Backend::Soloist;
sub new { my ($class, $mac) = @_; return bless { mac => (ref $mac ? $mac->id : $mac) }, $class }
sub mac { return $_[0]->{mac} }
sub qualityInfo  { return { supported => 0, validLevels => [] } }
sub quality      { return 'unsupported' }
sub capabilities { return {} }
1;
END

# ============================================================
# main:: constants
# ============================================================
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

# M5: SPOTON_CACHE_VERSION is defined in Plugin.pm (single source of truth);
# submodules resolve it via a fully-qualified call at load time. Production
# always compiles Plugin.pm first — provide the constant for standalone loads.
BEGIN {
    package Plugins::SpotOn::Plugin;
    use constant SPOTON_CACHE_VERSION => 4;
}

# Add to @INC
unshift @INC, $stub_dir, $project_dir;

# Pre-load stubs so subsequent `require` calls inside ProtocolHandler.pm find the stubs.
require Plugins::SpotOn::Helper;
require Plugins::SpotOn::API::SpClient;
require Plugins::SpotOn::Unified::DaemonManager;
require Slim::Control::Request;
require Slim::Web::Settings;
require Slim::Web::HTTP::CSRF;
require Slim::Utils::PluginManager;
require Slim::Player::Client;
require Slim::Networking::SimpleAsyncHTTP;

# ============================================================
# Load ProtocolHandler.pm
# ============================================================
require_ok('Plugins::SpotOn::ProtocolHandler') or BAIL_OUT("Failed to load ProtocolHandler.pm");

# ============================================================
# Mock client object — extended from t/11_track_history.t's MockClient with
# isSynced (canDirectStream Browse/Connect branches call it directly) and an
# explicit id() accessor for readability in per-case setup below.
# ============================================================
{
    package MockClient;
    use overload '""' => sub { ${$_[0]} };
    sub new { my $id = $_[1] // 'player1'; bless \$id, $_[0] }
    sub can { return 0 }
    sub master { $_[0] }
    sub isSynced { 0 }
    sub id { ${$_[0]} }
    sub playingSong { undef }
    sub currentPlaylistUpdateTime { 1 }
}

my $prefs = Slim::Utils::Prefs::preferences('plugin.spoton');

# ============================================================
# Group B: COMPAT-01 enum validation regex checks
#
# HONESTY NOTE (review finding): these assert a copy of the regex, not
# Settings/Player.pm handler execution — the per-player handler is covered
# by the grep acceptance criteria in Task 1 plus manual UAT. The GLOBAL
# handler gets real execution coverage in t/09_settings.t.
# ============================================================

subtest 'COMPAT-01: per-player streamingMode enum regex (global|direct|proxy)' => sub {
    my $re = qr/^(?:global|direct|proxy)$/;
    ok('global' =~ $re, 'per-player regex accepts global');
    ok('direct' =~ $re, 'per-player regex accepts direct');
    ok('proxy'  =~ $re, 'per-player regex accepts proxy');
    ok('bogus' !~ $re, 'per-player regex rejects an invalid value');
    ok(''      !~ $re, 'per-player regex rejects an empty string');
};

subtest 'COMPAT-01: global streamingMode enum regex (direct|proxy)' => sub {
    my $re = qr/^(?:direct|proxy)$/;
    ok('direct' =~ $re, 'global regex accepts direct');
    ok('proxy'  =~ $re, 'global regex accepts proxy');
    ok('global' !~ $re, 'global regex rejects "global" (not a valid global-scope value)');
    ok('bogus'  !~ $re, 'global regex rejects an invalid value');
    ok(''       !~ $re, 'global regex rejects an empty string');
};

# ============================================================
# 84-21 Task 1 (D-31 (2)): the three checkbox prefs (enableSpotifyConnect,
# disableDiscovery, enableAutoplay) are written ONLY when their `has_*`
# presence marker is posted. A browser omits an unchecked checkbox, so
# "pref_ absent" alone cannot tell "unchecked" from "field not on this form"
# -- the one-field POST that muted lavender-UAT for two days (a partial
# form flipped all three). Same handler call form as Group B.1 above.
# ============================================================
{
    # 84-09 (core half): Settings::Player is core and must load -- no
    # backend-conditional SKIP here. The backend role is the per-file mock
    # above (qualityInfo -> supported 0), so the handler never reaches a
    # Soloist module and needs no Soloist::Quality::applyChange override.
    require Plugins::SpotOn::Settings::Player;

    my $set3 = sub {
        my ($c, $conn, $disc, $auto) = @_;
        $prefs->client($c)->set('enableSpotifyConnect', $conn);
        $prefs->client($c)->set('disableDiscovery',     $disc);
        $prefs->client($c)->set('enableAutoplay',       $auto);
    };
    my $get3 = sub {
        my ($c) = @_;
        return join('/', map { $prefs->client($c)->get($_) // 'undef' }
            qw(enableSpotifyConnect disableDiscovery enableAutoplay));
    };

    # one-field POST: no has_* marker -> all three untouched
    my $c1 = MockClient->new('gate84211');
    $set3->($c1, 1, 0, 1);
    Plugins::SpotOn::Settings::Player->handler(
        $c1, { saveSettings => 1, pref_soloistQuality => 'global' }, sub { }, undef, undef);
    is($get3->($c1), '1/0/1', '84-21 D-31(2): a one-field POST leaves enableSpotifyConnect/disableDiscovery/enableAutoplay as they were');

    # full form, Connect box unchecked (marker present, pref_ absent)
    my $c2 = MockClient->new('gate84212');
    $set3->($c2, 1, 0, 1);
    Plugins::SpotOn::Settings::Player->handler(
        $c2, { saveSettings => 1,
               has_enableSpotifyConnect => 1,
               has_enableDiscovery => 1, pref_enableDiscovery => 1,
               has_enableAutoplay => 1,  pref_enableAutoplay => 1 },
        sub { }, undef, undef);
    is($get3->($c2), '0/0/1', '84-21 D-31(2): full form with the Connect box unchecked (marker, no pref_) turns Connect off');

    # crash-loop form: discovery box disabled -> its marker is not rendered
    my $c3 = MockClient->new('gate84213');
    $set3->($c3, 0, 0, 1);
    Plugins::SpotOn::Settings::Player->handler(
        $c3, { saveSettings => 1,
               has_enableSpotifyConnect => 1, pref_enableSpotifyConnect => 1,
               has_enableAutoplay => 1 },
        sub { }, undef, undef);
    is($get3->($c3), '1/0/0', '84-21 D-31(2): crash-loop form (no discovery marker) leaves disableDiscovery, turns autoplay off, Connect on');

    # discovery marker with the box checked / unchecked
    my $c4 = MockClient->new('gate84214');
    $set3->($c4, 1, 1, 1);
    Plugins::SpotOn::Settings::Player->handler(
        $c4, { saveSettings => 1, has_enableDiscovery => 1, pref_enableDiscovery => 1 }, sub { }, undef, undef);
    is($get3->($c4), '1/0/1', '84-21 D-31(2): discovery marker + checked box clears disableDiscovery, others untouched');
    Plugins::SpotOn::Settings::Player->handler(
        $c4, { saveSettings => 1, has_enableDiscovery => 1 }, sub { }, undef, undef);
    is($get3->($c4), '1/1/1', '84-21 D-31(2): discovery marker + unchecked box sets disableDiscovery, others untouched');

    # template: one hidden presence field per rendered checkbox, same condition
    my $tpl = "$project_dir/Plugins/SpotOn/HTML/EN/plugins/SpotOn/settings/player.html";
    my $html = do { open(my $fh, '<', $tpl) or die "$tpl: $!"; local $/; <$fh> };
    for my $n (qw(enableSpotifyConnect enableDiscovery enableAutoplay)) {
        like($html, qr/<input type="hidden" name="has_$n" value="1"\s*\/?>/,
            "84-21 D-31(2): player.html carries the hidden has_$n input");
    }
    # line-order assertions on the template text: the marker sits after the
    # condition's opener and no `[% END %]` closes it before the marker
    my $inside = sub {
        my ($opener, $marker) = @_;
        my $o = index($html, $opener);
        my $m = index($html, $marker);
        return 0 if $o < 0 || $m < $o;
        return index(substr($html, $o, $m - $o), '[% END %]') < 0 ? 1 : 0;
    };
    {
        # autoplay: the whole WRAPPER (its own END comes after the marker) sits inside the IF
        my $o = index($html, '[% IF canAutoplay %]');
        my $m = index($html, 'name="has_enableAutoplay"');
        my $c = index($html, 'name="pref_enableAutoplay"');
        ok($o >= 0 && $m > $o && $c > $o,
            '84-21 D-31(2): has_enableAutoplay and its checkbox both sit after the `[% IF canAutoplay %]` opener (same block)');
    }
    ok($inside->('[% UNLESS discoveryByCrashLoop %]', 'name="has_enableDiscovery"'),
        '84-21 D-31(2): has_enableDiscovery sits inside an open `[% UNLESS discoveryByCrashLoop %]` block');
}

# ============================================================
# 79-69 T2 (GH #151, D-36): the per-player setting connectPowerOff (switch the
# player off again after Spotify Connect, off by default) is a checkbox in the
# General section of the SpotOn Player page and follows the 84-21 D-31(2) rule:
# written ONLY with its has_connectPowerOff presence marker.
# ============================================================
{
    require Plugins::SpotOn::Settings::Player;
    my $post = sub { my ($c, $p) = @_; Plugins::SpotOn::Settings::Player->handler($c, $p, sub { }, undef, undef); };

    # a: a one-field POST (no marker) leaves the pref as it was - set stays set, unset stays unset
    my $ca = MockClient->new('t69a1');
    $prefs->client($ca)->set('connectPowerOff', 1);
    $post->($ca, { saveSettings => 1, pref_soloistQuality => 'global' });
    is($prefs->client($ca)->get('connectPowerOff'), 1, '79-69 T2 a: a one-field POST leaves connectPowerOff = 1 as it was');
    my $ca2 = MockClient->new('t69a2');
    $post->($ca2, { saveSettings => 1, pref_soloistQuality => 'global' });
    is($prefs->client($ca2)->get('connectPowerOff'), undef, '79-69 T2 a: a one-field POST leaves an unset connectPowerOff unset');

    # b: marker + checked stores 1; marker without the pref_ field stores 0
    my $cb = MockClient->new('t69b');
    $post->($cb, { saveSettings => 1, has_connectPowerOff => 1, pref_connectPowerOff => 1 });
    is($prefs->client($cb)->get('connectPowerOff'), 1, '79-69 T2 b: has_connectPowerOff with pref_connectPowerOff=1 stores 1');
    $post->($cb, { saveSettings => 1, has_connectPowerOff => 1 });
    is($prefs->client($cb)->get('connectPowerOff'), 0, '79-69 T2 b: the marker without the pref_ field stores 0');

    # c: render - 0 for an unset pref, 1 after it was stored
    my $cc = MockClient->new('t69c');
    my $pc = { };
    $post->($cc, $pc);
    is($pc->{connectPowerOff}, 0, '79-69 T2 c: render gives connectPowerOff 0 for an unset pref');
    $prefs->client($cc)->set('connectPowerOff', 1);
    my $pc2 = { };
    $post->($cc, $pc2);
    is($pc2->{connectPowerOff}, 1, '79-69 T2 c: render gives connectPowerOff 1 after it was stored');

    # d: template - hidden marker plus checkbox in the General section, after the Connect box, before the first backend block
    my $tpl  = "$project_dir/Plugins/SpotOn/HTML/EN/plugins/SpotOn/settings/player.html";
    my $html = do { open(my $fh, '<', $tpl) or die "$tpl: $!"; local $/; <$fh> };
    like($html, qr/<input type="hidden" name="has_connectPowerOff" value="1"\s*\/?>/,
        '79-69 T2 d: player.html carries the hidden has_connectPowerOff input');
    my $connect_box = index($html, 'name="pref_enableSpotifyConnect"');
    my $power_box   = index($html, 'name="pref_connectPowerOff"');
    my $marker      = index($html, 'name="has_connectPowerOff"');
    # 92-07 (GH #203): the one-line Soloist note next to the Connect switch is its own small
    # `IF backend == 'soloist'` block; it is not the Soloist section, so skip a block whose
    # body is only that note and look for the first real Soloist-only block.
    my $if_tag     = q{[% IF backend == 'soloist' %]};
    my $backend_if = -1;
    my $from       = 0;
    while ((my $at = index($html, $if_tag, $from)) >= 0) {
        my $end  = index($html, '[% END %]', $at);
        my $body = $end > $at ? substr($html, $at + length($if_tag), $end - $at - length($if_tag)) : '';
        if ($body =~ /PLUGIN_SPOTON_CONNECT_OFF_SOLOIST_NOTE/ && $body !~ /<input|WRAPPER|IF /) {
            $from = $at + 1;
            next;
        }
        $backend_if = $at;
        last;
    }
    ok($connect_box >= 0 && $power_box > $connect_box && $marker > $connect_box,
        '79-69 T2 d: the connectPowerOff checkbox and its marker sit after the Connect checkbox');
    ok($power_box >= 0 && $marker >= 0 && ($backend_if < 0 || ($power_box < $backend_if && $marker < $backend_if)),
        "79-69 T2 d: the checkbox and its marker sit before the first `[% IF backend == 'soloist' %]` block (General section, both backends)");
    my $wrap = index($html, 'WRAPPER setting title="PLUGIN_SPOTON_CONNECT_POWER_OFF" desc="PLUGIN_SPOTON_CONNECT_POWER_OFF_DESC"');
    ok($wrap > $connect_box && $wrap < $power_box,
        '79-69 T2 d: the setting WRAPPER carries the title and desc tokens');
    like($html, qr/PLUGIN_SPOTON_CONNECT_POWER_OFF_LABEL/, '79-69 T2 d: the checkbox label token is used');
}

# ============================================================
# Group C: i18n coverage — all 7 PLUGIN_SPOTON_STREAMING_MODE* keys exist
# with exactly the 11 required locale lines before the next blank line.
# ============================================================

subtest 'i18n: PLUGIN_SPOTON_STREAMING_MODE* keys have all 11 locales' => sub {
    my $strings_file = "$project_dir/Plugins/SpotOn/strings.txt";
    open(my $fh, '<', $strings_file) or BAIL_OUT("Cannot read strings.txt: $!");
    my @lines = <$fh>;
    close($fh);

    my @required_keys = qw(
        PLUGIN_SPOTON_STREAMING_MODE
        PLUGIN_SPOTON_STREAMING_MODE_DESC
        PLUGIN_SPOTON_STREAMING_MODE_DIRECT
        PLUGIN_SPOTON_STREAMING_MODE_PROXY
        PLUGIN_SPOTON_STREAMING_MODE_USE_GLOBAL
        PLUGIN_SPOTON_STREAMING_MODE_GLOBAL
        PLUGIN_SPOTON_STREAMING_MODE_GLOBAL_DESC
    );
    my @required_locales = sort qw(CS DA DE EN ES FR IT NL NO PL SV);

    for my $key (@required_keys) {
        my $found_idx;
        for my $i (0 .. $#lines) {
            my $line = $lines[$i];
            chomp $line;
            if ($line eq $key) {
                $found_idx = $i;
                last;
            }
        }
        ok(defined $found_idx, "i18n: $key exists as a line-anchored key header");
        next unless defined $found_idx;

        my %locales_seen;
        my $i = $found_idx + 1;
        while ($i <= $#lines) {
            my $line = $lines[$i];
            chomp $line;
            last if $line eq '';
            if ($line =~ /^\t([A-Z]{2})\t/) {
                $locales_seen{$1} = 1;
            }
            $i++;
        }
        is(join(',', sort keys %locales_seen), join(',', @required_locales),
            "i18n: $key has exactly the 11 required locale lines");
    }
};

# 79-60 Task 4: Settings::Player passes mp3Limit, the player's LMS "Bitrate limiting"
# (server pref maxBitrate) as text: the MP3 rule takes its rate from it (custom-convert.conf smp mp3 IFB).
{
    require Plugins::SpotOn::Settings::Player;
    # this file's Strings stub drops the token (string() joins the args after it); the cell
    # needs token and argument, so Player.pm's imported string() is shown both here
    no warnings 'redefine';
    local *Plugins::SpotOn::Settings::Player::string = sub { join(' ', grep { defined } @_) };
    my $sp = Slim::Utils::Prefs::preferences('server');
    my $c1 = MockClient->new('mp360a');
    $sp->client($c1)->set('maxBitrate', 192);
    my %p1;
    eval { Plugins::SpotOn::Settings::Player->handler($c1, \%p1, sub { }, undef, undef) };
    like($p1{mp3Limit} // '', qr/\APLUGIN_SPOTON_MP3_LIMIT_KBPS 192\z/, '79-60: maxBitrate 192 => mp3Limit from PLUGIN_SPOTON_MP3_LIMIT_KBPS with 192');
    my $c2 = MockClient->new('mp360b');
    $sp->client($c2)->set('maxBitrate', 0);
    my %p2;
    eval { Plugins::SpotOn::Settings::Player->handler($c2, \%p2, sub { }, undef, undef) };
    is($p2{mp3Limit} // '', 'PLUGIN_SPOTON_MP3_LIMIT_NONE', '79-60: maxBitrate 0 => "no limit" text');
    my $c3 = MockClient->new('mp360c');
    my %p3;
    eval { Plugins::SpotOn::Settings::Player->handler($c3, \%p3, sub { }, undef, undef) };
    is($p3{mp3Limit} // '', 'PLUGIN_SPOTON_MP3_LIMIT_NONE', '79-60: maxBitrate unset => "no limit" text');
}


# End-gap early EOF: ProtocolHandler::bufferThreshold gives the gapless continuation stream (the
# backend role answers query('earlyEndContinues') with 1) a small threshold; every other stream gets
# what Squeezebox.pm play() computes without the method (bitrate/8 * bufferSecs / 1000, max 255,
# 20 without a bitrate; bufferSecs unset here -> 3).
{
    package EEBackendStub;
    sub new   { my ($c, $a) = @_; return bless { a => $a, asked => [] }, $c; }
    sub query { my ($s, $w, %a) = @_; push @{ $s->{asked} }, [ $w, $a{url} ]; return $w eq 'earlyEndContinues' ? $s->{a} : undef; }
    package EEBackendDies;
    sub query { die "backend gone\n" }
    package EESong;
    sub new           { my ($c, $br) = @_; return bless { br => $br }, $c; }
    sub streambitrate { return $_[0]{br}; }
    package EEController;    # like Slim::Player::StreamingController: streamingSong, NO song method
    sub new           { my ($c, $song) = @_; return bless { song => $song }, $c; }
    sub streamingSong { return $_[0]{song}; }
    package EEClient;
    sub new        { my ($c, $br) = @_; return bless { ctl => EEController->new(EESong->new($br)) }, $c; }
    sub controller { return $_[0]{ctl}; }
    sub id         { return 'ee:00:00:00:00:01'; }
    package main;

    require Plugins::SpotOn::ProtocolHandler;
    require Plugins::SpotOn::Unified::DaemonManager;
    no warnings qw(redefine once);
    my $be;
    local *Plugins::SpotOn::Unified::DaemonManager::backendFor = sub { return $be; };
    my $PH  = 'Plugins::SpotOn::ProtocolHandler';
    my $url = 'spoton://track:eeNextTitle0000000000';

    $be = EEBackendStub->new(1);
    is($PH->bufferThreshold(EEClient->new(705600), $url), 20, 'early-end: the continuation stream gets 20 KB');
    is_deeply($be->{asked}, [ [ 'earlyEndContinues', $url ] ], 'early-end: asked the backend role for exactly this url');

    $be = EEBackendStub->new(0);
    is($PH->bufferThreshold(EEClient->new(705600), $url), 255, 'early-end: any other FLAC stream keeps LMS\'s 255 KB');
    is($PH->bufferThreshold(EEClient->new(320000), $url), 120, 'early-end: a 320 kbps stream keeps LMS\'s 120 KB');
    is($PH->bufferThreshold(EEClient->new(undef), $url), 20, 'early-end: no known bitrate -> LMS\'s 20 KB');

    $be = EEBackendStub->new(undef);
    is($PH->bufferThreshold(EEClient->new(705600), $url), 255, 'early-end: a backend without an opinion (librespot) -> LMS\'s value');
    $be = undef;
    is($PH->bufferThreshold(EEClient->new(705600), $url), 255, 'early-end: no backend role at all -> LMS\'s value');
    $be = bless {}, 'EEBackendDies';
    is($PH->bufferThreshold(EEClient->new(705600), $url), 255, 'early-end: a backend query that dies -> LMS\'s value, no die');
    my $bare = bless {}, 'EEClientNoController';
    is($PH->bufferThreshold($bare, $url), 20, 'early-end: a client without a controller -> 20, no die');
}

# LMS's Pipeline frees its source (the handler's stream object, ProtocolHandler::Stream) between the transcoder's EAGAIN and the caller's errno
# check; RemoteStream::DESTROY closes the closed socket again (EBADF). The handler's DESTROY keeps $!.
{
    use Errno qw(EAGAIN EBADF);
    no warnings 'redefine';
    local *Slim::Player::Protocols::HTTP::DESTROY = sub { $! = EBADF; $@ = 'parent destroy'; };
    {
        package Test::PlainSource;
        our @ISA = ('Slim::Player::Protocols::HTTP');
    }
    my $plain = bless {}, 'Test::PlainSource';
    $! = EAGAIN;
    undef $plain;
    is($! + 0, EBADF, 'DESTROY errno: a source without the guard turns the EAGAIN into EBADF (the LMS bug)');

    my $ours = bless {}, 'Plugins::SpotOn::ProtocolHandler::Stream';
    $! = EAGAIN;
    $@ = '';
    undef $ours;
    is($! + 0, EAGAIN, "DESTROY errno: SpotOn's handler keeps the EAGAIN across its destruction");
    is($@, '', 'DESTROY errno: and $@');

    local *Slim::Player::Protocols::HTTP::DESTROY = sub { $! = EBADF; die "boom\n" };
    my $dying = bless {}, 'Plugins::SpotOn::ProtocolHandler::Stream';
    $! = EAGAIN;
    my $warned = '';
    local $SIG{__WARN__} = sub { $warned .= $_[0] };
    undef $dying;
    is($! + 0, EAGAIN, 'DESTROY errno: a parent DESTROY that dies changes nothing either');
    is($warned, '', 'DESTROY errno: and warns nothing');
}

# 92-03 (GH #232, D-06): the player settings page says a saved change waits - on EVERY render while the
# restart is pending (after a save here, after a reload, after a global save), never decided by the save branch.
{
    require Plugins::SpotOn::Settings::Player;
    no warnings 'redefine';
    my $DMS = 'Plugins::SpotOn::Unified::DaemonManager';
    my $run = sub {
        my ($id, $pending, %post) = @_;
        local $Plugins::SpotOn::Unified::DaemonManager::PENDING = $pending;
        my $c = MockClient->new($id);
        my %p = %post;
        Plugins::SpotOn::Settings::Player->handler($c, \%p, sub { }, undef, undef);
        return \%p;
    };
    is($run->('pr4a', { branch => 'live', reasons => ['format'] })->{restartDeferred}, 'live',
        'PR-4a: a plain render (no save) while a restart is pending shows the live note');
    is($run->('pr4b', { branch => 'snapshot', reasons => ['format'] })->{restartDeferred}, 'snapshot',
        'PR-4b: the snapshot branch is passed through as it is');
    ok(!$run->('pr4c', undef)->{restartDeferred}, 'PR-4c: nothing pending -> no note');
    {
        local *Plugins::SpotOn::Unified::DaemonManager::pendingRestartReasons;   # the sub is gone: can() is false
        ok(!$DMS->can('pendingRestartReasons'), 'PR-4c: setup - the manager has no pendingRestartReasons');
        my $p = eval { $run->('pr4c2', { branch => 'live', reasons => ['x'] }) };
        is($@, '', 'PR-4c: a manager without the predicate does not die the render');
        ok(!($p && $p->{restartDeferred}), 'PR-4c: and shows no note');
    }
    is($run->('pr4d', { branch => 'live', reasons => ['bitrate'] }, saveSettings => 1)->{restartDeferred}, 'live',
        'PR-4d: a save on this page shows the note at once');
}

# ============================================================
# 94-02 (CONN-01, D-04): the Connect-off note next to the Connect switch tells the lazy behaviour. It is still its
# own paragraph under `IF backend == 'soloist'`, outside every input, and its text no longer says the player is
# still listed in the Spotify app (an idle lazy player is not).
# ============================================================
{
    my $html = do { open(my $fh, '<', "$project_dir/Plugins/SpotOn/HTML/EN/plugins/SpotOn/settings/player.html") or die "player.html: $!"; local $/; <$fh> };
    like($html, qr/\[% IF backend == 'soloist' %\]\s*<p[^>]*>\[% 'PLUGIN_SPOTON_CONNECT_OFF_SOLOIST_NOTE' \| string %\]<\/p>\s*\[% END %\]/,
        "94-02: the Connect-off note stays its own paragraph under IF backend == 'soloist', outside any input");
    my $connect_at = index($html, 'name="pref_enableSpotifyConnect"');
    my $note_at    = index($html, "'PLUGIN_SPOTON_CONNECT_OFF_SOLOIST_NOTE'");
    ok($connect_at >= 0 && $note_at > $connect_at, '94-02: the note sits after the Connect switch');
    unlike($html, qr/is listed in the Spotify app whatever this switch says/, '94-02: the template comment no longer states the retired always-listed behaviour');
    my $strings = do { open(my $fh, '<:raw', "$project_dir/Plugins/SpotOn/strings.txt") or die "strings.txt: $!"; local $/; <$fh> };
    my ($en) = $strings =~ /^PLUGIN_SPOTON_CONNECT_OFF_SOLOIST_NOTE\n(?:\t[A-Z]{2}\t[^\n]*\n)*?\tEN\t([^\n]*)\n/m;
    ok(defined $en && $en =~ /disappears from the Spotify app while the player is idle/ && $en !~ /still listed/, '94-02: the EN note says the idle player\'s device disappears from the Spotify app');
}

# ============================================================
# 97.1-08 (D-17, option a): the two streaming-mode help texts say only what the code does. Direct applies only where
# LMS hands the stream on unchanged (Soloist: PCM in Browse and Connect; librespot: PCM and OGG in Browse, only OGG
# under Spotify Connect), never for grouped players; FLAC and MP3 always go through LMS. Read from the line-anchored
# strings.txt blocks, raw bytes (no `use utf8` in this file, so the byte patterns below are UTF-8 as well).
# ============================================================
subtest '97.1-08 help text' => sub {
    my $strings_file = "$project_dir/Plugins/SpotOn/strings.txt";
    open(my $fh, '<:raw', $strings_file) or BAIL_OUT("Cannot read strings.txt: $!");
    my @lines = <$fh>;
    close($fh);

    my $block = sub {
        my ($key) = @_;
        my %v;
        my $at;
        for my $i (0 .. $#lines) { (my $l = $lines[$i]) =~ s/\r?\n\z//; if ($l eq $key) { $at = $i; last } }
        return \%v unless defined $at;
        for my $i ($at + 1 .. $#lines) {
            (my $l = $lines[$i]) =~ s/\r?\n\z//;
            last if $l eq '';
            $v{$1} = $2 if $l =~ /^\t([A-Z]{2})\t(.*)\z/;
        }
        return \%v;
    };
    my @keys = qw(PLUGIN_SPOTON_STREAMING_MODE_DESC PLUGIN_SPOTON_STREAMING_MODE_GLOBAL_DESC);
    my %t    = map { $_ => $block->($_) } @keys;

    ok(!(grep { ($t{$_}{DE} // '') !~ /gruppierte/i } @keys),
        '97.1-08 HT-1: the DE value of both keys says "gruppierte" (grouped players)');
    ok(!(grep { ($t{$_}{EN} // '') !~ /grouped/i } @keys),
        '97.1-08 HT-2: the EN value of both keys says "grouped"');
    my @missing = grep { my $v = $t{$_->[0]}{$_->[1]} // ''; $v !~ /PCM/ || $v !~ /OGG/ || $v !~ /FLAC/ || $v !~ /MP3/ }
                  map { my $k = $_; map { [$k, $_] } qw(DE EN) } @keys;
    ok(!@missing, '97.1-08 HT-3: DE and EN of both keys name PCM, OGG, FLAC and MP3')
        or diag('missing in: ' . join(', ', map { "$_->[0]/$_->[1]" } @missing));
    like($t{PLUGIN_SPOTON_STREAMING_MODE_DESC}{EN} // '', qr/If unsure, leave on Global\.\z/,
        '97.1-08 HT-4: the EN per-player text still ends with "If unsure, leave on Global."');
    like($t{PLUGIN_SPOTON_STREAMING_MODE_DESC}{DE} // '', qr/Im Zweifel bei Global belassen\.\z/,
        '97.1-08 HT-4: the DE per-player text still ends with "Im Zweifel bei Global belassen."');
    ok(!(grep { ($t{$_}{DE} // '') =~ /synchronisi/i } @keys),
        '97.1-08 HT-5: neither key in DE uses the word for synchronised players');
    my @dash;
    for my $k (@keys) {
        for my $loc (sort keys %{ $t{$k} }) { push @dash, "$k/$loc" if $t{$k}{$loc} =~ /\xE2\x80[\x93\x94]/ }
    }
    ok(!@dash, '97.1-08 HT-6: no value of either key in any language holds an en or em dash')
        or diag('dash in: ' . join(', ', @dash));

    # HT-7: every one of the eleven languages of both keys names the four formats.
    my @locs = qw(CS DA DE EN ES FR IT NL NO PL SV);
    my @lack;
    for my $k (@keys) {
        for my $loc (@locs) {
            my $v = $t{$k}{$loc} // '';
            push @lack, "$k/$loc" if $v !~ /PCM/ || $v !~ /OGG/ || $v !~ /FLAC/ || $v !~ /MP3/;
        }
    }
    ok(!@lack, '97.1-08 HT-7: all eleven languages of both keys name PCM, OGG, FLAC and MP3')
        or diag('lacking: ' . join(', ', @lack));

    # HT-8: the old unconditional claim is gone in every language. The old sentences are what each language said at
    # the phase base 53967d85 (git show 53967d85:Plugins/SpotOn/strings.txt): per-player key = its second sentence,
    # global key = its "Direct = ..." clause. Held here as raw UTF-8 bytes so the cell needs no git history (a shallow
    # checkout or an archive tree has none).
    my %old = (
        PLUGIN_SPOTON_STREAMING_MODE_DESC => {
            CS => "P\xC5\x99\xC3\xADm\xC3\xBD streamuje p\xC5\x99\xC3\xADmo z d\xC3\xA9mona SpotOn.",
            DA => "Direkte streamer direkte fra SpotOn-d\xC3\xA6monen.",
            DE => "Direkt streamt direkt vom SpotOn-Daemon.",
            EN => "Direct streams straight from the SpotOn daemon.",
            ES => "Directo transmite directamente desde el daemon de SpotOn.",
            FR => "Direct diffuse directement depuis le d\xC3\xA9mon SpotOn.",
            IT => "Diretto trasmette direttamente dal demone SpotOn.",
            NL => "Direct streamt rechtstreeks vanaf de SpotOn-daemon.",
            NO => "Direkte str\xC3\xB8mmer rett fra SpotOn-daemonen.",
            PL => "Bezpo\xC5\x9Bredni strumieniuje bezpo\xC5\x9Brednio z demona SpotOn.",
            SV => "Direkt str\xC3\xB6mmar direkt fr\xC3\xA5n SpotOn-demonen.",
        },
        PLUGIN_SPOTON_STREAMING_MODE_GLOBAL_DESC => {
            CS => "P\xC5\x99\xC3\xADm\xC3\xBD = p\xC5\x99ehr\xC3\xA1va\xC4\x8De streamuj\xC3\xAD p\xC5\x99\xC3\xADmo z d\xC3\xA9mona SpotOn",
            DA => "Direkte = afspillere streamer direkte fra SpotOn-d\xC3\xA6monen",
            DE => "Direkt = Player streamen direkt vom SpotOn-Daemon",
            EN => "Direct = players stream straight from the SpotOn daemon",
            ES => "Directo = los reproductores transmiten directamente desde el daemon de SpotOn",
            FR => "Direct = les lecteurs diffusent directement depuis le d\xC3\xA9mon SpotOn",
            IT => "Diretto = i lettori trasmettono direttamente dal demone SpotOn",
            NL => "Direct = spelers streamen rechtstreeks vanaf de SpotOn-daemon",
            NO => "Direkte = spillere str\xC3\xB8mmer rett fra SpotOn-daemonen",
            PL => "Bezpo\xC5\x9Bredni = odtwarzacze strumieniuj\xC4\x85 bezpo\xC5\x9Brednio z demona SpotOn",
            SV => "Direkt = spelare str\xC3\xB6mmar direkt fr\xC3\xA5n SpotOn-demonen",
        },
    );
    my @kept;
    for my $k (@keys) {
        for my $loc (@locs) {
            my $v = $t{$k}{$loc} // '';
            push @kept, "$k/$loc" if $v eq '' || index($v, $old{$k}{$loc}) >= 0;
        }
    }
    ok(!@kept, '97.1-08 HT-8: no language of either key keeps the phase-base unconditional "Direct streams straight from the daemon"')
        or diag('kept: ' . join(', ', @kept));
};

# ============================================================
# 97.1-14 (Fable review, answer g): the help texts say nothing the code does not do. Streaming mode: an explicitly
# chosen PCM under librespot goes through LMS as well (DaemonManager streaming path), so every language names
# librespot a third time for that case. Volume normalization with Soloist: the restart waits while the player is
# the selected device in the Spotify app or holds a paused or starting title (97.1-14 WR-2), and a failed write
# shows on SpotOn's status page (IN-5); every language names Spotify and SpotOn, and EN no longer promises
# "never in the middle of a title".
# ============================================================
subtest '97.1-14 help text' => sub {
    my $strings_file = "$project_dir/Plugins/SpotOn/strings.txt";
    open(my $fh, '<:raw', $strings_file) or BAIL_OUT("Cannot read strings.txt: $!");
    my @lines = <$fh>;
    close($fh);
    my $block = sub {
        my ($key) = @_;
        my (%v, $at);
        for my $i (0 .. $#lines) { (my $l = $lines[$i]) =~ s/\r?\n\z//; if ($l eq $key) { $at = $i; last } }
        return \%v unless defined $at;
        for my $i ($at + 1 .. $#lines) {
            (my $l = $lines[$i]) =~ s/\r?\n\z//;
            last if $l eq '';
            $v{$1} = $2 if $l =~ /^\t([A-Z]{2})\t(.*)\z/;
        }
        return \%v;
    };
    my @locs = qw(CS DA DE EN ES FR IT NL NO PL SV);
    my @short;
    for my $k (qw(PLUGIN_SPOTON_STREAMING_MODE_DESC PLUGIN_SPOTON_STREAMING_MODE_GLOBAL_DESC)) {
        my $t = $block->($k);
        for my $loc (@locs) {
            my $n = () = ($t->{$loc} // '') =~ /librespot/g;
            push @short, "$k/$loc($n)" if $n < 3;
        }
    }
    ok(!@short, '97.1-14 HT-9: every language of both streaming keys names the explicit PCM choice under librespot (librespot three times)')
        or diag('short: ' . join(', ', @short));
    my $n  = $block->('PLUGIN_SPOTON_NORMALIZATION_DESC');
    my @miss = grep { ($n->{$_} // '') !~ /Spotify/ || ($n->{$_} // '') !~ /SpotOn/ } @locs;
    ok(!@miss, '97.1-14 HT-10: every language of the normalization text names the Spotify app and SpotOn\'s status page')
        or diag('missing in: ' . join(', ', @miss));
    unlike($n->{EN} // '', qr/never in the middle of a title/, '97.1-14 HT-10: EN no longer promises "never in the middle of a title"');
    my @dash = grep { ($n->{$_} // '') =~ /\xE2\x80[\x93\x94]/ } @locs;
    ok(!@dash, '97.1-14 HT-10: no en or em dash in any language') or diag(join(', ', @dash));
    # 97.1-14 WR-8 / IN-8 (Fable delta review 1): the device wait ends 10 minutes after the last playback, and a
    # restore that keeps failing has a way out (unpair and pair again) that TROUBLESHOOTING names.
    my $sess = $block->('PLUGIN_SPOTON_PLAYER_RESTART_DEFERRED_SESSION');
    my @no10 = map { my ($k, $t) = @$_; map { "$k/$_" } grep { ($t->{$_} // '') !~ /\b10\b/ } @locs }
               (['NORMALIZATION_DESC', $n], ['RESTART_DEFERRED_SESSION', $sess]);
    ok(!@no10, '97.1-14 HT-12: every language of the normalization text and the waiting note names the 10 minutes')
        or diag('without 10: ' . join(', ', @no10));
    # 97.1-14 IN-12: a tree without the file (the mutant scripts' `git archive HEAD Plugins t`) fails this one cell,
    # it never stops the whole prove run
    open(my $tf, '<:raw', "$project_dir/TROUBLESHOOTING.md")
        or do { fail("97.1-14 HT-12: TROUBLESHOOTING.md readable ($!)"); return; };
    my $tr = do { local $/; <$tf> };
    close($tf);
    my ($sec) = $tr =~ /(### Soloist: quieter than librespot.*?)(?=\n### )/s;
    ok(defined $sec && $sec =~ /10 minutes/ && $sec =~ /restore_pending/ && $sec =~ /unpair/i,
        '97.1-14 HT-12: TROUBLESHOOTING names the 10 minutes, restore_pending and unpairing as the way out');
};

done_testing();
