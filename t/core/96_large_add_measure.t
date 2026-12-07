#!/usr/bin/perl

# t/core/96_large_add_measure.t
#
# Phase 96 plan 03 (PLAY-01, D-08, D-13): the offline test of tools/uat/large-add-measure.pl, the
# instrument that plan 96-04 uses for every large-add measurement. Cell ids are '96 MT-<n>'.
#
#   MT-1  analyze: the longest serverstatus wait inside the command window, at its t_send offset
#   MT-2  analyze: the boundary of "all titles are in" (>= --expect, expect - 1 is not enough)
#   MT-3  analyze: first audio on play (mode play, no waitingToPlay), na on add
#   MT-4  analyze: empty and single inputs, NA is not 0
#   MT-5  analyze: ordering and ties
#   MT-6  analyze: rounding half up, never a negative or a fractional figure
#   MT-7  run against a forked fake LMS (real LMS JSON-RPC envelopes, its own clock, one request
#         at a time like the single-threaded LMS)
#   MT-8  resolve: path names to the playlists level, the id whose name AND count match
#   MT-9  resolve: name_not_found, ambiguous, count_mismatch, unanswered, unreachable
#   MT-10 the stale-id sample: the id names something else at the re-read -> SETUP_ERROR, no add
#   MT-11 saved source: playlistcontrol cmd:add / cmd:load with playlist_id, exact name only
#   MT-12 --deny-host refuses before any request; MT-12b..e (96.1-06): run needs a deny host or
#         --allow-clear, the deny check compares numeric IPv4 and IPv6 addresses
#   MT-13 cleanup read-back: a title that LMS kept is CLEANUP=failed, never "done"
#   MT-14 analyze: the longest wait over every poll leg (ss, tracks, status) sent at or after the
#         command, with its leg, plus the serverstatus-only figure (F-01, plan 96-10)
#   MT-15 order-check: a warm cell needs a SpotOn fetch since the last cold preparation (F-02,
#         plan 96-10): the run order is refused offline, before any host is touched
#   MT-16 a poll that timed out or was cut off in flight is censored: INCOMPLETE reason=poll_timeout
#         with a lower bound, never a measured ~30 s wait (96-REVIEW WR-01, plan 96.1-01); the raw
#         per-leg figures on the RESULT line
#
# Blackbox like t/core/47_instrument_probe.t: every cell calls the real script through exec() in
# LIST form and checks exit code plus stdout. Fully offline (127.0.0.1 only): no LMS, no Pi, no
# Spotify. A synthetic dry run proves only the formula; MT-7 feeds the tool real-shaped LMS answers.

use strict;
use warnings;
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir tempfile);
use Cwd qw(abs_path);
use IO::Socket::INET;
use JSON::PP;
use POSIX ();
use Time::HiRes qw(time sleep);

my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));   # t/<group>/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";
my $tool = "$project_dir/tools/uat/large-add-measure.pl";

# Test MAC from the repo's placeholder range (02:00:00:xx:xx:xx).
my $MAC = '02:00:00:96:00:01';

sub slurp {
    my ($path) = @_;
    open my $fh, '<', $path or return '';
    local $/;
    my $c = <$fh>;
    close $fh;
    return defined($c) ? $c : '';
}

# run_tool(@args) -> ($exit, $stdout, $stderr); exec() in LIST form, fresh output files per call.
sub run_tool {
    my (@args) = @_;
    my ($out_fh, $out) = tempfile(UNLINK => 1);
    my ($err_fh, $err) = tempfile(UNLINK => 1);
    my $pid = fork();
    die "run_tool: fork failed: $!" unless defined $pid;
    if ($pid == 0) {
        open STDOUT, '>&', $out_fh or POSIX::_exit(126);
        open STDERR, '>&', $err_fh or POSIX::_exit(126);
        exec($^X, $tool, @args);
        POSIX::_exit(127);
    }
    waitpid($pid, 0);
    my $exit = $? >> 8;
    close $out_fh;
    close $err_fh;
    return ($exit, slurp($out), slurp($err));
}

# The RESULT line as a hash, plus how many RESULT lines the output had.
sub result_of {
    my ($stdout) = @_;
    my @lines = grep { /^RESULT / } split /\n/, $stdout;
    my %r = @lines ? ($lines[0] =~ /(\w+)=(\S+)/g) : ();
    return (\%r, scalar @lines);
}

# ---------------------------------------------------------------------------
# Canned run directories (the file format is the tool's own: header.txt, samples.tsv, cmd.tsv)
# ---------------------------------------------------------------------------
my $T0 = 1000;    # the command's t_send in most cells

sub fmt { return sprintf('%.7f', $_[0]); }

# rows: arrayref of [t_send, t_recv, kind, ok, v1, v2]; cmd: [t_send, t_recv, ok] or undef
sub mkrun {
    my (%a) = @_;
    my $d = tempdir(CLEANUP => 1);
    open my $h, '>', "$d/header.txt" or die $!;
    print $h "case=" . ($a{case} // 'c1') . "\n";
    print $h "op=" . ($a{op} // 'add') . "\n";
    print $h "source=" . ($a{source} // 'spoton') . "\n";
    print $h "expect=" . ($a{expect} // 2500) . "\n";
    print $h "interval_ms=250\nresolution_ms=250\n";
    close $h;
    open my $s, '>', "$d/samples.tsv" or die $!;
    print $s "t_send\tt_recv\tkind\tok\tv1\tv2\n";
    for my $r (@{ $a{rows} }) {
        my ($ts, $tr, $kind, $ok, $v1, $v2) = @$r;
        print $s join("\t", fmt($ts), fmt($tr), $kind, $ok // 1, $v1 // '-', $v2 // '-') . "\n";
    }
    close $s;
    if ($a{cmd}) {
        open my $c, '>', "$d/cmd.tsv" or die $!;
        print $c "t_send\tt_recv\tok\tcmd\n";
        print $c join("\t", fmt($a{cmd}[0]), fmt($a{cmd}[1]), $a{cmd}[2], 'x') . "\n";
        close $c;
    }
    return $d;
}

# A quiet serverstatus grid: one sample per 0.25 s from $from to $to (offsets from $T0), 4 ms each.
sub ss_grid {
    my ($from, $to, %skip) = @_;
    my @rows;
    for (my $o = $from; $o <= $to + 1e-9; $o += 0.25) {
        next if $skip{ sprintf('%.2f', $o) };
        push @rows, [ $T0 + $o, $T0 + $o + 0.004, 'ss', 1, '-', '-' ];
    }
    return @rows;
}

sub tracks_row { my ($o, $n) = @_; return [ $T0 + $o, $T0 + $o + 0.01, 'tracks', 1, $n, '-' ]; }
sub status_row { my ($o, $mode, $wait) = @_; return [ $T0 + $o, $T0 + $o + 0.01, 'status', 1, $mode, $wait ]; }

sub analyze_dir {
    my ($d) = @_;
    my ($exit, $out, $err) = run_tool('analyze', $d);
    my ($r, $n) = result_of($out);
    return ($exit, $r, $n, $out, $err);
}

# ============================================================
# 96 MT-0: the tool exists and says what it wants
# ============================================================
ok(-f $tool, '96 MT-0: tools/uat/large-add-measure.pl is present');
{
    my ($exit, $out, $err) = run_tool();
    is($exit, 2, '96 MT-0: no arguments -> exit 2');
    like($err, qr/usage/i, '96 MT-0: no arguments -> usage on stderr');
}

# ============================================================
# 96 MT-1: longest serverstatus wait inside the command window
# ============================================================
{
    my @rows = ss_grid(-1.0, 5.0, '1.00' => 1);
    push @rows, [ $T0 + 1.0, $T0 + 3.4, 'ss', 1, '-', '-' ];       # the pause: 2400 ms at +1000 ms
    push @rows, [ $T0 - 0.5 + 0.01, $T0 + 4.51, 'ss', 1, '-', '-' ];  # BEFORE the command: a 4.5 s wait that must not count
    push @rows, tracks_row(4.0, 2500);
    my $d = mkrun(rows => \@rows, cmd => [ $T0, $T0 + 0.05, 1 ]);
    my ($exit, $r, $n) = analyze_dir($d);
    is($exit, 0, '96 MT-1: MEASURED run exits 0');
    is($n, 1, '96 MT-1: exactly one RESULT line');
    is($r->{longest_wait_ms}, 2400, '96 MT-1: longest wait is the 2400 ms one (a pre-command wait does not count)');
    is($r->{longest_wait_at_ms}, 1000, '96 MT-1: longest_wait_at_ms is its t_send offset from the command');
    is($r->{verdict}, 'MEASURED', '96 MT-1: verdict MEASURED');
}

# ============================================================
# 96 MT-2: the boundary of "all titles are in"
# ============================================================
{
    my @base = ss_grid(0, 2.0);
    my @t = (tracks_row(0.25, 0), tracks_row(0.5, 1200), tracks_row(0.75, 2499), tracks_row(1.0, 2500));
    my $d = mkrun(rows => [ @base, @t ], cmd => [ $T0, $T0 + 0.05, 1 ], expect => 2500);
    my ($exit, $r) = analyze_dir($d);
    is($r->{total_ms}, 1010, '96 MT-2: total_ms is the offset of the 2500 sample, expect - 1 (2499) is not complete');
    is($r->{final_count}, 2500, '96 MT-2: final_count 2500');

    my $d2 = mkrun(rows => [ @base, @t ], cmd => [ $T0, $T0 + 0.05, 1 ], expect => 2501);
    my ($exit2, $r2) = analyze_dir($d2);
    is($exit2, 1, '96 MT-2: expect 2501 -> exit 1');
    is($r2->{verdict}, 'INCOMPLETE', '96 MT-2: expect 2501 -> INCOMPLETE');
    is($r2->{reason}, 'count_short', '96 MT-2: reason=count_short');
    is($r2->{total_ms}, 'none', '96 MT-2: an incomplete run reports total_ms=none, never a number');

    my @over = (tracks_row(0.25, 0), tracks_row(0.5, 2499), tracks_row(0.75, 2600));
    my $d3 = mkrun(rows => [ @base, @over ], cmd => [ $T0, $T0 + 0.05, 1 ], expect => 2500);
    my ($exit3, $r3) = analyze_dir($d3);
    is($r3->{total_ms}, 760, '96 MT-2: the first sample greater than expect completes the queue');
}

# ============================================================
# 96 MT-3: first audio on play, na on add
# ============================================================
{
    my @base = ss_grid(0, 2.0);
    my @st = (status_row(0.1, 'stop', 0), status_row(0.25, 'play', 1), status_row(0.5, 'play', 1), status_row(0.75, 'play', 0));
    my $done = tracks_row(0.5, 2500);
    my $d = mkrun(rows => [ @base, @st, $done ], cmd => [ $T0, $T0 + 0.05, 1 ], op => 'play');
    my ($exit, $r) = analyze_dir($d);
    is($r->{first_audio_ms}, 760, '96 MT-3: first_audio_ms is the offset of the first play sample without waitingToPlay');
    is($exit, 0, '96 MT-3: play run exits 0');

    my $da = mkrun(rows => [ @base, @st, $done ], cmd => [ $T0, $T0 + 0.05, 1 ], op => 'add');
    my ($exita, $ra) = analyze_dir($da);
    is($ra->{first_audio_ms}, 'na', '96 MT-3: an add run reports first_audio_ms=na');

    my @nost = (status_row(0.25, 'play', 1), status_row(0.5, 'play', 1), status_row(0.75, 'pause', 0));
    my $dn = mkrun(rows => [ @base, @nost, $done ], cmd => [ $T0, $T0 + 0.05, 1 ], op => 'play');
    my ($exitn, $rn) = analyze_dir($dn);
    is($exitn, 1, '96 MT-3: play without first audio exits 1');
    is($rn->{reason}, 'no_first_audio', '96 MT-3: reason=no_first_audio');
    is($rn->{first_audio_ms}, 'none', '96 MT-3: first_audio_ms=none when never seen');
}

# ============================================================
# 96 MT-4: empty and single inputs, NA is not 0
# ============================================================
{
    my $d = mkrun(rows => [ tracks_row(1.0, 2500) ], cmd => [ $T0, $T0 + 0.05, 1 ]);
    my ($exit, $r, $n) = analyze_dir($d);
    is($exit, 1, '96 MT-4: no serverstatus sample -> exit 1');
    is($r->{reason}, 'no_samples', '96 MT-4: reason=no_samples');
    is($n, 1, '96 MT-4: still exactly one RESULT line');

    my $d1 = mkrun(rows => [ [ $T0 + 0.5, $T0 + 0.504, 'ss', 1, '-', '-' ], tracks_row(1.0, 2500) ], cmd => [ $T0, $T0 + 0.05, 1 ]);
    my ($exit1, $r1) = analyze_dir($d1);
    is($r1->{cadence_p50_ms}, 'none', '96 MT-4: one sample -> cadence_p50_ms=none');
    is($r1->{samples_ss}, 1, '96 MT-4: samples_ss=1');

    my @base = ss_grid(0, 2.0);
    my $dna = mkrun(rows => [ @base, tracks_row(1.0, 2500), [ $T0 + 1.5, $T0 + 1.51, 'tracks', 0, 'NA', '-' ] ], cmd => [ $T0, $T0 + 0.05, 1 ]);
    my ($exitna, $rna) = analyze_dir($dna);
    is($rna->{final_count}, 'NA', '96 MT-4: a tracks line with NA as the last one gives final_count=NA, not 0');

    my $donly = mkrun(rows => [ @base, [ $T0 + 1.5, $T0 + 1.51, 'tracks', 0, 'NA', '-' ] ], cmd => [ $T0, $T0 + 0.05, 1 ], expect => 0);
    my ($exitno, $rno) = analyze_dir($donly);
    is($rno->{total_ms}, 'none', '96 MT-4: NA never completes a queue, not even for expect 0');
}

# ============================================================
# 96 MT-5: ordering and ties
# ============================================================
{
    my @rows = ss_grid(0, 4.0, '1.00' => 1, '3.00' => 1);
    push @rows, [ $T0 + 1.0, $T0 + 2.5, 'ss', 1, '-', '-' ];
    push @rows, [ $T0 + 3.0, $T0 + 4.5, 'ss', 1, '-', '-' ];
    push @rows, tracks_row(3.5, 2500);
    my $d = mkrun(rows => \@rows, cmd => [ $T0, $T0 + 0.05, 1 ]);
    my ($exit, $r) = analyze_dir($d);
    is($r->{longest_wait_ms}, 1500, '96 MT-5: two equal waits of 1500 ms');
    is($r->{longest_wait_at_ms}, 1000, '96 MT-5: equal waits report the earliest');

    my $dr = mkrun(rows => [ reverse @rows ], cmd => [ $T0, $T0 + 0.05, 1 ]);
    my (undef, $rr) = analyze_dir($dr);
    is_deeply($rr, $r, '96 MT-5: unordered input lines give the same RESULT as ordered ones');
}

# ============================================================
# 96 MT-6: rounding half up
# ============================================================
{
    # cmd t_send = 0 so the durations are the exact doubles 1.0004995 / 1.0005 (no float noise from a big base)
    for my $case ([ 1.0004995, 1000 ], [ 1.0005, 1001 ]) {
        my ($wait, $want) = @$case;
        my @rows = ([ 0, $wait, 'ss', 1, '-', '-' ], [ 0.25, 0.254, 'ss', 1, '-', '-' ], [ 0.5, 0.51, 'tracks', 1, 2500, '-' ]);
        my $d = mkrun(rows => \@rows, cmd => [ 0, 0.05, 1 ]);
        my ($exit, $r) = analyze_dir($d);
        is($r->{longest_wait_ms}, $want, "96 MT-6: a wait of $wait s prints $want ms (half up)");
    }
}

# ============================================================
# The fake LMS: forked listener on 127.0.0.1, one JSON-RPC request per connection, handled strictly
# one at a time (like the single-threaded LMS), reply chosen by the command and by its own clock.
# Every request body is appended to a capture file.
# ============================================================
# The menu tree the fake serves (ids follow LMS menu order, like 2.3.0; names are plain test words).
sub std_menus {
    return (
        menus => {
            top    => [ { id => '0', name => 'Home', hasitems => 1 }, { id => '1', name => 'My Library', hasitems => 1 } ],
            '1'    => [ { id => '1.0', name => 'Playlists', hasitems => 1 }, { id => '1.1', name => 'Albums', hasitems => 1 } ],
            '1.0'  => [
                { id => '1.0.0', name => 'Big Mix',          hasitems => 1, type => 'playlist' },
                { id => '1.0.1', name => 'Small',            hasitems => 1, type => 'playlist' },
                { id => '1.0.2', name => 'Dup',              hasitems => 1, type => 'playlist' },
                { id => '1.0.3', name => 'Dup',              hasitems => 1, type => 'playlist' },
                { id => '1.0.4', name => "S\x{fc}\x{df}e Mix", hasitems => 1, type => 'playlist' },
            ],
        },
        node_counts => { '1.0.0' => 3500, '1.0.1' => 12, '1.0.2' => 7, '1.0.3' => 7, '1.0.4' => 99 },
    );
}

# The common arguments for resolve/run against std_menus.
sub menu_args {
    my ($port, %a) = @_;
    return ('--lms-url', "http://127.0.0.1:$port/jsonrpc.js", '--player', $MAC,
        '--path-name', 'My Library', '--path-name', 'Playlists', '--name', ($a{name} // 'Big Mix'), '--count', ($a{count} // 3500),
        '--allow-clear');    # run refuses without a deny host or this flag (96.1-06, IN-04); resolve ignores it
}

sub start_fake_lms {
    my (%cfg) = @_;
    my $listener = IO::Socket::INET->new(
        LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'tcp', Listen => 32, ReuseAddr => 1,
    ) or die "start_fake_lms: cannot bind: $!";
    my $port = $listener->sockport;
    my $pid  = fork();
    die "start_fake_lms: fork failed: $!" unless defined $pid;
    if ($pid == 0) {
        $SIG{PIPE} = 'IGNORE';    # a poller that gave up has closed its socket under a late reply
        my %st = (t_add => undef, played => 0, blocked => 0, cleared => 0, clears => 0);
        my (%listings, %nodereads);
        my $count = sub {
            return ($cfg{keep_after_clear} // 0) if $st{cleared} && $st{clears} >= ($cfg{keep_from_clear} // 1);
            return 0 if $st{cleared};
            return 0 unless defined $st{t_add};
            my $n = int(((time() - $st{t_add}) / $cfg{grow_s}) * $cfg{target});
            return $n > $cfg{target} ? $cfg{target} : $n;
        };
        while (my $conn = $listener->accept) {
            my $header_text = '';
            my $line;
            while (defined($line = <$conn>)) {
                $header_text .= $line;
                last if $line eq "\r\n" || $line eq "\n";
            }
            my $body = '';
            if ($header_text =~ /Content-Length:\s*(\d+)/i) {
                read($conn, $body, $1) if $1 > 0;
            }
            if (defined $cfg{capture}) {
                open my $cap, '>>', $cfg{capture} or die $!;
                print $cap "$body\n";
                close $cap;
            }
            my $req = eval { decode_json($body) } || {};
            my ($player, $cmd) = @{ $req->{params} || [ '', [] ] };
            my @c = @{ $cmd || [] };
            my $result = {};
            if ($c[0] eq 'version') {
                $result = { _version => '9.9.9-fake' };
            }
            elsif ($c[0] eq 'pref') {
                my %p = (persistPlaylists => 1, maxPlaylistLength => $cfg{target});
                $result = { _p2 => $p{ $c[1] } };
            }
            elsif ($c[0] eq 'serverstatus') {
                if (defined $st{t_add} && !$st{blocked} && time() - $st{t_add} >= 0.3) {
                    $st{blocked} = 1;
                    sleep($cfg{block_s});
                }
                $result = { version => '9.9.9-fake', 'player count' => 1, players_loop => [ { connected => 1, playerid => $MAC } ] };
            }
            elsif ($c[0] eq 'playlist' && ($c[1] // '') eq 'tracks') {
                $result = { _tracks => $count->() };
            }
            elsif ($c[0] eq 'status') {
                if ($st{played} && defined $st{t_add}) {
                    $result = { mode => 'play', player_connected => 1 };
                    $result->{waitingToPlay} = 1 if time() - $st{t_add} < $cfg{audio_after_s};
                }
                else {
                    $result = { mode => 'stop', player_connected => 1 };
                }
            }
            elsif ($c[0] eq 'spoton' && ($c[1] // '') eq 'items') {
                # menu levels: [spoton, items, <from>, <max>, item_id:<id>, want_url:1]
                my ($id) = map { /^item_id:(.*)$/ ? $1 : () } @c;
                $id = 'top' unless defined $id;
                if ($cfg{silent_menus}) {
                    $result = undef;
                }
                elsif (defined $cfg{node_counts}{$id}) {
                    my $n = $cfg{node_counts}{$id};
                    $n++ if defined $cfg{drift_node} && $id eq $cfg{drift_node} && ++$nodereads{$id} > $cfg{drift_after};
                    $result = { count => $n, title => 'node', item_loop => [ { id => "$id.0", name => 'a track', isaudio => 1 } ] };
                }
                elsif ($cfg{menus}{$id}) {
                    $listings{$id}++;
                    my @kids = map { { %$_ } } @{ $cfg{menus}{$id} };
                    if (defined $cfg{stale_parent} && $id eq $cfg{stale_parent} && $listings{$id} > $cfg{stale_after}) {
                        $_->{name} = 'Something Else' for grep { $_->{id} eq $cfg{stale_child} } @kids;
                    }
                    $result = { count => scalar(@kids), title => $id, item_loop => \@kids };
                }
                else {
                    $result = undef;
                }
            }
            elsif ($c[0] eq 'playlists' && ($c[1] // '') eq 'tracks') {
                my ($id) = map { /^playlist_id:(.*)$/ ? $1 : () } @c;
                my ($pl) = grep { $_->{id} eq ($id // '') } @{ $cfg{saved} || [] };
                $result = { count => $pl ? $pl->{count} : 0 };
            }
            elsif ($c[0] eq 'playlists') {
                my ($term) = map { /^search:(.*)$/ ? $1 : () } @c;
                my @hit = grep { !defined $term || index(lc $_->{name}, lc $term) >= 0 } @{ $cfg{saved} || [] };
                $result = { count => scalar(@hit) };
                $result->{playlists_loop} = [ map { { id => $_->{id}, playlist => $_->{name} } } @hit ] if @hit;
            }
            elsif ($c[0] eq 'playlistcontrol') {
                $st{t_add}   = time();
                $st{played}  = (($c[1] // '') eq 'cmd:load') ? 1 : 0;
                $st{cleared} = 0;
                $result = {};
            }
            elsif ($c[0] eq 'spoton' && ($c[1] // '') eq 'playlist') {
                $st{t_add}   = time();
                $st{played}  = ($c[2] // '') eq 'play' ? 1 : 0;
                $st{cleared} = 0;
                $result = {};
            }
            elsif ($c[0] eq 'playlist' && ($c[1] // '') eq 'clear') {
                $st{cleared} = 1;
                $st{clears}++;
                $st{t_add}   = undef;
                $st{played}  = 0;
                $result = {};
            }
            my %env = (id => $req->{id} // 1, method => 'slim.request', params => $req->{params} // []);
            $env{result} = $result if defined $result;     # no result key = LMS did not execute it
            my $out = encode_json(\%env);
            print $conn "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: " . length($out)
                . "\r\nConnection: close\r\n\r\n$out";
            close $conn;
        }
        POSIX::_exit(0);
    }
    close $listener;
    return ($pid, $port);
}

sub stop_fake {
    my ($pid) = @_;
    kill 'TERM', $pid;
    waitpid($pid, 0);
}

# ============================================================
# 96 MT-7: run against the fake LMS
# ============================================================
{
    my $dir = tempdir(CLEANUP => 1);
    my $cap = "$dir/capture.txt";
    my ($pid, $port) = start_fake_lms(capture => $cap, target => 2500, grow_s => 2.0, block_s => 1.2, audio_after_s => 1.0, std_menus());
    my $out = "$dir/run-add";
    my ($exit, $stdout, $stderr) = run_tool(
        'run', menu_args($port),
        '--case', 'mt7-add', '--op', 'add', '--source', 'spoton', '--expect', 2500,
        '--out', $out, '--interval-ms', 250, '--baseline-s', 1, '--tail-s', 1, '--max-s', 20,
        '--note', 'rig=offline-test',
    );
    my ($r, $n) = result_of($stdout);
    is($exit, 0, '96 MT-7: run against the fake LMS exits 0') or diag("stdout:\n$stdout\nstderr:\n$stderr");
    is($n, 1, '96 MT-7: exactly one RESULT line');
    is($r->{verdict}, 'MEASURED', '96 MT-7: verdict MEASURED');
    cmp_ok($r->{longest_wait_ms} // 0, '>=', 1000, '96 MT-7: longest_wait_ms >= 1000 (the fake blocks one serverstatus for 1.2 s)');
    cmp_ok($r->{longest_wait_ms} // 99999, '<=', 3000, '96 MT-7: longest_wait_ms <= 3000');
    cmp_ok($r->{cadence_p50_ms} // 0, '>=', 200, '96 MT-7: cadence_p50_ms >= 200');
    cmp_ok($r->{cadence_p50_ms} // 99999, '<=', 400, '96 MT-7: cadence_p50_ms <= 400');
    is($r->{first_audio_ms}, 'na', '96 MT-7: an add run reports first_audio_ms=na');
    is($r->{final_count}, 2500, '96 MT-7: final_count 2500');
    like($stdout, qr/^CLEANUP=ok$/m, '96 MT-7: CLEANUP=ok after stop, clear and a read-back of 0 titles');

    my $h = slurp("$out/header.txt");
    like($h, qr/^lms_version=9\.9\.9-fake$/m, '96 MT-7: header holds the LMS version');
    like($h, qr/^persistPlaylists=1$/m, '96 MT-7: header holds persistPlaylists');
    like($h, qr/^maxPlaylistLength=2500$/m, '96 MT-7: header holds maxPlaylistLength');
    like($h, qr/^case=mt7-add$/m, '96 MT-7: header holds the case');
    like($h, qr/^op=add$/m, '96 MT-7: header holds the op');
    like($h, qr/^source=spoton$/m, '96 MT-7: header holds the source');
    like($h, qr/^expect=2500$/m, '96 MT-7: header holds expect');
    like($h, qr/^interval_ms=250$/m, '96 MT-7: header holds the cadence');
    like($h, qr/^resolution_ms=250$/m, '96 MT-7: header states the resolution equal to the cadence');
    like($h, qr/^tool_sha256=[0-9a-f]{64}$/m, '96 MT-7: header holds the tool sha256');
    like($h, qr/^note\.rig=offline-test$/m, '96 MT-7: header holds the caller notes');
    ok(-s "$out/samples.tsv", '96 MT-7: samples.tsv written');
    my $capture = slurp($cap);
    like($capture, qr/"playlist","clear"/, '96 MT-7: the run ended with a playlist clear');
    like($capture, qr/"spoton","playlist","add","item_id:1\.0\.0"/, '96 MT-7: the add command went to the resolved id');
    like($h, qr/^name=Big Mix$/m, '96 MT-7: header holds the playlist name');
    like($h, qr/^count=3500$/m, '96 MT-7: header holds the verified count');
    stop_fake($pid);

    # play: first audio from the fake's status answers (waitingToPlay for 1 s after the command)
    my ($pidp, $portp) = start_fake_lms(target => 2500, grow_s => 2.0, block_s => 1.2, audio_after_s => 1.0, std_menus());
    my ($exitp, $stdoutp, $stderrp) = run_tool(
        'run', menu_args($portp),
        '--case', 'mt7-play', '--op', 'play', '--source', 'spoton', '--expect', 2500,
        '--out', "$dir/run-play", '--interval-ms', 250, '--baseline-s', 1, '--tail-s', 1, '--max-s', 20,
    );
    my ($rp) = result_of($stdoutp);
    is($exitp, 0, '96 MT-7: play run exits 0') or diag("stdout:\n$stdoutp\nstderr:\n$stderrp");
    cmp_ok($rp->{first_audio_ms} =~ /^\d+$/ ? $rp->{first_audio_ms} : 0, '>=', 800, '96 MT-7: play first_audio_ms >= 800 (fake: audio after 1 s)');
    cmp_ok($rp->{first_audio_ms} =~ /^\d+$/ ? $rp->{first_audio_ms} : 99999, '<=', 4000, '96 MT-7: play first_audio_ms <= 4000');
    stop_fake($pidp);
}

# ============================================================
# 96 MT-8: resolve by name and count through the menus
# ============================================================
{
    my ($pid, $port) = start_fake_lms(std_menus());
    my ($exit, $out, $err) = run_tool('resolve', menu_args($port));
    is($exit, 0, '96 MT-8: resolve exits 0') or diag("stdout:\n$out\nstderr:\n$err");
    like($out, qr/^RESOLVED item_id=1\.0\.0 name=Big Mix count=3500$/m, '96 MT-8: the id whose name AND count match is printed');

    my ($exit2, $out2) = run_tool('resolve', menu_args($port, name => 'Small', count => 12));
    like($out2, qr/^RESOLVED item_id=1\.0\.1 name=Small count=12$/m, '96 MT-8: another playlist resolves to its own id');

    my $umlaut = "S\x{fc}\x{df}e Mix";
    utf8::encode(my $umlaut_arg = $umlaut);
    my ($exit3, $out3) = run_tool('resolve', menu_args($port, name => $umlaut_arg, count => 99));
    is($exit3, 0, '96 MT-8: a name with non-ASCII characters resolves');
    like($out3, qr/^RESOLVED item_id=1\.0\.4 name=\Q$umlaut_arg\E count=99$/m, '96 MT-8: the name is printed as UTF-8');
    stop_fake($pid);
}

# ============================================================
# 96 MT-9: resolve refusals
# ============================================================
{
    my ($pid, $port) = start_fake_lms(std_menus());
    my ($e1, $o1) = run_tool('resolve', menu_args($port, name => 'No Such List', count => 5));
    is($e1, 3, '96 MT-9: absent name -> exit 3');
    like($o1, qr/^SETUP_ERROR reason=name_not_found$/m, '96 MT-9: reason=name_not_found');
    my ($e2, $o2) = run_tool('resolve', menu_args($port, name => 'Dup', count => 7));
    is($e2, 3, '96 MT-9: two children with the name -> exit 3');
    like($o2, qr/^SETUP_ERROR reason=ambiguous$/m, '96 MT-9: reason=ambiguous');
    my ($e3, $o3) = run_tool('resolve', menu_args($port, count => 3499));
    is($e3, 3, '96 MT-9: count 3499 for 3500 -> exit 3');
    like($o3, qr/^SETUP_ERROR reason=count_mismatch$/m, '96 MT-9: reason=count_mismatch');
    my ($e4, $o4) = run_tool('resolve', '--lms-url', "http://127.0.0.1:$port/jsonrpc.js", '--player', $MAC,
        '--path-name', 'Nope', '--name', 'Big Mix', '--count', 3500);
    like($o4, qr/^SETUP_ERROR reason=name_not_found$/m, '96 MT-9: a missing path name is name_not_found too');
    stop_fake($pid);

    my ($pids, $ports) = start_fake_lms(std_menus(), silent_menus => 1);
    my ($e5, $o5) = run_tool('resolve', menu_args($ports));
    is($e5, 3, '96 MT-9: a menu reply without a result -> exit 3');
    like($o5, qr/^SETUP_ERROR reason=unanswered$/m, '96 MT-9: reason=unanswered');
    stop_fake($pids);

    my $closed = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'tcp', Listen => 1) or die $!;
    my $closed_port = $closed->sockport;
    close $closed;
    my ($e6, $o6, $er6) = run_tool('resolve', menu_args($closed_port));
    is($e6, 2, '96 MT-9: LMS unreachable -> exit 2');
}

# ============================================================
# 96 MT-10: the stale-id sample (the 2026-11-27 cold run fired on an id that named something else)
# ============================================================
{
    my $dir = tempdir(CLEANUP => 1);
    my $cap = "$dir/capture-stale.txt";
    # the first listing of the playlists level (resolve) shows Big Mix under 1.0.0; the second (the re-read
    # right before the command) shows another name under that id, as after an LMS restart
    my ($pid, $port) = start_fake_lms(capture => $cap, target => 40, grow_s => 0.4, block_s => 0.1, audio_after_s => 0.2,
        std_menus(), stale_parent => '1.0', stale_child => '1.0.0', stale_after => 1);
    my ($exit, $out, $err) = run_tool('run', menu_args($port), '--case', 'mt10-stale', '--op', 'add', '--source', 'spoton',
        '--expect', 40, '--out', "$dir/run", '--baseline-s', 0.5, '--tail-s', 0.5, '--max-s', 10);
    is($exit, 3, '96 MT-10: an id that now names something else -> exit 3') or diag("stdout:\n$out\nstderr:\n$err");
    like($out, qr/^SETUP_ERROR reason=stale_id$/m, '96 MT-10: reason=stale_id');
    unlike($out, qr/^RESULT /m, '96 MT-10: no RESULT line, never a figure for a run on a stale id');
    my $capture = slurp($cap);
    unlike($capture, qr/"spoton","playlist"/, '96 MT-10: no spoton playlist add/play request reached the fake');
    unlike($capture, qr/playlistcontrol/, '96 MT-10: no playlistcontrol request reached the fake');
    ok(length $capture, '96 MT-10: the fake did see the resolve and the re-read (the gate ran)');
    stop_fake($pid);

    # positive control: the same run without the stale rename fires (the gate can pass)
    my $cap2 = "$dir/capture-fresh.txt";
    my ($pid2, $port2) = start_fake_lms(capture => $cap2, target => 40, grow_s => 0.4, block_s => 0.1, audio_after_s => 0.2, std_menus());
    my ($exit2, $out2, $err2) = run_tool('run', menu_args($port2), '--case', 'mt10-fresh', '--op', 'add', '--source', 'spoton',
        '--expect', 40, '--out', "$dir/run2", '--baseline-s', 0.5, '--tail-s', 0.5, '--max-s', 10);
    is($exit2, 0, '96 MT-10: without the rename the same run fires and measures') or diag("stdout:\n$out2\nstderr:\n$err2");
    like(slurp($cap2), qr/"spoton","playlist","add","item_id:1\.0\.0"/, '96 MT-10: control: the add request was sent');
    stop_fake($pid2);

    # the count drifting between resolve and the re-read is refused too
    my $cap3 = "$dir/capture-drift.txt";
    my ($pid3, $port3) = start_fake_lms(capture => $cap3, target => 40, grow_s => 0.4, block_s => 0.1, audio_after_s => 0.2,
        std_menus(), drift_node => '1.0.0', drift_after => 1);
    my ($exit3, $out3) = run_tool('run', menu_args($port3), '--case', 'mt10-drift', '--op', 'add', '--source', 'spoton',
        '--expect', 40, '--out', "$dir/run3", '--baseline-s', 0.5, '--tail-s', 0.5, '--max-s', 10);
    is($exit3, 3, '96 MT-10: a count that changed before the command -> exit 3');
    like($out3, qr/^SETUP_ERROR reason=count_mismatch$/m, '96 MT-10: reason=count_mismatch at the re-read');
    unlike(slurp($cap3), qr/"spoton","playlist"/, '96 MT-10: no add request after a count drift');
    stop_fake($pid3);
}

# ============================================================
# 96 MT-11: the saved (LMS) playlist source
# ============================================================
{
    my $dir = tempdir(CLEANUP => 1);
    my @saved = ({ id => '101', name => 'Big Mix', count => 3500 }, { id => '102', name => 'Big Mix Remastered', count => 10 },
        { id => '104', name => "S\x{fc}\x{df}e Mix", count => 5 });
    for my $op ('add', 'play') {
        my $cap = "$dir/capture-saved-$op.txt";
        my ($pid, $port) = start_fake_lms(capture => $cap, target => 40, grow_s => 0.4, block_s => 0.1, audio_after_s => 0.2, saved => \@saved);
        my ($exit, $out, $err) = run_tool('run', '--lms-url', "http://127.0.0.1:$port/jsonrpc.js", '--player', $MAC,
            '--case', "mt11-$op", '--op', $op, '--source', 'saved', '--name', 'Big Mix', '--count', 3500,
            '--expect', 40, '--out', "$dir/run-$op", '--baseline-s', 0.5, '--tail-s', 0.5, '--max-s', 10, '--allow-clear');
        is($exit, 0, "96 MT-11: saved source, op $op, exits 0 (a partial name match is not a second playlist)") or diag("stdout:\n$out\nstderr:\n$err");
        my $want = $op eq 'play' ? 'cmd:load' : 'cmd:add';
        like(slurp($cap), qr/"playlistcontrol","\Q$want\E","playlist_id:101"/, "96 MT-11: op $op sends playlistcontrol $want with playlist_id");
        unlike(slurp($cap), qr/"spoton","playlist"/, "96 MT-11: op $op sends no spoton playlist command");
        stop_fake($pid);
    }
    my @twice = (@saved, { id => '103', name => 'Big Mix', count => 3500 });
    my ($pid, $port) = start_fake_lms(saved => \@twice);
    my ($exit, $out) = run_tool('resolve', '--lms-url', "http://127.0.0.1:$port/jsonrpc.js", '--player', $MAC,
        '--source', 'saved', '--name', 'Big Mix', '--count', 3500);
    is($exit, 3, '96 MT-11: two saved playlists with the name -> exit 3');
    like($out, qr/^SETUP_ERROR reason=ambiguous$/m, '96 MT-11: reason=ambiguous');
    stop_fake($pid);

    my ($pidm, $portm) = start_fake_lms(saved => \@saved);
    my ($exitm, $outm) = run_tool('resolve', '--lms-url', "http://127.0.0.1:$portm/jsonrpc.js", '--player', $MAC,
        '--source', 'saved', '--name', 'Big Mix', '--count', 3499);
    like($outm, qr/^SETUP_ERROR reason=count_mismatch$/m, '96 MT-11: saved count 3499 for 3500 -> count_mismatch');
    my ($exitr, $outr) = run_tool('resolve', '--lms-url', "http://127.0.0.1:$portm/jsonrpc.js", '--player', $MAC,
        '--source', 'saved', '--name', 'Big Mix', '--count', 3500);
    like($outr, qr/^RESOLVED item_id=101 name=Big Mix count=3500$/m, '96 MT-11: saved resolve prints the playlist id');
    my $um = "S\x{fc}\x{df}e Mix";
    utf8::encode(my $um_arg = $um);
    my ($exitu, $outu) = run_tool('resolve', '--lms-url', "http://127.0.0.1:$portm/jsonrpc.js", '--player', $MAC,
        '--source', 'saved', '--name', $um_arg, '--count', 5);
    like($outu, qr/^RESOLVED item_id=104 name=\Q$um_arg\E count=5$/m, '96 MT-11: a saved playlist name with non-ASCII characters resolves');
    stop_fake($pidm);
}

# ============================================================
# 96 MT-12: --deny-host refuses before any request
# ============================================================
{
    my $dir = tempdir(CLEANUP => 1);
    my $cap = "$dir/capture-deny.txt";
    my ($pid, $port) = start_fake_lms(capture => $cap, target => 40, grow_s => 0.4, block_s => 0.1, audio_after_s => 0.2, std_menus());
    my ($exit, $out, $err) = run_tool('run', menu_args($port), '--case', 'mt12', '--op', 'add', '--source', 'spoton',
        '--expect', 40, '--out', "$dir/run", '--deny-host', '127.0.0.1');
    is($exit, 2, '96 MT-12: --deny-host 127.0.0.1 with an --lms-url on 127.0.0.1 -> exit 2');
    like($err, qr/denied/i, '96 MT-12: stderr names the refusal');
    my ($exitr, $outr) = run_tool('resolve', menu_args($port), '--deny-host', '127.0.0.1');
    is($exitr, 2, '96 MT-12: resolve refuses a denied host too');
    my ($exitl) = run_tool('resolve', '--lms-url', "http://localhost:$port/jsonrpc.js", '--player', $MAC,
        '--path-name', 'My Library', '--path-name', 'Playlists', '--name', 'Big Mix', '--count', 3500, '--deny-host', '127.0.0.1');
    is($exitl, 2, '96 MT-12: a host name that resolves to the denied address is refused too');
    ok(!-e $cap || !-s $cap, '96 MT-12: no request reached the fake') or diag(slurp($cap));
    # control: a different denied host does not block
    my ($exitc, $outc) = run_tool('resolve', menu_args($port), '--deny-host', '192.0.2.77');
    is($exitc, 0, '96 MT-12: control: another denied host does not block this one');
    stop_fake($pid);
}

# ============================================================
# 96 MT-12b..e (96.1-06, review IN-04): run stops and clears a player, so it needs a named deny host
# or --allow-clear; the deny check compares numeric addresses of both families
# ============================================================
{
    my $dir = tempdir(CLEANUP => 1);
    my $cap = "$dir/capture-guard.txt";
    my ($pid, $port) = start_fake_lms(capture => $cap, target => 40, grow_s => 0.4, block_s => 0.1, audio_after_s => 0.2, std_menus());
    my @run = ('--case', 'mt12b', '--op', 'add', '--source', 'spoton', '--expect', 40,
        '--baseline-s', 0.5, '--tail-s', 0.5, '--max-s', 10);

    # b: neither --deny-host nor --allow-clear -> exit 2 before any request
    my @noflag = grep { $_ ne '--allow-clear' } menu_args($port);
    my ($exitb, $outb, $errb) = run_tool('run', @noflag, @run, '--out', "$dir/run-b");
    is($exitb, 2, '96 MT-12b: run with neither --deny-host nor --allow-clear exits 2');
    like($errb, qr/--deny-host/, '96 MT-12b: stderr names --deny-host');
    like($errb, qr/--allow-clear/, '96 MT-12b: stderr names --allow-clear');
    ok(!-e $cap || !-s $cap, '96 MT-12b: no request reached the fake') or diag(slurp($cap));

    # c: --allow-clear and no deny runs as before
    my ($exitc, $outc, $errc) = run_tool('run', menu_args($port), @run, '--out', "$dir/run-c");
    is($exitc, 0, '96 MT-12c: run with --allow-clear and no deny host exits 0') or diag("stdout:\n$outc\nstderr:\n$errc");
    my (undef, $nres) = result_of($outc);
    is($nres, 1, '96 MT-12c: one RESULT line');
    stop_fake($pid);

    # d, e: an IPv6 host against deny entries written another way; the fake listens on IPv4 only, so
    # code that lets the url through fails to connect and exits with something other than 2.
    my $cap6 = "$dir/capture-guard6.txt";
    my ($pid6, $port6) = start_fake_lms(capture => $cap6, target => 40, grow_s => 0.4, block_s => 0.1, audio_after_s => 0.2, std_menus());
    my @url6 = ('--lms-url', "http://[::1]:$port6/jsonrpc.js", '--player', $MAC,
        '--path-name', 'My Library', '--path-name', 'Playlists', '--name', 'Big Mix', '--count', 3500);
    my ($exitd, undef, $errd) = run_tool('run', @url6, @run, '--out', "$dir/run-d", '--deny-host', '0:0:0:0:0:0:0:1');
    is($exitd, 2, '96 MT-12d: --lms-url [::1] with --deny-host 0:0:0:0:0:0:0:1 (the same address, written long) -> exit 2');
    like($errd, qr/denied/i, '96 MT-12d: stderr names the refusal');
    SKIP: {
        require Socket;
        my ($gerr, @res) = Socket::getaddrinfo('ip6-localhost', undef, { socktype => Socket::SOCK_STREAM() });
        my @num = $gerr ? () : map { my ($e, $h) = Socket::getnameinfo($_->{addr}, Socket::NI_NUMERICHOST(), Socket::NIx_NOSERV()); $e ? () : $h } @res;
        skip('ip6-localhost does not resolve to ::1 only on this machine', 2) unless @num && !grep { $_ ne '::1' } @num;
        my ($exite, undef, $erre) = run_tool('run', @url6, @run, '--out', "$dir/run-e", '--deny-host', 'ip6-localhost');
        is($exite, 2, '96 MT-12e: --lms-url [::1] with --deny-host ip6-localhost (a name that resolves only to ::1) -> exit 2');
        like($erre, qr/denied/i, '96 MT-12e: stderr names the refusal');
    }
    ok(!-e $cap6 || !-s $cap6, '96 MT-12d/e: no request reached the fake') or diag(slurp($cap6));
    stop_fake($pid6);
}

# ============================================================
# 96 MT-13: the cleanup read-back
# ============================================================
{
    my $dir = tempdir(CLEANUP => 1);
    # the second clear (the cleanup after the run) leaves one title: the read-back must say failed
    my ($pid, $port) = start_fake_lms(target => 40, grow_s => 0.4, block_s => 0.1, audio_after_s => 0.2, std_menus(),
        keep_after_clear => 1, keep_from_clear => 2);
    my ($exit, $out, $err) = run_tool('run', menu_args($port), '--case', 'mt13', '--op', 'add', '--source', 'spoton',
        '--expect', 40, '--out', "$dir/run", '--baseline-s', 0.5, '--tail-s', 0.5, '--max-s', 10);
    like($out, qr/^CLEANUP=failed$/m, '96 MT-13: a title that LMS kept after playlist clear is CLEANUP=failed') or diag("stdout:\n$out\nstderr:\n$err");
    unlike($out, qr/^CLEANUP=ok$/m, '96 MT-13: and never CLEANUP=ok');
    stop_fake($pid);

    # the queue that cannot be emptied BEFORE the run: SETUP_ERROR, nothing added
    my $cap = "$dir/capture-qne.txt";
    my ($pid2, $port2) = start_fake_lms(capture => $cap, target => 40, grow_s => 0.4, block_s => 0.1, audio_after_s => 0.2, std_menus(),
        keep_after_clear => 1, keep_from_clear => 1);
    my ($exit2, $out2) = run_tool('run', menu_args($port2), '--case', 'mt13b', '--op', 'add', '--source', 'spoton',
        '--expect', 40, '--out', "$dir/run2", '--baseline-s', 0.5, '--tail-s', 0.5, '--max-s', 10);
    is($exit2, 3, '96 MT-13: a queue that cannot be emptied before the run -> exit 3');
    like($out2, qr/^SETUP_ERROR reason=queue_not_empty$/m, '96 MT-13: reason=queue_not_empty');
    unlike(slurp($cap), qr/"spoton","playlist"/, '96 MT-13: nothing was added to a non-empty queue');
    stop_fake($pid2);
}

# ============================================================
# 96 MT-14: the longest wait over every poll leg (F-01)
# ============================================================
{
    my $slow = sub { my ($o, $kind, $wait, @rest) = @_; return [ $T0 + $o, $T0 + $o + $wait, $kind, 1, @rest ]; };

    # play: 4 ms serverstatus grid, one status sample of 12.0 s sent 3.0 s after the command (the reply is first audio)
    my @rows = ss_grid(0, 5.0);
    push @rows, tracks_row(0.5, 2500), $slow->(3.0, 'status', 12.0, 'play', 0);
    my ($exit, $r, $n, $out) = analyze_dir(mkrun(op => 'play', rows => \@rows, cmd => [ $T0, $T0 + 0.05, 1 ]));
    is($exit, 0, '96 MT-14: play run with a 12 s status wait is MEASURED, exit 0');
    is($r->{longest_wait_ms}, 12000, '96 MT-14: longest_wait_ms is the 12000 ms status wait, not the 4 ms serverstatus ones');
    is($r->{longest_wait_at_ms}, 3000, '96 MT-14: longest_wait_at_ms is its t_send offset');
    is($r->{longest_wait_leg}, 'status', '96 MT-14: longest_wait_leg names the status leg');
    is($r->{longest_wait_ss_ms}, 4, '96 MT-14: longest_wait_ss_ms keeps the serverstatus-only figure');
    is($r->{total_ms}, 510, '96 MT-14: total_ms is computed as before');
    is($r->{first_audio_ms}, 15000, '96 MT-14: first_audio_ms is computed as before');
    like($out, qr/ cmd_answer_ms=\d+ longest_wait_leg=status longest_wait_ss_ms=4/m, '96 MT-14: the two new fields follow cmd_answer_ms');

    # add: a slow tracks sample
    @rows = ss_grid(0, 5.0);
    push @rows, $slow->(1.0, 'tracks', 8.0, 2500);
    ($exit, $r) = analyze_dir(mkrun(op => 'add', rows => \@rows, cmd => [ $T0, $T0 + 0.05, 1 ]));
    is($r->{longest_wait_ms}, 8000, '96 MT-14: add run, the slow tracks sample is the longest wait');
    is($r->{longest_wait_leg}, 'tracks', '96 MT-14: add run, leg tracks');
    is($r->{longest_wait_at_ms}, 1000, '96 MT-14: add run, its t_send offset');

    # a slow sample sent BEFORE the command does not count
    @rows = ss_grid(0, 5.0);
    push @rows, tracks_row(0.5, 2500), $slow->(-2.0, 'status', 12.0, 'stop', 0), $slow->(4.0, 'status', 0.02, 'play', 0);
    ($exit, $r) = analyze_dir(mkrun(op => 'play', rows => \@rows, cmd => [ $T0, $T0 + 0.05, 1 ]));
    is($r->{longest_wait_ms}, 20, '96 MT-14: a 12 s status wait sent before the command does not count (longest is a 20 ms status sample)');
    is($r->{longest_wait_leg}, 'status', '96 MT-14: and the leg is the one of the longest counted sample');

    # serverstatus is the longest: leg ss, both figures equal
    @rows = ss_grid(0, 5.0, '1.00' => 1);
    push @rows, [ $T0 + 1.0, $T0 + 3.4, 'ss', 1, '-', '-' ], tracks_row(0.5, 2500), $slow->(3.0, 'status', 1.0, 'play', 0);
    ($exit, $r) = analyze_dir(mkrun(op => 'play', rows => \@rows, cmd => [ $T0, $T0 + 0.05, 1 ]));
    is($r->{longest_wait_leg}, 'ss', '96 MT-14: serverstatus longest -> leg ss');
    is($r->{longest_wait_ms}, 2400, '96 MT-14: serverstatus longest, longest_wait_ms 2400');
    is($r->{longest_wait_ss_ms}, 2400, '96 MT-14: serverstatus longest, longest_wait_ss_ms equals it');

    # ties: the earliest t_send wins, across legs
    @rows = ss_grid(0, 5.0, '1.00' => 1);
    push @rows, [ $T0 + 1.0, $T0 + 2.5, 'ss', 1, '-', '-' ], tracks_row(0.5, 2500), $slow->(3.0, 'status', 1.5, 'play', 0);
    ($exit, $r) = analyze_dir(mkrun(op => 'play', rows => \@rows, cmd => [ $T0, $T0 + 0.05, 1 ]));
    is($r->{longest_wait_leg}, 'ss', '96 MT-14: equal waits on ss (+1.0 s) and status (+3.0 s): the earlier one, leg ss');
    is($r->{longest_wait_at_ms}, 1000, '96 MT-14: the tie reports the earlier t_send');
    @rows = ss_grid(0, 5.0);
    push @rows, $slow->(2.0, 'tracks', 1.5, 2500), $slow->(3.0, 'status', 1.5, 'play', 0);
    ($exit, $r) = analyze_dir(mkrun(op => 'play', rows => \@rows, cmd => [ $T0, $T0 + 0.05, 1 ]));
    is($r->{longest_wait_leg}, 'tracks', '96 MT-14: equal waits on tracks (+2.0 s) and status (+3.0 s): the earlier one, leg tracks');

    # INCOMPLETE: no duration, none for both new fields
    @rows = ss_grid(0, 3.0);
    push @rows, tracks_row(0.5, 100), $slow->(1.0, 'status', 5.0, 'stop', 0);
    ($exit, $r, $n, $out) = analyze_dir(mkrun(op => 'play', rows => \@rows, cmd => [ $T0, $T0 + 0.05, 1 ]));
    is($exit, 1, '96 MT-14: count_short run -> exit 1');
    is($r->{longest_wait_leg}, 'none', '96 MT-14: INCOMPLETE -> longest_wait_leg=none');
    is($r->{longest_wait_ss_ms}, 'none', '96 MT-14: INCOMPLETE -> longest_wait_ss_ms=none');
}

# ============================================================
# 96 MT-15: order-check (F-02): a warm cell needs a SpotOn fetch since the last cold preparation
# ============================================================
{
    my @m_order = map { "L2500-$_-p1" } qw(cold-spoton-add cold-spoton-play cold-saved-add cold-saved-play
        warm-spoton-add warm-saved-add warm-spoton-play warm-saved-play);
    my ($exit, $out, $err) = run_tool('order-check', @m_order);
    is($exit, 1, '96 MT-15: M\'s block order is refused -> exit 1');
    is($out, "ORDER_CHECK=FAIL cell=L2500-warm-spoton-add-p1 reason=not_warm after=L2500-cold-saved-play-p1\n",
        '96 MT-15: refused at the first warm cell, naming the last cold label');

    my @six = ((map { "L2500-$_-p1" } qw(cold-spoton-add cold-spoton-play warm-spoton-play)),
               (map { "L3500-$_-p1" } qw(cold-spoton-add cold-spoton-play warm-spoton-play)));
    ($exit, $out, $err) = run_tool('order-check', @six);
    is($exit, 0, '96 MT-15: the six cells of 96-09 in segment order -> exit 0');
    is($out, "ORDER_CHECK=PASS cells=6\n", '96 MT-15: PASS names the number of cells');

    ($exit, $out) = run_tool('order-check', 'L2500-warm-spoton-play-p1');
    is($exit, 1, '96 MT-15: a warm label first -> exit 1');
    is($out, "ORDER_CHECK=FAIL cell=L2500-warm-spoton-play-p1 reason=not_warm after=none\n", '96 MT-15: after=none when no cold label came before');

    ($exit, $out) = run_tool('order-check', 'L2500-cold-saved-add-p1', 'L2500-warm-saved-add-p1');
    is($exit, 1, '96 MT-15: cold saved then warm saved (no SpotOn fetch in between) -> exit 1');
    like($out, qr/^ORDER_CHECK=FAIL cell=L2500-warm-saved-add-p1 reason=not_warm after=L2500-cold-saved-add-p1$/, '96 MT-15: names the warm label and the cold one before it');

    ($exit, $out) = run_tool('order-check', 'L2500-cold-spoton-add-p1-r1', 'L2500-warm-spoton-play-p1-r2');
    is($exit, 0, '96 MT-15: a -r<k> suffix is accepted -> exit 0');
    is($out, "ORDER_CHECK=PASS cells=2\n", '96 MT-15: the suffixed pair passes');

    ($exit, $out) = run_tool('order-check', 'L2500-cold-spoton-add-p1', 'L2500-cold-spoton-add-p1', 'L2500-cold-saved-add-p1', 'L2500-warm-spoton-play-p1');
    is($exit, 1, '96 MT-15: a later cold cell clears the flag of an earlier SpotOn fetch');

    for my $bad ([ 'L2500-warm-spoton-play' ], [ 'warm-spoton-play-p1' ], [ 'L2500-lukewarm-spoton-play-p1' ], [ 'L2500-warm-spoton-play-p2' ], [ 'L2500-warm-spoton-play-p1-rx' ]) {
        ($exit, $out, $err) = run_tool('order-check', @$bad);
        is($exit, 2, "96 MT-15: malformed label '$bad->[0]' -> exit 2");
        like($err, qr/usage/i, "96 MT-15: malformed label '$bad->[0]' -> usage on stderr");
    }
    ($exit, $out, $err) = run_tool('order-check');
    is($exit, 2, '96 MT-15: no label -> exit 2');
    like($err, qr/order-check/, '96 MT-15: the usage names order-check');
}

# ============================================================
# 96 MT-16a: a timed-out serverstatus poll censors the run (96-REVIEW WR-01)
# ============================================================
{
    # canned play run: the count is reached at +0.5 s, first audio at +1.0 s, command answered
    my $play_run = sub {
        my (@extra) = @_;
        my @rows = ss_grid(0, 5.0, '3.00' => 1);
        push @rows, tracks_row(0.5, 2500), status_row(1.0, 'play', 0), @extra;
        return mkrun(op => 'play', rows => \@rows, cmd => [ $T0, $T0 + 0.05, 1 ]);
    };

    # a serverstatus poll sent 3 s after the command that waited the full 30 s and got no answer
    my ($exit, $r, $n, $out) = analyze_dir($play_run->([ $T0 + 3, $T0 + 33, 'ss', 0, '-', 'timeout' ]));
    is($exit, 1, '96 MT-16a: a timed-out ss poll in the command window -> exit 1');
    is($n, 1, '96 MT-16a: exactly one RESULT line');
    is($r->{verdict}, 'INCOMPLETE', '96 MT-16a: verdict INCOMPLETE, not MEASURED');
    is($r->{reason}, 'poll_timeout', '96 MT-16a: reason poll_timeout');
    is($r->{longest_wait_ms}, 'none', '96 MT-16a: no measured wait (longest_wait_ms=none)');
    is($r->{longest_wait_floor_ms}, 30000, '96 MT-16a: the censored wait is the lower bound longest_wait_floor_ms=30000');
    is($r->{censored_leg}, 'ss', '96 MT-16a: censored_leg names the serverstatus leg');

    # control: the same run without that row stays MEASURED and carries no bound
    ($exit, $r, $n, $out) = analyze_dir($play_run->());
    is($exit, 0, '96 MT-16a: the same run without the timed-out row -> exit 0');
    is($r->{verdict}, 'MEASURED', '96 MT-16a: control stays MEASURED');
    is($r->{longest_wait_floor_ms}, 'none', '96 MT-16a: control, longest_wait_floor_ms=none');
    is($r->{censored_leg}, 'none', '96 MT-16a: control, censored_leg=none');
}

# canned play run for MT-16b..g: count reached at +0.5 s, first audio at +1.0 s, command answered.
# %a: op (default play), skip (serverstatus grid offsets to leave out), header (extra header.txt lines).
sub mt16_run {
    my ($extra, %a) = @_;
    my @rows = ss_grid(0, 5.0, %{ $a{skip} || { '3.00' => 1 } });
    push @rows, tracks_row(0.5, 2500);
    push @rows, status_row(1.0, 'play', 0) if ($a{op} // 'play') eq 'play';
    push @rows, @{ $extra || [] };
    my $d = mkrun(op => $a{op} // 'play', rows => \@rows, cmd => [ $T0, $T0 + 0.05, 1 ]);
    if (defined $a{header}) {
        open my $h, '>>', "$d/header.txt" or die $!;
        print $h $a{header};
        close $h;
    }
    return $d;
}

# ============================================================
# 96 MT-16b: the timed-out poll on the tracks leg and on the status leg
# ============================================================
{
    for my $leg ('tracks', 'status') {
        my ($exit, $r, $n) = analyze_dir(mt16_run([ [ $T0 + 3, $T0 + 33, $leg, 0, 'NA', 'timeout' ] ]));
        is($exit, 1, "96 MT-16b: a timed-out $leg poll -> exit 1");
        is($r->{reason}, 'poll_timeout', "96 MT-16b: $leg leg, reason poll_timeout");
        is($r->{censored_leg}, $leg, "96 MT-16b: censored_leg names the $leg leg");
        is($r->{longest_wait_floor_ms}, 30000, "96 MT-16b: $leg leg, the lower bound is 30000");
        is($r->{longest_wait_ms}, 'none', "96 MT-16b: $leg leg, no measured wait");
    }
    # add op: the timed-out tracks poll censors an add run the same way
    my ($exit, $r) = analyze_dir(mt16_run([ [ $T0 + 3, $T0 + 33, 'tracks', 0, 'NA', 'timeout' ] ], op => 'add'));
    is($exit, 1, '96 MT-16b: add run, a timed-out tracks poll -> exit 1');
    is($r->{reason}, 'poll_timeout', '96 MT-16b: add run, reason poll_timeout');
    # a timeout row sent BEFORE the command is outside the window and does not censor
    ($exit, $r) = analyze_dir(mt16_run([ [ $T0 - 40, $T0 - 10, 'ss', 0, '-', 'timeout' ] ]));
    is($exit, 0, '96 MT-16b: a timed-out poll sent before the command does not censor');
    is($r->{verdict}, 'MEASURED', '96 MT-16b: and the run stays MEASURED');
    # the larger of two censored waits is the bound, with its leg
    ($exit, $r) = analyze_dir(mt16_run([ [ $T0 + 2, $T0 + 32, 'ss', 0, '-', 'timeout' ], [ $T0 + 3, $T0 + 36, 'tracks', 0, 'NA', 'timeout' ] ]));
    is($r->{longest_wait_floor_ms}, 33000, '96 MT-16b: two censored rows: the larger wait is the bound');
    is($r->{censored_leg}, 'tracks', '96 MT-16b: and its leg is reported');
}

# ============================================================
# 96 MT-16c: no over-censoring of answered or fast rows
# ============================================================
{
    my ($exit, $r) = analyze_dir(mt16_run([ [ $T0 + 3, $T0 + 28, 'ss', 1, '-', '-' ] ]));
    is($exit, 0, '96 MT-16c: an answered 25 s serverstatus wait -> exit 0');
    is($r->{verdict}, 'MEASURED', '96 MT-16c: stays MEASURED');
    is($r->{longest_wait_ms}, 25000, '96 MT-16c: longest_wait_ms 25000, a measured figure');
    is($r->{longest_wait_floor_ms}, 'none', '96 MT-16c: no lower bound');
    ($exit, $r) = analyze_dir(mt16_run([ [ $T0 + 3, $T0 + 3.2, 'ss', 0, '-', '-' ] ]));
    is($exit, 0, '96 MT-16c: a fast ok=0 reply of 0.2 s without the timeout marker -> exit 0');
    is($r->{verdict}, 'MEASURED', '96 MT-16c: it is not censored');
    is($r->{censored_leg}, 'none', '96 MT-16c: censored_leg none');
}

# ============================================================
# 96 MT-16d: an aborted in-flight row censors only as a material lower bound
# ============================================================
{
    my $ab = sub { my ($o, $wait) = @_; return [ $T0 + $o, $T0 + $o + $wait, 'ss', 0, 'NA', 'aborted' ]; };
    my $done = sub { my ($o, $wait) = @_; return [ $T0 + $o, $T0 + $o + $wait, 'ss', 1, '-', '-' ]; };

    my ($exit, $r) = analyze_dir(mt16_run([ $done->(1.5, 3.0), $ab->(6.0, 9.0) ]));
    is($exit, 1, '96 MT-16d: an aborted 9 s row over a longest completed 3 s -> exit 1');
    is($r->{reason}, 'poll_timeout', '96 MT-16d: reason poll_timeout');
    is($r->{longest_wait_floor_ms}, 9000, '96 MT-16d: the bound is the aborted wait, 9000');
    is($r->{censored_leg}, 'ss', '96 MT-16d: and its leg ss');

    ($exit, $r) = analyze_dir(mt16_run([ $done->(1.5, 3.0), $ab->(6.0, 2.5) ]));
    is($r->{verdict}, 'MEASURED', '96 MT-16d: an aborted row shorter than the longest completed wait does not censor');
    is($r->{longest_wait_ms}, 3000, '96 MT-16d: longest_wait_ms stays the completed 3000');

    ($exit, $r) = analyze_dir(mt16_run([ $done->(1.5, 12.0), $ab->(14.0, 12.005) ]));
    is($r->{verdict}, 'MEASURED', '96 MT-16d: completed 12000, aborted 12005 (a few ms over, above the floor): MEASURED');
    is($r->{longest_wait_ms}, 12000, '96 MT-16d: longest_wait_ms 12000, the aborted row is not a measured wait');

    ($exit, $r) = analyze_dir(mt16_run([ $done->(1.5, 0.4), $ab->(2.0, 0.405) ]));
    is($r->{verdict}, 'MEASURED', '96 MT-16d: completed 400, aborted 405 (a few ms over, below the floor): MEASURED');
    is($r->{longest_wait_ms}, 400, '96 MT-16d: longest_wait_ms 400');

    ($exit, $r) = analyze_dir(mt16_run([ $done->(1.5, 3.0), $ab->(6.0, 3.4) ]));
    is($r->{verdict}, 'MEASURED', '96 MT-16d: aborted 3400 over completed 3000 is under the margin of 500: MEASURED');
    ($exit, $r) = analyze_dir(mt16_run([ $done->(1.5, 3.0), $ab->(6.0, 3.6) ]));
    is($r->{reason}, 'poll_timeout', '96 MT-16d: aborted 3600 over completed 3000 is over the margin of 500: censored');
    is($r->{longest_wait_floor_ms}, 3600, '96 MT-16d: the bound is 3600');

    ($exit, $r) = analyze_dir(mt16_run([ $ab->(6.0, 1.9) ]));
    is($r->{verdict}, 'MEASURED', '96 MT-16d: an aborted 1900 row is under the floor of 2000: MEASURED');
    ($exit, $r) = analyze_dir(mt16_run([ $ab->(6.0, 2.1) ]));
    is($r->{reason}, 'poll_timeout', '96 MT-16d: an aborted 2100 row is over the floor and over the margin: censored');

    # an aborted row sent before the command is outside the window
    ($exit, $r) = analyze_dir(mt16_run([ $ab->(-20.0, 15.0) ]));
    is($r->{verdict}, 'MEASURED', '96 MT-16d: an aborted row before the command does not censor');
    # an aborted row is no serverstatus sample and no final count
    ($exit, $r) = analyze_dir(mt16_run([ [ $T0 + 5.5, $T0 + 5.6, 'tracks', 0, 'NA', 'aborted' ] ]));
    is($r->{final_count}, 2500, '96 MT-16d: an aborted tracks row does not replace the last real count');
}

# ============================================================
# 96 MT-16e: the poll timeout in the header and on the command line
# ============================================================
{
    my ($exit, $r) = analyze_dir(mt16_run([ [ $T0 + 3, $T0 + 4.9, 'ss', 0, '-', '-' ] ], header => "poll_timeout_ms=2000\n"));
    is($exit, 1, '96 MT-16e: header poll_timeout_ms=2000, an ok=0 row of 1.9 s without marker -> exit 1');
    is($r->{reason}, 'poll_timeout', '96 MT-16e: it is censored');
    is($r->{longest_wait_floor_ms}, 1900, '96 MT-16e: the bound is 1900');

    ($exit, $r) = analyze_dir(mt16_run([ [ $T0 + 3, $T0 + 32.6, 'ss', 0, '-', '-' ] ]));
    is($r->{reason}, 'poll_timeout', '96 MT-16e: no header field (old run directory), an ok=0 row of 29.6 s is censored');
    ($exit, $r) = analyze_dir(mt16_run([ [ $T0 + 3, $T0 + 23, 'ss', 0, '-', '-' ] ]));
    is($r->{verdict}, 'MEASURED', '96 MT-16e: no header field, an ok=0 row of 20 s is not censored');
    is($r->{longest_wait_ms}, 20000, '96 MT-16e: its wait is a measured 20000');

    my $dir = tempdir(CLEANUP => 1);
    my $cap = "$dir/capture.txt";
    my ($pid, $port) = start_fake_lms(capture => $cap, target => 2500, grow_s => 2.0, block_s => 0, audio_after_s => 1.0, std_menus());
    for my $bad (0, 601) {
        my ($ex, $out, $err) = run_tool('run', menu_args($port), '--case', "mt16e-$bad", '--op', 'add', '--source', 'spoton',
            '--expect', 2500, '--out', "$dir/run-$bad", '--poll-timeout-s', $bad);
        is($ex, 2, "96 MT-16e: --poll-timeout-s $bad -> exit 2");
        like($err, qr/usage/i, "96 MT-16e: --poll-timeout-s $bad -> usage on stderr");
    }
    ok(!-s $cap, '96 MT-16e: no request was sent for a refused option value');
    stop_fake($pid);
}

# ============================================================
# 96 MT-16f: live runs against the fake LMS: the timeout marker and the aborted in-flight row
# ============================================================
{
    my $dir = tempdir(CLEANUP => 1);

    # the fake holds one serverstatus reply for 1.5 s, the poller gives up after 1 s
    my ($pid, $port) = start_fake_lms(target => 2500, grow_s => 2.0, block_s => 1.5, audio_after_s => 1.0, std_menus());
    my $t0 = time();
    my ($exit, $stdout, $stderr) = run_tool(
        'run', menu_args($port),
        '--case', 'mt16f-timeout', '--op', 'add', '--source', 'spoton', '--expect', 2500,
        '--out', "$dir/run-timeout", '--interval-ms', 250, '--baseline-s', 1, '--tail-s', 1, '--max-s', 20,
        '--poll-timeout-s', 1,
    );
    my $wall = time() - $t0;
    note(sprintf('96 MT-16f: timeout run wall time %.1f s', $wall));
    my ($r, $n) = result_of($stdout);
    is($exit, 1, '96 MT-16f: a live run with a timed-out poll exits 1') or diag("stdout:\n$stdout\nstderr:\n$stderr");
    is($n, 1, '96 MT-16f: exactly one RESULT line');
    is($r->{reason}, 'poll_timeout', '96 MT-16f: reason poll_timeout');
    is($r->{censored_leg}, 'ss', '96 MT-16f: the blocked leg is serverstatus');
    cmp_ok($r->{longest_wait_floor_ms} =~ /^\d+$/ ? $r->{longest_wait_floor_ms} : 0, '>=', 900, '96 MT-16f: the bound is about the poll timeout');
    is($r->{longest_wait_ms}, 'none', '96 MT-16f: no measured wait');
    like(slurp("$dir/run-timeout/samples.tsv"), qr/\ttimeout$/m, '96 MT-16f: samples.tsv holds a timeout row');
    like(slurp("$dir/run-timeout/header.txt"), qr/^poll_timeout_ms=1000$/m, '96 MT-16f: header holds poll_timeout_ms');
    cmp_ok($wall, '<', 20, '96 MT-16f: the run ends inside --max-s 20');
    stop_fake($pid);

    # the fake holds a serverstatus reply for 6 s; --max-s 4 cuts the run with that poll still in flight
    ($pid, $port) = start_fake_lms(target => 2500, grow_s => 2.0, block_s => 6, audio_after_s => 1.0, std_menus());
    $t0 = time();
    ($exit, $stdout, $stderr) = run_tool(
        'run', menu_args($port),
        '--case', 'mt16f-abort', '--op', 'add', '--source', 'spoton', '--expect', 2500,
        '--out', "$dir/run-abort", '--interval-ms', 250, '--baseline-s', 1, '--tail-s', 1, '--max-s', 4,
    );
    $wall = time() - $t0;
    note(sprintf('96 MT-16f: abort run wall time %.1f s', $wall));
    ($r, $n) = result_of($stdout);
    is($exit, 1, '96 MT-16f: a run cut with a poll in flight exits 1') or diag("stdout:\n$stdout\nstderr:\n$stderr");
    my @ab = grep { /\taborted$/ } split /\n/, slurp("$dir/run-abort/samples.tsv");
    is(scalar @ab, 1, '96 MT-16f: samples.tsv holds exactly one aborted row');
    is($r->{reason}, 'poll_timeout', '96 MT-16f: the cut poll censors the run');
    is($r->{censored_leg}, 'ss', '96 MT-16f: the in-flight leg is serverstatus');
    cmp_ok($r->{longest_wait_floor_ms} =~ /^\d+$/ ? $r->{longest_wait_floor_ms} : 0, '>=', 3000, '96 MT-16f: the lower bound is at least the 3 s the poll had waited');
    is($r->{longest_wait_ms}, 'none', '96 MT-16f: no measured wait');
    stop_fake($pid);
}

# ============================================================
# 96 MT-16g: the raw per-leg figures on the RESULT line
# ============================================================
{
    my $slow = sub { my ($o, $kind, $wait, @rest) = @_; return [ $T0 + $o, $T0 + $o + $wait, $kind, 1, @rest ]; };

    # the MT-14 play fixture: status 12 s at +3 s, tracks 10 ms
    my @rows = ss_grid(0, 5.0);
    push @rows, tracks_row(0.5, 2500), $slow->(3.0, 'status', 12.0, 'play', 0);
    my ($exit, $r, $n, $out) = analyze_dir(mkrun(op => 'play', rows => \@rows, cmd => [ $T0, $T0 + 0.05, 1 ]));
    is($r->{longest_wait_tracks_ms}, 10, '96 MT-16g: longest_wait_tracks_ms is the tracks-only maximum');
    is($r->{longest_wait_status_ms}, 12000, '96 MT-16g: longest_wait_status_ms is the status-only maximum');
    is($r->{longest_wait_ss_ms}, 4, '96 MT-16g: longest_wait_ss_ms is unchanged');
    is($r->{block_end_ms}, 15000, '96 MT-16g: block_end_ms = longest_wait_at_ms + longest_wait_ms = 3000 + 12000');
    like($out, qr/ longest_wait_ss_ms=4 longest_wait_floor_ms=none censored_leg=none longest_wait_tracks_ms=10 longest_wait_status_ms=12000 block_end_ms=15000$/m,
        '96 MT-16g: the fields are appended in order after longest_wait_ss_ms');

    # add: no status leg
    @rows = ss_grid(0, 5.0);
    push @rows, $slow->(1.0, 'tracks', 8.0, 2500);
    ($exit, $r) = analyze_dir(mkrun(op => 'add', rows => \@rows, cmd => [ $T0, $T0 + 0.05, 1 ]));
    is($r->{longest_wait_tracks_ms}, 8000, '96 MT-16g: add run, longest_wait_tracks_ms 8000');
    is($r->{longest_wait_status_ms}, 'none', '96 MT-16g: add run, longest_wait_status_ms=none');
    is($r->{block_end_ms}, 9000, '96 MT-16g: add run, block_end_ms 1000 + 8000');

    # INCOMPLETE runs: all three none (count short, and a censored run)
    @rows = ss_grid(0, 3.0);
    push @rows, tracks_row(0.5, 100), $slow->(1.0, 'status', 5.0, 'stop', 0);
    ($exit, $r) = analyze_dir(mkrun(op => 'play', rows => \@rows, cmd => [ $T0, $T0 + 0.05, 1 ]));
    is($r->{longest_wait_tracks_ms}, 'none', '96 MT-16g: count_short -> longest_wait_tracks_ms=none');
    is($r->{longest_wait_status_ms}, 'none', '96 MT-16g: count_short -> longest_wait_status_ms=none');
    is($r->{block_end_ms}, 'none', '96 MT-16g: count_short -> block_end_ms=none');
    ($exit, $r) = analyze_dir(mt16_run([ [ $T0 + 3, $T0 + 33, 'ss', 0, '-', 'timeout' ] ]));
    is($r->{longest_wait_tracks_ms}, 'none', '96 MT-16g: poll_timeout -> longest_wait_tracks_ms=none');
    is($r->{longest_wait_status_ms}, 'none', '96 MT-16g: poll_timeout -> longest_wait_status_ms=none');
    is($r->{block_end_ms}, 'none', '96 MT-16g: poll_timeout -> block_end_ms=none');
}

done_testing();
