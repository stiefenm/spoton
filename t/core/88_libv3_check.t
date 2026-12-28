#!/usr/bin/perl
# Phase 97.2 plan 97.2-02 (MEAS-05): offline test of tools/libv3-check/check.pl against a FAKE curl and a
# FAKE notify-send placed first on PATH. No network, no real account, HOME and TMPDIR in a temp dir.
#
# The fake curl answers by URL (login5, web player page, bundle, apresolve, rootlist, Pathfinder), keeps
# a JSON line per request in $FAKE_LOG (method, url, argv, headers, body hex, -K file mode) and is
# switched by FAKE_* env. The fake notify-send parses its argv the way libnotify 0.8.8 does (lavender's
# version) and logs it. Every secret here is a recognisable fake; none may reach any output.
use strict;
use warnings;
use Test::More;
use File::Basename qw(dirname);
use File::Copy qw(copy);
use File::Path qw(remove_tree make_path);
use File::Temp qw(tempdir);
use Cwd qw(abs_path);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use JSON::PP qw(decode_json encode_json);
use MIME::Base64 qw(encode_base64);
use Digest::MD5 qw(md5_hex);
use Fcntl qw(:flock);

my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));   # t/<group>/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

use lib do { my $d = dirname(dirname(dirname(abs_path($0)))); $d };
use Plugins::SpotOn::API::ProtobufLite;
my $PB = 'Plugins::SpotOn::API::ProtobufLite';

# SPOTON_LIBV3_CHECK_TOOL may point the test at another copy; mutants run an archived tree's own test.
my $TOOL = $ENV{SPOTON_LIBV3_CHECK_TOOL} || "$project_dir/tools/libv3-check/check.pl";
ok(-f $TOOL, '97.2 libv3 tool exists');

# ------------------------------------------------------------
# Fake secrets. NONE of these may appear in any output, argv, log or state file.
# ------------------------------------------------------------
my $USERNAME = 'fakeuser_libv3_9722';
my $AUTH_RAW = 'FAKE_AUTH_DATA_BYTES_libv3_9722';
my $TOKEN    = 'FAKE_LOGIN5_TOKEN_libv3_9722';
my $ACCT     = substr(md5_hex($USERNAME), 0, 8);
my @SECRETS  = ($USERNAME, $AUTH_RAW, encode_base64($AUTH_RAW, ''), $TOKEN, $ACCT);
my $FAKE_HASH = '0123456789abcdef' x 4;
my $PF_URL    = 'https://api-partner.spotify.com/pathfinder/v2/query';

# ------------------------------------------------------------
# Scratch area: bodies built from the fixture, bin with the fakes, a hook that hides modules
# ------------------------------------------------------------
my $tmp    = tempdir(CLEANUP => 1);
my $bin    = "$tmp/bin";
my $bodies = "$tmp/bodies";
my $hook   = "$tmp/hook";
my $tdir   = "$tmp/tmpdir";
my $home   = "$tmp/home";
my $flog   = "$tmp/curl.log";
my $nlog   = "$tmp/notify.log";
make_path($bin, $bodies, $hook, $tdir);

my $fixture = do {
    open(my $fh, '<', "$project_dir/t/fixtures/pathfinder/k1b-libraryV3.json") or die "fixture: $!";
    local $/;
    decode_json(<$fh>);
};
my $PAGE0 = $fixture->{pages}{0};

sub write_body {
    my ($name, $content) = @_;
    open(my $fh, '>', "$bodies/$name") or die $!;
    binmode $fh;
    print $fh $content;
    close $fh;
}
sub clone { return decode_json(encode_json($_[0])) }

write_body('page0.json', encode_json($PAGE0));

# rootlist protobuf from the fixture rootlist (t/core/66 encoders, k1b form)
sub pbf { return $PB->can('encode_field')->(@_) }
sub rootlist_decoration {
    my (%a) = @_;
    my $b = '';
    $b .= pbf(1, 2, $a{revision}) if defined $a{revision};
    my $attrs = '';
    $attrs .= pbf(1, 2, $a{name}) if defined $a{name};
    $attrs .= pbf(3, 2, $a{picture}) if defined $a{picture};
    for my $ps (@{ $a{picture_size} || [] }) {
        $attrs .= pbf(13, 2, pbf(1, 2, $ps->[0]) . pbf(2, 2, $ps->[1]));
    }
    $b .= pbf(2, 2, $attrs) if length $attrs;
    $b .= pbf(3, 0, $a{track_count} // 0);
    $b .= pbf(5, 2, $a{owner}) if defined $a{owner};
    return $b;
}
{
    my $list = '';
    my @rl = @{ $fixture->{rootlist} };
    $list .= pbf(3, 2, pbf(1, 2, $_->{uri})) for @rl;
    for my $d (@rl) {
        my @ps = map { ref($_) eq 'ARRAY' ? $_ : (ref($_) eq 'HASH' ? [ $_->{target} // $_->{size} // '', $_->{url} // '' ] : ()) }
            @{ $d->{picture_size} || [] };
        $list .= pbf(4, 2, rootlist_decoration(name => $d->{name}, owner => $d->{owner}, track_count => 5,
            (defined $d->{revision} ? (revision => $d->{revision}) : ()),
            (defined $d->{picture}  ? (picture  => $d->{picture})  : ()),
            (@ps ? (picture_size => \@ps) : ())));
    }
    write_body('rootlist.bin', pbf(5, 2, $list));
}

# hook module: dies for HTTP::Response/Message/Headers, LWP and every Slim module
{
    open(my $fh, '>', "$hook/SpotOnHide9722.pm") or die $!;
    print $fh <<'HOOK';
package SpotOnHide9722;
unshift @INC, sub {
    my (undef, $file) = @_;
    die "hidden by t/core/88: $file\n"
        if $file =~ m{\A(?:HTTP/(?:Response|Message|Headers)\.pm|LWP\.pm|LWP/|Slim/)};
    return;
};
1;
HOOK
    close $fh;
}

# ------------------------------------------------------------
# The fake curl
# ------------------------------------------------------------
my $FAKE_CURL = <<'FAKE_CURL';
#!PERL
use strict;
use warnings;
use lib $ENV{FAKE_ROOT};
use File::Basename qw(dirname);
use JSON::PP qw(decode_json encode_json);
use Plugins::SpotOn::API::ProtobufLite;
my $PB = 'Plugins::SpotOn::API::ProtobufLite';
sub enc { $PB->can('encode_field')->(@_) }

my @argv = @ARGV;
my ($cfg, $wfmt, $out, $hdr, $method, $url, $data, %flag);
while (@argv) {
    my $a = shift @argv;
    if    ($a eq '-K')            { $cfg    = shift @argv }
    elsif ($a eq '-w')            { $wfmt   = shift @argv }
    elsif ($a eq '-o')            { $out    = shift @argv }
    elsif ($a eq '-D')            { $hdr    = shift @argv }
    elsif ($a eq '-X')            { $method = shift @argv }
    elsif ($a eq '--data-binary') { $data   = shift @argv }
    elsif ($a eq '--max-time')    { $flag{'--max-time'} = shift @argv }
    elsif ($a eq '--proto' || $a eq '--max-redirs') { $flag{$a} = shift @argv }
    elsif ($a =~ /^-/)            { $flag{$a} = 1 }
    else                          { $url = $a }
}

my (@hdrs, %H);
my ($cfgMode, $dirMode) = ('-', '-');
if (defined $cfg && open(my $c, '<', $cfg)) {
    $cfgMode = sprintf('%04o', (stat $cfg)[2] & 07777);
    $dirMode = sprintf('%04o', (stat dirname($cfg))[2] & 07777);
    while (my $l = <$c>) {
        if ($l =~ /^header = "(.*)"\s*$/) {
            (my $h = $1) =~ s/\\(["\\])/$1/g;
            push @hdrs, $h;
            my ($k, $v) = split /:\s*/, $h, 2;
            $H{lc $k} = $v;
        }
        elsif ($l =~ /^url = "(.*)"\s*$/) {
            (my $u = $1) =~ s/\\(["\\])/$1/g;
            $url = $u;
        }
    }
    close $c;
}
$method ||= defined $data ? 'POST' : 'GET';
my $body = '';
if (defined $data && $data eq '@-') { local $/; binmode STDIN; $body = <STDIN> // ''; }

open(my $lf, '>>', $ENV{FAKE_LOG}) or die $!;
print $lf encode_json({
    method => $method, url => $url, argv => [@ARGV], headers => \@hdrs,
    body_hex => unpack('H*', $body), cfg_mode => $cfgMode, dir_mode => $dirMode,
    max_time => $flag{'--max-time'}, flags => [ sort keys %flag ],
}), "\n";
close $lf;

sub slurp { my ($n) = @_; open(my $f, '<', "$ENV{FAKE_BODIES}/$n") or die "no body $n"; binmode $f; local $/; return <$f>; }

my $BUNDLE  = 'https://open.spotifycdn.com/cdn/build/web-player/web-player.TEST.js';
my $BUNDLE2 = 'https://open.spotifycdn.com/cdn/build/web-player/vendor.TEST2.js';
my ($code, $payload, @extra, $cexit) = (404, '{"error":"fake_not_found"}');

if ($method eq 'POST' && $url eq 'https://login5.spotify.com/v3/login') {
    if (defined $ENV{FAKE_CURL_EXIT_LOGIN5}) { $cexit = $ENV{FAKE_CURL_EXIT_LOGIN5} }
    elsif (defined $ENV{FAKE_LOGIN5_CODE} && $ENV{FAKE_LOGIN5_CODE} ne '200') {
        ($code, $payload) = ($ENV{FAKE_LOGIN5_CODE}, '');
        push @extra, 'Retry-After: 30' if $code eq '429';
        push @extra, 'Location: https://login5.spotify.com/v3/login' if $code =~ /\A3/;
    }
    elsif (defined $ENV{FAKE_LOGIN5_ERROR}) { ($code, $payload) = (200, enc(2, 0, $ENV{FAKE_LOGIN5_ERROR})) }
    else {
        ($code, $payload) = (200, enc(1, 2, enc(1, 2, $ENV{FAKE_USERNAME}) . enc(2, 2, $ENV{FAKE_TOKEN}) . enc(4, 0, 3600)));
    }
}
elsif ($method eq 'GET' && ($ENV{FAKE_PAGE_REDIRECT} // '') eq 'loop' && $url =~ m{\Ahttps://open\.spotify\.com/(?:loop([0-9]+))?\z}) {
    ($code, $payload) = (302, '');
    push @extra, 'Location: /loop' . (($1 // 0) + 1);
}
elsif ($method eq 'GET' && ($ENV{FAKE_PAGE_REDIRECT} // '') eq 'self' && $url eq 'https://open.spotify.com/') {
    ($code, $payload) = (302, '');
    push @extra, 'Location: https://open.spotify.com/';
}
elsif ($method eq 'GET' && ($ENV{FAKE_PAGE_REDIRECT} // '') =~ /\Aonce(?:_ws)?\z/ && $url eq 'https://open.spotify.com/') {
    ($code, $payload) = (302, '');
    push @extra, 'Location: https://open.spotify.com/intl-de/' . ($ENV{FAKE_PAGE_REDIRECT} eq 'once_ws' ? '  ' : '');
}
elsif ($method eq 'GET' && ($url eq 'https://open.spotify.com/'
        || (($ENV{FAKE_PAGE_REDIRECT} // '') =~ /\Aonce(?:_ws)?\z/ && $url eq 'https://open.spotify.com/intl-de/'))) {
    if (defined $ENV{FAKE_PAGE_CODE} && $ENV{FAKE_PAGE_CODE} ne '200') { ($code, $payload) = ($ENV{FAKE_PAGE_CODE}, 'no') }
    else {
        my $html = '<html><head>';
        $html .= '<script src="' . $ENV{FAKE_PAGE_EXTRA_SRC} . '"></script>' if defined $ENV{FAKE_PAGE_EXTRA_SRC};
        $html .= '<script src="' . $BUNDLE . '"></script>';
        $html .= '<script src="' . $BUNDLE2 . '"></script>' if $ENV{FAKE_EXTRA_BUNDLE_503};
        ($code, $payload) = (200, $html . '</head></html>');
    }
}
elsif ($method eq 'GET' && $url eq $BUNDLE) {
    if (($ENV{FAKE_BUNDLE_REDIRECT} // '') eq 'self') { ($code, $payload) = (302, ''); push @extra, "Location: $BUNDLE" }
    elsif (defined $ENV{FAKE_BUNDLE_CODE} && $ENV{FAKE_BUNDLE_CODE} ne '200') { ($code, $payload) = ($ENV{FAKE_BUNDLE_CODE}, 'no') }
    elsif ($ENV{FAKE_BUNDLE_NOHASH}) {
        ($code, $payload) = (200, 'x=[new i.l("home","query","' . ('f' x 64) . '")];');
    }
    else {
        ($code, $payload) = (200, 'x=[new i.l("libraryV3","query","' . $ENV{FAKE_HASH} . '"),new i.l("home","query","' . ('f' x 64) . '")];');
    }
}
elsif ($method eq 'GET' && $url eq $BUNDLE2) {
    ($code, $payload) = (503, 'busy');
}
elsif ($method eq 'GET' && $url =~ m{^https://apresolve\.spotify\.com/}) {
    my $host = $ENV{FAKE_APRESOLVE_HOST} // 'gew4-spclient.spotify.com';
    ($code, $payload) = (200, '{"spclient":["' . $host . ':443"]}');
}
elsif ($method eq 'GET' && $url =~ m{/playlist/v2/user/[^/]+/rootlist}) {
    if (defined $ENV{FAKE_ROOTLIST_CODE} && $ENV{FAKE_ROOTLIST_CODE} ne '200') { ($code, $payload) = ($ENV{FAKE_ROOTLIST_CODE}, '') }
    else { ($code, $payload) = (200, slurp('rootlist.bin')) }
}
elsif ($method eq 'POST' && $url eq 'https://api-partner.spotify.com/pathfinder/v2/query') {
    if (defined $ENV{FAKE_STATE_VANISH}) {   # 97.2-04 RR2-IN-1: the state dir goes away mid-run, a file takes its place
        system('rm', '-rf', '--', $ENV{FAKE_STATE_VANISH});
        if (open(my $x, '>', $ENV{FAKE_STATE_VANISH})) { close $x }
    }
    my $req = eval { decode_json($body) } || {};
    my $features = (ref($req->{variables}) eq 'HASH' && ref($req->{variables}{features}) eq 'ARRAY') ? $req->{variables}{features} : [];
    if (defined $ENV{FAKE_CURL_EXIT_POST}) { $cexit = $ENV{FAKE_CURL_EXIT_POST} }
    elsif ($ENV{FAKE_PF_BAD_FEATURE_400} && @$features > 2) {
        ($code, $payload) = (400, '{"errors":[{"message":"VALIDATION_INVALID_TYPE_VARIABLE","path":["features",2]}]}');
    }
    elsif (defined $ENV{FAKE_PF_CODE} && $ENV{FAKE_PF_CODE} ne '200') {
        ($code, $payload) = ($ENV{FAKE_PF_CODE}, '{"errors":[{"message":"fake"}]}');
        push @extra, 'Retry-After: 30' if $code eq '429';
        push @extra, 'Location: https://api-partner.spotify.com/pathfinder/v2/query' if $code =~ /\A3/;
    }
    else { ($code, $payload) = (200, slurp(($ENV{FAKE_PF_BODY} // 'page0') . '.json')) }
}

if (defined $cexit) {
    print STDERR "curl: ($cexit) Failed to connect\n";
    if (defined $wfmt) { (my $w = $wfmt) =~ s/%\{http_code\}/000/g; print $w; }
    exit $cexit;
}
if (defined $out) { open(my $o, '>', $out) or die $!; binmode $o; print $o $payload; close $o; }
else { binmode STDOUT; print $payload; }
if (defined $hdr) {
    open(my $h, '>', $hdr) or die $!;
    print $h "HTTP/2 $code \r\n", (map { "$_\r\n" } 'content-type: application/octet-stream', @extra), "\r\n";
    close $h;
}
if (defined $wfmt) { (my $w = $wfmt) =~ s/%\{http_code\}/$code/g; print $w; }
exit 0;
FAKE_CURL

# ------------------------------------------------------------
# The fake notify-send: parses like libnotify 0.8.8 (GOption), logs its argv
# ------------------------------------------------------------
my $FAKE_NOTIFY = <<'FAKE_NOTIFY';
#!PERL
use strict;
use warnings;
use JSON::PP qw(encode_json);
my %withValue = map { $_ => 1 } qw(-a --app-name -u --urgency -i --icon -c --category -t --expire-time -h --hint -r --replace-id -A --action);
my %flagOnly  = map { $_ => 1 } qw(-e --transient -p --print-id -w --wait -? --help -v --version);
my @argv = @ARGV;
my @pos;
while (@argv) {
    my $a = shift @argv;
    if ($a eq '--') { push @pos, @argv; last }
    if ($a =~ /\A(--[a-z-]+)=/ && $withValue{$1}) { next }
    if ($withValue{$a}) { shift @argv; next }
    if ($flagOnly{$a})  { next }
    if ($a =~ /\A(-[auicthrA])./) { next }    # short option with its value attached
    if ($a =~ /\A-/) { print STDERR "Unknown option $a\n"; exit 1 }
    push @pos, $a;
}
if (!@pos)    { print STDERR "No summary specified.\n"; exit 1 }
if (@pos > 2) { print STDERR "Invalid number of options.\n"; exit 1 }
open(my $lf, '>>', $ENV{FAKE_NOTIFY_LOG}) or die $!;
print $lf encode_json([ 'notify-send', @ARGV ]), "\n";
close $lf;
exit($ENV{FAKE_NOTIFY_RC} // 0);
FAKE_NOTIFY

for ([curl => $FAKE_CURL], ['notify-send' => $FAKE_NOTIFY]) {
    my ($name, $src) = @$_;
    $src =~ s/^#!PERL/#!$^X/;
    open(my $fh, '>', "$bin/$name") or die $!;
    print $fh $src;
    close $fh;
    chmod 0755, "$bin/$name";
}

# ------------------------------------------------------------
# Harness
# ------------------------------------------------------------
my $CREDS_DIR  = "$home/.config/spoton-libv3-check";
my $CREDS_FILE = "$CREDS_DIR/credentials.json";
my $STATE_DIR  = "$home/.local/state/spoton-libv3-check";
my @ALL_OUT;    # every stdout and stderr of every run
my @ALL_REQ;    # every fake curl request of every run

sub write_creds {
    my (%o) = @_;
    make_path($CREDS_DIR);
    chmod 0700, $CREDS_DIR;
    my $data = { username => $USERNAME, auth_type => 1, auth_data => encode_base64($AUTH_RAW, ''), %{ $o{data} || {} } };
    open(my $fh, '>', $CREDS_FILE) or die $!;
    print $fh encode_json($data);
    close $fh;
    chmod($o{mode} // 0600, $CREDS_FILE);
}

# fresh_home(): a new HOME with valid credentials and no state
sub fresh_home {
    remove_tree($home);
    make_path($home);
    write_creds();
}

sub read_lines {
    my ($f) = @_;
    my @l;
    if (open(my $fh, '<', $f)) { @l = <$fh>; close $fh; }
    return @l;
}

# run_tool(\%env, @args) -> { exit, out, err, req => [...], notify => [[argv]...] }
sub run_tool {
    my ($env, @args) = @_;
    my %e = %{ $env || {} };
    my $tool = delete $e{TOOL} // $TOOL;
    unlink $flog, $nlog;
    local %ENV = (
        %ENV,
        HOME            => $home,
        TMPDIR          => $tdir,
        PATH            => "$bin:$ENV{PATH}",
        FAKE_ROOT       => $project_dir,
        FAKE_LOG        => $flog,
        FAKE_NOTIFY_LOG => $nlog,
        FAKE_BODIES     => $bodies,
        FAKE_HASH       => $FAKE_HASH,
        FAKE_USERNAME   => $USERNAME,
        FAKE_TOKEN      => $TOKEN,
        %e,
    );
    delete $ENV{$_} for grep { !defined $ENV{$_} } keys %ENV;
    my ($w, $r, $er) = (gensym(), gensym(), gensym());
    my $pid = open3($w, $r, $er, $^X, $tool, @args);
    close $w;
    my $out = do { local $/; <$r> } // '';
    my $err = do { local $/; <$er> } // '';
    close $r;
    close $er;
    waitpid($pid, 0);
    my $exit = $? >> 8;
    my @req    = map { decode_json($_) } read_lines($flog);
    my @notify = map { decode_json($_) } read_lines($nlog);
    push @ALL_OUT, $out, $err;
    push @ALL_REQ, @req;
    return { exit => $exit, out => $out, err => $err, req => \@req, notify => \@notify };
}

sub field {
    my ($res, $key) = @_;
    return $res->{out} =~ /(?:^| )\Q$key\E=(\S+)/m ? $1 : undef;
}
sub pf_posts { my ($res) = @_; return grep { $_->{method} eq 'POST' && $_->{url} eq $PF_URL } @{ $res->{req} } }
sub pf_body  { my ($r) = @_; return decode_json(pack('H*', $r->{body_hex})) }
sub leftover_tmp { opendir(my $d, $tdir) or return -1; my @l = grep { /^spoton-libv3-check-/ } readdir $d; closedir $d; return scalar @l }
sub state_text {
    my $all = '';
    return $all unless -d $STATE_DIR;
    opendir(my $d, $STATE_DIR) or return $all;
    for my $f (grep { -f "$STATE_DIR/$_" } readdir $d) { $all .= join('', read_lines("$STATE_DIR/$f")) }
    closedir $d;
    return $all;
}
sub leaks { my ($text) = @_; return grep { index($text, $_) >= 0 } @SECRETS }

my $DATE = qr/\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d[+-]\d\d:\d\d/;

# ------------------------------------------------------------
# 1. ok path
# ------------------------------------------------------------
{
    fresh_home();
    my $res = run_tool({});
    my $n = scalar @{ $res->{req} };
    is($res->{exit}, 0, '97.2 libv3 ok exit 0 in timer mode');
    like($res->{out},
        qr/\A$DATE status=ok reason=none http=200 playlists=49 pseudo=1 total=99 rootlist=97 missing_name=0 missing_cover=0 libv3_requests=1 requests=$n refused=0 warnings=0 mode=normal\n\z/,
        "97.2 libv3 ok log line on stdout (requests=$n)");
    is(leftover_tmp(), 0, '97.2 libv3 ok no spoton-libv3-check-* temp dir left after the run');

    my @posts = pf_posts($res);
    is(scalar @posts, 1, '97.2 libv3 ok exactly one Pathfinder POST');
    my $b = @posts ? pf_body($posts[0]) : {};
    my $v = $b->{variables} || {};
    ok(($b->{operationName} // '') eq 'libraryV3'
        && encode_json($v->{features} || []) eq '["LIKED_SONGS","YOUR_EPISODES_V2"]'
        && encode_json($v->{filters} || []) eq '["Playlists"]'
        && defined $v->{limit} && $v->{limit} == 50 && defined $v->{offset} && $v->{offset} == 0
        && ($b->{extensions}{persistedQuery}{sha256Hash} // '') eq $FAKE_HASH,
        '97.2 libv3 ok the POST carries operationName libraryV3, the plugin variables and the scraped hash');
    my @names = sort map { (split /:/, $_, 2)[0] } @{ $posts[0]{headers} || [] };
    is(join(',', @names), 'Accept,App-Platform,Authorization,Content-Type,Origin,Referer,User-Agent,spotify-app-version',
        '97.2 libv3 ok the POST carries the 8 headers of the plugin');
    my @badmode = grep { $_->{cfg_mode} ne '0600' || $_->{dir_mode} ne '0700' } @{ $res->{req} };
    ok($n > 0 && !@badmode, '97.2 libv3 ok every -K file is 0600 inside a 0700 dir');
    my @noflag = grep { !grep({ $_ eq '--compressed' } @{ $_->{flags} }) || ($_->{max_time} // '') ne '30' } @{ $res->{req} };
    ok(!@noflag, '97.2 libv3 ok every request runs with --compressed and --max-time 30');

    my $argv = join("\n", map { join(' ', @{ $_->{argv} }) } @{ $res->{req} });
    my @l = leaks(join("\n", $res->{out}, $res->{err}, $argv, state_text()));
    is(scalar @l, 0, '97.2 libv3 ok no fake secret in stdout, stderr, curl argv, check.log or state dir');
    my @log = read_lines("$STATE_DIR/check.log");
    ok(@log == 1 && $log[0] eq $res->{out}, '97.2 libv3 ok check.log has exactly the one line');
    is(scalar @{ $res->{notify} }, 0, '97.2 libv3 ok first run ok sends no notification');
    my @kinds = map { $_->{method} . ' ' . ($_->{url} =~ m{^https://([^/]+)} ? $1 : '?') } @{ $res->{req} };
    is(join(',', @kinds),
        'POST login5.spotify.com,GET open.spotify.com,GET open.spotifycdn.com,POST api-partner.spotify.com,GET apresolve.spotify.com,GET gew4-spclient.spotify.com:443',
        '97.2 libv3 ok request sequence login5, page, bundle, libraryV3, apresolve, rootlist');
}

# the same run with HTTP::Response, LWP and every Slim module hidden
{
    my $probe = do {
        open(my $saved, '>&', \*STDERR) or die $!;
        open(STDERR, '>', '/dev/null') or die $!;
        my $rc = system($^X, "-I$hook", '-MSpotOnHide9722', '-e', 'require Slim::Utils::Log; require HTTP::Response;');
        open(STDERR, '>&', $saved) or die $!;
        $rc;
    };
    ok($probe != 0, '97.2 libv3 ok the hide hook really refuses Slim and HTTP::Response');
    fresh_home();
    my $res = run_tool({ PERL5OPT => "-I$hook -MSpotOnHide9722" });
    my $n = scalar @{ $res->{req} };
    like($res->{out},
        qr/\A$DATE status=ok reason=none http=200 playlists=49 pseudo=1 total=99 rootlist=97 missing_name=0 missing_cover=0 libv3_requests=1 requests=$n refused=0 warnings=0 mode=normal\n\z/,
        '97.2 libv3 ok same line with HTTP::Response, LWP and Slim hidden');
}

# ------------------------------------------------------------
# Pathfinder body variants built from the fixture page 0
# ------------------------------------------------------------
{
    my @items = @{ $PAGE0->{data}{me}{libraryV3}{items} };
    my $isPl  = sub { ($_[0]{item}{data}{__typename} // '') eq 'Playlist' };
    my $with  = sub {
        my ($name, $mut) = @_;
        my $p = clone($PAGE0);
        $mut->($p, $p->{data}{me}{libraryV3}{items});
        write_body("$name.json", encode_json($p));
    };
    my $e = clone($PAGE0);
    $e->{errors} = [ { message => 'fake graphql error' } ];
    write_body('errors.json', encode_json($e));
    write_body('noshape.json', encode_json({ data => { me => { somethingElse => {} } } }));
    write_body('nojson.json', '<html>not json</html>');
    $with->('empty', sub { my ($p, $it) = @_; @$it = grep { !$isPl->($_) } @$it; });
    $with->('nopseudo', sub { my ($p, $it) = @_; @$it = grep { $isPl->($_) } @$it; });
    for my $n (5, 6) {
        $with->("noname_$n", sub {
            my ($p, $it) = @_;
            my $k = 0;
            for my $x (grep { $isPl->($_) } @$it) { last if $k++ >= $n; $x->{item}{data}{ownerV2}{data}{name} = ''; }
        });
        $with->("nocover_$n", sub {
            my ($p, $it) = @_;
            my $k = 0;
            for my $x (grep { $isPl->($_) } @$it) { last if $k++ >= $n; $x->{item}{data}{images} = { items => [] }; }
        });
    }
}

sub has_status {
    my ($res, $status, $reason, %more) = @_;
    return 0 unless defined field($res, 'status') && field($res, 'status') eq $status;
    return 0 unless defined field($res, 'reason') && field($res, 'reason') eq $reason;
    for my $k (keys %more) { return 0 unless defined field($res, $k) && field($res, $k) eq $more{$k} }
    return 1;
}
sub count_req {
    my ($res, $method, $re) = @_;
    return scalar grep { $_->{method} eq $method && $_->{url} =~ $re } @{ $res->{req} };
}
sub show { my ($res) = @_; diag('stdout: ' . $res->{out}); }

# ------------------------------------------------------------
# 2. verdicts
# ------------------------------------------------------------
{
    my @cases = (
        ['POST 400 is broken http_400',                    { FAKE_PF_CODE => 400 },             'broken', 'http_400', http => 400],
        ['200 with errors[] is broken graphql_error',      { FAKE_PF_BODY => 'errors' },        'broken', 'graphql_error'],
        ['200 without data.me.libraryV3 is unknown_shape', { FAKE_PF_BODY => 'noshape' },       'broken', 'unknown_shape'],
        ['non-JSON 200 is broken parse_error',             { FAKE_PF_BODY => 'nojson' },        'broken', 'parse_error'],
        ['bundle without the hash is broken, no POST',     { FAKE_BUNDLE_NOHASH => 1 },         'broken', undef, libv3_requests => 0],
        ['page with 0 playlists is broken no_playlists',   { FAKE_PF_BODY => 'empty' },         'broken', 'no_playlists'],
        ['no PseudoPlaylist item is broken no_pseudo',     { FAKE_PF_BODY => 'nopseudo' },      'broken', 'no_pseudo'],
        ['6 playlists without owner name is missing_name', { FAKE_PF_BODY => 'noname_6' },      'broken', 'missing_name', missing_name => 6],
        ['5 playlists without owner name is still ok',     { FAKE_PF_BODY => 'noname_5' },      'ok',     'none', missing_name => 5],
        ['6 playlists without cover is missing_cover',     { FAKE_PF_BODY => 'nocover_6' },     'broken', 'missing_cover', missing_cover => 6],
        ['5 playlists without cover is still ok',          { FAKE_PF_BODY => 'nocover_5' },     'ok',     'none', missing_cover => 5],
        ['POST 503 is unreachable http_5xx',               { FAKE_PF_CODE => 503 },             'unreachable', 'http_5xx', http => 503],
        ['curl exit 7 on the POST is unreachable transport', { FAKE_CURL_EXIT_POST => 7 },      'unreachable', 'transport'],
        ['POST 403 is broken http_403',                    { FAKE_PF_CODE => 403 },             'broken', 'http_403', http => 403],
        ['page GET 503 is unreachable page_unreachable',   { FAKE_PAGE_CODE => 503 },           'unreachable', 'page_unreachable', libv3_requests => 0],
        ['page GET 403 is broken page_http_403',           { FAKE_PAGE_CODE => 403 },           'broken', 'page_http_403', libv3_requests => 0],
        ['bundle GET 503 is unreachable bundle_unreachable', { FAKE_BUNDLE_CODE => 503 },       'unreachable', 'bundle_unreachable', libv3_requests => 0],
        ['bundle GET 404 is broken bundle_http_404',       { FAKE_BUNDLE_CODE => 404 },         'broken', 'bundle_http_404', libv3_requests => 0],
        ['a tolerated second bundle 503 with POST 200 is ok', { FAKE_EXTRA_BUNDLE_503 => 1 },   'ok', 'none', libv3_requests => 1],
        ['a tolerated second bundle 503 with POST 400 is broken http_400', { FAKE_EXTRA_BUNDLE_503 => 1, FAKE_PF_CODE => 400 }, 'broken', 'http_400'],
        ['curl exit 7 on login5 is unreachable login5_unreachable', { FAKE_CURL_EXIT_LOGIN5 => 7 }, 'unreachable', 'login5_unreachable', libv3_requests => 0],
        ['login5 503 is unreachable login5_unreachable',   { FAKE_LOGIN5_CODE => 503 },         'unreachable', 'login5_unreachable', libv3_requests => 0],
        ['deadline 0 is unreachable deadline',             { SPOTON_LIBV3_CHECK_DEADLINE => 0 }, 'unreachable', 'deadline'],
    );
    for my $c (@cases) {
        my ($name, $env, $status, $reason, %more) = @$c;
        fresh_home();
        my $res = run_tool($env);
        my $ok;
        if (defined $reason) { $ok = has_status($res, $status, $reason, %more) }
        else {
            my $rs = field($res, 'reason') // '';
            $ok = has_status($res, $status, $rs, %more) && ($rs eq 'op_missing' || $rs eq 'hash_broken');
        }
        ok($ok && $res->{exit} == 0, "97.2 libv3 verdict $name") or show($res);
    }
}

# ------------------------------------------------------------
# 3. request guard (D-12, D-14)
# ------------------------------------------------------------
{
    fresh_home();
    my $res = run_tool({ FAKE_PF_CODE => 412 });
    ok(has_status($res, 'broken', 'http_412', http => 412, libv3_requests => 1, refused => 0)
        && count_req($res, 'GET', qr{\Ahttps://open\.spotify\.com/\z}) == 1,
        '97.2 libv3 guard POST 412 is broken http_412, one page GET, the plugin cooldown holds the re-scrape') or show($res);

    fresh_home();
    $res = run_tool({ FAKE_PF_CODE => 401 });
    ok(has_status($res, 'broken', 'http_401', http => 401, libv3_requests => 1, refused => 1),
        '97.2 libv3 guard POST 401 is broken http_401 and the re-mint is the one refused repeat') or show($res);
    is(count_req($res, 'POST', qr{login5}), 1, '97.2 libv3 guard POST 401 leaves exactly one login5 POST');
    is(scalar pf_posts($res), 1, '97.2 libv3 guard POST 401 leaves exactly one Pathfinder POST');

    fresh_home();
    $res = run_tool({ FAKE_ROOTLIST_CODE => 401 });
    ok(has_status($res, 'ok', 'none', rootlist => 'none') && (field($res, 'refused') // 0) >= 1,
        '97.2 libv3 guard rootlist 401 keeps status ok, rootlist=none, the re-mint refused') or show($res);
    ok(count_req($res, 'GET', qr{/rootlist}) == 1 && count_req($res, 'POST', qr{login5}) == 1,
        '97.2 libv3 guard rootlist 401 leaves one rootlist GET and one login5 POST');

    fresh_home();
    $res = run_tool({ FAKE_PF_CODE => 429 });
    ok(has_status($res, 'ratelimited', 'rate_limited', http => 429)
        && count_req($res, 'GET', qr{apresolve}) == 0 && count_req($res, 'GET', qr{/rootlist}) == 0,
        '97.2 libv3 guard POST 429 is ratelimited and nothing follows it') or show($res);

    fresh_home();
    $res = run_tool({ FAKE_LOGIN5_CODE => 429 });
    ok(has_status($res, 'ratelimited', 'rate_limited', libv3_requests => 0, requests => 1)
        && scalar @{ $res->{req} } == 1,
        '97.2 libv3 guard login5 429 is ratelimited after one request') or show($res);

    fresh_home();
    $res = run_tool({ FAKE_APRESOLVE_HOST => 'spclient.evil.example' });
    ok(has_status($res, 'setup', 'guard_host')
        && !grep({ $_->{url} =~ /evil\.example/ } @{ $res->{req} }),
        '97.2 libv3 guard an apresolve host outside spotify.com is refused, setup guard_host') or show($res);

    # 97.2-04 A3-CR-2: a control character in a URL or header would split the -K line, so curl would send
    # the token to the first host; every such request is refused before curl runs
    my $split = sub { my ($r) = @_; return grep { !defined $_->{url} || $_->{url} =~ /evil|referer/ } @{ $r->{req} } };
    fresh_home();
    $res = run_tool({ FAKE_APRESOLVE_HOST => 'evil.example\nreferer = x.spotify.com' });
    ok(has_status($res, 'setup', 'guard_host') && !$split->($res) && count_req($res, 'GET', qr{/rootlist}) == 0,
        '97.2 libv3 guard an apresolve host with an embedded newline is refused, setup guard_host') or show($res);

    fresh_home();
    $res = run_tool({ FAKE_PAGE_EXTRA_SRC => "https://open.spotifycdn.com/cdn/a\nreferer = b.js" });
    ok(has_status($res, 'setup', 'guard_host') && !$split->($res),
        '97.2 libv3 guard a bundle URL with an embedded newline is refused, setup guard_host') or show($res);

    fresh_home();
    $res = run_tool({ FAKE_TOKEN => "$TOKEN\nurl = \"https://evil.example/\"" });
    ok(has_status($res, 'setup', 'guard_host') && !$split->($res) && !pf_posts($res),
        '97.2 libv3 guard a header with an embedded newline is refused, setup guard_host, no Pathfinder POST') or show($res);

    # 97.2-04 A3-IN-1: one curl call is one request: no ~/.curlrc (-q first), no URL globbing, https only,
    # no redirect inside curl (redirects go through the guard instead)
    fresh_home();
    $res = run_tool({});
    my @argvs = map { $_->{argv} } @{ $res->{req} };
    my @off = grep {
        my @a = @$_;
        my $s = ' ' . join(' ', @a) . ' ';
        !($a[0] eq '-q' && $s =~ / --globoff / && $s =~ / --proto =https / && $s =~ / --max-redirs 0 /)
    } @argvs;
    ok(@argvs >= 5 && !@off, '97.2 libv3 guard every curl call starts with -q and has --globoff, --proto =https, --max-redirs 0')
        or diag('argv: ' . join(' | ', map { join(' ', @$_) } @off));
}

# ------------------------------------------------------------
# 3b. redirects (97.2-04 A3-WR-2): LMS follows 301/302/303/307, so a GET redirect is followed through the
#     guard (at most 3 hops); a redirect that is not followed is unreachable, never broken
# ------------------------------------------------------------
{
    fresh_home();
    my $res = run_tool({ FAKE_PAGE_REDIRECT => 'once' });
    ok(has_status($res, 'ok', 'none', libv3_requests => 1, refused => 0)
        && count_req($res, 'GET', qr{\Ahttps://open\.spotify\.com/\z}) == 1
        && count_req($res, 'GET', qr{\Ahttps://open\.spotify\.com/intl-de/\z}) == 1,
        '97.2 libv3 redirect a page 302 is followed once, the run is ok') or show($res);

    fresh_home();
    $res = run_tool({ FAKE_PAGE_REDIRECT => 'loop' });
    ok(has_status($res, 'unreachable', 'page_redirect', libv3_requests => 0)
        && count_req($res, 'GET', qr{\Ahttps://open\.spotify\.com/(?:loop[0-9]+)?\z}) == 4,
        '97.2 libv3 redirect an endless page redirect stops after 3 hops, unreachable page_redirect') or show($res);

    # 97.2-04 RR1-IN-3: trailing whitespace of a header value is not part of it (LMS trims it as well)
    fresh_home();
    $res = run_tool({ FAKE_PAGE_REDIRECT => 'once_ws' });
    ok(has_status($res, 'ok', 'none', libv3_requests => 1, refused => 0)
        && count_req($res, 'GET', qr{\Ahttps://open\.spotify\.com/intl-de/\z}) == 1,
        '97.2 libv3 redirect a Location with trailing spaces is followed without them, the run is ok') or show($res);

    # 97.2-04 RR1-WR-1: a hop the no-repeat guard refuses was never sent, so the redirect was not followed
    fresh_home();
    $res = run_tool({ FAKE_PAGE_REDIRECT => 'self' });
    ok(has_status($res, 'unreachable', 'page_redirect', libv3_requests => 0)
        && count_req($res, 'GET', qr{\Ahttps://open\.spotify\.com/\z}) == 1,
        '97.2 libv3 redirect a page that redirects to itself is unreachable page_redirect, one page GET') or show($res);

    fresh_home();
    $res = run_tool({ FAKE_BUNDLE_REDIRECT => 'self' });
    ok(has_status($res, 'unreachable', 'bundle_redirect', libv3_requests => 0)
        && count_req($res, 'GET', qr{\Ahttps://open\.spotifycdn\.com/.*web-player\.TEST\.js\z}) == 1,
        '97.2 libv3 redirect a bundle that redirects to itself is unreachable bundle_redirect, never broken') or show($res);

    fresh_home();
    $res = run_tool({ FAKE_PF_CODE => 307 });
    ok(has_status($res, 'unreachable', 'http_3xx', http => 307, libv3_requests => 1) && scalar(pf_posts($res)) == 1,
        '97.2 libv3 redirect a POST 307 is not followed, one POST, unreachable http_3xx') or show($res);

    fresh_home();
    $res = run_tool({ FAKE_LOGIN5_CODE => 302 });
    ok(has_status($res, 'unreachable', 'login5_redirect', libv3_requests => 0) && count_req($res, 'POST', qr{login5}) == 1,
        '97.2 libv3 redirect a login5 302 is not followed, unreachable login5_redirect') or show($res);
}

# ------------------------------------------------------------
# 4. setup
# ------------------------------------------------------------
my @SETUP_RES;
{
    my $one = sub {
        my ($name, $prep, $env, $reason, %more) = @_;
        fresh_home();
        $prep->() if $prep;
        my $res = run_tool($env || {}, @{ delete($more{args}) || [] });
        push @SETUP_RES, $res;
        ok(has_status($res, 'setup', $reason, %more), "97.2 libv3 setup $name") or show($res);
        return $res;
    };
    $one->('no credentials file is no_credentials before any request', sub { unlink $CREDS_FILE }, {}, 'no_credentials', requests => 0);
    my $r = $one->('a credentials file readable by others is creds_mode', sub { chmod 0644, $CREDS_FILE }, {}, 'creds_mode', requests => 0);
    $one->('auth_type 2 is creds_invalid', sub { write_creds(data => { auth_type => 2 }) }, {}, 'creds_invalid', requests => 0);
    $one->('no curl on PATH is curl_missing', undef, { PATH => "$tmp/nobin" }, 'curl_missing', requests => 0);
    $one->('login5 HTTP 400 is login_failed', undef, { FAKE_LOGIN5_CODE => 400 }, 'login_failed', libv3_requests => 0);
    $one->('login5 LoginError INVALID_CREDENTIALS is login_failed', undef, { FAKE_LOGIN5_ERROR => 1 }, 'login_failed', libv3_requests => 0);
    $one->('--op home is unknown_op before any request', undef, {}, 'unknown_op', requests => 0, args => [ '--op', 'home' ]);
    $one->('auth_data that does not decode is mint_failed', sub { write_creds(data => { auth_data => '!!!!' }) }, {}, 'mint_failed', requests => 0);

    # temp trees: a copy of Plugins/SpotOn/API and the tool in the same layout, the copy edited
    my $tree = sub {
        my ($name, $from, $to) = @_;
        my $t = "$tmp/tree-$name";
        remove_tree($t);
        make_path("$t/Plugins/SpotOn/API", "$t/tools/libv3-check");
        opendir(my $d, "$project_dir/Plugins/SpotOn/API") or die $!;
        for my $f (grep { /\.pm\z/ } readdir $d) { copy("$project_dir/Plugins/SpotOn/API/$f", "$t/Plugins/SpotOn/API/$f") or die $! }
        closedir $d;
        copy($TOOL, "$t/tools/libv3-check/check.pl") or die $!;
        my $pm = "$t/Plugins/SpotOn/API/Pathfinder.pm";
        my $src = do { open(my $fh, '<', $pm) or die $!; local $/; <$fh> };
        my $n = ($src =~ s/\Q$from\E/$to/);
        die "tree $name: anchor not found" unless $n;
        open(my $fh, '>', $pm) or die $!;
        print $fh $src;
        close $fh;
        return "$t/tools/libv3-check/check.pl";
    };
    my $syn = $tree->('syntax', "sub libraryPlaylists {", "sub libraryPlaylists { my \$x = ;");
    $one->('a Pathfinder.pm with a syntax error is probe_die', undef, { TOOL => $syn }, 'probe_die', requests => 0);
    my $rt = $tree->('runtime', q{$params = {} unless ref($params) eq 'HASH';}, q{die "t88 runtime die\n";});
    $one->('a libraryPlaylists that dies at run time is probe_die', undef, { TOOL => $rt }, 'probe_die');
    my $bb = $tree->('body', 'my $body = eval { to_json({', 'my $body = eval { die "t88 body die\n"; to_json({');
    $one->('a body build that dies inside the plugin eval guard is internal_error', undef, { TOOL => $bb }, 'internal_error', libv3_requests => 0);
    # 97.2-04 A3-CR-1: a die at the start of _scrape is swallowed by the plugin and reported as hash_broken;
    # without a 2xx page answer that is the check's own tree, never broken
    my $sd = $tree->('scrape', q{my $headers = { 'User-Agent' => PF_USER_AGENT };},
        q{die "t88 scrape die\n"; my $headers = { 'User-Agent' => PF_USER_AGENT };});
    $one->('a _scrape that dies at its start is setup no_request, never broken', undef, { TOOL => $sd }, 'no_request', libv3_requests => 0);
    # 97.2-04 A3-IN-2: a Perl warning of the plugin code (its text can carry ids) is counted, never printed
    my $wn = $tree->('warn', q{$params = {} unless ref($params) eq 'HASH';},
        qq{warn "t88 warn $USERNAME\\n"; \$params = {} unless ref(\$params) eq 'HASH';});
    fresh_home();
    my $wres = run_tool({ TOOL => $wn });
    ok(has_status($wres, 'ok', 'none', warnings => 1) && index($wres->{err} . $wres->{out}, 't88 warn') < 0,
        '97.2 libv3 setup a Perl warning of the plugin code is counted as warnings=1 and its text is not printed') or show($wres);
    is(leftover_tmp(), 0, '97.2 libv3 setup no spoton-libv3-check-* temp dir left after the ok and probe_die runs');
    ok(!grep({ my $s = field($_, 'status') // ''; $s eq 'ok' || $s eq 'broken' } @SETUP_RES),
        '97.2 libv3 setup none of the setup cases is ever ok or broken');
}

# ------------------------------------------------------------
# 5. known-bad (producer side of the live failing check)
# ------------------------------------------------------------
{
    fresh_home();
    my $res = run_tool({}, '--known-bad');
    my @p = pf_posts($res);
    is(@p ? encode_json(pf_body($p[0])->{variables}{features}) : '', '["LIKED_SONGS","YOUR_EPISODES_V2","PRODUCER"]',
        '97.2 libv3 known-bad pushes PRODUCER onto variables.features of the one POST');

    fresh_home();
    $res = run_tool({ FAKE_PF_BAD_FEATURE_400 => 1 }, '--known-bad');
    ok($res->{exit} == 1 && has_status($res, 'broken', 'http_400', http => 400, mode => 'known-bad'),
        '97.2 libv3 known-bad against a 400 for a third feature exits 1 with broken http_400 mode=known-bad') or show($res);
    ok(!-e "$STATE_DIR/state.json" && !-e "$STATE_DIR/check.log" && !@{ $res->{notify} },
        '97.2 libv3 known-bad writes no state.json, no check.log line and sends no notification');

    fresh_home();
    $res = run_tool({}, '--known-bad=FOO');
    @p = pf_posts($res);
    is(@p ? encode_json(pf_body($p[0])->{variables}{features}) : '', '["LIKED_SONGS","YOUR_EPISODES_V2","FOO"]',
        '97.2 libv3 known-bad --known-bad=FOO pushes FOO');

    fresh_home();
    $res = run_tool({ FAKE_PF_BAD_FEATURE_400 => 1 });
    ok(has_status($res, 'ok', 'none', mode => 'normal'),
        '97.2 libv3 known-bad the fake answers the normal request 200 (control of the switch)') or show($res);
}

# ------------------------------------------------------------
# 6. exit codes
# ------------------------------------------------------------
{
    my @cases = (
        ['ok exits 0',          {},                         sub {}, 0],
        ['broken exits 1',      { FAKE_PF_CODE => 400 },    sub {}, 1],
        ['ratelimited exits 2', { FAKE_PF_CODE => 429 },    sub {}, 2],
        ['unreachable exits 2', { FAKE_PF_CODE => 503 },    sub {}, 2],
        ['setup exits 3',       {},                         sub { unlink $CREDS_FILE }, 3],
    );
    my @timer;
    for my $c (@cases) {
        my ($name, $env, $prep, $want) = @$c;
        fresh_home(); $prep->();
        my $res = run_tool($env, '--verdict-exit');
        is($res->{exit}, $want, "97.2 libv3 exit --verdict-exit $name");
        fresh_home(); $prep->();
        push @timer, run_tool($env)->{exit};
    }
    is(join(',', @timer), '0,0,0,0,0', '97.2 libv3 exit without --verdict-exit every handled status exits 0');
    my $res = run_tool({}, '--no-such-option');
    ok($res->{exit} == 3 && $res->{out} eq '' && $res->{err} =~ /usage/, '97.2 libv3 exit an unknown option is a usage error, exit 3');
}

# ------------------------------------------------------------
# 7. state machine and notification (D-10, D-15)
# ------------------------------------------------------------
sub state_json {
    open(my $fh, '<', "$STATE_DIR/state.json") or return {};
    local $/;
    return eval { decode_json(<$fh>) } || {};
}
my @NOTIFY_ALL;
sub srun { my $res = run_tool(@_); push @NOTIFY_ALL, @{ $res->{notify} }; return $res }
{
    fresh_home();
    my $res = srun({});
    my $s = state_json();
    ok(!@{ $res->{notify} } && ($s->{health} // '') eq 'ok' && ($s->{notified} // '') eq 'ok',
        '97.2 libv3 state first run ok: no notification, health ok, notified ok');

    fresh_home();
    $res = srun({ FAKE_PF_CODE => 400 });
    $s = state_json();
    ok(@{ $res->{notify} } == 1 && grep({ $_ eq '--urgency=critical' } @{ $res->{notify}[0] })
        && ($s->{health} // '') eq 'broken' && ($s->{notified} // '') eq 'broken',
        '97.2 libv3 state first run broken: one critical notification, notified broken');
    my $since = $s->{since};
    $res = srun({ FAKE_PF_CODE => 400 });
    ok(!@{ $res->{notify} } && (state_json()->{since} // '') eq ($since // 'x'),
        '97.2 libv3 state second broken: no notification, since unchanged');

    my %between = (ratelimited => { FAKE_PF_CODE => 429 }, unreachable => { FAKE_PF_CODE => 503 });
    my $quiet = 1;
    for my $k (sort keys %between) {
        $res = srun($between{$k});
        my $st = state_json();
        $quiet &&= !@{ $res->{notify} } && ($st->{health} // '') eq 'broken' && ($st->{notified} // '') eq 'broken' && ($st->{last_verdict} // '') eq $k;
    }
    chmod 0644, $CREDS_FILE;
    $res = srun({});
    chmod 0600, $CREDS_FILE;
    my $st = state_json();
    $quiet &&= !@{ $res->{notify} } && ($st->{health} // '') eq 'broken' && ($st->{notified} // '') eq 'broken' && ($st->{last_verdict} // '') eq 'setup';
    ok($quiet, '97.2 libv3 state ratelimited, unreachable and setup leave health and notified alone, update last_verdict');

    $res = srun({});
    $s = state_json();
    ok(@{ $res->{notify} } == 1 && ($res->{notify}[0][-2] // '') eq 'SpotOn: libraryV3 wieder ok'
        && ($s->{health} // '') eq 'ok' && ($s->{notified} // '') eq 'ok',
        '97.2 libv3 state ok after broken: one recovery notification, notified ok');
    my @log = read_lines("$STATE_DIR/check.log");
    is(scalar @log, 6, '97.2 libv3 state every normal run appends exactly one check.log line');

    fresh_home();
    unlink $CREDS_FILE;
    srun({});
    write_creds();
    my $pre = state_json();
    $res = srun({});
    $s = state_json();
    ok(-e "$STATE_DIR/state.json" && !defined $pre->{notified} && !defined $pre->{health}
        && !@{ $res->{notify} } && ($s->{notified} // '') eq 'ok',
        '97.2 libv3 state a setup run first, then ok: no notification, notified ok');

    fresh_home();
    srun({ FAKE_PF_CODE => 503 });
    $res = srun({ FAKE_PF_CODE => 400 });
    ok(@{ $res->{notify} } == 1 && (state_json()->{notified} // '') eq 'broken',
        '97.2 libv3 state an unreachable run first, then broken: one notification');

    fresh_home();
    srun({});
    $res = srun({ FAKE_PF_CODE => 400, FAKE_NOTIFY_RC => 1 });
    my $s1 = state_json();
    my $res2 = srun({ FAKE_PF_CODE => 400 });
    ok(@{ $res->{notify} } == 1 && ($s1->{notified} // '') eq 'ok' && ($s1->{health} // '') eq 'broken'
        && @{ $res2->{notify} } == 1 && (state_json()->{notified} // '') eq 'broken',
        '97.2 libv3 state a failed notify-send keeps notified, the next run notifies again');

    # 97.2-04 A3-WR-3: no repeat notification through an overlapping run, an unparsable state.json or a
    # state that cannot be written
    fresh_home();
    make_path($STATE_DIR);
    {
        open(my $lk, '>>', "$STATE_DIR/check.lock") or die $!;
        flock($lk, LOCK_EX | LOCK_NB) or die "t88 could not take the lock";
        $res = srun({ FAKE_PF_CODE => 400 });
        close $lk;
    }
    ok(has_status($res, 'setup', 'locked', requests => 0) && !@{ $res->{notify} }
        && !-e "$STATE_DIR/state.json" && !-e "$STATE_DIR/check.log",
        '97.2 libv3 state a run while another holds the lock is setup locked, sends nothing, writes nothing') or show($res);

    fresh_home();
    make_path($STATE_DIR);
    { open(my $fh, '>', "$STATE_DIR/state.json") or die $!; print $fh "{not json"; close $fh; }
    $res = srun({ FAKE_PF_CODE => 400 });
    my $kept = do { open(my $fh, '<', "$STATE_DIR/state.json") or die $!; local $/; <$fh> };
    ok(has_status($res, 'setup', 'state_invalid', requests => 0) && !@{ $res->{notify} } && $kept eq '{not json',
        '97.2 libv3 state an unparsable state.json is setup state_invalid, no request, no notification, file kept') or show($res);

    # 97.2-04 RR1-IN-2: a state dir that cannot be created is setup state_dir, not a die without a line
    fresh_home();
    make_path("$home/.local");
    { open(my $fh, '>', "$home/.local/state") or die $!; close $fh; }
    $res = srun({ FAKE_PF_CODE => 400 });
    ok($res->{exit} == 0 && has_status($res, 'setup', 'state_dir', requests => 0) && !@{ $res->{notify} },
        '97.2 libv3 state a state dir that cannot be created is setup state_dir, exit 0, no request') or show($res);
    unlink "$home/.local/state";

    # 97.2-04 RR2-IN-1: the state dir vanishes mid-run and cannot be recreated; nothing is opened outside it
    {
        my $spy = "$tmp/spy";
        make_path($spy);
        open(my $fh, '>', "$spy/SysopenSpy.pm") or die $!;
        print $fh 'package SysopenSpy; BEGIN { *CORE::GLOBAL::sysopen = sub { '
            . 'if (open(my $l, ">>", $ENV{SYSOPEN_SPY_LOG})) { print $l "$_[1]\n"; close $l } '
            . 'return @_ > 3 ? CORE::sysopen($_[0], $_[1], $_[2], $_[3]) : CORE::sysopen($_[0], $_[1], $_[2]) } } 1;' . "\n";
        close $fh;
        fresh_home();
        unlink "$tmp/spy.log";
        my $v = srun({ FAKE_PF_CODE => 400, FAKE_STATE_VANISH => $STATE_DIR, SYSOPEN_SPY_LOG => "$tmp/spy.log",
            PERL5OPT => join(' ', grep { defined && length } $ENV{PERL5OPT}, "-I$spy -MSysopenSpy") });
        my @opened = read_lines("$tmp/spy.log");
        my @outside = grep { index($_, "$tmp/") != 0 } @opened;
        ok(@opened && !@outside && -f $STATE_DIR && $v->{out} =~ /^\S+ status=broken reason=http_400 .* warnings=0 mode=normal$/m
            && $v->{out} =~ /^\S+ state_write_failed$/m && !@{ $v->{notify} },
            '97.2 libv3 state a state dir gone mid-run is state_write_failed, nothing opened outside it, no notification')
            or diag("outside: @outside") or show($v);
        unlink $STATE_DIR;
    }

    fresh_home();
    srun({});
    mkdir "$STATE_DIR/state.json.tmp" or die $!;   # the temp name of the state write, blocked
    my $w1 = srun({ FAKE_PF_CODE => 400 });
    my $w2 = srun({ FAKE_PF_CODE => 400 });
    rmdir "$STATE_DIR/state.json.tmp" or die $!;
    my $w3 = srun({ FAKE_PF_CODE => 400 });
    ok(!@{ $w1->{notify} } && !@{ $w2->{notify} } && $w1->{out} =~ /^\S+ state_write_failed$/m
        && @{ $w3->{notify} } == 1 && (state_json()->{notified} // '') eq 'broken',
        '97.2 libv3 state a state that cannot be written sends no notification and says state_write_failed; once writable, one') or show($w1);

    my @bad = grep {
        my @a = @$_;
        my $app = grep { $_ eq '--app-name=SpotOn libraryV3-Check' } @a;
        my @pos = grep { !/\A-/ } @a[1 .. $#a];
        !($app == 1 && @pos == 2 && $a[0] eq 'notify-send')
    } @NOTIFY_ALL;
    ok(@NOTIFY_ALL >= 4 && !@bad,
        '97.2 libv3 state every notify-send call has --app-name as one element and exactly summary and body');
    my ($broken) = grep { grep { $_ eq '--urgency=critical' } @$_ } @NOTIFY_ALL;
    ok($broken && $broken->[-2] eq 'SpotOn: libraryV3 kaputt'
        && $broken->[-1] eq 'Grund: http_400, HTTP 400. Details: journalctl --user -t spoton-libv3-check -n 20',
        '97.2 libv3 state the broken notification names reason and code');
    {
        local $ENV{FAKE_NOTIFY_LOG} = "$tmp/notify-self.log";
        my $three = system("$bin/notify-send", '--app-name=SpotOn', 'libraryV3-Check', 'summary', 'body');
        my $none  = system("$bin/notify-send", '--urgency=critical');
        my $good  = system("$bin/notify-send", '--app-name=SpotOn libraryV3-Check', 'summary', 'body');
        ok($three != 0 && $none != 0 && $good == 0,
            '97.2 libv3 state the fake notify-send rejects three positionals and none like libnotify');
    }
    my @l = leaks(join("\n", map { join(' ', @$_) } @NOTIFY_ALL));
    is(scalar @l, 0, '97.2 libv3 state notify-send argv carries no secret');
}

# ------------------------------------------------------------
# 8. T-97.2-04 across every run: no secret in any output or argv
# ------------------------------------------------------------
{
    my @l = leaks(join("\n", @ALL_OUT, map { join(' ', @{ $_->{argv} }) } @ALL_REQ));
    is(scalar @l, 0, '97.2 libv3 setup no fake secret in any stdout, stderr or curl argv of any run');
}

# ------------------------------------------------------------
# 9. units (97.2-04 A3-WR-1): the user manager has no network-online.target, so an ordering on it is a
#    no-op; the service waits for the network itself, bounded and with a failure that never stops the run
# ------------------------------------------------------------
{
    my $svc = "$project_dir/tools/libv3-check/spoton-libv3-check.service";
    my @l = map { s/\s+\z//r } read_lines($svc);
    ok(@l && !grep({ /network-online\.target/ } @l),
        '97.2 libv3 unit the user service names no network-online.target');
    my @pre = grep { /\AExecStartPre=/ } @l;
    ok(@pre == 1 && $pre[0] =~ m{\AExecStartPre=-/usr/bin/nm-online -q -t ([0-9]+)\z} && $1 >= 10 && $1 <= 120,
        '97.2 libv3 unit the service waits for the network with a bounded, failure-tolerant nm-online before the check');
    ok(!grep({ /\A(?:Restart|OnFailure)=/ } @l),
        '97.2 libv3 unit the service has no Restart= and no OnFailure= (a 429 is never retried)');
}

done_testing();
