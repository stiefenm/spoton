#!/usr/bin/perl
#
# tools/uat/large-add-measure.pl -- measure a large playlist add or play over LMS JSON-RPC
# (phase 96 PLAY-01, D-08, D-13). Rig tooling, never in the release zip.
#
# USAGE
#   large-add-measure.pl resolve --lms-url <u> --player <mac> --path-name <n>... --name <playlist> --count <n>
#                                [--source spoton|saved] [--deny-host <host>...]
#   large-add-measure.pl run     --lms-url <u> --player <mac> --case <label> --op add|play
#                                --source spoton|saved --name <playlist> --count <n> [--path-name <n>...]
#                                --expect <n> --out <dir> [--interval-ms 250] [--tail-s 10]
#                                [--baseline-s 3] [--max-s 600] [--note k=v...] [--deny-host <host>...]
#   large-add-measure.pl analyze <dir>
#   large-add-measure.pl order-check <label>...     (offline, no request of any kind)
#
# WHAT IT MEASURES (one run = one case)
#   A poller child asks serverstatus, `playlist tracks ?` and (op play) `status` at a fixed cadence
#   (default 250 ms) from before the command until all expected titles are in, first audio is seen
#   (play) and a tail has passed, or --max-s is reached. A second child sends the command. Every
#   request is one sample line: t_send, t_recv, kind (ss|tracks|status), ok, v1, v2 (samples.tsv).
#   analyze turns the run directory into exactly one RESULT line.
#
# WINDOW AND FIGURES (all durations are integer ms, rounded half up: int(x * 1000 + 0.5), measured
# from the command's t_send; times are Time::HiRes seconds)
#   longest_wait_ms     longest wait (t_recv - t_send) over EVERY poll leg (serverstatus, tracks, status)
#                       among samples sent at or after the command's t_send (the command window);
#                       longest_wait_at_ms is that sample's t_send offset from the command and
#                       longest_wait_leg its leg (ss|tracks|status); equal waits report the earliest.
#                       longest_wait_ss_ms is the serverstatus-only longest wait (what longest_wait_ms
#                       was before plan 96-10, F-01). INCOMPLETE: none for all of them.
#   total_ms            offset of t_recv of the first tracks sample whose count is >= --expect
#                       (expect - 1 is not complete); never reached: none and INCOMPLETE count_short
#   first_audio_ms      op play: offset of t_recv of the first status sample with mode play and no
#                       waitingToPlay ("player started", not an acoustic proof; it includes the
#                       squeezelite start buffer, the same bias in every case); op add: na
#   cadence_p50_ms      median gap between consecutive serverstatus t_send; one sample: none
#   Resolution: header.txt states resolution_ms equal to the cadence. Every duration is an upper
#   bound: the event happened after the previous sample was sent and before t_recv, so the error is
#   at most one cadence plus the reply time. An INCOMPLETE run never reports a duration.
#
# BEFORE ANY COMMAND the tool resolves the playlist by NAME and COUNT: spoton walks the menus by
# --path-name (names, in order) down to the playlists level, takes the one child whose name equals
# --name and reads that node's count; saved asks `playlists 0 999 search:<name>` (exactly one exact
# name) and `playlists tracks ... playlist_id:<id>` for the count. The count must equal --count.
# Right before the command it reads the resolved id again (run sends the command only after the
# poller has run for --baseline-s): the id must still carry that name and count, else
# SETUP_ERROR (stale_id: an LMS restart renumbers menu ids; count_mismatch). Nothing is sent that
# adds, plays or loads before that. --deny-host refuses an --lms-url whose host (text, or an IPv4
# address it resolves to) matches, exit 2, before any request.
#
# OUTPUT (one line per fact)
#   RESOLVED item_id=<id> name=<name> count=<n>
#   SETUP_ERROR reason=<name_not_found|ambiguous|count_mismatch|unanswered|stale_id|queue_not_empty>
#   CLEANUP=ok|failed        stop, playlist clear and a read-back of 0 titles after the run
#   ORDER_CHECK=PASS cells=<n> | ORDER_CHECK=FAIL cell=<label> reason=not_warm after=<label|none>
#   RESULT case=<c> op=<op> source=<s> verdict=<MEASURED|INCOMPLETE>
#          reason=<none|count_short|no_first_audio|no_samples|cmd_unanswered> expect=<n>
#          final_count=<n|NA> longest_wait_ms=<n|none> longest_wait_at_ms=<n|none> total_ms=<n|none>
#          first_audio_ms=<n|none|na> samples_ss=<n> cadence_p50_ms=<n|none> cmd_answer_ms=<n|none>
#          longest_wait_leg=<ss|tracks|status|none> longest_wait_ss_ms=<n|none>
#
# EXIT  0 MEASURED | 1 INCOMPLETE | 2 usage error or LMS unreachable | 3 SETUP_ERROR
#       order-check: 0 PASS | 1 FAIL | 2 malformed or missing label
#
# Core modules only (JSON::PP, HTTP::Tiny, Time::HiRes, Getopt::Long, Digest::SHA). Output carries
# only menu names, counts, timings, the LMS version and the values of persistPlaylists and
# maxPlaylistLength; it prints no account identity or credential.

use strict;
use warnings;
use JSON::PP;
use HTTP::Tiny;
use Getopt::Long qw(GetOptionsFromArray);
use Time::HiRes qw(time sleep);
use Digest::SHA qw(sha256_hex);
use Encode ();
use POSIX ();
use Socket qw(inet_ntoa);
use File::Path qw(make_path);

binmode(STDOUT, q(:encoding(UTF-8)));

sub usage_exit {
    print STDERR "usage: large-add-measure.pl resolve|run|analyze ...\n"
        . "  resolve --lms-url U --player MAC --path-name N... --name N --count C [--source spoton|saved]\n"
        . "  run --lms-url U --player MAC --case L --op add|play --source spoton|saved --name N --count C\n"
        . "      [--path-name N...] --expect E --out DIR [--interval-ms 250] [--tail-s 10] [--baseline-s 3]\n"
        . "      [--max-s 600] [--note k=v...] [--deny-host H...]   (resolve and run)\n"
        . "  analyze DIR      (see header)\n"
        . "  order-check LABEL...   LABEL = L<n>-<cold|warm>-<spoton|saved>-<add|play>-p<0|1>[-r<k>]\n";
    exit 2;
}

# ---------------------------------------------------------------------------
# numbers and files
# ---------------------------------------------------------------------------

# Integer ms, rounded half up, on a non-negative duration in seconds.
sub ms {
    my ($x) = @_;
    $x = 0 if $x < 0;
    return int($x * 1000 + 0.5);
}

sub fmt_t { return sprintf('%.7f', $_[0]); }

sub is_num { return defined $_[0] && $_[0] =~ /^-?\d+(?:\.\d+)?$/; }

sub read_lines {
    my ($path) = @_;
    open my $fh, '<', $path or return ();
    my @l = <$fh>;
    close $fh;
    chomp @l;
    return @l;
}

sub read_kv {
    my ($path) = @_;
    my %h;
    for my $l (read_lines($path)) {
        $h{$1} = $2 if $l =~ /^([A-Za-z0-9_.]+)=(.*)$/;
    }
    return %h;
}

# ---------------------------------------------------------------------------
# analyze: a run directory in, one RESULT line out
# ---------------------------------------------------------------------------

# Returns a hash: the figures plus verdict/reason. Used by `analyze` and by the run loop (done check).
sub analyze_core {
    my ($dir) = @_;
    my %h = read_kv("$dir/header.txt");
    my $op     = $h{op}     // 'add';
    my $expect = $h{expect};

    my @rows;
    my $idx = 0;
    my @sl = read_lines("$dir/samples.tsv");
    shift @sl if @sl && $sl[0] =~ /^t_send\t/;
    for my $l (@sl) {
        my @f = split /\t/, $l, -1;
        next unless @f >= 6 && is_num($f[0]) && is_num($f[1]);
        push @rows, { ts => $f[0] + 0, tr => $f[1] + 0, kind => $f[2], ok => ($f[3] eq '1' ? 1 : 0), v1 => $f[4], v2 => $f[5], idx => $idx++ };
    }
    @rows = sort { $a->{ts} <=> $b->{ts} || $a->{idx} <=> $b->{idx} } @rows;

    my (%cmd);
    my @cl = read_lines("$dir/cmd.tsv");
    shift @cl if @cl && $cl[0] =~ /^t_send\t/;
    if (@cl) {
        my @f = split /\t/, $cl[0], -1;
        if (is_num($f[0])) {
            $cmd{ts} = $f[0] + 0;
            $cmd{tr} = is_num($f[1]) ? $f[1] + 0 : undef;
            $cmd{ok} = (defined $f[2] && $f[2] eq '1') ? 1 : 0;
        }
    }

    my @ss = grep { $_->{kind} eq 'ss' } @rows;
    my $r = {
        case => $h{case} // 'unknown', op => $op, source => $h{source} // 'unknown',
        expect => $expect, samples_ss => scalar(@ss),
        final_count => 'NA', longest_wait_ms => 'none', longest_wait_at_ms => 'none',
        longest_wait_leg => 'none', longest_wait_ss_ms => 'none',
        total_ms => 'none', first_audio_ms => ($op eq 'play' ? 'none' : 'na'),
        cadence_p50_ms => 'none', cmd_answer_ms => 'none', t_cmd => $cmd{ts},
        cmd_ok => (($cmd{ok} && defined $cmd{tr}) ? 1 : 0),
    };
    $r->{case} =~ s/\s+/_/g;

    # cadence: median gap between consecutive serverstatus t_send (nearest rank, lower middle)
    if (@ss >= 2) {
        my @gaps = sort { $a <=> $b } map { $ss[$_]{ts} - $ss[$_ - 1]{ts} } 1 .. $#ss;
        $r->{cadence_p50_ms} = ms($gaps[ int((@gaps + 1) / 2) - 1 ]);
    }

    # final_count: the last tracks sample; a reply without a count is NA, never 0
    for my $x (reverse @rows) {
        next unless $x->{kind} eq 'tracks';
        $r->{final_count} = ($x->{ok} && $x->{v1} =~ /^\d+$/) ? $x->{v1} + 0 : 'NA';
        last;
    }

    my ($longest, $at, $leg, $ss_longest, $total, $audio);
    if (defined $cmd{ts}) {
        for my $x (@rows) {
            next if $x->{ts} < $cmd{ts};
            # F-01: the longest wait over EVERY poll leg (ss, tracks, status) sent at or after the command;
            # rows are in t_send order and only a strictly longer wait replaces it, so a tie keeps the earliest.
            if ($x->{kind} =~ /^(?:ss|tracks|status)$/) {
                my $w = ms($x->{tr} - $x->{ts});
                if (!defined $longest || $w > $longest) { ($longest, $at, $leg) = ($w, ms($x->{ts} - $cmd{ts}), $x->{kind}); }
                if ($x->{kind} eq 'ss' && (!defined $ss_longest || $w > $ss_longest)) { $ss_longest = $w; }
            }
            if ($x->{kind} eq 'tracks' && !defined $total) {
                $total = ms($x->{tr} - $cmd{ts}) if $x->{ok} && $x->{v1} =~ /^\d+$/ && defined $expect && $x->{v1} >= $expect;
            }
            elsif ($x->{kind} eq 'status' && !defined $audio && $op eq 'play') {
                $audio = ms($x->{tr} - $cmd{ts}) if $x->{ok} && $x->{v1} eq 'play' && $x->{v2} eq '0';
            }
        }
        $r->{cmd_answer_ms} = ms($cmd{tr} - $cmd{ts}) if $cmd{ok} && defined $cmd{tr};
    }
    $r->{reached_total} = defined $total ? 1 : 0;
    $r->{reached_audio} = defined $audio ? 1 : 0;

    if (!@ss) {
        @$r{qw(verdict reason)} = ('INCOMPLETE', 'no_samples');
    }
    elsif (!defined $cmd{ts} || !$cmd{ok} || !defined $cmd{tr}) {
        @$r{qw(verdict reason)} = ('INCOMPLETE', 'cmd_unanswered');
    }
    elsif (!defined $total) {
        @$r{qw(verdict reason)} = ('INCOMPLETE', 'count_short');
    }
    elsif ($op eq 'play' && !defined $audio) {
        @$r{qw(verdict reason)} = ('INCOMPLETE', 'no_first_audio');
    }
    else {
        @$r{qw(verdict reason)} = ('MEASURED', 'none');
        @$r{qw(longest_wait_ms longest_wait_at_ms total_ms)} = ($longest, $at, $total);
        @$r{qw(longest_wait_leg longest_wait_ss_ms)} = ($leg // 'none', $ss_longest // 'none');
        $r->{first_audio_ms} = $audio if $op eq 'play';
        return $r;
    }
    # INCOMPLETE: no duration of the run is reported (cadence is a property of the poller, not a figure)
    $r->{cmd_answer_ms} = 'none';
    return $r;
}

sub result_line {
    my ($r) = @_;
    return sprintf(
        'RESULT case=%s op=%s source=%s verdict=%s reason=%s expect=%s final_count=%s longest_wait_ms=%s '
        . 'longest_wait_at_ms=%s total_ms=%s first_audio_ms=%s samples_ss=%s cadence_p50_ms=%s cmd_answer_ms=%s '
        . 'longest_wait_leg=%s longest_wait_ss_ms=%s',
        @$r{qw(case op source verdict reason)}, $r->{expect} // 'NA', @$r{qw(final_count longest_wait_ms
        longest_wait_at_ms total_ms first_audio_ms samples_ss cadence_p50_ms cmd_answer_ms
        longest_wait_leg longest_wait_ss_ms)});
}

sub cmd_analyze {
    my (@args) = @_;
    usage_exit() unless @args == 1 && -d $args[0];
    my %h = read_kv("$args[0]/header.txt");
    usage_exit() unless defined $h{expect} && $h{expect} =~ /^\d+$/;
    my $r = analyze_core($args[0]);
    print result_line($r) . "\n";
    exit($r->{verdict} eq 'MEASURED' ? 0 : 1);
}

# ---------------------------------------------------------------------------
# JSON-RPC
# ---------------------------------------------------------------------------

# One JSON-RPC call; returns ($t_send, $t_recv, $result_hashref_or_undef, $connect_refused).
# A reply without a `result` hash is no receipt (HTTP 200 does not mean the command ran).
sub rpc {
    my ($http, $url, $player, $cmd) = @_;
    my $body = encode_json({ id => 1, method => 'slim.request', params => [ $player, $cmd ] });
    my $t0 = time();
    my $res = $http->post($url, { headers => { 'Content-Type' => 'application/json' }, content => $body });
    my $t1 = time();
    my $refused = (!$res->{success} && ($res->{content} // '') =~ /Could not connect|Connection refused/i) ? 1 : 0;
    my $result;
    if ($res->{success}) {
        my $d = eval { decode_json($res->{content} // '') };
        $result = $d->{result} if ref $d eq 'HASH' && ref $d->{result} eq 'HASH';
    }
    return ($t0, $t1, $result, $refused);
}

sub new_http { my ($t) = @_; return HTTP::Tiny->new(timeout => $t, keep_alive => 0); }

# ---------------------------------------------------------------------------
# run
# ---------------------------------------------------------------------------

my %o;

sub parse_common {
    my (@args) = @_;
    %o = (lms_url => 'http://127.0.0.1:9000/jsonrpc.js', interval_ms => 250, tail_s => 10, baseline_s => 3, max_s => 600, menu_timeout => 300);
    my (@path, @notes, @deny);
    GetOptionsFromArray(
        \@args,
        'lms-url=s'      => \$o{lms_url},
        'player=s'       => \$o{player},
        'case=s'         => \$o{case},
        'op=s'           => \$o{op},
        'source=s'       => \$o{source},
        'name=s'         => \$o{name},
        'count=i'        => \$o{count},
        'path-name=s'    => \@path,
        'expect=i'       => \$o{expect},
        'out=s'          => \$o{out},
        'interval-ms=i'  => \$o{interval_ms},
        'tail-s=f'       => \$o{tail_s},
        'baseline-s=f'   => \$o{baseline_s},
        'max-s=f'        => \$o{max_s},
        'menu-timeout=i' => \$o{menu_timeout},
        'note=s'         => \@notes,
        'deny-host=s'    => \@deny,
    ) or usage_exit();
    usage_exit() if @args;
    $o{name} = Encode::decode('UTF-8', $o{name}) if defined $o{name};
    $o{path_names} = [ map { Encode::decode('UTF-8', $_) } @path ];
    $o{notes}      = \@notes;
    $o{deny}       = \@deny;
    $o{source}   //= 'spoton';
    usage_exit() unless $o{source} =~ /^(?:spoton|saved)$/;
    usage_exit() unless defined $o{player} && length $o{player} && defined $o{name} && length $o{name} && defined $o{count} && $o{count} >= 0;
    usage_exit() if $o{menu_timeout} < 1 || $o{menu_timeout} > 900;
    check_deny_host();
    return;
}

sub setup_error {
    my ($reason) = @_;
    print "SETUP_ERROR reason=$reason\n";
    exit 3;
}

sub host_of {
    my ($url) = @_;
    return undef unless $url =~ m{^[A-Za-z][A-Za-z0-9+.-]*://(?:[^/@]*@)?(\[[^\]]+\]|[^/:]+)};
    my $h = $1;
    $h =~ s/^\[|\]$//g;
    return lc $h;
}

sub host_addrs {
    my ($h) = @_;
    my @a = gethostbyname($h);
    splice @a, 0, 4;
    return map { inet_ntoa($_) } @a;
}

# --deny-host: refuse an --lms-url that points at a denied host, before any request to it.
sub check_deny_host {
    return unless @{ $o{deny} };
    my $host = host_of($o{lms_url});
    if (!defined $host) {
        print STDERR "cannot read the host of --lms-url\n";
        exit 2;
    }
    my %mine = map { $_ => 1 } ($host, host_addrs($host));
    for my $d (@{ $o{deny} }) {
        my $dh = lc $d;
        for my $x ($dh, host_addrs($dh)) {
            if ($mine{$x}) {
                print STDERR "host denied: --lms-url host $host matches --deny-host $d (refused before any request)\n";
                exit 2;
            }
        }
    }
}

# One level of the SpotOn menu: arrayref of the children (all pages), or undef when LMS did not answer.
sub list_level {
    my ($http, $id) = @_;
    my (@all, $offset, $total);
    $offset = 0;
    while (1) {
        my @cmd = ('spoton', 'items', $offset, 200);
        push @cmd, "item_id:$id" unless $id eq 'top';
        push @cmd, 'want_url:1';
        my (undef, undef, $res) = rpc($http, $o{lms_url}, $o{player}, \@cmd);
        return undef unless $res;
        my $items = ref $res->{item_loop} eq 'ARRAY' ? $res->{item_loop} : ref $res->{loop_loop} eq 'ARRAY' ? $res->{loop_loop} : [];
        push @all, grep { ref $_ eq 'HASH' && defined $_->{id} } @$items;
        $total = defined $res->{count} ? $res->{count} : scalar @all;
        $offset += scalar @$items;
        last if !@$items || $offset >= $total;
    }
    return \@all;
}

# The count LMS reports for one menu node (the same reading as menu-walk.pl MENU count=), or undef.
sub node_count {
    my ($http, $id) = @_;
    my (undef, undef, $res) = rpc($http, $o{lms_url}, $o{player}, [ 'spoton', 'items', 0, 1, "item_id:$id", 'want_url:1' ]);
    return undef unless $res;
    my $items = ref $res->{item_loop} eq 'ARRAY' ? $res->{item_loop} : ref $res->{loop_loop} eq 'ARRAY' ? $res->{loop_loop} : [];
    return defined $res->{count} ? $res->{count} : scalar @$items;
}

# Saved LMS playlists whose name contains the term (LMS search is a substring match).
sub saved_search {
    my ($http) = @_;
    my (undef, undef, $res) = rpc($http, $o{lms_url}, '', [ 'playlists', 0, 999, "search:$o{name}" ]);
    return undef unless $res;
    return [ grep { ref $_ eq 'HASH' && defined $_->{id} } @{ ref $res->{playlists_loop} eq 'ARRAY' ? $res->{playlists_loop} : [] } ];
}

sub saved_count {
    my ($http, $id) = @_;
    my (undef, undef, $res) = rpc($http, $o{lms_url}, '', [ 'playlists', 'tracks', 0, 1, "playlist_id:$id" ]);
    return ($res && defined $res->{count}) ? $res->{count} : undef;
}

# Resolve the playlist by NAME and COUNT. Returns ($id, $name, $count, $parent_level); ends with
# SETUP_ERROR (exit 3) when the name is missing or ambiguous or the count is not the expected one.
sub resolve_target {
    my ($http) = @_;
    if ($o{source} eq 'saved') {
        my $hits = saved_search($http) // setup_error('unanswered');
        my @m = grep { ($_->{playlist} // '') eq $o{name} } @$hits;
        setup_error('name_not_found') unless @m;
        setup_error('ambiguous') if @m > 1;
        my $c = saved_count($http, $m[0]{id}) // setup_error('unanswered');
        setup_error('count_mismatch') unless $c == $o{count};
        return ($m[0]{id}, $o{name}, $c, undef);
    }
    my $level = 'top';
    for my $pn (@{ $o{path_names} }) {
        my $items = list_level($http, $level) // setup_error('unanswered');
        my @m = grep { ($_->{name} // '') eq $pn } @$items;
        setup_error('name_not_found') unless @m;
        setup_error('ambiguous') if @m > 1;
        $level = $m[0]{id};
    }
    my $items = list_level($http, $level) // setup_error('unanswered');
    my @m = grep { ($_->{name} // '') eq $o{name} } @$items;
    setup_error('name_not_found') unless @m;
    setup_error('ambiguous') if @m > 1;
    my $c = node_count($http, $m[0]{id}) // setup_error('unanswered');
    setup_error('count_mismatch') unless $c == $o{count};
    return ($m[0]{id}, $o{name}, $c, $level);
}

# The re-read right before the command: the id must still carry the name and the count.
sub reread_target {
    my ($http, $id, $parent) = @_;
    if ($o{source} eq 'saved') {
        my $hits = saved_search($http) // return 'unanswered';
        my ($m) = grep { $_->{id} eq $id } @$hits;
        return 'stale_id' unless $m && ($m->{playlist} // '') eq $o{name};
        my $c = saved_count($http, $id);
        return 'unanswered' unless defined $c;
        return $c == $o{count} ? undef : 'count_mismatch';
    }
    my $items = list_level($http, $parent) // return 'unanswered';
    my ($m) = grep { $_->{id} eq $id } @$items;
    return 'stale_id' unless $m && ($m->{name} // '') eq $o{name};
    my $c = node_count($http, $id);
    return 'unanswered' unless defined $c;
    return $c == $o{count} ? undef : 'count_mismatch';
}

sub cmd_resolve {
    my (@args) = @_;
    parse_common(@args);
    my $http = new_http($o{menu_timeout});
    my (undef, undef, $vres, $refused) = rpc($http, $o{lms_url}, '', [ 'version', '?' ]);
    if ($refused || !$vres) {
        print STDERR "LMS unreachable at $o{lms_url}\n";
        exit 2;
    }
    my ($id, $name, $count) = resolve_target($http);
    print "RESOLVED item_id=$id name=$name count=$count\n";
    exit 0;
}

sub sample_line {
    my ($t0, $t1, $kind, $ok, $v1, $v2) = @_;
    return join("\t", fmt_t($t0), fmt_t($t1), $kind, $ok ? 1 : 0, $v1 // '-', $v2 // '-') . "\n";
}

# The poller child: serverstatus, tracks and (play) status per tick, until the stop file exists.
sub poller_child {
    my ($path, $stopfile) = @_;
    $SIG{TERM} = sub { POSIX::_exit(0); };
    my $http = new_http(30);
    open my $fh, '>>', $path or POSIX::_exit(1);
    select((select($fh), $| = 1)[0]);
    my $interval = $o{interval_ms} / 1000;
    while (!-e $stopfile) {
        my $tick = time();
        my ($a, $b, $res) = rpc($http, $o{lms_url}, '', [ 'serverstatus', 0, 10 ]);
        my $conn = 'NA';
        if ($res && ref $res->{players_loop} eq 'ARRAY') {
            $conn = scalar grep { ref $_ eq 'HASH' && $_->{connected} } @{ $res->{players_loop} };
        }
        print $fh sample_line($a, $b, 'ss', $res ? 1 : 0, $conn, '-');
        ($a, $b, $res) = rpc($http, $o{lms_url}, $o{player}, [ 'playlist', 'tracks', '?' ]);
        my $n = ($res && defined $res->{_tracks} && $res->{_tracks} =~ /^\d+$/) ? $res->{_tracks} : undef;
        print $fh sample_line($a, $b, 'tracks', defined $n, defined $n ? $n : 'NA', '-');
        if ($o{op} eq 'play') {
            ($a, $b, $res) = rpc($http, $o{lms_url}, $o{player}, [ 'status', '-', 1 ]);
            my $mode = ($res && defined $res->{mode} && length $res->{mode}) ? $res->{mode} : undef;
            print $fh sample_line($a, $b, 'status', defined $mode, defined $mode ? $mode : 'NA', ($res && $res->{waitingToPlay}) ? 1 : 0);
        }
        my $left = $tick + $interval - time();
        sleep($left) if $left > 0;
    }
    POSIX::_exit(0);
}

sub write_cmd_file {
    my ($path, $ts, $tr, $ok, $cmdtext) = @_;
    open my $fh, '>', $path or return;
    print $fh "t_send\tt_recv\tok\tcmd\n";
    print $fh join("\t", fmt_t($ts), defined $tr ? fmt_t($tr) : '', $ok, $cmdtext) . "\n";
    close $fh;
}

# The command child: writes cmd.tsv with t_send before the request, completes it after the reply.
sub command_child {
    my ($path, $player, $cmd) = @_;
    my $http = new_http(900);
    my $text = encode_json($cmd);
    $text =~ s/\t/ /g;
    my $ts = time();
    write_cmd_file($path, $ts, undef, 'pending', $text);
    my (undef, $tr, $res) = rpc($http, $o{lms_url}, $player, $cmd);
    write_cmd_file($path, $ts, $tr, $res ? 1 : 0, $text);
    POSIX::_exit($res ? 0 : 1);
}

# stop, playlist clear, read-back of 0 titles. Returns 1 when the queue is empty, else 0.
sub clear_queue {
    my ($http) = @_;
    rpc($http, $o{lms_url}, $o{player}, ['stop']);
    rpc($http, $o{lms_url}, $o{player}, [ 'playlist', 'clear' ]);
    for my $try (1 .. 3) {
        my (undef, undef, $res) = rpc($http, $o{lms_url}, $o{player}, [ 'playlist', 'tracks', '?' ]);
        return 1 if $res && defined $res->{_tracks} && $res->{_tracks} =~ /^\d+$/ && $res->{_tracks} == 0;
        sleep(0.5) if $try < 3;
    }
    return 0;
}

sub pref_value {
    my ($http, $name) = @_;
    my (undef, undef, $res) = rpc($http, $o{lms_url}, '', [ 'pref', $name, '?' ]);
    return ($res && defined $res->{_p2}) ? $res->{_p2} : 'NA';
}

sub clean_val { my ($v) = @_; $v = '-' unless defined $v && length $v; $v =~ s/[\r\n\t]+/ /g; return $v; }

sub cmd_run {
    my (@args) = @_;
    parse_common(@args);
    usage_exit() unless defined $o{case} && defined $o{op} && defined $o{expect} && defined $o{out};
    usage_exit() unless $o{op} =~ /^(?:add|play)$/;
    usage_exit() unless $o{case} =~ /^[A-Za-z0-9_.\-]+$/ && $o{expect} >= 1;
    usage_exit() if $o{interval_ms} < 50 || $o{interval_ms} > 5000 || $o{tail_s} < 0 || $o{baseline_s} < 0 || $o{max_s} < 1;

    my $out = $o{out};
    if (-e "$out/samples.tsv" || -e "$out/cmd.tsv" || -e "$out/header.txt") {
        print STDERR "output directory $out is not fresh (a dry run and a live run never share an address)\n";
        exit 2;
    }
    make_path($out);
    die "cannot create $out\n" unless -d $out;

    my $mhttp = new_http($o{menu_timeout});
    my ($v_t0, $v_t1, $vres, $refused) = rpc($mhttp, $o{lms_url}, '', [ 'version', '?' ]);
    if ($refused || !$vres) {
        print STDERR "LMS unreachable at $o{lms_url}\n";
        exit 2;
    }
    my ($item_id, $pname, $pcount, $parent) = resolve_target($mhttp);

    # the queue must be empty before the run, else the count never means "this add"
    setup_error('queue_not_empty') unless clear_queue($mhttp);

    my $sha = do { open my $fh, '<:raw', $0 or die $!; local $/; sha256_hex(scalar <$fh>) };
    my @hdr = (
        [ tool => 'large-add-measure.pl' ], [ tool_sha256 => $sha ],
        [ lms_version => clean_val($vres->{_version}) ],
        [ persistPlaylists => clean_val(pref_value($mhttp, 'persistPlaylists')) ],
        [ maxPlaylistLength => clean_val(pref_value($mhttp, 'maxPlaylistLength')) ],
        [ case => $o{case} ], [ op => $o{op} ], [ source => $o{source} ], [ expect => $o{expect} ],
        [ name => clean_val($pname) ], [ count => clean_val($pcount) ], [ item_id => clean_val($item_id) ],
        [ interval_ms => $o{interval_ms} ], [ resolution_ms => $o{interval_ms} ],
        [ baseline_s => $o{baseline_s} ], [ tail_s => $o{tail_s} ], [ max_s => $o{max_s} ],
        [ window => 'samples with t_send at or after the command t_send' ],
        [ durations => 'integer ms half up from the command t_send, upper bounds (error at most one cadence plus reply time)' ],
        [ first_audio => 'status mode play without waitingToPlay: player started, not acoustic; includes the squeezelite start buffer, same bias in every case' ],
    );
    for my $n (@{ $o{notes} }) {
        my ($k, $v) = split /=/, $n, 2;
        next unless defined $k && $k =~ /^[A-Za-z0-9_]+$/;
        push @hdr, [ "note.$k" => clean_val($v) ];
    }
    open my $hf, '>:encoding(UTF-8)', "$out/header.txt" or die "cannot write header: $!\n";
    print $hf "$_->[0]=$_->[1]\n" for @hdr;
    close $hf;

    # poller
    my $stopfile = "$out/.stop";
    my $ppid = fork();
    die "fork failed: $!\n" unless defined $ppid;
    poller_child("$out/samples.tsv", $stopfile) if $ppid == 0;
    my $cpid;
    my $killall = sub {
        kill 'TERM', $ppid if $ppid;
        kill 'KILL', $cpid if $cpid;
    };
    local $SIG{INT}  = sub { $killall->(); exit 2; };
    local $SIG{TERM} = sub { $killall->(); exit 2; };

    sleep($o{baseline_s});

    # the stale-id refusal: read the resolved id again right before the command (an LMS restart
    # renumbers menu ids; the 2026-11-27 cold run fired on an id that named something else)
    if (my $why = reread_target($mhttp, $item_id, $parent)) {
        kill 'TERM', $ppid;
        waitpid($ppid, 0);
        setup_error($why);
    }

    my @command = $o{source} eq 'saved'
        ? ([ 'playlistcontrol', 'cmd:' . ($o{op} eq 'play' ? 'load' : 'add'), "playlist_id:$item_id" ])
        : ([ 'spoton', 'playlist', $o{op}, "item_id:$item_id" ]);
    $cpid = fork();
    die "fork failed: $!\n" unless defined $cpid;
    command_child("$out/cmd.tsv", $o{player}, $command[0]) if $cpid == 0;

    # monitor: done when all titles are in (and first audio, play) plus the tail, or at --max-s
    my ($t_done, $cmd_exited);
    while (1) {
        sleep(0.2);
        my $now = time();
        $cmd_exited = 1 if !$cmd_exited && waitpid($cpid, POSIX::WNOHANG()) == $cpid;
        my $r = analyze_core($out);
        if (!defined $r->{t_cmd}) {
            last if $cmd_exited;
            next;
        }
        last if $now - $r->{t_cmd} >= $o{max_s};
        last if $cmd_exited && !$r->{cmd_ok};
        my $done = $r->{reached_total} && ($o{op} eq 'add' || $r->{reached_audio});
        if ($done) {
            $t_done //= $now;
            last if $now - $t_done >= $o{tail_s};
        }
    }

    if (open my $sf, '>', $stopfile) { close $sf; }
    kill 'TERM', $ppid;
    waitpid($ppid, 0);
    if (!$cmd_exited) {
        kill 'KILL', $cpid;
        waitpid($cpid, 0);
    }

    my $ok = clear_queue($mhttp);
    print 'CLEANUP=' . ($ok ? 'ok' : 'failed') . "\n";
    my $r = analyze_core($out);
    my $line = result_line($r);
    print "$line\n";
    if (open my $rf, '>', "$out/result.txt") {
        print $rf 'CLEANUP=' . ($ok ? 'ok' : 'failed') . "\n$line\n";
        close $rf;
    }
    exit($r->{verdict} eq 'MEASURED' ? 0 : 1);
}

# ---------------------------------------------------------------------------
# order-check: a warm cell must follow a SpotOn fetch since the last cold preparation (F-02)
# ---------------------------------------------------------------------------

# Labels in run order. A cold label (LMS restart, spoton.db moved aside) clears the fetch flag and
# becomes the last cold label; a spoton label then sets the flag (its command fetches the track
# metadata); a warm label without the flag is refused. Offline: no request, no file.
sub cmd_order_check {
    my (@labels) = @_;
    usage_exit() unless @labels;
    for my $l (@labels) {
        usage_exit() unless $l =~ /^L\d+-(?:cold|warm)-(?:spoton|saved)-(?:add|play)-p[01](?:-r\d+)?$/;
    }
    my ($fetched, $last_cold) = (0, 'none');
    for my $l (@labels) {
        my (undef, $cache, $source) = split /-/, $l;
        if ($cache eq 'cold') {
            $fetched   = 0;
            $last_cold = $l;
        }
        elsif (!$fetched) {
            print "ORDER_CHECK=FAIL cell=$l reason=not_warm after=$last_cold\n";
            exit 1;
        }
        $fetched = 1 if $source eq 'spoton';
    }
    print 'ORDER_CHECK=PASS cells=' . scalar(@labels) . "\n";
    exit 0;
}

# ---------------------------------------------------------------------------
# dispatch
# ---------------------------------------------------------------------------

my $sub = shift @ARGV // '';
if    ($sub eq 'analyze') { cmd_analyze(@ARGV); }
elsif ($sub eq 'resolve') { cmd_resolve(@ARGV); }
elsif ($sub eq 'run')     { cmd_run(@ARGV); }
elsif ($sub eq 'order-check') { cmd_order_check(@ARGV); }
else                      { usage_exit(); }
