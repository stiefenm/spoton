#!/usr/bin/perl
# SpotOn libraryV3 health check (phase 97.2, MEAS-05). Dev tooling only: tools/ never enters the plugin zip.
#
# A headless plugin host: it stubs the few Slim modules the plugin needs, loads the REAL
# Plugins/SpotOn/API/Login5.pm, Pathfinder.pm and SpClient.pm of this tree and lets them send their own
# request: Pathfinder->libraryPlaylists($acct, { offset => 0, limit => 50 }) (login5 mint, web player page
# and bundle scrape for the hash, ONE libraryV3 POST) and SpClient->_rootlistPlaylists (apresolve and one
# rootlist GET, a count only). The transport is curl; it records every request and refuses repeats.
#
# Run forms
#   perl tools/libv3-check/check.pl                  timer mode: log line, state, notification, exit 0
#   perl tools/libv3-check/check.pl --verdict-exit   same, exit code follows the verdict
#   perl tools/libv3-check/check.pl --known-bad[=VALUE]
#                                                    pushes VALUE (default PRODUCER) onto variables.features
#                                                    of the one libraryV3 request; implies --verdict-exit,
#                                                    writes no state, no log line, no notification
#   --op <name>                                      the op table row to run (default libraryV3)
#   env SPOTON_LIBV3_CHECK_DEADLINE                  run deadline in seconds (default 120)
#
# Files (all below $HOME, never inside the repo)
#   ~/.config/spoton-libv3-check/credentials.json    librespot form {"username", "auth_type": 1, "auth_data"},
#                                                    refused when group or other can read it
#   ~/.local/state/spoton-libv3-check/check.log      one line per normal run (append)
#   ~/.local/state/spoton-libv3-check/state.json     health, since, notified, last_verdict, last_run; when it
#                                                    exists but does not parse, every run is setup state_invalid
#                                                    until it is fixed or removed
#   ~/.local/state/spoton-libv3-check/check.lock     flock of the running check (every mode)
#
# Log line (counts only, no names, ids or tokens; also on stdout for the journal)
#   <ISO 8601 local> status=<ok|broken|ratelimited|unreachable|setup> reason=<token> http=<code|none>
#   playlists=<n> pseudo=<0|1> total=<n|none> rootlist=<n|none> missing_name=<n> missing_cover=<n>
#   libv3_requests=<n> requests=<n> refused=<n> warnings=<n> mode=<normal|known-bad>
#   (warnings: Perl warnings during the run, counted and never printed, their text can carry ids)
#   A locked run prints its line on stdout only. A state that cannot be written adds the stdout line
#   `<ISO 8601 local> state_write_failed`, and no notification is sent for that run.
#
# Verdicts (first match wins)
#   setup        the check itself, before any request: locked (another run holds check.lock), state_dir,
#                state_invalid, no_credentials, creds_mode, creds_invalid, curl_missing, unknown_op; after
#                the run: guard_host, probe_die (a die of the plugin code at load or run time)
#   ratelimited  a 429 from any host (rate_limited), never broken
#   unreachable  deadline: the run deadline passed before the op delivered
#   POST sent    its answer decides: curl failure or 000 -> unreachable transport, 5xx -> unreachable
#                http_5xx, 3xx -> unreachable http_3xx (a POST redirect is never followed), other 4xx -> broken
#                http_<code>, 200 -> broken graphql_error, parse_error, unknown_shape, no_playlists, no_pseudo,
#                missing_name (> 5), missing_cover (> 5), else ok
#   no POST      login5, page or bundle unreachable -> unreachable <kind>_unreachable; a 3xx that was not
#                followed (GET redirects are followed, at most 3 hops) -> unreachable <kind>_redirect; login5 4xx or
#                invalid credentials -> setup login_failed; page or bundle 4xx -> broken page_http_<code> or
#                bundle_http_<code>; internal_error, mint_failed -> setup; op_missing, hash_broken -> broken
#                only after a 2xx page answer (else the plugin's own scrape died); anything else -> setup no_request
#   Only ok and broken change the health; a notification goes out only when the health changes.
#
# Exit codes
#   timer mode       0 for every handled status
#   --verdict-exit   0 ok, 1 broken, 2 ratelimited or unreachable, 3 setup
#   usage error      3
use strict;
use warnings;

use Cwd qw(abs_path);
use Digest::MD5 qw(md5_hex);
use Fcntl qw(O_WRONLY O_CREAT O_EXCL :flock);
use File::Basename qw(dirname);
use File::Path qw(make_path remove_tree);
use File::Temp qw(tempdir);
use Getopt::Long qw(GetOptionsFromArray);
use IPC::Open3 qw(open3);
use JSON::PP ();
use POSIX qw(strftime);
use Symbol qw(gensym);
use Time::HiRes ();

# The constants LMS defines in main; the plugin modules compile against them.
use constant INFOLOG   => 0;
use constant DEBUGLOG  => 0;
use constant SCANNER   => 0;
use constant ISWINDOWS => 0;

use constant LOGIN5_URL        => 'https://login5.spotify.com/v3/login';
use constant PATHFINDER_URL    => 'https://api-partner.spotify.com/pathfinder/v2/query';
use constant PAGE_URL          => 'https://open.spotify.com/';
use constant MAX_MISSING_NAME  => 5;     # flagged assumption A3
use constant MAX_MISSING_COVER => 5;     # flagged assumption A3
use constant DEFAULT_DEADLINE  => 120;
use constant CURL_MAX_TIME     => 30;
use constant MAX_REDIRECTS     => 3;     # GET hops followed per request (LMS follows 301/302/303/307)
use constant TMP_PREFIX        => 'spoton-libv3-check-';

umask 077;

# ------------------------------------------------------------
# Run state (package SpotOnLibv3Check, read by the stubs below)
# ------------------------------------------------------------
package SpotOnLibv3Check;

use Fcntl qw(O_WRONLY O_CREAT O_EXCL);
use File::Path qw(remove_tree);
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);

our @TIMERS;           # { obj, when, cb, args, seq }
our $TIMER_SEQ = 0;
our @RECORDS;           # one per request sent: { method, kind, host, code, exit }
our %COUNT = (requests => 0, libv3_requests => 0, refused => 0, status_errors => 0, log_lines => 0, perl_warnings => 0);
our $CREDS;             # the checked credentials data (memory only)
our $ACCT;              # the account id (memory only)
our $PF_RAW;            # the raw body of the one Pathfinder answer
our $TMP;               # the run's temp dir
our $REQ_SEQ = 0;
our %SEEN;              # "METHOD URL" of every request sent or refused (D-14: no repeat)
our $RATE_LIMITED = 0;  # a 429 was seen (D-12: nothing after it)
our $GUARD_HOST   = 0;  # a request to a host or method outside the allow-list was refused
our $KNOWN_BAD;         # the extra feature of --known-bad, undef in normal mode

sub cleanup {
    if (defined $TMP && -d $TMP) {
        remove_tree($TMP);
    }
    undef $TMP;
}

sub tmpdir {
    return $TMP if defined $TMP && -d $TMP;
    my $base = (defined $ENV{TMPDIR} && length $ENV{TMPDIR}) ? $ENV{TMPDIR} : '/tmp';
    $TMP = tempdir(main::TMP_PREFIX() . 'XXXXXX', DIR => $base);
    chmod 0700, $TMP;
    return $TMP;
}

# error and warn of the plugin modules: the module and the level only, never the text (texts can carry ids)
sub logNote {
    my ($level, $pkg) = @_;
    $COUNT{log_lines}++;
    print STDERR 'spoton-libv3-check: ' . ($pkg // '?') . " $level\n";
}

sub urlParts {
    my ($url) = @_;
    return () unless defined $url && $url =~ m{\A(https?)://([A-Za-z0-9.-]+)(?::([0-9]+))?([/?#].*)?\z}s;
    my ($scheme, $host, $port, $rest) = ($1, lc $2, $3, $4);
    $rest = '/' unless defined $rest && length $rest;
    (my $path = $rest) =~ s/[?#].*\z//s;
    return ($scheme, $host, $port, $path);
}

sub kindOf {
    my ($method, $url, $host, $path) = @_;
    return 'login5' if $method eq 'POST' && $url eq main::LOGIN5_URL();
    return 'libv3'  if $method eq 'POST' && $url eq main::PATHFINDER_URL();
    return 'other'  unless $method eq 'GET';
    return 'page'      if $url eq main::PAGE_URL();
    return 'bundle'    if defined $host && $host eq 'open.spotifycdn.com';
    return 'apresolve' if defined $host && $host eq 'apresolve.spotify.com';
    return 'rootlist'  if defined $path && $path =~ m{/rootlist\z};
    return 'other';
}

sub _cfgQuote {
    my ($s) = @_;
    $s =~ s/(["\\])/\\$1/g;
    return qq{"$s"};
}

# curl($method, $url, \@headers, $body) -> { exit, code, content, headers => {lc name => value}, message }
# Headers and the URL go into a 0600 -K file (the rootlist URL carries the username, the headers the
# token), the body on stdin. No fail-on-HTTP-error flag: the code and body of a 400 or 429 are needed.
sub curl {
    my ($method, $url, $headers, $body) = @_;
    my $dir = tmpdir();
    my $n   = ++$REQ_SEQ;
    my ($cfg, $bodyFile, $hdrFile) = ("$dir/req-$n.curlcfg", "$dir/req-$n.body", "$dir/req-$n.hdr");

    sysopen(my $fh, $cfg, O_WRONLY | O_CREAT | O_EXCL, 0600) or return { exit => 255, code => '000' };
    chmod 0600, $cfg;
    for (my $i = 0; $i + 1 < @$headers; $i += 2) {
        print $fh 'header = ' . _cfgQuote("$headers->[$i]: $headers->[$i + 1]") . "\n";
    }
    print $fh 'url = ' . _cfgQuote($url) . "\n";
    close $fh;

    my @cmd = ('curl', '-q', '-sS', '--globoff', '--proto', '=https', '--max-redirs', '0', '-K', $cfg, '-o', $bodyFile, '-D', $hdrFile,
        '-w', '%{http_code}', '--max-time', main::CURL_MAX_TIME(), '--compressed');
    push @cmd, '-X', 'POST', '--data-binary', '@-' if $method eq 'POST';

    my ($w, $r, $e) = (gensym(), gensym(), gensym());
    my $pid = eval { open3($w, $r, $e, @cmd) };
    unless ($pid) {
        unlink $cfg;
        return { exit => 127, code => '000' };
    }
    binmode $w;
    print $w $body if defined $body;
    close $w;
    my $out = do { local $/; <$r> } // '';
    my $err = do { local $/; <$e> } // '';   # curl's own message is never printed
    close $r;
    close $e;
    waitpid($pid, 0);
    my $exit = $? >> 8;
    my $code = ($out =~ /\A\s*([0-9]{3})\s*\z/) ? $1 : '000';

    my $content = '';
    if (open(my $bf, '<', $bodyFile)) {
        binmode $bf;
        local $/;
        $content = <$bf> // '';
        close $bf;
    }
    my (%hdr, $message);
    if (open(my $hf, '<', $hdrFile)) {
        local $/;
        my $raw = <$hf> // '';
        close $hf;
        my @blocks = grep { /\S/ } split /\r?\n\r?\n/, $raw;
        if (@blocks) {
            my @lines = split /\r?\n/, $blocks[-1];
            my $status = shift @lines // '';
            $message = $1 if $status =~ m{\AHTTP/\S+\s+[0-9]{3}\s*(.*)\z};
            for my $l (@lines) {
                next unless $l =~ /\A([^:\s]+)\s*:\s*(.*?)\s*\z/;   # 97.2-04 RR1-IN-3: value without trailing blanks
                $hdr{lc $1} = $2;
            }
        }
    }
    unlink $cfg, $bodyFile, $hdrFile;
    $message = 'HTTP error' unless defined $message && length $message;
    return { exit => $exit, code => $code, content => $content, headers => \%hdr, message => $message };
}

sub refuse {
    $COUNT{refused}++;
    return { refused => 1 };
}

# POST only to login5 and the Pathfinder query URL; GET only to https hosts under spotify.com or
# spotifycdn.com (an apresolve host with a port is checked without the port).
sub allowed {
    my ($method, $url, $scheme, $host) = @_;
    if ($method eq 'POST') {
        return ($url eq main::LOGIN5_URL() || $url eq main::PATHFINDER_URL()) ? 1 : 0;
    }
    return 0 unless $method eq 'GET' && defined $scheme && $scheme eq 'https' && defined $host;
    return ($host eq 'open.spotify.com' || $host =~ /\.spotify\.com\z/ || $host =~ /\.spotifycdn\.com\z/) ? 1 : 0;
}

# --known-bad: VALUE pushed onto variables.features of the outgoing Pathfinder body (only that request)
sub knownBadBody {
    my ($body) = @_;
    my $json = JSON::PP->new->utf8->canonical;
    my $d = eval { $json->decode($body // '') };
    return $body unless ref($d) eq 'HASH' && ref($d->{variables}) eq 'HASH' && ref($d->{variables}{features}) eq 'ARRAY';
    push @{ $d->{variables}{features} }, $KNOWN_BAD;
    return $json->encode($d);
}

# redirectTarget($url, $location) -> the absolute URL of a redirect, or undef (an absolute, scheme-relative or
# absolute-path Location; anything else is not followed)
sub redirectTarget {
    my ($base, $loc) = @_;
    return undef unless defined $loc && length $loc;
    return $loc if $loc =~ m{\Ahttps?://}i;
    my ($scheme, $host, $port) = urlParts($base);
    return undef unless defined $host;
    return "$scheme:$loc" if $loc =~ m{\A//};
    return "$scheme://$host" . (defined $port ? ":$port" : '') . $loc if $loc =~ m{\A/};
    return undef;
}

# transport($method, $url, \@headers, $body[, $kind]) -> { refused => 1 } or the curl result plus kind and record
# Guard (D-12, D-14): nothing after a 429, no control character in a URL or header, nothing outside the
# allow-list (host letters, digits, dots and dashes only), no repeat of a method and URL. $kind is passed for a
# redirect hop, which keeps the kind of the request it follows.
sub transport {
    my ($method, $url, $headers, $body, $hopKind) = @_;
    my ($scheme, $host, $port, $path) = urlParts($url);
    my $kind = $hopKind // kindOf($method, $url, $host, $path);

    return refuse() if $RATE_LIMITED;
    # 97.2-04 A3-CR-2: a control character or space in the URL, or a line break in a header, would split its
    # line of the -K file, and curl would send the headers (the token) to the host before the break
    if (!defined $url || $url =~ /[\x00-\x20\x7f]/
        || grep { !defined $_ || /[\x00-\x08\x0a-\x1f\x7f]/ } @{ $headers || [] }) {
        $GUARD_HOST = 1;
        return refuse();
    }
    unless (allowed($method, $url, $scheme, $host)) {
        $GUARD_HOST = 1;
        return refuse();
    }
    return refuse() if $SEEN{"$method $url"}++;
    $body = knownBadBody($body) if $kind eq 'libv3' && defined $KNOWN_BAD;

    my $res = curl($method, $url, $headers, $body);
    $COUNT{requests}++;
    $COUNT{libv3_requests}++ if $kind eq 'libv3';
    my $rec = { method => $method, kind => $kind, host => $host, code => $res->{code}, exit => $res->{exit} };
    push @RECORDS, $rec;
    $PF_RAW = $res->{content} if $kind eq 'libv3';
    $RATE_LIMITED = 1 if $res->{code} eq '429';
    $res->{kind}   = $kind;
    $res->{record} = $rec;
    return $res;
}

sub queue {
    my ($cb) = @_;
    Slim::Utils::Timers::setTimer(undef, Time::HiRes::time(), $cb);
}

# ------------------------------------------------------------
# The response object of a non-2xx answer (no HTTP::Response: the release-gating perl images lack it)
# ------------------------------------------------------------
package SpotOnLibv3Check::Response;

sub new {
    my ($class, %a) = @_;
    return bless { code => $a{code}, headers => $a{headers} || {}, content => $a{content}, message => $a{message} }, $class;
}
sub code    { return $_[0]{code} + 0 }
sub content { return $_[0]{content} }
sub message { return $_[0]{message} }
sub header  { my ($s, $name) = @_; return defined $name ? $s->{headers}{lc $name} : undef }

# ------------------------------------------------------------
# Slim stubs
# ------------------------------------------------------------
package SpotOnLibv3Check::Logger;
our $AUTOLOAD;
sub error   { SpotOnLibv3Check::logNote('error', scalar caller); return }
sub warn    { SpotOnLibv3Check::logNote('warn',  scalar caller); return }
sub info    { return }
sub debug   { return }
sub AUTOLOAD { return 0 }
sub DESTROY { }

package Slim::Utils::Log;
sub logger { return bless {}, 'SpotOnLibv3Check::Logger' }
sub import { my $c = caller; no strict 'refs'; *{"${c}::logger"} = \&logger; }

package SpotOnLibv3Check::Prefs;
our $AUTOLOAD;
sub get     { return undef }
sub set     { return 1 }
sub AUTOLOAD { return undef }
sub DESTROY { }

package Slim::Utils::Prefs;
sub preferences { return bless {}, 'SpotOnLibv3Check::Prefs' }
sub import { my $c = caller; no strict 'refs'; *{"${c}::preferences"} = \&preferences; }

package Slim::Utils::Cache;
my %STORE;
sub new { return bless {}, shift }
sub _expiry {
    my ($ttl) = @_;
    return undef unless defined $ttl;
    my $now = Time::HiRes::time();
    if ($ttl =~ /\A[0-9]+(?:\.[0-9]+)?\z/) {
        return undef if $ttl <= 0;
        return $ttl > 2592000 ? $ttl : $now + $ttl;   # DbCache: above 30 days is a unix time
    }
    my %unit = (s => 1, sec => 1, second => 1, m => 60, min => 60, minute => 60, h => 3600, hour => 3600,
        d => 86400, day => 86400, w => 604800, week => 604800);
    if ($ttl =~ /\A\s*([0-9]+)\s*([a-z]+?)s?\s*\z/i && $unit{lc $2}) {
        return $now + $1 * $unit{lc $2};
    }
    return undef;   # 'never' and anything unknown: no expiry
}
sub get {
    my ($s, $k) = @_;
    my $e = $STORE{$k} or return undef;
    if (defined $e->[1] && $e->[1] <= Time::HiRes::time()) {
        delete $STORE{$k};
        return undef;
    }
    return $e->[0];
}
sub set    { my ($s, $k, $v, $ttl) = @_; $STORE{$k} = [$v, _expiry($ttl)]; return 1 }
sub remove { delete $STORE{$_[1]}; return 1 }

package Slim::Utils::Timers;
sub setTimer {
    my ($obj, $when, $cb, @args) = @_;
    push @SpotOnLibv3Check::TIMERS, { obj => $obj, when => $when // 0, cb => $cb, args => \@args, seq => ++$SpotOnLibv3Check::TIMER_SEQ };
    return $cb;
}
sub killTimers {
    my ($obj, $cb) = @_;
    my $o = defined $obj ? "$obj" : '';
    my $before = @SpotOnLibv3Check::TIMERS;
    @SpotOnLibv3Check::TIMERS = grep {
        !((defined $_->{obj} ? "$_->{obj}" : '') eq $o && defined $cb && $_->{cb} == $cb)
    } @SpotOnLibv3Check::TIMERS;
    return $before - @SpotOnLibv3Check::TIMERS;
}

package Slim::Networking::SimpleAsyncHTTP;
sub new {
    my ($class, $ok, $err, $opts) = @_;
    return bless { ok => $ok, err => $err, opts => $opts || {} }, $class;
}
sub content { return $_[0]{_content} }
sub code    { return $_[0]{_code} }
sub get     { my ($s, $url, @a) = @_; return $s->_send('GET', $url, @a) }
sub post    { my ($s, $url, @a) = @_; return $s->_send('POST', $url, @a) }
sub _send {
    my ($self, $method, $url, @args) = @_;
    my $body = (@args % 2) ? pop @args : undef;
    my $res  = SpotOnLibv3Check::transport($method, $url, \@args, $body);
    # 97.2-04 A3-WR-2: a GET redirect is followed like LMS does, each hop through the guard (allow-list, no
    # repeat, nothing after a 429); a POST redirect is never followed (it would be a second POST)
    my $hops = 0;
    while ($method eq 'GET' && !$res->{refused} && $res->{exit} == 0 && $res->{code} =~ /\A30[1237]\z/
        && $hops < main::MAX_REDIRECTS()) {
        my $next = SpotOnLibv3Check::redirectTarget($url, $res->{headers}{location});
        last unless defined $next;
        my $from = $res->{record};
        $hops++;
        $url = $next;
        $res = SpotOnLibv3Check::transport('GET', $url, \@args, undef, $res->{kind});
        # 97.2-04 RR1-WR-1: a refused hop was never sent, so the redirect counts as not followed
        $from->{followed} = 1 unless $res->{refused};
    }
    my $cb;
    if ($res->{refused}) {
        $cb = sub { $self->{err}->($self, '599 refused by check guard', undef) };
    }
    elsif ($res->{exit} != 0 || $res->{code} eq '000') {
        my $exit = $res->{exit};
        $cb = sub { $self->{err}->($self, "curl exit $exit", undef) };
    }
    elsif ($res->{code} =~ /\A2/) {
        $self->{_content} = $res->{content};
        $self->{_code}    = $res->{code} + 0;
        $cb = sub { $self->{ok}->($self) };
    }
    else {
        my $resp = SpotOnLibv3Check::Response->new(code => $res->{code}, headers => $res->{headers},
            content => $res->{content}, message => $res->{message});
        my $text = "$res->{code} $res->{message}";
        $cb = sub { $self->{err}->($self, $text, $resp) };
    }
    SpotOnLibv3Check::queue($cb);
    return;
}

package JSON::XS::VersionOneAndTwo;
my $JSON = JSON::PP->new->utf8->allow_nonref;
sub to_json   { return $JSON->encode($_[0]) }
sub from_json { return $JSON->decode($_[0]) }
sub import {
    my $c = caller;
    no strict 'refs';
    *{"${c}::to_json"}     = \&to_json;
    *{"${c}::from_json"}   = \&from_json;
    *{"${c}::encode_json"} = \&to_json;
    *{"${c}::decode_json"} = \&from_json;
}

package Plugins::SpotOn::Plugin;
sub SPOTON_CACHE_VERSION { return 1 }

package Plugins::SpotOn::Status;
sub recordError { $SpotOnLibv3Check::COUNT{status_errors}++; return 1 }

package Plugins::SpotOn::API::Credentials;
sub verifyCredentials {
    my ($class, $accountId) = @_;
    return undef unless $SpotOnLibv3Check::CREDS && defined $accountId && defined $SpotOnLibv3Check::ACCT
        && $accountId eq $SpotOnLibv3Check::ACCT;
    return { %$SpotOnLibv3Check::CREDS };
}

# ------------------------------------------------------------
# main
# ------------------------------------------------------------
package main;

END { SpotOnLibv3Check::cleanup() }
# 97.2-04 A3-IN-2: Perl warnings (of the plugin code above all) can carry ids or names in their text: counted
# for the log line, never printed
$SIG{__WARN__} = sub { $SpotOnLibv3Check::COUNT{perl_warnings}++ };
$SIG{INT}  = sub { SpotOnLibv3Check::cleanup(); exit 130 };
$SIG{TERM} = sub { SpotOnLibv3Check::cleanup(); exit 143 };

# D-11: one row per Pathfinder op; run($ctx, $done) sends, judge($ctx) gives the verdict.
my %OPS = (
    libraryV3 => { run => \&runLibraryV3, judge => \&judgeLibraryV3 },
);

sub usage {
    print STDERR "usage: check.pl [--op <name>] [--known-bad[=VALUE]] [--verdict-exit]\n";
    exit 3;
}

sub newResult {
    return { status => undef, reason => undef, http => 'none', playlists => 0, pseudo => 0, total => 'none',
        rootlist => 'none', missing_name => 0, missing_cover => 0 };
}

sub isoNow {
    my $s = strftime('%Y-%m-%dT%H:%M:%S%z', localtime);
    $s =~ s/([+-][0-9]{2})([0-9]{2})\z/$1:$2/;
    return $s;
}

sub logLine {
    my ($r, $mode) = @_;
    return join(' ', isoNow(),
        "status=$r->{status}", "reason=$r->{reason}", "http=$r->{http}",
        "playlists=$r->{playlists}", "pseudo=$r->{pseudo}", "total=$r->{total}", "rootlist=$r->{rootlist}",
        "missing_name=$r->{missing_name}", "missing_cover=$r->{missing_cover}",
        "libv3_requests=$SpotOnLibv3Check::COUNT{libv3_requests}", "requests=$SpotOnLibv3Check::COUNT{requests}",
        "refused=$SpotOnLibv3Check::COUNT{refused}", "warnings=$SpotOnLibv3Check::COUNT{perl_warnings}", "mode=$mode");
}

sub onPath {
    my ($name) = @_;
    for my $d (split /:/, ($ENV{PATH} // '')) {
        next unless length $d;
        return 1 if -f "$d/$name" && -x _;
    }
    return 0;
}

sub stateDir { return "$ENV{HOME}/.local/state/spoton-libv3-check" }

# ensureStateDir() -> the state dir, or undef when it cannot be created (97.2-04 RR1-IN-2: make_path would die)
sub ensureStateDir {
    my $d = stateDir();
    make_path($d, { mode => 0700, error => \my $err }) unless -d $d;
    return undef unless -d $d;
    chmod 0700, $d;
    return $d;
}

# setup($ROOT, $op) -> undef when ready, else the setup reason
sub setupChecks {
    my ($root, $op) = @_;
    return 'unknown_op' unless $OPS{$op};
    return 'probe_die'  unless -f "$root/Plugins/SpotOn/API/Pathfinder.pm";

    my $file = "$ENV{HOME}/.config/spoton-libv3-check/credentials.json";
    return 'no_credentials' unless -f $file;
    my $mode = (stat $file)[2];
    return 'creds_mode' if !defined $mode || ($mode & 077);
    my $raw = do { open(my $fh, '<', $file) or return 'no_credentials'; local $/; <$fh> };
    my $data = eval { JSON::PP->new->utf8->decode($raw // '') };
    return 'creds_invalid' unless ref($data) eq 'HASH' && defined $data->{auth_type} && !ref($data->{auth_type})
        && $data->{auth_type} =~ /\A[0-9]+\z/ && $data->{auth_type} == 1
        && defined $data->{username} && !ref($data->{username}) && length $data->{username}
        && defined $data->{auth_data} && !ref($data->{auth_data}) && length $data->{auth_data};
    return 'curl_missing' unless onPath('curl');

    $SpotOnLibv3Check::CREDS = $data;
    my $bytes = $data->{username};
    utf8::encode($bytes) if utf8::is_utf8($bytes);
    $SpotOnLibv3Check::ACCT = substr(md5_hex($bytes), 0, 8);   # the plugin's accountIdFor
    return undef;
}

sub loadPlugin {
    my ($root) = @_;
    for my $m (qw(Slim/Utils/Log.pm Slim/Utils/Prefs.pm Slim/Utils/Cache.pm Slim/Utils/Timers.pm
                  Slim/Networking/SimpleAsyncHTTP.pm JSON/XS/VersionOneAndTwo.pm Plugins/SpotOn/Plugin.pm
                  Plugins/SpotOn/Status.pm Plugins/SpotOn/API/Credentials.pm)) {
        $INC{$m} = __FILE__;
    }
    unless (eval { require URI::Escape; 1 }) {
        no strict 'refs';
        no warnings 'redefine';
        *{'URI::Escape::uri_escape_utf8'} = sub {
            my ($s) = @_;
            utf8::encode($s) if utf8::is_utf8($s);
            $s =~ s/([^A-Za-z0-9\-\._~])/sprintf('%%%02X', ord $1)/ge;
            return $s;
        };
        *{'URI::Escape::import'} = sub { my $c = caller; *{"${c}::uri_escape_utf8"} = \&URI::Escape::uri_escape_utf8; };
        $INC{'URI/Escape.pm'} = __FILE__;
    }
    unshift @INC, $root;
    return eval {
        require Plugins::SpotOn::API::Login5;
        require Plugins::SpotOn::API::Pathfinder;
        require Plugins::SpotOn::API::SpClient;
        1;
    } ? 1 : 0;
}

sub runLoop {
    my ($ctx) = @_;
    while (!$ctx->{delivered}) {
        my $now = Time::HiRes::time();
        if ($now >= $ctx->{deadline}) { $ctx->{deadline_hit} = 1; return }
        return unless @SpotOnLibv3Check::TIMERS;
        my @order = sort {
            $SpotOnLibv3Check::TIMERS[$a]{when} <=> $SpotOnLibv3Check::TIMERS[$b]{when}
                || $SpotOnLibv3Check::TIMERS[$a]{seq} <=> $SpotOnLibv3Check::TIMERS[$b]{seq}
        } 0 .. $#SpotOnLibv3Check::TIMERS;
        my $t = $SpotOnLibv3Check::TIMERS[$order[0]];
        # a timer due after the deadline never runs (Login5's health tick)
        if ($t->{when} >= $ctx->{deadline}) { $ctx->{deadline_hit} = 1; return }
        my $wait = $t->{when} - $now;
        Time::HiRes::sleep($wait) if $wait > 0;
        splice @SpotOnLibv3Check::TIMERS, $order[0], 1;
        unless (eval { $t->{cb}->($t->{obj}, @{ $t->{args} }); 1 }) {
            $ctx->{die} = 1;
            return;
        }
    }
    return;
}

# ------------------------------------------------------------
# op libraryV3
# ------------------------------------------------------------
sub runLibraryV3 {
    my ($ctx, $done) = @_;
    Plugins::SpotOn::API::Pathfinder->libraryPlaylists($ctx->{acct}, { offset => 0, limit => 50 }, sub {
        my ($page, $err) = @_;
        my $ok = eval {
            $ctx->{page} = $page;
            $ctx->{err}  = $err;
            # D-12: after a rate limit nothing more is sent
            if ($SpotOnLibv3Check::RATE_LIMITED || (ref($err) eq 'HASH' && ($err->{error} // '') eq 'rate_limited')) {
                $done->();
                return 1;
            }
            Plugins::SpotOn::API::SpClient->_rootlistPlaylists($ctx->{acct}, sub {
                my ($list) = @_;
                $ctx->{rootlist} = ref($list) eq 'ARRAY' ? scalar @$list : undef;
                $done->();
            });
            1;
        };
        unless ($ok) { $ctx->{die} = 1; $done->(); }
    });
    return;
}

sub pseudoCount {
    my ($raw) = @_;
    my $d = eval { JSON::PP->new->utf8->decode($raw // '') };
    return 0 unless ref($d) eq 'HASH' && ref($d->{data}) eq 'HASH' && ref($d->{data}{me}) eq 'HASH'
        && ref($d->{data}{me}{libraryV3}) eq 'HASH' && ref($d->{data}{me}{libraryV3}{items}) eq 'ARRAY';
    my $n = 0;
    for my $it (@{ $d->{data}{me}{libraryV3}{items} }) {
        next unless ref($it) eq 'HASH' && ref($it->{item}) eq 'HASH' && ref($it->{item}{data}) eq 'HASH';
        $n++ if ($it->{item}{data}{__typename} // '') eq 'PseudoPlaylist';
    }
    return $n;
}

sub pageCounts {
    my ($ctx, $r) = @_;
    my $page = $ctx->{page};
    return unless ref($page) eq 'HASH' && ref($page->{items}) eq 'ARRAY';
    my ($names, $covers) = (0, 0);
    for my $pl (@{ $page->{items} }) {
        my $o = $pl->{owner};
        $names++ if !(defined $pl->{name} && length $pl->{name})
            || ref($o) ne 'HASH' || !(defined $o->{display_name} && length $o->{display_name});
        my $img = ref($pl->{images}) eq 'ARRAY' ? $pl->{images} : [];
        $covers++ unless grep { ref($_) eq 'HASH' && defined $_->{url} && length $_->{url} } @$img;
    }
    $r->{playlists}     = scalar @{ $page->{items} };
    $r->{total}         = defined $page->{total} ? $page->{total} : 'none';
    $r->{missing_name}  = $names;
    $r->{missing_cover} = $covers;
}

# The verdict of Context values, rules 2-5 (rule 1, the check's own setup reasons, is decided in main).
# The transport's records come before any error reason the plugin reports; once the one libraryV3 POST
# was sent, its answer decides; refused requests are never failures (they were never sent).
sub judgeLibraryV3 {
    my ($ctx) = @_;
    my $r = newResult();
    my $set = sub { @$r{qw(status reason)} = @_; return $r };
    $r->{rootlist} = $ctx->{rootlist} if defined $ctx->{rootlist};

    my @rec = @SpotOnLibv3Check::RECORDS;
    my ($post) = grep { $_->{kind} eq 'libv3' } @rec;
    my $e = (ref($ctx->{err}) eq 'HASH' && defined $ctx->{err}{error} && !ref $ctx->{err}{error}) ? $ctx->{err}{error} : '';
    if ($post) {
        $r->{http}   = $post->{code};
        $r->{pseudo} = pseudoCount($SpotOnLibv3Check::PF_RAW) ? 1 : 0;
        pageCounts($ctx, $r);
    }

    # 2. a 429 from any host is a rate limit, never broken (D-12); so is a login5 throttle answer
    return $set->('ratelimited', 'rate_limited') if $SpotOnLibv3Check::RATE_LIMITED || $e eq 'rate_limited';
    # 3. the deadline passed before the op delivered
    return $set->('unreachable', 'deadline') if $ctx->{deadline_hit};

    my $failed = sub { my ($x) = @_; return $x->{exit} != 0 || $x->{code} eq '000' };
    # 4. the POST was sent: its answer decides
    if ($post) {
        my $c = $post->{code};
        return $set->('unreachable', 'transport') if $failed->($post);
        return $set->('unreachable', 'http_5xx')  if $c =~ /\A5/;
        return $set->('unreachable', 'http_3xx')  if $c =~ /\A3/;   # a POST redirect is never followed
        return $set->('broken', "http_$c")        unless $c =~ /\A2/;
        return $set->('broken', $e)               if $e eq 'graphql_error' || $e eq 'parse_error' || $e eq 'unknown_shape';
        return $set->('setup', 'no_request')      unless ref($ctx->{page}) eq 'HASH';
        return $set->('broken', 'no_playlists')   if $r->{playlists} == 0;
        return $set->('broken', 'no_pseudo')      unless $r->{pseudo};
        return $set->('broken', 'missing_name')   if $r->{missing_name} > MAX_MISSING_NAME;
        return $set->('broken', 'missing_cover')  if $r->{missing_cover} > MAX_MISSING_COVER;
        return $set->('ok', 'none');
    }

    # 5. no POST was sent
    for my $kind (qw(login5 page bundle)) {
        return $set->('unreachable', "${kind}_unreachable")
            if grep { $_->{kind} eq $kind && ($failed->($_) || $_->{code} =~ /\A5/) } @rec;
    }
    # a redirect that was not followed (a POST, no usable Location, or the hop limit) is unreachable, never broken
    for my $kind (qw(login5 page bundle)) {
        return $set->('unreachable', "${kind}_redirect")
            if grep { $_->{kind} eq $kind && !$_->{followed} && $_->{code} =~ /\A3/ } @rec;
    }
    return $set->('setup', 'login_failed')
        if $e eq 'invalid_credentials' || grep { $_->{kind} eq 'login5' && $_->{code} =~ /\A4/ } @rec;
    for my $kind (qw(page bundle)) {
        my ($bad) = grep { $_->{kind} eq $kind && $_->{code} =~ /\A4/ } @rec;
        return $set->('broken', "${kind}_http_$bad->{code}") if $bad;
    }
    return $set->('setup', $e)  if $e eq 'internal_error' || $e eq 'mint_failed';
    # op_missing and hash_broken are Spotify's fault only when the web player page answered 2xx: the plugin
    # also reports hash_broken when its own scrape code dies before the page request (97.2-04 A3-CR-1)
    my $pageOk = grep { $_->{kind} eq 'page' && !$failed->($_) && $_->{code} =~ /\A2/ } @rec;
    return $set->('broken', $e) if $pageOk && ($e eq 'op_missing' || $e eq 'hash_broken');
    return $set->('setup', 'no_request');
}

# ------------------------------------------------------------
# run
# ------------------------------------------------------------
my ($opName, $knownBad, $verdictExit) = ('libraryV3', undef, 0);
{
    local $SIG{__WARN__} = sub { };
    GetOptionsFromArray(\@ARGV, 'op=s' => \$opName, 'known-bad:s' => \$knownBad, 'verdict-exit' => \$verdictExit)
        or usage();
}
usage() if @ARGV;
my $mode = 'normal';
if (defined $knownBad) {
    $SpotOnLibv3Check::KNOWN_BAD = length $knownBad ? $knownBad : 'PRODUCER';
    $mode        = 'known-bad';
    $verdictExit = 1;
}

my $ROOT = dirname(dirname(dirname(abs_path(__FILE__))));
my $result;

# 97.2-04 A3-WR-3: one run at a time (an overlapping run would read the same notified value and notify
# twice), and a state.json that exists but does not parse stops the run before any request
my ($LOCK, $STATE, $skipFiles);
my $preWhy;
{
    my $d = ensureStateDir();
    if (!defined $d || !open($LOCK, '>>', "$d/check.lock")) { $preWhy = 'state_dir'; $skipFiles = 1 }
    elsif (!flock($LOCK, LOCK_EX | LOCK_NB))  { $preWhy = 'locked';    $skipFiles = 1 }
    elsif ($mode eq 'normal') {
        $STATE = -e "$d/state.json" ? readState("$d/state.json") : {};
        $preWhy = 'state_invalid' unless $STATE;
    }
}

if ($preWhy) {
    $result = newResult();
    @$result{qw(status reason)} = ('setup', $preWhy);
}
elsif (my $why = setupChecks($ROOT, $opName)) {
    $result = newResult();
    @$result{qw(status reason)} = ('setup', $why);
}
elsif (!loadPlugin($ROOT)) {
    $result = newResult();
    @$result{qw(status reason)} = ('setup', 'probe_die');
}
else {
    my $deadlineSecs = (defined $ENV{SPOTON_LIBV3_CHECK_DEADLINE} && $ENV{SPOTON_LIBV3_CHECK_DEADLINE} =~ /\A[0-9]+\z/)
        ? $ENV{SPOTON_LIBV3_CHECK_DEADLINE} + 0 : DEFAULT_DEADLINE;
    my $ctx = { acct => $SpotOnLibv3Check::ACCT, deadline => Time::HiRes::time() + $deadlineSecs };
    my $ran = eval { $OPS{$opName}{run}->($ctx, sub { $ctx->{delivered} = 1 }); 1 };
    $ctx->{die} = 1 unless $ran;
    runLoop($ctx) unless $ctx->{die};
    # rule 1 first: a die of the plugin code, then a refused host
    if ($ctx->{die} || $SpotOnLibv3Check::GUARD_HOST) {
        $result = newResult();
        @$result{qw(status reason)} = ('setup', $ctx->{die} ? 'probe_die' : 'guard_host');
    }
    else {
        my $judged = eval { $OPS{$opName}{judge}->($ctx) };
        $result = $judged || do { my $r = newResult(); @$r{qw(status reason)} = ('setup', 'probe_die'); $r };
    }
}

SpotOnLibv3Check::cleanup();
my $line = logLine($result, $mode);
print "$line\n";

if ($mode eq 'normal' && !$skipFiles) {
    my $d = ensureStateDir();
    if (!defined $d) {
        stateWriteFailed();   # 97.2-04 RR2-IN-1: the dir went away mid-run and cannot be recreated
    }
    else {
        if (open(my $lf, '>>', "$d/check.log")) {
            print $lf "$line\n";
            close $lf;
        }
        updateState($d, $result, $STATE) if $STATE;
    }
}

my %EXIT = (ok => 0, broken => 1, ratelimited => 2, unreachable => 2, setup => 3);
exit($verdictExit ? ($EXIT{ $result->{status} } // 3) : 0);

# ------------------------------------------------------------
# state machine and notification (D-10, D-15), normal mode only
# ------------------------------------------------------------
# readState($file) -> the state hash, or undef when the file cannot be read or does not parse to a hash
sub readState {
    my ($file) = @_;
    open(my $fh, '<', $file) or return undef;
    local $/;
    my $s = eval { JSON::PP->new->utf8->decode(<$fh> // '') };
    close $fh;
    return ref($s) eq 'HASH' ? $s : undef;
}

# writeState($dir, $state) -> 1 when state.json now holds $state, else 0 (the temp file is removed). The temp
# name is fixed: the run holds check.lock, and a leftover of a killed run is removed first.
sub writeState {
    my ($d, $s) = @_;
    my $tmp = "$d/state.json.tmp";
    unlink $tmp if -f $tmp;
    sysopen(my $fh, $tmp, O_WRONLY | O_CREAT | O_EXCL, 0600) or return 0;
    my $ok = print $fh JSON::PP->new->utf8->canonical->pretty->encode($s);
    $ok = close($fh) && $ok;
    return 1 if $ok && rename($tmp, "$d/state.json");
    unlink $tmp;
    return 0;
}

sub stateWriteFailed { print isoNow() . " state_write_failed\n" }

# notify-send by PATH name, list form, every option ONE argv element, then exactly summary and body
sub notify {
    my ($health, $result, $since) = @_;
    my @argv = ('notify-send', '--app-name=SpotOn libraryV3-Check');
    if ($health eq 'broken') {
        push @argv, '--urgency=critical', 'SpotOn: libraryV3 kaputt',
            "Grund: $result->{reason}, HTTP $result->{http}. Details: journalctl --user -t spoton-libv3-check -n 20";
    }
    else {
        push @argv, 'SpotOn: libraryV3 wieder ok', "Seit $since.";
    }
    my $rc = system { $argv[0] } @argv;
    return $rc == 0 ? 1 : 0;
}

# First run = no notified value yet (state.json may exist from setup or unreachable runs): only broken
# notifies. Later: notify when the health differs from the notified health. notified takes the new
# health only when notify-send returned 0. No repeat reminder, no blind notification, no public step.
# The state is written BEFORE a notification (97.2-04 A3-WR-3): when it cannot be written, nothing is sent,
# because a notification the state cannot record would repeat on every run; the run says state_write_failed.
sub updateState {
    my ($d, $result, $s) = @_;
    my $now = isoNow();
    my $st  = $result->{status};
    my $want;
    if ($st eq 'ok' || $st eq 'broken') {
        if (!defined $s->{health} || $s->{health} ne $st) {
            $s->{health} = $st;
            $s->{since}  = $now;
        }
        if (!defined $s->{notified}) {
            if ($st eq 'broken') { $want = 'broken' }
            else                 { $s->{notified} = 'ok' }
        }
        elsif ($s->{notified} ne $s->{health}) {
            $want = $s->{health};
        }
    }
    $s->{last_verdict} = $st;
    $s->{last_run}     = $now;
    return stateWriteFailed() unless writeState($d, $s);
    if (defined $want && notify($want, $result, $s->{since})) {
        $s->{notified} = $want;
        stateWriteFailed() unless writeState($d, $s);
    }
}
