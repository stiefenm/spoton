#!/usr/bin/perl
use strict;
use warnings;
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Cwd qw(abs_path);

# Resolve project root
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
# JSON::XS is an XS module bundled by LMS but not available in the test env.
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
use constant TRACK_META_FORMAT => 2;   # 79-43: the format marker of the real module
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
require Slim::Control::Request;

# ============================================================
# Load ProtocolHandler.pm
# ============================================================
require_ok('Plugins::SpotOn::ProtocolHandler') or BAIL_OUT("Failed to load ProtocolHandler.pm");

# ============================================================
# Mock client object
# ============================================================
{
    package MockClient;
    use overload '""' => sub { ${$_[0]} };
    sub new { my $id = $_[1] // 'player1'; bless \$id, $_[0] }
    sub id { ${$_[0]} }
    sub can { return 0 }
    sub master { $_[0] }
    sub playingSong { undef }
    sub currentPlaylistUpdateTime { 1 }
}

# ============================================================
# Test A: TTL grep gate — Plugin.pm must NOT have 3600 TTL cache-set lines
# D-02: unified 7-day TTL requires 604800, not 3600
# ============================================================
subtest 'TTL grep gate: Plugin.pm' => sub {
    my $plugin_file = "$project_dir/Plugins/SpotOn/Plugin.pm";
    open(my $fh, '<', $plugin_file) or BAIL_OUT("Cannot read Plugin.pm: $!");
    my @matches;
    while (my $line = <$fh>) {
        chomp $line;
        next if $line =~ /^\s*#/;    # skip comment lines
        # Match cache->set(..., 3600) pattern
        push @matches, "$.: $line" if $line =~ /},\s*3600\s*\)/;
    }
    close($fh);
    is(scalar @matches, 0,
        "D-02: Plugin.pm has no cache->set with 3600 TTL (found: " . scalar(@matches) . " line(s): " . join('; ', @matches) . ")");
};

# ============================================================
# Test B: TTL grep gate — DontStopTheMusic.pm must NOT have 3600 TTL cache-set lines
# D-02: unified 7-day TTL
# ============================================================
subtest 'TTL grep gate: DontStopTheMusic.pm' => sub {
    my $dstm_file = "$project_dir/Plugins/SpotOn/DontStopTheMusic.pm";
    open(my $fh, '<', $dstm_file) or BAIL_OUT("Cannot read DontStopTheMusic.pm: $!");
    my @matches;
    while (my $line = <$fh>) {
        chomp $line;
        next if $line =~ /^\s*#/;    # skip comment lines
        push @matches, "$.: $line" if $line =~ /},\s*3600\s*\)/;
    }
    close($fh);
    is(scalar @matches, 0,
        "D-02: DontStopTheMusic.pm has no cache->set with 3600 TTL (found: " . scalar(@matches) . " line(s): " . join('; ', @matches) . ")");
};

# ============================================================
# Test C: TTL grep gate — Connect.pm spoton_meta_ cache sets use 604800
# D-02: all cache-set call sites must use 7-day TTL
# ============================================================
subtest 'TTL grep gate: Connect.pm cache set' => sub {
    my $connect_file = "$project_dir/Plugins/SpotOn/Connect.pm";
    open(my $fh, '<', $connect_file) or BAIL_OUT("Cannot read Connect.pm: $!");
    my @cache_set_lines;
    my $in_spoton_meta_block = 0;
    while (my $line = <$fh>) {
        chomp $line;
        next if $line =~ /^\s*#/;
        if ($line =~ /spoton_meta_/) {
            $in_spoton_meta_block = 1;
        }
        if ($in_spoton_meta_block && $line =~ /},\s*(\d+)\s*\)/) {
            push @cache_set_lines, { line_no => $., ttl => $1, text => $line };
            $in_spoton_meta_block = 0;
        }
    }
    close($fh);

    # If there are spoton_meta_ cache sets, all must use 604800
    my @bad = grep { $_->{ttl} != 604800 } @cache_set_lines;
    is(scalar @bad, 0,
        "D-02: Connect.pm spoton_meta_ cache sets all use 604800 TTL (bad TTL lines: " . scalar(@bad) . ")");
};

# ============================================================
# Test D: Connect.pm cache persistence has spotifyUri field
# D-01: Connect _fetchTrackMetadata must store spotifyUri for replay translation
# ============================================================
subtest 'Connect cache persistence has spotifyUri' => sub {
    my $connect_file = "$project_dir/Plugins/SpotOn/Connect.pm";
    open(my $fh, '<', $connect_file) or BAIL_OUT("Cannot read Connect.pm: $!");
    my @matches;
    while (my $line = <$fh>) {
        chomp $line;
        next if $line =~ /^\s*#/;
        push @matches, $. if $line =~ /spotifyUri/;
    }
    close($fh);
    cmp_ok(scalar @matches, '>=', 1,
        "D-01: Connect.pm contains at least one 'spotifyUri' reference in non-comment lines (found: " . scalar(@matches) . ")");
};

# ============================================================
# Test E: getMetadataFor returns cached Browse metadata
# STR-03: NowPlaying display relies on cache lookup
# ============================================================
subtest 'getMetadataFor returns cached Browse metadata' => sub {
    use Digest::MD5 qw(md5_hex);

    my $browse_url = 'spoton://track:ABC123';
    my $cache_key  = 'spoton_meta_' . md5_hex($browse_url);

    # Clear cache state and set a known entry
    Slim::Utils::Cache->new->clear();
    Slim::Utils::Cache->new->set($cache_key, {
        _spoton_fmt => 2,   # 79-43 (D-33 FULL-3 CR-01): a record in the current format
        title    => 'Test Track',
        artist   => 'Test Artist',
        album    => 'Test Album',
        duration => 240,
        cover    => 'https://example.com/cover.jpg',
        icon     => 'https://example.com/cover.jpg',
        bitrate  => '320k',
        type     => 'OGG (Spotify Browse)',
    }, 604800);

    my $client = MockClient->new('player_hist');
    my $result = Plugins::SpotOn::ProtocolHandler->getMetadataFor($client, $browse_url);

    ok(defined $result, 'getMetadataFor returns defined result for cached Browse URL');
    ok(ref $result eq 'HASH', 'getMetadataFor returns a hash ref');
    ok($result->{title}, 'Returned metadata has title field');
    ok($result->{cover}, 'Returned metadata has cover field');
    # type and bitrate may be overridden by _typeString/_bitrateForClient — just check hash is non-empty
    ok(scalar keys %$result > 0, 'Returned hash is non-empty');
};

# ============================================================
# Test F: getMetadataFor returns placeholder on cache miss
# D-03: cache miss returns placeholder, not empty hashref
# ============================================================
subtest 'getMetadataFor returns placeholder on cache miss' => sub {
    Slim::Utils::Cache->new->clear();

    my $client = MockClient->new('player_miss');
    my $result = Plugins::SpotOn::ProtocolHandler->getMetadataFor($client, 'spoton://track:NOTCACHED');

    ok(defined $result, 'Cache miss returns defined result');
    ok(ref $result eq 'HASH', 'Cache miss returns a hash ref');
    ok(defined $result->{cover}, 'Cache miss returns result with cover field (placeholder)');
    is($result->{cover}, '/html/images/cover.png', 'Placeholder cover is generic LMS fallback artwork');
    ok(scalar keys %$result > 0, 'Placeholder hash is non-empty (not bare {})');
};

# ============================================================
# Test G: Connect URL with spotifyUri in cache returns metadata with play field
# D-06, D-07: Connect-to-Browse URL translation
# ============================================================
subtest 'Connect URL with spotifyUri in cache returns metadata with play field' => sub {
    use Digest::MD5 qw(md5_hex);

    my $connect_url = 'spoton://connect-20260604-120000';
    my $cache_key   = 'spoton_meta_' . md5_hex($connect_url);

    Slim::Utils::Cache->new->clear();
    Slim::Utils::Cache->new->set($cache_key, {
        _spoton_fmt => 2,   # 79-43 (D-33 FULL-3 CR-01): a record in the current format
        title      => 'Connect Track',
        artist     => 'Connect Artist',
        album      => 'Connect Album',
        duration   => 180,
        cover      => 'https://example.com/connect_cover.jpg',
        icon       => 'https://example.com/connect_cover.jpg',
        bitrate    => '320k',
        type       => 'OGG (Spotify Connect)',
        spotifyUri => 'spotify:track:XYZ789',
    }, 604800);

    my $client = MockClient->new('player_connect');
    my $result = Plugins::SpotOn::ProtocolHandler->getMetadataFor($client, $connect_url);

    ok(defined $result, 'Connect URL with spotifyUri returns defined result');
    ok(ref $result eq 'HASH', 'Connect URL returns hash ref');
    ok(defined $result->{play}, 'Connect translation returns result with play field');
    like($result->{play}, qr{spoton://track:XYZ789}, 'play field contains Browse URL with correct track ID');
};

# ============================================================
# Test H: D-05 debounce prevents duplicate fetch
# When $_pendingRefetch is set for a URL, getMetadataFor must not fire another API call
# ============================================================
subtest 'Debounce prevents duplicate fetch on cache miss' => sub {
    Slim::Utils::Cache->new->clear();
    $Plugins::SpotOn::API::SpClient::mock_track = undef;

    # Track call count via a local counter
    my $call_count = 0;
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::API::SpClient::getTrack = sub {
            $call_count++;
            # Don't invoke callback — simulates in-flight request
        };

        # Set debounce flag directly — simulates an already-in-flight request
        $Plugins::SpotOn::ProtocolHandler::_pendingRefetch{'spoton://track:DEBOUNCE'} = 1;

        my $client = MockClient->new('player_debounce');
        my $result = Plugins::SpotOn::ProtocolHandler->getMetadataFor($client, 'spoton://track:DEBOUNCE');

        is($call_count, 0, 'D-05: no API call when debounce flag is set');
        ok(defined $result->{cover}, 'Still returns placeholder when debounced');

        # Clean up
        delete $Plugins::SpotOn::ProtocolHandler::_pendingRefetch{'spoton://track:DEBOUNCE'};
    }
};

# ============================================================
# Test I: async re-fetch populates cache and fires newmetadata notification
# D-03: callback populates cache; notifyFromArray fires for NowPlaying refresh
# ============================================================
subtest 'Async re-fetch populates cache and fires newmetadata' => sub {
    use Digest::MD5 qw(md5_hex);

    Slim::Utils::Cache->new->clear();
    $Slim::Control::Request::notify_count = 0;

    # Set mock_track so API::SpClient->getTrack returns metadata synchronously
    $Plugins::SpotOn::API::SpClient::mock_track = {
        name       => 'Async Track',
        artists    => [{ name => 'Async Artist' }],
        album      => { name => 'Async Album', images => [{ url => 'https://example.com/img.jpg', width => 640 }], release_date => '2021-03-19' },
        duration_ms => 210000,
    };

    my $url = 'spoton://track:ASYNCTEST';
    my $client = MockClient->new('player_async');

    # Call getMetadataFor — triggers _asyncRefetch which calls getTrack (sync stub)
    my $result = Plugins::SpotOn::ProtocolHandler->getMetadataFor($client, $url);

    # Placeholder returned immediately
    ok(defined $result, 'Returns defined result (placeholder) while re-fetch fires');

    # After getTrack callback ran (synchronously in stub), cache should be populated
    my $cache_key = 'spoton_meta_' . md5_hex($url);
    my $cached = Slim::Utils::Cache->new->get($cache_key);

    ok(defined $cached, 'Cache populated after async re-fetch callback');
    is($cached->{title}, 'Async Track', 'Cached title matches API response');
    is($cached->{artist}, 'Async Artist', 'Cached artist matches API response');
    is($cached->{year}, '2021', 'Cached year extracted from album.release_date');
    cmp_ok($Slim::Control::Request::notify_count, '>=', 1, 'notifyFromArray fired after re-fetch');

    # Clean up mock
    $Plugins::SpotOn::API::SpClient::mock_track = undef;
};

# ============================================================
# Test J: D-07 Connect URL returns Browse mode label, not Connect
# Type string must say "Browse" for translated Connect history tracks
# ============================================================
subtest 'Connect URL returns Browse mode label not Connect' => sub {
    use Digest::MD5 qw(md5_hex);

    my $connect_url = 'spoton://connect-20260604-130000';
    my $cache_key   = 'spoton_meta_' . md5_hex($connect_url);

    Slim::Utils::Cache->new->clear();
    Slim::Utils::Cache->new->set($cache_key, {
        _spoton_fmt => 2,   # 79-43 (D-33 FULL-3 CR-01): a record in the current format
        title      => 'Another Connect Track',
        artist     => 'Another Artist',
        album      => 'Another Album',
        duration   => 200,
        cover      => 'https://example.com/another.jpg',
        icon       => 'https://example.com/another.jpg',
        bitrate    => '320k',
        type       => 'OGG (Spotify Connect)',
        spotifyUri => 'spotify:track:BROWSE01',
    }, 604800);

    my $client = MockClient->new('player_d07');
    my $result = Plugins::SpotOn::ProtocolHandler->getMetadataFor($client, $connect_url);

    ok(defined $result, 'D-07: Connect URL translation returns result');
    # type field should contain Browse (not Connect) — D-07 invisible translation
    if (defined $result->{type}) {
        unlike($result->{type}, qr/Connect/, 'D-07: type field does NOT contain "Connect"');
        # 79-67 (user decision 2026-10-31 "An Material anpassen"): type is the short
        # LMS-side codec; the Browse/Connect mode moved into the track info item
        like($result->{type}, qr/\A(?:FLAC|PCM|MP3|OGG)\z/, 'D-07 (79-67): type field is the short codec');
        my $line = eval { Plugins::SpotOn::Plugin->_formatLineFor($client, $connect_url) } // '';
        like($line, qr/, SpotOn Browse\z/, 'D-07 (79-67): the track info label of a history entry that is not playing says "SpotOn Browse"');
    } else {
        pass('D-07: type field not set (no client-resolved type in test env)');
    }
};

# ============================================================
# Test K: COMPAT-03 — HTTP track URL canonicalizes to spoton://track:ID cache key
# ============================================================
subtest 'COMPAT-03: HTTP track URL canonicalizes to spoton:// cache key' => sub {
    use Digest::MD5 qw(md5_hex);

    my $browse_url = 'spoton://track:ABC123';
    my $cache_key  = 'spoton_meta_' . md5_hex($browse_url);

    Slim::Utils::Cache->new->clear();
    Slim::Utils::Cache->new->set($cache_key, {
        _spoton_fmt => 2,   # 79-43 (D-33 FULL-3 CR-01): a record in the current format
        title    => 'HTTP Canon Track',
        artist   => 'HTTP Canon Artist',
        album    => 'HTTP Canon Album',
        duration => 200,
        cover    => 'https://example.com/httpcanon.jpg',
        icon     => 'https://example.com/httpcanon.jpg',
        bitrate  => '320k',
        type     => 'OGG (Spotify Browse)',
    }, 604800);

    my $client   = MockClient->new('player_http_canon');
    my $http_url = 'http://127.0.0.1:39755/track/ABC123';
    my $result   = Plugins::SpotOn::ProtocolHandler->getMetadataFor($client, $http_url);

    ok(defined $result, 'COMPAT-03: getMetadataFor returns defined result for daemon HTTP track URL');
    is($result->{title}, 'HTTP Canon Track',
        'COMPAT-03: daemon HTTP /track/{ID} URL hits the cache entry keyed under spoton://track:{ID}');
};

# ============================================================
# Test L: COMPAT-03 — query-string tolerance (?start_position=N, Pitfall 2)
# ============================================================
subtest 'COMPAT-03: HTTP track URL with ?start_position= still hits cache' => sub {
    use Digest::MD5 qw(md5_hex);

    my $browse_url = 'spoton://track:ABC123';
    my $cache_key  = 'spoton_meta_' . md5_hex($browse_url);

    Slim::Utils::Cache->new->clear();
    Slim::Utils::Cache->new->set($cache_key, {
        _spoton_fmt => 2,   # 79-43 (D-33 FULL-3 CR-01): a record in the current format
        title    => 'Seek Canon Track',
        artist   => 'Seek Canon Artist',
        album    => 'Seek Canon Album',
        duration => 200,
        cover    => 'https://example.com/seekcanon.jpg',
        icon     => 'https://example.com/seekcanon.jpg',
        bitrate  => '320k',
        type     => 'OGG (Spotify Browse)',
    }, 604800);

    my $client   = MockClient->new('player_seek_canon');
    my $http_url = 'http://127.0.0.1:39755/track/ABC123?start_position=30';
    my $result   = Plugins::SpotOn::ProtocolHandler->getMetadataFor($client, $http_url);

    ok(defined $result, 'COMPAT-03: getMetadataFor returns defined result with seek query string');
    is($result->{title}, 'Seek Canon Track',
        'COMPAT-03 Pitfall 2: ?start_position=N suffix does not break canonicalization');
};

# ============================================================
# Test M: COMPAT-03 — episode canonicalization
# ============================================================
subtest 'COMPAT-03: HTTP episode URL canonicalizes to spoton://episode:ID cache key' => sub {
    use Digest::MD5 qw(md5_hex);

    my $browse_url = 'spoton://episode:XYZ789';
    my $cache_key  = 'spoton_meta_' . md5_hex($browse_url);

    Slim::Utils::Cache->new->clear();
    Slim::Utils::Cache->new->set($cache_key, {
        _spoton_fmt => 2,   # 79-43 (D-33 FULL-3 CR-01): a record in the current format
        title    => 'Episode Canon',
        artist   => 'Podcast',
        album    => '',
        duration => 1800,
        cover    => 'https://example.com/epcanon.jpg',
        icon     => 'https://example.com/epcanon.jpg',
        bitrate  => '320k',
        type     => 'OGG (Spotify Browse)',
    }, 604800);

    my $client   = MockClient->new('player_episode_canon');
    my $http_url = 'http://127.0.0.1:39755/episode/XYZ789';
    my $result   = Plugins::SpotOn::ProtocolHandler->getMetadataFor($client, $http_url);

    ok(defined $result, 'COMPAT-03: getMetadataFor returns defined result for daemon HTTP episode URL');
    is($result->{title}, 'Episode Canon',
        'COMPAT-03: daemon HTTP /episode/{ID} URL hits the cache entry keyed under spoton://episode:{ID}');
};

# ============================================================
# Test N: D-07 — /stream URLs are NOT canonicalized (no track ID to derive a key from)
# ============================================================
subtest 'D-07: HTTP /stream URL is not canonicalized, returns placeholder' => sub {
    Slim::Utils::Cache->new->clear();

    my $client   = MockClient->new('player_stream_excl');
    my $http_url = 'http://127.0.0.1:39755/stream';
    my $result   = Plugins::SpotOn::ProtocolHandler->getMetadataFor($client, $http_url);

    ok(defined $result, 'D-07: /stream URL returns defined result');
    is($result->{cover}, '/html/images/cover.png',
        'D-07: /stream URL is not canonicalized to a track cache key — falls to placeholder');
};

# ============================================================
# 79-68 T3 item-bridge (GH #167, D-35a): the refetch of a spoton://episode:<id> entry builds the display from the
# Soloist role's current item (the daemon's own track_changed item, no request); getEpisode stays the fallback.
# ============================================================
subtest '79-68 T3 item-bridge' => sub {
    use Digest::MD5 qw(md5_hex);
    no warnings qw(redefine once);
    # the real DaemonManager does not load in this harness (a failed load leaves an undef %INC marker): replace the marker
    delete $INC{'Plugins/SpotOn/Unified/DaemonManager.pm'};
    local $INC{'Plugins/SpotOn/Unified/DaemonManager.pm'} = 'faked-79-68';
    my $EP  = '6hDIr2Ngy8ijkGk3o77Li2';
    my $URL = "spoton://episode:$EP";
    my $KEY = 'spoton_meta_' . md5_hex($URL);

    { package Test::Role7968; sub new { bless { item => $_[1], asked => [] }, $_[0] }
      sub query { my ($s, $what) = @_; push @{ $s->{asked} }, $what; return $what eq 'currentItem' ? $s->{item} : undef }
      sub notify { 'ok' } }
    my $role;
    local *Plugins::SpotOn::Unified::DaemonManager::backendFor = sub { $role };

    my @ep_calls;
    my $ep_reply = { uri => "spotify:episode:$EP", name => 'Fallback Title', duration_ms => 1000, images => [ { url => 'https://i.scdn.co/fb.jpg', width => 300 } ], show => { name => 'Fallback Show' } };
    local *Plugins::SpotOn::API::SpClient::getEpisode = sub { my ($c, $acct, $id, $cb) = @_; push @ep_calls, $id; $cb->($ep_reply); };
    my @track_calls;
    local *Plugins::SpotOn::API::SpClient::getTrack = sub { my ($c, $acct, $id, $cb) = @_; push @track_calls, $id; $cb->({ name => 'T', artists => [ { name => 'A' } ], album => { name => 'AL', images => [] }, duration_ms => 1 }); };

    my $mkitem = sub {
        my (%o) = @_;
        return {
            uri => ($o{uri} // "spotify:episode:$EP"), name => ($o{name} // 'Vier Engel'),
            artists => ($o{artists} // []), album => { name => ($o{show} // 'Der Show'), images => [
                { url => 'https://i.scdn.co/small.jpg', width => 64 }, { url => 'https://i.scdn.co/def.jpg', width => 300 }, { url => 'https://i.scdn.co/large.jpg', width => 640 } ] },
            duration_ms => 5174000,
        };
    };
    my $go = sub {
        Slim::Utils::Cache->new->clear();
        %Plugins::SpotOn::ProtocolHandler::_pendingRefetch = ();
        @ep_calls = (); @track_calls = ();
        Plugins::SpotOn::ProtocolHandler->getMetadataFor(MockClient->new('p7968'), $_[0] // $URL);
        return Slim::Utils::Cache->new->get($KEY);
    };

    # a: the item serves the display, no request (episode and chapter use the same path)
    $role = Test::Role7968->new($mkitem->());
    my $m = $go->();
    # 99-03 (D-08): one getEpisode backfill for showId follows; the display below is still the item's, not its answer
    is_deeply(\@ep_calls, [ $EP ], '79-68 T3 item-bridge a: the item serves the display - the one getEpisode is the 99-03 backfill');
    is($m && $m->{title}, 'Vier Engel', '79-68 T3 item-bridge a: title = the item name');
    is($m && $m->{artist}, 'Der Show', '79-68 T3 item-bridge a: artist = the show');
    is($m && $m->{album}, 'Der Show', '79-68 T3 item-bridge a: album = the show');
    is($m && $m->{cover}, 'https://i.scdn.co/large.jpg', '79-68 T3 item-bridge a: cover = the item\'s largest image');
    is($m && $m->{duration}, 5174, '79-68 T3 item-bridge a: duration from the item');
    my $CH = '73E4okoX6R2PAagxONnSWI';
    $role = Test::Role7968->new($mkitem->(uri => "spotify:episode:$CH", name => 'Track 1', show => 'Ein Hoerbuch'));
    Slim::Utils::Cache->new->clear();
    Plugins::SpotOn::ProtocolHandler->getMetadataFor(MockClient->new('p7968'), "spoton://episode:$CH");
    my $mc = Slim::Utils::Cache->new->get('spoton_meta_' . md5_hex("spoton://episode:$CH"));
    is($mc && $mc->{title}, 'Track 1', '79-68 T3 item-bridge a: a chapter (also spotify:episode:) is served the same way');
    is($mc && $mc->{artist}, 'Ein Hoerbuch', '79-68 T3 item-bridge a: ... with the book as the show line');

    # b: no item / an item for another uri -> exactly one getEpisode (the fallback)
    $role = Test::Role7968->new(undef);
    $m = $go->();
    is_deeply(\@ep_calls, [ $EP ], '79-68 T3 item-bridge b: no current item -> exactly one getEpisode call');
    is($m && $m->{title}, 'Fallback Title', '79-68 T3 item-bridge b: ... and the fallback answer is shown');
    $role = Test::Role7968->new($mkitem->(uri => 'spotify:episode:AAAAAAAAAAAAAAAAAAAAAA'));
    $m = $go->();
    is_deeply(\@ep_calls, [ $EP ], '79-68 T3 item-bridge b: an item for another uri -> exactly one getEpisode call');
    $role = Test::Role7968->new($mkitem->(name => ''));
    $m = $go->();
    is(scalar(@ep_calls), 1, '79-68 T3 item-bridge b: an item without a name is no display source -> getEpisode');

    # c: the "by N/A" case - the artist line
    $role = Test::Role7968->new($mkitem->(show => 'Show X', artists => []));
    $m = $go->();
    is($m && $m->{artist}, 'Show X', '79-68 T3 item-bridge c: empty artists -> the artist line is the show (parent)');
    is($m && $m->{album},  'Show X', '79-68 T3 item-bridge c: ... and the album is the show');
    $role = Test::Role7968->new($mkitem->(show => 'Show X', artists => [ { name => 'Host A' }, { name => 'Host B' } ]));
    $m = $go->();
    is($m && $m->{artist}, 'Host A, Host B', '79-68 T3 item-bridge c: artists present -> the artist line is the joined artists');
    is($m && $m->{album},  'Show X', '79-68 T3 item-bridge c: ... and the album stays the parent');

    # d: a track refetch never asks the role and calls getTrack once, as before
    $role = Test::Role7968->new($mkitem->());
    $go->('spoton://track:TRACKD0000000000000000');
    is_deeply(\@track_calls, [ 'TRACKD0000000000000000' ], '79-68 T3 item-bridge d: a spoton://track refetch calls getTrack once');
    is(scalar(@ep_calls), 0, '79-68 T3 item-bridge d: ... and never getEpisode');
    is_deeply($role->{asked}, [], '79-68 T3 item-bridge d: ... and never asks the role for its item');
};

# ============================================================
# 79-71 T1 (GH #167, D-38): the refetch of a spoton://episode:<id> entry on the Pathfinder-backed getEpisode.
# A NotFound (code 404) keeps the definitive path (60 s, noteMetadataMissing); a Pathfinder transport, hash or GraphQL
# failure (pathfinder_unavailable, no code) is transient (15 s) and never marks the item missing. The success entry
# is built from the facade shape of the trimmed real spike-013 episode (t/fixtures/pathfinder/79-71-podcasts.json).
# ============================================================
subtest '79-71 T1 refetch' => sub {
    use Digest::MD5 qw(md5_hex);
    no warnings qw(redefine once);
    delete $INC{'Plugins/SpotOn/Unified/DaemonManager.pm'};
    local $INC{'Plugins/SpotOn/Unified/DaemonManager.pm'} = 'faked-79-71';
    my $EP  = '6hDIr2Ngy8ijkGk3o77Li2';
    my $URL = "spoton://episode:$EP";

    { package Test::Role7971; sub new { bless { notes => [] }, $_[0] }
      sub query { undef }
      sub notify { my ($s, @a) = @_; push @{ $s->{notes} }, [@a]; 'ok' } }
    my $role;
    local *Plugins::SpotOn::Unified::DaemonManager::backendFor = sub { $role };

    my $fx = do {
        require JSON::PP;
        my $f = "$project_dir/t/fixtures/pathfinder/79-71-podcasts.json";
        open(my $fh, '<:raw', $f) or BAIL_OUT("cannot read fixture $f: $!");
        local $/; JSON::PP->new->utf8->decode(<$fh>);
    };
    my $u = $fx->{episode}{data}{episodeUnionV2};
    my $imgs = sub { [ map { { url => $_->{url}, width => $_->{width}, height => $_->{height} } } @{ $_[0]{sources} || [] } ] };
    # the facade shape (Pathfinder _mapEpisode), as t/core/20 and t/core/36 pin it
    my $mapped = {
        id => $EP, uri => $u->{uri}, name => $u->{name}, duration_ms => $u->{duration}{totalMilliseconds},
        images => $imgs->($u->{coverArt}),
        show => { id => '1SzqOFS7bQ61WHixnftnYH', uri => $u->{podcastV2}{data}{uri}, name => $u->{podcastV2}{data}{name}, images => $imgs->($u->{podcastV2}{data}{coverArt}) },
    };

    my $answer;
    local *Plugins::SpotOn::API::SpClient::getEpisode = sub { my ($c, $acct, $id, $cb) = @_; $cb->(@$answer); };
    my $go = sub {
        Slim::Utils::Cache->new->clear();
        %Plugins::SpotOn::ProtocolHandler::_pendingRefetch = ();
        $role = Test::Role7971->new;
        Plugins::SpotOn::ProtocolHandler->getMetadataFor(MockClient->new('p7971'), $URL);
    };
    my $NEG = 'spoton_meta_neg_' . md5_hex($URL);

    $answer = [ undef, { error => 'pathfinder_unavailable', pf_error => 'graphql_error' } ];
    $go->();
    is(Slim::Utils::Cache->new->ttl($NEG), 15, '79-71 T1 refetch-transient: pathfinder_unavailable sets the negative cache with the transient 15 s');
    is(scalar(@{ $role->{notes} }), 0, '79-71 T1 refetch-transient: ... and never calls noteMetadataMissing');

    $answer = [ undef, { error => 'not_found', code => 404 } ];
    $go->();
    is(Slim::Utils::Cache->new->ttl($NEG), 60, '79-71 T1 refetch-transient: not_found (code 404) keeps the definitive 60 s');
    is(join('|', map { $_->[0] } @{ $role->{notes} }), 'noteMetadataMissing', '79-71 T1 refetch-transient: ... and calls noteMetadataMissing once');

    $answer = [ $mapped, undef ];
    $go->();
    my $m = Slim::Utils::Cache->new->get('spoton_meta_' . md5_hex($URL)) || {};
    is($m->{title}, "Vier Engel f\x{fc}r Cartier (SLOMW S05E04)", '79-71 T1 refetch-entry: title');
    is(join('|', ($m->{artist} // '?'), ($m->{album} // '?')), "Der B\x{e4}tchcast|Der B\x{e4}tchcast", '79-71 T1 refetch-entry: artist = album = the show');
    ok(($m->{cover} // '') =~ m{^https://i\.scdn\.co/image/} && $m->{cover} ne '/html/images/cover.png', '79-71 T1 refetch-entry: a real cover, not /html/images/cover.png');
    is($m->{duration}, 5173.551, '79-71 T1 refetch-entry: duration in seconds');
};

done_testing();
