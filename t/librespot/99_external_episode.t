#!/usr/bin/perl
# t/librespot/99_external_episode.t -- 99.1-03, FEAT-03 (GH #239): a podcast episode hosted outside
# Spotify is handed to LMS as the publisher's stream URL. SpClient, ProtocolHandler, Plugin and
# ProtocolHandler::External are the REAL modules; LMS (scanner, HTTPS handler, Schema, Cache) is
# stubbed, and the spclient answer is a synthetic BatchedExtensionResponse. No network.
use strict;
use warnings;
no warnings 'once';
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Cwd qw(abs_path);
use Digest::MD5 qw(md5_hex);

my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));   # t/<group>/x.t -> repo root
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

write_stub('Log::Log4perl::Logger', <<'END');
package Log::Log4perl::Logger;
sub new { bless {}, shift }
sub AUTOLOAD { }
sub can { 1 }
1;
END

write_stub('Log::Log4perl', <<'END');
package Log::Log4perl;
sub get_logger { return bless {}, 'Log::Log4perl::Logger' }
sub init { }
1;
END

# every log line of the product code is captured with its level
write_stub('Slim::Utils::Log', <<'END');
package Slim::Utils::Log;
our @LINES;
sub import {
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::logger"} = \&logger;
}
sub addLogCategory { return bless {}, 'Slim::Utils::Log' }
sub logger   { return bless {}, 'Slim::Utils::Log' }
sub info     { push @LINES, 'INFO '  . join('', @_[1 .. $#_]) }
sub warn     { push @LINES, 'WARN '  . join('', @_[1 .. $#_]) }
sub error    { push @LINES, 'ERROR ' . join('', @_[1 .. $#_]) }
sub debug    { push @LINES, 'DEBUG ' . join('', @_[1 .. $#_]) }
sub is_info  { 1 }
sub is_debug { 1 }
sub is_warn  { 1 }
sub AUTOLOAD { }
sub can      { 1 }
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
sub preferences {
    my $ns = $_[0] eq 'Slim::Utils::Prefs' ? $_[1] : $_[0];
    return bless { _ns => $ns }, 'Slim::Utils::Prefs';
}
sub init { }
sub get  { return $STORE{ $_[0]{_ns} }{ $_[1] } }
sub set  { $STORE{ $_[0]{_ns} }{ $_[1] } = $_[2] }
sub client {
    my ($self, $client) = @_;
    my $id = ref $client ? $client->id : ($client // 'default');
    return bless { _ns => $self->{_ns} . '_client_' . $id }, 'Slim::Utils::Prefs';
}
sub setChange { }
sub AUTOLOAD  { }
1;
END

write_stub('Slim::Utils::Cache', <<'END');
package Slim::Utils::Cache;
our (%STORE, %TTL, %CORE);
# a new() without a namespace is LMS's own cache (%CORE); SpotOn's namespace and class calls use %STORE
sub new    { my ($class, $ns) = @_; return bless { ns => $ns }, $class }
sub _store { return ref $_[0] && !defined $_[0]{ns} ? \%CORE : \%STORE }
sub get    { return _store($_[0])->{ $_[1] } }
sub set    { _store($_[0])->{ $_[1] } = $_[2]; $TTL{ $_[1] } = $_[3]; return 1 }
sub remove { delete _store($_[0])->{ $_[1] } }
sub clear  { %STORE = (); %TTL = (); %CORE = () }
1;
END

write_stub('Slim::Utils::Timers', <<'END');
package Slim::Utils::Timers;
our @queue;
sub setTimer   { push @queue, [@_] }
sub killTimers {
    my ($obj, $cb) = @_;
    @queue = grep { !(($_->[0] // '') eq ($obj // '') && $_->[2] == $cb) } @queue;
}
1;
END

write_stub('Slim::Utils::Strings', <<'END');
package Slim::Utils::Strings;
use parent 'Exporter';
our @EXPORT_OK = qw(string cstring);
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    for my $fn (@_) {
        *{"${caller}::${fn}"} = \&{$fn};
    }
}
sub string  { return $_[-1] }
sub cstring { return $_[-1] }
1;
END

write_stub('Slim::Utils::Unicode', "package Slim::Utils::Unicode;\nsub utf8toLatin1Transliterate { \$_[1] }\n1;\n");
write_stub('Slim::Utils::Versions', <<'END');
package Slim::Utils::Versions;
sub compareVersions {
    my (undef, $left, $right) = @_;
    my @l = split /\./, $left // '';
    my @r = split /\./, $right // '';
    while (@l || @r) {
        my $c = (shift(@l) || 0) <=> (shift(@r) || 0);
        return $c if $c;
    }
    return 0;
}
1;
END
write_stub('Slim::Utils::Network', "package Slim::Utils::Network;\nsub serverAddr { return '192.0.2.7' }\n1;\n");
write_stub('Slim::Utils::PluginManager', "package Slim::Utils::PluginManager;\nsub isEnabled { 1 }\n1;\n");
write_stub('Slim::Utils::Misc', <<'END');
package Slim::Utils::Misc;
sub crackURL        { my ($u) = @_; return ($u // '') =~ m{^\w+://([^/:]+)(?::(\d+))?(/.*)?$} ? ($1, $2 // 80, $3 // '/') : ('127.0.0.1', 80, '/') }
sub findbin         { }
sub addFindBinPaths { }
1;
END

write_stub('Slim::Control::Request', <<'END');
package Slim::Control::Request;
sub subscribe      { }
sub addDispatch    { }
sub executeRequest { }
1;
END

write_stub('Slim::Plugin::OPMLBased', <<'END');
package Slim::Plugin::OPMLBased;
sub new  { return bless {}, shift }
sub initPlugin { }
sub can  { 1 }
sub AUTOLOAD { }
1;
END

write_stub('JSON::XS', <<'END');
package JSON::XS;
use parent 'Exporter';
our @EXPORT_OK = qw(encode_json decode_json);
sub encode_json { '{}' }
sub decode_json { {} }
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

write_stub('URI::Escape', <<'END');
package URI::Escape;
use parent 'Exporter';
our @EXPORT_OK = qw(uri_escape uri_escape_utf8);
sub uri_escape      { $_[0] }
sub uri_escape_utf8 { $_[0] }
1;
END

# URI is not a core module and the test also runs without it: the real one when it loads, else the
# accessors the hand-off and the redirect resolution use
unless (eval { require URI; 1 }) {
delete $INC{'URI.pm'};
write_stub('URI', <<'END');
package URI;
sub new  { my ($class, $u) = @_; return bless { u => $u }, $class }
sub host { return $_[0]{u} =~ m{\A[A-Za-z][A-Za-z0-9+.-]*://(?:[^/?#\@]*\@)?([^/:?#]+)} ? $1 : die("no host\n") }
sub path { return $_[0]{u} =~ m{\A[A-Za-z][A-Za-z0-9+.-]*://[^/?#]*([^?#]*)} ? $1 : '' }
sub as_string { return $_[0]{u} }
sub scheme    { return $_[0]{u} =~ m{\A([A-Za-z][A-Za-z0-9+.-]*):} ? lc $1 : undef }
# an absolute or path-absolute Location
sub new_abs {
    my ($class, $loc, $base) = @_;
    return $class->new($loc) if $loc =~ m{\A[A-Za-z][A-Za-z0-9+.-]*:};
    my ($root) = (ref $base ? $base->{u} : $base) =~ m{\A([A-Za-z][A-Za-z0-9+.-]*://[^/?#]*)};
    return $class->new($loc =~ m{\A/} ? "$root$loc" : $loc);
}
1;
END
}

# Rule-based HTTP stub (t/core/81). With $DEFER set a request (apresolve aside) keeps its callbacks
# and the test fires them later with fire_deferred(), as the LMS event loop would.
write_stub('Slim::Networking::SimpleAsyncHTTP', <<'END');
package Slim::Networking::SimpleAsyncHTTP;
our (@requests, @rules, @deferred, $DEFER);
sub add_rule { unshift @rules, [@_] }
sub new {
    my ($class, $success_cb, $error_cb, $opts) = @_;
    return bless { success_cb => $success_cb, error_cb => $error_cb }, $class;
}
sub get  { _dispatch(shift, 'GET',  @_) }
sub post { _dispatch(shift, 'POST', @_) }
sub _dispatch {
    my ($self, $method, $url, @rest) = @_;
    my $body;
    $body = pop @rest if @rest % 2 == 1;
    push @requests, { method => $method, url => $url, body => $body };
    if ($url =~ /apresolve\.spotify\.com/) {
        $self->{success_cb}->(bless { _content => '{"spclient":["test-spclient.example.com:443"]}' }, 'Slim::Networking::SimpleAsyncHTTP::Response');
        return;
    }
    my $answer = '';
    for my $rule (@rules) {
        next if defined $rule->[0] && $rule->[0] ne $method;
        next unless $url =~ $rule->[1];
        $answer = ref($rule->[2]) eq 'CODE' ? $rule->[2]->($body) : $rule->[2];
        last;
    }
    my $deliver = sub {
        if (ref($answer) eq 'HASH') {
            my $resp = bless { _code => $answer->{code}, _headers => {} }, 'Slim::Networking::SimpleAsyncHTTP::MockResponse';
            $self->{error_cb}->($self, $answer->{code} ? "$answer->{code} forced error" : 'transport failure', $resp);
            return;
        }
        $self->{success_cb}->(bless { _content => $answer }, 'Slim::Networking::SimpleAsyncHTTP::Response');
    };
    if ($DEFER) { push @deferred, $deliver; return }
    $deliver->();
}
sub fire_deferred { my @d = @deferred; @deferred = (); $_->() for @d }
sub reset_requests { @requests = (); @rules = (); @deferred = (); $DEFER = 0 }
sub non_apresolve_requests { grep { $_->{url} !~ /apresolve/ } @requests }
package Slim::Networking::SimpleAsyncHTTP::Response;
sub content { $_[0]->{_content} }
package Slim::Networking::SimpleAsyncHTTP::MockResponse;
sub code   { $_[0]->{_code} }
sub header { $_[0]->{_headers}{ $_[1] } }
sub can    { 1 }
1;
END

write_stub('Plugins::SpotOn::API::Login5', <<'END');
package Plugins::SpotOn::API::Login5;
sub getToken { my ($class, $accountId, $cb) = @_; $cb->('mock_login5_bearer_token', undef); }
1;
END

write_stub('Plugins::SpotOn::API::Credentials', <<'END');
package Plugins::SpotOn::API::Credentials;
our $mock_creds = { username => 'testuser', auth_data => 'ZGF0YQ==' };
sub verifyCredentials { return $mock_creds; }
1;
END

write_stub('Plugins::SpotOn::API::TokenManager', "package Plugins::SpotOn::API::TokenManager;\nsub hasValidLogin { 1 }\n1;\n");

# DaemonManager: the backend name is the test's; every call is recorded
write_stub('Plugins::SpotOn::Unified::DaemonManager', <<'END');
package Plugins::SpotOn::Unified::DaemonManager;
our $BACKEND = 'librespot';
our @CALLS;
sub backendName     { push @CALLS, 'backendName'; return $BACKEND }
our $BACKEND_OBJ;
sub backendFor      { push @CALLS, 'backendFor'; return $BACKEND_OBJ }
sub backendClass    { push @CALLS, 'backendClass'; return 'Plugins::SpotOn::Test::Backend' }
sub effectiveFormat { push @CALLS, 'effectiveFormat'; return ('flac') }
sub helperForClient { push @CALLS, 'helperForClient'; return undef }
1;
END

write_stub('Plugins::SpotOn::Connect', "package Plugins::SpotOn::Connect;\nsub isSpotifyConnect { 0 }\n1;\n");
write_stub('Slim::Player::Source', "package Slim::Player::Source;\nsub playmode { 'play' }\n1;\n");

write_stub('Slim::Music::Info', <<'END');
package Slim::Music::Info;
our $IS_SONG = 1;
# as LMS: the answer comes from the scanned track, a url string is no song
sub isSong {
    my ($track) = @_;
    my $type = ref $track && $track->can('content_type') ? $track->content_type : undef;
    return $IS_SONG && defined $type && $type =~ /\A(?:mp3|mp4|aac|ogg|flc)\z/ ? $type : undef;
}
sub setCurrentTitle { }
1;
END

write_stub('Slim::Schema', <<'END');
package Slim::Schema;
our (@CLEARED, @OBJECT_FOR, $OBJECT);
sub clearContentTypeCache { my ($class, $url) = @_; push @CLEARED, $url }
sub objectForUrl          { my ($class, $args) = @_; push @OBJECT_FOR, $args; return $OBJECT }
1;
END

write_stub('Slim::Schema::RemoteTrack', <<'END');
package Slim::Schema::RemoteTrack;
our %BY_URL;
sub fetch { my ($class, $url) = @_; return $BY_URL{ $url // '' } }
1;
END

write_stub('Slim::Utils::Scanner::Remote', <<'END');
package Slim::Utils::Scanner::Remote;
our (@SCANS, $DIE);
sub scanURL {
    my ($class, $url, $args) = @_;
    die "scanner stub dies on purpose\n" if $DIE;
    push @SCANS, { url => $url, args => $args };
}
1;
END

write_stub('Slim::Formats::RemoteStream', <<'END');
package Slim::Formats::RemoteStream;
sub new      { return bless {}, shift }
sub AUTOLOAD { }
sub can      { 1 }
1;
END

write_stub('Slim::Player::ProtocolHandlers', "package Slim::Player::ProtocolHandlers;\nsub registerHandler { }\n1;\n");

write_stub('Slim::Player::Protocols::HTTPS', <<'END');
package Slim::Player::Protocols::HTTPS;
our (@NEW_ARGS, @DIRECT);
sub new {
    my ($class, $args) = @_;
    push @NEW_ARGS, { %$args };
    return bless { %$args }, $class;
}
sub canDirectStreamSong { my $class = shift; push @DIRECT, [@_]; return 'HTTPS-SENTINEL' }
1;
END

# 99.1-06: the CI images install no HTTP::Message
write_stub('HTTP::Request', <<'END');
package HTTP::Request;
require URI;
sub new {
    my ($class, $method, $url) = @_;
    my $self = bless { method => $method, headers => {} }, $class;
    $self->uri($url);
    return $self;
}
sub method { return $_[0]{method} }
sub uri {
    my $self = shift;
    if (@_) { my $u = shift; $self->{uri} = ref $u ? $u : URI->new($u) }
    return $self->{uri};
}
sub protocol { my $self = shift; $self->{protocol} = shift if @_; return $self->{protocol} }
sub header {
    my $self = shift;
    my $name = lc shift;
    $self->{headers}{$name} = shift if @_;
    return $self->{headers}{$name};
}
1;
END

# 99.1-06: transport model of Slim::Networking::Async::HTTP, as far as a caller sees it: the protocol
# default (Async/HTTP.pm:212-213), the follow of 301/302/303/307 on the same request object, the limit
# branch, the non-HTTP refusal, the error texts and the response kept across followed hops. No body is
# ever offered. A host is a code ref in %HOSTS returning (code, headers) or a transport error text; a
# host without an entry answers 200 at once.
write_stub('Slim::Networking::Async::HTTP', <<'END');
package Slim::Networking::Async::HTTP;
require URI;
require HTTP::Request;
our (%HOSTS, @SENT, @DISCONNECTS, @DEFERRED, $DEFER, $OLD_BUDGET);
my %REASON = (200 => 'OK', 206 => 'Partial Content', 301 => 'Moved Permanently', 302 => 'Found',
              303 => 'See Other', 307 => 'Temporary Redirect', 308 => 'Permanent Redirect',
              403 => 'Forbidden', 426 => 'Upgrade Required');

sub reset_model   { %HOSTS = (); @SENT = (); @DISCONNECTS = (); @DEFERRED = (); $DEFER = 0; $OLD_BUDGET = 0 }
sub fire_deferred { my @d = @DEFERRED; @DEFERRED = (); $_->() for @d }
sub new           { return bless { seen => 0 }, shift }
sub cookie_jar    { return bless {}, 'Slim::Networking::Async::HTTP::Jar' }
sub request       { return $_[0]{request} }
sub response      { return $_[0]{response} }
sub disconnect    { push @DISCONNECTS, $_[0] }

sub answer_for {
    my ($request) = @_;
    my $host = eval { $request->uri->host } // '';
    return $HOSTS{$host} ? $HOSTS{$host}->($request) : (200);
}

# what a client of its own sees for a URL, redirects followed: ($code, final URL) -- the scanner and
# stream models use it with HTTP/1.0
sub answer_chain {
    my ($url, $protocol) = @_;
    my $request = HTTP::Request->new(GET => $url);
    $request->protocol($protocol);
    for (0 .. 7) {
        my ($code, %h) = answer_for($request);
        return ($code, $request->uri->as_string) unless $code =~ /\A30[1237]\z/ && $h{Location};
        $request->uri(URI->new_abs($h{Location}, $request->uri));
    }
    return (undef, $request->uri->as_string);
}

sub send_request {
    my ($self, $args, $redirect) = @_;
    unless ($redirect) { delete $self->{response}; $self->{seen} = 0 }
    my $request = $self->{request} = $args->{request};
    my $url = $request->uri->as_string;
    return $self->_error("Cannot request non-HTTP URL $url", $args) if $url !~ /^https?:/i;
    $request->protocol('HTTP/1.0') unless $request->protocol;
    # the longest legitimate chain is 8: a resolver that loses its bound fails a cell, never fills the memory
    die "transport model: more than 32 requests\n" if @SENT >= 32;
    push @SENT, { url => $url, method => $request->method, protocol => $request->protocol,
                  range => $request->header('Range'), max => $args->{maxRedirect}, http => $self, args => $args };
    my $deliver = sub { $self->_answer($args) };
    if ($DEFER) { push @DEFERRED, $deliver; return }
    $deliver->();
    return;
}

sub _answer {
    my ($self, $args) = @_;
    my $request = $self->{request};
    my ($code, %h) = answer_for($request);
    return $self->_error($code, $args) unless $code =~ /\A\d{3}\z/;   # a transport error text
    my $previous = $self->{seen}++;
    $self->{response} = bless { code => $code, reason => $REASON{$code} // 'Unknown', headers => {%h} },
        'Slim::Networking::Async::HTTP::Response';
    return $self->_error($self->{response}->status_line, $args) if $code !~ /\A[23]\d\d\z/;
    if ($code =~ /\A30[1237]\z/) {
        my $location = $h{Location};
        # LMS up to 8.2.0 reads the budget with ||, so a budget of 0 is its default again
        my $max = $OLD_BUDGET ? ($args->{maxRedirect} || 7) : ($args->{maxRedirect} // 7);
        if ($location && $previous < $max) {
            $self->disconnect;
            delete $args->{request};
            $request->uri(URI->new_abs($location, $request->uri));
            $args->{onRedirect}->($request) if $args->{onRedirect};
            return $self->send_request({ request => $request, %$args }, 1);
        }
        my $error = $location ? 'Redirection limit exceeded' : 'Redirection without location';
        $self->disconnect;
        $args->{onError}->($self, $error) if $args->{onError};
        return;
    }
    $args->{onHeaders}->($self) if $args->{onHeaders};
    return;
}

sub _error {
    my ($self, $error, $args) = @_;
    $self->disconnect;
    $args->{onError}->($self, $error) if $args->{onError};
    return;
}

package Slim::Networking::Async::HTTP::Response;
sub code        { return $_[0]{code} }
sub status_line { return "$_[0]{code} $_[0]{reason}" }
sub header      { return $_[0]{headers}{ $_[1] } }
1;
END

BEGIN {
    no warnings 'redefine';
    *main::TRANSCODING = sub () { 0 };
    *main::WEBUI       = sub () { 0 };
    *main::SCANNER     = sub () { 0 };
    *main::INFOLOG     = sub () { 1 };
    *main::DEBUGLOG    = sub () { 1 };
    *main::ISWINDOWS   = sub () { 0 };
    *main::ISMAC       = sub () { 0 };
    *main::PERFMON     = sub () { 0 };
}
$::VERSION = '9.0.0';

unshift @INC, $stub_dir, $project_dir;

require Slim::Schema;
require Slim::Music::Info;
require Slim::Player::Source;
require Slim::Networking::Async::HTTP;
require Plugins::SpotOn::Plugin;
require Plugins::SpotOn::API::SpClient;
require Plugins::SpotOn::ProtocolHandler;

my $PH  = 'Plugins::SpotOn::ProtocolHandler';
my $EXT_PKG = 'Plugins::SpotOn::ProtocolHandler::External';
my $SP  = 'Plugins::SpotOn::API::SpClient';
my $PL  = 'Plugins::SpotOn::Plugin';
my $DM  = 'Plugins::SpotOn::Unified::DaemonManager';
my $prefs = Slim::Utils::Prefs::preferences('plugin.spoton');

{
    package MockClient;
    sub new         { my ($class, $id) = @_; return bless { id => $id }, $class }
    sub id          { return $_[0]{id} }
    sub master      { return $_[0] }
    sub playingSong { return $_[0]{playing} }
    sub streamingSong { return undef }
    # as StreamingController::currentSongForUrl, over the one queued song
    sub currentSongForUrl {
        my ($self, $url) = @_;
        my $song = $self->{playing} or return;
        return $song if $song->currentTrack->url eq $url || $song->track->url eq $url;
        return;
    }
    sub currentPlaylistUpdateTime { my $self = shift; $self->{plTime} = shift if @_; return $self->{plTime} }
    sub pluginData  { my ($self, $k, $v) = @_; $self->{pd}{$k} = $v if @_ > 2; return $self->{pd}{$k} }
}
{
    package MockTrack;
    sub new { my ($class, %args) = @_; return bless {%args}, $class }
    sub url {
        my $self = shift;
        if (@_) {
            delete $Slim::Schema::RemoteTrack::BY_URL{ $self->{url} // '' };
            $self->{url} = shift;
            $Slim::Schema::RemoteTrack::BY_URL{ $self->{url} } = $self;
        }
        return $self->{url};
    }
    for my $f (qw(title secs content_type bitrate redir cover year)) {
        no strict 'refs';
        *{"MockTrack::$f"} = sub { my $self = shift; $self->{$f} = shift if @_; return $self->{$f} };
    }
    sub prettyBitRate { my $self = shift; return $self->{bitrate} ? int($self->{bitrate} / 1000) . 'kbps CBR' : 0 }
}
{
    package MockSong;
    sub new { my ($class, %args) = @_; return bless {%args}, $class }
    sub master       { return $_[0]{master} }
    sub track        { return $_[0]{track} }
    sub currentTrack { return $_[0]{current} || $_[0]{track} }
    sub pluginData   { my ($self, $k, $v) = @_; $self->{pd}{$k} = $v if @_ > 2; return $self->{pd}{$k} }
    for my $f (qw(streamUrl duration _currentTrackHandler index startOffset)) {
        no strict 'refs';
        *{"MockSong::$f"} = sub { my $self = shift; $self->{$f} = shift if @_; return $self->{$f} };
    }
}

# ------------------------------------------------------------
# Fixtures
# ------------------------------------------------------------
my $EXT    = '0aWW9Ch3iWNXvfOH2w2UFd';   # the GH #239 episode, hosted outside Spotify
my $HOSTED = '3vuhEB7D2ttU2pg4Rm3Mvg';   # Spotify-hosted
my $TRK    = '2374M0fQpWi3dLnB54qaLX';
my $URL    = "spoton://episode:$EXT";
my $PUB    = 'https://media.example.org/podcast/ep.mp3?token=SECRET123';
my $FINAL  = 'https://cdn.example.org/final/ep.mp3';
my $ACCT   = 'acct99test';
my $MAC    = 'aa:bb:cc:dd:ee:ff';
my $SF_TITLE = 'Spotify Episode Title';
my $SF_SHOW  = 'Spotify Show';
my $SF_COVER = 'https://i.scdn.co/image/ep1';
my $DISPLAY  = "$SF_TITLE - $SF_SHOW";

sub enc { Plugins::SpotOn::API::ProtobufLite::encode_field(@_) }

# Episode message: name=2 plus the fields under test (12 = audio file, 83 = external_url)
sub episode_msg {
    my (%o) = @_;
    my $m = enc(2, 2, 'An Episode');
    $m .= enc(12, 2, enc(1, 2, 'F' x 20)) if $o{file};
    $m .= enc(83, 2, $o{url}) if defined $o{url};
    return $m;
}

# BatchedExtensionResponse with one entity
sub extmeta_response {
    my (%o) = @_;
    my $status = $o{status} // 200;
    my $id     = $o{id} // $EXT;
    my $entity = enc(1, 2, enc(1, 0, $status)) . enc(2, 2, "spotify:episode:$id")
               . enc(3, 2, enc(2, 2, episode_msg(%o)));
    return enc(2, 2, enc(3, 2, $entity));
}

sub rule { Slim::Networking::SimpleAsyncHTTP::add_rule(undef, qr{extended-metadata/v0/extended-metadata}, $_[0]) }
sub reqs { Slim::Networking::SimpleAsyncHTTP::non_apresolve_requests() }
sub scans { @Slim::Utils::Scanner::Remote::SCANS }

sub reset_all {
    Slim::Networking::SimpleAsyncHTTP::reset_requests();
    Slim::Utils::Cache::clear();
    $SP->reset();
    @Slim::Utils::Log::LINES = ();
    @Slim::Utils::Scanner::Remote::SCANS = ();
    Slim::Networking::Async::HTTP::reset_model();
    $Slim::Utils::Scanner::Remote::DIE = 0;
    @Slim::Schema::CLEARED = ();
    @Slim::Schema::OBJECT_FOR = ();
    @Slim::Utils::Timers::queue = ();
    $Plugins::SpotOn::Unified::DaemonManager::BACKEND_OBJ = undef;
    $Slim::Schema::OBJECT = undef;
    %Slim::Schema::RemoteTrack::BY_URL = ();
    $Slim::Music::Info::IS_SONG = 1;
    $Plugins::SpotOn::Unified::DaemonManager::BACKEND = 'librespot';
    @Plugins::SpotOn::Unified::DaemonManager::CALLS = ();
    @Slim::Player::Protocols::HTTPS::NEW_ARGS = ();
    @Slim::Player::Protocols::HTTPS::DIRECT = ();
    $Plugins::SpotOn::API::Credentials::mock_creds = { username => 'testuser', auth_data => 'ZGF0YQ==' };
    %Slim::Utils::Prefs::STORE = (server => {});
    $prefs->set(activeAccount => $ACCT);
}

# the Spotify facts: SpotOn's metadata cache entry for the playlist url
sub seed_sf {
    Slim::Utils::Cache->set('spoton_meta_' . md5_hex($URL), {
        _spoton_fmt => Plugins::SpotOn::API::SpClient::TRACK_META_FORMAT(),
        title => $SF_TITLE, artist => $SF_SHOW, duration => 3115, cover => $SF_COVER,
    });
}

# a player and the song of one playlist entry
sub new_song {
    my (%o) = @_;
    my $url    = $o{url} // $URL;
    my $client = MockClient->new($MAC);
    my $track  = MockTrack->new(url => $url, title => (exists $o{title} ? $o{title} : $DISPLAY), secs => $o{secs});
    $Slim::Schema::RemoteTrack::BY_URL{$url} = $track;
    my $song = MockSong->new(master => $client, track => $track, streamUrl => $url);
    return ($client, $song, $track);
}

# what Slim::Utils::Scanner::Remote hands back for the publisher URL (its own values)
sub scanned_track {
    return MockTrack->new(url => $FINAL, content_type => 'mp3', bitrate => 128000, secs => 2990,
                          title => 'Publisher Tag Title', redir => $PUB);
}

# run scanUrl and record every callback
sub scan_url {
    my ($url, $song, $client) = @_;
    my @cb;
    $PH->scanUrl($url, { client => $client, song => $song, cb => sub { push @cb, [@_] } });
    return \@cb;
}

# the whole hand-off: lookup, scan, scanner answer
sub hand_off {
    my (%o) = @_;
    seed_sf() unless $o{no_sf};
    rule(extmeta_response(url => $PUB));
    my ($client, $song, $track) = new_song(%o);
    my $cb = scan_url($URL, $song, $client);
    my $scanned = scanned_track();
    my @scans = scans();
    $scans[0]{args}{cb}->($scanned, undef) if @scans;
    # as LMS (Player/Song.pm): a successful answer swaps the scanned track into the song before getNextTrack
    lms_swap($song, $cb->[0][0]) if @$cb && $cb->[0][0];
    return ($client, $song, $scanned, $cb, $track);
}

sub lookup {
    my (@got);
    $SP->getEpisodeExternalUrl($ACCT, $_[0] // $EXT, sub { push @got, [@_] });
    return \@got;
}

# one named cell; a die inside it fails the cell and not the file
sub cell {
    my ($name, $code) = @_;
    subtest $name => sub {
        reset_all();
        my $ran = eval { $code->(); 1 };
        ok($ran, 'cell ran to its end') or diag($@);
    };
}

# ============================================================
# T1: the tracer, one external episode end to end
# ============================================================

cell '99.1-03 T1 lookup - one extended-metadata POST with kind 12 answers the publisher URL' => sub {
    rule(extmeta_response(url => $PUB));
    my $got = lookup();
    is(scalar @$got, 1, 'callback exactly once');
    is($got->[0][0], $PUB, 'the publisher URL');
    my @r = reqs();
    is(scalar @r, 1, 'one non-apresolve request');
    is($r[0]{method}, 'POST', 'a POST');
    like($r[0]{url}, qr{extended-metadata/v0/extended-metadata\z}, 'the extended-metadata path');
    my $top    = Plugins::SpotOn::API::ProtobufLite::parse_fields($r[0]{body});
    my $entity = Plugins::SpotOn::API::ProtobufLite::parse_fields($top->{2}[0]);
    my $query  = Plugins::SpotOn::API::ProtobufLite::parse_fields($entity->{2}[0]);
    is(scalar @{ $top->{2} }, 1, 'one entity request');
    is($entity->{1}[0], "spotify:episode:$EXT", 'for the episode uri');
    is($query->{1}[0], 12, 'extension kind 12 (EPISODE_V4)');
};

cell '99.1-03 T1 cache - a second lookup sends no request and returns the same URL' => sub {
    rule(extmeta_response(url => $PUB));
    my $first  = lookup();
    my $second = lookup();
    is($second->[0][0], $PUB, 'the same URL');
    is($first->[0][0], $PUB, 'the first answer');
    is(scalar(() = reqs()), 1, 'one request for two lookups');
    is($Slim::Utils::Cache::TTL{"spoton_episode_external_$EXT"}, 3600, 'cached for 3600 s');
};

cell '99.1-03 T1 scan - scanUrl hands the publisher URL to the LMS scanner and keeps the playlist url' => sub {
    seed_sf();
    rule(extmeta_response(url => $PUB));
    my ($client, $song) = new_song();
    my $cb = scan_url($URL, $song, $client);
    my @scans = scans();
    is(scalar @scans, 1, 'the scanner was called once');
    is($scans[0]{url}, $PUB, 'with the publisher URL');
    is($scans[0]{args}{song}, $song, 'and the song of the caller');
    is(scalar @$cb, 0, 'no callback before the scanner answered');
    my $scanned = scanned_track();
    $scans[0]{args}{cb}->($scanned, undef);
    is($song->streamUrl, $FINAL, 'streamUrl is the final URL');
    is($song->pluginData('externalStream'), 1, 'the song carries the mark');
    is($scanned->url, $URL, 'the scanned track is renamed to the playlist url');
    is($scanned->redir, undef, 'redir cleared');
    is_deeply(\@Slim::Schema::CLEARED, [$URL], 'content type cache cleared for the playlist url');
    is(scalar @$cb, 1, 'callback exactly once');
    is($cb->[0][0], $scanned, 'with the scanned track');
    ok($client->currentPlaylistUpdateTime, 'playlist update time set');
};

cell '99.1-03 T1 keep - the Spotify duration and title stay over the values of the publisher file' => sub {
    seed_sf();
    rule(extmeta_response(url => $PUB));
    my ($client, $song) = new_song();
    my %at;
    $PH->scanUrl($URL, { client => $client, song => $song, cb => sub {
        my ($t) = @_;
        %at = (secs => $t->secs, duration => $song->duration, title => $t->title, cover => $t->cover);
    } });
    my @scans = scans();
    $scans[0]{args}{cb}->(scanned_track(), undef);
    is($at{secs}, 3115, 'track secs are Spotify\'s, not 2990');
    is($at{duration}, 3115, 'song duration is Spotify\'s');
    is($at{title}, $DISPLAY, 'title is Spotify\'s, not the publisher tag');
    is($at{cover}, 0, 'no cover from the publisher file');
};

cell '99.1-03 T1 meta - External answers SpotOn\'s title, cover and duration' => sub {
    my ($client, $song) = hand_off();
    require Plugins::SpotOn::ProtocolHandler::External;
    # as LMS calls it: client and url, the song comes from currentSongForUrl (99.1-04 A3-IN-1)
    $client->{playing} = $song;
    my $own = $PH->getMetadataFor($client, $URL);
    is($own->{title}, $SF_TITLE, 'the seeded record is current (not the placeholder)');
    my $ext = $EXT_PKG->getMetadataFor($client, $URL);
    is($ext->{title}, $SF_TITLE, 'title');
    is($ext->{cover}, $SF_COVER, 'artwork');
    is($ext->{duration}, 3115, 'duration');
    is_deeply($ext, $own, 'the same values the SpotOn handler returns');
    is($EXT_PKG->getIcon($URL), $PH->getIcon($URL), 'the same icon');
    is($EXT_PKG->getIcon($URL), $SF_COVER, 'and it is the Spotify artwork');
};

cell '99.1-03 T1 switch - getNextTrack switches the song handler and asks no daemon' => sub {
    my ($client, $song) = hand_off();
    @Plugins::SpotOn::Unified::DaemonManager::CALLS = ();
    my (@ok, @err);
    $PH->getNextTrack($song, sub { push @ok, 1 }, sub { push @err, [@_] });
    is($song->_currentTrackHandler, $EXT_PKG, 'handler is External');
    is(scalar @ok, 1, 'successCb once');
    is(scalar @err, 0, 'errorCb never');
    is_deeply(\@Plugins::SpotOn::Unified::DaemonManager::CALLS, [], 'no backend or daemon call');
};

cell '99.1-03 T1 new - External->new opens the scanned URL unless redirected' => sub {
    my ($client, $song) = hand_off();
    require Plugins::SpotOn::ProtocolHandler::External;
    $EXT_PKG->new({ url => $URL, song => $song, client => $client });
    is($Slim::Player::Protocols::HTTPS::NEW_ARGS[-1]{url}, $FINAL, 'the final URL');
    $EXT_PKG->new({ url => 'https://other.example.org/r.mp3', song => $song, client => $client, redir => 1 });
    is($Slim::Player::Protocols::HTTPS::NEW_ARGS[-1]{url}, 'https://other.example.org/r.mp3', 'redirect keeps the given url');
};

cell '99.1-03 T1 direct - canDirectStreamSong keeps SpotOn\'s proxy setting, else LMS decides' => sub {
    my ($client, $song) = hand_off();
    require Plugins::SpotOn::ProtocolHandler::External;
    is($EXT_PKG->canDirectStreamSong($client, $song), 'HTTPS-SENTINEL', 'LMS\'s own answer');
    $prefs->set(streamingMode => 'proxy');
    @Slim::Player::Protocols::HTTPS::DIRECT = ();
    is($EXT_PKG->canDirectStreamSong($client, $song), 0, 'proxy setting in force');
    is(scalar @Slim::Player::Protocols::HTTPS::DIRECT, 0, 'LMS not asked under proxy');
};

# ============================================================
# T2: pass-through, reject, edge, deferred die, late metadata, display, logs
# ============================================================

{
    package DyingTrack;
    our @ISA = ('MockTrack');
    sub url { die "url boom\n" }
}
{
    package NoSwitchSong;
    our @ISA = ('MockSong');
    sub can { my ($self, $m) = @_; return 0 if $m eq '_currentTrackHandler'; return UNIVERSAL::can($self, $m) }
}

sub logged { return join("\n", @Slim::Utils::Log::LINES) }

# LMS swaps the scanned track into the song and the playlist (Song.pm scanUrl callback)
sub lms_swap { my ($song, $track) = @_; $song->{track} = $track }

# a title that is not external: the unchanged current track, no scanner call
sub pass_cell {
    my ($label, %o) = @_;
    cell "99.1-03 T2 pass-through - $label" => sub {
        seed_sf();
        rule(exists $o{answer} ? $o{answer} : extmeta_response(url => $PUB));
        $o{setup}->() if $o{setup};
        my ($client, $song) = new_song(url => $o{url});
        my $cb = scan_url($o{url} // $URL, $song, $client);
        is(scalar @$cb, 1, 'callback exactly once');
        is($cb->[0][0], $song->currentTrack, 'with the unchanged current track');
        is(scalar @{ $cb->[0] }, 1, 'and no error');
        is(scalar(() = scans()), 0, 'no scanner call');
        is(scalar(() = reqs()), $o{requests}, 'lookup requests sent');
        is($song->pluginData('externalStream'), undef, 'no mark');
        like(logged(), $o{log}, 'the log names why') if $o{log};
        if (defined $o{cached}) {
            my $v = $Slim::Utils::Cache::STORE{"spoton_episode_external_$EXT"};
            is($v, ($o{cached} eq 'negative' ? '' : undef), "cache: $o{cached}");
        }
    };
}

pass_cell('a track', url => "spoton://track:$TRK", requests => 0);
pass_cell('a connect url', url => 'spoton://connect-1700000000', requests => 0);
pass_cell('the Soloist backend', requests => 0, setup => sub { $Plugins::SpotOn::Unified::DaemonManager::BACKEND = 'soloist' });
pass_cell('no account id', requests => 0, setup => sub { $prefs->set(activeAccount => '') });
pass_cell('a locked episode', requests => 0,
    setup => sub { Slim::Utils::Cache->set("spoton_unplayable_${ACCT}_$EXT", 'episode') });
pass_cell('Spotify audio files and an external_url', requests => 1, answer => extmeta_response(file => 1, url => $PUB),
    cached => 'negative', log => qr/not external \(reason spotify_audio, source request\)/);
pass_cell('an empty external_url', requests => 1, answer => extmeta_response(url => ''),
    cached => 'negative', log => qr/not external \(reason no_external_url, source request\)/);
pass_cell('neither field', requests => 1, answer => extmeta_response(),
    cached => 'negative', log => qr/not external \(reason no_external_url, source request\)/);
pass_cell('an empty body', requests => 1, answer => '',
    cached => 'nothing', log => qr/failed \(reason undecodable\)/);
pass_cell('an undecodable body', requests => 1, answer => "\xff\xff\xff",
    cached => 'nothing', log => qr/failed \(reason undecodable\)/);
pass_cell('no entity for the episode', requests => 1, answer => extmeta_response(id => $HOSTED, url => $PUB),
    cached => 'nothing', log => qr/failed \(reason no_entity\)/);
pass_cell('entity status 404', requests => 1, answer => extmeta_response(status => 404, url => $PUB),
    cached => 'nothing', log => qr/failed \(reason entity_status_404\)/);
pass_cell('a request error', requests => 1, answer => { code => 500 },
    cached => 'nothing', log => qr/failed \(reason request_error\)/);
pass_cell('a transport failure', requests => 1, answer => { code => 0 },
    cached => 'nothing', log => qr/failed \(reason request_error\)/);
pass_cell('no credentials', requests => 0, setup => sub { $Plugins::SpotOn::API::Credentials::mock_creds = undef },
    cached => 'nothing', log => qr/failed \(reason no_credentials\)/);

cell '99.1-03 T2 pass-through - an exception thrown inside getEpisodeExternalUrl' => sub {
    no warnings 'redefine';
    local *Plugins::SpotOn::API::SpClient::getEpisodeExternalUrl = sub { die "lookup boom\n" };
    my ($client, $song) = new_song();
    my $cb = scan_url($URL, $song, $client);
    is(scalar @$cb, 1, 'callback exactly once');
    is($cb->[0][0], $song->currentTrack, 'with the unchanged current track');
    is(scalar(() = scans()), 0, 'no scanner call');
};

cell '99.1-03 T2 song-less - scanUrl answers the Slim::Schema object of the url' => sub {
    $Slim::Schema::OBJECT = MockTrack->new(url => $URL);
    my @cb;
    $PH->scanUrl($URL, { cb => sub { push @cb, [@_] } });
    is(scalar @cb, 1, 'callback exactly once');
    is($cb[0][0], $Slim::Schema::OBJECT, 'the object for the url');
    is_deeply(\@Slim::Schema::OBJECT_FOR, [ { url => $URL, create => 1 } ], 'objectForUrl with create');
    is(scalar(() = reqs()), 0, 'no lookup');
};

my @BAD = (
    [ 'a file url'          => 'file:///etc/passwd' ],
    [ 'a tmp url'           => 'tmp://x' ],
    [ 'an ftp url'          => 'ftp://x/y.mp3' ],
    [ 'a space'             => 'https://a b/c.mp3' ],
    [ 'a CR LF header'      => "https://a.example.org/c.mp3\r\nX-Injected: 1" ],
    [ 'nothing after //'    => 'https://' ],
    [ '2049 characters'     => 'https://' . ('a' x 2041) ],
);
for my $bad (@BAD) {
    my ($what, $value) = @$bad;
    cell "99.1-03 T2 url check - $what is refused" => sub {
        rule(extmeta_response(url => $value));
        my ($client, $song) = new_song();
        my $cb = scan_url($URL, $song, $client);
        is(scalar @$cb, 1, 'callback exactly once');
        is($cb->[0][0], $song->currentTrack, 'pass-through');
        is(scalar(() = scans()), 0, 'the value never reaches the scanner');
        like(logged(), qr/not external \(reason invalid_url, source request\)/, 'reason invalid_url');
    };
}

cell '99.1-03 T2 url check - an upper case scheme and exactly 2048 characters are accepted' => sub {
    for my $value ('HTTPS://media.example.org/x.mp3', 'https://' . ('a' x 2040)) {
        reset_all();
        rule(extmeta_response(url => $value));
        is(lookup()->[0][0], $value, 'accepted, length ' . length $value);
    }
};

for my $case (
    [ 'a page that is not audio',   0, scanned_track(), undef,                'PROBLEM_OPENING_REMOTE_URL' ],
    [ 'a scanner error',            1, undef,           'PROBLEM_CONNECTING', 'PROBLEM_CONNECTING' ],
    [ 'no track and no error text', 1, undef,           undef,                'PROBLEM_OPENING_REMOTE_URL' ],
) {
    my ($what, $isSong, $track, $error, $expect) = @$case;
    cell "99.1-03 T2 non-audio - $what answers the error once" => sub {
        seed_sf();
        rule(extmeta_response(url => $PUB));
        my ($client, $song) = new_song();
        my $cb = scan_url($URL, $song, $client);
        $Slim::Music::Info::IS_SONG = $isSong;
        my @scans = scans();
        $scans[0]{args}{cb}->($track, $error);
        is(scalar @$cb, 1, 'callback exactly once');
        is_deeply($cb->[0], [ undef, $expect ], 'undef and the error');
        is($song->streamUrl, $URL, 'streamUrl untouched');
        is($song->pluginData('externalStream'), undef, 'no mark');
        like(logged(), qr/WARN scanUrl: external episode $EXT not playable from the publisher \($expect\) \($MAC\)/, 'L5');
    };
}

cell '99.1-03 T2 ordering - everything is in place when the callback fires' => sub {
    seed_sf();
    rule(extmeta_response(url => $PUB));
    my ($client, $song) = new_song();
    my %at;
    $PH->scanUrl($URL, { client => $client, song => $song, cb => sub {
        my ($t) = @_;
        %at = (stream => $song->streamUrl, mark => $song->pluginData('externalStream'), secs => $t->secs,
               title => $t->title, url => $t->url, cleared => [ @Slim::Schema::CLEARED ]);
    } });
    my @scans = scans();
    $scans[0]{args}{cb}->(scanned_track(), undef);
    is_deeply(\%at, { stream => $FINAL, mark => 1, secs => 3115, title => $DISPLAY, url => $URL, cleared => [$URL] },
        'streamUrl, mark, Spotify facts, rename and cache clear');
};

cell '99.1-03 T2 ordering - without the handler accessor getNextTrack answers the error once' => sub {
    my ($client, undef, $track) = new_song();
    my $song = NoSwitchSong->new(master => $client, track => $track, streamUrl => $FINAL);
    $song->pluginData(externalStream => 1);
    my (@ok, @err);
    $PH->getNextTrack($song, sub { push @ok, 1 }, sub { push @err, [@_] });
    is(scalar @ok, 0, 'successCb never');
    is_deeply(\@err, [ ['PLUGIN_SPOTON_EPISODE_UNAVAILABLE'] ], 'errorCb once');
};

cell '99.1-03 T2 deferred die (lookup) - the lookup answer handler dies after scanUrl returned' => sub {
    seed_sf();
    rule(extmeta_response(url => $PUB));
    $Slim::Networking::SimpleAsyncHTTP::DEFER = 1;
    my ($client, $song) = new_song();
    my $cb = scan_url($URL, $song, $client);
    is(scalar @$cb, 0, 'no callback yet');
    $Slim::Utils::Scanner::Remote::DIE = 1;
    ok(eval { Slim::Networking::SimpleAsyncHTTP::fire_deferred(); 1 }, 'nothing propagates');
    is(scalar @$cb, 1, 'callback exactly once');
    is_deeply($cb->[0], [ undef, 'PROBLEM_OPENING_REMOTE_URL' ], 'undef and the open error');
};

cell '99.1-03 T2 deferred die (scanner) - the scanner callback dies later' => sub {
    seed_sf();
    rule(extmeta_response(url => $PUB));
    $Slim::Networking::SimpleAsyncHTTP::DEFER = 1;
    my ($client, $song) = new_song();
    my $cb = scan_url($URL, $song, $client);
    Slim::Networking::SimpleAsyncHTTP::fire_deferred();
    my @scans = scans();
    is(scalar @scans, 1, 'the scanner holds its callback');
    my $dying = bless { content_type => 'mp3' }, 'DyingTrack';
    ok(eval { $scans[0]{args}{cb}->($dying, undef); 1 }, 'nothing propagates');
    is(scalar @$cb, 1, 'callback exactly once');
    is_deeply($cb->[0], [ undef, 'PROBLEM_OPENING_REMOTE_URL' ], 'undef and the open error');
    is($song->streamUrl, $URL, 'streamUrl unset');
    is($song->pluginData('externalStream'), undef, 'no mark');
};

cell '99.1-03 T2 deferred die (caller) - a callback that dies is not called a second time' => sub {
    seed_sf();
    rule(extmeta_response(url => $PUB));
    $Slim::Networking::SimpleAsyncHTTP::DEFER = 1;
    my ($client, $song) = new_song();
    my $calls = 0;
    $PH->scanUrl($URL, { client => $client, song => $song, cb => sub { $calls++; die "caller boom\n" } });
    Slim::Networking::SimpleAsyncHTTP::fire_deferred();
    my @scans = scans();
    ok(eval { $scans[0]{args}{cb}->(scanned_track(), undef); 1 }, 'nothing propagates out of the scanner callback');
    is($calls, 1, 'called once');

    reset_all();
    rule(extmeta_response(file => 1));
    $Slim::Networking::SimpleAsyncHTTP::DEFER = 1;
    ($client, $song) = new_song();
    $calls = 0;
    $PH->scanUrl($URL, { client => $client, song => $song, cb => sub { $calls++; die "caller boom\n" } });
    ok(eval { Slim::Networking::SimpleAsyncHTTP::fire_deferred(); 1 }, 'nothing propagates out of the lookup answer');
    is($calls, 1, 'the pass-through callback called once');
};

cell '99.1-03 T2 late meta - Spotify metadata after the scan replaces the publisher values' => sub {
    my ($client, $song, $scanned, $cb) = hand_off(no_sf => 1, title => undef);
    is($scanned->secs, 2990, 'without a Spotify value the scanner duration stays');
    is($scanned->title, 'Publisher Tag Title', 'and the scanner title');
    $song->duration(2990);
    seed_sf();
    $client->{playing} = $song;
    my $meta = $PH->getMetadataFor($client, $URL);
    is($meta->{title}, $SF_TITLE, 'the seeded record is current (not the placeholder)');
    is($song->duration, 3115, 'song duration replaced');
    is($scanned->secs, 3115, 'track secs replaced');
    is($scanned->title, $DISPLAY, 'track title replaced');

    my ($other, $plain, $track) = new_song(secs => 100);
    $plain->duration(100);
    $other->{playing} = $plain;
    $PH->getMetadataFor($other, $URL);
    is($track->secs, 100, 'a song without the mark keeps its secs');
    is($plain->duration, 100, 'and its duration');
};

cell '99.1-03 T2 display - _displayMeta shows the publisher type and bitrate' => sub {
    my ($client, $song, $scanned) = hand_off();
    $client->{playing} = $song;
    is_deeply({ $PL->_displayMeta($client, $song) }, { type => 'MP3', bitrate => '128kbps CBR', samplesize => '' },
        'MP3 of the scanned track');
    $scanned->bitrate(0);
    is_deeply({ $PL->_displayMeta($client, $song) }, { type => 'MP3', bitrate => '', samplesize => '' },
        'no bitrate from the scan');
};

cell '99.1-03 T2 display - the two part format line is omitted' => sub {
    my ($client, $song, $scanned) = hand_off();
    $client->{playing} = $song;
    is($PL->_formatLineFor($client, $URL), undef, 'no format line');
};

cell '99.1-03 T2 display - a title of the daemon path reads as before' => sub {
    my ($client, $song) = new_song(url => "spoton://episode:$HOSTED");
    $client->{playing} = $song;
    is($PL->_formatLineFor($client, "spoton://episode:$HOSTED"), "OGG 320k \x{00B7} FLAC 16, SpotOn Browse", 'format line');
    is_deeply({ $PL->_displayMeta($client, $song) }, { type => 'FLAC', bitrate => '320k', samplesize => '' }, 'fields');
};

cell '99.1-03 T2 logs - the hand-off logs the host only' => sub {
    my ($client, $song) = hand_off();
    require Plugins::SpotOn::ProtocolHandler::External;
    $PH->getNextTrack($song, sub { }, sub { });
    $EXT_PKG->new({ url => $URL, song => $song, client => $client });
    $prefs->set(streamingMode => 'proxy');
    $EXT_PKG->canDirectStreamSong($client, $song);
    my $log = logged();
    my $n = () = $log =~ /external episode lookup $EXT: external \(host media\.example\.org, source request\)/g;
    is($n, 1, 'L1 once, from the request');
    like($log, qr/INFO scanUrl: external episode $EXT handed to LMS \(host cdn\.example\.org, type mp3, bitrate 128kbps CBR\) \($MAC\)/, 'L4');
    like($log, qr/INFO getNextTrack: external episode $EXT plays through the LMS stream handler \($MAC\)/, 'L6');
    like($log, qr/INFO External: LMS opens the publisher stream itself \(host cdn\.example\.org\) \($MAC\)/, 'L7');
    like($log, qr/INFO External: proxy setting in force, LMS streams the publisher file \($MAC\)/, 'L8');
    unlike($log, qr/SECRET123/, 'no query token');
    unlike($log, qr{/podcast/|/final/}, 'no URL path');
    unlike($log, qr/\Q$ACCT\E/, 'no account id');
};

cell '99.1-03 T2 logs - the second play answers from the cache' => sub {
    hand_off();
    @Slim::Utils::Log::LINES = ();
    my ($client, $song) = new_song();
    scan_url($URL, $song, $client);
    like(logged(), qr/external episode lookup $EXT: external \(host media\.example\.org, source cache\)/, 'L1 from the cache');
    is(scalar(() = reqs()), 1, 'one request for both plays');
    Slim::Utils::Cache->set("spoton_episode_external_$EXT", '');
    @Slim::Utils::Log::LINES = ();
    scan_url($URL, $song, $client);
    like(logged(), qr/external episode lookup $EXT: not external \(reason cached, source cache\)/, 'L2 from the cache');
};

cell '99.1-03 T2 logs - a failure text with a URL is cut' => sub {
    seed_sf();
    rule(extmeta_response(url => $PUB));
    my ($client, $song) = new_song();
    scan_url($URL, $song, $client);
    my @scans = scans();
    $scans[0]{args}{cb}->(undef, "cannot connect to $PUB");
    like(logged(), qr/not playable from the publisher \(cannot connect to <url>\)/, 'the URL is replaced');
    unlike(logged(), qr/SECRET123|\/podcast\//, 'nothing of the URL');
};

cell '99.1-03 T2 static - External has five subs and the lookup uses the SpClient pipeline' => sub {
    my $slurp = sub { open(my $fh, '<', "$project_dir/$_[0]") or die "$_[0]: $!"; local $/; return <$fh> };
    my $x = $slurp->('Plugins/SpotOn/ProtocolHandler/External.pm');
    is_deeply([ sort($x =~ /^sub (\w+)/mg) ], [ qw(canDirectStreamSong formatOverride getIcon getMetadataFor new) ], 'no other sub');
    my ($new) = $slurp->('Plugins/SpotOn/API/SpClient.pm') =~ /^(sub getEpisodeExternalUrl .*?)^# getShow\(/ms;
    ok(defined $new, 'the lookup code was found');
    like($new, qr/->_request\('post', EXTMETA_PATH/, 'through _request');
    unlike($new, qr/SimpleAsyncHTTP/, 'no direct request');
};

# ============================================================
# 99.1-04: review findings
# ============================================================

{
    package WatchClient;
    our @ISA = ('MockClient');
    sub isPlaying          { return 1 }
    sub songElapsedSeconds { return $_[0]{elapsed} }
    sub execute            { push @{ $_[0]{exec} }, $_[1] }
}
{
    package WatchRequest;
    sub client { return $_[0]{client} }
}
{
    package UnsupportedBackend;
    sub notify { return 'unsupported' }
}

sub armed { map { $_->[2] } @Slim::Utils::Timers::queue }

# a playing song near the end of its Spotify duration, on the daemon path or handed to LMS
sub watched_song {
    my (%o) = @_;
    my ($client, $song);
    if ($o{external}) {
        my $scanned;
        ($client, $song, $scanned) = hand_off();
    }
    else {
        ($client, $song) = new_song(url => "spoton://episode:$HOSTED");
        $song->duration(3115);
    }
    bless $client, 'WatchClient';
    $client->{playing} = $song;
    $client->{elapsed} = 3113;
    $client->{exec}    = [];
    $Plugins::SpotOn::Unified::DaemonManager::BACKEND_OBJ = bless {}, 'UnsupportedBackend';
    @Slim::Utils::Timers::queue = ();
    return ($client, $song);
}

cell '99.1-04 A1-CR-1 control - a daemon song past its duration is still force-skipped' => sub {
    my ($client) = watched_song();
    Plugins::SpotOn::Plugin::_onNewSongWatchdog(bless { client => $client }, 'WatchRequest');
    is_deeply([ armed() ], [ \&Plugins::SpotOn::Plugin::_prefetchWatchdog ], 'newsong arms the watchdog');
    Plugins::SpotOn::Plugin::_prefetchWatchdog($client);
    Plugins::SpotOn::Plugin::_prefetchHangCheck($client);
    is_deeply($client->{exec}, [ [ 'playlist', 'jump', '+1' ] ], 'the hang check skips');
};

cell '99.1-04 A1-CR-1 watchdog - a song handed to LMS arms nothing' => sub {
    my ($client) = watched_song(external => 1);
    Plugins::SpotOn::Plugin::_onNewSongWatchdog(bless { client => $client }, 'WatchRequest');
    is_deeply([ armed() ], [], 'newsong arms no watchdog');
    Plugins::SpotOn::Plugin::_prefetchWatchdog($client);
    is_deeply([ armed() ], [], 'the watchdog poll arms neither a poll nor a hang check');
};

cell '99.1-04 A1-CR-1 watchdog deferred - newsong before playingSong, the song handed to LMS arms nothing' => sub {
    my ($client, $song) = watched_song(external => 1);
    $client->{playing} = undef;
    Plugins::SpotOn::Plugin::_onNewSongWatchdog(bless { client => $client }, 'WatchRequest');
    my @q = @Slim::Utils::Timers::queue;
    is(scalar @q, 1, 'the deferred check is queued');
    @Slim::Utils::Timers::queue = ();
    $client->{playing} = $song;
    $q[0][2]->($client);
    is_deeply([ armed() ], [], 'no watchdog armed');
};

cell '99.1-04 A1-CR-1 hang check - a trigger left from before never skips a song handed to LMS' => sub {
    my ($client, $song) = watched_song();
    Plugins::SpotOn::Plugin::_prefetchWatchdog($client);
    is_deeply([ armed() ], [ \&Plugins::SpotOn::Plugin::_prefetchHangCheck ], 'armed on the daemon path');
    $song->pluginData(externalStream => 1);
    Plugins::SpotOn::Plugin::_prefetchHangCheck($client);
    is_deeply($client->{exec}, [], 'no skip');
};

# LMS caches 'soc' under the spoton url whenever something asks by the url string (getFormatForURL), and would
# then deliver the publisher bytes as raw PCM: the handler answers the format from the scanned track instead
cell '99.1-04 A1-CR-2 format - External answers the type of the scanned track' => sub {
    my ($client, $song, $scanned) = hand_off();
    require Plugins::SpotOn::ProtocolHandler::External;
    is($PH->getFormatForURL($URL), 'soc', 'the url alone still says soc');
    ok($EXT_PKG->can('formatOverride'), 'External overrides the format');
    is(eval { $EXT_PKG->formatOverride($song) }, 'mp3', 'mp3 from the scanned track');
    $scanned->content_type('mp4');
    is(eval { $EXT_PKG->formatOverride($song) }, 'mp4', 'mp4 from the scanned track');
};

# LMS 8.0 and 8.1 set streamUrl to the track url again after the scan (Player/Song.pm), which after the
# rename is the playlist url: there the episode stays on the daemon path
cell '99.1-04 A1-WR-1 old LMS - 8.0 and 8.1 keep the daemon path without a lookup' => sub {
    for my $version ('8.0.0', '8.1.1') {
        reset_all();
        local $::VERSION = $version;
        seed_sf();
        rule(extmeta_response(url => $PUB));
        my ($client, $song) = new_song();
        my $cb = scan_url($URL, $song, $client);
        is(scalar @$cb, 1, "$version: callback exactly once");
        is($cb->[0][0], $song->currentTrack, "$version: with the unchanged current track");
        is(scalar(() = reqs()), 0, "$version: no lookup");
        is(scalar(() = scans()), 0, "$version: no scanner call");
    }
};

cell '99.1-04 A1-WR-1 old LMS - 8.2 hands the episode off' => sub {
    local $::VERSION = '8.2.0';
    my ($client, $song) = hand_off();
    is($song->streamUrl, $FINAL, 'streamUrl is the final URL');
    is($song->pluginData('externalStream'), 1, 'the song carries the mark');
};

# LMS hands both scans of one publisher URL the same track object (Utils/Scanner/Remote.pm), and the first
# scan has renamed it to the playlist url by the time the second one answers
cell '99.1-04 A1-WR-2 overlap - two scans that get the same track both stream an http URL' => sub {
    seed_sf();
    rule(extmeta_response(url => $PUB));
    my ($client1, $song1) = new_song();
    my ($client2, $song2) = new_song();
    my $cb1 = scan_url($URL, $song1, $client1);
    my $cb2 = scan_url($URL, $song2, $client2);
    my @scans = scans();
    is(scalar @scans, 2, 'two scans');
    my $shared = scanned_track();
    $scans[0]{args}{cb}->($shared, undef);
    $scans[1]{args}{cb}->($shared, undef);
    is($song1->streamUrl, $FINAL, 'the first song streams the final URL');
    is($song2->streamUrl, $PUB, 'the second song streams the publisher URL, not the playlist url');
    is(scalar @$cb1, 1, 'first callback once');
    is(scalar @$cb2, 1, 'second callback once');
};

cell '99.1-04 A1-WR-2 overlap - a second scanner answer changes nothing' => sub {
    my ($client, $song, $scanned, $cb) = hand_off();
    my @scans = scans();
    $song->streamUrl('https://kept.example.org/x.mp3');
    $scans[0]{args}{cb}->($scanned, undef);
    is($song->streamUrl, 'https://kept.example.org/x.mp3', 'streamUrl not written again');
    is(scalar @$cb, 1, 'callback exactly once');
};

# the timers armed for one song
sub timers_of { my ($obj) = @_; return grep { ref $_->[0] && $_->[0] == $obj } @Slim::Utils::Timers::queue }
sub fire { my ($timer) = @_; $timer->[2]->($timer->[0]) }
sub due_in { my ($timer) = @_; return $timer->[1] - Time::HiRes::time() }

cell '99.1-04 A1-WR-3 deadline - a lookup that never answers falls back to the daemon path' => sub {
    seed_sf();
    rule(extmeta_response(url => $PUB));
    $Slim::Networking::SimpleAsyncHTTP::DEFER = 1;
    my ($client, $song) = new_song();
    my $cb = scan_url($URL, $song, $client);
    my @t = timers_of($song);
    is(scalar @t, 1, 'one deadline armed');
    my $due = @t ? due_in($t[0]) : 0;
    ok($due > 3 && $due <= 10, 'a few seconds ahead');
    fire($t[0]) if @t;
    is(scalar @$cb, 1, 'callback exactly once');
    is($cb->[0] && $cb->[0][0], $song->currentTrack, 'with the unchanged current track');
    Slim::Networking::SimpleAsyncHTTP::fire_deferred();
    is(scalar(() = scans()), 0, 'the late lookup answer starts no scan');
    is(scalar @$cb, 1, 'and no second callback');
    is($song->pluginData('externalStream'), undef, 'no mark');
};

cell '99.1-04 A1-WR-3 deadline - a scan that never answers fails the open after the stream timeout' => sub {
    seed_sf();
    rule(extmeta_response(url => $PUB));
    Slim::Utils::Prefs::preferences('server')->set(remotestreamtimeout => 30);
    my ($client, $song, $track) = new_song();
    my $cb = scan_url($URL, $song, $client);
    is(scalar @$cb, 0, 'no callback yet');
    my @t = timers_of($song);
    is(scalar @t, 1, 'one deadline armed, the lookup one is gone');
    my $due = @t ? due_in($t[0]) : 0;
    ok($due > 30 && $due <= 45, 'behind LMS\'s own stream timeout');
    fire($t[0]) if @t;
    is_deeply($cb, [ [ undef, 'PROBLEM_CONNECTING' ] ], 'one error answer');
    my @scans = scans();
    $scans[0]{args}{cb}->(scanned_track(), undef);
    is(scalar @$cb, 1, 'no second callback');
    is($song->pluginData('externalStream'), undef, 'the late scan marks nothing');
    is($song->streamUrl, $URL, 'and leaves streamUrl');
    is($track->url, $URL, 'and the playlist track');
};

cell '99.1-04 A1-WR-3 deadline - an answered scanUrl leaves no timer behind' => sub {
    my ($client, $song) = hand_off();
    is(scalar(() = timers_of($song)), 0, 'after the hand-off');
    reset_all();
    rule(extmeta_response(file => 1));
    $Slim::Networking::SimpleAsyncHTTP::DEFER = 1;
    ($client, $song) = new_song();
    scan_url($URL, $song, $client);
    Slim::Networking::SimpleAsyncHTTP::fire_deferred();
    is(scalar(() = timers_of($song)), 0, 'after a pass-through');
};

# For an mp3 on a plain-http final URL LMS calls back early and keeps reading the file: it then writes the
# publisher's length, ID3 title and embedded art into the track it handed over (Utils/Scanner/Remote.pm)
cell '99.1-04 A3-WR-1 late writes - the next metadata call restores title, duration and no cover' => sub {
    my ($client, $song, $scanned) = hand_off();
    $client->{playing} = $song;
    $scanned->secs(2990);
    $scanned->title('Publisher Tag Title');
    $scanned->cover(4711);
    require Plugins::SpotOn::ProtocolHandler::External;
    $EXT_PKG->getMetadataFor($client, $URL);
    is($scanned->secs, 3115, 'duration restored');
    is($scanned->title, $DISPLAY, 'title restored');
    is($scanned->cover, 0, 'no cover from the publisher file');
};

cell '99.1-04 A1-IN-2 display - the song info format row shows the publisher type' => sub {
    my ($client, $song, $scanned) = hand_off();
    $client->{playing} = $song;
    is_deeply(eval { Plugins::SpotOn::Plugin::_infoContentType($client, $URL) },
        { type => 'text', label => 'TYPE', name => 'MP3' }, 'MP3, not the daemon format');

    my ($other, $plain) = new_song(url => "spoton://episode:$HOSTED");
    $other->{playing} = $plain;
    is(eval { Plugins::SpotOn::Plugin::_infoContentType($other, "spoton://episode:$HOSTED")->{name} }, 'FLAC',
        'a title of the daemon path keeps the daemon format');
};

cell '99.1-04 A1-IN-4 gate - a backend that cannot be named keeps the daemon path' => sub {
    seed_sf();
    rule(extmeta_response(url => $PUB));
    my ($client, $song) = new_song();
    no warnings 'redefine';
    local *Plugins::SpotOn::Unified::DaemonManager::backendName = sub { die "backend boom\n" };
    my $cb = scan_url($URL, $song, $client);
    is(scalar @$cb, 1, 'callback exactly once');
    is($cb->[0][0], $song->currentTrack, 'with the unchanged current track');
    is(scalar(() = reqs()), 0, 'no lookup');
};

cell '99.1-04 A1-IN-4 switch - a handler module that does not load answers LMS with an error' => sub {
    my ($client, $song, $scanned) = hand_off();
    local $INC{'Plugins/SpotOn/ProtocolHandler/External.pm'};
    delete $INC{'Plugins/SpotOn/ProtocolHandler/External.pm'};
    local @INC = (sub { die "no External\n" if $_[1] eq 'Plugins/SpotOn/ProtocolHandler/External.pm'; return }, @INC);
    my (@ok, @err);
    ok(eval { $PH->getNextTrack($song, sub { push @ok, 1 }, sub { push @err, [@_] }); 1 }, 'nothing propagates');
    is(scalar @ok, 0, 'no success');
    is_deeply(\@err, [ [ 'PLUGIN_SPOTON_EPISODE_UNAVAILABLE' ] ], 'one error');
};

cell '99.1-04 A1-IN-4 title - without a Spotify title the publisher url is never the track title' => sub {
    rule(extmeta_response(url => $PUB));
    for my $own ('https://media.example.org/podcast/ep.mp3?token=SECRET123', '') {
        reset_all();
        rule(extmeta_response(url => $PUB));
        my ($client, $song) = new_song(title => undef);
        scan_url($URL, $song, $client);
        my $scanned = scanned_track();
        $scanned->title($own);
        my @scans = scans();
        $scans[0]{args}{cb}->($scanned, undef);
        is($scanned->title, 'Loading...', length $own ? 'a url title is replaced' : 'an empty title is replaced');
    }
};

# a die late in the take-over: LMS drops the failed song, and no cell may rest on the die being first
{
    package DyingCoverTrack;
    our @ISA = ('MockTrack');
    sub cover { die "cover boom\n" }
}

cell '99.1-04 A3-IN-2 late die - a die late in the take-over leaves no mark and no stream url' => sub {
    seed_sf();
    rule(extmeta_response(url => $PUB));
    my ($client, $song) = new_song();
    my $cb = scan_url($URL, $song, $client);
    my $scanned = bless scanned_track(), 'DyingCoverTrack';
    my @scans = scans();
    $scans[0]{args}{cb}->($scanned, undef);
    is_deeply($cb, [ [ undef, 'PROBLEM_OPENING_REMOTE_URL' ] ], 'one error answer');
    is($song->pluginData('externalStream'), undef, 'no mark');
    is($song->streamUrl, $URL, 'streamUrl unset');
};

# hand-off branches of the take-over (99.1-04 A3-IN-3)
sub take_over {
    my (%o) = @_;
    rule(extmeta_response(url => $o{publisher} // $PUB));
    my ($client, $song) = new_song(%o);
    scan_url($URL, $song, $client);
    my $scanned = scanned_track();
    $scanned->url($o{scanned_url}) if $o{scanned_url};
    my @scans = scans();
    $scans[0]{args}{cb}->($scanned, undef) if @scans;
    return ($client, $song, $scanned);
}

cell '99.1-04 A3-IN-3 repair - a %21 the scanner turned into ! is restored' => sub {
    seed_sf();
    my (undef, $song) = take_over(scanned_url => 'https://cdn.example.org/a!b.mp3',
        publisher => 'https://media.example.org/a%21b.mp3');
    is($song->streamUrl, 'https://cdn.example.org/a%21b.mp3', 'the ! is encoded again');
};

cell '99.1-04 A3-IN-3 repair - a ! the publisher wrote itself stays' => sub {
    seed_sf();
    my (undef, $song) = take_over(scanned_url => 'https://cdn.example.org/a!b.mp3',
        publisher => 'https://media.example.org/a!b.mp3');
    is($song->streamUrl, 'https://cdn.example.org/a!b.mp3', 'unchanged');
};

cell '99.1-04 A3-IN-3 duration - without a Spotify record the playlist entry keeps its secs' => sub {
    my (undef, $song, $scanned) = take_over(secs => 1234);
    is($scanned->secs, 1234, 'track secs from the playlist entry, not the scan');
    is($song->duration, 1234, 'song duration too');
};

cell '99.1-04 A3-IN-3 title - an untitled playlist entry takes the Spotify record' => sub {
    seed_sf();
    my (undef, undef, $scanned) = take_over(title => undef);
    is($scanned->title, $DISPLAY, 'title and show from the record, not the publisher tag');
};

# the secrecy cells read logged(): a second log argument or a debug line must not slip past (99.1-04 A3-IN-5)
cell '99.1-04 A3-IN-5 log stub - every argument and debug lines are recorded' => sub {
    my $stub = Slim::Utils::Log::logger('x');
    $stub->info('one ', 'two');
    $stub->debug('three ', 'four');
    like(logged(), qr/^INFO one two$/m, 'both arguments of an info call');
    like(logged(), qr/^DEBUG three four$/m, 'a debug call');
};

# pinned as it is (99.1-04 A3-IN-6): a playlist entry that is not live has not been looked up, so SpotOn does
# not know it is hosted elsewhere and shows the daemon path's format line until it plays
cell '99.1-04 A3-IN-6 display - a queued external episode shows the daemon format line until it plays' => sub {
    my ($client) = new_song();
    my (undef, $playing) = new_song(url => "spoton://episode:$HOSTED");
    $client->{playing} = $playing;
    is($PL->_formatLineFor($client, $URL), "OGG 320k \x{00B7} FLAC 16, SpotOn Browse", 'the daemon format line');
};

cell '99.1-04 A4-IN-2 logs - the lookup verdict lines carry the player' => sub {
    hand_off();
    like(logged(), qr/external episode lookup $EXT: external \(host media\.example\.org, source request\) \($MAC\)$/m, 'external, request');
    for my $case (
        [ extmeta_response(url => ''),  qr/not external \(reason no_external_url, source request\) \($MAC\)$/m, 'not external' ],
        [ "\xff\xff\xff",            qr/failed \(reason undecodable\) \($MAC\)$/m,                          'failed' ],
    ) {
        my ($answer, $want, $label) = @$case;
        reset_all();
        seed_sf();
        rule($answer);
        my ($client, $song) = new_song();
        scan_url($URL, $song, $client);
        like(logged(), $want, $label);
    }
};

# LMS's late scan also puts the embedded art into its own cache, and RemoteTrack::coverArt reads it from there
# without looking at the cover field (99.1-04 RR1-IN-1)
cell '99.1-04 RR1-IN-1 late art - the publisher image leaves LMS\'s cover cache' => sub {
    my ($client, $song) = hand_off();
    $client->{playing} = $song;
    $Slim::Utils::Cache::CORE{"cover_$URL"} = { image => 'PUBLISHER', type => 'image/jpeg' };
    require Plugins::SpotOn::ProtocolHandler::External;
    $EXT_PKG->getMetadataFor($client, $URL);
    is($Slim::Utils::Cache::CORE{"cover_$URL"}, undef, 'no publisher image under the episode url');

    my ($other, $plain) = new_song(url => "spoton://episode:$HOSTED");
    $other->{playing} = $plain;
    $Slim::Utils::Cache::CORE{"cover_spoton://episode:$HOSTED"} = { image => 'OTHER' };
    $PH->getMetadataFor($other, "spoton://episode:$HOSTED");
    ok($Slim::Utils::Cache::CORE{"cover_spoton://episode:$HOSTED"}, 'a title of the daemon path keeps its entry');
};

# the two timer branches behind the lookup answer (99.1-04 RR1-IN-2)
cell '99.1-04 RR1-IN-2 deadline - the lookup deadline is gone once the scan runs' => sub {
    seed_sf();
    rule(extmeta_response(url => $PUB));
    $Slim::Networking::SimpleAsyncHTTP::DEFER = 1;
    my ($client, $song) = new_song();
    my $cb = scan_url($URL, $song, $client);
    my ($lookup) = timers_of($song);
    ok($lookup, 'the lookup deadline is armed');
    Slim::Networking::SimpleAsyncHTTP::fire_deferred();
    is(scalar(() = scans()), 1, 'the late but timely answer starts the scan');
    my @t = timers_of($song);
    is(scalar @t, 1, 'one timer while the scan runs');
    ok(@t && $t[0][2] != $lookup->[2], 'and it is not the lookup deadline');
    my @scans = scans();
    $scans[0]{args}{cb}->(scanned_track(), undef);
    is(scalar @$cb, 1, 'callback exactly once');
    is($song->pluginData('externalStream'), 1, 'handed off');
};

cell '99.1-04 RR1-IN-2 deadline - a scanner that answers at once leaves no timer' => sub {
    seed_sf();
    rule(extmeta_response(url => $PUB));
    my ($client, $song) = new_song();
    require Slim::Utils::Scanner::Remote;
    no warnings 'redefine';
    local *Slim::Utils::Scanner::Remote::scanURL = sub {
        my ($class, $url, $args) = @_;
        $args->{cb}->(scanned_track(), undef);
    };
    my $cb = scan_url($URL, $song, $client);
    is(scalar @$cb, 1, 'callback exactly once');
    is($song->pluginData('externalStream'), 1, 'handed off');
    is(scalar(() = timers_of($song)), 0, 'no timer left');
};

# ============================================================
# 99.1-06: the publisher redirect over HTTP/1.1 (GAP_991_05)
# ============================================================

# GH #239: the publisher's redirect host answers 426 to HTTP/1.0, the media host takes any version
my $PUB426 = 'https://proxy426.example.org/ep.mp3?token=SECRET123';
my $MEDIA  = 'https://media.example.net/final/ep.mp3';

sub model_426 {
    %Slim::Networking::Async::HTTP::HOSTS = (
        'proxy426.example.org' => sub {
            my ($request) = @_;
            return (426) unless ($request->protocol // 'HTTP/1.0') eq 'HTTP/1.1';
            return (302, Location => $MEDIA);
        },
        'media.example.net' => sub { return (206) },
    );
}

sub sent { @Slim::Networking::Async::HTTP::SENT }

# LMS's remote scanner asks with HTTP/1.0 (Utils/Scanner/Remote.pm:205); $asked gets every scanned URL
sub scanner_model {
    my ($asked) = @_;
    return sub {
        my ($class, $url, $args) = @_;
        push @$asked, $url;
        my ($code, $final) = Slim::Networking::Async::HTTP::answer_chain($url, 'HTTP/1.0');
        return $args->{cb}->(undef, '426 Upgrade Required') unless $code && $code =~ /\A2\d\d\z/;
        $args->{cb}->(MockTrack->new(url => $final, content_type => 'mp3', bitrate => 128000, secs => 2990,
                                     title => 'Publisher Tag Title', redir => $url), undef);
    };
}

cell '99.1-06 G1 handoff - the redirect is followed over HTTP/1.1 and LMS scans and streams the final URL' => sub {
    seed_sf();
    rule(extmeta_response(url => $PUB426));
    model_426();
    require Slim::Utils::Scanner::Remote;
    my @asked;
    no warnings 'redefine';
    local *Slim::Utils::Scanner::Remote::scanURL = scanner_model(\@asked);
    my ($client, $song) = new_song();
    my $cb = scan_url($URL, $song, $client);

    my @sent = sent();
    ok(@sent >= 2, 'the resolver asked, and the redirect was followed');
    is($sent[0] && $sent[0]{url}, $PUB426, 'first request: the publisher URL');
    is($sent[0] && $sent[0]{method}, 'GET', 'a GET');
    is($sent[0] && $sent[0]{range}, 'bytes=0-1', 'ranged');
    is_deeply([ map { $_->{protocol} } @sent ], [ ('HTTP/1.1') x @sent ], 'every request of the chain is HTTP/1.1');

    is_deeply(\@asked, [ $MEDIA ], 'the scanner got the final URL, once, and nothing on the 426 host');
    is($song->streamUrl, $MEDIA, 'streamUrl is the final URL');
    is($song->pluginData('externalStream'), 1, 'the song carries the mark');
    is(scalar @$cb, 1, 'callback exactly once');
    my $scanned = @$cb ? $cb->[0][0] : undef;
    is($scanned && $scanned->url, $URL, 'with the scanned track, renamed to the playlist url');

    lms_swap($song, $scanned) if $scanned;
    require Plugins::SpotOn::ProtocolHandler::External;
    $EXT_PKG->new({ url => $URL, song => $song, client => $client });
    my $opened = @Slim::Player::Protocols::HTTPS::NEW_ARGS ? $Slim::Player::Protocols::HTTPS::NEW_ARGS[-1]{url} : '';
    is($opened, $MEDIA, 'External opens the final URL');
    my ($code) = Slim::Networking::Async::HTTP::answer_chain($opened, 'HTTP/1.0');
    like($code // '', qr/\A2\d\d\z/, 'which answers LMS\'s HTTP/1.0 stream request');

    my $log = logged();
    like($log, qr/INFO scanUrl: external episode $EXT: publisher redirect resolved over HTTP\/1\.1 \(hosts proxy426\.example\.org -> media\.example\.net, scheme https, hops 1\) \($MAC\)/,
        'the success line names both hosts, the scheme and the hops');
    unlike($log, qr/SECRET123/, 'no query token');
    unlike($log, qr{/ep\.mp3|/final/}, 'no URL path');
};

# ------------------------------------------------------------
# G2: bounds, fallback, model, log lines
# ------------------------------------------------------------
my $MOVED = 'https://proxy426.example.org/moved/ep.mp3';

sub redirect_to { my ($code, $location) = @_; return sub { return ($code, Location => $location) } }
sub answers     { my (@answer) = @_; return sub { return @answer } }

# one play of the 426-host episode on a hosts table; the scanner stub records what LMS would scan
sub resolve_play {
    my (%hosts) = @_;
    seed_sf();
    rule(extmeta_response(url => $PUB426));
    %Slim::Networking::Async::HTTP::HOSTS = %hosts;
    my ($client, $song) = new_song();
    my $cb = scan_url($URL, $song, $client);
    return ($client, $song, $cb);
}

sub scanned_urls  { return [ map { $_->{url} } scans() ] }
sub finish_scan   { my @s = scans(); $s[-1]{args}{cb}->(scanned_track(), undef) if @s }
sub warn_lines    { return grep { /publisher redirect not resolved/ } @Slim::Utils::Log::LINES }
sub ok_lines      { return grep { /publisher redirect resolved/ } @Slim::Utils::Log::LINES }
sub resolve_timers { return grep { ref $_->[0] eq 'HASH' } @Slim::Utils::Timers::queue }
sub disconnects_of { my ($http) = @_; return scalar grep { $_ == $http } @Slim::Networking::Async::HTTP::DISCONNECTS }

# exactly one WARN line with this reason and the publisher host, no other host and no success line
sub warn_is {
    my ($reason, $name) = @_;
    my @w = warn_lines();
    is_deeply(\@w, [ "WARN scanUrl: external episode $EXT: publisher redirect not resolved ($reason), "
        . "LMS gets the publisher URL (host proxy426.example.org) ($MAC)" ], $name // "one WARN line: $reason");
    is(scalar(() = ok_lines()), 0, 'no success line');
}

# the publisher URL is scanned and scanUrl answers once
sub falls_back {
    my ($cb) = @_;
    is_deeply(scanned_urls(), [ $PUB426 ], 'LMS scans the unchanged publisher URL, once');
    finish_scan();
    is(scalar @$cb, 1, 'callback exactly once');
    is(scalar(() = resolve_timers()), 0, 'no resolver timer left');
}

cell '99.1-06 G2 status426 - a publisher that refuses HTTP/1.1 too keeps the fail path of today' => sub {
    seed_sf();
    rule(extmeta_response(url => $PUB426));
    %Slim::Networking::Async::HTTP::HOSTS = ('proxy426.example.org' => answers(426));
    require Slim::Utils::Scanner::Remote;
    my @asked;
    no warnings 'redefine';
    local *Slim::Utils::Scanner::Remote::scanURL = scanner_model(\@asked);
    my ($client, $song) = new_song();
    my $cb = scan_url($URL, $song, $client);
    is_deeply(\@asked, [ $PUB426 ], 'the scanner got the unchanged publisher URL');
    is_deeply($cb, [ [ undef, '426 Upgrade Required' ] ], 'one error answer');
    is($song->pluginData('externalStream'), undef, 'no mark');
    warn_is('status 426');
};

cell '99.1-06 G2 loop - two hosts that redirect to each other end at the hop bound' => sub {
    my ($client, $song, $cb) = resolve_play(
        'proxy426.example.org' => redirect_to(302, 'https://b.example.net/x'),
        'b.example.net'        => redirect_to(302, $PUB426));
    my @sent = sent();
    is(scalar @sent, 8, '7 followed redirects, 8 requests');
    is_deeply([ map { $_->{protocol} } @sent ], [ ('HTTP/1.1') x @sent ], 'each HTTP/1.1');
    is($sent[0] && $sent[0]{max}, 7, 'the whole budget on the first request');
    warn_is('redirect limit');
    falls_back($cb);
};

cell '99.1-06 G2 hopbound - the bound holds across a 308 and for a 302 without Location' => sub {
    my %hosts = (
        'proxy426.example.org' => redirect_to(301, 'https://h1.example.net/a'),
        'h1.example.net'       => redirect_to(301, 'https://h2.example.net/a'),
        'h2.example.net'       => redirect_to(308, 'https://h3.example.net/a'),
        'h3.example.net'       => redirect_to(301, 'https://h4.example.net/a'),
        'h4.example.net'       => redirect_to(301, 'https://h3.example.net/a'));
    my ($client, $song, $cb) = resolve_play(%hosts);
    my @sent = sent();
    is($sent[3] && $sent[3]{url}, 'https://h3.example.net/a', 'the 308 hop is followed');
    is($sent[3] && $sent[3]{max}, 4, 'with the remaining budget of 7 minus 3');
    is(scalar @sent, 8, '7 hops in total');
    is_deeply([ map { $_->{protocol} } @sent ], [ ('HTTP/1.1') x @sent ], 'each HTTP/1.1');
    warn_is('redirect limit');
    falls_back($cb);

    reset_all();
    my $asked = 0;
    ($client, $song, $cb) = resolve_play(
        'proxy426.example.org' => sub {
            return (++$asked <= 7 ? 301 : 308, Location => 'https://proxy426.example.org/again');
        });
    is(scalar(() = sent()), 8, 'a 308 on a spent budget is not followed');
    warn_is('redirect limit', 'one WARN line: redirect limit, spent budget');
    falls_back($cb);

    reset_all();
    ($client, $song, $cb) = resolve_play('proxy426.example.org' => answers(302));
    is(scalar(() = sent()), 1, 'a 302 without Location is not followed');
    warn_is('redirect limit', 'one WARN line: redirect limit, no Location');
    falls_back($cb);
};

cell '99.1-06 G2 deadline - a transport that never answers falls back after the resolve deadline' => sub {
    $Slim::Networking::Async::HTTP::DEFER = 1;
    my ($client, $song, $cb) = resolve_play('proxy426.example.org' => redirect_to(302, $MEDIA),
                                            'media.example.net'    => answers(206));
    is(scalar(() = scans()), 0, 'nothing scanned yet');
    my @t = resolve_timers();
    is(scalar @t, 1, 'one resolver timer, keyed on the call state');
    my $due = @t ? due_in($t[0]) : 0;
    ok($due > 5 && $due <= 8, 'about 8 s ahead');
    fire($t[0]) if @t;
    my @sent = sent();
    ok(@sent && disconnects_of($sent[0]{http}), 'the request in flight is disconnected');
    warn_is('timeout');
    is_deeply(scanned_urls(), [ $PUB426 ], 'LMS scans the publisher URL');
    $Slim::Networking::Async::HTTP::DEFER = 0;
    Slim::Networking::Async::HTTP::fire_deferred();
    warn_is('timeout', 'the late answer adds no line');
    falls_back($cb);
};

cell '99.1-06 G2 nothttp - a Location of another scheme is never scanned or connected to' => sub {
    my $refuse = \&Slim::Networking::Async::HTTP::_error;
    for my $code (302, 308) {
        reset_all();
        my $warned_at_refusal;
        no warnings 'redefine';
        local *Slim::Networking::Async::HTTP::_error = sub {
            $warned_at_refusal = scalar(() = warn_lines()) if $_[1] =~ /non-HTTP/;
            return $refuse->(@_);
        };
        my ($client, $song, $cb) = resolve_play(
            'proxy426.example.org' => redirect_to($code, 'ftp://files.example.net/ep.mp3?token=SECRET123'));
        is_deeply([ map { $_->{url} } sent() ], [ $PUB426 ], "$code: only the publisher URL was requested");
        warn_is('not http', "$code: one WARN line: not http");
        # LMS follows the 302 and refuses the URL only afterwards: onRedirect has ended the resolve by then
        is($warned_at_refusal, $code == 302 ? 1 : undef, "$code: ended before LMS refused the URL");
        falls_back($cb);
    }
};

cell '99.1-06 G2 308 - SpotOn follows a 308 itself, over HTTP/1.1, as one hop' => sub {
    my ($client, $song, $cb) = resolve_play('proxy426.example.org' => redirect_to(308, $MEDIA),
                                            'media.example.net'    => answers(206));
    my @sent = sent();
    is(scalar @sent, 2, 'two requests');
    is($sent[1] && $sent[1]{url}, $MEDIA, 'the second one to the Location');
    is($sent[1] && $sent[1]{protocol}, 'HTTP/1.1', 'HTTP/1.1');
    is($sent[1] && $sent[1]{method}, 'GET', 'a GET');
    is($sent[1] && $sent[1]{range}, 'bytes=0-1', 'ranged');
    is($sent[1] && $sent[1]{max}, 6, 'the remaining budget');
    ok(@sent == 2 && $sent[0]{http} != $sent[1]{http} && disconnects_of($sent[0]{http}), 'a new socket, the old one closed');
    is_deeply(scanned_urls(), [ $MEDIA ], 'LMS scans the final URL');
    like(logged(), qr/publisher redirect resolved over HTTP\/1\.1 \(hosts proxy426\.example\.org -> media\.example\.net, scheme https, hops 1\)/, 'one hop');
    finish_scan();
    is(scalar @$cb, 1, 'callback exactly once');
};

cell '99.1-06 G2 relative - a path-absolute Location resolves against the current URL' => sub {
    for my $code (302, 308) {
        reset_all();
        my ($client, $song, $cb) = resolve_play('proxy426.example.org' => sub {
            my ($request) = @_;
            return $request->uri->path eq '/ep.mp3' ? ($code, Location => '/moved/ep.mp3') : (206);
        });
        is_deeply(scanned_urls(), [ $MOVED ], "$code: LMS scans the resolved URL on the same host");
    }
};

cell '99.1-06 G2 plainhttp - a final URL on plain http is handed off' => sub {
    my $plain = 'http://plain.example.net/final/ep.mp3';
    my ($client, $song, $cb) = resolve_play('proxy426.example.org' => redirect_to(302, $plain),
                                            'plain.example.net'    => answers(206));
    is_deeply(scanned_urls(), [ $plain ], 'LMS scans it');
    like(logged(), qr/publisher redirect resolved over HTTP\/1\.1 \(hosts proxy426\.example\.org -> plain\.example\.net, scheme http, hops 1\)/, 'scheme http');
};

cell '99.1-06 G2 nobody - every request is ranged and closed at the headers' => sub {
    my ($client, $song, $cb) = resolve_play('proxy426.example.org' => answers(206));
    my @sent = sent();
    is(scalar @sent, 1, 'one request');
    is($sent[0] && $sent[0]{method}, 'GET', 'a GET');
    is($sent[0] && $sent[0]{range}, 'bytes=0-1', 'ranged');
    is(@sent ? disconnects_of($sent[0]{http}) : 0, 1, 'disconnected at the headers');
    is($sent[0] && $sent[0]{args}{Timeout}, 8, 'the transport timeout is the resolve deadline');

    reset_all();
    ($client, $song, $cb) = resolve_play('proxy426.example.org' => redirect_to(302, $MEDIA),
                                         'media.example.net'    => answers(206));
    @sent = sent();
    is_deeply([ map { "$_->{method} $_->{range}" } @sent ], [ ('GET bytes=0-1') x 2 ], 'every hop a ranged GET');
    is(@sent ? disconnects_of($sent[-1]{http}) : 0, 2, 'closed at the redirect and at the headers');
};

cell '99.1-06 G2 hops0 - a publisher that answers 206 directly is handed off unchanged' => sub {
    my ($client, $song, $cb) = resolve_play('proxy426.example.org' => answers(206));
    is_deeply(scanned_urls(), [ $PUB426 ], 'LMS scans the publisher URL');
    like(logged(), qr/publisher redirect resolved over HTTP\/1\.1 \(hosts proxy426\.example\.org -> proxy426\.example\.org, scheme https, hops 0\)/, 'hops 0');
    is(scalar(() = warn_lines()), 0, 'no WARN line');
    is(scalar(() = resolve_timers()), 0, 'no resolver timer left');
    finish_scan();
    is(scalar @$cb, 1, 'callback exactly once');
    is($song->pluginData('externalStream'), 1, 'handed off');
};

cell '99.1-06 G2 secrecy - no log line carries a token, a path or a query' => sub {
    my $secret = 'https://media.example.net/private/p/ep.mp3?token=SECRET123';
    my @all;
    my %play = (
        success   => [ 'proxy426.example.org' => redirect_to(302, $secret), 'media.example.net' => answers(206) ],
        status    => [ 'proxy426.example.org' => redirect_to(302, $secret), 'media.example.net' => answers(403) ],
        limit     => [ 'proxy426.example.org' => redirect_to(302, $PUB426) ],
        nothttp   => [ 'proxy426.example.org' => redirect_to(302, 'ftp://files.example.net/private/p?token=SECRET123') ],
        transport => [ 'proxy426.example.org' => answers("Connect failed for $secret") ],
    );
    for my $name (sort keys %play) {
        reset_all();
        resolve_play(@{ $play{$name} });
        finish_scan();
        push @all, @Slim::Utils::Log::LINES;
    }
    reset_all();
    {
        no warnings 'redefine';
        local *Slim::Networking::Async::HTTP::response = sub { die "no response for $secret\n" };
        resolve_play('proxy426.example.org' => answers(206));
        finish_scan();
        push @all, @Slim::Utils::Log::LINES;
    }
    my $log = join "\n", @all;
    like($log, qr/publisher redirect not resolved \(error Connect failed for <url>\)/, 'the URL in an error text is replaced');
    unlike($log, qr/SECRET123/, 'no token');
    unlike($log, qr{/ep\.mp3|/private/|/final/}, 'no path');
    unlike($log, qr/\?token/, 'no query');
};

cell '99.1-06 G2 transport - a connection error on the first request falls back with its text' => sub {
    my ($client, $song, $cb) = resolve_play('proxy426.example.org' => answers('Error on HTTP socket: Connection refused'));
    warn_is('error Error on HTTP socket: Connection refused');
    falls_back($cb);
};

cell '99.1-06 G2 transporthop - a transport error after a followed hop is not read as that 3xx' => sub {
    my ($client, $song, $cb) = resolve_play('proxy426.example.org' => redirect_to(302, $MEDIA),
                                            'media.example.net'    => answers('Connect timed out'));
    my @sent = sent();
    is($sent[-1] && $sent[-1]{http}->response && $sent[-1]{http}->response->code, 302, 'LMS keeps the 302 response');
    warn_is('error Connect timed out');
    falls_back($cb);
};

cell '99.1-06 G2 die - a die in or before a resolver callback falls back and answers once' => sub {
    no warnings 'redefine';
    my ($client, $song, $cb);
    {
        my $died = 0;
        local *Slim::Networking::Async::HTTP::response = sub { die "gone\n" unless $died++; return $_[0]{response} };
        ($client, $song, $cb) = resolve_play('proxy426.example.org' => answers(206));
        warn_is('error gone');
        my @sent = sent();
        # a later transport answer: the state is done
        $sent[0]{args}{onHeaders}->($sent[0]{http}) if @sent;
        warn_is('error gone', 'the late answer adds no line');
        falls_back($cb);
    }

    reset_all();
    {
        local *Slim::Networking::Async::HTTP::new = sub { die "no socket\n" };
        ($client, $song, $cb) = resolve_play();
        warn_is('error no socket');
        falls_back($cb);
    }

    reset_all();
    {
        my $late;
        local *Plugins::SpotOn::ProtocolHandler::_resolvePublisherUrl = sub { $late = $_[3]; die "resolver gone\n" };
        ($client, $song, $cb) = resolve_play();
        $late->($MEDIA) if $late;
        falls_back($cb);
    }
};

# the facts of the LMS tree the transport, scanner and stream models copy
cell '99.1-06 G2 model - the LMS tree holds the facts the stubs model' => sub {
    my $lms = '/usr/share/perl5';
    SKIP: {
        skip 'no LMS tree', 1 unless -f "$lms/Slim/Networking/Async/HTTP.pm";
        my $slurp = sub { open(my $fh, '<', "$lms/$_[0]") or die "$_[0]: $!"; local $/; return <$fh> };
        my $http = $slurp->('Slim/Networking/Async/HTTP.pm');
        like($http, qr/if \( !\$self->request->protocol \) \{\s*\$self->request->protocol\( 'HTTP\/1\.0' \);/, 'no protocol is sent as HTTP/1.0');
        like($http, qr/\$code =~ \/\^30\[1237\]\$\//, '301, 302, 303 and 307 are the followed codes');
        like($http, qr/\$args->\{maxRedirect\} \/\/ \$prefs->get\('maxRedirects'\)/, 'the maxRedirect default');
        like($http, qr/scalar \@\{\$previous\} < \$self->maxRedirect/, 'the follow condition');
        like($http, qr/'Redirection limit exceeded';.{0,300}?\$args->\{onError\}/s, 'the limit branch calls onError');
        like($http, qr/'Redirection without location'/, 'the no-location text');
        like($http, qr/'Cannot request non-HTTP URL '/, 'the non-HTTP refusal');
        like($http, qr/\$args->\{onHeaders\}/, 'the onHeaders call');
        like($http, qr/\$args->\{onRedirect\}->\( \$self->request, .{0,80}?\$self->send_request\( \{/s,
            'onRedirect gets the request, before the next send');
        like($http, qr/\$self->response\( undef \) unless \$redirect/, 'the response is kept across followed hops');
        like($http, qr/_http_error\( \$self->response->status_line/, 'an answer outside 2xx and 3xx gives its status line');
        like($slurp->('Slim/Player/Protocols/HTTP.pm'), qr/"\$type \$path HTTP\/1\.0"/, 'the stream request is HTTP/1.0');
        my $scanner = $slurp->('Slim/Utils/Scanner/Remote.pm');
        like($scanner, qr/my \$request = HTTP::Request->new\( GET => \$url \);/, 'the scanner builds its own request');
        unlike($scanner, qr/->protocol\(/, 'without a protocol');
    }
};

# 99.1-06 A3-CR-1: a resolver that loses its hop bound must fail a cell, never fill the memory
cell '99.1-06 G2 bounded - the transport model refuses an endless chain of requests' => sub {
    my $started = 0;
    my $chain;
    $chain = sub {
        return if ++$started > 100;   # this cell itself is never unbounded
        my $request = HTTP::Request->new(GET => 'https://loop.example.org/x');
        Slim::Networking::Async::HTTP->new->send_request({ request => $request, onHeaders => sub { $chain->() } });
    };
    my $ran = eval { $chain->(); 1 };
    ok(!$ran && $@ =~ /transport model: more than 32 requests/, 'the model dies');
    is(scalar(() = sent()), 32, 'after 32 requests');
    undef $chain;
};

# 99.1-06 A1-WR-1: URI->host decodes percent escapes, the publisher URL is feed controlled
cell '99.1-06 G2 hostlog - a percent encoded line break in the publisher host forges no log line' => sub {
    my $forged = 'https://a%0Ab.example.org/ep.mp3';
    my $host = \&Plugins::SpotOn::API::SpClient::_urlHost;
    is($host->($forged), 'unknown', 'a host with a decoded line break is not printed');
    is($host->('https://media.example.net:8443/x'), 'media.example.net', 'an ordinary host is printed');
    # URI prints an address without its brackets, the URI that LMS bundles (1.35) may keep them: both forms pass
    like($host->('https://[2001:db8::1]:8443/x'), qr/\A\[?2001:db8::1\]?\z/, 'an address is printed') if $URI::VERSION;
    {
        no warnings 'redefine';
        local *URI::new = sub { return bless {}, 'BracketHost' };
        local *BracketHost::host = sub { '[2001:db8::1]' };
        is($host->('https://[2001:db8::1]/x'), '[2001:db8::1]', 'the bracket form of the URI LMS bundles is printed');
    }

    seed_sf();
    rule(extmeta_response(url => $forged));
    # a resolver error carries the decoded host: CR, ESC, NUL, DEL, 0x1f and TAB before the line break, all must go
    my $dns = answers("Couldn't resolve IP address for: a\r\x1b[2J\x00\x7f\x1f\tb\nb.example.org");
    %Slim::Networking::Async::HTTP::HOSTS = ("a\nb.example.org" => $dns, 'a%0Ab.example.org' => $dns);
    my ($client, $song) = new_song();
    scan_url($URL, $song, $client);
    is(scalar(() = warn_lines()), 1, 'the resolver warned');
    like((warn_lines())[0], qr/\(host unknown\)/, 'without the forged host');
    is_deeply([ grep { /[\x00-\x1f\x7f]/ } @Slim::Utils::Log::LINES ], [], 'no control byte in any log line');

    my $safe = \&Plugins::SpotOn::ProtocolHandler::_logSafe;
    is($safe->("cannot open https://h.example.org/a\rb/secret now"), 'cannot open <url> now',
        'a control byte inside a URL does not uncover its path');
};

# 99.1-06 A1-WR-2: the scan keeps its whole budget, the resolve has its own deadline
cell '99.1-06 G2 budget - the scan deadline is armed when the scan starts, not during the resolve' => sub {
    $Slim::Networking::Async::HTTP::DEFER = 1;
    my ($client, $song, $cb) = resolve_play('proxy426.example.org' => answers(206));
    is(scalar(() = timers_of($song)), 0, 'no scan deadline while the chain is resolved');
    my @t = resolve_timers();
    is(scalar @t, 1, 'the resolve has its own');
    fire($t[0]) if @t;
    my @scan = timers_of($song);
    is(scalar @scan, 1, 'the scan deadline is armed with the scan');
    my $due = @scan ? due_in($scan[0]) : 0;
    ok($due > 20 && $due <= 25, 'the whole stream timeout plus margin');
    fire($scan[0]) if @scan;
    is_deeply($cb, [ [ undef, 'PROBLEM_CONNECTING' ] ], 'a scan that never answers still fails once');

    # without a deadline during the resolve, the resolve must always end: a die in its timer cleanup too
    reset_all();
    no warnings 'redefine';
    my $kill = \&Slim::Utils::Timers::killTimers;
    local *Slim::Utils::Timers::killTimers = sub { die "cleanup gone\n" if ref $_[0] eq 'HASH'; return $kill->(@_) };
    ($client, $song, $cb) = resolve_play('proxy426.example.org' => answers(206));
    is_deeply(scanned_urls(), [ $PUB426 ], 'the scan still starts');
};

# 99.1-06 A1-WR-3: LMS 8.2.0 takes its default of 7 when the budget left is 0 (Async/HTTP.pm of that tag)
cell '99.1-06 G2 oldbudget - the hop bound holds where LMS reads a budget of 0 as 7' => sub {
    $Slim::Networking::Async::HTTP::OLD_BUDGET = 1;
    my $asked = 0;
    my ($client, $song, $cb) = resolve_play('proxy426.example.org' => sub {
        return (++$asked == 7 ? 308 : 301, Location => 'https://proxy426.example.org/again');
    });
    is(scalar(() = sent()), 8, '7 hops in total, the eighth is refused');
    warn_is('redirect limit');
    falls_back($cb);
};

# 99.1-06 A3-WR-1: the only late answer the done guard of the wrapper decides is a 308
cell '99.1-06 G2 late308 - a 308 that answers after the deadline starts no request' => sub {
    $Slim::Networking::Async::HTTP::DEFER = 1;
    my ($client, $song, $cb) = resolve_play('proxy426.example.org' => redirect_to(308, $MEDIA),
                                            'media.example.net'    => answers(206));
    my @t = resolve_timers();
    fire($t[0]) if @t;
    $Slim::Networking::Async::HTTP::DEFER = 0;
    Slim::Networking::Async::HTTP::fire_deferred();
    is(scalar(() = sent()), 1, 'no request after the end');
    falls_back($cb);
};

# 99.1-06 A3-WR-2: what reaches onHeaders without being a redirect to follow
cell '99.1-06 G2 headers - a 3xx LMS does not follow is no resolved URL, a 2xx with a Location is final' => sub {
    my ($client, $song, $cb) = resolve_play('proxy426.example.org' => answers(304));
    warn_is('status 304');
    falls_back($cb);
    reset_all();
    ($client, $song, $cb) = resolve_play('proxy426.example.org' => answers(308));
    warn_is('status 308', 'one WARN line: a 308 without Location');
    falls_back($cb);
    reset_all();
    ($client, $song, $cb) = resolve_play('proxy426.example.org' => answers(206, Location => $MEDIA),
                                         'media.example.net'    => answers(206));
    is(scalar(() = sent()), 1, 'a Location on a 2xx is not followed');
    is_deeply(scanned_urls(), [ $PUB426 ], 'the URL that answered 2xx is scanned');
};

# 99.1-06 A3-WR-3: two players, one LMS track: the second song takes its stream URL from what was scanned
cell '99.1-06 G2 overlap - the second of two overlapping scans streams the resolved URL' => sub {
    seed_sf();
    rule(extmeta_response(url => $PUB426));
    model_426();
    my ($client1, $song1) = new_song();
    my ($client2, $song2) = new_song();
    scan_url($URL, $song1, $client1);
    scan_url($URL, $song2, $client2);
    my @scans = scans();
    is(scalar @scans, 2, 'two scans');
    my $shared = scanned_track();
    $_->{args}{cb}->($shared, undef) for @scans;
    is($song2->streamUrl, $MEDIA, 'the second song streams the resolved URL, never the 426 host');
};

# 99.1-06 A1-IN-1: a deadline during DNS or connect leaves LMS's request alive; its chain ends at the first redirect
cell '99.1-06 G2 late302 - a chain that answers after the deadline is not followed' => sub {
    $Slim::Networking::Async::HTTP::DEFER = 1;
    my ($client, $song, $cb) = resolve_play('proxy426.example.org' => redirect_to(302, $MEDIA),
                                            'media.example.net'    => answers(206));
    my @t = resolve_timers();
    fire($t[0]) if @t;
    $Slim::Networking::Async::HTTP::DEFER = 0;
    Slim::Networking::Async::HTTP::fire_deferred();
    is(scalar(() = sent()), 1, 'the hop is refused, the publisher gets no second chain');
    warn_is('timeout', 'still one WARN line: timeout');
    falls_back($cb);
};

done_testing();
