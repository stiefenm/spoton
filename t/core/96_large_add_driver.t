#!/usr/bin/perl

# t/core/96_large_add_driver.t
#
# Phase 96.1 plan 07 (SC4, D-06): the offline test of tools/uat/large-add-driver.sh, the measurement
# driver of the Pi pause run (plan 96.1-08). Cell ids are '96.1 DRV-<n>'.
#
#   DRV-1 the OLD walk shape (a while-read loop fed by process substitution, a step that calls ssh)
#         walks 1 of 9 plan lines: the 96-09 defect, reproduced on purpose
#   DRV-2 the new walk walks all 9 lines in order although a step drains stdin; PLAN_WALKED_96_1
#   DRV-3 pi() calls ssh with -n and never reads the walk's stdin
#   DRV-4 a truncated plan: the walk returns 7 and says walked=5 of=9
#   DRV-5 each required parameter unset in turn: exit 2, named, no ssh
#   DRV-6 deny list (empty, blank, Pi on it by name or address), run root inside the repo (and the
#         sibling run root `<repo top>-messdaten/..` that is NOT inside it)
#   DRV-7 note_result: MEASURED, poll_timeout and cmd_unanswered are results, count_short on the after
#         build is 5, anything else 1 (repeat once)
#   DRV-8 a stretch cell raises formats.xml and player.playlist to INFO around its run and restores
#   DRV-9 a default cell sets no log level
#   DRV-10 CLOCK_96_1 per cell, RESULT_96_1 per result
#   DRV-11 check-order over the 16 labels of the plan, offline
#   DRV-12 the LMS helper: deny check before any connection, stdlib only, pref/debug/players calls
#   DRV-13 the tool run gets one --deny-host per entry and --poll-timeout-s
#   DRV-14 --before/--after resolve to commits, BUILDS_96_1 first, an unknown rev exits 2
#   DRV-15 deploy by commit with backup, stale-file removal, file-by-file check, restore (a local
#         directory plays the Pi)
#   DRV-16 run_segment: the cells per segment kind, repeat once at the end, 4 and 5
#
# No host is contacted: a stand-in `ssh` (first on PATH) logs its argv and drains stdin unless -n is
# among its arguments, exactly the behaviour that broke the 96-09 driver. Addresses used here are
# the documentation range 192.0.2.0/24.

use strict;
use warnings;
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Spec;
use Cwd qw(abs_path);

my $BASH = -x '/bin/bash' ? '/bin/bash' : (-x '/usr/bin/bash' ? '/usr/bin/bash' : '');
plan skip_all => 'bash is not available' unless $BASH;

my $ROOT   = abs_path(File::Spec->catdir(dirname(__FILE__), '..', '..'));
my $DRIVER = "$ROOT/tools/uat/large-add-driver.sh";

my $tmp = tempdir(CLEANUP => 1);
mkdir "$tmp/bin" or die "mkdir: $!";

sub spew {
    my ($path, $text, $mode) = @_;
    open(my $fh, '>', $path) or die "open $path: $!";
    print {$fh} $text;
    close($fh);
    chmod($mode, $path) if $mode;
    return $path;
}

sub slurp {
    my ($path) = @_;
    open(my $fh, '<', $path) or return '';
    local $/;
    my $t = <$fh>;
    close($fh);
    return defined $t ? $t : '';
}

# the stand-in ssh: log argv, drain stdin unless -n is an argument
spew("$tmp/bin/ssh", <<'EOS', 0755);
#!/bin/sh
echo "$*" >> "$SSH_LOG"
drain=1
for a in "$@"; do
  if [ "$a" = "-n" ]; then drain=0; fi
done
if [ "$drain" -eq 1 ]; then cat >/dev/null; fi
exit 0
EOS

my $SSH_LOG  = "$tmp/ssh.log";
my $EVIDENCE = "$tmp/evidence.txt";
my $REC      = "$tmp/rec.txt";

# run a bash script text with the stand-in ssh first on PATH; returns (exit, stdout, stderr)
sub run_bash {
    my ($script, %env) = @_;
    my $out = "$tmp/out.txt";
    my $err = "$tmp/err.txt";
    my $pid = fork();
    die "fork: $!" unless defined $pid;
    if ($pid == 0) {
        local %ENV = (
            %ENV,
            PATH           => "$tmp/bin:$ENV{PATH}",
            SSH_LOG        => $SSH_LOG,
            REC            => $REC,
            DRV_PI         => '192.0.2.10',
            DRV_SSH_USER   => 'drvuser',
            DRV_DENY_HOSTS => '192.0.2.5',
            DRV_PLAYER_MAC => '02:00:00:00:00:01',
            DRV_PI_MODEL   => 'Test Model',
            DRV_PLAYLIST   => 'Test List',
            DRV_PLAYLIST_COUNT => '3500',
            DRV_RUNROOT    => "$tmp/run",
            DRV_EVIDENCE   => $EVIDENCE,
            DRV_CACHE      => '/pi/cache',
            %env,
        );
        open(STDIN,  '<', '/dev/null') or exit(126);
        open(STDOUT, '>', $out)        or exit(126);
        open(STDERR, '>', $err)        or exit(126);
        exec($BASH, '-c', $script) or exit(127);
    }
    waitpid($pid, 0);
    return ($? >> 8, slurp($out), slurp($err));
}

sub nlines {
    my ($text) = @_;
    return scalar(grep { length } split /\n/, $text);
}

sub reset_logs {
    unlink($SSH_LOG, $EVIDENCE, $REC, "$REC.helper", "$REC.tool");
    system('rm', '-rf', "$tmp/run");
}

# ---------------------------------------------------------------------------
# DRV-1: the old walk shape loses 8 of 9 lines
# ---------------------------------------------------------------------------
{
    reset_logs();
    my $script = <<'EOS';
plan_table() { printf '%s\n' l1 l2 l3 l4 l5 l6 l7 l8 l9; }
step() { ssh -o BatchMode=yes drvuser@192.0.2.10 true; }
n=0
while read -r line; do
  step
  n=$((n + 1))
done < <(plan_table)
echo "walked=$n of=9"
EOS
    my ($rc, $out) = run_bash($script);
    is($rc, 0, '96.1 DRV-1: the old loop shape runs to its end');
    like($out, qr/^walked=1 of=9$/m, '96.1 DRV-1: the old shape walks 1 of 9 plan lines (a step drained stdin)');
}

# ---------------------------------------------------------------------------
# DRV-2: the new walk walks every line in order although a step drains stdin
# ---------------------------------------------------------------------------
my $PRELUDE = <<'EOS';
export DRV_LIB_ONLY=1
. "$DRIVER"
deploy_build()  { ssh -o BatchMode=yes drvuser@192.0.2.10 "deploy $1"; echo "DEPLOY $1" >> "$REC"; return 0; }
run_segment()   { ssh -o BatchMode=yes drvuser@192.0.2.10 "seg $1"; echo "SEGMENT $*" >> "$REC"; return 0; }
EOS

{
    reset_logs();
    my ($rc, $out, $err) = run_bash($PRELUDE . "walk_plan; echo \"rc=\$?\"\n", DRIVER => $DRIVER);
    like($out, qr/^rc=0$/m, '96.1 DRV-2: the walk returns 0 when every line was walked');
    my @want = (
        'DEPLOY before',
        'SEGMENT 1 before 2500 default',
        'DEPLOY after',
        'SEGMENT 2 after 2500 default',
        'SEGMENT 3 after 3500 default',
        'DEPLOY before',
        'SEGMENT 4 before 3500 default',
        'SEGMENT 5 before 2500 stretch',
        'SEGMENT 6 before 3500 stretch',
    );
    is_deeply([split /\n/, slurp($REC)], \@want, '96.1 DRV-2: all 9 steps ran, in plan order');
    like(slurp($EVIDENCE), qr/^PLAN_WALKED_96_1 walked=9 of=9 rc=0 at=\d{4}-\d\d-\d\dT\S+$/m,
        '96.1 DRV-2: PLAN_WALKED_96_1 walked=9 of=9 rc=0');
    is(nlines(slurp($SSH_LOG)), 9, '96.1 DRV-2: the draining stand-in ssh was called once per step');
}

# ---------------------------------------------------------------------------
# DRV-3: pi() uses ssh -n and never reads the caller's stdin
# ---------------------------------------------------------------------------
{
    reset_logs();
    my $script = <<'EOS';
export DRV_LIB_ONLY=1
. "$DRIVER"
printf 'a\nb\n' | { pi true; echo "after-pi: $(cat | tr '\n' ,)"; }
EOS
    my ($rc, $out) = run_bash($script, DRIVER => $DRIVER);
    my $log = slurp($SSH_LOG);
    like($log, qr/^-n -o BatchMode=yes -o ConnectTimeout=10 drvuser\@192\.0\.2\.10 true$/m,
        '96.1 DRV-3: pi() calls ssh -n with BatchMode, ConnectTimeout and user@host');
    like($out, qr/^after-pi: a,b,$/m, '96.1 DRV-3: pi() left the caller\'s stdin unread');
    is(nlines($log), 1, '96.1 DRV-3: one ssh call for one pi() call');
}

# ---------------------------------------------------------------------------
# DRV-4: a truncated plan never exits 0
# ---------------------------------------------------------------------------
{
    reset_logs();
    my $script = $PRELUDE . <<'EOS';
plan_table() { printf '%s\n' 'DEPLOY before' 'SEGMENT 1 build=before limit=2500 logs=default' 'DEPLOY after' \
  'SEGMENT 2 build=after limit=2500 logs=default' 'SEGMENT 3 build=after limit=3500 logs=default'; }
walk_plan; echo "rc=$?"
EOS
    my ($rc, $out) = run_bash($script, DRIVER => $DRIVER);
    like($out, qr/^rc=7$/m, '96.1 DRV-4: a plan walked short returns 7');
    like(slurp($EVIDENCE), qr/^PLAN_WALKED_96_1 walked=5 of=9 rc=7 at=\S+$/m,
        '96.1 DRV-4: PLAN_WALKED_96_1 walked=5 of=9 rc=7');
    is(nlines(slurp($REC)), 5, '96.1 DRV-4: the 5 lines that exist were run');
}


# ===========================================================================
# plan 96.1-07 task 2: the run itself
# ===========================================================================
my @PARAMS = qw(DRV_PI DRV_SSH_USER DRV_DENY_HOSTS DRV_PLAYER_MAC DRV_PI_MODEL DRV_PLAYLIST
                DRV_PLAYLIST_COUNT DRV_RUNROOT DRV_EVIDENCE DRV_CACHE);

# recorders: the helper and the measuring tool the driver is pointed at (DRV_HELPER, DRV_TOOL)
spew("$tmp/bin/helper-rec", <<'EOS', 0755);
#!/bin/bash
# logs the subcommand and its positional arguments to $REC, the whole argv to $REC.helper
args=()
for a in "$@"; do case $a in --*) break;; esac; args+=("$a"); done
echo "H ${args[*]}" >> "$REC"
echo "$*" >> "$REC.helper"
LVL_DIR=${LVL_DIR:-/nonexistent}
case "$1" in
  debug-get) if [ -f "$LVL_DIR/$2" ]; then cat "$LVL_DIR/$2"; else echo WARN; fi;;
  debug-set) mkdir -p "$LVL_DIR"
             if [ "${LVL_IGNORE_SET:-}" != "$2" ]; then echo "$3" > "$LVL_DIR/$2"; fi;;
  version) echo 9.1.1;;
  players) echo 1;;
  pref) echo "${3:-1}";;
  idle) echo "IDLE_BASELINE_96_1 n=40 p50_ms=10 max_ms=20";;
  *) echo "$1=ok";;
esac
exit 0
EOS

spew("$tmp/bin/tool-rec", <<'EOS', 0755);
#!/bin/bash
# the measuring tool: `run` writes a canned result.txt into --out, the other verbs answer minimally
echo "T $1" >> "$REC"
echo "$*" >> "$REC.tool"
case "$1" in
  run)
    label=""; out=""
    while [ $# -gt 0 ]; do
      case $1 in --case) label=$2; shift 2;; --out) out=$2; shift 2;; *) shift;; esac
    done
    line="RESULT case=$label op=play source=spoton verdict=${TOOL_VERDICT:-MEASURED} reason=${TOOL_REASON:-none} expect=2500 final_count=2500 longest_wait_ms=1234"
    echo "$line" > "$out/result.txt"
    echo "$line"
    exit 0;;
  resolve) echo "RESOLVED item_id=1 name=x count=${FAKE_COUNT:-3500}"; exit 0;;
  *) exit 0;;
esac
EOS

# stubs of the rig-touching functions for the cell tests (prepare is rig preparation, not under test)
my $CELL_PRELUDE = <<'EOS';
export DRV_LIB_ONLY=1
export DRV_HELPER="$HELPER" DRV_TOOL="$TOOLREC"
. "$DRIVER"
prepare() { return 0; }
pi() { case "$*" in *"wc -l"*) echo 100;; *Time::HiRes*) echo 1700000000500;; *) :;; esac; return 0; }
EOS
my %CELLENV = (DRIVER => $DRIVER, HELPER => "$tmp/bin/helper-rec", TOOLREC => "$tmp/bin/tool-rec", LVL_DIR => "$tmp/lvl");

# ---------------------------------------------------------------------------
# DRV-5: each required parameter unset in turn
# ---------------------------------------------------------------------------
{
    reset_logs();
    for my $p (@PARAMS) {
        my ($rc, $out, $err) = run_bash("bash \"\$DRIVER\" probe", DRIVER => $DRIVER, $p => '');
        is($rc, 2, "96.1 DRV-5: $p unset -> exit 2");
        like($err, qr/\b\Q$p\E\b/, "96.1 DRV-5: the message names $p");
    }
    ok(!-e $SSH_LOG, '96.1 DRV-5: no ssh was made for any refused parameter set');
}

# ---------------------------------------------------------------------------
# DRV-6: deny list and run root
# ---------------------------------------------------------------------------
{
    reset_logs();
    my ($rc, $out, $err) = run_bash("bash \"\$DRIVER\" probe", DRIVER => $DRIVER, DRV_DENY_HOSTS => '   ');
    is($rc, 2, '96.1 DRV-6: a blank deny list -> exit 2');
    like($err, qr/DRV_DENY_HOSTS/, '96.1 DRV-6: the blank deny list is named');
    ($rc, $out, $err) = run_bash("bash \"\$DRIVER\" probe", DRIVER => $DRIVER, DRV_PI => '192.0.2.5', DRV_DENY_HOSTS => '192.0.2.4 192.0.2.5');
    is($rc, 2, '96.1 DRV-6: DRV_PI equal to a deny entry -> exit 2');
    like($err, qr/deny/i, '96.1 DRV-6: the refusal says deny');
    ($rc, $out, $err) = run_bash("bash \"\$DRIVER\" probe", DRIVER => $DRIVER, DRV_PI => 'localhost', DRV_DENY_HOSTS => '127.0.0.1');
    is($rc, 2, '96.1 DRV-6: DRV_PI resolving to an address of a deny entry -> exit 2');
    ($rc, $out, $err) = run_bash("bash \"\$DRIVER\" probe", DRIVER => $DRIVER, DRV_RUNROOT => "$ROOT/drv6-inside");
    is($rc, 2, '96.1 DRV-6: DRV_RUNROOT inside the repo -> exit 2');
    like($err, qr/DRV_RUNROOT/, '96.1 DRV-6: the run root is named');
    ok(!-e $SSH_LOG, '96.1 DRV-6: none of these made an ssh call');

    # the guard function called directly: the sibling whose path starts with the repo path as a string
    my $chk = "export DRV_LIB_ONLY=1; . \"\$DRIVER\"; check_params; echo \"rc=\$?\"";
    ($rc, $out) = run_bash($chk, DRIVER => $DRIVER, DRV_RUNROOT => "$ROOT-messdaten/drv6");
    like($out, qr/^rc=0$/m, '96.1 DRV-6 sibling: <repo top>-messdaten/drv6 is not inside the repo');
    ($rc, $out) = run_bash($chk, DRIVER => $DRIVER, DRV_RUNROOT => "$ROOT/drv6");
    like($out, qr/^rc=2$/m, '96.1 DRV-6 sibling: <repo top>/drv6 is inside the repo');
    ($rc, $out) = run_bash($chk, DRIVER => $DRIVER, DRV_RUNROOT => "$ROOT/tools/../drv6");
    like($out, qr/^rc=2$/m, '96.1 DRV-6 sibling: a .. spelling is resolved before the comparison');
    ok(!-e "$ROOT-messdaten/drv6" && !-e "$ROOT/drv6", '96.1 DRV-6 sibling: neither directory was created');
}

# ---------------------------------------------------------------------------
# DRV-7: note_result
# ---------------------------------------------------------------------------
{
    reset_logs();
    my @cases = (
        ['c1', 'MEASURED',   'none',            'before', 0],
        ['c2', 'INCOMPLETE', 'poll_timeout',    'before', 0],
        ['c3', 'INCOMPLETE', 'cmd_unanswered',  'before', 0],
        ['c4', 'INCOMPLETE', 'count_short',     'after',  5],
        ['c5', 'INCOMPLETE', 'no_first_audio',  'before', 1],
        ['c6', 'INCOMPLETE', 'count_short',     'before', 1],
    );
    my $script = $CELL_PRELUDE . "mkdir -p \"\$DRV_RUNROOT\"\n";
    for my $c (@cases) {
        my ($cell, $v, $r, $build, $want) = @$c;
        $script .= "d=\"\$DRV_RUNROOT/W1/S1/$cell-r1\"; mkdir -p \"\$d\"\n"
                 . "echo 'RESULT case=$cell-r1 op=play source=spoton verdict=$v reason=$r expect=2500 final_count=10' > \"\$d/result.txt\"\n"
                 . "note_result 1 $cell 1 $build default; echo \"$cell rc=\$?\"\n";
    }
    my ($rc, $out) = run_bash($script, %CELLENV);
    for my $c (@cases) {
        my ($cell, $v, $r, $build, $want) = @$c;
        like($out, qr/^$cell rc=$want$/m, "96.1 DRV-7: $v $r on the $build build -> $want");
    }
    like(slurp($EVIDENCE), qr/^RESULT_96_1 build=before seg=1 logs=default dir=\S+\/W1\/S1\/c2-r1 RESULT case=c2-r1 .* reason=poll_timeout /m,
        '96.1 DRV-7: the poll_timeout run is recorded as a result line');
}

# ---------------------------------------------------------------------------
# DRV-8, DRV-9, DRV-10, DRV-13: one cell
# ---------------------------------------------------------------------------
{
    reset_logs();
    system('rm', '-rf', "$tmp/lvl");
    my $cell = 'L2500-cold-spoton-play-p1';
    my ($rc, $out, $err) = run_bash($CELL_PRELUDE . "one_run 5 stretch $cell 1; echo \"rc=\$?\"\n", %CELLENV);
    like($out, qr/^rc=0$/m, '96.1 DRV-8: the stretch cell ran');
    my @seq = grep { /^(H debug-|T run)/ } split /\n/, slurp($REC);
    is_deeply(\@seq, [
        'H debug-get formats.xml', 'H debug-get player.playlist',
        'H debug-set formats.xml INFO', 'H debug-set player.playlist INFO',
        'H debug-get formats.xml', 'H debug-get player.playlist',
        'T run',
        'H debug-set formats.xml WARN', 'H debug-set player.playlist WARN',
        'H debug-get formats.xml', 'H debug-get player.playlist',
    ], '96.1 DRV-8: read, raise to INFO, read back, measure, restore the values read before, read back');
    like(slurp($EVIDENCE), qr/^LOGLEVELS_96_1 seg=5 case=\Q$cell\E-r1 set=formats\.xml:INFO,player\.playlist:INFO restored=ok at=\S+$/m,
        '96.1 DRV-8: the LOGLEVELS_96_1 line');
    is(slurp("$tmp/lvl/formats.xml"), "WARN\n", '96.1 DRV-8: formats.xml is back at its old level');

    # a read-back that differs stops the segment
    reset_logs();
    system('rm', '-rf', "$tmp/lvl");
    ($rc, $out, $err) = run_bash($CELL_PRELUDE . "one_run 5 stretch $cell 1; echo \"rc=\$?\"\n", %CELLENV, LVL_IGNORE_SET => 'player.playlist');
    like($out, qr/^rc=9$/m, '96.1 DRV-8: a level that does not read back INFO stops the cell (9)');
    unlike(slurp($REC), qr/^T run$/m, '96.1 DRV-8: and the measuring run never started');

    # DRV-9: a default cell sets no level
    reset_logs();
    ($rc, $out, $err) = run_bash($CELL_PRELUDE . "one_run 1 default L2500-cold-spoton-add-p1 1; echo \"rc=\$?\"\n", %CELLENV);
    like($out, qr/^rc=0$/m, '96.1 DRV-9: the default cell ran');
    like(slurp($REC), qr/^T run$/m, '96.1 DRV-9: it measured');
    unlike(slurp($REC), qr/debug-/, '96.1 DRV-9: it touched no log level');
    unlike(slurp($EVIDENCE), qr/LOGLEVELS_96_1/, '96.1 DRV-9: and wrote no LOGLEVELS line');

    # DRV-10: clock sample and result line
    like(slurp($EVIDENCE), qr/^CLOCK_96_1 seg=1 case=L2500-cold-spoton-add-p1-r1 offset_ms=-?\d+ rtt_ms=\d+$/m,
        '96.1 DRV-10: CLOCK_96_1 per cell from the remote clock');
    ($rc, $out) = run_bash($CELL_PRELUDE . "one_run 1 default L2500-cold-spoton-add-p1 1; note_result 1 L2500-cold-spoton-add-p1 1 before default; echo \"rc=\$?\"\n", %CELLENV);
    like(slurp($EVIDENCE), qr/^RESULT_96_1 build=before seg=1 logs=default dir=\S+\/W1\/S1\/L2500-cold-spoton-add-p1-r1 RESULT case=L2500-cold-spoton-add-p1-r1 op=play source=spoton verdict=MEASURED /m,
        '96.1 DRV-10: RESULT_96_1 carries build, seg, logs, dir and the tool\'s RESULT line verbatim');

    # DRV-13: the deny list and the poll timeout reach the tool
    reset_logs();
    ($rc, $out) = run_bash($CELL_PRELUDE . "one_run 1 default L2500-cold-spoton-add-p1 1\n", %CELLENV,
        DRV_DENY_HOSTS => '192.0.2.5 192.0.2.6', DRV_POLL_TIMEOUT_S => '45');
    my ($runline) = grep { /^run / } split /\n/, slurp("$REC.tool");
    $runline //= '';
    like($runline, qr/--deny-host 192\.0\.2\.5 --deny-host 192\.0\.2\.6/, '96.1 DRV-13: one --deny-host per DRV_DENY_HOSTS entry');
    like($runline, qr/--poll-timeout-s 45\b/, '96.1 DRV-13: --poll-timeout-s is passed');
    like($runline, qr/--case L2500-cold-spoton-add-p1-r1 --op add --source spoton --name Test List --count 3500/,
        '96.1 DRV-13: case, op, source, playlist name and count come from the cell and the parameters');
}

# ---------------------------------------------------------------------------
# DRV-11: check-order over the 16 labels
# ---------------------------------------------------------------------------
{
    reset_logs();
    my ($rc, $out, $err) = run_bash("bash \"\$DRIVER\" check-order", DRIVER => $DRIVER);
    is($rc, 0, '96.1 DRV-11: check-order exits 0');
    like($out, qr/^ORDER_CHECK=PASS cells=16$/m, '96.1 DRV-11: ORDER_CHECK=PASS cells=16 offline');
    ok(!-e $SSH_LOG, '96.1 DRV-11: no ssh');
    ($rc, $out) = run_bash("export DRV_LIB_ONLY=1; . \"\$DRIVER\"; plan_labels | head -3; plan_labels | wc -l", DRIVER => $DRIVER);
    like($out, qr/\AL2500-cold-spoton-add-p1\nL2500-cold-spoton-play-p1\nL2500-warm-spoton-play-p1\n16\n\z/,
        '96.1 DRV-11: the labels come from the plan table in run order (16)');
}

# ---------------------------------------------------------------------------
# DRV-12: the LMS helper
# ---------------------------------------------------------------------------
{
    my $HELPER = "$ROOT/tools/uat/large-add-driver-lms.py";
    ok(-f $HELPER, '96.1 DRV-12: the helper exists');
    my $py = system('python3', '-I', '-c', 'import ast,sys; ast.parse(open(sys.argv[1]).read())', $HELPER) == 0 ? 1 : 0;
    ok($py, '96.1 DRV-12: the helper parses as Python 3');
    my $std = system('python3', '-I', '-c', <<'PY', $HELPER) == 0 ? 1 : 0;
import ast, sys
mods = set()
for n in ast.walk(ast.parse(open(sys.argv[1]).read())):
    if isinstance(n, ast.Import):
        mods |= {a.name.split('.')[0] for a in n.names}
    elif isinstance(n, ast.ImportFrom) and n.level == 0:
        mods.add((n.module or '').split('.')[0])
bad = sorted(m for m in mods if m not in sys.stdlib_module_names)
sys.exit(1 if bad else 0)
PY
    ok($std, '96.1 DRV-12: the helper imports only the standard library');

    # a fake LMS on 127.0.0.1: answers one JSON-RPC request per connection, logs the request bodies
    require IO::Socket::INET;
    my $lsn = IO::Socket::INET->new(Listen => 5, LocalAddr => '127.0.0.1', LocalPort => 0, Proto => 'tcp', ReuseAddr => 1)
        or die "listen: $!";
    my $port = $lsn->sockport;
    my $bodies = "$tmp/lms-bodies.txt";
    unlink $bodies;
    my $kid = fork();
    die "fork: $!" unless defined $kid;
    if ($kid == 0) {
        $SIG{PIPE} = 'IGNORE';
        while (my $c = $lsn->accept) {
            my ($len, $h) = (0, '');
            while (defined(my $l = <$c>)) {
                last if $l =~ /^\r?\n$/;
                $len = $1 if $l =~ /^content-length:\s*(\d+)/i;
            }
            my $body = '';
            read($c, $body, $len) if $len;
            if (open(my $fh, '>>', $bodies)) { print {$fh} "$body\n"; close($fh); }
            my $res = '{}';
            if    ($body =~ /serverstatus/)  { $res = '{"players_loop":[{"playerid":"02:00:00:00:00:01","connected":1}],"count":1}'; }
            elsif ($body =~ /"version"/)     { $res = '{"_version":"9.1.1"}'; }
            elsif ($body =~ /"pref"/)        { $res = '{"_p2":"2500"}'; }
            elsif ($body =~ /"debug"[^\]]*"\?"/) { $res = '{"_value":"INFO"}'; }
            my $json = '{"id":1,"method":"slim.request","params":[],"result":' . $res . '}';
            print {$c} "HTTP/1.0 200 OK\r\nContent-Type: application/json\r\nContent-Length: " . length($json) . "\r\n\r\n$json";
            close($c);
        }
        exit 0;
    }
    close($lsn);
    my $url = "http://127.0.0.1:$port/jsonrpc.js";
    my $helper = sub { my ($args) = @_; run_bash("python3 -I \"\$HELPER\" $args", HELPER => $HELPER); };

    # control: without a deny entry the helper does talk to the LMS
    my ($rc, $out) = $helper->("players --lms-url $url --player 02:00:00:00:00:01");
    is($rc, 0, '96.1 DRV-12: control, players against the fake LMS exits 0');
    like($out, qr/^1$/m, '96.1 DRV-12: control, the one player is counted');
    ($rc, $out) = $helper->("pref maxPlaylistLength --lms-url $url");
    like($out, qr/^2500$/m, '96.1 DRV-12: pref reads one named key');
    ($rc, $out) = $helper->("debug-get formats.xml --lms-url $url");
    like($out, qr/^INFO$/m, '96.1 DRV-12: debug-get prints the level');
    ($rc) = $helper->("debug-set player.playlist INFO --lms-url $url");
    is($rc, 0, '96.1 DRV-12: debug-set exits 0');
    ($rc, $out) = $helper->("version --lms-url $url");
    like($out, qr/^9\.1\.1$/m, '96.1 DRV-12: version');
    my $sent = slurp($bodies);
    like($sent, qr/\["debug", "player\.playlist", "INFO"\]/, '96.1 DRV-12: debug-set sent the debug command with the level');
    like($sent, qr/\["pref", "maxPlaylistLength", "\?"\]/, '96.1 DRV-12: pref sent one named key');
    ($rc, $out, my $err) = $helper->("pref SomeOtherKey --lms-url $url");
    is($rc, 2, '96.1 DRV-12: a pref outside the two the driver needs is refused');
    ($rc, $out, $err) = $helper->("debug-set formats.xml LOUD --lms-url $url");
    is($rc, 2, '96.1 DRV-12: a level LMS does not know is refused');

    # the deny checks: exit 2 and nothing arrives at the (still listening) fake LMS
    unlink $bodies;
    for my $t (
        ["the host text",          "--lms-url $url --deny-host 127.0.0.1"],
        ["a name that resolves to it", "--lms-url $url --deny-host localhost"],
        ["an IPv6 literal",        "--lms-url http://[::1]:$port/jsonrpc.js --deny-host ::1"],
        ["an IPv6 literal, other spelling", "--lms-url http://[::1]:$port/jsonrpc.js --deny-host 0:0:0:0:0:0:0:1"],
    ) {
        my ($label, $a) = @$t;
        ($rc, $out, $err) = $helper->("players --player 02:00:00:00:00:01 $a");
        is($rc, 2, "96.1 DRV-12: a denied host ($label) -> exit 2");
        like($err, qr/REFUSED/, "96.1 DRV-12: ($label) the refusal is spoken");
    }
    ok(!-e $bodies, '96.1 DRV-12: no request reached the fake LMS on a denied host');
    kill 'TERM', $kid;
    waitpid($kid, 0);
}

# ---------------------------------------------------------------------------
# DRV-14: builds
# ---------------------------------------------------------------------------
my $REPO_S = "$tmp/repo";
{
    mkdir $REPO_S;
    my $g = sub { system('git', '-C', $REPO_S, '-c', 'user.name=t', '-c', 'user.email=t@example.invalid', '-c', 'commit.gpgsign=false', @_) == 0 or die "git @_ failed" };
    system('git', 'init', '-q', $REPO_S) == 0 or die 'git init';
    mkdir "$REPO_S/Plugins"; mkdir "$REPO_S/Plugins/SpotOn"; mkdir "$REPO_S/Plugins/SpotOn/lib";
    spew("$REPO_S/Plugins/SpotOn/install.xml", "<plugin><version>1.0</version><module>Plugins::SpotOn::Plugin</module></plugin>\n");
    spew("$REPO_S/Plugins/SpotOn/a.pm", "package A; 1; # v1\n");
    spew("$REPO_S/Plugins/SpotOn/lib/b.pm", "package B; 1;\n");
    $g->('add', '-A'); $g->('commit', '-q', '-m', 'A');
    $g->('tag', 'revA');
    spew("$REPO_S/Plugins/SpotOn/a.pm", "package A; 1; # v2\n");
    unlink "$REPO_S/Plugins/SpotOn/lib/b.pm";
    spew("$REPO_S/Plugins/SpotOn/lib/c.pm", "package C; 1;\n");
    $g->('add', '-A'); $g->('commit', '-q', '-m', 'B');
    $g->('tag', 'revB');

    reset_logs();
    my ($rc, $out, $err) = run_bash("bash \"\$DRIVER\" run --before revA --after no-such-rev", DRIVER => $DRIVER, DRV_REPO => $REPO_S);
    is($rc, 2, '96.1 DRV-14: an unknown --after rev exits 2');
    ($rc, $out, $err) = run_bash("bash \"\$DRIVER\" run --before no-such-rev --after revB", DRIVER => $DRIVER, DRV_REPO => $REPO_S);
    is($rc, 2, '96.1 DRV-14: an unknown --before rev exits 2');
    ($rc, $out, $err) = run_bash("bash \"\$DRIVER\" run --before revA", DRIVER => $DRIVER, DRV_REPO => $REPO_S);
    is($rc, 2, '96.1 DRV-14: a missing --after exits 2');
    ok(!-e $SSH_LOG && !-e $EVIDENCE, '96.1 DRV-14: no ssh and no evidence line before the revs are known');

    ($rc, $out, $err) = run_bash("export DRV_LIB_ONLY=1; . \"\$DRIVER\"; resolve_builds revA revB; echo \"rc=\$? \$BUILD_BEFORE \$BUILD_AFTER\"",
        DRIVER => $DRIVER, DRV_REPO => $REPO_S);
    like($out, qr/^rc=0 [0-9a-f]{40} [0-9a-f]{40}$/m, '96.1 DRV-14: both revs resolve to 40-hex commits');
    like(slurp($EVIDENCE), qr/^BUILDS_96_1 before=[0-9a-f]{40} after=[0-9a-f]{40} at=\S+$/m, '96.1 DRV-14: BUILDS_96_1 line');
}

# ---------------------------------------------------------------------------
# DRV-15: deploy by commit, backup, stale files, restore (a local directory plays the Pi)
# ---------------------------------------------------------------------------
{
    reset_logs();
    my $pitree = "$tmp/pi/cache/InstalledPlugins/grp/SpotOn";
    system('mkdir', '-p', "$pitree/lib", "$pitree/Bin") == 0 or die;
    spew("$pitree/install.xml", "<plugin><version>1.0</version><module>Plugins::SpotOn::Plugin</module></plugin>\n");
    spew("$pitree/a.pm", "package A; 1; # v1\n");
    spew("$pitree/lib/b.pm", "package B; 1;\n");
    spew("$pitree/Bin/extra", "binary not in git\n");

    my $local = <<'EOS';
export DRV_LIB_ONLY=1
. "$DRIVER"
pi() { sh -c "$1"; }
pi_feed() { local f=$1; shift; sh -c "$*" < "$f"; }
pi_ready() { return 0; }
lms_stop() { echo "lms_stop" >> "$REC"; return 0; }
lms_start() { echo "lms_start" >> "$REC"; return 0; }
resolve_builds revA revB >/dev/null
tree() { (cd "$DRV_CACHE/InstalledPlugins/grp/SpotOn" && find . -type f | LC_ALL=C sort | while read -r f; do sha256sum "$f"; done | sha256sum | cut -c1-16); }
EOS
    my %E = (DRIVER => $DRIVER, DRV_REPO => $REPO_S, DRV_CACHE => "$tmp/pi/cache", REC => $REC);
    my $step = sub { my ($body) = @_; return run_bash($local . $body, %E); };
    my $files_of = sub { my ($t) = @_; my $o = `cd '$t' && find . -type f | LC_ALL=C sort`; return $o; };

    my ($rc, $out, $err) = $step->("deploy_build before; echo \"rc=\$?\"");
    like($out, qr/^rc=0$/m, '96.1 DRV-15: deploy before -> 0');
    my $ev = slurp($EVIDENCE);
    like($ev, qr/^BACKUP_96_1 path=\S+ sha256=[0-9a-f]{64} files=4 at=\S+$/m, '96.1 DRV-15: the one-time backup line (4 files incl. the binary)');
    like($ev, qr/^DEPLOY_96_1 build=before commit=[0-9a-f]{40} files=3 mismatched=0 at=\S+$/m, '96.1 DRV-15: DEPLOY_96_1 files=3 mismatched=0');
    ok(-f "$tmp/pi/cache/spoton-96-1-backup.tar", '96.1 DRV-15: the backup tar is in the cache directory');
    ok(-f "$pitree/Bin/extra", '96.1 DRV-15: a file the commit does not carry stays');
    like(slurp($REC), qr/lms_stop\nlms_start\n/, '96.1 DRV-15: LMS stopped for the deploy and started after it');

    # deploy the after build in the same process: b.pm goes away, c.pm and a v2 come
    ($rc, $out) = $step->("deploy_build before >/dev/null; deploy_build after; echo \"rc=\$?\"");
    like($out, qr/^rc=0$/m, '96.1 DRV-15: deploy after -> 0');
    ok(!-e "$pitree/lib/b.pm" && -f "$pitree/lib/c.pm", '96.1 DRV-15: the file only the old build carried is gone, the new one is there');
    like(slurp("$pitree/a.pm"), qr/# v2/, '96.1 DRV-15: a carried file has the new content');
    my @dep = grep { /^DEPLOY_96_1 build=after / } split /\n/, slurp($EVIDENCE);
    like($dep[0] // '', qr/files=3 mismatched=0 /, '96.1 DRV-15: the after deploy checks clean');

    # after then before in one process: the stale c.pm is removed again
    ($rc, $out) = $step->("deploy_build after >/dev/null; deploy_build before; echo \"rc=\$?\"");
    ok(-f "$pitree/lib/b.pm" && !-e "$pitree/lib/c.pm", '96.1 DRV-15: going back removes the file the other build added');
    my $backups = () = slurp($EVIDENCE) =~ /^BACKUP_96_1 /mg;
    cmp_ok($backups, '>=', 1, '96.1 DRV-15: backup lines exist');

    # a deploy whose upload does nothing is caught by the file-by-file check
    spew("$pitree/a.pm", "tampered\n");
    ($rc, $out) = $step->("pi_feed() { return 0; }; deploy_build after; echo \"rc=\$?\"");
    like($out, qr/^rc=6$/m, '96.1 DRV-15: an upload that did not land -> deploy returns 6');
    like(slurp($EVIDENCE), qr/^DEPLOY_96_1 build=after commit=[0-9a-f]{40} files=3 mismatched=[1-9]/m, '96.1 DRV-15: and DEPLOY_96_1 shows mismatched > 0');

    # restore puts the backed-up tree back, byte for byte
    ($rc, $out) = $step->("restore_backup; echo \"rc=\$?\"");
    like($out, qr/^rc=0$/m, '96.1 DRV-15: restore -> 0');
    like(slurp($EVIDENCE), qr/^RESTORE_96_1 files=4 mismatched=0 at=\S+$/m, '96.1 DRV-15: RESTORE_96_1 files=4 mismatched=0');
    is(slurp("$pitree/a.pm"), "package A; 1; # v1\n", '96.1 DRV-15: the original content is back');
    is(slurp("$pitree/Bin/extra"), "binary not in git\n", '96.1 DRV-15: the extra file is back');
    is($files_of->($pitree), "./Bin/extra\n./a.pm\n./install.xml\n./lib/b.pm\n", '96.1 DRV-15: exactly the original file set');
}

# ---------------------------------------------------------------------------
# DRV-16: run_segment control flow (one_run replaced by a canned recorder)
# ---------------------------------------------------------------------------
{
    my $seg = <<'EOS';
export DRV_LIB_ONLY=1
. "$DRIVER"
declare -A OUTCOME=()
one_run() { # seg logs cell k
  local d="$DRV_RUNROOT/$DRV_WINDOW/S$1/$3-r$4" key="$3-r$4" v=MEASURED r=none
  echo "RUN $3 r$4" >> "$REC"
  [ -n "${OUTCOME[$key]:-}" ] && read -r v r <<< "${OUTCOME[$key]}"
  mkdir -p "$d"
  echo "RESULT case=$key op=play source=spoton verdict=$v reason=$r expect=1 final_count=1" > "$d/result.txt"
  return 0
}
EOS
    reset_logs();
    my ($rc, $out) = run_bash($seg . "run_segment 1 before 2500 default; echo \"rc=\$?\"", DRIVER => $DRIVER);
    like($out, qr/^rc=0$/m, '96.1 DRV-16: a clean default segment -> 0');
    is_deeply([split /\n/, slurp($REC)], [
        'RUN L2500-cold-spoton-add-p1 r1', 'RUN L2500-cold-spoton-play-p1 r1', 'RUN L2500-warm-spoton-play-p1 r1',
    ], '96.1 DRV-16: a default segment runs add, cold play, warm play');

    reset_logs();
    ($rc, $out) = run_bash($seg . "run_segment 5 before 3500 stretch; echo \"rc=\$?\"", DRIVER => $DRIVER);
    is_deeply([split /\n/, slurp($REC)], [
        'RUN L3500-cold-spoton-play-p1 r1', 'RUN L3500-warm-spoton-play-p1 r1',
    ], '96.1 DRV-16: a stretch segment runs the two play cells only');

    reset_logs();
    ($rc, $out) = run_bash($seg . 'OUTCOME[L2500-cold-spoton-play-p1-r1]="INCOMPLETE no_first_audio"; run_segment 1 before 2500 default; echo "rc=$?"', DRIVER => $DRIVER);
    like($out, qr/^rc=0$/m, '96.1 DRV-16: an aborted cell repeated once and measured -> 0');
    is((split /\n/, slurp($REC))[-1], 'RUN L2500-cold-spoton-play-p1 r2', '96.1 DRV-16: the repeat comes at the end of the segment');

    reset_logs();
    ($rc, $out) = run_bash($seg . 'OUTCOME[L2500-cold-spoton-play-p1-r1]="INCOMPLETE no_first_audio"; OUTCOME[L2500-cold-spoton-play-p1-r2]="INCOMPLETE no_first_audio"; run_segment 1 before 2500 default; echo "rc=$?"', DRIVER => $DRIVER);
    like($out, qr/^rc=4$/m, '96.1 DRV-16: a cell aborted twice -> 4');

    reset_logs();
    ($rc, $out) = run_bash($seg . 'OUTCOME[L2500-cold-spoton-play-p1-r1]="INCOMPLETE count_short"; run_segment 2 after 2500 default; echo "rc=$?"', DRIVER => $DRIVER);
    like($out, qr/^rc=5$/m, '96.1 DRV-16: count_short on the after build -> 5');
    unlike(slurp($REC), qr/ r2$/m, '96.1 DRV-16: and nothing is repeated');

    reset_logs();
    ($rc, $out) = run_bash($seg . 'OUTCOME[L2500-cold-spoton-play-p1-r1]="INCOMPLETE poll_timeout"; run_segment 1 before 2500 default; echo "rc=$?"', DRIVER => $DRIVER);
    like($out, qr/^rc=0$/m, '96.1 DRV-16: a poll_timeout cell is a result, not repeated');
    unlike(slurp($REC), qr/ r2$/m, '96.1 DRV-16: no repeat for poll_timeout (D-07)');
}

done_testing();
