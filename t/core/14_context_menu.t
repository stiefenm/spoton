#!/usr/bin/perl
use strict;
use warnings;
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Cwd qw(abs_path);
use Digest::MD5 qw(md5_hex);
use MIME::Base64 ();

# Resolve project root
my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));   # t/<group>/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

# Create a temporary directory for LMS stubs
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
# LMS Module Stubs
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
# Exports logger() into caller namespace so bare 'logger(...)' calls work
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
sub addLogCategory { return bless {}, 'Slim::Utils::Log' }
sub logger {
    return bless { _calls => [] }, 'Slim::Utils::Log';
}
sub info     { }
sub warn     { }
sub error    { }
sub debug    { }
sub is_info  { 0 }
sub is_debug { 0 }
sub AUTOLOAD { }
sub can      { 1 }
1;
END

# Stub: Slim::Utils::Prefs
# Exports preferences() into caller namespace; supports client() for per-player prefs
my $prefs_cache_dir = $cache_dir;
write_stub($stub_dir, 'Slim::Utils::Prefs', <<"END");
package Slim::Utils::Prefs;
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
    if (exists \$_ns_store{ \$self->{_ns} }) {    # 92-13: the server namespace is settable (maxPlaylistLength, itemsPerPage)
        \$_ns_store{ \$self->{_ns} }{\$key} = \$val;
        return;
    }
    \$_store{ \$self->{_ns} }{\$key} = \$val;
}

sub client {
    my (\$self, \$client) = \@_;
    my \$client_id = ref \$client ? \$client->id : (\$client // 'default');
    return bless { _ns => \$self->{_ns} . '_client_' . \$client_id }, 'Slim::Utils::Prefs';
}

sub remove {
    my (\$self, \$key) = \@_;
    delete \$_store{ \$self->{_ns} }{\$key};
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

# Stub: Slim::Utils::Cache (in-memory, shared package store)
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
# 92-13 (GH #238): a queue, so that a test can step through the timers the plugin sets
our @queue;
sub setTimer   { my ($obj, $when, $cb, @args) = @_; push @queue, [ $obj, $when, $cb, @args ]; return }
sub killTimers { }
1;
END

# Stub: Slim::Utils::Strings
# Exports string() and cstring(); identity function (returns key as-is)
write_stub($stub_dir, 'Slim::Utils::Strings', <<'END');
package Slim::Utils::Strings;
use parent 'Exporter';
our @EXPORT_OK = qw(string cstring);
sub import {
    my $class = shift;
    my $caller = caller;
    my @requested = @_;
    no strict 'refs';
    for my $fn (@requested) {
        *{"${caller}::${fn}"} = \&{$fn};
    }
}
sub string  { $_[1] }
sub cstring { $_[1] }
1;
END

# Stub: Slim::Utils::Unicode
write_stub($stub_dir, 'Slim::Utils::Unicode', <<'END');
package Slim::Utils::Unicode;
sub utf8toLatin1Transliterate { $_[1] }
1;
END

# Stub: Slim::Utils::Versions (imported by ProtocolHandler but not used directly)
write_stub($stub_dir, 'Slim::Utils::Versions', <<'END');
package Slim::Utils::Versions;
sub new         { bless {}, shift }
sub compareVersions { 0 }
sub AUTOLOAD    { }
sub can         { 1 }
1;
END

# Stub: Slim::Utils::Network (provides serverAddr for ProtocolHandler)
write_stub($stub_dir, 'Slim::Utils::Network', <<'END');
package Slim::Utils::Network;
sub serverAddr { '127.0.0.1' }
sub hostName   { 'localhost' }
sub AUTOLOAD   { }
1;
END

# Stub: JSON::XS (delegating to JSON::PP — JSON::XS not available in test env)
write_stub($stub_dir, 'JSON::XS', <<'END');
package JSON::XS;
use parent 'Exporter';
our @EXPORT_OK = qw(encode_json decode_json);
use JSON::PP ();
sub encode_json { JSON::PP::encode_json($_[0]) }
sub decode_json { JSON::PP::decode_json($_[0]) }
1;
END

# Stub: JSON::XS::VersionOneAndTwo (used by some LMS modules)
write_stub($stub_dir, 'JSON::XS::VersionOneAndTwo', <<'END');
package JSON::XS::VersionOneAndTwo;
use parent 'Exporter';
our @EXPORT = qw(from_json to_json);
use JSON::PP ();
sub from_json { JSON::PP::decode_json($_[0]) }
sub to_json   { JSON::PP::encode_json($_[0]) }
1;
END

# Stub: Time::HiRes (pass-through to real module)
write_stub($stub_dir, 'Time::HiRes', <<'END');
package Time::HiRes;
use POSIX qw();
sub time  { POSIX::floor(CORE::time()) + 0 }
sub sleep { CORE::sleep($_[1]) }
1;
END

# File::Spec::Functions is a core module — no stub needed, use the real one.
# A previous stub broke File::Spec::catdir resolution when Credentials.pm
# was lazy-loaded after tests completed.

# Stub: Slim::Plugin::OPMLBased (base class for Plugin.pm)
write_stub($stub_dir, 'Slim::Plugin::OPMLBased', <<'END');
package Slim::Plugin::OPMLBased;
sub new           { bless {}, shift }
sub initPlugin    { }
sub _pluginDataFor { }
sub AUTOLOAD      { }
sub can           { 1 }
1;
END

# 99-03: Pathfinder.pm (required for the real _mapEpisode) uses it
write_stub($stub_dir, 'Slim::Networking::SimpleAsyncHTTP', <<'END');
package Slim::Networking::SimpleAsyncHTTP;
sub new  { bless {}, shift }
sub get  { }
sub post { }
1;
END

# Stub: Slim::Player::ProtocolHandlers
write_stub($stub_dir, 'Slim::Player::ProtocolHandlers', <<'END');
package Slim::Player::ProtocolHandlers;
sub registerHandler { }
1;
END

# Stub: Slim::Player::TranscodingHelper (used by Plugin.pm)
write_stub($stub_dir, 'Slim::Player::TranscodingHelper', <<'END');
package Slim::Player::TranscodingHelper;
our %commandTable;
sub getConvertCommand2 { return ('command', 'type', 'F', 'T', 0, 1) }
sub Conversions { return \%commandTable }
sub AUTOLOAD { }
sub can { 1 }
1;
END

# Stub: Slim::Formats::RemoteStream (base class for ProtocolHandler.pm)
write_stub($stub_dir, 'Slim::Formats::RemoteStream', <<'END');
package Slim::Formats::RemoteStream;
sub new      { bless {}, shift }
sub AUTOLOAD { }
sub can      { 1 }
1;
END

# Stub: Slim::Menu::TrackInfo (registerInfoProvider — only needed if initPlugin is called)
write_stub($stub_dir, 'Slim::Menu::TrackInfo', <<'END');
package Slim::Menu::TrackInfo;
our ($next_feed, @menu_calls);
sub registerInfoProvider { }
sub menu {
    my $class = shift;
    push @menu_calls, [@_];
    return $next_feed;
}
1;
END

# Stub: Slim::Schema (quick 261113-b91: _trackInfoItemsCLI requires it at call
# time; CI has no LMS tree, so the stub must exist and records its calls)
write_stub($stub_dir, 'Slim::Schema', <<'END');
package Slim::Schema;
our ($next_object, @calls);
sub objectForUrl {
    my $class = shift;
    push @calls, ['objectForUrl', [@_]];
    return $next_object;
}
sub updateOrCreate {
    my $class = shift;
    push @calls, ['updateOrCreate', [@_]];
    return undef;
}
1;
END

# Stub: Slim::Control::XMLBrowser (quick 261113-b91: records cliQuery calls)
write_stub($stub_dir, 'Slim::Control::XMLBrowser', <<'END');
package Slim::Control::XMLBrowser;
our @calls;
sub cliQuery {
    push @calls, [@_];
    return;
}
1;
END

# Stub: Plugins::SpotOn::Helper (used by _typeString in Plugin.pm; lazy-required)
write_stub($stub_dir, 'Plugins::SpotOn::Helper', <<'END');
package Plugins::SpotOn::Helper;
our $helperCapabilities = {};
sub get  { return '/usr/bin/false' }
sub init { }
sub getCapability {
    my ($class, $key) = @_;
    return $helperCapabilities->{$key} if $helperCapabilities && defined $helperCapabilities->{$key};
    return undef;
}
1;
END

# Stub: URI::Escape (bundled by LMS; not in standard Perl)
write_stub($stub_dir, 'URI::Escape', <<'END');
package URI::Escape;
use Exporter 'import';
our @EXPORT_OK = qw(uri_escape);
sub uri_escape {
    my ($s) = @_;
    $s =~ s/([^A-Za-z0-9\-._~])/sprintf("%%%02X", ord($1))/ge;
    return $s;
}
1;
END

# Stub: Plugins::SpotOn::API::WebPlayer (Phase 52 Plan 04 -- state() gates
# Made For You visibility in _homeFeed; controllable via $next_state so
# every degradation branch (empty/secrets_down/expired/valid) can be driven
# from the test without depending on WebPlayer's real internals (Plan 01,
# out of this plan's scope).
write_stub($stub_dir, 'Plugins::SpotOn::API::WebPlayer', <<'END');
package Plugins::SpotOn::API::WebPlayer;
our $next_state = 'valid';
sub state { return $next_state }
1;
END

# Stub: Plugins::SpotOn::API::SpClient (85-08, decision-D17 pathfinder-login5-plus-
# rootlist) -- getMadeForYou() drives _madeForYouFeed, _hasLogin5Creds() gates the
# Made For You entry of _homeFeed, getPlaylistItems() serves every playlist drill-
# down (Spotify-made 37i9 mixes included). Controllable via $next_has_login5,
# $next_mfy/$next_mfy_err and $next_playlist_items so success, empty-merge and
# error paths can all be exercised without a real SpClient.pm.
write_stub($stub_dir, 'Plugins::SpotOn::API::SpClient', <<'END');
package Plugins::SpotOn::API::SpClient;
use constant TRACK_META_FORMAT => 2;   # 79-43 (D-33 FULL-3 CR-01): the format marker of the real module
use constant SPOTON_DEFAULT_CLIENT_ID => 'test-client-id-stub';
use constant SPCLIENT_RATE_LIMIT_KEY => 'spoton_spclient_rate_limit';   # WR-03: tied to SpClient.pm by a source check
our $next_has_login5        = 1;
our $next_mfy               = { items => [], source => 'pathfinder' };
our $next_mfy_err           = undef;
our $next_playlist_items    = { items => [], total => 0 };
our @mfy_calls              = ();
our @playlist_items_calls   = ();
our $next_top               = undef;
our $next_top_err           = undef;
our @top_calls              = ();
our $next_search            = {};
our $next_search_err        = undef;
our @search_calls           = ();
our $next_artist_albums     = { items => [], total => 0, offset => 0, limit => 10 };   # 87.1-02: getArtistAlbums (plan 03 reuses it)
our @artist_albums_calls    = ();
sub _hasLogin5Creds { return $next_has_login5 }
sub getMadeForYou {
    my ($class, $accountId, $cb) = @_;
    push @mfy_calls, [$accountId];
    $cb->($next_mfy, $next_mfy_err);
}
our $playlist_items_hook = undef;    # 92-13: when set, answers instead of $next_playlist_items: ($params, $cb)
sub getPlaylistItems {
    my ($class, $accountId, $playlistId, $params, $cb) = @_;
    push @playlist_items_calls, [$accountId, $playlistId, $params];
    return $playlist_items_hook->($params, $cb) if $playlist_items_hook;
    $cb->($next_playlist_items);
}
our $saved_tracks_hook = undef;      # 92-13: ($params, $cb); default answer is an empty list
our @saved_tracks_calls = ();
sub getSavedTracks {
    my ($class, $accountId, $params, $cb) = @_;
    push @saved_tracks_calls, [$accountId, $params];
    return $saved_tracks_hook->($params, $cb) if $saved_tracks_hook;
    $cb->({ items => [], total => 0 });
}
sub trackBatchSize { return 100 }
sub getTopTracks {
    my ($class, $accountId, $params, $cb) = @_;
    push @top_calls, [$accountId, $params];
    $cb->($next_top, $next_top_err);
}
sub search {
    my ($class, $accountId, $params, $cb) = @_;
    push @search_calls, [$accountId, $params];
    $cb->($next_search, $next_search_err);
}
sub getArtistAlbums {
    my ($class, $accountId, $artistId, $params, $cb) = @_;
    push @artist_albums_calls, [$accountId, $artistId, $params];
    $cb->($next_artist_albums);
}
sub pageLimit { return 10 }
# GH #82: radio
use constant RADIO_STATION_COUNT => 50;
our ($next_radio, $next_radio_err, @radio_calls, $next_station, $next_station_err, @station_calls);
sub getRadio {
    my ($class, $accountId, $seed, $cb) = @_;
    push @radio_calls, [$accountId, $seed];
    $cb->($next_radio, $next_radio_err);
}
sub getRadioStationTracks {
    my ($class, $accountId, $seed, $params, $cb) = @_;
    push @station_calls, [$accountId, $seed, $params];
    $cb->($next_station, $next_station_err);
}
sub reset_calls {
    $next_artist_albums   = { items => [], total => 0, offset => 0, limit => 10 };
    @artist_albums_calls  = ();
    ($next_radio, $next_radio_err, $next_station, $next_station_err) = ();
    @radio_calls   = ();
    @station_calls = ();
    $next_top             = undef;
    $next_top_err         = undef;
    @top_calls            = ();
    $next_search          = {};
    $next_search_err      = undef;
    @search_calls         = ();
    $next_has_login5      = 1;
    $next_mfy             = { items => [], source => 'pathfinder' };
    $next_mfy_err         = undef;
    $next_playlist_items  = { items => [], total => 0 };
    $playlist_items_hook  = undef;
    $saved_tracks_hook    = undef;
    @saved_tracks_calls   = ();
    @mfy_calls            = ();
    @playlist_items_calls = ();
}
1;
END

# 85-14 (D-01): the three TokenManager calls Plugin.pm still makes -- the login
# verdict (hasValidLogin) is controllable per account; everything that used to
# live here (needsReauth, accountNeedsMigration, ...) is deleted.
write_stub($stub_dir, 'Plugins::SpotOn::API::TokenManager', <<'END');
package Plugins::SpotOn::API::TokenManager;
our %valid = ();    # accountId => 0|1
our @valid_calls = ();
sub hasValidLogin { my ($class, $id) = @_; push @valid_calls, $id; return $valid{$id} ? 1 : 0 }
sub getActiveAccountName { return 'Test Account' }
sub getAccountIds { return () }
sub reset_stub { %valid = (); @valid_calls = (); }
1;
END

# Phase 76-06 gap fill (GH-135): stub for _upNextFeed's on-demand queue
# fetch. Controllable per-test via $next_queue_data/$next_queue_err.
write_stub($stub_dir, 'Plugins::SpotOn::API::Client', <<'END');
package Plugins::SpotOn::API::Client;
our $next_queue_data = undef;
our $next_queue_err  = undef;
our @get_queue_calls = ();
sub getQueue {
    my ($class, $accountId, $cb) = @_;
    push @get_queue_calls, $accountId;
    $cb->($next_queue_data, $next_queue_err);
}
sub reset_queue_calls {
    $next_queue_data = undef;
    $next_queue_err  = undef;
    @get_queue_calls = ();
}
1;
END

# 85-07 Task 1 (D-09): Up Next comes from the playback backend. Core code
# reaches it only through DaemonManager->backendFor($client)->query('queue');
# this stub stands in for the seam. $next_queue (hashref | undef) is what
# the backend answers; undef = "no queue source" (librespot).
write_stub($stub_dir, 'Plugins::SpotOn::Unified::DaemonManager', <<'END');
package Plugins::SpotOn::Unified::DaemonManager;
our $next_queue = undef;
our @query_calls = ();
sub backendFor {
    my ($class, $clientOrMac) = @_;
    return undef unless defined $clientOrMac;
    return bless {}, 'Plugins::SpotOn::Unified::DaemonManager::StubBackend';
}
sub reset_backend { $next_queue = undef; @query_calls = (); }
package Plugins::SpotOn::Unified::DaemonManager::StubBackend;
sub query {
    my ($self, $what, %args) = @_;
    push @Plugins::SpotOn::Unified::DaemonManager::query_calls, $what;
    return $what eq 'queue' ? $Plugins::SpotOn::Unified::DaemonManager::next_queue : undef;
}
1;
END

# ============================================================
# main:: constants (LMS constants needed by ProtocolHandler/Plugin)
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

# Add stub dir and project root to @INC
unshift @INC, $stub_dir, $project_dir;

# Pre-load the Helper stub so lazy 'require Plugins::SpotOn::Helper' finds the stub.
require Plugins::SpotOn::Helper;

# Pre-load the SpClient stub (Phase 52 Plan 04, re-pointed Phase 75 Plan 06)
# -- Plugin.pm's _madeForYouFeed and _playlistFeed call
# Plugins::SpotOn::API::SpClient->... directly without a require in their own
# body (mirrors production, where initPlugin loads it once at startup).
require Plugins::SpotOn::API::SpClient;

# Pre-load the WebPlayer stub too (Phase 52 Plan 04) -- _homeFeed does its own
# lazy 'require ...::WebPlayer' on every call, but require only executes a
# module's top-level code (including its `our $next_state = 'valid'` default)
# on the FIRST load. Pre-loading here, before any test sets $next_state,
# avoids that first-call reset silently clobbering a value set beforehand.
require Plugins::SpotOn::API::WebPlayer;

# ============================================================
# Load Plugin.pm and ProtocolHandler.pm
# M5: Plugin.pm FIRST — it defines SPOTON_CACHE_VERSION, which submodules
# resolve at load time (mirrors production load order).
# ============================================================
require_ok('Plugins::SpotOn::Plugin')
    or BAIL_OUT("Failed to load Plugin.pm");

require_ok('Plugins::SpotOn::ProtocolHandler')
    or BAIL_OUT("Failed to load ProtocolHandler.pm");

# ============================================================
# Timer queue helpers (92-13): the Slim::Utils::Timers stub queues every setTimer call
# ============================================================
sub reset_timers { @Slim::Utils::Timers::queue = (); return }

# run_one_timer: runs the oldest queued timer, 1 when one ran, 0 when the queue was empty
sub run_one_timer {
    my $t = shift @Slim::Utils::Timers::queue or return 0;
    my ($obj, $when, $cb, @args) = @$t;
    $cb->($obj, @args);
    return 1;
}

# is_deeply_quiet: deep comparison of two arrays of plain strings without emitting a test line
sub is_deeply_quiet {
    my ($got, $want) = @_;
    return 0 unless @$got == @$want;
    for my $i (0 .. $#$got) { return 0 unless ($got->[$i] // '') eq $want->[$i] }
    return 1;
}

# run_timers: steps until the queue is empty, returns the number of steps
sub run_timers {
    my $steps = 0;
    while (run_one_timer()) {
        die "run_timers: more than 10000 steps" if ++$steps > 10000;
    }
    return $steps;
}

# ============================================================
# Mock client object
# A blessed scalar that stringifies predictably for prefs client() namespace.
# ============================================================
{
    package MockClient;
    use overload '""' => sub { ${$_[0]} };
    sub new { my ($cls, $id) = @_; $id //= 'player1'; bless \$id, $cls }
    sub id  { ${$_[0]} }
    sub can { 0 }  # no master(), currentSongForUrl(), etc.
    sub playingSong { return undef }  # CTX-14: _trackItem -> _bitrateForClient reads this unconditionally
}

# ============================================================
# Test 1: ProtocolHandler does NOT define trackInfoURL
# This is the permanent regression gate (RED before Task 2, GREEN after Task 2).
# ============================================================
# Use symbol table check instead of ->can() to avoid the stub's AUTOLOAD/can override.
# The base class stub (Slim::Formats::RemoteStream) defines 'sub can { 1 }' which
# returns true for any method name. Direct symbol table lookup bypasses that.
ok( !defined(&Plugins::SpotOn::ProtocolHandler::trackInfoURL),
    'CTX-01: trackInfoURL not defined in ProtocolHandler (regression gate)' );

# ============================================================
# Test 2: trackInfoMenu returns undef for non-spoton URLs
# The URL pattern check fails early — no prefs interaction needed.
# ============================================================
{
    my $client = MockClient->new('player-test2');
    my $result = Plugins::SpotOn::Plugin::trackInfoMenu(
        $client, 'http://example.com/test.mp3', {}, {}
    );
    is( $result, undef,
        'CTX-02: trackInfoMenu returns undef for non-spoton URLs' );
}

# ============================================================
# Test 3: trackInfoMenu returns undef when no accountId is available
# _getAccountId returns '' (falsy) because prefs have no activeAccount.
# ============================================================
{
    my $client = MockClient->new('player-test3');
    # Ensure global activeAccount pref is absent (undef)
    Slim::Utils::Prefs::preferences('plugin.spoton')->set('activeAccount', undef);

    my $result = Plugins::SpotOn::Plugin::trackInfoMenu(
        $client, 'spoton://track:NOACCOUNTID', {}, {}
    );
    is( $result, undef,
        'CTX-03: trackInfoMenu returns undef when no accountId is available' );
}

# ============================================================
# Test 4: trackInfoMenu returns 4-item arrayref for a track URL
# with metadata containing artistId, albumId, and year.
# Items: ARTIST_VIEW, ALBUM_VIEW, MANAGE_LIKE, ADD_TO_PLAYLIST
# (YEAR is NOT a separate item — LMS's built-in infoYear provider
# renders it automatically from remoteMeta->{year} / $track->year)
# ============================================================
{
    my $client  = MockClient->new('player-test4');
    my $url     = 'spoton://track:ABC123';

    # Set global accountId (used by _getAccountId fallback)
    Slim::Utils::Prefs::preferences('plugin.spoton')->set('activeAccount', 'test-account-id');

    # Seed cache with track metadata (key matches trackInfoMenu cache lookup)
    my $cache_key = 'spoton_meta_' . md5_hex($url);
    Slim::Utils::Cache->new()->set($cache_key, {
        title    => 'Test Track Title',
        artist   => 'Test Artist',
        album    => 'Test Album',
        artistId => 'artistABC',
        albumId  => 'albumDEF',
        duration => 240,
        year     => '2021',
    });

    my $result = Plugins::SpotOn::Plugin::trackInfoMenu(
        $client, $url, {}, {}
    );

    ok( defined $result && ref($result) eq 'ARRAY',
        'CTX-04: trackInfoMenu returns arrayref for track URL with artistId+albumId' );

    # 79-67: the format line (two-part label, Connect/Browse) is the first item
    is( scalar @$result, 5,
        'CTX-04: trackInfoMenu returns exactly 5 items for track with artistId and albumId (79-67: format line first)' );
    ok( ref $result eq 'ARRAY' && ($result->[0]{type} // '') eq 'text' && ($result->[0]{name} // '') =~ /, SpotOn Browse\z/,
        'CTX-04: the first item is the format line (type text, "..., SpotOn Browse")' );

    my @names  = map { $_->{name}  } @$result;
    ok( (grep { $_ eq 'PLUGIN_SPOTON_ARTIST_VIEW' } @names),
        'CTX-04: item list includes PLUGIN_SPOTON_ARTIST_VIEW' );
    ok( (grep { $_ eq 'PLUGIN_SPOTON_ALBUM_VIEW' } @names),
        'CTX-04: item list includes PLUGIN_SPOTON_ALBUM_VIEW' );
    ok( (grep { $_ eq 'PLUGIN_SPOTON_MANAGE_LIKE' } @names),
        'CTX-04: item list includes PLUGIN_SPOTON_MANAGE_LIKE' );
    ok( (grep { $_ eq 'PLUGIN_SPOTON_ADD_TO_PLAYLIST' } @names),
        'CTX-04: item list includes PLUGIN_SPOTON_ADD_TO_PLAYLIST' );
}

# ============================================================
# Test 5: trackInfoMenu returns 3-item arrayref for an episode URL
# with metadata containing showId and showName.
# Items: SHOW_VIEW, MANAGE_FOLLOW, ADD_TO_PLAYLIST
# ============================================================
{
    my $client = MockClient->new('player-test5');
    my $url    = 'spoton://episode:XYZ789';

    # accountId still set from Test 4
    # Seed cache with episode metadata
    my $cache_key = 'spoton_meta_' . md5_hex($url);
    Slim::Utils::Cache->new()->set($cache_key, {
        title    => 'Test Episode Title',
        artist   => 'Test Show Name',
        showId   => 'show123',
        showName => 'Test Podcast Show',
        duration => 3600,
    });

    my $result = Plugins::SpotOn::Plugin::trackInfoMenu(
        $client, $url, {}, {}
    );

    ok( defined $result && ref($result) eq 'ARRAY',
        'CTX-05: trackInfoMenu returns arrayref for episode URL with showId' );

    is( scalar @$result, 4,
        'CTX-05: trackInfoMenu returns exactly 4 items for episode with showId (79-67: format line first)' );
    ok( ref $result eq 'ARRAY' && ($result->[0]{type} // '') eq 'text' && ($result->[0]{name} // '') =~ /, SpotOn Browse\z/,
        'CTX-05: the first item is the format line (type text, "..., SpotOn Browse")' );

    my @names = map { $_->{name} } @$result;
    ok( (grep { $_ eq 'PLUGIN_SPOTON_SHOW_VIEW' } @names),
        'CTX-05: item list includes PLUGIN_SPOTON_SHOW_VIEW' );
    ok( (grep { $_ eq 'PLUGIN_SPOTON_MANAGE_FOLLOW' } @names),
        'CTX-05: item list includes PLUGIN_SPOTON_MANAGE_FOLLOW' );
    ok( (grep { $_ eq 'PLUGIN_SPOTON_ADD_TO_PLAYLIST' } @names),
        'CTX-05: item list includes PLUGIN_SPOTON_ADD_TO_PLAYLIST' );
}

# ============================================================
# 99-03 T2 (D-08): 'Zum Buch' in the info menu of a playing chapter. The label follows the show kind; a record
# built from the Soloist daemon item (no showId, spike 015) gets a lazy link at once and is completed by one
# debounced getEpisode backfill.
# ============================================================
{
    require JSON::PP;
    require Plugins::SpotOn::API::Pathfinder;   # the real _mapEpisode gives the getEpisode answer its shape
    my $fx = do {
        my $f = "$project_dir/t/fixtures/pathfinder/79-71-podcasts.json";
        open(my $fh, '<:raw', $f) or BAIL_OUT("cannot read fixture $f: $!");
        local $/; JSON::PP->new->utf8->decode(<$fh>);
    };
    my $mapped = Plugins::SpotOn::API::Pathfinder::_mapEpisode({ data => $fx->{chapter}{data}{episodeUnionV2} });
    my $BOOK   = '01DbzJA9caChG3VDgVmnFc';
    my $CH     = $mapped->{id};
    my $client = MockClient->new('player-9903');
    my $cache  = Slim::Utils::Cache->new();

    my $key  = sub { return 'spoton_meta_' . md5_hex("spoton://episode:$_[0]") };
    my $menu = sub { return Plugins::SpotOn::Plugin::trackInfoMenu($client, "spoton://episode:$_[0]", {}, {}) || [] };
    my $item_named = sub { my ($m, $name) = @_; my ($i) = grep { ($_->{name} // '') eq $name } @$m; return $i };
    my $labels = sub { return [ grep { /\APLUGIN_SPOTON_(?:BOOK|SHOW)_VIEW\z/ } map { $_->{name} // '' } @{ $_[0] } ] };
    my $follow_pt = sub { my $i = $item_named->($_[0], 'PLUGIN_SPOTON_MANAGE_FOLLOW'); return $i ? $i->{passthrough}[0] : {} };
    my $seed = sub {
        my ($id, %extra) = @_;
        $cache->set($key->($id), { title => 'Track 1', artist => 'Ein Hoerbuch', showName => 'Ein Hoerbuch', duration => 17, %extra });
        return $id;
    };
    $cache->remove("spoton_pf_showkind_$BOOK");

    my $m = $menu->($seed->('ch9903a', showId => $BOOK, showKind => 'audiobook'));
    my $link = $item_named->($m, 'PLUGIN_SPOTON_BOOK_VIEW') || {};
    is_deeply([ $labels->($m), (($link->{url} // '') eq \&Plugins::SpotOn::Plugin::_showFeed ? 'showFeed' : 'other'), $link->{passthrough}[0]{showId} ],
        [ [ 'PLUGIN_SPOTON_BOOK_VIEW' ], 'showFeed', $BOOK ],
        '99-03 T2 menu: a chapter of kind audiobook has "Zum Buch" to its chapter list and no show link');
    is_deeply($follow_pt->($m), { showUri => "spotify:show:$BOOK", accountId => 'test-account-id' },
        '99-04 A1-IN-2: the follow item of a chapter passes only what SpotOnManageFollow reads');

    $cache->set("spoton_pf_showkind_$BOOK", 'audiobook', 3600);
    is_deeply($labels->($menu->($seed->('ch9903b', showId => $BOOK))), [ 'PLUGIN_SPOTON_BOOK_VIEW' ],
        '99-03 T2 menu: without showKind in the record the show kind cache decides');

    $m = $menu->($seed->('ch9903c', showId => $BOOK, showKind => 'podcast'));
    is_deeply($labels->($m), [ 'PLUGIN_SPOTON_SHOW_VIEW' ],
        '99-03 T2 menu: a record of kind podcast keeps the show link, whatever the cache says');
    $cache->remove("spoton_pf_showkind_$BOOK");

    $m = $menu->($seed->('ch9903d', showId => $BOOK));
    is_deeply($labels->($m), [ 'PLUGIN_SPOTON_SHOW_VIEW' ],
        '99-03 T2 menu: with no kind anywhere the podcast wording stays');

    $m = $menu->($seed->('ch9903e'));
    my $lazy = $item_named->($m, 'PLUGIN_SPOTON_SHOW_VIEW') || {};
    is_deeply([ (($lazy->{url} // '') eq \&Plugins::SpotOn::Plugin::_episodeInfoFeed ? 'lazy' : 'none'), $lazy->{passthrough} ],
        [ 'lazy', [ { episodeId => 'ch9903e', episodeUri => 'spotify:episode:ch9903e', line2 => 'Ein Hoerbuch' } ] ],
        '99-03 T2 cold: a record without showId offers the lazy link instead of nothing');

    # ---- the daemon item and its backfill ----
    my $daemon_item = sub {
        my ($id) = @_;
        return { uri => "spotify:episode:$id", name => 'Daemon Title', artists => [], duration_ms => 17159,
            album => { name => 'Daemon Parent', images => [ { url => 'https://i.scdn.co/daemon.jpg', width => 640 } ] } };
    };
    my ($current, @ep_calls, @held);
    no warnings qw(redefine once);
    local *Plugins::SpotOn::Unified::DaemonManager::StubBackend::query = sub { return $_[1] eq 'currentItem' ? $current : undef };
    local *Plugins::SpotOn::API::SpClient::getEpisode = sub { my (undef, $acct, $id, $cb) = @_; push @ep_calls, [ $acct, $id ]; push @held, $cb; return };
    local $INC{'Slim/Control/Request.pm'} = $INC{'Slim/Control/Request.pm'} // 'stub-9903';
    local *Slim::Control::Request::notifyFromArray = sub { return };
    my $from_item = sub {
        my ($id) = @_;
        $current = $daemon_item->($id);
        return Plugins::SpotOn::ProtocolHandler::_episodeFromRoleItem($client, "spoton://episode:$id", "spoton://episode:$id", $id);
    };

    $cache->remove($key->($CH));
    my @served = ($from_item->($CH), $from_item->($CH));
    is_deeply([ \@served, \@ep_calls ], [ [ 1, 1 ], [ [ 'test-account-id', $CH ] ] ],
        '99-03 T2 backfill: the daemon item serves the display twice and asks getEpisode once within 60 s');

    $held[0]->($mapped) if $held[0];
    my $rec = $cache->get($key->($CH)) || {};
    is_deeply([ @$rec{qw(showId showName showKind title cover)} ],
        [ $BOOK, $mapped->{show}{name}, 'audiobook', 'Daemon Title', 'https://i.scdn.co/daemon.jpg' ],
        '99-03 T2 backfill: showId, showName and showKind are merged, title and cover stay the daemon\'s');
    is_deeply($labels->($menu->($CH)), [ 'PLUGIN_SPOTON_BOOK_VIEW' ],
        '99-03 T2 backfill: after it the info menu offers "Zum Buch"');

    # 99-04 (A2-IN-1): in the plugin only a record of an older format gets here with a showId, a current one is
    # never refetched. The cell calls the writer directly and pins that the known showId is kept and not asked.
    %Plugins::SpotOn::ProtocolHandler::_episodeBackfillAt = ();   # 99-04: the known showId alone holds it back
    $from_item->($CH);
    $rec = $cache->get($key->($CH)) || {};
    is_deeply([ @$rec{qw(showId showKind)}, scalar @ep_calls ], [ $BOOK, 'audiobook', 1 ],
        '99-03 T2 backfill: a later daemon item keeps showId and showKind and sends no request');

    my $ERR = 'ch9903err0000000000000';
    $from_item->($ERR);
    my $before = { %{ $cache->get($key->($ERR)) || {} } };
    my $lived = eval { $held[-1]->(undef, { error => 'pathfinder_unavailable' }); 1 };
    is_deeply([ $lived, $cache->get($key->($ERR)), scalar @ep_calls ], [ 1, $before, 2 ],
        '99-03 T2 backfill: an error writes nothing and does not die');

    # ---- 99-04 A2-WR-2, A3-WR-6: a failed backfill is tried again, a bounded number of times ----
    {
        local @Slim::Utils::Timers::queue;
        my $run = sub {
            my @q = splice @Slim::Utils::Timers::queue;
            for my $t (@q) { my ($obj, undef, $cb, @args) = @$t; $cb->($obj, @args) }
            return;
        };
        my $transient = { error => 'pathfinder_unavailable' };
        my $start = sub {
            my ($id) = @_;
            @Slim::Utils::Timers::queue = ();
            @ep_calls = @held = ();
            delete $Plugins::SpotOn::ProtocolHandler::_episodeBackfillAt{$id};
            $cache->remove($key->($id));
            $from_item->($id);
            return;
        };

        $start->('ch9904retry00000000000');
        $held[-1]->(undef, $transient);
        my @wait = map { $_->[1] - time() } @Slim::Utils::Timers::queue;
        $run->();
        $held[-1]->($mapped);
        is_deeply([ scalar @ep_calls, ($cache->get($key->('ch9904retry00000000000')) || {})->{showId},
                (grep { $_ >= 59 } @wait) ? 'a minute later' : 'none' ],
            [ 2, $BOOK, 'a minute later' ],
            '99-04 A2-WR-2: a failed getEpisode is asked again after a minute and then gives "Zum Buch"');

        $start->('ch9904bound00000000000');
        for (1 .. 5) { $held[-1]->(undef, $transient) if @held == @ep_calls; $run->() }
        is(scalar @ep_calls, 3, '99-04 A2-WR-2: three tries, then no more');

        $start->('ch9904gone000000000000');
        $held[-1]->(undef, { error => 'not_found', code => 404 });
        $run->();
        is(scalar @ep_calls, 1, '99-04 A2-WR-2: an episode Spotify no longer has is not asked again');

        # 99-04 RR1-IN-3: the retry looks before it asks, and only asks again where asking can help
        $start->('ch9904done000000000000');
        $held[-1]->(undef, $transient);
        my $done = $cache->get($key->('ch9904done000000000000'));
        $cache->set($key->('ch9904done000000000000'), { %$done, showId => $BOOK });
        $run->();
        is(scalar @ep_calls, 1, '99-04 RR1-IN-3: a retry for a record that has its showId by then sends nothing');

        for my $code (qw(no_credentials invalid_id)) {
            $start->('ch9904dead000000000000');
            $held[-1]->(undef, { error => $code });
            $run->();
            is(scalar @ep_calls, 1, "99-04 RR1-IN-3: after $code nothing is asked again");
        }

        for my $case ([ 59, 0 ], [ 61, 1 ]) {
            my ($age, $want) = @$case;
            $start->('ch9904age0000000000000');
            @ep_calls = ();
            $Plugins::SpotOn::ProtocolHandler::_episodeBackfillAt{'ch9904age0000000000000'} = time() - $age;
            $cache->remove($key->('ch9904age0000000000000'));
            $from_item->('ch9904age0000000000000');
            is(scalar @ep_calls, $want,
                "99-04 A3-WR-6: a backfill $age s ago " . ($want ? 'allows' : 'still blocks') . ' the next one');
        }
    }

    # ---- 99-04 RR1-WR-1: the info menu completes a record the retries left without showId ----
    {
        my $ID    = 'ch9904heal00000000000';
        my $names = sub { return [ map { $_->{name} // '' } @{ $_[0] } ] };
        $seed->($ID);
        delete $Plugins::SpotOn::ProtocolHandler::_episodeBackfillAt{$ID};
        @ep_calls = @held = ();
        my $open  = $names->($menu->($ID));
        my @asked = map { $_->[1] } @ep_calls;
        $menu->($ID);
        is_deeply([ \@asked, scalar @ep_calls ], [ [ $ID ], 1 ],
            '99-04 RR1-WR-1: the info menu of a record without showId asks getEpisode, once within 60 s');

        $held[0]->($mapped) if $held[0];
        my $rec = $cache->get($key->($ID)) || {};
        is_deeply([ $rec->{showId}, $names->($menu->($ID)), scalar @ep_calls ], [ $BOOK, $open, 1 ],
            '99-04 RR1-WR-1: the record is completed, the menu a user is clicking in keeps its rows');

        $cache->set($key->($ID), { %$rec, showFrom => time() - 1 });
        is_deeply($labels->($menu->($ID)), [ 'PLUGIN_SPOTON_BOOK_VIEW' ],
            '99-04 RR1-WR-1: later the info menu offers "Zum Buch"');

        my $NONE = 'ch9904none00000000000';
        $cache->remove($key->($NONE));
        @ep_calls = @held = ();
        $menu->($NONE);
        is(scalar @ep_calls, 0, '99-04 RR1-WR-1: without a record nothing is asked');
    }

    # ---- the other episode writers carry the kind ----
    my $EX = 'spoton://episode:ch9903explode';
    Plugins::SpotOn::ProtocolHandler::_cacheExplodedEpisode($EX, $mapped);
    is(($cache->get('spoton_meta_' . md5_hex($EX)) || {})->{showKind}, 'audiobook',
        '99-03 T2 writers: an exploded chapter record carries showKind');

    my $row = Plugins::SpotOn::Plugin::_episodeItem($client, $mapped);
    is(($cache->get($key->($CH)) || {})->{showKind}, 'audiobook',
        '99-03 T2 writers: a list row record carries showKind');

    local *Plugins::SpotOn::API::SpClient::getEpisode = sub { $_[3]->($mapped); return };
    $current = undef;
    $cache->remove($key->($CH));
    %Plugins::SpotOn::ProtocolHandler::_pendingRefetch = ();
    Plugins::SpotOn::ProtocolHandler->_asyncRefetch($client, "spoton://episode:$CH", "spoton://episode:$CH");
    is(($cache->get($key->($CH)) || {})->{showKind}, 'audiobook',
        '99-03 T2 writers: a refetched chapter record carries showKind');
}

# ============================================================
# 85-08 -- _homeFeed Made For You visibility (decision-D17 pathfinder-login5-plus-
# rootlist): listed whenever the account has login5-capable credentials, with no
# WebPlayer read deciding anything. Replaces the Phase 52 sp_dc state gate
# (empty / secrets_down / expired / valid), one-for-one.
# ============================================================
{
    my $client = MockClient->new('player-mfy');
    Slim::Utils::Prefs::preferences('plugin.spoton')->set('activeAccount', 'mfy-account-id');

    # Test 6: no login5 credentials -- Made For You item hidden entirely.
    Plugins::SpotOn::API::SpClient::reset_calls();
    $Plugins::SpotOn::API::SpClient::next_has_login5 = 0;
    my $result;
    Plugins::SpotOn::Plugin::_homeFeed($client, sub { $result = shift }, {});
    my @names = map { $_->{name}  } @{ $result->{items} };
    ok( !(grep { $_ eq 'PLUGIN_SPOTON_MADE_FOR_YOU' } @names),
        'CTX-06: _homeFeed hides Made For You when the account has no login5 credentials' );

    # Test 7: credentials present while the WebPlayer stub reports `empty` --
    # shown: no WebPlayer read decides it any more.
    $Plugins::SpotOn::API::SpClient::next_has_login5 = 1;
    $Plugins::SpotOn::API::WebPlayer::next_state = 'empty';
    undef $result;
    Plugins::SpotOn::Plugin::_homeFeed($client, sub { $result = shift }, {});
    @names = map { $_->{name}  } @{ $result->{items} };
    ok( (grep { $_ eq 'PLUGIN_SPOTON_MADE_FOR_YOU' } @names),
        'CTX-07: _homeFeed shows Made For You with login5 credentials although the WebPlayer state is empty' );

    # Test 8: the item drills into _madeForYouFeed; the expired-state feed is gone.
    $Plugins::SpotOn::API::WebPlayer::next_state = 'expired';
    undef $result;
    Plugins::SpotOn::Plugin::_homeFeed($client, sub { $result = shift }, {});
    my ($mfyItem) = grep { $_->{name} eq 'PLUGIN_SPOTON_MADE_FOR_YOU' } @{ $result->{items} };
    ok( defined $mfyItem, 'CTX-08: _homeFeed shows Made For You whatever the WebPlayer state says (no expired state)' );
    is( $mfyItem->{type}, 'link', 'CTX-08: Made For You item is a link item' );
    is( $mfyItem->{url}, \&Plugins::SpotOn::Plugin::_madeForYouFeed,
        'CTX-08: Made For You item drills into _madeForYouFeed' );
    ok( !defined &Plugins::SpotOn::Plugin::_madeForYouExpiredFeed,
        'CTX-08: _madeForYouExpiredFeed no longer exists' );

    Plugins::SpotOn::API::SpClient::reset_calls();
    $Plugins::SpotOn::API::SpClient::next_mfy = { source => 'pathfinder', items => [
        { id => '37i9dQZF1abc', name => 'Test Playlist A', images => [] },
    ] };
    my $mfyResult;
    $mfyItem->{url}->($client, sub { $mfyResult = shift }, {});
    is( scalar(@Plugins::SpotOn::API::SpClient::mfy_calls), 1,
        'CTX-08: drilling into Made For You calls getMadeForYou exactly once' );
    is( $mfyResult->{items}[0]{type}, 'playlist',
        'CTX-08: the stubbed mixes come back as playlist items' );

    # Test 9: credentials present -- normal link item pointing at _madeForYouFeed.
    $Plugins::SpotOn::API::WebPlayer::next_state = 'valid';
    undef $result;
    Plugins::SpotOn::Plugin::_homeFeed($client, sub { $result = shift }, {});
    ($mfyItem) = grep { $_->{name} eq 'PLUGIN_SPOTON_MADE_FOR_YOU' } @{ $result->{items} };
    ok( defined $mfyItem, 'CTX-09: _homeFeed shows Made For You with login5 credentials' );
    is( $mfyItem->{type}, 'link', 'CTX-09: Made For You item is a link item' );
    is( $mfyItem->{url}, \&Plugins::SpotOn::Plugin::_madeForYouFeed,
        'CTX-09: Made For You item drills into _madeForYouFeed' );
    Plugins::SpotOn::API::SpClient::reset_calls();
}

# ============================================================
# 85-08 -- source assertions (no WebPlayer gate, no cookie-state log lines,
# getMadeForYou behind the feed)
# ============================================================
{
    my $plugin_module = "$project_dir/Plugins/SpotOn/Plugin.pm";
    open(my $fh, '<', $plugin_module) or die $!;
    my $src = do { local $/; <$fh> };
    close($fh);

    my ($homeBody) = $src =~ /(sub _homeFeed\b.*?)(?=\nsub \w|\z)/s;
    ok( defined $homeBody && $homeBody !~ /WebPlayer->state\(/,
        'Plugin.pm: _homeFeed no longer gates on WebPlayer->state' );
    ok( defined $homeBody && $homeBody =~ /_hasLogin5Creds/,
        'Plugin.pm: _homeFeed gates Made For You on SpClient->_hasLogin5Creds' );

    ok( $src !~ /Made For You hidden.*no sp_dc.*D-03/s,
        'Plugin.pm: the D-03 (no sp_dc) hidden log line is gone' );
    ok( $src !~ /Made For You hidden.*TOTP secrets unavailable.*D-05/s,
        'Plugin.pm: the D-05 (TOTP secrets) hidden log line is gone' );

    my ($mfyBody) = $src =~ /(sub _madeForYouFeed\b.*?)(?=\nsub \w|\z)/s;
    ok( defined $mfyBody, 'Plugin.pm: sub _madeForYouFeed found for scoped source assertions' );
    ok( $mfyBody =~ /getMadeForYou/,
        'Plugin.pm: _madeForYouFeed calls SpClient->getMadeForYou' );
    ok( $mfyBody !~ /getPersonalMixes/,
        'Plugin.pm: _madeForYouFeed no longer calls getPersonalMixes in its own body' );

    my $wp_items_calls = () = $src =~ /getWebPlayerPlaylistItems/g;
    is( $wp_items_calls, 0,
        'Plugin.pm: getWebPlayerPlaylistItems is not referenced any more' );
}

# ============================================================
# 85-08 -- getMadeForYou-backed _madeForYouFeed + the playlist drill-down
# through spclient playlist/v2 (decision-D17). Replaces the Phase 52
# pathfinderHome / getWebPlayerPlaylistItems cases, one-for-one.
# ============================================================
{
    my $client = MockClient->new('player-mfy2');
    Slim::Utils::Prefs::preferences('plugin.spoton')->set('activeAccount', 'mfy-account-id-2');

    # Test 10: successful discovery -- items in the order getMadeForYou returned.
    Plugins::SpotOn::API::SpClient::reset_calls();
    $Plugins::SpotOn::API::SpClient::next_mfy = { source => 'pathfinder', items => [
        { id => '37i9dQZF1abc', name => 'Test Playlist A', images => [] },
        { id => '37i9dQZF1def', name => 'Test Playlist B', images => [] },
    ] };

    my $result;
    Plugins::SpotOn::Plugin::_madeForYouFeed($client, sub { $result = shift }, {});

    is( scalar(@Plugins::SpotOn::API::SpClient::mfy_calls), 1,
        'CTX-10: _madeForYouFeed calls SpClient->getMadeForYou exactly once' );
    is( scalar @{ $result->{items} }, 2,
        'CTX-10: two discovered playlists produce two OPML items' );
    is( $result->{items}[0]{type}, 'playlist', 'CTX-10: item type is playlist' );
    is( $result->{items}[0]{passthrough}[0]{playlistId}, '37i9dQZF1abc',
        'CTX-10: first item passthrough carries the discovered playlist ID' );
    ok( !exists $result->{items}[0]{passthrough}[0]{webPlayer},
        'CTX-10: item passthrough carries no webPlayer flag any more' );
    is( $result->{items}[0]{url}, \&Plugins::SpotOn::Plugin::_playlistFeed,
        'CTX-10: item drills into _playlistFeed' );

    # Test 11: selecting the item reads the tracks via getPlaylistItems (spclient
    # playlist/v2) with the 37i9 id; no Web-Player path exists any more.
    Plugins::SpotOn::API::SpClient::reset_calls();
    my $drillResult;
    $result->{items}[0]{url}->(
        $client, sub { $drillResult = shift }, {}, $result->{items}[0]{passthrough}[0]
    );
    is( scalar(@Plugins::SpotOn::API::SpClient::playlist_items_calls), 1,
        'CTX-11: playlist drill-down calls SpClient->getPlaylistItems exactly once' );
    is( $Plugins::SpotOn::API::SpClient::playlist_items_calls[0][1], '37i9dQZF1abc',
        'CTX-11: getPlaylistItems called with the discovered 37i9 playlist ID' );

    # Test 12: empty merge -- one graceful textarea item, not a die. The string
    # key is deliberately not pinned: the unreachable line is t/core/66's.
    Plugins::SpotOn::API::SpClient::reset_calls();
    $Plugins::SpotOn::API::SpClient::next_mfy = { source => 'pathfinder', items => [] };
    undef $result;
    eval {
        Plugins::SpotOn::Plugin::_madeForYouFeed($client, sub { $result = shift }, {});
        1;
    } or do {
        fail("CTX-12: _madeForYouFeed died on empty discovery: $@");
    };
    is( scalar @{ $result->{items} }, 1,
        'CTX-12: empty discovery renders exactly one item' );
    is( $result->{items}[0]{type}, 'textarea',
        'CTX-12: empty discovery item type is textarea' );
    ok( defined $result->{items}[0]{name} && length $result->{items}[0]{name},
        'CTX-12: empty discovery item carries a non-empty text' );

    # Test 13: a failure from getMadeForYou -- one textarea item, and the raw
    # error reason is not reflected into the menu (Security V7/T-52-02).
    Plugins::SpotOn::API::SpClient::reset_calls();
    $Plugins::SpotOn::API::SpClient::next_mfy     = undef;
    $Plugins::SpotOn::API::SpClient::next_mfy_err = { error => 'no_credentials' };
    undef $result;
    Plugins::SpotOn::Plugin::_madeForYouFeed($client, sub { $result = shift }, {});
    is( scalar @{ $result->{items} }, 1,
        'CTX-13: a getMadeForYou failure renders exactly one item' );
    unlike( $result->{items}[0]{name}, qr/no_credentials/,
        'CTX-13: the raw error reason is not reflected into the menu' );

    Plugins::SpotOn::API::SpClient::reset_calls();
}

# ============================================================
# 85-08 Task 3 -- Top Tracks and search menus on Pathfinder
# (decision-D07 pathfinder, decision-SEARCH pathfinder-search)
# ============================================================
{
    my $client = MockClient->new('player-pf3');
    Slim::Utils::Prefs::preferences('plugin.spoton')->set('activeAccount', 'pf3-account');
    my $track = sub {
        my ($n) = @_;
        return { id => "T$n", uri => "spotify:track:T$n", name => "Track $n", duration_ms => 180000,
                 artists => [ { id => "A$n", name => "Artist $n" } ],
                 album => { id => "B$n", name => "Album $n", images => [] } };
    };

    # --- Top Tracks ---
    Plugins::SpotOn::API::SpClient::reset_calls();
    $Plugins::SpotOn::API::SpClient::next_top = { items => [ $track->(1), $track->(2) ], total => 2 };
    my $r;
    Plugins::SpotOn::Plugin::_topTracksFeed($client, sub { $r = shift }, {});
    is( scalar @{ $r->{items} }, 2, 'CTX-TOP: _topTracksFeed lists the tracks getTopTracks returned' );
    is( $Plugins::SpotOn::API::SpClient::top_calls[0][1]{time_range}, 'medium_term', 'CTX-TOP: the menu asks for medium_term (MID_TERM)' );

    Plugins::SpotOn::API::SpClient::reset_calls();
    $Plugins::SpotOn::API::SpClient::next_top_err = { error => 'hash_broken' };
    undef $r;
    Plugins::SpotOn::Plugin::_topTracksFeed($client, sub { $r = shift }, {});
    ok( scalar(@{ $r->{items} }) == 1 && $r->{items}[0]{type} eq 'textarea' && $r->{items}[0]{name} eq 'PLUGIN_SPOTON_TOP_TRACKS_UNAVAILABLE',
        'CTX-TOP: Top Tracks unavailable line when getTopTracks fails (no silent empty menu)' );

    # --- search overview: one call with the type list ---
    Plugins::SpotOn::API::SpClient::reset_calls();
    $Plugins::SpotOn::API::SpClient::next_search = {
        tracks    => { items => [ $track->(1) ], total => 12 },
        albums    => { items => [], total => 3 },
        artists   => { items => [], total => 0 },
        playlists => { items => [], total => 4 },
    };
    undef $r;
    Plugins::SpotOn::Plugin::_searchFeed($client, sub { $r = shift }, { search => 'jazz' });
    ok( scalar(@Plugins::SpotOn::API::SpClient::search_calls) == 1
        && $Plugins::SpotOn::API::SpClient::search_calls[0][1]{type} eq 'track,album,artist,playlist,audiobook',
        'CTX-SEARCH: the overview issues ONE SpClient->search call with the type list (one request instead of four)' );
    my @names = map { $_->{name} } @{ $r->{items} };
    ok( (grep { $_ eq 'PLUGIN_SPOTON_TOP_RESULT' } @names) && (grep { $_ eq 'PLUGIN_SPOTON_ALBUMS' } @names) && (grep { $_ eq 'PLUGIN_SPOTON_PLAYLISTS' } @names)
        && !(grep { $_ eq 'PLUGIN_SPOTON_ARTISTS' } @names),
        'CTX-SEARCH: top result and the non-empty sections are listed, empty sections skipped (D-10)' );
    ok( $names[0] ne 'PLUGIN_SPOTON_SEARCH_LIMITED', 'CTX-SEARCH: no limited line when Pathfinder answered' );

    # --- limited ---
    # 79-58: the overview is cached per account + query for 300 s; this case asks the same query
    # again with a different (limited) answer, so it starts from an empty cache
    Slim::Utils::Cache->new->clear;
    $Plugins::SpotOn::API::SpClient::next_search = { limited => 1, tracks => { items => [ $track->(1) ], total => 5 },
                                                      albums => { items => [], total => 0 }, artists => { items => [], total => 0 }, playlists => { items => [], total => 0 } };
    undef $r;
    Plugins::SpotOn::Plugin::_searchFeed($client, sub { $r = shift }, { search => 'jazz' });
    ok( $r->{items}[0]{type} eq 'textarea' && $r->{items}[0]{name} eq 'PLUGIN_SPOTON_SEARCH_LIMITED',
        'CTX-SEARCH: the limited line comes first when search is limited (tracks only)' );

    $Plugins::SpotOn::API::SpClient::next_search = { limited => 1, albums => { items => [], total => 0 } };
    undef $r;
    Plugins::SpotOn::Plugin::_searchTypeFeed($client, sub { $r = shift }, { index => 0, quantity => 10 }, { query => 'jazz', type => 'album' });
    ok( scalar(@{ $r->{items} }) == 1 && $r->{items}[0]{name} eq 'PLUGIN_SPOTON_SEARCH_LIMITED',
        'CTX-SEARCH: an empty limited type page shows the limited line instead of "no results"' );

    Plugins::SpotOn::API::SpClient::reset_calls();
}

# ============================================================
# Phase 76-03 gap fill (Nyquist validation): GH-94 browse context menu
# parity. Prior coverage (this file, pre-76) only exercised trackInfoMenu's
# provider items (Artist/Album/Like); it never asserted the routing change
# itself -- that _trackItem's `info` itemAction dispatches through the
# TrackInfo framework (['spotoninfo','items']) instead of a hand-rolled
# item list, so browse More and Now Playing More share one menu source.
# ============================================================

# Test 14: _trackItem's `info` itemAction routes through the CLI backend
# that calls Slim::Menu::TrackInfo->menu() (_trackInfoItemsCLI), carrying
# the spoton:// url as a fixedParam -- NOT a hand-rolled duplicate list.
{
    my $client = MockClient->new('player-test14');
    my $track  = {
        name        => 'GH94 Song',
        artists     => [ { name => 'GH94 Artist', id => 'art94' } ],
        album       => { name => 'GH94 Album', id => 'alb94', images => [] },
        duration_ms => 123000,
        uri         => 'spotify:track:GH94TRACKID',
    };

    my $item = Plugins::SpotOn::Plugin::_trackItem($client, $track);

    ok( exists $item->{itemActions}{info},
        'CTX-14: _trackItem carries an info itemAction' );
    is_deeply( $item->{itemActions}{info}{command}, ['spotoninfo', 'items'],
        'CTX-14: info itemAction dispatches the spotoninfo/items CLI command (GH-94 routing)' );
    is_deeply( $item->{itemActions}{info}{fixedParams}, { u64 => 'c3BvdG9uOi8vdHJhY2s6R0g5NFRSQUNLSUQ' },
        'CTX-14: info itemAction carries the item\'s own spoton:// url as a link-safe token (u64), not the raw url' );
}

# Test 14b (review of phase 91, F6): the info action of every track-like item must survive LMS's web
# link. The Classic skin pastes fixedParams values unescaped into k=v&k=v and reads the link back by
# cutting at the first / and splitting on & and =, so the raw url spoton://track:<id> lost everything
# after "spoton:".
{
    my $client = MockClient->new('player-test14b');
    my $T = 'T' x 22;
    my $track = { id => $T, name => 'F6 Song', uri => "spotify:track:$T", duration_ms => 1000, track_number => 1,
                  artists => [ { id => 'A' x 22, name => 'F6 Artist' } ], album => { id => 'L' x 22, name => 'F6 Album', images => [] } };
    my $episode = { id => 'E' x 22, uri => 'spotify:episode:' . ('E' x 22), name => 'F6 Episode', duration_ms => 1000, release_date => '2026-01-01',
                    show => { id => 'S' x 22, name => 'F6 Show', uri => 'spotify:show:' . ('S' x 22) } };
    my @cases = (
        [ '_trackItem'      => Plugins::SpotOn::Plugin::_trackItem($client, $track),                                        "spoton://track:$T" ],
        [ '_albumTrackItem' => Plugins::SpotOn::Plugin::_albumTrackItem($client, $track, [], 'F6 Artist', 'F6 Album'),       "spoton://track:$T" ],
        [ '_episodeItem'    => Plugins::SpotOn::Plugin::_episodeItem($client, $episode),                                    'spoton://episode:' . ('E' x 22) ],
    );
    for my $c (@cases) {
        my ($what, $item, $want) = @$c;
        my $a  = $item->{itemActions}{info};
        my $fp = $a->{fixedParams};
        is_deeply($a->{command}, ['spotoninfo', 'items'], "F6: $what: the info action still runs spotoninfo items");
        is_deeply([ sort keys %$fp ], ['u64'], "F6: $what: the info action carries the url as the one token u64, no raw url");
        my @bad = grep { $fp->{$_} !~ /\A[A-Za-z0-9:_-]*\z/ } sort keys %$fp;
        is_deeply(\@bad, [], "F6: $what: every fixedParams value is link-safe (no / \" & ? or whitespace)");
        my $link = join '&', map { "$_=$fp->{$_}" } sort keys %$fp;
        my %back = map { split /=/, $_, 2 } split /&/, (split m{/}, $link)[0];
        is_deeply(\%back, $fp, "F6: $what: the web link reads back to the same parameters");
        my $tok = $fp->{u64}; $tok =~ tr{-_}{+/}; $tok .= '=' x ((4 - length($tok) % 4) % 4);
        is(MIME::Base64::decode_base64($tok), $want, "F6: $what: the token is the item's spoton url");
    }
}

# Test 15: the CLI backend (_trackInfoItemsCLI) is wired to the
# ['spotoninfo','items'] request slot in initPlugin's addDispatch table --
# same command name Test 14 pins on the item side, closing the loop
# between item construction and command registration.
{
    my $plugin_src_file = "$project_dir/Plugins/SpotOn/Plugin.pm";
    open(my $pfh, '<', $plugin_src_file) or die "Cannot read $plugin_src_file: $!";
    local $/;
    my $plugin_src = <$pfh>;
    close($pfh);

    like( $plugin_src, qr/addDispatch\(\s*\[\s*'spotoninfo',\s*'items'[^\]]*\][^;]*?_trackInfoItemsCLI/s,
        'CTX-15: spotoninfo/items CLI command is registered against _trackInfoItemsCLI' );
}

# ============================================================
# quick 261113-b91: Material Play All / Add / Insert from a SpotOn track's
# More menu was answered with request not dispatchable. The handler must be
# registered for the playlist form too and accept it as a query. Stubs for
# Slim::Schema / Slim::Menu::TrackInfo / Slim::Control::XMLBrowser live in
# $stub_dir, so nothing here needs the LMS tree (CI has none).
# ============================================================
{
    require Slim::Schema;
    require Slim::Menu::TrackInfo;
    require Slim::Control::XMLBrowser;

    {
        # Mirrors Slim::Control::Request isNotQuery (Request.pm 1749-1751 and
        # 2381-2395): not a query, or a command word missing from its name set.
        package B91Request;
        sub new {
            my ($cls, %a) = @_;
            return bless {
                request => $a{request},
                isQuery => $a{isQuery},
                client  => $a{client},
                params  => $a{params} || {},
                status  => undef,
            }, $cls;
        }
        sub client   { $_[0]{client} }
        sub getParam { $_[0]{params}{ $_[1] } }
        sub addParam { $_[0]{params}{ $_[1] } = $_[2]; return }
        sub isNotQuery {
            my ($self, $names) = @_;
            return 1 unless $self->{isQuery};
            my $i = 0;
            foreach my $set (@$names) {
                my $word = $self->{request}[$i++];
                return 1 if !defined $word;
                return 1 unless grep { $_ eq $word } @$set;
            }
            return 0;
        }
        sub setStatusBadDispatch { $_[0]{status} = 'bad_dispatch' }
        sub setStatusBadParams   { $_[0]{status} = 'bad_params' }
    }
    {
        package B91FakeTrack;
    }

    my $run = sub {
        my (%a) = @_;
        @Slim::Control::XMLBrowser::calls = ();
        @Slim::Menu::TrackInfo::menu_calls = ();
        @Slim::Schema::calls = ();
        my $req = B91Request->new(%a);
        Plugins::SpotOn::Plugin::_trackInfoItemsCLI($req);
        return $req;
    };

    local $Slim::Schema::next_object = bless {}, 'B91FakeTrack';
    my $feed = { name => 'b91 feed', items => [] };
    local $Slim::Menu::TrackInfo::next_feed = $feed;

    my $url    = 'spoton://track:15Cv0RFfDJQwAeZKcgQjrf';
    my $client = MockClient->new('player-b91');

    # B91-0: control, the items form keeps working
    {
        $run->(
            request => ['spotoninfo', 'items', '0', '100'],
            isQuery => 1,
            client  => $client,
            params  => { url => $url, _index => 0, _quantity => 100, menu => 'spotoninfo' },
        );
        my @calls = @Slim::Control::XMLBrowser::calls;
        my $c = $calls[0] || [];
        is( scalar(@calls), 1, 'B91-0: items form reaches cliQuery once' );
        is( $c->[0], 'spotoninfo', 'B91-0: items form passes spotoninfo as the query name' );
    }

    # F6: the items form with the url as a u64 token (what the browse items' info action sends)
    {
        my $b64u = sub { my $v = shift; (my $e = MIME::Base64::encode_base64($v, '')) =~ tr{+/}{-_}; $e =~ s/=+\z//; return $e };
        my $req = $run->(
            request => ['spotoninfo', 'items', '0', '100'],
            isQuery => 1,
            client  => $client,
            params  => { u64 => $b64u->($url), _index => 0, _quantity => 100, menu => 'spotoninfo' },
        );
        my @calls = @Slim::Control::XMLBrowser::calls;
        my @menu  = @Slim::Menu::TrackInfo::menu_calls;
        is( scalar(@calls), 1, 'F6: items form with a u64 token reaches cliQuery once' );
        is( $menu[0][1], $url, 'F6: the TrackInfo menu is built for the decoded url' );
        is( $req->getParam('url'), $url, 'F6: the decoded url is put on the request, so XMLBrowser carries it into the play, add and insert actions' );
        ok( !defined $req->{status}, 'F6: no error status' );

        # a token that is not a token, or decodes to something that is not a spoton track or episode url, is bad params
        for my $bad ('!!!', 'a', $b64u->('spoton://track:abc/../x'), $b64u->('http://evil.example/x'), $b64u->("$url\n")) {
            my $r = $run->(
                request => ['spotoninfo', 'items', '0', '100'],
                isQuery => 1,
                client  => $client,
                params  => { u64 => $bad, _index => 0, _quantity => 100, menu => 'spotoninfo' },
            );
            is( $r->{status}, 'bad_params', "F6: u64 '$bad' gets BadParams" );
            is( scalar(@Slim::Control::XMLBrowser::calls), 0, "F6: u64 '$bad' never reaches cliQuery" );
        }
        # a bad token is not rescued by a good raw url
        my $r = $run->(
            request => ['spotoninfo', 'items', '0', '100'],
            isQuery => 1,
            client  => $client,
            params  => { u64 => '!!!', url => $url, _index => 0, _quantity => 100, menu => 'spotoninfo' },
        );
        is( $r->{status}, 'bad_params', 'F6: a bad u64 token next to a good raw url is still BadParams' );
    }

    # B91-1: initPlugin registers the playlist form
    {
        my $plugin_src_file = "$project_dir/Plugins/SpotOn/Plugin.pm";
        open(my $pfh, '<', $plugin_src_file) or die "Cannot read $plugin_src_file: $!";
        my @lines = <$pfh>;
        close($pfh);

        my @init;
        my $in = 0;
        foreach my $l (@lines) {
            if (!$in) { $in = 1 if $l =~ /^sub initPlugin \{/; next if !$in; }
            last if $l eq "}\n";
            next if $l =~ /^\s*#/;
            push @init, $l;
        }
        my $init_src = join('', @init);
        like( $init_src,
            qr/addDispatch\(\s*\[\s*'spotoninfo'\s*,\s*'playlist'\s*,\s*'_method'\s*\]\s*,\s*\[\s*1\s*,\s*1\s*,\s*1\s*,\s*\\&_trackInfoItemsCLI\s*\]\s*\)/,
            'B91-1: initPlugin registers spotoninfo playlist _method as C=1 Q=1 T=1 against _trackInfoItemsCLI' );
    }

    # B91-2: the playlist form reaches XMLBrowser::cliQuery for play, add, insert
    foreach my $method (qw(play add insert)) {
        my $req = $run->(
            request => ['spotoninfo', 'playlist', $method],
            isQuery => 1,
            client  => $client,
            params  => {
                _method       => $method,
                url           => $url,
                item_id       => '10.0.1',
                isContextMenu => 1,
                menu          => 'spotoninfo',
            },
        );
        my @calls = @Slim::Control::XMLBrowser::calls;
        my $c     = $calls[0] || [];
        my @menu  = @Slim::Menu::TrackInfo::menu_calls;
        my $m     = $menu[0] || [];
        is( scalar(@calls), 1, "B91-2: playlist $method reaches cliQuery once" );
        is( $c->[0], 'spotoninfo', "B91-2: playlist $method passes spotoninfo as the query name" );
        ok( defined($c->[1]) && $c->[1] == $feed, "B91-2: playlist $method hands the TrackInfo feed to cliQuery" );
        is( $m->[1], $url, "B91-2: playlist $method builds the TrackInfo menu for the request url" );
        ok( defined($c->[2]) && $c->[2] == $req, "B91-2: playlist $method passes the request object to cliQuery" );
    }

    # B91-3: a bad url in the playlist form still gets BadParams
    {
        my $req = $run->(
            request => ['spotoninfo', 'playlist', 'play'],
            isQuery => 1,
            client  => $client,
            params  => {
                _method => 'play',
                item_id => '10.0.1',
                url     => 'spoton://track:15Cv0RFfDJQwAeZKcgQjrf/../x',
            },
        );
        is( $req->{status}, 'bad_params', 'B91-3: playlist form with a bad url gets BadParams' );
        is( scalar(@Slim::Control::XMLBrowser::calls), 0, 'B91-3: playlist form with a bad url never reaches cliQuery' );
    }

    # B91-5: IN-02, a newline-terminated spoton url must not pass the shape
    # check in the items form ("$" accepts one trailing newline, "\z" does not)
    {
        my $req = $run->(
            request => ['spotoninfo', 'items', '0', '100'],
            isQuery => 1,
            client  => $client,
            params  => { url => "$url\n", _index => 0, _quantity => 100, menu => 'spotoninfo' },
        );
        is( $req->{status}, 'bad_params', 'B91-5: items form with a newline-terminated url gets BadParams' );
        is( scalar(@Slim::Control::XMLBrowser::calls), 0, 'B91-5: items form with a newline-terminated url never reaches cliQuery' );
    }

    # B91-6: IN-02, same url in the playlist form
    {
        my $req = $run->(
            request => ['spotoninfo', 'playlist', 'play'],
            isQuery => 1,
            client  => $client,
            params  => {
                _method => 'play',
                item_id => '10.0.1',
                url     => "$url\n",
            },
        );
        is( $req->{status}, 'bad_params', 'B91-6: playlist form with a newline-terminated url gets BadParams' );
        is( scalar(@Slim::Control::XMLBrowser::calls), 0, 'B91-6: playlist form with a newline-terminated url never reaches cliQuery' );
    }

    # B91-4: control, other names and non-query playlist requests get BadDispatch
    {
        my $req = $run->(
            request => ['spotoninfo', 'foo'],
            isQuery => 1,
            client  => $client,
            params  => { url => $url },
        );
        is( $req->{status}, 'bad_dispatch', 'B91-4: request named neither items nor playlist gets BadDispatch' );
        is( scalar(@Slim::Control::XMLBrowser::calls), 0, 'B91-4: request named neither items nor playlist never reaches cliQuery' );

        $req = $run->(
            request => ['spotoninfo', 'playlist', 'play'],
            isQuery => 0,
            client  => $client,
            params  => { _method => 'play', url => $url },
        );
        is( $req->{status}, 'bad_dispatch', 'B91-4: playlist request that is not a query gets BadDispatch' );
        is( scalar(@Slim::Control::XMLBrowser::calls), 0, 'B91-4: playlist request that is not a query never reaches cliQuery' );
    }
}

# ============================================================
# Phase 76-06 gap fill (Nyquist validation): GH-135 Up Next OPML feed.
# Prior coverage was i18n (t/02) + syntax only -- this drives the real
# _upNextFeed() with a stubbed API::Client->getQueue and asserts the
# rendered OPML item shape for the populated, empty, and rate-limited
# cases.
# ============================================================

require Plugins::SpotOn::API::Client;

# Test 16: populated queue -- the playing track renders first (NOW_PLAYING
# prefixed), followed by each upcoming track in order. 85-07 D-09: the data
# comes from the backend role (query('queue')); the Web API queue stub is
# never called.
require Plugins::SpotOn::Unified::DaemonManager;
{
    Plugins::SpotOn::API::Client::reset_queue_calls();
    Plugins::SpotOn::Unified::DaemonManager::reset_backend();
    $Plugins::SpotOn::Unified::DaemonManager::next_queue = {
        current  => { name => 'Now Song', artists => [{ name => 'Now Artist' }], uri => 'spotify:track:NOW1' },
        upcoming => [
            { name => 'Next Song A', artists => [{ name => 'Artist A' }], uri => 'spotify:track:NEXTA' },
            { name => 'Next Song B', artists => [{ name => 'Artist B' }], uri => 'spotify:track:NEXTB' },
        ],
    };

    my $client = MockClient->new('player-upnext1');
    my $result;
    Plugins::SpotOn::Plugin::_upNextFeed($client, sub { $result = shift }, {});

    is( scalar(@Plugins::SpotOn::API::Client::get_queue_calls), 0,
        'CTX-16: _upNextFeed never calls the Web API queue (85-07 D-09: Up Next comes from the playback helper)' );
    is_deeply( \@Plugins::SpotOn::Unified::DaemonManager::query_calls, ['queue'],
        'CTX-16: _upNextFeed asks the backend role exactly once: query(queue)' );
    is( scalar @{ $result->{items} }, 3,
        'CTX-16: populated queue renders 3 items (now playing + 2 queued)' );
    like( $result->{items}[0]{name}, qr/Now Song/,
        'CTX-16: first item is the currently-playing track' );
    like( $result->{items}[1]{name}, qr/Next Song A/,
        'CTX-16: second item is the first queued track, in order' );
    like( $result->{items}[2]{name}, qr/Next Song B/,
        'CTX-16: third item is the second queued track, in order' );
}

# Test 17: nothing playing, nothing queued (an empty answer) -- renders
# exactly one textarea item with the empty-state string, not an error.
{
    Plugins::SpotOn::API::Client::reset_queue_calls();
    Plugins::SpotOn::Unified::DaemonManager::reset_backend();
    $Plugins::SpotOn::Unified::DaemonManager::next_queue = { current => undef, upcoming => [] };

    my $client = MockClient->new('player-upnext2');
    my $result;
    Plugins::SpotOn::Plugin::_upNextFeed($client, sub { $result = shift }, {});

    is( scalar @{ $result->{items} }, 1,
        'CTX-17: no active session renders exactly one item' );
    is( $result->{items}[0]{type}, 'textarea',
        'CTX-17: empty-state item type is textarea' );
    is( $result->{items}[0]{name}, 'PLUGIN_SPOTON_UP_NEXT_EMPTY',
        'CTX-17: empty-state item uses the dedicated empty-state string' );
    is( scalar(@Plugins::SpotOn::API::Client::get_queue_calls), 0,
        'CTX-17: the Web API queue stub is never called' );
}

# Test 18: malformed answer (T-76-14 -- untrusted payload, now from the
# helper cache) does not die and still renders the empty state.
{
    Plugins::SpotOn::API::Client::reset_queue_calls();
    Plugins::SpotOn::Unified::DaemonManager::reset_backend();
    $Plugins::SpotOn::Unified::DaemonManager::next_queue = { current => 'not-a-hash', upcoming => 'not-an-array' };

    my $client = MockClient->new('player-upnext3');
    my $result;
    eval {
        Plugins::SpotOn::Plugin::_upNextFeed($client, sub { $result = shift }, {});
        1;
    } or fail("CTX-18: _upNextFeed died on a malformed queue payload: $@");
    is( scalar @{ $result->{items} }, 1,
        'CTX-18: malformed payload still renders exactly one (empty-state) item, not a crash' );
    is( $result->{items}[0]{type}, 'textarea',
        'CTX-18: malformed payload renders the textarea empty-state, not partial/garbage items' );
}

# Test 19 (85-07 D-09): the _homeFeed Up Next item is shown only when the
# backend has a queue source (query('queue') defined); with librespot
# (undef) the item is hidden.
{
    Plugins::SpotOn::Unified::DaemonManager::reset_backend();
    my $client = MockClient->new('player-upnext4');
    $Plugins::SpotOn::API::WebPlayer::next_state = 'valid';

    $Plugins::SpotOn::Unified::DaemonManager::next_queue = { current => undef, upcoming => [] };
    my $result;
    Plugins::SpotOn::Plugin::_homeFeed($client, sub { $result = shift }, {});
    ok( (grep { $_->{name} eq 'PLUGIN_SPOTON_UP_NEXT' } @{ $result->{items} }),
        'CTX-19: _homeFeed shows Up Next when the backend answers query(queue) (Soloist)' );

    $Plugins::SpotOn::Unified::DaemonManager::next_queue = undef;
    undef $result;
    Plugins::SpotOn::Plugin::_homeFeed($client, sub { $result = shift }, {});
    ok( !(grep { $_->{name} eq 'PLUGIN_SPOTON_UP_NEXT' } @{ $result->{items} }),
        'CTX-19: _homeFeed hides Up Next when the backend has no queue source (librespot)' );
    ok( (grep { $_->{name} eq 'PLUGIN_SPOTON_RECENTLY_PLAYED' } @{ $result->{items} }),
        'CTX-19: the other Home items are unaffected' );
}

# Test 20 (85-07 D-09 seam): Plugin.pm reaches the queue only through the
# backend role -- no Web API queue call, no Soloist module named.
{
    open(my $fh, '<', "$project_dir/Plugins/SpotOn/Plugin.pm") or die $!;
    my $src = do { local $/; <$fh> };
    close($fh);
    my ($body) = $src =~ /(sub _upNextFeed\b.*?)(?=\nsub \w|\z)/s;
    ok( defined $body && $body !~ /getQueue/, 'CTX-20: _upNextFeed does not mention the Web API queue call' );
    ok( defined $body && $body =~ /backendFor\(\$client\)/ && $body =~ /->query\('queue'\)/, "CTX-20: _upNextFeed reads the queue through backendFor(\$client)->query('queue')" );
    ok( $src !~ /Plugins::SpotOn::Soloist|Backend::Soloist/, 'CTX-20: Plugin.pm names no Soloist module (amputation seam)' );
}

# ============================================================
# 85-14 Task 2 (D-01, D-02): pairing hints in the OPML menu
# ============================================================
require Plugins::SpotOn::API::TokenManager;
my $p14 = Slim::Utils::Prefs::preferences('plugin.spoton');

sub feed_items {
    my ($client) = @_;
    my $out;
    Plugins::SpotOn::Plugin::handleFeed($client, sub { $out = shift }, {});
    return @{ $out->{items} || [] };
}
my @gone_hints = qw(PLUGIN_SPOTON_MIGRATION_REQUIRED PLUGIN_SPOTON_REAUTH_REQUIRED
                    PLUGIN_SPOTON_PLAYBACK_AUTH_REQUIRED PLUGIN_SPOTON_BUNDLED_ID_REVOKED
                    PLUGIN_SPOTON_AUTH_REQUIRED);

# CTX-21: an active account without a valid login gets exactly one pairing hint
{
    Plugins::SpotOn::API::TokenManager::reset_stub();
    Slim::Utils::Cache->new()->clear();
    $p14->set('accounts', { acctpair1 => { displayName => 'P', spotifyUserId => 'p' } });
    $p14->set('activeAccount', 'acctpair1');
    my $client = MockClient->new('player-pair1');

    my @items = feed_items($client);
    my @hint = grep { ($_->{name} // '') eq 'PLUGIN_SPOTON_ACCOUNT_NEEDS_PAIRING' } @items;
    is(scalar(@hint), 1, 'CTX-21: an active account without a valid login shows exactly one pairing hint');
    is($hint[0]{type}, 'textarea', 'CTX-21: the pairing hint is a textarea item');
    my %names = map { ($_->{name} // '') => 1 } @items;
    is(scalar(grep { $names{$_} } @gone_hints), 0,
        'CTX-21: no PKCE / migration / reauth / playback-auth hint accompanies it');
}

# CTX-22: a valid login and no needsPairing flag -> no hint at all
{
    Plugins::SpotOn::API::TokenManager::reset_stub();
    $Plugins::SpotOn::API::TokenManager::valid{acctpair2} = 1;
    $p14->set('accounts', { acctpair2 => { displayName => 'P', spotifyUserId => 'p' } });
    $p14->set('activeAccount', 'acctpair2');

    my @items = feed_items(MockClient->new('player-pair2'));
    is(scalar(grep { ($_->{name} // '') eq 'PLUGIN_SPOTON_ACCOUNT_NEEDS_PAIRING' } @items), 0,
        'CTX-22: an active account with a valid login shows no pairing hint');
}

# WR-03: the rate-limit hint follows the key SpClient writes on a 429
{
    my $hint = sub { scalar grep { ($_->{name} // '') eq 'PLUGIN_SPOTON_RATE_LIMIT_HINT' } @_ };
    my $mk = sub {
        my ($id) = @_;
        Plugins::SpotOn::API::TokenManager::reset_stub();
        Slim::Utils::Cache->new()->clear();
        $Plugins::SpotOn::API::TokenManager::valid{$id} = 1;     # valid login: the pairing hint stays out of the way
        $p14->set('accounts', { $id => { displayName => 'R', spotifyUserId => 'r' } });
        $p14->set('activeAccount', $id);
        return MockClient->new("player-$id");
    };

    require Plugins::SpotOn::API::SpClient;
    my $cache = Slim::Utils::Cache->new();

    my $c1 = $mk->('acctrate1');
    $cache->set(Plugins::SpotOn::API::SpClient::SPCLIENT_RATE_LIMIT_KEY(), Time::HiRes::time() + 30, 30);
    my @items = feed_items($c1);
    is($hint->(@items), 1, 'WR-03: with the SpClient 429 key set the feed shows exactly one rate-limit hint');
    my ($h) = grep { ($_->{name} // '') eq 'PLUGIN_SPOTON_RATE_LIMIT_HINT' } @items;
    is($h ? $h->{type} : 'none', 'textarea', 'WR-03: the rate-limit hint is a textarea item');

    my $c2 = $mk->('acctrate2');
    $cache->set('spoton_rate_limit', Time::HiRes::time() + 30, 30);    # the retired Client.pm key
    is($hint->(feed_items($c2)), 0, 'WR-03: the retired spoton_rate_limit key no longer drives the hint');

    my $c3 = $mk->('acctrate3');
    is($hint->(feed_items($c3)), 0, 'WR-03: with no rate-limit key set the feed shows no hint');

    open(my $fh, '<', "$project_dir/Plugins/SpotOn/API/SpClient.pm") or die $!;
    my $spsrc = do { local $/; <$fh> };
    close($fh);
    my ($declared) = $spsrc =~ /use constant SPCLIENT_RATE_LIMIT_KEY\s*=>\s*'([^']+)'/;
    is(Plugins::SpotOn::API::SpClient::SPCLIENT_RATE_LIMIT_KEY(), $declared // 'undeclared',
        'WR-03: the stub constant equals the key SpClient.pm declares');
    Slim::Utils::Cache->new()->clear();
}

# CTX-23: the migration's needsPairing flag shows the hint even when a login looks valid,
# and still exactly once when both conditions hold
{
    Plugins::SpotOn::API::TokenManager::reset_stub();
    $Plugins::SpotOn::API::TokenManager::valid{acctpair3} = 1;
    $p14->set('accounts', { acctpair3 => { displayName => 'P', spotifyUserId => 'p', needsPairing => 1 } });
    $p14->set('activeAccount', 'acctpair3');
    is(scalar(grep { ($_->{name} // '') eq 'PLUGIN_SPOTON_ACCOUNT_NEEDS_PAIRING' } feed_items(MockClient->new('player-pair3'))), 1,
        'CTX-23: a needsPairing account shows the pairing hint');

    $Plugins::SpotOn::API::TokenManager::valid{acctpair3} = 0;
    is(scalar(grep { ($_->{name} // '') eq 'PLUGIN_SPOTON_ACCOUNT_NEEDS_PAIRING' } feed_items(MockClient->new('player-pair3'))), 1,
        'CTX-23: needsPairing AND no valid login still shows exactly one hint');
}

# CTX-24: no active account -> no hint (the settings page owns first-time setup)
{
    Plugins::SpotOn::API::TokenManager::reset_stub();
    $p14->set('accounts', {});
    $p14->set('activeAccount', '');
    is(scalar(grep { ($_->{name} // '') eq 'PLUGIN_SPOTON_ACCOUNT_NEEDS_PAIRING' } feed_items(MockClient->new('player-pair4'))), 0,
        'CTX-24: no active account shows no pairing hint');
}

# CTX-25: _authRequiredItem
{
    Plugins::SpotOn::API::TokenManager::reset_stub();
    my $item = sub {
        my ($err, $accountId) = @_;
        return Plugins::SpotOn::Plugin::_authRequiredItem(MockClient->new('player-auth'), $accountId, $err);
    };

    $Plugins::SpotOn::API::TokenManager::valid{authok} = 1;
    for my $code (qw(no_credentials invalid_credentials no_token)) {
        is($item->({ error => $code }, 'authok')->{name}, 'PLUGIN_SPOTON_ACCOUNT_NEEDS_PAIRING',
            "CTX-25: error $code maps to the pairing hint even with a valid login");
    }
    is($item->(undef, 'authbad')->{name}, 'PLUGIN_SPOTON_ACCOUNT_NEEDS_PAIRING',
        'CTX-25: an account without a valid login maps to the pairing hint');
    is($item->(undef, 'authok')->{name}, 'PLUGIN_SPOTON_NO_RESULTS',
        'CTX-25: a valid login and no error is a genuine empty result');
    is($item->({ error => 'internal_error' }, 'authok')->{name}, 'PLUGIN_SPOTON_NO_RESULTS',
        'CTX-25: an unrelated error with a valid login stays "no results"');
    is($item->({ error => 'rate_limited' }, 'authbad')->{name}, 'PLUGIN_SPOTON_RATE_LIMITED',
        'CTX-25: rate_limited wins over the pairing hint (unchanged)');
    is($item->({ error => 'rate_limited_local' }, 'authok')->{name}, 'PLUGIN_SPOTON_RATE_LIMITED',
        'CTX-25: rate_limited_local is unchanged too');
    is($item->({ error => 'no_token' }, 'authok')->{type}, 'textarea', 'CTX-25: the hint is a textarea item');
}

# CTX-26: the source carries no PKCE / migration / reauth reference in these subs
{
    open(my $fh, '<', "$project_dir/Plugins/SpotOn/Plugin.pm") or die $!;
    my $src = do { local $/; <$fh> };
    close($fh);
    my ($auth) = $src =~ /(sub _authRequiredItem\b.*?)(?=\nsub \w|\z)/s;
    my ($feed) = $src =~ /(sub handleFeed\b.*?)(?=\nsub \w|\z)/s;
    my $code = join("\n", grep { !/^\s*#/ } split /\n/, ($auth // '') . "\n" . ($feed // ''));
    ok(length $code, 'CTX-26: handleFeed and _authRequiredItem were found in the source');
    unlike($code, qr/PKCE|accountNeedsMigration|anyAccountNeedsReauth|needsReauth|reauthReason|BUNDLED_ID_REVOKED|REAUTH_REQUIRED|MIGRATION_REQUIRED/,
        'CTX-26: handleFeed and _authRequiredItem name no PKCE / migration / reauth thing');
}

# ============================================================
# CTX-27: pkceRemoved one-shot (T-85-27, D-01/D-02)
# ============================================================
{
    my $spoton_dir = File::Spec->catdir($cache_dir, 'spoton');
    my $mk = sub {
        my ($rel, $content) = @_;
        my $f = File::Spec->catfile($spoton_dir, split m{/}, $rel);
        my ($vol, $dirs) = File::Spec->splitpath($f);
        make_path($dirs) unless -d $dirs;
        open(my $out, '>', $f) or die "$f: $!";
        print $out $content;
        close($out);
        return $f;
    };

    my @acct_files = (
        $mk->('aaaa1111/pkce_tokens.json',           '{"refresh_token":"r1"}'),
        $mk->('bbbb2222/pkce_tokens.json',           '{"refresh_token":"r2"}'),
        $mk->('bbbb2222/pkce_tokens.json.tmp.4242',  '{"refresh_token":"partial"}'),
        $mk->('pkce_tokens.json',                    '{"refresh_token":"legacy-flat"}'),
    );
    my $keep_creds = $mk->('aaaa1111/credentials.json', '{"auth_type":1,"username":"u","auth_data":"d"}');
    my $odd_name   = $mk->('odd name/pkce_tokens.json', '{"refresh_token":"odd"}');

    # a symlinked "account" directory that points outside: never followed
    my $outside = File::Temp::tempdir(CLEANUP => 1);
    open(my $of, '>', "$outside/pkce_tokens.json") or die $!;
    print $of '{"refresh_token":"outside"}';
    close($of);
    my $link = File::Spec->catdir($spoton_dir, 'cccc3333');
    my $linked = symlink($outside, $link);

    $p14->set('accounts', {
        aaaa1111 => { displayName => 'A', spotifyUserId => 'a' },
        bbbb2222 => { displayName => 'B', spotifyUserId => 'b' },
    });
    $p14->set('clientId', 'a-custom-client-id');
    $p14->set('pkceRemoved', 0);
    my $c14 = Slim::Utils::Cache->new();
    $c14->set($_, 'x') for qw(spoton_token_aaaa1111 spoton_needs_reauth_aaaa1111 spoton_token_bbbb2222 spoton_needs_reauth_bbbb2222);
    $c14->set('spoton_resp_keepme', 'y');

    ok(Plugins::SpotOn::Plugin->can('_removePkceOnce'), 'CTX-27: Plugin.pm defines _removePkceOnce');
    Plugins::SpotOn::Plugin::_removePkceOnce() if Plugins::SpotOn::Plugin->can('_removePkceOnce');

    is(scalar(grep { -e $_ } @acct_files), 0, 'CTX-27: every pkce_tokens.json (account dirs, leftover .tmp, legacy flat) is deleted');
    ok(-f $keep_creds, 'CTX-27: credentials.json next to a deleted token file survives');
    ok(-f $odd_name, 'CTX-27: a directory whose name is not a plain account id is left alone (ids are regex-checked)');
    SKIP: {
        skip 'symlink not available', 1 unless $linked;
        ok(-f "$outside/pkce_tokens.json", 'CTX-27: a symlinked account directory is never followed');
    }
    ok(!defined $p14->get('clientId'), 'CTX-27: the clientId pref is removed');
    is(scalar(grep { defined $c14->get($_) } qw(spoton_token_aaaa1111 spoton_needs_reauth_aaaa1111 spoton_token_bbbb2222 spoton_needs_reauth_bbbb2222)), 0,
        'CTX-27: the spoton_token_ / spoton_needs_reauth_ cache keys of every account are removed');
    is($c14->get('spoton_resp_keepme'), 'y', 'CTX-27: unrelated cache keys are untouched');
    is($p14->get('pkceRemoved'), 1, 'CTX-27: the pkceRemoved marker is set');

    # idempotency: with the marker set a second run changes nothing
    my $again = $mk->('aaaa1111/pkce_tokens.json', '{"refresh_token":"late"}');
    $p14->set('clientId', 'late-client-id');
    Plugins::SpotOn::Plugin::_removePkceOnce() if Plugins::SpotOn::Plugin->can('_removePkceOnce');
    ok(-f $again && $p14->get('clientId') eq 'late-client-id',
        'CTX-27: the one-shot is idempotent -- a second run is a no-op (file and pref untouched)');

    # wiring in the source: a default of 0 and the call between the intake and init()
    open(my $fh, '<', "$project_dir/Plugins/SpotOn/Plugin.pm") or die $!;
    my $src = do { local $/; <$fh> };
    close($fh);
    like($src, qr/pkceRemoved\s*=>\s*0/, 'CTX-27: pkceRemoved is initialised to 0 in $prefs->init');
    my ($body) = $src =~ /(sub _startUnifiedDaemons\b.*?)(?=\nsub \w|\z)/s;
    $body = join("\n", grep { !/^\s*#/ } split /\n/, $body // '');    # comments name init() too
    my ($i_auth, $i_pkce, $i_init) = map { length $body ? index($body, $_) : -1 }
        ("'authChainMigrated'", '_removePkceOnce()', 'DaemonManager->init()');
    ok($i_auth >= 0 && $i_pkce > $i_auth && $i_init > $i_pkce,
        'CTX-27: _startUnifiedDaemons runs _removePkceOnce after authChainMigrated and before DaemonManager->init()');
}

# ============================================================
# 87.1-02 (WR-02): no %_playAllItemCache entry is ever handed out live. Every
# store and every slice goes through _playAllCacheStore / _playAllCacheSlice,
# which copy. XMLBrowser writes items/offset/fetched/fetchSize/total into the
# items it is given (XMLBrowser.pm 1549-1569); a live cached item carried those
# writes into the next request (Play All after a re-listing queued one track
# or died at XMLBrowser.pm:1013).
#   WR02-1  the store helper keeps a copy (writes into the passed items stay out)
#   WR02-2  the slice helper returns {items, offset, total} with copies
#   WR02-3  _playlistFeed: fill, XMLBrowser-style writes, slice -> clean item
#   WR02-4  _artistAlbumsFeed: the review's fill, single walk, slice
#   WR02-S  no direct cache assignment or inline slice outside the two helpers;
#           9 store, 7 keep and 11 slice call sites (quick 261224-gww review
#           WR-02: the three sites of _userPlaylistsFeed and _showFeed keep their list
#           through _playAllCacheKeep, which stores a complete list only; its own
#           store call is one of the 9, and a failed listing of _userPlaylistsFeed
#           drops the older list through it. WR-01: the add-to-playlist picker keeps
#           the list it showed, two keep sites. IN-03: the slice sites are pinned to their
#           number too, so a reply built without the slice helper is noticed; 99-02:
#           _savedAudiobooksFeed adds one keep and one slice site)
# ============================================================
{
    require Scalar::Util;
    # symbol-table check: the stubbed base class answers ->can() with true for everything
    my $have_store = defined &Plugins::SpotOn::Plugin::_playAllCacheStore ? 1 : 0;
    my $have_slice = defined &Plugins::SpotOn::Plugin::_playAllCacheSlice ? 1 : 0;

    my $refs_of;
    $refs_of = sub {
        my ($n, $acc) = @_;
        $acc ||= {};
        return $acc unless ref $n eq 'ARRAY' || ref $n eq 'HASH';
        $acc->{ Scalar::Util::refaddr($n) } = 1;
        $refs_of->($_, $acc) for (ref $n eq 'ARRAY' ? @$n : values %$n);
        return $acc;
    };
    my $shared = sub { my ($x, $y) = @_; scalar grep { exists $y->{$_} } keys %$x };

    # WR02-1
    {
        my @items = ( { name => 'a', items => [ { name => 'inner' } ] }, { name => 'b' } );
        my $entry = $have_store ? Plugins::SpotOn::Plugin::_playAllCacheStore('wr02:store:1', \@items) : undef;
        $items[0]{fetched} = 1;
        $items[0]{items}[0]{offset} = 9;
        push @items, { name => 'c' };
        ok($have_store && ref $entry eq 'HASH' && ref $entry->{items} eq 'ARRAY'
            && @{ $entry->{items} } == 2
            && !exists $entry->{items}[0]{fetched}
            && !exists $entry->{items}[0]{items}[0]{offset},
            'WR02-1: _playAllCacheStore keeps a copy; writes into the passed items do not reach the cache');
    }

    # WR02-2
    {
        my $entry = { ts => time(), items => [ { name => 'a' }, { name => 'b', items => [ { name => 'x' } ] }, { name => 'c' } ] };
        my $s1 = $have_slice ? Plugins::SpotOn::Plugin::_playAllCacheSlice($entry, 1, 2)  : undef;
        my $s2 = $have_slice ? Plugins::SpotOn::Plugin::_playAllCacheSlice($entry, 1, 2)  : undef;
        my $s3 = $have_slice ? Plugins::SpotOn::Plugin::_playAllCacheSlice($entry, 2, 10) : undef;
        my $shape = $have_slice && ref $s1->{items} eq 'ARRAY' && @{ $s1->{items} } == 2
            && $s1->{offset} == 1 && $s1->{total} == 3
            && $s1->{items}[0]{name} eq 'b' && $s1->{items}[1]{name} eq 'c'
            && @{ $s3->{items} } == 1 && $s3->{offset} == 2 && $s3->{total} == 3;
        my $n_shared = $have_slice ? $shared->($refs_of->($s1), $refs_of->($entry)) + $shared->($refs_of->($s1), $refs_of->($s2)) : -1;
        if ($have_slice) {
            $s1->{items}[0]{fetched} = 1;
            $s1->{items}[0]{items}[0]{offset} = 4;
        }
        ok($shape && $n_shared == 0 && !exists $entry->{items}[1]{fetched} && !exists $entry->{items}[1]{items}[0]{offset},
            "WR02-2: _playAllCacheSlice returns {items, offset, total} with copies; shared refs=$n_shared");
    }

    my $client = MockClient->new('player-wr02');
    Slim::Utils::Prefs::preferences('plugin.spoton')->set('activeAccount', 'wr02-account');

    # WR02-3: _playlistFeed fill, XMLBrowser-style writes, slice
    {
        Plugins::SpotOn::API::SpClient::reset_calls();
        $Plugins::SpotOn::API::SpClient::next_playlist_items = {
            total => 3,
            items => [ map { { track => { name => "WR02 T$_", uri => "spotify:track:WRT$_",
                                          artists => [ { id => 'WRA1', name => 'Artist' } ],
                                          album   => { id => 'WRAL1', name => 'Album', images => [] },
                                          duration_ms => 1000 } } } 1 .. 3 ],
        };
        my ($fill, $slice);
        Plugins::SpotOn::Plugin::_playlistFeed($client, sub { $fill = shift }, { index => 0, quantity => 25000 }, { playlistId => 'wr02playlist' });
        my $n_fill = ($fill && ref $fill->{items} eq 'ARRAY') ? scalar @{ $fill->{items} } : 0;
        for my $it (@{ $fill->{items} || [] }) {    # what XMLBrowser writes into the items it was handed
            $it->{offset} = 7; $it->{fetched} = 1; $it->{fetchSize} = 25000; $it->{total} = 3; $it->{items} = [ { name => 'written' } ];
        }
        Plugins::SpotOn::Plugin::_playlistFeed($client, sub { $slice = shift }, { index => 1, quantity => 1 }, { playlistId => 'wr02playlist' });
        my $it = $slice && ref $slice->{items} eq 'ARRAY' ? $slice->{items}[0] : undef;
        ok($n_fill == 3 && $it && @{ $slice->{items} } == 1 && $slice->{offset} == 1 && $slice->{total} == 3
            && !exists $it->{fetched} && !exists $it->{fetchSize} && (($it->{offset} // 0) != 7)
            && !(grep { ($_->{name} // '') eq 'written' } @{ $it->{items} || [] }),
            'WR02-3: _playlistFeed play-all fill, XMLBrowser-style writes, then a slice returns an item without fetched/fetchSize/items/offset');
    }

    # WR02-4: the review's sequence through _artistAlbumsFeed (fill, single walk into one album, slice)
    {
        Plugins::SpotOn::API::SpClient::reset_calls();
        $Plugins::SpotOn::API::SpClient::next_artist_albums = {
            total => 3, offset => 0, limit => 10,
            items => [ map { { id => "WRAL$_", name => "WR02 Album $_", release_date => '2020-01-01', images => [],
                               artists => [ { id => 'WRAR1', name => 'Artist' } ] } } 1 .. 3 ],
        };
        my ($fill, $slice);
        Plugins::SpotOn::Plugin::_artistAlbumsFeed($client, sub { $fill = shift }, { index => 0, quantity => 25000 },
            { artistId => 'WRAR1', includeGroups => 'album' });
        my $n_fill = ($fill && ref $fill->{items} eq 'ARRAY') ? scalar @{ $fill->{items} } : 0;
        if ($n_fill == 3) {    # a single-track walk: XMLBrowser descends into album 2 and writes its level there
            my $album = $fill->{items}[1];
            $album->{offset} = 5; $album->{fetched} = 1; $album->{fetchSize} = 25000; $album->{total} = 1;
            $album->{items} = [ { name => 'only track' } ];
        }
        Plugins::SpotOn::Plugin::_artistAlbumsFeed($client, sub { $slice = shift }, { index => 1, quantity => 1 },
            { artistId => 'WRAR1', includeGroups => 'album' });
        my $it = $slice && ref $slice->{items} eq 'ARRAY' ? $slice->{items}[0] : undef;
        ok($n_fill == 3 && $it && @{ $slice->{items} } == 1 && $slice->{offset} == 1 && $slice->{total} == 3
            && !exists $it->{fetched} && !exists $it->{fetchSize} && !exists $it->{items} && (($it->{offset} // 0) != 5),
            'WR02-4: _artistAlbumsFeed fill, single walk, then a slice returns the album item without the walk\'s writes');
    }

    # WR02-S: source shape of Plugin.pm
    {
        open(my $pfh, '<', "$project_dir/Plugins/SpotOn/Plugin.pm") or die "Cannot read Plugin.pm: $!";
        my @lines = <$pfh>;
        close $pfh;
        my ($sub, @direct, @inline, $stores, $keeps, $slices) = ('');
        $stores = $keeps = $slices = 0;
        for my $i (0 .. $#lines) {
            my $l = $lines[$i];
            next if $l =~ /^\s*#/;
            $sub = $1 if $l =~ /^sub\s+(\w+)/;
            my $in_helper = $sub eq '_playAllCacheStore' || $sub eq '_playAllCacheSlice';
            push @direct, ($i + 1) . ": $l" if !$in_helper && $l =~ /\$_playAllItemCache\{[^}]*\}\s*=[^=~]/;
            push @inline, ($i + 1) . ": $l" if !$in_helper && $l =~ /\@\{\s*\$cached->\{items\}\s*\}\[/;
            next if $l =~ /^sub\s/;
            $stores++ if $l =~ /_playAllCacheStore\(/;
            $keeps++  if $l =~ /_playAllCacheKeep\(/;
            $slices++ if $l =~ /_playAllCacheSlice\(/;
        }
        ok(!@direct && !@inline && $stores == 9 && $keeps == 7 && $slices == 11,
            "WR02-S: Plugin.pm has no direct %_playAllItemCache assignment or inline slice outside the helpers; store calls=$stores (want 9), keep calls=$keeps (want 7), slice calls=$slices (want 11)")
            or diag("direct assignments:\n" . join('', @direct) . "inline slices:\n" . join('', @inline));
    }
}

# ============================================================
# 87.1-03 (GH #211): the artist tabs hand their own release group to getArtistAlbums.
#   AR-1  _artistAlbumsFeed with includeGroups single passes include_groups single and renders the stub's item
#   AR-2  each _artistFeed tab reaches getArtistAlbums with its own include_groups (album, single, compilation, appears_on)
#   AR-3  _artistFeed rows (decision fill: four rows, the fourth appears_on; hide: three rows, none appears_on)
# ============================================================
{
    my $client = MockClient->new('player-ar211');
    Slim::Utils::Prefs::preferences('plugin.spoton')->set('activeAccount', 'ar211-account');
    my $DECISION = 'fill';    # 87.1-03-DECISION.txt: fill = four tab rows, hide = three (no appears_on)

    # AR-1
    {
        Plugins::SpotOn::API::SpClient::reset_calls();
        $Plugins::SpotOn::API::SpClient::next_artist_albums = {
            total => 1, offset => 0, limit => 10,
            items => [ { id => 'AR1AL1', name => 'AR Single One', release_date => '2020-01-01', images => [],
                         artists => [ { id => 'AR1ART', name => 'Artist' } ] } ],
        };
        my $res;
        Plugins::SpotOn::Plugin::_artistAlbumsFeed($client, sub { $res = shift }, { index => 0, quantity => 50 },
            { artistId => 'AR1ART', includeGroups => 'single' });
        my @calls = @Plugins::SpotOn::API::SpClient::artist_albums_calls;
        ok(scalar(@calls) >= 1 && !grep({ ($_->[2]{include_groups} // '') ne 'single' } @calls),
            'AR-1: _artistAlbumsFeed passes include_groups single to getArtistAlbums (every call)');
        my @names = map { $_->{name} // '' } @{ ($res && $res->{items}) || [] };
        ok(scalar(@names) == 1 && $names[0] =~ /AR Single One/, 'AR-1: _artistAlbumsFeed renders the stub\'s item');
    }

    # AR-2 and AR-3
    {
        my ($rows, $feed);
        Plugins::SpotOn::Plugin::_artistFeed($client, sub { $feed = shift }, {}, { artistId => 'AR2ART' });
        $rows = ($feed && ref $feed->{items} eq 'ARRAY') ? $feed->{items} : [];
        my %seen;
        my $n = 0;
        for my $row (@$rows) {
            $n++;
            Plugins::SpotOn::API::SpClient::reset_calls();
            my $want = $row->{passthrough}[0]{includeGroups};
            my $cb_res;
            $row->{url}->($client, sub { $cb_res = shift }, { index => 0, quantity => 50 }, $row->{passthrough}[0]);
            my @calls = @Plugins::SpotOn::API::SpClient::artist_albums_calls;
            $seen{ $want // '' } = (scalar(@calls) >= 1 && !grep({ ($_->[2]{include_groups} // '') ne ($want // '') } @calls)) ? 1 : 0;
        }
        my @groups = map { $_->{passthrough}[0]{includeGroups} // '' } @$rows;
        is_deeply([ sort @groups ], [ sort(($DECISION eq 'fill') ? qw(album single compilation appears_on) : qw(album single compilation)) ],
            'AR-2: the tabs carry one distinct include_groups value each: ' . join(',', @groups));
        ok(!grep({ !$seen{$_} } @groups), 'AR-2: each tab reaches getArtistAlbums with its own include_groups value');

        if ($DECISION eq 'fill') {
            is(scalar(@$rows), 4, 'AR-3: _artistFeed lists four rows (decision fill)');
            is($groups[3], 'appears_on', 'AR-3: the fourth row is appears_on (decision fill)');
        } else {
            is(scalar(@$rows), 3, 'AR-3: _artistFeed lists three rows (decision hide)');
            ok(!grep({ $_ eq 'appears_on' } @groups), 'AR-3: no appears_on row (decision hide)');
        }
    }
}

# ============================================================
# 261114-kus: Appears On cap hint row. SpClient caps appears_on at 100 album ids and answers `available`
# (uncapped count) only when it cut something; the tab then ends with ONE non-playable hint row at index 100
# in every branch (browse blocks, Play-All fill, play-all cache slice).
#   AOF-1 browse blocks: total 101, the hint only in the block that reaches index 100 with room left
#   AOF-2 Play-All fill (Material quantity 25000): 100 albums in order, then the hint, 100 playable items
#   AOF-3 LMS play-command shape (no index, no quantity): same list, 100 playable items
#   AOF-4 play-all cache after AOF-2: the hint is served at index 100 from the cache, no new API call
#   AOF-5 control: album tab has no cap, no hint
# ============================================================
{
    main::reset_timers();
    my $client = MockClient->new('player-kus');
    Slim::Utils::Prefs::preferences('plugin.spoton')->set('activeAccount', 'kus-account');

    no warnings 'redefine';
    local *Plugins::SpotOn::API::SpClient::getArtistAlbums = sub {
        my ($class, $accountId, $artistId, $params, $cb) = @_;
        push @Plugins::SpotOn::API::SpClient::artist_albums_calls, [$accountId, $artistId, $params];
        my $capped = ($params->{include_groups} // '') eq 'appears_on';
        my ($n, $pfx, $idp) = $capped ? (100, 'Cap Album', 'KUSAO') : (150, 'Plain Album', 'KUSAL');
        my $from = $params->{offset} // 0;
        my $to   = $from + ($params->{limit} // 10) - 1;
        $to = $n - 1 if $to > $n - 1;
        my @items = $from <= $to
            ? map { { id => "$idp$_", name => "$pfx $_", release_date => '2020-01-01', images => [],
                      artists => [ { id => 'KUSART', name => 'Artist' } ] } } ($from + 1 .. $to + 1)
            : ();
        my $reply = { items => \@items, total => $n, offset => $from, limit => $params->{limit} };
        $reply->{available} = 515 if $capped;
        $cb->($reply);
    };
    local *Plugins::SpotOn::Plugin::cstring = sub { join('|', @_[1 .. $#_]) };

    my $feed = sub {
        my ($artistId, $groups, $args) = @_;
        my $res;
        Plugins::SpotOn::Plugin::_artistAlbumsFeed($client, sub { $res = shift }, $args,
            { artistId => $artistId, includeGroups => $groups });
        main::run_timers();
        return $res;
    };
    my $isHint = sub {
        my ($it) = @_;
        return ref($it) eq 'HASH' && ($it->{type} // '') eq 'text'
            && ($it->{name} // '') eq 'PLUGIN_SPOTON_APPEARS_ON_CAPPED|100|515'
            && !grep { exists $it->{$_} } qw(url play favorites_url playall passthrough);
    };
    my $playable = sub { scalar grep { ref($_) eq 'HASH' && (defined $_->{url} || defined $_->{play} || defined $_->{favorites_url}) } @{ $_[0] } };
    my $texts    = sub { scalar grep { ref($_) eq 'HASH' && ($_->{type} // '') eq 'text' } @{ $_[0] } };
    my $names    = sub { join(',', map { $_->{name} // '' } @{ $_[0] }) };
    my @capNames = map { "Cap Album $_" } 1 .. 100;

    # AOF-1
    {
        Plugins::SpotOn::API::SpClient::reset_calls();
        my $r = $feed->('KUSB', 'appears_on', { index => 0, quantity => 50 });
        my $it = ($r && $r->{items}) || [];
        is(scalar @$it, 50, 'AOF-1: block 0/50 holds 50 items');
        is($texts->($it), 0, 'AOF-1: block 0/50 has no hint row');
        is($r && $r->{total}, 101, 'AOF-1: block 0/50 reports total 101');

        $r = $feed->('KUSB', 'appears_on', { index => 50, quantity => 50 });
        $it = ($r && $r->{items}) || [];
        is(scalar @$it, 50, 'AOF-1: block 50/50 holds 50 items');
        is($texts->($it), 0, 'AOF-1: block 50/50 is full, the hint waits for the next block');
        is($r && $r->{total}, 101, 'AOF-1: block 50/50 reports total 101');

        $r = $feed->('KUSB', 'appears_on', { index => 100, quantity => 50 });
        $it = ($r && $r->{items}) || [];
        is(scalar @$it, 1, 'AOF-1: block 100/50 holds exactly one item');
        ok($it->[0] && $isHint->($it->[0]), 'AOF-1: block 100/50 carries the hint row');
        is($r && $r->{total}, 101, 'AOF-1: block 100/50 reports total 101');

        $r = $feed->('KUSB', 'appears_on', { index => 90, quantity => 50 });
        $it = ($r && $r->{items}) || [];
        is(scalar @$it, 11, 'AOF-1: block 90/50 holds 10 albums and the hint');
        is($names->([ @$it[0 .. 9] ]), join(',', map { "Cap Album $_" } 91 .. 100), 'AOF-1: block 90/50 album names 91..100');
        ok($it->[10] && $isHint->($it->[10]), 'AOF-1: block 90/50 ends with the hint row');
        is($r && $r->{total}, 101, 'AOF-1: block 90/50 reports total 101');

        $r = $feed->('KUSB', 'appears_on', { index => 0, quantity => 200 });
        $it = ($r && $r->{items}) || [];
        is(scalar @$it, 101, 'AOF-1: block 0/200 holds 101 items');
        ok($it->[100] && $isHint->($it->[100]), 'AOF-1: block 0/200 has the hint as item 100');
        is($r && $r->{total}, 101, 'AOF-1: block 0/200 reports total 101');
    }

    # AOF-2
    {
        Plugins::SpotOn::API::SpClient::reset_calls();
        my $r = $feed->('KUSP', 'appears_on', { index => 0, quantity => 25000 });
        my $it = ($r && $r->{items}) || [];
        is(scalar @$it, 101, 'AOF-2: Play-All fill holds 101 items');
        is($names->([ @$it[0 .. 99] ]), join(',', @capNames), 'AOF-2: items 0..99 are Cap Album 1..100 in order');
        ok($it->[100] && $isHint->($it->[100]), 'AOF-2: item 100 is the hint row');
        is($playable->($it), 100, 'AOF-2: exactly 100 playable items');
    }

    # AOF-3
    {
        Plugins::SpotOn::API::SpClient::reset_calls();
        my $r = $feed->('KUSQ', 'appears_on', {});
        my $it = ($r && $r->{items}) || [];
        is(scalar @$it, 101, 'AOF-3: the LMS play shape (no index, no quantity) holds 101 items');
        is($it->[0] && $it->[0]{name}, 'Cap Album 1', 'AOF-3: item 0 is Cap Album 1');
        ok($it->[-1] && $isHint->($it->[-1]), 'AOF-3: the last item is the hint row');
        is($playable->($it), 100, 'AOF-3: exactly 100 playable items');
    }

    # AOF-4 (after AOF-2: KUSP is in the play-all cache)
    {
        Plugins::SpotOn::API::SpClient::reset_calls();
        my $r = $feed->('KUSP', 'appears_on', { index => 100, quantity => 50 });
        my $it = ($r && $r->{items}) || [];
        is(scalar @$it, 1, 'AOF-4: the cache slice at index 100 holds one item');
        ok($it->[0] && $isHint->($it->[0]), 'AOF-4: the cache slice at index 100 is the hint row');
        is($r && $r->{total}, 101, 'AOF-4: the cache slice reports total 101');
        is(scalar(@Plugins::SpotOn::API::SpClient::artist_albums_calls), 0, 'AOF-4: served from the cache, no getArtistAlbums call');
        $r = $feed->('KUSP', 'appears_on', { index => 0, quantity => 10 });
        $it = ($r && $r->{items}) || [];
        is(scalar @$it, 10, 'AOF-4: the cache slice at index 0 holds 10 album items');
        is($texts->($it), 0, 'AOF-4: the first cache slice has no hint row');
        is($r && $r->{total}, 101, 'AOF-4: the first cache slice reports total 101 too');
    }

    # AOF-5 (control)
    {
        Plugins::SpotOn::API::SpClient::reset_calls();
        my $r = $feed->('KUSC', 'album', { index => 100, quantity => 100 });
        my $it = ($r && $r->{items}) || [];
        is(scalar @$it, 50, 'AOF-5: album block 100/100 holds 50 items');
        is($names->($it), join(',', map { "Plain Album $_" } 101 .. 150), 'AOF-5: album block names Plain Album 101..150');
        is($texts->($it), 0, 'AOF-5: album block has no hint row');
        is($r && $r->{total}, 150, 'AOF-5: album block reports total 150');

        $r = $feed->('KUSD', 'album', { index => 0, quantity => 25000 });
        $it = ($r && $r->{items}) || [];
        is(scalar @$it, 150, 'AOF-5: album Play-All fill holds 150 items');
        is($texts->($it), 0, 'AOF-5: album Play-All fill has no hint row');
    }
}

# 92-13 (GH #238): the favourite path (explodePlaylist, playlist branch) yields per cached page (cells #238-X1..X3)
# LMS plays the favorites_url spoton://playlist:<id> of a playlist item through explodePlaylist, which pages
# getPlaylistItems on its own. A page answered synchronously (cache hit) hands the next page to a 0-delay timer;
# a page that arrived later continues directly; a list of one page completes inside the call.
{
    my $client = MockClient->new('player-fav238');
    Slim::Utils::Prefs::preferences('plugin.spoton')->set('activeAccount', 'fav238-account');

    my $entries = sub {
        my ($n) = @_;
        return [ map { { track => { id => sprintf('XT%03d', $_), name => "Fav Track $_", uri => sprintf('spotify:track:XT%03d', $_),
                                    artists => [ { id => 'XA1', name => 'Fav Artist' } ],
                                    album   => { id => 'XAL1', name => 'Fav Album', images => [] },
                                    duration_ms => 1000 } } } 1 .. $n ];
    };
    my $slice_for = sub {
        my ($all, $params) = @_;
        my $from = $params->{offset};
        my $to   = $from + $params->{limit} - 1;
        $to = $#$all if $to > $#$all;
        return { items => ($from <= $to ? [ @{$all}[$from .. $to] ] : []), total => scalar(@$all) };
    };
    my $requests = sub {
        join(' ', map { $_->[2]{offset} . '+' . $_->[2]{limit} } @Plugins::SpotOn::API::SpClient::playlist_items_calls);
    };
    my $wanted_urls = sub { [ map { sprintf('spoton://track:XT%03d', $_) } 1 .. $_[0] ] };

    # 96.1-04 (D-08): explodePlaylist pages by SpClient->trackBatchSize, the size of the play-all fetch (200
    # in production), no longer by the playlist_items page limit. X1..X3 run with the batch size localised
    # to 10 and the playlist_items page limit to 7: the old page size asks "0+7", the new one "0+10".
    # X4 below runs without the localisation (the stub's own 100).
    {
    no warnings qw(redefine once);
    local *Plugins::SpotOn::API::SpClient::trackBatchSize = sub { 10 };
    local *Plugins::SpotOn::API::SpClient::pageLimit      = sub { 7 };

    # X1: warm, 25 entries, page size 10, every page answered synchronously
    {
        Plugins::SpotOn::API::SpClient::reset_calls();
        main::reset_timers();
        my $all = $entries->(25);
        $Plugins::SpotOn::API::SpClient::playlist_items_hook = sub { my ($params, $cb) = @_; $cb->($slice_for->($all, $params)) };
        my ($res, $fired) = (undef, 0);
        Plugins::SpotOn::ProtocolHandler->explodePlaylist($client, 'spoton://playlist:xfav238a', sub { $res = shift; $fired++ });
        my @bad;
        push @bad, 'after the call: requests "' . $requests->() . '" (want 0+10)' unless $requests->() eq '0+10';
        push @bad, "after the call: callback fired $fired times" if $fired;
        my @q = @Slim::Utils::Timers::queue;
        push @bad, 'after the call: ' . scalar(@q) . ' queued timers (want 1)' unless @q == 1;
        push @bad, 'timer object is not undef or the timer is not due now'
            unless @q && !defined $q[0][0] && $q[0][1] <= Time::HiRes::time();
        main::run_one_timer();
        push @bad, 'after one step: requests "' . $requests->() . '" (want 0+10 10+10)' unless $requests->() eq '0+10 10+10';
        push @bad, "after one step: callback fired $fired times" if $fired;
        main::run_one_timer();
        push @bad, 'after two steps: requests "' . $requests->() . '" (want 0+10 10+10 20+10)' unless $requests->() eq '0+10 10+10 20+10';
        push @bad, "after two steps: callback fired $fired times (want 1)" unless $fired == 1;
        my @urls = map { $_->{url} } @{ ($res && $res->{items}) || [] };
        push @bad, 'urls: ' . scalar(@urls) . ' items, not the 25 entries in order' unless is_deeply_quiet(\@urls, $wanted_urls->(25));
        push @bad, scalar(@Slim::Utils::Timers::queue) . ' timers left in the queue' if @Slim::Utils::Timers::queue;
        diag(join("\n", @bad)) if @bad;
        ok(!@bad, '#238-X1: warm favourite playlist - one request per timer tick, 25 items in order after the last tick');
    }

    # X2: one page (7 entries) completes inside the call
    {
        Plugins::SpotOn::API::SpClient::reset_calls();
        main::reset_timers();
        my $all = $entries->(7);
        $Plugins::SpotOn::API::SpClient::playlist_items_hook = sub { my ($params, $cb) = @_; $cb->($slice_for->($all, $params)) };
        my ($res, $fired) = (undef, 0);
        Plugins::SpotOn::ProtocolHandler->explodePlaylist($client, 'spoton://playlist:xfav238b', sub { $res = shift; $fired++ });
        my @bad;
        push @bad, "callback fired $fired times before the call returned (want 1)" unless $fired == 1;
        push @bad, 'requests "' . $requests->() . '" (want 0+10)' unless $requests->() eq '0+10';
        push @bad, scalar(@Slim::Utils::Timers::queue) . ' timers queued (want 0)' if @Slim::Utils::Timers::queue;
        push @bad, 'items: ' . scalar(@{ ($res && $res->{items}) || [] }) . ' (want 7)' unless @{ ($res && $res->{items}) || [] } == 7;
        diag(join("\n", @bad)) if @bad;
        ok(!@bad, '#238-X2: a favourite playlist of one page completes inside the call, no timer');
    }

    # X3: cold, every page arrives later - the next page is requested directly, never through the timer
    {
        Plugins::SpotOn::API::SpClient::reset_calls();
        main::reset_timers();
        my $all = $entries->(25);
        my @pending;
        $Plugins::SpotOn::API::SpClient::playlist_items_hook = sub { my ($params, $cb) = @_; push @pending, [ $params, $cb ] };
        my ($res, $fired) = (undef, 0);
        Plugins::SpotOn::ProtocolHandler->explodePlaylist($client, 'spoton://playlist:xfav238c', sub { $res = shift; $fired++ });
        my @bad;
        push @bad, 'after the call: requests "' . $requests->() . '" (want 0+10)' unless $requests->() eq '0+10';
        push @bad, 'timer queued after the call' if @Slim::Utils::Timers::queue;
        for my $step (1 .. 3) {
            my $p = shift @pending or do { push @bad, "no pending page $step"; last };
            $p->[1]->($slice_for->($all, $p->[0]));
            push @bad, "after callback $step: " . scalar(@Slim::Utils::Timers::queue) . ' timers queued (want 0)' if @Slim::Utils::Timers::queue;
            if ($step == 1) {
                push @bad, 'after callback 1: requests "' . $requests->() . '" (want 0+10 10+10)' unless $requests->() eq '0+10 10+10';
            } elsif ($step == 2) {
                push @bad, 'after callback 2: requests "' . $requests->() . '" (want 0+10 10+10 20+10)' unless $requests->() eq '0+10 10+10 20+10';
            }
        }
        push @bad, "callback fired $fired times (want 1)" unless $fired == 1;
        my @urls = map { $_->{url} } @{ ($res && $res->{items}) || [] };
        push @bad, 'urls: ' . scalar(@urls) . ' items, not the 25 entries in order' unless is_deeply_quiet(\@urls, $wanted_urls->(25));
        diag(join("\n", @bad)) if @bad;
        ok(!@bad, '#238-X3: cold favourite playlist - each page continues directly, no timer, 25 items in order');
    }

    }    # end of the localised batch size of X1..X3

    # X4 (96.1-04, D-08): no localisation - 250 entries, cold, the stub's trackBatchSize (100) and
    # pageLimit (10): the favourite path pages by trackBatchSize, "0+100 100+100 200+100", like the play-all.
    # The old code asked pageLimit('playlist_items') pages ("0+10 10+10 ...").
    {
        Plugins::SpotOn::API::SpClient::reset_calls();
        main::reset_timers();
        my $all = $entries->(250);
        my @pending;
        $Plugins::SpotOn::API::SpClient::playlist_items_hook = sub { my ($params, $cb) = @_; push @pending, [ $params, $cb ] };
        my ($res, $fired) = (undef, 0);
        Plugins::SpotOn::ProtocolHandler->explodePlaylist($client, 'spoton://playlist:xfav238d', sub { $res = shift; $fired++ });
        my $steps = 0;
        while (my $p = shift @pending) {
            last if ++$steps > 40;
            $p->[1]->($slice_for->($all, $p->[0]));
        }
        my @bad;
        push @bad, 'requests "' . $requests->() . '" (want 0+100 100+100 200+100)' unless $requests->() eq '0+100 100+100 200+100';
        push @bad, "callback fired $fired times (want 1)" unless $fired == 1;
        push @bad, scalar(@Slim::Utils::Timers::queue) . ' timers queued (want 0)' if @Slim::Utils::Timers::queue;
        my @urls = map { $_->{url} } @{ ($res && $res->{items}) || [] };
        push @bad, 'urls: ' . scalar(@urls) . ' items, not the 250 entries in order' unless is_deeply_quiet(\@urls, $wanted_urls->(250));
        diag(join("\n", @bad)) if @bad;
        ok(!@bad, '#238-X4: cold favourite playlist of 250 - pages of trackBatchSize (0+100 100+100 200+100), 250 items in order');
    }

    Plugins::SpotOn::API::SpClient::reset_calls();
    main::reset_timers();
}

# 92-13 (GH #238): play/add stops at the queue limit (cells #238-P1..P11)
# An ADD or INSERT request for a playlist or for Liked Songs fetches at most the server pref maxPlaylistLength
# entries (92-08 WR-03, user decision 2026-11-26: PLAY is never capped, so touch-to-play on a track beyond the
# limit keeps its entry); a browse is never capped and a truncated list never enters the play-all cache.
{
    my $client = MockClient->new('player-cap238');
    my $prefsrv = Slim::Utils::Prefs::preferences('server');
    Slim::Utils::Prefs::preferences('plugin.spoton')->set('activeAccount', 'cap238-account');
    my $setlimit = sub { $prefsrv->set('maxPlaylistLength', $_[0]); $prefsrv->set('itemsPerPage', $_[1] // 50) };

    # symbol-table guard: the file runs to its end while _playAddCap does not exist yet (RED)
    my $cap = sub { defined(&Plugins::SpotOn::Plugin::_playAddCap) ? Plugins::SpotOn::Plugin::_playAddCap($_[0]) : '<no _playAddCap>' };

    # --- the rule (P1..P5)
    $setlimit->(150, 50);
    my $ctl = sub { return { isControl => 1, params => { _method => $_[0], %{ $_[1] || {} } } } };
    is($cap->($ctl->('add')),    150, '#238-P1: a control ADD command (no index, no quantity) is capped at maxPlaylistLength');
    is($cap->($ctl->('insert')), 150, '#238-P1: a control INSERT command is capped at maxPlaylistLength');
    is($cap->($ctl->('play')),  undef, '#238-P1: a control PLAY command is NOT capped (WR-03)');
    is($cap->($ctl->('load')),  undef, '#238-P1: a control LOAD command is NOT capped (WR-03)');
    is($cap->($ctl->('play', { touchToPlay => 1 })), undef, '#238-P1: touch-to-play is NOT capped (WR-03)');
    is($cap->({ isControl => 1 }), undef, '#238-P1: a control request without a method is NOT capped (unknown = full list, as before 92-13)');
    is($cap->({ isControl => 1, index => 0, quantity => 25000 }), undef, '#238-P2: a control browse with quantity 25000 is not capped');
    is($cap->({ isControl => 1, index => 0, quantity => 200 }), undef, '#238-P2: a control browse with quantity 200 is not capped');
    is($cap->({ isWeb => 1, index => 0, quantity => 150 }), undef, '#238-P3: web play/addall (quantity = limit) cannot be told from a play, so it is NOT capped (WR-03)');
    is($cap->({ isWeb => 1, index => 0, quantity => 50 }), undef, '#238-P3: a web page (quantity 50) is not capped');
    $setlimit->(150, 150);
    is($cap->({ isWeb => 1, index => 0, quantity => 150 }), undef, '#238-P4: itemsPerPage equal to maxPlaylistLength is ambiguous, not capped');
    for my $none (0, undef, '', 'abc') {
        $setlimit->($none, 50);
        is($cap->($ctl->('add')), undef, '#238-P5: maxPlaylistLength ' . (defined $none ? "'$none'" : 'undef') . ' means no cap');
    }

    # --- the feeds (P6..P11)
    my $mk = sub {
        my ($n, $prefix) = @_;
        return [ map { { track => { id => sprintf('CT%03d', $_), name => "$prefix $_", uri => sprintf('spotify:track:CT%03d', $_),
                                    artists => [ { id => 'CA1', name => 'Cap Artist' } ],
                                    album   => { id => 'CAL1', name => 'Cap Album', images => [] },
                                    duration_ms => 1000 } } } 1 .. $n ];
    };
    my $slice_for = sub {
        my ($all, $params) = @_;
        my $from = $params->{offset};
        my $to   = $from + $params->{limit} - 1;
        $to = $#$all if $to > $#$all;
        return { items => ($from <= $to ? [ @{$all}[$from .. $to] ] : []), total => scalar(@$all) };
    };
    my $playlist = $mk->(250, 'Cap Track');
    my $liked    = $mk->(250, 'Liked Track');
    my $reqs = sub { join(' ', map { $_->[2]{offset} . '+' . $_->[2]{limit} } @Plugins::SpotOn::API::SpClient::playlist_items_calls) };
    my $reqs_saved = sub { join(' ', map { $_->[1]{offset} . '+' . $_->[1]{limit} } @Plugins::SpotOn::API::SpClient::saved_tracks_calls) };
    my $names = sub { [ map { ($_->{name} // '') =~ /^(?:Cap|Liked) Track (\d+) - / ? $1 + 0 : -1 } @{ $_[0] || [] } ] };
    my $in_order = sub { my ($got, $n) = @_; return @$got == $n && !grep { $got->[$_ - 1] != $_ } 1 .. $n };

    # run: one feed call; returns ($reply, $fired_before_pump, $requests_string)
    my $run = sub {
        my ($kind, $args, $id) = @_;
        Plugins::SpotOn::API::SpClient::reset_calls();
        main::reset_timers();
        $Plugins::SpotOn::API::SpClient::playlist_items_hook = sub { my ($p, $cb) = @_; $cb->($slice_for->($playlist, $p)) };
        $Plugins::SpotOn::API::SpClient::saved_tracks_hook   = sub { my ($p, $cb) = @_; $cb->($slice_for->($liked, $p)) };
        my ($res, $fired) = (undef, 0);
        my $cb = sub { $res = shift; $fired++ };
        if ($kind eq 'playlist') {
            Plugins::SpotOn::Plugin::_playlistFeed($client, $cb, $args, { playlistId => $id });
        } else {
            Plugins::SpotOn::Plugin::_savedTracksFeed($client, $cb, $args);
        }
        my $before = $fired;
        main::run_timers();
        return ($res, $before, $kind eq 'playlist' ? $reqs->() : $reqs_saved->());
    };

    # P6 / P7: one playlist, play command then browse
    $setlimit->(150, 50);
    my ($r, $before, $rq) = $run->('playlist', $ctl->('add'), 'pcap238a');
    is($rq, '0+100 100+50', '#238-P6: the add command asks 0+100 and 100+50 (limit 150)');
    is($before, 0, '#238-P6: the callback has not fired before the pump');
    ok($in_order->($names->($r && $r->{items}), 150), '#238-P6: the add command delivers the first 150 tracks in order');
    ($r, $before, $rq) = $run->('playlist', { isControl => 1, index => 0, quantity => 200 }, 'pcap238a');
    is($r && $r->{total}, 250, '#238-P7: the browse 0/200 right after reports total 250');
    is(scalar @{ ($r && $r->{items}) || [] }, 200, '#238-P7: the browse 0/200 right after holds 200 items (the truncated list is not cached)');

    # P8: a quantity-25000 browse is not capped; a complete list is cached
    ($r, $before, $rq) = $run->('playlist', { isControl => 1, index => 0, quantity => 25000 }, 'pcap238b');
    is($rq, '0+100 100+100 200+100', '#238-P8: a quantity-25000 browse asks 0+100 100+100 200+100');
    is(scalar @{ ($r && $r->{items}) || [] }, 250, '#238-P8: ... and delivers 250 items');
    ($r, $before, $rq) = $run->('playlist', { isControl => 1, index => 240, quantity => 20 }, 'pcap238b');
    ok($r && @{ $r->{items} } == 10 && $r->{total} == 250 && $rq eq '',
        '#238-P8: the slice 240/20 after it has 10 items, total 250 and sends no request (got ' . scalar(@{ ($r && $r->{items}) || [] }) . ' items, requests "' . $rq . '")');

    # P9: the limit equals the list: nothing is cut, so the list is cached
    $setlimit->(250, 50);
    ($r, $before, $rq) = $run->('playlist', $ctl->('add'), 'pcap238c');
    is(scalar @{ ($r && $r->{items}) || [] }, 250, '#238-P9: limit 250 on a 250-entry list: the add command delivers 250 items');
    ($r, $before, $rq) = $run->('playlist', { isControl => 1, index => 240, quantity => 20 }, 'pcap238c');
    ok($r && @{ $r->{items} } == 10 && $r->{total} == 250 && $rq eq '',
        '#238-P9: the slice 240/20 after it is served from the cache with total 250');

    # P10: no limit
    $setlimit->(0, 50);
    ($r, $before, $rq) = $run->('playlist', $ctl->('add'), 'pcap238d');
    is($rq, '0+100 100+100 200+100', '#238-P10: limit 0: the add command asks 0+100 100+100 200+100');
    is(scalar @{ ($r && $r->{items}) || [] }, 250, '#238-P10: limit 0: the add command delivers 250 items');

    # P11: Liked Songs
    $setlimit->(150, 50);
    ($r, $before, $rq) = $run->('saved', $ctl->('add'));
    ok($rq eq '0+100 100+50' && $in_order->($names->($r && $r->{items}), 150),
        '#238-P11: Liked Songs add command asks 0+100 and 100+50 and delivers 150 tracks in order (requests "' . $rq . '")');
    ($r, $before, $rq) = $run->('saved', { isControl => 1, index => 0, quantity => 200 });
    is($r && $r->{total}, 250, '#238-P11: the Liked Songs browse 0/200 right after reports total 250');

    # P12 (92-08 WR-03): a PLAY of a list beyond the limit fetches the whole list again, so touch-to-play on
    # track 200 (index beyond the limit 150) still finds its entry; the complete list is cached
    $setlimit->(150, 50);
    for my $m ([ 'play', {} ], [ 'play', { touchToPlay => 1 } ], [ 'load', {} ]) {
        my $id = 'pcap238p' . $m->[0] . ($m->[1]{touchToPlay} ? 't' : '');
        ($r, $before, $rq) = $run->('playlist', $ctl->(@$m), $id);
        is($rq, '0+100 100+100 200+100', '#238-P12: the ' . $m->[0] . ($m->[1]{touchToPlay} ? ' (touch-to-play)' : '') . ' command asks the whole list 0+100 100+100 200+100');
        ok($in_order->($names->($r && $r->{items}), 250), '#238-P12: ... and delivers all 250 tracks in order, so track 200 exists');
        ($r, $before, $rq) = $run->('playlist', { isControl => 1, index => 240, quantity => 20 }, $id);
        ok($r && @{ $r->{items} } == 10 && $r->{total} == 250 && $rq eq '',
            '#238-P12: the complete play list is cached (slice 240/20 sends no request)');
    }
    ($r, $before, $rq) = $run->('saved', $ctl->('play', { touchToPlay => 1 }));
    ok($rq eq '0+100 100+100 200+100' && $in_order->($names->($r && $r->{items}), 250),
        '#238-P12: Liked Songs touch-to-play asks the whole list and delivers 250 tracks in order (requests "' . $rq . '")');

    # P13 (96-09 CAND-02, GH #238): the playlist play-all fetch pages by SpClient->trackBatchSize like the Liked
    # Songs twin, so one page is one extended-metadata batch. Only this block overrides the stub (100 elsewhere);
    # the playlist id is used nowhere else, so the play-all cache cannot answer.
    {
        no warnings qw(redefine once);    # 96-09 IN-05: the glob is mentioned once, the stub defines the sub
        local *Plugins::SpotOn::API::SpClient::trackBatchSize = sub { 120 };
        $setlimit->(150, 50);
        ($r, $before, $rq) = $run->('playlist', $ctl->('play'), 'pcap238p13');
        is($rq, '0+120 120+120 240+120', '#238-P13: a playlist PLAY asks pages of trackBatchSize (120): 0+120 120+120 240+120 (requests "' . $rq . '")');
        ok($in_order->($names->($r && $r->{items}), 250), '#238-P13: ... and delivers all 250 tracks in order (uncapped play)');
    }

    # --- 92-14 (GH #238): the cap in the request shape LMS really sends (cells #238-R1..R6)
    # What Slim/Control/XMLBrowser.pm (LMS 8.0 to 9.1.1) hands to the feeds of a `spoton` request:
    #   root feed (handleFeed):  sub cliQuery        params => the request's params copy, isControl => 1;
    #                                                a levelled item id adds index => <first index>, quantity => 1
    #   every deeper feed:       sub _cliQuery_done  params => <root reply>->{query}, isControl => 1;
    #                                                an item query adds index and quantity at the last level,
    #                                                an intermediate level gets index => <next index>, quantity => 1,
    #                                                the last level of a playlist command gets neither
    # The P cells above call the feeds with the ROOT shape (params = request params). That is what the radio
    # root does (_radioFeed), not what a `spoton playlist add item_id:...` does: its playlist feed is a deeper feed.
    {
        my $ITEM = '1.0_Haruki%20Murakami%20Vinyl%20Collection.4.0';   # the item id of the rig command (92-12 step 5(d))
        my $root_reply = sub {
            my ($args) = @_;
            my $out;
            Plugins::SpotOn::Plugin::handleFeed($client, sub { $out = shift }, $args);
            return $out || {};
        };
        my $ctl_root   = sub { my ($params) = @_; return $root_reply->({ params => $params, isControl => 1, index => 1, quantity => 1 }) };
        my $pl_cmd     = sub { my ($method, %more) = @_; return { _method => $method, item_id => $ITEM, %more } };
        my $last_level = sub { my ($root) = @_; return { params => $root->{query}, isControl => 1 } };
        my $touch      = { _index => 0, _quantity => 200, item_id => '1.0_x.4.0', touchToPlay => '1.0_x.4.0.7', _method => 'play', playIndex => 7 };

        my @verdicts;
        my $orig_trunc = \&Plugins::SpotOn::Plugin::_playAllTruncated;
        no warnings 'redefine';
        local *Plugins::SpotOn::Plugin::_playAllTruncated = sub { my $v = $orig_trunc->(@_); push @verdicts, [ @_[0 .. 3], $v ]; return $v };
        use warnings 'redefine';
        my $cuts = sub { join(' ', map { "$_->[3]:$_->[1]/$_->[2]" } grep { $_->[4] } @verdicts) };

        # R1: the root reply relays an add-type method
        $setlimit->(150, 50);
        for my $m (qw(add addall insert)) {
            my $root = $ctl_root->($pl_cmd->($m));
            is_deeply($root->{query}, { _method => $m }, "#238-R1: the root reply of a control $m command relays the method to the deeper feeds");
        }

        # R2: nothing else is relayed
        for my $case (
            [ 'a play command',                      { params => $pl_cmd->('play'),    isControl => 1, index => 1, quantity => 1 } ],
            [ 'a load command',                      { params => $pl_cmd->('load'),    isControl => 1, index => 1, quantity => 1 } ],
            [ 'a playall command',                   { params => $pl_cmd->('playall'), isControl => 1, index => 1, quantity => 1 } ],
            [ 'touch-to-play',                       { params => $touch, isControl => 1, index => 1, quantity => 1 } ],
            [ 'an add that carries touchToPlay',     { params => $pl_cmd->('add', touchToPlay => "$ITEM.7"), isControl => 1, index => 1, quantity => 1 } ],
            [ 'an add that carries playIndex',       { params => $pl_cmd->('add', playIndex => 7), isControl => 1, index => 1, quantity => 1 } ],
            [ 'an item query with a stray _method',  { params => { _index => 0, _quantity => 200, item_id => $ITEM, _method => 'add' }, isControl => 1, index => 1, quantity => 1 } ],
            [ 'a root browse',                       { params => { _index => 0, _quantity => 200, menu => 'spoton' }, isControl => 1, index => 0, quantity => 210 } ],
            [ 'a control request without params',    { isControl => 1 } ],
            [ 'the web path, even with _method add', { isWeb => 1, wantMetadata => 1, wantIndex => 1, params => { _method => 'add', action => 'addall' } } ],
            [ 'a request without any flag',          { params => $pl_cmd->('add') } ],
        ) {
            my $root = $root_reply->($case->[1]);
            ok(ref $root->{items} eq 'ARRAY' && !exists $root->{query}, "#238-R2: a root reply arrives and carries no relay for $case->[0]");
        }

        # R3: the rig command end to end: the root reply, then the last-level call as XMLBrowser makes it
        @verdicts = ();
        my $root = $ctl_root->($pl_cmd->('add'));
        ($r, $before, $rq) = $run->('playlist', $last_level->($root), 'pcap238r3');
        is($rq, '0+100 100+50', '#238-R3: `spoton playlist add item_id:...` asks 0+100 and 100+50 (limit 150)');
        ok($in_order->($names->($r && $r->{items}), 150), '#238-R3: ... and delivers the first 150 tracks in order');
        is($cuts->(), 'playlist:150/250', '#238-R3: ... and reports exactly one cut, 150 of 250 (the queue-limit INFO line)');
        ($r, $before, $rq) = $run->('playlist', { params => undef, isControl => 1, index => 0, quantity => 200 }, 'pcap238r3');
        ok($r && $r->{total} == 250 && @{ $r->{items} } == 200, '#238-R3: the browse 0/200 right after reports total 250 and holds 200 items');

        # R4: Liked Songs through the same relay
        @verdicts = ();
        ($r, $before, $rq) = $run->('saved', $last_level->($ctl_root->($pl_cmd->('insert', item_id => '3.0'))));
        ok($rq eq '0+100 100+50' && $in_order->($names->($r && $r->{items}), 150),
            '#238-R4: an insert of Liked Songs asks 0+100 and 100+50 and delivers 150 tracks in order (requests "' . $rq . '")');
        is($cuts->(), 'liked songs:150/250', '#238-R4: ... and reports exactly one cut, 150 of 250');

        # R5: a play in the same shape is never capped (WR-03)
        @verdicts = ();
        for my $m (qw(play load playall)) {
            ($r, $before, $rq) = $run->('playlist', $last_level->($ctl_root->($pl_cmd->($m))), "pcap238r5$m");
            ok($rq eq '0+100 100+100 200+100' && $in_order->($names->($r && $r->{items}), 250),
                "#238-R5: `spoton playlist $m item_id:...` asks the whole list and delivers 250 tracks (requests \"$rq\")");
        }
        ($r, $before, $rq) = $run->('playlist', $last_level->($root_reply->({ params => $touch, isControl => 1, index => 1, quantity => 1 })), 'pcap238r5t');
        ok($rq eq '0+100 100+100 200+100' && $in_order->($names->($r && $r->{items}), 250),
            '#238-R5: touch-to-play asks the whole list and delivers 250 tracks (requests "' . $rq . '")');
        is($cuts->(), '', '#238-R5: ... and no play reports a cut');

        # R6: the relay is a fresh hash per request and holds the method only
        my $a1 = $ctl_root->($pl_cmd->('add', menu => 'spoton', useContextMenu => 1));
        my $a2 = $ctl_root->($pl_cmd->('add'));
        ok(ref $a1->{query} eq 'HASH' && ref $a2->{query} eq 'HASH' && $a1->{query} != $a2->{query} && join(',', sort keys %{ $a1->{query} }) eq '_method',
            '#238-R6: the relay is a fresh hash per request with the single key _method');

        # --- W cells (92-14 CR-01 / WR-01 / WR-02): the REGISTERED roots of the Material Skin home rows.
        # HomeExtraBase wraps the root feed in a 60 s memo keyed tag_client_index_quantity, without the method:
        # every request below one top-level entry (add, play, touch-to-play, browse) shares a slot. The relay
        # must therefore be derived per request in the wrapper and never be memoized, and it must come from the
        # row's root args, so that the Playlists and Made For You rows (roots that never relay) relay an add too.
        {
            package Plugins::MaterialSkin::HomeExtraBase;
            our @registered;
            sub initPlugin { my ($class, %args) = @_; push @registered, { %args }; 1 }
        }
        $INC{'Plugins/MaterialSkin/HomeExtraBase.pm'} = 1;
        my $fake_root = sub {
            my ($tag) = @_;
            return sub {
                my ($cl, $cb, $args) = @_;
                $cb->({ items => [ { name => "$tag list", type => 'playlist', url => sub { $_[1]->({ items => [] }) } } ], total => 1 });
            };
        };
        {
            no warnings qw(redefine once);
            local *Plugins::SpotOn::Plugin::_userPlaylistsFeed  = $fake_root->('Playlists');
            local *Plugins::SpotOn::Plugin::_madeForYouFeed     = $fake_root->('MadeForYou');
            local *Plugins::SpotOn::Plugin::_recentlyPlayedFeed = $fake_root->('RecentlyPlayed');
            local *Plugins::SpotOn::Plugin::_topTracksFeed      = $fake_root->('TopTracks');
            require Plugins::SpotOn::HomeExtras;
        }
        my %row;
        for my $reg (@Plugins::MaterialSkin::HomeExtraBase::registered) {
            (my $tag = $reg->{tag}) =~ s/^SpotOnExtras//;
            $row{$tag} = $reg->{feed};
        }
        is_deeply([ sort keys %row ], [ sort qw(MainMenu Playlists MadeForYou RecentlyPlayed TopTracks) ],
            '#238-W0: the five home rows registered a wrapped root feed');

        my $wclient = MockClient->new('player-w238');
        my $wrow = sub {
            my ($tag, $args) = @_;
            my $out;
            $row{$tag}->($wclient, sub { $out = shift }, $args);
            return $out || {};
        };
        my $w_add    = sub { return { params => $pl_cmd->('add'),  isControl => 1, index => 1, quantity => 1 } };
        my $w_play   = sub { return { params => $pl_cmd->('play'), isControl => 1, index => 1, quantity => 1 } };
        my $w_touch  = sub { return { params => $touch,            isControl => 1, index => 1, quantity => 1 } };
        my $w_browse = sub { return { params => { _index => 0, _quantity => 200, item_id => $ITEM, menu => 1 }, isControl => 1, index => 1, quantity => 1 } };
        my $fresh    = sub { Plugins::SpotOn::HomeExtraBase::clearFeedCache() };
        my $relayed  = sub { my ($rep) = @_; return ref $rep->{items} eq 'ARRAY' && ref $rep->{query} eq 'HASH' && join(',', %{ $rep->{query} }) eq '_method,add' };
        my $plain    = sub { my ($rep) = @_; return ref $rep->{items} eq 'ARRAY' && !exists $rep->{query} };

        # W1..W3 (CR-01 scenarios 1-3): an add leaves nothing behind for a play, a touch-to-play or a browse
        for my $later ([ 'play', $w_play ], [ 'touch-to-play', $w_touch ], [ 'browse', $w_browse ]) {
            $fresh->();
            ok($relayed->($wrow->('MainMenu', $w_add->())), "#238-W1: the home row root relays an add (before the $later->[0])");
            ok($plain->($wrow->('MainMenu', $later->[1]->())), "#238-W1: a $later->[0] right after an add (memo window) gets no relay, so it is never capped");
        }

        # W4 (CR-01 scenario 4): a play or browse that filled the memo slot first must not take the add's relay away
        for my $first ([ 'play', $w_play ], [ 'browse', $w_browse ], [ 'touch-to-play', $w_touch ]) {
            $fresh->();
            ok($plain->($wrow->('MainMenu', $first->[1]->())), "#238-W4: the $first->[0] fills the memo slot without a relay");
            ok($relayed->($wrow->('MainMenu', $w_add->())), "#238-W4: an add right after the $first->[0] (memo hit) is relayed");
        }

        # W5: repeated adds on a memo hit: a fresh relay hash each time, items intact
        $fresh->();
        my $h1 = $wrow->('MainMenu', $w_add->());
        my $h2 = $wrow->('MainMenu', $w_add->());
        ok($relayed->($h1) && $relayed->($h2) && $h1->{query} != $h2->{query} && $h1->{items} != $h2->{items},
            '#238-W5: a second add on a memo hit is relayed with its own hash and its own items');

        # W6 (WR-01): every other home row relays an add too, on a miss and on a hit, and never a play or a browse
        for my $tag (qw(Playlists MadeForYou RecentlyPlayed TopTracks)) {
            $fresh->();
            ok($relayed->($wrow->($tag, $w_add->())),  "#238-W6: the $tag row relays an add (miss)");
            ok($relayed->($wrow->($tag, $w_add->())),  "#238-W6: the $tag row relays an add (memo hit)");
            ok($plain->($wrow->($tag, $w_play->())),   "#238-W6: the $tag row relays no play right after an add");
            ok($plain->($wrow->($tag, $w_browse->())), "#238-W6: the $tag row relays no browse right after an add");
            ok($plain->($wrow->($tag, { params => { menu => 'spoton' }, isControl => 1, index => 0, quantity => 210 })),
                "#238-W6: the $tag row relays nothing on a root browse (item query)");
        }

        # W7: the relay of a Playlists-row add reaches the playlist cap (XMLBrowser hands the root's `query` on as params)
        $setlimit->(150, 50);
        $fresh->();
        @verdicts = ();
        ($r, $before, $rq) = $run->('playlist', $last_level->($wrow->('Playlists', $w_add->())), 'pcap238w7');
        is($rq, '0+100 100+50', '#238-W7: `SpotOnExtrasPlaylists playlist add item_id:...` asks 0+100 and 100+50 (limit 150)');
        is($cuts->(), 'playlist:150/250', '#238-W7: ... and reports exactly one cut, 150 of 250');
        @verdicts = ();
        $fresh->();
        $wrow->('MainMenu', $w_add->());
        ($r, $before, $rq) = $run->('playlist', $last_level->($wrow->('MainMenu', $w_play->())), 'pcap238w7b');
        is($rq, '0+100 100+100 200+100', '#238-W7: a play right after an add on the main menu row still asks the whole list');
        is($cuts->(), '', '#238-W7: ... and reports no cut');

        delete $INC{'Plugins/SpotOn/HomeExtras.pm'};   # the file-scoped refresh() hook of Plugin.pm keys on it
    }

    $prefsrv->set('maxPlaylistLength', undef);
    $prefsrv->set('itemsPerPage', undef);
    Plugins::SpotOn::API::SpClient::reset_calls();
    main::reset_timers();
}

Plugins::SpotOn::API::Client::reset_queue_calls();

# --- 89-12: Like and Add-to-playlist send no Material notification -------------
# Their text reaches Material as the menu reply: a single text item on an entry
# with nextWindow, which Material turns into its toast (6.4.9, browse-functions.js
# 270-281, browseHandleNextWindow; confirmed by the user on 2026-11-19). A
# notification on top would show the same text twice, so the two paths keep
# their plain showBriefly and stay off Plugins::SpotOn::PlayerMessage.
{
    package Client12;
    sub new { return bless { brief => [] }, $_[0] }
    sub id  { return 'aa:bb:cc:dd:ee:14' }
    sub showBriefly { my ($s, @a) = @_; push @{ $s->{brief} }, [@a]; return }
}
{
    my (@notes, @reply);
    no warnings qw(redefine once);
    local *Slim::Utils::PluginManager::isEnabled   = sub { return ($_[1] // '') eq 'Plugins::MaterialSkin::Plugin' ? { version => '6.4.9' } : undef };
    local *Slim::Control::Request::notifyFromArray = sub { push @notes, [@_]; return };
    local *Plugins::SpotOn::API::SpClient::saveTracks    = sub { my ($class, $acct, $uris, $cb) = @_; $cb->({}, undef); return };
    local *Plugins::SpotOn::API::SpClient::addToPlaylist = sub { my ($class, $acct, $pl, $uris, $cb) = @_; $cb->({}, undef); return };
    # the added-to-playlist string is a format with one %s; the stub's bare key would make sprintf warn
    local *Plugins::SpotOn::Plugin::cstring = sub { return $_[1] eq 'PLUGIN_SPOTON_ADDED_TO_PLAYLIST' ? 'Added to %s' : $_[1] };

    my $c = Client12->new;
    Plugins::SpotOn::Plugin::_doLibraryAction($c, sub { push @reply, $_[0] },
        { trackUri => 'spotify:track:4uLU6hMCjMI75M1A2tKUQC', accountId => 'acct12', cacheKey => 'spoton_like_8912' },
        'saveTracks', 'PLUGIN_SPOTON_LIKED');
    is(scalar @notes, 0, 'like_sends_no_material_notification: the menu reply is the Material toast, a notification would double it');
    is_deeply([ scalar @{ $c->{brief} }, $c->{brief}[0] ? $c->{brief}[0][0] : undef ],
        [ 1, { jive => { type => 'popupplay', text => [ 'PLUGIN_SPOTON_LIKED' ] } } ],
        'like_keeps_the_popup: one showBriefly with the jive popup for the players');
    is_deeply($reply[0], { items => [ { name => 'PLUGIN_SPOTON_LIKED', nextWindow => 'grandparent' } ] },
        'like_menu_reply: one text item with nextWindow grandparent');

    @notes = (); @reply = (); $c = Client12->new;
    Plugins::SpotOn::Plugin::_doAddToPlaylist($c, sub { push @reply, $_[0] }, {},
        { playlistId => 'pl12', playlistName => 'Mix', spotifyUri => 'spotify:track:4uLU6hMCjMI75M1A2tKUQC', accountId => 'acct12' });
    is(scalar @notes, 0, 'playlist_sends_no_material_notification: the menu reply is the Material toast, a notification would double it');
    is_deeply([ scalar @{ $c->{brief} }, $c->{brief}[0] ? $c->{brief}[0][0] : undef ],
        [ 1, { jive => { type => 'popupplay', text => [ 'Added to Mix' ] } } ],
        'playlist_keeps_the_popup: one showBriefly with the jive popup for the players');
    is_deeply($reply[0], { items => [ { name => 'Added to Mix', nextWindow => 'grandparent' } ] },
        'playlist_menu_reply: one text item with nextWindow grandparent');
}

# ============================================================
# GH #82: Spotify radio entries -- lazy menu entries (no request while a menu is
# built), song + artist radio for tracks, artist radio on the artist page, the
# entries' own actions on the spotonradio command, and the radio feed.
# ============================================================

# A request with the methods and status codes of Slim::Control::Request that
# the CLI handlers use (isNotQuery = !_isQuery || no __matchingRequest).
{
    package RadioTestRequest;
    sub new {
        my ($class, $cmd, $params, $client) = @_;
        return bless { _request => [@$cmd], _params => { %{ $params || {} } }, _isQuery => 1, _status => 0, _client => $client }, $class;
    }
    sub __matchingRequest {
        my ($self, $names) = @_;
        my $i = 0;
        for my $n (@$names) {
            my $req = $self->{_request}[$i++];
            return 0 if !$req || !grep { $_ eq $req } @$n;
        }
        return 1;
    }
    sub isNotQuery           { return !$_[0]{_isQuery} || !$_[0]->__matchingRequest($_[1]) }
    sub isQuery              { return $_[0]{_isQuery} && $_[0]->__matchingRequest($_[1]) }
    sub getRequest           { return $_[0]{_request}[$_[1]] }
    sub getRequestCount      { return scalar @{ $_[0]{_request} } }
    sub getParam             { return $_[0]{_params}{$_[1]} }
    sub getParamsCopy        { return { %{ $_[0]{_params} } } }
    sub addParam             { $_[0]{_params}{$_[1]} = $_[2]; return }
    sub client               { return $_[0]{_client} }
    sub setStatusBadDispatch { $_[0]{_status} = 101 }
    sub isStatusBadDispatch  { return $_[0]{_status} == 101 }
    sub setStatusBadParams   { $_[0]{_status} = 102 }
    sub isStatusBadParams    { return $_[0]{_status} == 102 }
    sub isStatusError        { return $_[0]{_status} > 100 }
}

# XMLBrowser stand-in: the Slim::Control::XMLBrowser stub in $stub_dir records
# what the CLI hands to cliQuery in @calls.
require Slim::Control::XMLBrowser;

{
    my $SPS    = 'Plugins::SpotOn::API::SpClient';
    my $client = MockClient->new('player-radio');
    my $T      = 'T' x 22;
    my $A      = 'A' x 22;
    my $AL     = 'L' x 22;
    my $isRadio = sub { ref $_[0]{url} && $_[0]{url} == \&Plugins::SpotOn::Plugin::_radioFeed };
    Slim::Utils::Prefs::preferences('plugin.spoton')->set('activeAccount', 'test-account-id');
    $SPS->reset_calls();

    # trackInfoMenu (Material/jive More menu of every SpotOn track: Now Playing and, via spotoninfo, Browse)
    Slim::Utils::Cache->new()->set('spoton_meta_' . md5_hex("spoton://track:$T"), {
        _spoton_fmt => 2, title => 'Radio Song', artist => 'Radio Artist', artistId => $A, albumId => $AL,
    });
    my $menu  = Plugins::SpotOn::Plugin::trackInfoMenu($client, "spoton://track:$T", {}, {});
    my %radio = map { $_->{name} => $_ } grep { $isRadio->($_) } @$menu;
    # the whole menu, in order: CTX-04's fixture ids are too short for a radio,
    # so only this count catches a radio pair added twice or in the wrong place
    is_deeply([ map { $_->{name} } grep { ($_->{type} // '') ne 'text' } @$menu ],
        [ qw(PLUGIN_SPOTON_ARTIST_VIEW PLUGIN_SPOTON_ALBUM_VIEW PLUGIN_SPOTON_SONG_RADIO PLUGIN_SPOTON_ARTIST_RADIO PLUGIN_SPOTON_MANAGE_LIKE PLUGIN_SPOTON_ADD_TO_PLAYLIST) ],
        'RADIO-01: a track\'s More menu, in order: artist, album, song radio, artist radio, like, add to playlist');
    is(scalar @$menu, 7, 'RADIO-01: the format line + 6 entries for a track with Spotify ids');
    is_deeply([ sort keys %radio ], [ 'PLUGIN_SPOTON_ARTIST_RADIO', 'PLUGIN_SPOTON_SONG_RADIO' ], 'RADIO-01: a track\'s More menu offers song radio and artist radio');
    is($radio{PLUGIN_SPOTON_SONG_RADIO}{passthrough}[0]{seed}, "spotify:track:$T", 'RADIO-01: song radio is seeded with the track');
    is($radio{PLUGIN_SPOTON_ARTIST_RADIO}{passthrough}[0]{seed}, "spotify:artist:$A", 'RADIO-01: artist radio is seeded with the first artist');
    is($radio{PLUGIN_SPOTON_SONG_RADIO}{type}, 'playlist', 'RADIO-01: type playlist (Play / Add / Play next actions)');
    is(scalar(@Plugins::SpotOn::API::SpClient::radio_calls), 0, 'RADIO-01: building the menu sends no radio request');

    my $short = Plugins::SpotOn::Plugin::trackInfoMenu($client, 'spoton://track:ABC123', {}, {});
    ok(!(grep { $isRadio->($_) } @{ $short || [] }), 'RADIO-02: no radio entry for an id that is not a Spotify id');

    # default-skin drill-down of browse tracks and album tracks
    my $spTrack = {
        id => $T, name => 'Radio Song', uri => "spotify:track:$T", duration_ms => 1000, track_number => 1,
        artists => [ { id => $A, name => 'Radio Artist' } ], album => { id => $AL, name => 'Radio Album', images => [] },
    };
    my $item = Plugins::SpotOn::Plugin::_trackItem($client, $spTrack);
    is_deeply([ map { $_->{name} } grep { $isRadio->($_) } @{ $item->{items} || [] } ],
        [ 'PLUGIN_SPOTON_SONG_RADIO', 'PLUGIN_SPOTON_ARTIST_RADIO' ], 'RADIO-03: _trackItem drill-down carries song radio, then artist radio');
    my $albumTrack = Plugins::SpotOn::Plugin::_albumTrackItem($client, $spTrack, [], 'Radio Artist', 'Radio Album');
    is_deeply([ map { $_->{name} } grep { $isRadio->($_) } @{ $albumTrack->{items} || [] } ],
        [ 'PLUGIN_SPOTON_SONG_RADIO', 'PLUGIN_SPOTON_ARTIST_RADIO' ], 'RADIO-03: _albumTrackItem drill-down carries song radio, then artist radio');
    my $seeds = sub { [ map { $_->{passthrough}[0]{seed} } grep { $isRadio->($_) } @{ $_[0]{items} || [] } ] };
    my %noId = (%$spTrack); delete $noId{id};
    is_deeply($seeds->(Plugins::SpotOn::Plugin::_trackItem($client, \%noId)), [ "spotify:track:$T", "spotify:artist:$A" ],
        'RADIO-03: a track item with a uri and no id (Up Next) still gets its song radio, seeded from the uri');
    my %episode = (%$spTrack, uri => "spotify:episode:$T");
    is_deeply($seeds->(Plugins::SpotOn::Plugin::_trackItem($client, \%episode)), [ "spotify:artist:$A" ],
        'RADIO-03: an episode gets no song radio, even with an id');

    # artist page: SpotOn's own page, so the label has no "SpotOn:" prefix
    my $artistFeed;
    Plugins::SpotOn::Plugin::_artistFeed($client, sub { $artistFeed = shift }, {}, { artistId => $A });
    is($artistFeed->{items}[0]{name}, 'PLUGIN_SPOTON_ARTIST_PAGE_RADIO', 'RADIO-04: the artist page starts with the artist radio, unprefixed label');
    is($artistFeed->{items}[1]{name}, 'PLUGIN_SPOTON_ALBUMS', 'RADIO-04: then the discography sections');
    is($artistFeed->{items}[0]{passthrough}[0]{seed}, "spotify:artist:$A", 'RADIO-04: seeded with the artist');
    Plugins::SpotOn::Plugin::_artistFeed($client, sub { $artistFeed = shift }, {}, { artistId => 'bad' });
    is($artistFeed->{items}[0]{name}, 'PLUGIN_SPOTON_ALBUMS', 'RADIO-04: no radio entry for an invalid artist id');
    ok(!(grep { $isRadio->($_) && $_->{name} eq 'PLUGIN_SPOTON_ARTIST_PAGE_RADIO' } @$menu, @{ $item->{items} || [] }),
        'RADIO-04: the More menus keep the prefixed label');

    # the entries jive and Material show carry their own actions: spotonradio with the seed, nothing else
    my $want = sub {
        my ($seed) = @_;
        return {
            items  => { command => ['spotonradio', 'items'],             fixedParams => { seed => $seed } },
            play   => { command => ['spotonradio', 'playlist', 'play'],   fixedParams => { seed => $seed } },
            add    => { command => ['spotonradio', 'playlist', 'add'],    fixedParams => { seed => $seed } },
            insert => { command => ['spotonradio', 'playlist', 'insert'], fixedParams => { seed => $seed } },
        };
    };
    my @entries = (
        [ 'trackInfoMenu song radio',   $radio{PLUGIN_SPOTON_SONG_RADIO} ],
        [ 'trackInfoMenu artist radio', $radio{PLUGIN_SPOTON_ARTIST_RADIO} ],
        [ 'artist page', do { my $f; Plugins::SpotOn::Plugin::_artistFeed($client, sub { $f = shift }, {}, { artistId => $A }); $f->{items}[0] } ],
    );
    is(scalar @entries, 3, 'RADIO-05: three radio entries with actions to check');
    for my $e (@entries) {
        is_deeply($e->[1]{itemActions}, $want->($e->[1]{passthrough}[0]{seed}), "RADIO-05: $e->[0]: open/play/add/insert on spotonradio with its seed, no item_id");
    }
    isnt($entries[1][1]{itemActions}{play}{fixedParams}, $entries[2][1]{itemActions}{play}{fixedParams},
        'RADIO-05: each entry gets its own action hashes (XMLBrowser writes menu => 1 into them)');

    # the Default-skin drill-down of every track has none: a client that walks
    # it opens and plays these through the CODE url, and the actions would be
    # built for every track of every list
    my @bare = (
        (map { [ "_trackItem $_->{name}", $_ ] } grep { $isRadio->($_) } @{ $item->{items} }),
        (map { [ "_albumTrackItem $_->{name}", $_ ] } grep { $isRadio->($_) } @{ $albumTrack->{items} }),
    );
    is_deeply([ map { $_->[1]{passthrough}[0]{seed} } @bare ],
        [ ("spotify:track:$T", "spotify:artist:$A") x 2 ], 'RADIO-05: four drill-down entries, seeded with the track and the artist');
    for my $e (@bare) {
        ok(!exists $e->[1]{itemActions}, "RADIO-05: $e->[0]: no itemActions in the drill-down");
        ok($e->[1]{url} == \&Plugins::SpotOn::Plugin::_radioFeed && $e->[1]{type} eq 'playlist',
            "RADIO-05: $e->[0]: opened and played through the radio feed (url, type playlist)");
    }

    # the spotonradio command: registration, then each entry action dispatched to the CLI
    open(my $fh, '<', "$project_dir/Plugins/SpotOn/Plugin.pm") or die $!;
    my $src = do { local $/; <$fh> };
    close($fh);
    like($src, qr/addDispatch\(\s*\[\s*'spotonradio',\s*'items',\s*'_index',\s*'_quantity'\s*\],\s*\[\s*0,\s*1,\s*1,\s*\\&_radioCLI\s*\]/s,
        'RADIO-06: spotonradio items is registered against _radioCLI');
    like($src, qr/addDispatch\(\s*\[\s*'spotonradio',\s*'playlist',\s*'_method'\s*\],\s*\[\s*1,\s*1,\s*1,\s*\\&_radioCLI\s*\]/s,
        'RADIO-06: spotonradio playlist _method is registered against _radioCLI (needs a player)');

    my $dispatch = sub {
        my ($action, %extra) = @_;
        my @cmd = @{ $action->{command} };
        my %p   = (%{ $action->{fixedParams} }, menu => 1, %extra);
        $p{_method} = $cmd[2] if $cmd[1] eq 'playlist';
        @p{qw(_index _quantity)} = (0, 100) if $cmd[1] eq 'items';
        my $req = RadioTestRequest->new(\@cmd, \%p, $client);
        @Slim::Control::XMLBrowser::calls = ();
        Plugins::SpotOn::Plugin::_radioCLI($req);
        return ($req, $Slim::Control::XMLBrowser::calls[0]);
    };
    my $songActions = $radio{PLUGIN_SPOTON_SONG_RADIO}{itemActions};
    for my $name (qw(items play add insert)) {
        my ($req, $call) = $dispatch->($songActions->{$name});
        ok(!$req->isStatusError, "RADIO-06: the $name action is accepted by _radioCLI");
        ok($call && $call->[0] eq 'spotonradio' && ref $call->[1] eq 'CODE' && $call->[2] == $req,
            "RADIO-06: the $name action reaches XMLBrowser::cliQuery('spotonradio', <radio feed>, request)");
    }
    is(scalar(@Plugins::SpotOn::API::SpClient::radio_calls), 0, 'RADIO-06: dispatching sends nothing until XMLBrowser reads the feed');

    {
        my ($req, $call) = $dispatch->({ command => ['spotonradio', 'other'], fixedParams => { seed => "spotify:track:$T" } });
        ok($req->isStatusBadDispatch && !$call, 'RADIO-06: another subcommand is a bad dispatch');
    }
    for my $bad (undef, '', "spotify:episode:$T", 'spotify:track:short', "spotify:track:$T x", "spotify:show:$AL") {
        my ($req, $call) = $dispatch->({ command => ['spotonradio', 'items'], fixedParams => { defined $bad ? (seed => $bad) : () } });
        ok($req->isStatusBadParams && !$call, 'RADIO-06: seed ' . (defined $bad ? "'$bad'" : 'missing') . ' -> bad params, no cliQuery');
    }

    # the feed the CLI hands to XMLBrowser: the radio itself, with the seed in `query`
    $SPS->reset_calls();
    $Plugins::SpotOn::API::SpClient::next_radio = { playlistId => 'R' x 22, uri => 'spotify:playlist:' . ('R' x 22) };
    $Plugins::SpotOn::API::SpClient::next_playlist_items = { items => [ { track => $spTrack } ], total => 1 };
    {
        my ($req, $call) = $dispatch->($songActions->{items});
        my $feed;
        $call->[1]->($client, sub { $feed = shift }, { index => 0, quantity => 100, isControl => 1, params => $req->getParamsCopy });
        is_deeply([ map { $_->[1] } @Plugins::SpotOn::API::SpClient::radio_calls ], [ "spotify:track:$T" ], 'RADIO-07: opening the radio asks for the seed\'s radio');
        is($Plugins::SpotOn::API::SpClient::playlist_items_calls[0][1], 'R' x 22, 'RADIO-07: the radio playlist is read like any playlist');
        is($feed->{items}[0]{title}, 'Radio Song', 'RADIO-07: its tracks are listed');
        is_deeply($feed->{query}, { seed => "spotify:track:$T" }, 'RADIO-07: `query` carries the seed into the base actions of the opened list');
    }
    $SPS->reset_calls();
    $Plugins::SpotOn::API::SpClient::next_radio = { playlistId => 'R' x 22, uri => 'spotify:playlist:' . ('R' x 22) };
    $Plugins::SpotOn::API::SpClient::next_playlist_items = { items => [ { track => $spTrack } ], total => 1 };
    {
        my ($req, $call) = $dispatch->($songActions->{play});
        my $feed;
        $call->[1]->($client, sub { $feed = shift }, { isControl => 1, params => $req->getParamsCopy });   # XMLBrowser sends no index/quantity for a play
        is($Plugins::SpotOn::API::SpClient::playlist_items_calls[0][1], 'R' x 22, 'RADIO-07: Play reads the radio playlist');
        is_deeply([ map { $_->{play} } @{ $feed->{items} } ], [ "spoton://track:$T" ], 'RADIO-07: Play gets the playable tracks');
    }

    # _radioFeed: no radio / request error
    $SPS->reset_calls();
    my $feed;
    $Plugins::SpotOn::API::SpClient::next_radio_err = { error => 'no_radio' };
    Plugins::SpotOn::Plugin::_radioFeed($client, sub { $feed = shift }, {}, { seed => "spotify:track:$T" });
    is($feed->{items}[0]{name}, 'PLUGIN_SPOTON_RADIO_UNAVAILABLE', 'RADIO-08: no radio -> a plain "no radio" line');
    is(scalar @Plugins::SpotOn::API::SpClient::playlist_items_calls, 0, 'RADIO-08: nothing else is requested');
    $SPS->reset_calls();
    $Plugins::SpotOn::API::SpClient::next_radio_err = { error => 'rate_limited' };
    Plugins::SpotOn::Plugin::_radioFeed($client, sub { $feed = shift }, {}, { seed => "spotify:artist:$A" });
    is($feed->{items}[0]{name}, 'PLUGIN_SPOTON_RATE_LIMITED', 'RADIO-08: a failed request shows the error line');
    $SPS->reset_calls();

    # album and playlist items: their More menu is the one-entry spotonradio menu
    my $PL = 'P' x 22;
    # the title and the icon travel as base64url tokens (t64, i64): LMS's web skins paste fixedParams
    # values unescaped into a link, so a raw name or image url breaks (or injects into) that link
    my $b64u = sub { my $v = shift; utf8::encode($v); (my $e = MIME::Base64::encode_base64($v, '')) =~ tr{+/}{-_}; $e =~ s/=+\z//; return $e };
    my $albumItem = Plugins::SpotOn::Plugin::_albumItem($client, { id => $AL, name => 'Radio Album', images => [ { url => 'http://img.example/al-small.jpg', width => 64 }, { url => 'http://img.example/al.jpg', width => 640 } ], artists => [] });
    is_deeply($albumItem->{itemActions}, { info => { command => ['spotonradio', 'items'], fixedParams => { seed => "spotify:album:$AL", moreMenu => 1, t64 => $b64u->('Radio Album'), i64 => $b64u->('http://img.example/al.jpg') } } },
        'RADIO-09: album items open the radio More menu with the album seed, its name (favourite title) and its image (favourite icon) as link-safe tokens');
    my $plItem = Plugins::SpotOn::Plugin::_playlistItem($client, { id => $PL, name => 'Radio Playlist', images => [ { url => 'http://img.example/pl.jpg', width => 300 } ], owner => {} });
    is_deeply($plItem->{itemActions}, { info => { command => ['spotonradio', 'items'], fixedParams => { seed => "spotify:playlist:$PL", moreMenu => 1, t64 => $b64u->('Radio Playlist'), i64 => $b64u->('http://img.example/pl.jpg') } } },
        'RADIO-09: playlist items open the radio More menu with the playlist seed, its name and its image as link-safe tokens');
    is_deeply(Plugins::SpotOn::Plugin::_albumItem($client, { id => $AL, artists => [] })->{itemActions}{info}{fixedParams},
        { seed => "spotify:album:$AL", moreMenu => 1 }, 'RADIO-09: an album without name and image passes neither title nor icon');
    is_deeply(Plugins::SpotOn::Plugin::_playlistItem($client, { id => $PL, name => 'Only Name', owner => {} })->{itemActions}{info}{fixedParams},
        { seed => "spotify:playlist:$PL", moreMenu => 1, t64 => $b64u->('Only Name') }, 'RADIO-09: a playlist without image passes no icon (never the skin placeholder)');

    # F1 (review of phase 91): every fixedParams value must survive LMS's web link, which joins them as
    # k=v with & and is read back by splitting on & and = and cutting at the first / (Slim::Web::XMLBrowser
    # _makeWebLink and webLink). Names come from Spotify: quotes, &, /, ?, spaces and non-ASCII are normal.
    my $uni = "Caf\x{e9} \x{263A}";
    for my $name ('x" onmouseover="alert(1)', 'Rock & Roll / Live?', "  spaced  name  ", $uni, '0') {
        for my $it ([ album => Plugins::SpotOn::Plugin::_albumItem($client, { id => $AL, name => $name, images => [ { url => "http://img.example/a b/\"c\"?x=1&y=2.jpg", width => 640 } ], artists => [] }) ],
                    [ playlist => Plugins::SpotOn::Plugin::_playlistItem($client, { id => $PL, name => $name, images => [ { url => "http://img.example/a b/\"c\"?x=1&y=2.jpg", width => 300 } ], owner => {} }) ]) {
            my ($kind, $src) = @$it;
            my $fp = $src->{itemActions}{info}{fixedParams};
            my @bad = grep { $fp->{$_} !~ /\A[A-Za-z0-9:_-]*\z/ } sort keys %$fp;
            is_deeply(\@bad, [], "RADIO-09: $kind named '$name': every fixedParams value is link-safe (no / \" & ? or whitespace)");
            ok(!exists $fp->{title} && !exists $fp->{icon}, "RADIO-09: $kind named '$name': no raw title or icon in the action");
            my $link = join '&', map { "$_=$fp->{$_}" } sort keys %$fp;
            my %back = map { split /=/, $_, 2 } split /&/, (split m{/}, $link)[0];
            is_deeply(\%back, $fp, "RADIO-09: $kind named '$name': the web link reads back to the same parameters");
            my ($reqRt, $callRt) = $dispatch->($src->{itemActions}{info});
            is_deeply([ $callRt->[1]{favorites_title}, $reqRt->getParam('icon'), $callRt->[1]{query}{t64} ],
                [ $name, "http://img.example/a b/\"c\"?x=1&y=2.jpg", $fp->{t64} ],
                "RADIO-09: $kind named '$name': _radioCLI decodes the favourite title and icon exactly, and keeps the encoded title in `query`");

            # F2/F3 (review of phase 91): the favourite is named by the item on every LMS. 8.5 and later read
            # favorites_title || title || name, 8.0 to 8.4 read title || name (_favoritesParams), both by
            # Perl truth, so a name that is false ("0") has to fall through to a name that is the item's too.
            my $fd = $callRt->[1];
            is($fd->{favorites_title} || $fd->{title} || $fd->{name}, $name, "RADIO-12: $kind named '$name': the LMS 8.5+ title rule yields the item's name");
            is($fd->{title} || $fd->{name}, $name, "RADIO-12: $kind named '$name': the LMS 8.0-8.4 title rule yields the item's name");
            is($fd->{name}, $name, "RADIO-12: $kind named '$name': the feed's name is the item's name, not the radio label");
        }
    }
    ok(!exists Plugins::SpotOn::Plugin::_playlistItem($client, { id => 'x', name => 'n', owner => {} })->{itemActions},
        'RADIO-09: no radio More menu for an invalid playlist id (LMS default More menu)');
    ok(!exists Plugins::SpotOn::Plugin::_albumItem($client, { name => 'n', artists => [] })->{itemActions},
        'RADIO-09: no radio More menu for an album without id');
    is(Plugins::SpotOn::Plugin::_radioItem($client, "spotify:album:$AL")->{name}, 'PLUGIN_SPOTON_ARTIST_RADIO',
        'RADIO-09: an album seed is labelled artist radio (Spotify answers it with the artist radio)');
    is(Plugins::SpotOn::Plugin::_radioItem($client, "spotify:playlist:$PL")->{name}, 'PLUGIN_SPOTON_PLAYLIST_RADIO', 'RADIO-09: playlist radio label');

    # the info action dispatched: a one-entry menu whose entry opens and plays the radio itself
    for my $it ([ album => $albumItem, "spotify:album:$AL" ], [ playlist => $plItem, "spotify:playlist:$PL" ]) {
        my ($kind, $src, $seed) = @$it;
        my ($req, $call) = $dispatch->($src->{itemActions}{info});
        ok(!$req->isStatusError && $call && ref $call->[1] eq 'HASH', "RADIO-10: $kind More menu reaches cliQuery with a menu feed");
        my $menuFeed = $call->[1];
        is(scalar @{ $menuFeed->{items} }, 1, "RADIO-10: $kind More menu holds one entry");
        is_deeply($menuFeed->{query}, { seed => $seed, moreMenu => 1, t64 => $b64u->($src->{name}) }, "RADIO-10: $kind More menu keeps seed, moreMenu and title in `query` (the entry's context menu finds it again)");
        is_deeply($menuFeed->{items}[0]{itemActions}, $want->($seed), "RADIO-10: $kind entry's own actions name the radio, without moreMenu");
        my ($req2, $call2) = $dispatch->($menuFeed->{items}[0]{itemActions}{play});
        ok(!$req2->isStatusError && $call2 && ref $call2->[1] eq 'CODE', "RADIO-10: $kind entry's Play reaches the radio feed");
    }
    is(scalar(@Plugins::SpotOn::API::SpClient::radio_calls), 0, 'RADIO-10: building the More menus sends no request');

    # D-05/D-06: the More menu feed of an album or playlist carries the play attributes of the
    # album or playlist, so XMLBrowser's own context-menu builder puts Add to end, Play next,
    # Play and Save to favourites in front of the radio entry
    for my $it ([ album => $albumItem, 'album', $AL, 'Radio Album', 'PLUGIN_SPOTON_ARTIST_RADIO', 'http://img.example/al.jpg' ],
                [ playlist => $plItem, 'playlist', $PL, 'Radio Playlist', 'PLUGIN_SPOTON_PLAYLIST_RADIO', 'http://img.example/pl.jpg' ]) {
        my ($kind, $src, $type, $id, $title, $label, $img) = @$it;
        my $url = "spoton://$type:$id";
        my ($req, $call) = $dispatch->($src->{itemActions}{info});
        my $f = $call->[1];
        is_deeply([ @$f{qw(type playlist favorites_url favorites_title)} ], [ 'playlist', $url, $url, $title ],
            "RADIO-12: $kind More menu feed is type playlist with the spoton url as playlist and favourites url and the name as favourites title");
        is_deeply({ map { $_ => $f->{itemActions}{$_}{command} } sort keys %{ $f->{itemActions} || {} } },
            { play => [ 'playlist', 'play', $url ], add => [ 'playlist', 'add', $url ], insert => [ 'playlist', 'insert', $url ] },
            "RADIO-12: $kind More menu feed: play, add and insert are the core playlist commands on the spoton url");
        is_deeply([ map { $_->{name} } @{ $f->{items} } ], [ $label ],
            "RADIO-12: $kind More menu feed: its own items hold only the radio entry, so it follows the entries LMS prepends");
        is($req->getParam('icon'), $img, "RADIO-12: $kind info request carries the item's image as icon (the favourite's icon)");
        ok(!exists $f->{image}, "RADIO-12: $kind More menu feed has no image key (the icon travels as request param)");

        # without a title the favourites part stays out: never a favourite named after the radio
        my $noTitle = { %{ $src->{itemActions}{info} }, fixedParams => { %{ $src->{itemActions}{info}{fixedParams} } } };
        delete $noTitle->{fixedParams}{t64};
        my (undef, $callNT) = $dispatch->($noTitle);
        my $fnt = $callNT->[1];
        ok(!exists $fnt->{favorites_url} && !exists $fnt->{favorites_title} && exists $fnt->{itemActions}{play} && $fnt->{type} eq 'playlist',
            "RADIO-12: $kind without a title keeps play, add and insert but has no favorites_url and no favorites_title");
        is_deeply($fnt->{query}, { seed => $src->{itemActions}{info}{fixedParams}{seed}, moreMenu => 1 }, "RADIO-12: $kind without a title: `query` has no title");

        # an injected url, playlist or item param is ignored: the url comes from the validated seed
        # a raw title or icon request param is not read either (only the encoded tokens are)
        {
            my ($reqRaw, $callRaw) = $dispatch->($noTitle, title => 'Raw Title', icon => 'http://evil.example/x.jpg');
            ok(!exists $callRaw->[1]{favorites_title} && !exists $callRaw->[1]{favorites_url} && $callRaw->[1]{query}{seed} eq $noTitle->{fixedParams}{seed} && !exists $callRaw->[1]{query}{title},
                "RADIO-12: $kind a raw title request param is ignored (no favourite part, not kept in `query`)");
        }
        # bad tokens are dropped, never decoded into something else
        for my $badTok ('!!!', 'a', '', 'QQ=', '/+') {
            my (undef, $callBad) = $dispatch->($src->{itemActions}{info}, t64 => $badTok, i64 => $badTok);
            ok(!exists $callBad->[1]{favorites_title} && !exists $callBad->[1]{query}{t64}, "RADIO-12: $kind the token '$badTok' gives no favourite part");
        }
        my (undef, $callInj) = $dispatch->($src->{itemActions}{info}, playlist => "spoton://album:$A", url => "spoton://track:$T", item => 'x', favorites_url => 'spoton://album:' . ('Z' x 22));
        my $fi = $callInj->[1];
        is_deeply([ @$fi{qw(playlist favorites_url)}, map { $fi->{itemActions}{$_}{command}[2] } qw(play add insert) ], [ ($url) x 5 ],
            "RADIO-12: $kind an extra playlist, url or favorites_url request param is ignored");
    }
    for my $seed ("spotify:track:$T", "spotify:artist:$A") {
        my ($req, $call) = $dispatch->({ command => ['spotonradio', 'items'], fixedParams => { seed => $seed, moreMenu => 1, t64 => $b64u->('Not Used') } });
        my $f = $call->[1];
        ok(!exists $f->{type} && !exists $f->{playlist} && !exists $f->{itemActions} && !exists $f->{favorites_url} && scalar @{ $f->{items} } == 1,
            "RADIO-12: a $seed moreMenu keeps the one-entry menu with no type, playlist or itemActions on the feed");
    }

    # _radioFeed: a station (playlist seed) is read through radio-apollo
    $SPS->reset_calls();
    $Plugins::SpotOn::API::SpClient::next_radio   = { station => "spotify:playlist:$PL" };
    $Plugins::SpotOn::API::SpClient::next_station = { items => [ { track => { %$spTrack, name => 'Station Song' } },
        { track => { id => 'X' x 22, uri => 'spotify:track:' . ('X' x 22), name => undef } } ], total => 2 };
    Plugins::SpotOn::Plugin::_radioFeed($client, sub { $feed = shift }, {}, { seed => "spotify:playlist:$PL" });
    is($Plugins::SpotOn::API::SpClient::station_calls[0][1], "spotify:playlist:$PL", 'RADIO-11: a station is read through getRadioStationTracks');
    is($Plugins::SpotOn::API::SpClient::station_calls[0][2]{limit}, 50, 'RADIO-11: play-all asks for the whole station');
    is_deeply([ map { $_->{title} } @{ $feed->{items} } ], [ 'Station Song', '' ], 'RADIO-11: a track without metadata (stub) keeps its slot, as in playlists');
    is($feed->{items}[1]{play}, 'spoton://track:' . ('X' x 22), 'RADIO-11: the stub still plays');
    $SPS->reset_calls();
    $Plugins::SpotOn::API::SpClient::next_radio   = { station => "spotify:playlist:$PL" };
    $Plugins::SpotOn::API::SpClient::next_station = { items => [ { track => { %$spTrack, name => 'Station Song' } } ], total => 50 };
    Plugins::SpotOn::Plugin::_radioFeed($client, sub { $feed = shift }, { index => 10, quantity => 20 }, { seed => "spotify:playlist:$PL" });
    is_deeply($Plugins::SpotOn::API::SpClient::station_calls[0][2], { offset => 10, limit => 20 }, 'RADIO-11: a page asks for that slice');
    is_deeply([ @$feed{qw(offset total)} ], [ 10, 50 ], 'RADIO-11: offset and total of the station page');
    $SPS->reset_calls();
    $Plugins::SpotOn::API::SpClient::next_radio       = { station => "spotify:playlist:$PL" };
    { no warnings 'once'; $Plugins::SpotOn::API::SpClient::next_station_err = { error => 'rate_limited' }; }
    Plugins::SpotOn::Plugin::_radioFeed($client, sub { $feed = shift }, {}, { seed => "spotify:playlist:$PL" });
    is($feed->{items}[0]{name}, 'PLUGIN_SPOTON_RATE_LIMITED', 'RADIO-11: a failed station request shows the error line');
    $SPS->reset_calls();
    $Plugins::SpotOn::API::SpClient::next_radio   = { station => "spotify:playlist:$PL" };
    $Plugins::SpotOn::API::SpClient::next_station = { items => [], total => 0 };
    Plugins::SpotOn::Plugin::_radioFeed($client, sub { $feed = shift }, {}, { seed => "spotify:playlist:$PL" });
    is($feed->{items}[0]{name}, 'PLUGIN_SPOTON_RADIO_UNAVAILABLE', 'RADIO-11: an empty station -> the "no radio" line');
    $SPS->reset_calls();
}

# ============================================================
# 98-04 (HARD-02): Plugin.pm anchors its spotify: checks with \z. SpotOnManageLike/Follow refuse a
# uri with a newline directly after the id before any cache or API access; the plain uri goes on;
# the cache-key helpers capture the id only from a clean uri.
# ============================================================
{
    no warnings 'redefine', 'once';
    my @api;
    local *Plugins::SpotOn::API::SpClient::checkTracks = sub { my ($c, $acc, $uris, $cb) = @_; push @api, $uris->[0]; $cb->([1]); };
    local *Plugins::SpotOn::API::SpClient::checkShows  = sub { my ($c, $acc, $uris, $cb) = @_; push @api, $uris->[0]; $cb->([1]); };
    my $id = 'f' x 22;
    my @w;
    local $SIG{__WARN__} = sub { push @w, @_ };
    my $client = bless {}, 'Test::Client98';
    my @got;
    my $cb = sub { push @got, $_[0] };

    Plugins::SpotOn::Plugin::SpotOnManageLike($client, $cb, {}, { trackUri => "spotify:track:$id", accountId => 'acc98a' });
    is(scalar(@api), 1, 'HARD-02 Plugin: SpotOnManageLike asks the API for a plain track uri');
    is(scalar(@got), 1, 'HARD-02 Plugin: SpotOnManageLike builds the menu for a plain track uri');

    @api = (); @got = ();
    Plugins::SpotOn::Plugin::SpotOnManageLike($client, $cb, {}, { trackUri => "spotify:track:$id\n", accountId => 'acc98b' });
    is(scalar(@api) + scalar(@got), 0, 'HARD-02 Plugin: SpotOnManageLike refuses a track uri with a newline directly after the id');
    @api = (); @got = ();
    Plugins::SpotOn::Plugin::SpotOnManageLike($client, $cb, {}, { trackUri => '', accountId => 'acc98c' });
    Plugins::SpotOn::Plugin::SpotOnManageLike($client, $cb, {}, {});
    is(scalar(@api) + scalar(@got), 0, 'HARD-02 Plugin: SpotOnManageLike refuses an empty and a missing track uri');

    @api = (); @got = ();
    Plugins::SpotOn::Plugin::SpotOnManageFollow($client, $cb, {}, { showUri => "spotify:show:$id\n", accountId => 'acc98d' });
    Plugins::SpotOn::Plugin::SpotOnManageFollow($client, $cb, {}, { showUri => '', accountId => 'acc98d' });
    is(scalar(@api) + scalar(@got), 0, 'HARD-02 Plugin: SpotOnManageFollow refuses a show uri with a trailing newline and an empty one');

    is(Plugins::SpotOn::Plugin::_likedCacheKey('acc', "spotify:track:$id"), "spoton_liked_acc_$id",
        'HARD-02 Plugin: _likedCacheKey takes the id of a plain uri');
    {
        local $SIG{__WARN__} = sub { };    # the undef id of a refused uri is the point of the cell
        is(Plugins::SpotOn::Plugin::_likedCacheKey('acc', "spotify:track:$id\n"), 'spoton_liked_acc_',
            'HARD-02 Plugin: _likedCacheKey takes no id from a uri with a trailing newline');
        is(Plugins::SpotOn::Plugin::_followCacheKey('acc', "spotify:show:$id\n"), 'spoton_followed_acc_',
            'HARD-02 Plugin: _followCacheKey takes no id from a uri with a trailing newline');
    }
    is(Plugins::SpotOn::Plugin::_followCacheKey('acc', "spotify:show:$id"), "spoton_followed_acc_$id",
        'HARD-02 Plugin: _followCacheKey takes the id of a plain uri');
    is(scalar(grep { /uninitialized/ } @w), 0, 'HARD-02 Plugin: no uninitialized-value warning on the refusal paths') or diag(join('', @w));
}

done_testing();
