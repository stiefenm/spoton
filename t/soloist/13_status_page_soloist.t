#!/usr/bin/perl
use strict;
use warnings;
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Cwd qw(abs_path);
use JSON::PP ();

# ============================================================
# FakeStatusResponse — minimal Slim::Web response double for exercising
# _statusDataHandler directly (Plan 52-03 Task 3): supports the
# header/code/content_type accessor calls made by _jsonResponse.
# ============================================================
package FakeStatusResponse;
sub new { return bless { headers => {} }, shift }
sub header {
    my $self = shift;
    if (@_ == 2) { $self->{headers}{ $_[0] } = $_[1]; return $_[1]; }
    return $self->{headers}{ $_[0] };
}
sub code         { my $self = shift; $self->{code}         = $_[0] if @_; return $self->{code}; }
sub content_type { my $self = shift; $self->{content_type} = $_[0] if @_; return $self->{content_type}; }

package main;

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
write_stub($stub_dir, 'Slim::Utils::Log', <<'END');
package Slim::Utils::Log;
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
sub info     { push @{$_[0]->{_calls}}, ['info',  $_[1]] }
sub warn     { push @{$_[0]->{_calls}}, ['warn',  $_[1]] }
sub error    { push @{$_[0]->{_calls}}, ['error', $_[1]] }
sub debug    { push @{$_[0]->{_calls}}, ['debug', $_[1]] }
sub is_info  { 0 }
sub is_debug { 0 }
sub AUTOLOAD { }
sub can { 1 }
1;
END

# Stub: Slim::Utils::Prefs
my $prefs_cache_dir = $cache_dir;
write_stub($stub_dir, 'Slim::Utils::Prefs', <<"END");
package Slim::Utils::Prefs;
my %_store;

sub import {
    my \$class = shift;
    my \$caller = caller;
    no strict 'refs';
    *{"\${caller}::preferences"} = \\\&preferences;
}

sub preferences {
    my \$ns = \$_[0] eq 'Slim::Utils::Prefs' ? \$_[1] : \$_[0];
    return bless { _ns => \$ns }, 'Slim::Utils::Prefs';
}

sub init { }
sub get  { \$_store{\$_[0]->{_ns}}{\$_[1]} }
sub set  { \$_store{\$_[0]->{_ns}}{\$_[1]} = \$_[2] }
sub setChange { }
# D-54 (forum #347): Status.pm reads the per-player enableSpotifyConnect through
# \$prefs->client(\$client); the namespace is the base one plus the client's mac, so
# a per-player value and the global one are separate keys (as in LMS).
sub client {
    my (\$self, \$c) = \@_;
    my \$mac = ref \$c ? (\$c->{mac} // '') : (\$c // '');
    return bless { _ns => \$self->{_ns} . '|' . \$mac }, 'Slim::Utils::Prefs';
}
sub AUTOLOAD  { }
1;
END

# Stub: Slim::Utils::Cache (in-memory)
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

# Stub: Slim::Utils::Timers
write_stub($stub_dir, 'Slim::Utils::Timers', <<'END');
package Slim::Utils::Timers;
sub setTimer   { }
sub killTimers { }
1;
END

# Stub: Slim::Networking::Select (Phase 83.3 plan 03: SoloistDaemon.pm now
# `use`s this at the top level for the D-06 smoke test's event-driven pipe
# read -- required for the module to load in this sandbox, even though this
# file never exercises smokeTest() itself)
write_stub($stub_dir, 'Slim::Networking::Select', <<'END');
package Slim::Networking::Select;
sub addRead    { }
sub removeRead { }
1;
END

# Stub: Slim::Web::Pages
write_stub($stub_dir, 'Slim::Web::Pages', <<'END');
package Slim::Web::Pages;
sub addPageFunction { }
sub addRawFunction  { }
1;
END

# Stub: URI::Escape (Client.pm dependency, not available in CI)
write_stub($stub_dir, 'URI::Escape', <<'END');
package URI::Escape;
use Exporter 'import';
our @EXPORT_OK = qw(uri_escape uri_escape_utf8);
sub uri_escape { $_[0] }
sub uri_escape_utf8 { $_[0] }
1;
END

# Stub: Slim::Web::HTTP
# addHTTPResponse records its call args so tests can inspect the JSON bytes
# written by _jsonResponse (Plan 52-03: madeForYou D-04 channel 3 check).
write_stub($stub_dir, 'Slim::Web::HTTP', <<'END');
package Slim::Web::HTTP;
our @http_responses = ();
sub addHTTPResponse { push @http_responses, [@_] }
sub filltemplatefile { \'' }
sub reset_calls { @http_responses = () }
1;
END

# Stub: Slim::Networking::SimpleAsyncHTTP
write_stub($stub_dir, 'Slim::Networking::SimpleAsyncHTTP', <<'END');
package Slim::Networking::SimpleAsyncHTTP;
sub new  { bless { _success => $_[1], _error => $_[2] }, shift }
sub get  { }
sub post { }
sub AUTOLOAD { }
sub can { 1 }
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

# Stub: Slim::Plugin::OPMLBased
write_stub($stub_dir, 'Slim::Plugin::OPMLBased', <<'END');
package Slim::Plugin::OPMLBased;
sub new        { bless {}, shift }
sub initPlugin { }
sub _pluginDataFor { 'test-version' }
sub AUTOLOAD   { }
sub can        { 1 }
1;
END

# Stub: Time::HiRes
write_stub($stub_dir, 'Time::HiRes', <<'END');
package Time::HiRes;
sub time  { CORE::time() }
sub sleep { CORE::sleep($_[1]) }
1;
END

# Stub: Slim::Player::Client. getClient() returns a fake client whose
# isPlaying()/isSynced() are fixed (Phase 82, T-7: _collectDaemons' paired/
# wsConnected gate needs $playing to start at 1 so the gate's zeroing is
# actually observable, not just "always 0 because no client").
write_stub($stub_dir, 'Slim::Player::Client', <<'END');
package Slim::Player::Client;
sub getClient {
    my ($mac) = @_;
    return Test::FakeStatusClient->new($mac);
}
# 94-02: Status.pm enumerates the connected clients for the lazy-idle entries (one per mac); @CLIENTS is
# controllable per test and empty by default, so every older cell sees no lazy player.
our @CLIENTS;
sub clients { return @CLIENTS }
sub AUTOLOAD { }
sub can { 1 }
1;

package Test::FakeStatusClient;
sub new { my ($class, $mac) = @_; return bless { mac => $mac }, $class; }
sub name      { return $_[0]->{mac} }
sub id        { return $_[0]->{mac} }
sub can       { my ($self, $method) = @_; return $method eq 'name' ? 1 : 0; }
sub isPlaying { return 1; }
sub isSynced  { return 0; }
1;
END

# Stub: Slim::Player::Playlist (Phase 82, T-7 -- see Slim::Player::Client
# stub above for why isPlaying()/url() are fixed rather than undef/off).
write_stub($stub_dir, 'Slim::Player::Playlist', <<'END');
package Slim::Player::Playlist;
sub url { return 'spoton://track:abc' }
1;
END

# Stub: Slim::Player::ProtocolHandlers
write_stub($stub_dir, 'Slim::Player::ProtocolHandlers', <<'END');
package Slim::Player::ProtocolHandlers;
sub registerHandler { }
1;
END

# Stub: Slim::Web::Settings
write_stub($stub_dir, 'Slim::Web::Settings', <<'END');
package Slim::Web::Settings;
sub new     { bless {}, shift }
sub handler { }
sub AUTOLOAD { }
sub can     { 1 }
1;
END

# Stub: Slim::Web::HTTP::CSRF
write_stub($stub_dir, 'Slim::Web::HTTP::CSRF', <<'END');
package Slim::Web::HTTP::CSRF;
sub protectCommand { $_[1] }
sub protectName    { $_[1] }
sub protectURI     { $_[1] }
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

# Stub: Slim::Utils::Strings
write_stub($stub_dir, 'Slim::Utils::Strings', <<'END');
package Slim::Utils::Strings;
use parent 'Exporter';
our @EXPORT_OK = qw(string cstring);
sub string  { }
sub cstring { }
1;
END

# Stub: Slim::Utils::Unicode
write_stub($stub_dir, 'Slim::Utils::Unicode', <<'END');
package Slim::Utils::Unicode;
sub utf8toLatin1Transliterate { $_[1] }
1;
END

# Stub: Slim::Utils::Versions
write_stub($stub_dir, 'Slim::Utils::Versions', <<'END');
package Slim::Utils::Versions;
sub compareVersions { 0 }
1;
END

# Stub: Slim::Utils::Misc
write_stub($stub_dir, 'Slim::Utils::Misc', <<'END');
package Slim::Utils::Misc;
sub findbin { }
sub addFindBinPaths { }
1;
END

# Stub: Slim::Utils::OSDetect
write_stub($stub_dir, 'Slim::Utils::OSDetect', <<'END');
package Slim::Utils::OSDetect;
sub OS      { 'unix' }
sub details { return { osArch => 'x86_64' } }
sub getOS   { return bless {}, 'Slim::Utils::OSDetect' }
sub decodeExternalHelperPath { $_[1] }
1;
END

# Stub: File::Spec::Functions
# catdir/catfile are inherited by File::Spec from File::Spec::Unix -- a
# direct typeglob alias (\&File::Spec::catdir) does not resolve inherited
# methods, so it must call through as a class method instead (Plan 66-02
# Task 2: exercising _collectAuthHealth directly now requires this path,
# via PKCE.pm's _accountDir -- previously latent because getAccountIds()
# always returned an empty list).
write_stub($stub_dir, 'File::Spec::Functions', <<'END');
package File::Spec::Functions;
use parent 'Exporter';
use File::Spec ();
our @EXPORT_OK = qw(catdir catfile);
sub catdir  { return File::Spec->catdir(@_); }
sub catfile { return File::Spec->catfile(@_); }
1;
END

# Stub: Slim::Utils::Accessor
write_stub($stub_dir, 'Slim::Utils::Accessor', <<'END');
package Slim::Utils::Accessor;
sub new { bless {}, shift }
sub mk_accessor { }
sub AUTOLOAD { }
sub can { 1 }
1;
END

# Stub: Slim::Control::Request
write_stub($stub_dir, 'Slim::Control::Request', <<'END');
package Slim::Control::Request;
sub new { bless {}, shift }
sub addDispatch { }
sub subscribe { }
sub unsubscribe { }
sub notifyFromArray { }
sub AUTOLOAD { }
sub can { 1 }
1;
END

# Stub: Slim::Music::Info
write_stub($stub_dir, 'Slim::Music::Info', <<'END');
package Slim::Music::Info;
sub setCurrentTitle { }
sub setRemoteMetadata { }
sub AUTOLOAD { }
sub can { 1 }
1;
END

# Stub: Slim::Player::Source
write_stub($stub_dir, 'Slim::Player::Source', <<'END');
package Slim::Player::Source;
sub songTime { 0 }
1;
END

# Stub: Slim::Player::Sync
write_stub($stub_dir, 'Slim::Player::Sync', <<'END');
package Slim::Player::Sync;
sub syncname { '' }
1;
END

# Stub: Plugins::SpotOn::Helper (needed by Status.pm _systemInfo)
write_stub($stub_dir, 'Plugins::SpotOn::Helper', <<'END');
package Plugins::SpotOn::Helper;
sub get { return wantarray ? ('/usr/bin/spoton', '1.0.0-test') : '/usr/bin/spoton' }
sub getVersion { '1.0.0-test' }
sub getCapability { {} }
1;
END

# Stub: Plugins::SpotOn::Plugin (needed by Status.pm _systemInfo for _pluginDataFor)
write_stub($stub_dir, 'Plugins::SpotOn::Plugin', <<'END');
package Plugins::SpotOn::Plugin;
use constant SPOTON_CACHE_VERSION => 4;   # M5: mirrors real Plugin.pm constant
sub _pluginDataFor { 'test-version' }
# 79-60 Task 3: Status.pm resolves the account of a Soloist helper's player through
# _getAccountId($client); %ACCT maps the fake client's mac to its account.
our %ACCT = ();
sub _getAccountId { my ($c) = @_; return $ACCT{ ref $c ? ($c->{mac} // '') : '' } // ''; }
1;
END

# Stub: Plugins::SpotOn::Unified::DaemonManager (needed by Status.pm
# _collectDaemons). @HELPERS is controllable by tests (Phase 82, T-7
# paired/wsConnected coverage) -- defaults to empty like before.
write_stub($stub_dir, 'Plugins::SpotOn::Unified::DaemonManager', <<'END');
package Plugins::SpotOn::Unified::DaemonManager;
our @HELPERS = ();
sub helperInstances { return @HELPERS }
# 94-02 (D-04/D-05): the public lazy-idle read. The real predicate (connected, non-slave, paired, Connect off,
# no registered helper) is proven against the REAL DaemonManager in t/soloist/94_lazy_daemon_soloist.t; here the
# decision is a per-mac fixture (%LAZY) so these cells pin what Status.pm does with it.
our %LAZY = ();
sub lazyIdleFor { my ($class, $c) = @_; return $LAZY{ ref $c ? $c->{mac} : $c } ? 1 : 0; }
# 84.1 plan 03 (D-04): Status.pm's _collectDaemons now reads these for its
# controlMode/health fields -- undef for every MAC in this stub (no test
# here exercises the health tick itself, only that the fields exist and
# stay undef/null for a helper the tick has never touched).
sub soloistHealthFor  { return undef }
sub crashStateSnapshot { return undef }
# D-54 (79-81, GH #188): Status.pm reads the backend name for the Audio Keys row.
# Controllable per test through $BACKEND; undef by default, as in every stub that
# has no backendName at all (then Status.pm keeps the raw cache state).
our $BACKEND;
sub backendName { return $BACKEND }
# 84-08 (SEAM-6.2): Status.pm reads paired/wsConnected/mode from the backend
# role's state(). This factory hands out the REAL role class per helper --
# Backend::Soloist for a SoloistDaemon-class helper, Backend::Librespot
# otherwise -- so every T-7/WR-05 cell below exercises the production state()
# logic over the Control/Soloist/WS doubles (assertions unchanged).
sub helperForClient {
    my ($class, $mac) = @_;
    $mac = $mac->id if ref $mac;
    my ($h) = grep { $_->mac eq $mac } @HELPERS;
    return ($h && $h->alive) ? $h : undef;
}
sub backendFor {
    my ($class, $mac) = @_;
    $mac = $mac->id if ref $mac;
    my ($h) = grep { $_->mac eq $mac } @HELPERS;
    my $role = ($h && $h->isa('Plugins::SpotOn::Unified::SoloistDaemon'))
        ? 'Plugins::SpotOn::Backend::Soloist' : 'Plugins::SpotOn::Backend::Librespot';
    (my $file = "$role.pm") =~ s{::}{/}g;
    require $file;
    return $role->new($mac);
}
1;
END

# Stub: Plugins::SpotOn::Unified::SoloistDaemon (Phase 82, T-7) -- a fake
# Soloist helper, blessed into the real class name so
# $helper->isa('Plugins::SpotOn::Unified::SoloistDaemon') is true in
# Status.pm _collectDaemons, mirroring t/29_soloist_browse.t's pattern.
write_stub($stub_dir, 'Plugins::SpotOn::Unified::SoloistDaemon', <<'END');
package Plugins::SpotOn::Unified::SoloistDaemon;
sub new {
    my ($class, %args) = @_;
    return bless { %args }, $class;
}
sub backendName        { return 'soloist' }   # 79-63 R1 CR-01: Status asks the helper's own role
sub mac                { return $_[0]->{mac} }
sub alive               { return $_[0]->{alive} }
sub pid                 { return $_[0]->{pid} }
sub uptime              { return $_[0]->{uptime} }
sub _connectEnabled     { return $_[0]->{connectEnabled} }
sub _streamPort         { return $_[0]->{streamPort} }
sub _lastHealthSession  { return $_[0]->{sessionHealth} }
sub _ws                 { return $_[0]->{ws} }
1;

package Test::FakeSoloistWS;
sub new { my ($class, $connected) = @_; return bless { connected => $connected }, $class; }
sub connected { return $_[0]->{connected} }
1;
END

# Stub: Plugins::SpotOn::Unified::Daemon (Phase 82, T-7) -- a fake
# librespot-style helper with no _ws method at all, so
# $helper->can('_ws') is false and the isa-check-before-_ws-access path in
# _collectDaemons is exercised for the non-Soloist case.
write_stub($stub_dir, 'Plugins::SpotOn::Unified::Daemon', <<'END');
package Plugins::SpotOn::Unified::Daemon;
sub new {
    my ($class, %args) = @_;
    return bless { %args }, $class;
}
sub backendName        { return 'librespot' } # 79-63 R1 CR-01: Status asks the helper's own role
sub mac                { return $_[0]->{mac} }
sub alive               { return $_[0]->{alive} }
sub pid                 { return $_[0]->{pid} }
sub uptime              { return $_[0]->{uptime} }
sub _connectEnabled     { return $_[0]->{connectEnabled} }
sub _streamPort         { return $_[0]->{streamPort} }
sub _lastHealthSession  { return $_[0]->{sessionHealth} }
1;
END

# Stub: Plugins::SpotOn::Soloist (Phase 82, T-7) -- isPairedForClient() is
# controllable by tests via %PAIRED, keyed by mac.
write_stub($stub_dir, 'Plugins::SpotOn::Soloist', <<'END');
package Plugins::SpotOn::Soloist;
our %PAIRED = ();
sub isPairedForClient { return $PAIRED{$_[0]} // 0 }
1;
END

# Stub: Plugins::SpotOn::Soloist::Control (82-11, WR-05) -- for_client($mac)
# is controllable per test via %CONTROLS, keyed by mac -> a fake Control
# object exposing ->observed (hashref with paired/wsConnected keys, either
# of which may be legitimately absent -- "no auth_state yet"). Returns
# undef for any mac not registered, mirroring the real for_client's
# "no Control for this player" contract (WR-05 Fall D: the filesystem
# fallback path).
write_stub($stub_dir, 'Plugins::SpotOn::Soloist::Control', <<'END');
package Plugins::SpotOn::Soloist::Control;
our %CONTROLS = ();
sub for_client { my ($class, $mac) = @_; return $CONTROLS{$mac}; }
sub new { my ($class, %args) = @_; return bless { observed => ($args{observed} || {}), mode => ($args{mode} // 'idle') }, $class; }
sub observed { return $_[0]->{observed}; }
# 84.1 plan 03 (D-04): Status.pm's _collectDaemons now reads ->mode for its
# controlMode field whenever a Control is registered for this MAC.
sub mode { return $_[0]->{mode}; }
1;
END

# Stub: Plugins::SpotOn::ProtocolHandler (needed by Status.pm
# _collectDaemons when a client is reported as playing a spoton: URL --
# avoids pulling in the real module's Slim::Formats::RemoteStream/
# Slim::Utils::Network dependency chain, which this harness does not stub).
write_stub($stub_dir, 'Plugins::SpotOn::ProtocolHandler', <<'END');
package Plugins::SpotOn::ProtocolHandler;
sub getMetadataFor { return {} }
1;
END

# Stub: Plugins::SpotOn::API::TokenManager (needed by Status.pm
# _collectTokens/_statusDataHandler's authHealth loop). @fake_account_ids is
# controllable by tests that need _statusDataHandler to iterate a fixture
# account (Plan 66-02 Task 2 D-08 coverage); defaults to empty like before.
write_stub($stub_dir, 'Plugins::SpotOn::API::TokenManager', <<'END');
package Plugins::SpotOn::API::TokenManager;
our @fake_account_ids = ();
our %fake_needs_reauth = ();
our %fake_needs_migration = ();
sub getAccountIds { return @fake_account_ids }
sub needsReauth { my ($class, $accountId) = @_; return $fake_needs_reauth{$accountId} // 0; }
sub accountNeedsMigration { my ($class, $accountId) = @_; return $fake_needs_migration{$accountId} // 0; }
1;
END

# Stub: Plugins::SpotOn::API::Credentials (needed by Status.pm
# _collectAuthHealth's playback indicator, Plan 66-02 Task 2 D-08). Every
# accessor is a controllable fixture keyed by accountId, mirroring the real
# module's passive-read contract (no outbound calls).
write_stub($stub_dir, 'Plugins::SpotOn::API::Credentials', <<'END');
package Plugins::SpotOn::API::Credentials;
our %fake_verify_credentials = ();   # accountId => hashref | undef
our %fake_needs_playback_auth = ();  # accountId => 0|1
our %fake_playback_auth_reason = (); # accountId => reason string
sub verifyCredentials {
    my ($class, $accountId) = @_;
    return $fake_verify_credentials{$accountId};
}
sub needsPlaybackAuth {
    my ($class, $accountId) = @_;
    return $fake_needs_playback_auth{$accountId} // 0;
}
sub playbackAuthReason {
    my ($class, $accountId) = @_;
    return $fake_playback_auth_reason{$accountId} // '';
}
1;
END

# (85-09: no WebPlayer stub -- Status.pm reads no WebPlayer state, decision-D17 is cookie-free)

# ============================================================
# Define main:: constants and set up include paths
# ============================================================
use constant TRANSCODING => 0;
use constant WEBUI       => 0;
use constant SCANNER     => 0;
use constant INFOLOG     => 0;
use constant ISWINDOWS   => 0;
use constant ISMAC       => 0;
use constant PERFMON     => 0;
use constant DEBUGLOG    => 0;    # 84-08: the real Backend::Soloist role is compiled here

# Set $::VERSION for system info
$::VERSION = '9.0.0-test';

# Set up include paths: stubs first, then project root
unshift @INC, $stub_dir, $project_dir;

# Pre-load plugin stub so Status.pm can call _pluginDataFor
require Plugins::SpotOn::Plugin;

# ============================================================
# Tests
# ============================================================

plan tests => 60;   # 94-02: +10 (lazy entry next to a real Soloist role, per-account connect row, diagnostic Daemons line); 90.1-04: +6 account cells (A1); 79-81 D-54: +5 Connect card cells (D54-A1..A4), +6 Audio Keys cells (D54-B1..B5); 79-60: +11 Auth Health Connect cells (Soloist daemons per account); 84-09: soloist half of t/13_status_page.t (T-7/WR-05 over the REAL Backend::Soloist state()); the rest is t/core/13_status_page_core.t

# Test 1: Status.pm compiles
require_ok('Plugins::SpotOn::Status');
# ============================================================
# Tests 24-38: _collectDaemons paired/wsConnected/playing gate (Phase 82,
# T-7 -- ROADMAP Task 7, todos/pending/ispaired-heuristik-falschpositiv.md).
# Fake helpers are `local`-ized into DaemonManager::@HELPERS / Soloist::
# %PAIRED per case, so earlier/later tests keep seeing the module defaults
# (empty helper list, no paired macs) once each block exits.
#
# Force-load the three fake-helper stubs (and, via the SoloistDaemon stub
# file, Test::FakeSoloistWS) BEFORE the first `local %...::PAIRED = (...)`
# below -- the Soloist.pm stub's `our %PAIRED = ();` line runs at require
# time, and if that require happens lazily inside _collectDaemons' own
# `require Plugins::SpotOn::Soloist` (called for the first time from
# *inside* a `local`-ized block), it would stomp the localized value right
# back to empty. Same class of ordering bug as 82-01-SUMMARY's
# SimpleAsyncHTTP/AUTO_FIRE finding.
# ============================================================
require_ok('Plugins::SpotOn::Soloist');
require_ok('Plugins::SpotOn::Soloist::Control');
require_ok('Plugins::SpotOn::Unified::SoloistDaemon');
require_ok('Plugins::SpotOn::Unified::Daemon');
require_ok('Slim::Player::Playlist');
require_ok('Plugins::SpotOn::ProtocolHandler');
require Plugins::SpotOn::Unified::DaemonManager;   # 84-09: load the stub BEFORE the first `local @HELPERS` -- in the unsplit file the core cells above loaded it

# (a) paired + WS connected -> playing 1, both fields true.
{
    local @Plugins::SpotOn::Unified::DaemonManager::HELPERS = (
        Plugins::SpotOn::Unified::SoloistDaemon->new(
            mac => 'aa:bb:cc:dd:ee:f1', alive => 1, pid => 111, uptime => 5,
            connectEnabled => 1, streamPort => 9001, sessionHealth => undef,
            ws => Test::FakeSoloistWS->new(1),
        ),
    );
    local %Plugins::SpotOn::Soloist::PAIRED = ('aa:bb:cc:dd:ee:f1' => 1);

    my $daemons = Plugins::SpotOn::Status::_collectDaemons();
    my $d = $daemons->[0];
    is($d->{paired},      1, '_collectDaemons: paired+ws -> playing 1 (paired field)');
    is($d->{wsConnected}, 1, '_collectDaemons: paired+ws -> playing 1 (wsConnected field)');
    is($d->{playing},     1, '_collectDaemons: paired+ws -> playing 1');
}

# (b) paired + WS disconnected -> playing 0.
{
    local @Plugins::SpotOn::Unified::DaemonManager::HELPERS = (
        Plugins::SpotOn::Unified::SoloistDaemon->new(
            mac => 'aa:bb:cc:dd:ee:f2', alive => 1, pid => 112, uptime => 5,
            connectEnabled => 1, streamPort => 9002, sessionHealth => undef,
            ws => Test::FakeSoloistWS->new(0),
        ),
    );
    local %Plugins::SpotOn::Soloist::PAIRED = ('aa:bb:cc:dd:ee:f2' => 1);

    my $daemons = Plugins::SpotOn::Status::_collectDaemons();
    my $d = $daemons->[0];
    is($d->{paired},      1, '_collectDaemons: ws down -> playing 0 (still reports paired)');
    is($d->{wsConnected}, 0, '_collectDaemons: ws down -> playing 0 (wsConnected field)');
    is($d->{playing},     0, '_collectDaemons: ws down -> playing 0');
}

# (c) unpaired + WS connected -> playing 0.
{
    local @Plugins::SpotOn::Unified::DaemonManager::HELPERS = (
        Plugins::SpotOn::Unified::SoloistDaemon->new(
            mac => 'aa:bb:cc:dd:ee:f3', alive => 1, pid => 113, uptime => 5,
            connectEnabled => 1, streamPort => 9003, sessionHealth => undef,
            ws => Test::FakeSoloistWS->new(1),
        ),
    );
    local %Plugins::SpotOn::Soloist::PAIRED = ();

    my $daemons = Plugins::SpotOn::Status::_collectDaemons();
    my $d = $daemons->[0];
    is($d->{paired},      0, '_collectDaemons: unpaired -> playing 0 (paired field)');
    is($d->{wsConnected}, 1, '_collectDaemons: unpaired -> playing 0 (WS transport itself is still up)');
    is($d->{playing},     0, '_collectDaemons: unpaired -> playing 0');
}


# ============================================================
# 82-11 Task 3, WR-05: one pairing truth -- _collectDaemons asks
# Control->for_client($mac) first (eval-guarded like the existing
# isPairedForClient call above it) and only falls back to the filesystem
# when no Control is registered. None of the (a)-(d) cases above register
# a Control, so they already prove the fallback path (WR-05 Fall D) --
# this block only adds the cases where a Control IS registered.
# ============================================================

# (WR-05 Fall A) Control says paired, filesystem says not -- Control wins.
{
    local @Plugins::SpotOn::Unified::DaemonManager::HELPERS = (
        Plugins::SpotOn::Unified::SoloistDaemon->new(
            mac => 'aa:bb:cc:dd:ee:f5', alive => 1, pid => 115, uptime => 40,
            connectEnabled => 1, streamPort => 9005, sessionHealth => undef,
            ws => Test::FakeSoloistWS->new(1),
        ),
    );
    local %Plugins::SpotOn::Soloist::PAIRED = ();    # filesystem: NOT paired
    local %Plugins::SpotOn::Soloist::Control::CONTROLS = (
        'aa:bb:cc:dd:ee:f5' => Plugins::SpotOn::Soloist::Control->new(
            observed => { paired => 1, wsConnected => 1 },
        ),
    );

    my $daemons = Plugins::SpotOn::Status::_collectDaemons();
    my $d = $daemons->[0];
    is($d->{paired}, 1, "WR-05: Fall A -- Control says paired, filesystem says not -- Control wins");
}

# ============================================================
# 90.1-04 A1 (D-05): daemons[].account = { role, short } of a Soloist daemon. paired: the daemon's account key is the
# player's SpotOn account id (RESEARCH A1, Plugin::_getAccountId); guest: another key; unknown: no account in state().
# The 8-hex key and any full id never reach the entry (the JSON text is checked).
# ============================================================
{
    my ($KEY_OWN, $KEY_GUEST) = ('3f9a1c7e', '5d2b8e01');
    my $mk = sub {
        my ($mac, $account) = @_;
        return (
            helpers => [ Plugins::SpotOn::Unified::SoloistDaemon->new(
                mac => $mac, alive => 1, pid => 118, uptime => 5, connectEnabled => 1, streamPort => 9008,
                sessionHealth => undef, ws => Test::FakeSoloistWS->new(1),
            ) ],
            controls => { $mac => Plugins::SpotOn::Soloist::Control->new(
                observed => { paired => 1, wsConnected => 1, (defined $account ? (account => $account) : ()) },
            ) },
        );
    };
    my $entry = sub {
        my ($mac, $account) = @_;
        my %h = $mk->($mac, $account);
        local @Plugins::SpotOn::Unified::DaemonManager::HELPERS = @{ $h{helpers} };
        local %Plugins::SpotOn::Soloist::Control::CONTROLS = %{ $h{controls} };
        local %Plugins::SpotOn::Plugin::ACCT = ($mac => $KEY_OWN);
        return Plugins::SpotOn::Status::_collectDaemons()->[0];
    };

    my $mac = 'aa:bb:cc:dd:ee:a1';
    my $d = $entry->($mac, { key => $KEY_OWN, short => 'wxyz' });
    is_deeply($d->{account}, { role => 'paired', short => 'wxyz' }, '90.1-04 A1: the daemon account key equals the player\'s SpotOn account id -> paired, short copied');

    $d = $entry->($mac, { key => $KEY_GUEST, short => 'wxyz' });
    is_deeply($d->{account}, { role => 'guest', short => 'wxyz' }, '90.1-04 A1: another account key -> guest');
    my $json = JSON::PP->new->canonical->encode($d);
    unlike($json, qr/\Q$KEY_GUEST\E|\Q$KEY_OWN\E/, '90.1-04 A1: the JSON of the entry carries neither the daemon\'s 8-hex key nor the player\'s account id');
    like($json, qr/"account":\{"role":"guest","short":"wxyz"\}/, '90.1-04 A1: the JSON account object is { role, short } and nothing else');

    $d = $entry->($mac, undef);
    ok(exists $d->{account} && ref $d->{account} eq 'HASH', '90.1-04 A1: a Soloist daemon without an observed account still carries an account object');
    is_deeply($d->{account}, { role => 'unknown', short => undef }, '90.1-04 A1: no account in state() -> unknown, short null');
}

# (WR-05 Fall B) Control says NOT paired, filesystem says paired -- the
# live-observed divergence ("paired:1/wsConnected:1 in the filesystem
# signal, daemon not paired in the ring" per 82-VERIFICATION.md). playing
# is gated by the SAME truth that blocks requests.
{
    local @Plugins::SpotOn::Unified::DaemonManager::HELPERS = (
        Plugins::SpotOn::Unified::SoloistDaemon->new(
            mac => 'aa:bb:cc:dd:ee:f6', alive => 1, pid => 116, uptime => 40,
            connectEnabled => 1, streamPort => 9006, sessionHealth => undef,
            ws => Test::FakeSoloistWS->new(1),
        ),
    );
    local %Plugins::SpotOn::Soloist::PAIRED = ('aa:bb:cc:dd:ee:f6' => 1);    # filesystem: paired
    local %Plugins::SpotOn::Soloist::Control::CONTROLS = (
        'aa:bb:cc:dd:ee:f6' => Plugins::SpotOn::Soloist::Control->new(
            observed => { paired => 0, wsConnected => 1 },
        ),
    );

    my $daemons = Plugins::SpotOn::Status::_collectDaemons();
    my $d = $daemons->[0];
    is($d->{paired},  0, "WR-05: Fall B -- Control says NOT paired, filesystem says paired -- Control wins");
    is($d->{playing}, 0, "WR-05: Fall B -- playing gated by the same Control truth that blocks requests");
}

# (WR-05 Fall C) Control registered but observed.paired undefined (no
# auth_state yet) -- an undefined observation is not a statement; the
# filesystem value passes through.
{
    local @Plugins::SpotOn::Unified::DaemonManager::HELPERS = (
        Plugins::SpotOn::Unified::SoloistDaemon->new(
            mac => 'aa:bb:cc:dd:ee:f7', alive => 1, pid => 117, uptime => 8,
            connectEnabled => 1, streamPort => 9007, sessionHealth => undef,
            ws => Test::FakeSoloistWS->new(1),
        ),
    );
    local %Plugins::SpotOn::Soloist::PAIRED = ('aa:bb:cc:dd:ee:f7' => 1);    # filesystem: paired
    local %Plugins::SpotOn::Soloist::Control::CONTROLS = (
        'aa:bb:cc:dd:ee:f7' => Plugins::SpotOn::Soloist::Control->new(
            observed => { wsConnected => 1 },    # paired: not yet observed
        ),
    );

    my $daemons = Plugins::SpotOn::Status::_collectDaemons();
    my $d = $daemons->[0];
    is($d->{paired}, 1, "WR-05: Fall C -- Control's paired is undefined -- filesystem value passes through");
}

# (WR-05 Fall D) No Control registered for this mac -- filesystem and
# _ws->connected are read exactly as before. Cases (a)-(d) above already
# prove this (none of them register a Control); this is a lightweight,
# explicitly-labeled confirmation alongside them.
{
    local @Plugins::SpotOn::Unified::DaemonManager::HELPERS = (
        Plugins::SpotOn::Unified::SoloistDaemon->new(
            mac => 'aa:bb:cc:dd:ee:f9', alive => 1, pid => 119, uptime => 40,
            connectEnabled => 1, streamPort => 9009, sessionHealth => undef,
            ws => Test::FakeSoloistWS->new(1),
        ),
    );
    local %Plugins::SpotOn::Soloist::PAIRED = ('aa:bb:cc:dd:ee:f9' => 1);
    # No Control registered for this mac -- %CONTROLS stays at its default.

    my $daemons = Plugins::SpotOn::Status::_collectDaemons();
    my $d = $daemons->[0];
    is($d->{paired}, 1, "WR-05: Fall D -- no Control registered -- filesystem value used, same as cases (a)-(d)");
}

# (WR-05 Fall E) Control's wsConnected wins over a connected socket stub --
# the field that gates the display is the same one that blocks requests.
{
    local @Plugins::SpotOn::Unified::DaemonManager::HELPERS = (
        Plugins::SpotOn::Unified::SoloistDaemon->new(
            mac => 'aa:bb:cc:dd:ee:f8', alive => 1, pid => 118, uptime => 40,
            connectEnabled => 1, streamPort => 9008, sessionHealth => undef,
            ws => Test::FakeSoloistWS->new(1),    # socket stub itself reports connected
        ),
    );
    local %Plugins::SpotOn::Soloist::PAIRED = ('aa:bb:cc:dd:ee:f8' => 1);
    local %Plugins::SpotOn::Soloist::Control::CONTROLS = (
        'aa:bb:cc:dd:ee:f8' => Plugins::SpotOn::Soloist::Control->new(
            observed => { paired => 1, wsConnected => 0 },    # Control says the transport is down
        ),
    );

    my $daemons = Plugins::SpotOn::Status::_collectDaemons();
    my $d = $daemons->[0];
    is($d->{wsConnected}, 0, "WR-05: Fall E -- Control's wsConnected wins over a connected socket stub");
}


# ============================================================
# 79-60 Task 3 (forum #333 B): the Auth Health "Connect" row under Soloist. A
# SoloistDaemon has no _accountId (SoloistDaemon.pm: on purpose), so the row is
# taken from the Soloist daemons of the players whose account is this account,
# and connectActive names the player whose Control is in a Connect session.
# ============================================================
{
    no warnings 'redefine', 'once';
    require Plugins::SpotOn::Unified::SoloistDaemon;
    my $prefs = Slim::Utils::Prefs::preferences('plugin.spoton');
    $prefs->set(accounts => { fixtureAcct1 => {}, fixtureAcct2 => {} });
    my ($A1, $A2, $B1) = ('02:00:00:00:60:01', '02:00:00:00:60:02', '02:00:00:00:60:03');
    local %Plugins::SpotOn::Plugin::ACCT = ($A1 => 'fixtureAcct1', $A2 => 'fixtureAcct1', $B1 => 'fixtureAcct2');
    local *Test::FakeStatusClient::name = sub { 'Player-' . substr($_[0]->{mac}, -2) };
    my $SD = 'Plugins::SpotOn::Unified::SoloistDaemon';
    local @Plugins::SpotOn::Unified::DaemonManager::HELPERS = (
        $SD->new(mac => $A1, alive => 1, pid => 4101, uptime => 65),
        $SD->new(mac => $A2, alive => 1, pid => 4102, uptime => 30),
        $SD->new(mac => $B1, alive => 1, pid => 4201, uptime => 10),
    );
    my $C = 'Plugins::SpotOn::Soloist::Control';
    local %Plugins::SpotOn::Soloist::Control::CONTROLS = ($A1 => $C->new(mode => 'browse'), $A2 => $C->new(mode => 'connect'), $B1 => $C->new(mode => 'browse'));

    my $c1 = (eval { Plugins::SpotOn::Status::_collectAuthHealth('fixtureAcct1') } || {})->{connect} || {};
    is($c1->{alive}, 1, '79-60: two alive Soloist daemons of account 1 => connect.alive 1 (was 0: no _accountId match)');
    ok(defined $c1->{pid} && ($c1->{pid} == 4101 || $c1->{pid} == 4102), "79-60: connect.pid is one of the account's live daemons");
    is($c1->{players}, 2, "79-60: connect.players counts the account's live daemons");
    is($c1->{connectActive}, 'Player-02', '79-60: connectActive names the player in a Connect session (player name, not mac)');
    is_deeply([ sort keys %$c1 ], [ sort qw(alive pid uptime players connectActive) ], '79-60: connect keys alive pid uptime players connectActive (no username, no mac key)');

    my $c2 = (eval { Plugins::SpotOn::Status::_collectAuthHealth('fixtureAcct2') } || {})->{connect} || {};
    is($c2->{players}, 1, '79-60: account 2 counts only its own player');
    is($c2->{connectActive}, '', '79-60: account 2 has no Connect session => connectActive ""');
    is($c2->{pid}, 4201, '79-60: account 2 reports its own daemon');

    $_->{alive} = 0 for @Plugins::SpotOn::Unified::DaemonManager::HELPERS;
    my $c3 = (eval { Plugins::SpotOn::Status::_collectAuthHealth('fixtureAcct1') } || {})->{connect} || {};
    is($c3->{alive}, 0, '79-60: no daemon alive => connect.alive 0 as before');
    is($c3->{players}, 0, '79-60: no daemon alive => players 0');
    is($c3->{connectActive}, '', '79-60: no daemon alive => no Connect player');
}

# ============================================================
# 79-81 D-54 (a), forum #347: under Soloist every player card showed "Connect: No".
# SoloistDaemon declares _connectEnabled (SoloistDaemon.pm:99) and never sets it, so
# `$helper->_connectEnabled ? 1 : 0` was always 0. A helper with no flag of its own
# now shows the player's effective pref, per player first, else the global one (the
# expression of DaemonManager::_isConnectEnabled); a helper that carries its own flag
# (the librespot daemon) keeps showing it. Fake helper shaped like the real SoloistDaemon:
# no connectEnabled argument at all, so _connectEnabled is undef.
# ============================================================
{
    my $prefs = Slim::Utils::Prefs::preferences('plugin.spoton');
    my $SD = 'Plugins::SpotOn::Unified::SoloistDaemon';
    my $LD = 'Plugins::SpotOn::Unified::Daemon';
    my $card = sub {   # -> connectEnabled of the single fake helper
        my ($helper) = @_;
        local @Plugins::SpotOn::Unified::DaemonManager::HELPERS = ($helper);
        return Plugins::SpotOn::Status::_collectDaemons()->[0]{connectEnabled};
    };
    my $setpref = sub {   # <mac> <player value|undef> <global value|undef>
        my ($mac, $pv, $gv) = @_;
        $prefs->client(Test::FakeStatusClient->new($mac))->set(enableSpotifyConnect => $pv);
        $prefs->set(enableSpotifyConnect => $gv);
    };

    # D54-A1: per-player '1' -> 1 (RED on HEAD: the card read 0)
    my $mA1 = 'aa:bb:cc:dd:ee:d1';
    $setpref->($mA1, '1', undef);
    is($card->($SD->new(mac => $mA1, alive => 1, pid => 71, uptime => 5)), 1,
        "D54-A1 (D-54, forum #347): Soloist helper without a flag of its own, per-player enableSpotifyConnect '1' -> card 1");

    # D54-A2: per-player '0' beats the global '1'
    my $mA2 = 'aa:bb:cc:dd:ee:d2';
    $setpref->($mA2, '0', '1');
    is($card->($SD->new(mac => $mA2, alive => 1, pid => 72, uptime => 5)), 0,
        "D54-A2 (D-54): per-player '0', global '1' -> card 0 (the per-player value wins)");

    # D54-A3: per-player unset -> the global one
    my $mA3 = 'aa:bb:cc:dd:ee:d3';
    $setpref->($mA3, undef, '1');
    is($card->($SD->new(mac => $mA3, alive => 1, pid => 73, uptime => 5)), 1,
        "D54-A3 (D-54): per-player unset, global '1' -> card 1");
    $setpref->($mA3, undef, '0');
    is($card->($SD->new(mac => $mA3, alive => 1, pid => 73, uptime => 5)), 0,
        "D54-A3 (D-54): per-player unset, global '0' -> card 0");

    # D54-A4: a helper with its own flag keeps it (librespot daemon started without --enable-connect)
    my $mA4 = 'aa:bb:cc:dd:ee:d4';
    $setpref->($mA4, '1', '1');
    is($card->($LD->new(mac => $mA4, alive => 1, pid => 74, uptime => 5, connectEnabled => 0)), 0,
        "D54-A4 (D-54): librespot helper with connectEnabled 0 while the per-player pref reads '1' -> card 0 (its own flag)");

    $setpref->($_, undef, undef) for ($mA1, $mA2, $mA3, $mA4);
}

# ============================================================
# 79-81 D-54 (b), GH #188: "Audio Keys: Denied" stayed under Soloist. The cache key
# spoton_audiokey_state_<acct> holds a permanent 'denied' from earlier librespot use and
# only the librespot path clears it. Under a non-librespot backend (DaemonManager's own
# condition, backendName() ne 'librespot', DaemonManager.pm:2631) the row reads
# not_used; under librespot the raw cache state shows as before. The plant is unit level:
# no LMS command writes the plugin cache. Status.pm never deletes the key.
# ============================================================
{
    my $KEY   = 'spoton_audiokey_state_fixtureAcct1';
    my $cache = Slim::Utils::Cache->new;
    my $state = sub { return ((eval { Plugins::SpotOn::Status::_collectAuthHealth('fixtureAcct1') } || {})->{audioKey} || {})->{state} };

    # D54-B1 (RED on HEAD: the raw 'denied' showed): soloist + planted 'denied' -> not_used
    $cache->set($KEY, 'denied');
    {
        local $Plugins::SpotOn::Unified::DaemonManager::BACKEND = 'soloist';
        is($state->(), 'not_used', "D54-B1 (D-54, GH #188): backend soloist, a planted 'denied' -> not_used");
    }

    # D54-B2: librespot + the same planted 'denied' -> denied (the raw cache, unchanged)
    {
        local $Plugins::SpotOn::Unified::DaemonManager::BACKEND = 'librespot';
        is($state->(), 'denied', "D54-B2 (D-54): backend librespot, the same planted 'denied' -> denied");
    }

    # D54-B4: Status.pm never deletes the key, so a switch back to librespot shows the stored state
    {
        local $Plugins::SpotOn::Unified::DaemonManager::BACKEND = 'soloist';
        $state->();
        is($cache->get($KEY), 'denied', "D54-B4 (D-54): the cache still holds 'denied' after the soloist read");
    }

    # D54-B5: a DaemonManager that answers no backend (undef, as every stub without backendName) -> the raw cache
    {
        local $Plugins::SpotOn::Unified::DaemonManager::BACKEND = undef;
        is($state->(), 'denied', "D54-B5 (D-54): no backend name (undef) -> the raw cache state as before");
    }

    # D54-B3: key unset
    $cache->remove($KEY);
    {
        local $Plugins::SpotOn::Unified::DaemonManager::BACKEND = 'soloist';
        is($state->(), 'not_used', "D54-B3 (D-54): backend soloist, key unset -> not_used");
    }
    {
        local $Plugins::SpotOn::Unified::DaemonManager::BACKEND = 'librespot';
        is($state->(), 'ok', "D54-B3 (D-54): backend librespot, key unset -> ok (today's default)");
    }
}

# ============================================================
# 94-02 (CONN-01, D-04/D-05): the lazy-idle entry next to a REAL Soloist role. The decision
# (connected, non-slave, paired, Connect off, no registered helper; no entry for a Connect-on,
# unpaired, unknown or slave player) is DaemonManager->lazyIdleFor and is proven against the real
# module in t/soloist/94_lazy_daemon_soloist.t; the stub here answers per mac (%LAZY). These cells
# pin what Status.pm and the diagnostic bundle do with it when a Soloist helper is registered too.
# ============================================================
{
    no warnings 'redefine', 'once';
    require Plugins::SpotOn::Unified::SoloistDaemon;
    my $prefs = Slim::Utils::Prefs::preferences('plugin.spoton');
    $prefs->set(accounts => { fixtureAcct1 => {}, fixtureAcct2 => {} });
    my ($LZ, $RUN, $LZ2) = ('02:00:00:00:94:11', '02:00:00:00:94:12', '02:00:00:00:94:13');
    local *Test::FakeStatusClient::name = sub { 'Player-' . substr($_[0]->{mac}, -2) };
    local @Slim::Player::Client::CLIENTS = map { Test::FakeStatusClient->new($_) } ($LZ, $RUN, $LZ2);
    local %Plugins::SpotOn::Unified::DaemonManager::LAZY = ($LZ => 1, $LZ2 => 1);
    local %Plugins::SpotOn::Plugin::ACCT = ($LZ => 'fixtureAcct1', $RUN => 'fixtureAcct2', $LZ2 => 'fixtureAcct1');
    local %Plugins::SpotOn::Soloist::PAIRED = ($RUN => 1);
    my $C = 'Plugins::SpotOn::Soloist::Control';
    local %Plugins::SpotOn::Soloist::Control::CONTROLS = ($RUN => $C->new(mode => 'browse', observed => { paired => 1, wsConnected => 1 }));
    local @Plugins::SpotOn::Unified::DaemonManager::HELPERS = (
        Plugins::SpotOn::Unified::SoloistDaemon->new(mac => $RUN, alive => 1, pid => 9412, uptime => 30, connectEnabled => 1, streamPort => 9100, ws => Test::FakeSoloistWS->new(1)),
    );

    my $daemons = Plugins::SpotOn::Status::_collectDaemons();
    my @lazy = grep { $_->{lazyIdle} } @$daemons;
    is_deeply([ sort map { $_->{mac} } @lazy ], [ sort ($LZ, $LZ2) ], '94-02 D-05: one lazyIdle entry per lazy player next to a real Soloist helper entry');
    my ($run) = grep { $_->{mac} eq $RUN } @$daemons;
    ok($run && !exists $run->{lazyIdle} && $run->{alive} == 1 && $run->{pid} == 9412, '94-02 D-05: the running Soloist daemon keeps its own entry, unmarked');
    my $enc = JSON::PP->new->canonical->encode($lazy[0]);
    ok(!defined $lazy[0]{account} && $enc !~ /fixtureAcct|"short"|"role"/, '94-02 T-94-03: the lazy entry exposes no account id, role or short id in the status JSON');

    # per-account Connect row, Soloist role (authHealthListsPlayers): all-lazy account neutral, running account plain
    my $conn = sub { return (eval { Plugins::SpotOn::Status::_collectAuthHealth($_[0]) } || {})->{connect} };
    is_deeply($conn->('fixtureAcct1'), { alive => 0, pid => 0, uptime => 0, lazyIdle => 1 },
        '94-02 D-04: an account whose only players are lazy-idle (two of them) reads connect.lazyIdle 1, no alarm field');
    is_deeply([ sort keys %{ $conn->('fixtureAcct2') } ], [ sort qw(alive pid uptime players connectActive) ],
        '94-02 D-04: an account with a running Soloist daemon keeps the plain keys, no lazyIdle');
    is($conn->('fixtureAcct2')->{alive}, 1, '94-02 D-04: ... and reads alive 1');

    # the diagnostic bundle: Settings.pm::_collectStatus prints one Daemons: line per entry; run the real loop text
    open(my $sfh, '<', "$project_dir/Plugins/SpotOn/Settings.pm") or die "Settings.pm: $!";
    my $setsrc = do { local $/; <$sfh> };
    close $sfh;
    my ($loop) = $setsrc =~ /(        for my \$d \(\@\{ \$all->\{daemons\} \|\| \[\] \}\) \{\n.*?\n        \}\n)/s;
    ok(defined $loop && $loop =~ /lazyIdle=/, '94-02 Advisory 2: the Daemons: loop of _collectStatus carries a lazyIdle= field');
    my @status;
    my $all = { daemons => $daemons };
    eval $loop;    ## no critic -- the real loop text over the real collector output
    diag("loop eval: $@") if $@;
    my ($lzLine)  = grep { /\| \Q$LZ\E / } @status;
    my ($runLine) = grep { /\| \Q$RUN\E / } @status;
    like($lzLine // '', qr/ alive=0 pid=0 .* lazyIdle=1(?: |\z)/, '94-02 Advisory 2: a lazy player reads lazyIdle=1 (alive=0 pid=0) in the pasted diagnostic, not as a plain dead daemon');
    like($runLine // '', qr/ alive=1 pid=9412 .* lazyIdle=0(?: |\z)/, '94-02 Advisory 2: a running daemon reads lazyIdle=0');
    unlike($lzLine // '', qr/fixtureAcct|account=(?!-)/, '94-02 T-94-03: the lazy line carries no account id (account=-)');
}
