#!/usr/bin/perl
use strict;
use warnings;
use Test::More;
use File::Basename qw(dirname);
use Cwd qw(abs_path);
use File::Temp;

# 79-06: the release workflow text is asserted in public CI (no LMS modules,
# no rig). Pure Perl plus system awk.
#
#   - the release step derives its prerelease flag from the tag name (D-13)
#   - the workflow's OWN changelog awk, extracted from the workflow file and
#     run on a fixture CHANGELOG, finds exactly the section of the tag

# Resolve project root (t/<group>/x.t sits two levels below it).
# Wrong depth must die, never skip (84-09: a silent skip-all reads as green).
my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

# RELEASE_WORKFLOW_FILE lets a dry run point the test at an archived workflow
# text (MUST-FAIL check against the cbcee5fb text).
my $workflow_file = $ENV{RELEASE_WORKFLOW_FILE} || "$project_dir/.github/workflows/build-librespot.yml";
die "workflow file missing: $workflow_file" unless -f $workflow_file;

sub slurp {
    my ($file) = @_;
    open(my $fh, '<', $file) or die "Cannot open $file: $!";
    local $/;
    my $c = <$fh>;
    close($fh);
    return $c;
}

my $workflow = slurp($workflow_file);
my @wf_lines = split /\n/, $workflow;

# ---------------------------------------------------------------------------
# Task 1: prerelease flag
# ---------------------------------------------------------------------------

# The step "Create GitHub Release": from its name line to the next step or job.
my @release_step;
{
    my $in = 0;
    for my $l (@wf_lines) {
        if ($l =~ /^\s*- name: Create GitHub Release\s*$/) { $in = 1; next; }
        if ($in && $l =~ /^\s*- name:/) { last; }
        if ($in && $l =~ /^  \S/)       { last; }
        push @release_step, $l if $in;
    }
}
ok(scalar(@release_step) > 0, 'release step "Create GitHub Release" found');

my ($prerelease_line) = grep { /^\s*prerelease:/ } @release_step;
ok(defined $prerelease_line, 'release step has a prerelease: line');
$prerelease_line //= '';

like($prerelease_line, qr/\$\{\{.*github\.ref_name.*\}\}/,
    'prerelease: is an expression on github.ref_name (not a hard-coded value)');
for my $marker ('-', 'beta', 'rc') {
    like($prerelease_line, qr/contains\(github\.ref_name,\s*'\Q$marker\E'\)/,
        "prerelease expression covers the marker '$marker'");
}
unlike($prerelease_line, qr/prerelease:\s*(true|false)\s*$/,
    'prerelease: is not a literal true/false');

# ---------------------------------------------------------------------------
# Task 1: the workflow's own changelog awk
# ---------------------------------------------------------------------------

my @awk_prog;
{
    my $in = 0;
    for my $l (@wf_lines) {
        if (!$in && $l =~ /NOTES=\$\(awk\b/) { $in = 1; next; }
        if ($in && $l =~ /^\s*'\s+CHANGELOG\.md\)/) { last; }
        push @awk_prog, $l if $in;
    }
}
ok(scalar(@awk_prog) > 0, 'changelog awk program extracted from the workflow');
my $awk_program = join("\n", @awk_prog) . "\n";

my $tmp = File::Temp->newdir();
my $changelog = "$tmp/CHANGELOG.md";
{
    open(my $fh, '>', $changelog) or die "Cannot write $changelog: $!";
    print $fh <<'EOF';
# Changelog

## [Unreleased]

Unreleased text.

## [4.0.0] - 2026-11-01

Final text.
More final text.

## [4.0.0-beta.1] - 2026-10-25

Beta one text.

## [3.5.8] - 2026-09-01

Old text.
EOF
    close($fh);
}

sub run_awk {
    my ($ver) = @_;
    open(my $p, '-|', 'awk', '-v', "ver=$ver", $awk_program, $changelog)
        or die "Cannot run awk: $!";
    local $/;
    my $out = <$p>;
    close($p);
    return $out // '';
}

my $beta  = run_awk('4.0.0-beta.1');
my $final = run_awk('4.0.0');
like($beta,   qr/Beta one text\./, 'awk 4.0.0-beta.1: yields the beta section');
unlike($beta, qr/Final text|Old text|Unreleased text/, 'awk 4.0.0-beta.1: only the beta section');
like($final,   qr/Final text\./, 'awk 4.0.0: yields the final section');
unlike($final, qr/Beta one text|Old text|Unreleased text/,
    'awk 4.0.0: a later beta heading does not leak in, the final does not swallow the beta');
is(run_awk('9.9.9'), '', 'awk of an unknown version yields nothing (workflow then falls back to a link)');

# ---------------------------------------------------------------------------
# Task 2: public .gitignore overlay and CI trigger list
# ---------------------------------------------------------------------------

my $overlay_file = "$project_dir/tools/ci/release-overlay/gitignore.public";
ok(-f $overlay_file, 'overlay tools/ci/release-overlay/gitignore.public exists');
SKIP: {
    skip 'overlay missing', 5 unless -f $overlay_file;
    my $overlay = slurp($overlay_file);
    my @ol = split /\n/, $overlay;
    ok((grep { $_ eq '.planning/' } @ol),       'overlay has a line exactly ".planning/"');
    ok((grep { $_ eq 'soloist-releases/' } @ol), 'overlay has a line exactly "soloist-releases/"');
    ok(!(grep { /gsd-pr-branch/ } @ol),          'overlay carries no gsd-pr-branch comment block');
    ok(!(grep { m{^\.planning/.+} } @ol),        'overlay has no .planning/ sub-lines (the directory is ignored as a whole)');
    ok($overlay !~ /[^\x00-\x7F]/,               'overlay is ASCII only');
}

{
    my $pt = slurp("$project_dir/.github/workflows/perl-tests.yml");
    my ($push_branches) = $pt =~ /^on:\s*\n\s+push:\s*\n\s+branches:\s*\[([^\]]*)\]/m;
    $push_branches //= '';
    my %b = map { s/^\s+|\s+$//gr => 1 } split /,/, $push_branches;
    ok($b{main} && $b{develop}, "perl-tests.yml push trigger lists main and develop (got: [$push_branches])");
}

# ---------------------------------------------------------------------------
# Task 2: detect-changes step, emulated chronologically in a scratch repo
# ---------------------------------------------------------------------------
#
# The step with `id: check` is cut out of the workflow text, de-indented, and run
# with bash in a scratch repo. Tags are created in the order a maintainer would
# create them and the block runs right after each tag exists, so it sees exactly
# the tags that existed when GitHub started the run.

my @check_block;
{
    my $state = 0;
    my $indent;
    for my $l (@wf_lines) {
        if ($state == 0) { $state = 1 if $l =~ /^\s*id:\s*check\s*$/; next; }
        if ($state == 1) { $state = 2 if $l =~ /^\s*run:\s*\|\s*$/; next; }
        if ($state == 2) {
            if ($l =~ /^\s*$/) { push @check_block, ''; next; }
            my ($ws) = $l =~ /^(\s*)/;
            $indent //= length($ws);
            last if length($ws) < $indent;
            push @check_block, substr($l, $indent);
        }
    }
}
ok(scalar(@check_block) > 0, 'detect-changes run block (step id: check) extracted');
my $check_script = join("\n", @check_block) . "\n";
$check_script =~ s/\$\{\{\s*github\.event_name\s*\}\}/push/g;
unlike($check_script, qr/\$\{\{/, 'detect-changes block has no unresolved ${{ }} expression after the event_name substitution');

my %git_env = (
    GIT_CONFIG_GLOBAL   => '/dev/null',
    GIT_CONFIG_NOSYSTEM => '1',
    GIT_AUTHOR_NAME     => 'test',  GIT_AUTHOR_EMAIL    => 'test@example.invalid',
    GIT_COMMITTER_NAME  => 'test',  GIT_COMMITTER_EMAIL => 'test@example.invalid',
);

sub sh_in {
    my ($dir, @cmd) = @_;
    local %ENV = (%ENV, %git_env);
    my $pid = fork();
    die "fork: $!" unless defined $pid;
    if (!$pid) { chdir $dir or die "chdir $dir: $!"; open(STDOUT, '>', '/dev/null'); open(STDERR, '>&', \*STDOUT); exec(@cmd) or die "exec: $!"; }
    waitpid($pid, 0);
    return $? >> 8;
}

# Run the extracted block as GitHub would, return (prev, rust_changed).
sub run_detect {
    my ($repo, $tag, $extra_env) = @_;
    my $script = "$repo/../detect.sh";
    open(my $fh, '>', $script) or die $!; print $fh $check_script; close($fh);
    my $out_file = "$repo/../github_output";
    unlink $out_file;
    open(my $t, '>', $out_file) or die $!; close($t);
    local %ENV = (%ENV, %git_env, GITHUB_REF_NAME => $tag, GITHUB_OUTPUT => $out_file, %{ $extra_env || {} });
    my $pid = open(my $p, '-|');
    die "fork: $!" unless defined $pid;
    if (!$pid) { chdir $repo or die $!; open(STDERR, '>&', \*STDOUT); exec('bash', '-e', $script) or die "exec: $!"; }
    my $log = do { local $/; <$p> };
    close($p);
    my $rc = $? >> 8;
    my $prev = $log =~ /Previous tag:\s*(\S+)/ ? $1
             : $log =~ /forcing full build/    ? 'forced'
             :                                   'none';
    my $go = slurp($out_file);
    my ($rc_val) = $go =~ /^rust_changed=(\S+)/m;
    # 97.1.1-03: prev_tag as written to GITHUB_OUTPUT ('' when the line is
    # there but empty, 'unset' when the step wrote no prev_tag line at all)
    my ($pt_val) = $go =~ /^prev_tag=(.*)$/m;
    return ($prev, $rc_val // 'unset', $rc, $log, $pt_val // 'unset');
}

sub commit_file {
    my ($repo, $path, $text, $msg) = @_;
    my $full = "$repo/$path";
    my $d = dirname($full);
    system('mkdir', '-p', $d) == 0 or die "mkdir $d";
    open(my $fh, '>>', $full) or die "$full: $!"; print $fh "$text\n"; close($fh);
    sh_in($repo, 'git', 'add', $path) == 0 or die "git add";
    sh_in($repo, 'git', 'commit', '-q', '-m', $msg) == 0 or die "git commit";
}

sub new_repo {
    my ($name) = @_;
    my $root = "$tmp/$name";
    my $repo = "$root/repo";
    system('mkdir', '-p', $repo) == 0 or die "mkdir";
    sh_in($repo, 'git', 'init', '-q') == 0 or die "git init";
    return $repo;
}

SKIP: {
    skip 'git is not installed', 6 if system('git --version >/dev/null 2>&1') != 0;
    skip 'bash is not installed', 6 if system('bash --version >/dev/null 2>&1') != 0;

    # Scenario one-beta: v3.5.8, Rust change, beta.1, Rust change, v4.0.0
    {
        my $repo = new_repo('one-beta');
        commit_file($repo, 'README.md', 'base', 'base');
        commit_file($repo, 'librespot-spoton/src/main.rs', 'fn a() {}', 'rust base');
        sh_in($repo, 'git', 'tag', 'v3.5.8') == 0 or die;
        commit_file($repo, 'librespot-spoton/src/main.rs', 'fn b() {}', 'rust change 1');
        sh_in($repo, 'git', 'tag', 'v4.0.0-beta.1') == 0 or die;
        my ($p1, $r1) = run_detect($repo, 'v4.0.0-beta.1');
        diag("one-beta: v4.0.0-beta.1 prev=$p1 rust_changed=$r1");
        commit_file($repo, 'librespot-spoton/src/main.rs', 'fn c() {}', 'rust change 2');
        sh_in($repo, 'git', 'tag', 'v4.0.0') == 0 or die;
        my ($p2, $r2) = run_detect($repo, 'v4.0.0');
        diag("one-beta: v4.0.0 prev=$p2 rust_changed=$r2");
        is($r1, 'true', 'detect-changes: beta.1 after a Rust change rebuilds');
        is($r2, 'true', 'detect-changes: final tag after one beta rebuilds');
    }

    # Scenario two-betas: v3.5.8, Rust change, beta.1, README-only, beta.2, Rust change, v4.0.0
    {
        my $repo = new_repo('two-betas');
        commit_file($repo, 'README.md', 'base', 'base');
        commit_file($repo, 'librespot-spoton/src/main.rs', 'fn a() {}', 'rust base');
        sh_in($repo, 'git', 'tag', 'v3.5.8') == 0 or die;
        commit_file($repo, 'librespot-spoton/src/main.rs', 'fn b() {}', 'rust change 1');
        sh_in($repo, 'git', 'tag', 'v4.0.0-beta.1') == 0 or die;
        my ($p1, $r1) = run_detect($repo, 'v4.0.0-beta.1');
        diag("two-betas: v4.0.0-beta.1 prev=$p1 rust_changed=$r1");
        commit_file($repo, 'README.md', 'doc only', 'readme only');
        sh_in($repo, 'git', 'tag', 'v4.0.0-beta.2') == 0 or die;
        my ($p2, $r2) = run_detect($repo, 'v4.0.0-beta.2');
        diag("two-betas: v4.0.0-beta.2 prev=$p2 rust_changed=$r2");
        commit_file($repo, 'librespot-spoton/src/main.rs', 'fn c() {}', 'rust change 2');
        sh_in($repo, 'git', 'tag', 'v4.0.0') == 0 or die;
        my ($p3, $r3) = run_detect($repo, 'v4.0.0');
        diag("two-betas: v4.0.0 prev=$p3 rust_changed=$r3");
        is($r1, 'true',  'detect-changes: two betas, beta.1 rebuilds');
        is($r2, 'false', 'detect-changes: two betas, beta.2 after a README-only change reuses (previous tag is beta.1)');
        is($r3, 'true',  'detect-changes: two betas, final tag rebuilds');
    }
}

# ---------------------------------------------------------------------------
# 97.1.1-03 Task 3: the reuse job downloads the binaries of exactly the tag that
# detect-changes compared against (nearest v* tag in the ancestry), never the
# newest created release. After a stable 4.1.x tag made later than a 4.2 beta,
# the newest release is the 4.1 line, whose helpers must not ship in a 4.2 beta.
# ---------------------------------------------------------------------------

# Lines of one job, from `  <name>:` to the next job key at the same indent.
sub job_block {
    my ($name) = @_;
    my @out;
    my $in = 0;
    for my $l (@wf_lines) {
        if ($l =~ /^  ([A-Za-z0-9_-]+):\s*$/) { $in = ($1 eq $name); }
        push @out, $l if $in;
    }
    return join("\n", @out) . "\n";
}

my $detect_job = job_block('detect-changes');
my $reuse_job  = job_block('reuse-binaries');

ok($detect_job =~ /^\s+outputs:\s*$/m
   && $detect_job =~ /^\s+prev_tag:\s*\$\{\{\s*steps\.check\.outputs\.prev_tag\s*\}\}\s*$/m,
   '97.1.1 RW-01 detect-changes declares the output prev_tag from steps.check.outputs.prev_tag');

# 100-02: one step of a job (name line to the next step), split in its env part
# and its run block (lines after `run: |`)
sub step_parts {
    my ($job, $name) = @_;
    my (@env, @run);
    my ($in, $in_run) = (0, 0);
    for my $l (split /\n/, $job) {
        if ($l =~ /^      - name:\s*(.*?)\s*$/) { $in = ($1 eq $name); $in_run = 0; next; }
        next unless $in;
        if ($l =~ /^\s+run:\s*\|?\s*$/) { $in_run = 1; next; }
        push @{ $in_run ? \@run : \@env }, $l;
    }
    return (join("\n", @env) . "\n", join("\n", @run) . "\n");
}
my ($dl_env, $dl_run) = step_parts($reuse_job, 'Download binaries from previous release');

ok(length($reuse_job) > 1
   && $reuse_job !~ /gh\s+release\s+list/
   && $reuse_job =~ /PREV_TAG:\s*\$\{\{\s*needs\.detect-changes\.outputs\.prev_tag\s*\}\}/
   && $dl_env =~ /^\s+PREV_TAG:\s*\$\{\{\s*steps\.prev\.outputs\.prev_tag\s*\}\}\s*$/m
   && $dl_run =~ /gh release download "\$PREV_TAG"/,
   '100-02 RW-03 reuse-binaries lists no releases, takes needs.detect-changes.outputs.prev_tag and its download step takes the tag through env');

ok($reuse_job =~ /workflow_dispatch/,
   '100-02 IN-01 reuse-binaries names workflow_dispatch as the way out when the previous tag has no finished release');

ok(length($dl_run) > 1 && $dl_env =~ /^\s+PREV_TAG:\s*\$\{\{\s*steps\.prev\.outputs\.prev_tag\s*\}\}\s*$/m
   && $dl_run !~ /\$\{\{/ && $dl_run =~ /"\$PREV_TAG"/,
   '100-02 IN-02 the download step takes the tag through env and its script has no ${{ }} expression');

ok($detect_job =~ /^    timeout-minutes:\s*10\s*$/m && $reuse_job =~ /^    timeout-minutes:\s*10\s*$/m,
   '100-02 IN-03 detect-changes and reuse-binaries carry timeout-minutes: 10 at job level');

# 100-03 (review A4-WR-01): the Rust unit tests of librespot-spoton run in CI before a release exists. Without this job
# `cargo build --release` is the only Rust gate and a change that breaks a pinned case still ships.
my $rt_job = job_block('rust-tests');
my $rel_job = job_block('release');
ok(length($rt_job) > 1
   && $rt_job =~ /^    runs-on:\s*ubuntu-latest\s*$/m
   && $rt_job =~ /^    needs:\s*\[detect-changes\]\s*$/m
   && $rt_job =~ /^    if:\s*needs\.detect-changes\.outputs\.rust_changed\s*==\s*'true'\s*$/m
   && $rt_job =~ /^    timeout-minutes:\s*\d+\s*$/m,
   '100-03 A4-WR-01 RT-1 a job rust-tests runs on ubuntu-latest after detect-changes, only when the Rust tree changed, with a timeout');
{
    my ($rt_env, $rt_run) = step_parts($rt_job, 'Run Rust unit tests');
    ok($rt_job =~ /^\s+working-directory:\s*\$\{\{\s*env\.SOURCE_DIR\s*\}\}\s*$/m && $rt_run =~ /^\s*cargo test --locked\s*$/m,
        '100-03 A4-WR-01 RT-2 the step runs `cargo test --locked` in SOURCE_DIR');
}
my ($rel_needs) = $rel_job =~ /^    needs:\s*\[([^\]]*)\]/m;
ok(defined $rel_needs && (grep { $_ eq 'rust-tests' } map { s/^\s+|\s+$//gr } split /,/, $rel_needs),
    '100-03 A4-WR-01 RT-3 the release job needs rust-tests (a red unit test stops the release)');

# 100-03 re-review A5-WR-02 and A5-IN-06: the release gate. A job cut off by its timeout-minutes ends `cancelled`, which
# neither `cancelled()` (the workflow) nor `failure()` (a failed ancestor) reads, so the gate names the results too.
# `always()` would let a red job through, `continue-on-error` turns a red test into a green job.
{
    my ($rel_if) = $rel_job =~ /^    if:\s*(.*?)\s*$/m;
    $rel_if //= '';
    ok($rel_if =~ /\bstartsWith\(github\.ref, 'refs\/tags\/'\)/ && $rel_if =~ /!failure\(\)/ && $rel_if =~ /!cancelled\(\)/ && $rel_if !~ /\balways\(\)/,
        '100-03 A5-IN-06 RT-4 the release if: keeps the tag test, !cancelled() and !failure() and has no always()') or diag($rel_if);
    ok($rel_if =~ /!contains\(needs\.\*\.result,\s*'cancelled'\)/,
        '100-03 A5-WR-02 RT-5 the release if: refuses a needed job that ended cancelled (a timeout)') or diag($rel_if);
    ok($rt_job !~ /continue-on-error/ && $rel_job !~ /continue-on-error/,
        '100-03 A5-IN-06 RT-6 neither rust-tests nor release carries continue-on-error');
}

# 100-03 re-review round 2 (A5-WR-03, A5-IN-08): `needs.*.result` holds the DIRECT needs only, so every ancestor of the
# release job must be one of them (a cancelled build-macos leaves lipo `skipped` and would let the release through), and
# the `if:` is pinned as a whole, not clause by clause (`||`, `success() ||` or a leading `!` would pass the cells above).
{
    my %jobs_needs;
    {
        my $cur;
        for my $l (@wf_lines) {
            if ($l =~ /^  ([A-Za-z0-9_-]+):\s*$/) { $cur = $1; $jobs_needs{$cur} //= []; next; }
            next unless defined $cur;
            if ($l =~ /^    needs:\s*\[([^\]]*)\]\s*$/) { $jobs_needs{$cur} = [ map { s/^\s+|\s+$//gr } split /,/, $1 ]; }
            elsif ($l =~ /^    needs:\s*([A-Za-z0-9_-]+)\s*$/) { $jobs_needs{$cur} = [$1]; }
        }
    }
    my %anc;
    my @todo = @{ $jobs_needs{release} || [] };
    while (my $j = shift @todo) { next if $anc{$j}++; push @todo, @{ $jobs_needs{$j} || [] }; }
    my %direct = map { $_ => 1 } @{ $jobs_needs{release} || [] };
    my @outside = sort grep { !$direct{$_} } keys %anc;
    ok(scalar(keys %anc) >= 8 && !@outside,
        '100-03 A5-WR-03 RT-7 every ancestor of the release job is one of its direct needs (needs.*.result sees direct needs only)')
        or diag("ancestors not in release needs: @outside");
    my ($rel_if2) = $rel_job =~ /^    if:\s*(.*?)\s*$/m;
    is($rel_if2 // '', "startsWith(github.ref, 'refs/tags/') && !cancelled() && !failure() && !contains(needs.*.result, 'cancelled')",
        '100-03 A5-IN-08 RT-8 the release if: is exactly the four clauses joined by && (no || , success() or leading !)');
}

# 100-03 (review A5-IN-01): no ${{ github.ref_name }} (or head_ref) is expanded into a script text. The tag name
# is outside text: it goes through $GITHUB_REF_NAME in the environment.
{
    my @bad;
    my ($in, $ind) = (0, 0);
    my $n = 0;
    for my $l (@wf_lines) {
        $n++;
        if ($in) {
            my ($ws) = $l =~ /^(\s*)/;
            if ($l !~ /^\s*$/ && length($ws) <= $ind) { $in = 0; }
            elsif ($l =~ /\$\{\{[^}]*github\.(?:ref_name|head_ref|event\.[a-z_.]*(?:title|body|name|label|ref))/) { push @bad, "$n: $l"; }
        }
        if (!$in && $l =~ /^(\s*)(?:- )?run:\s*[|>]?[-+]?\s*$/) { $in = 1; $ind = length($1) + ($l =~ /^\s*- run:/ ? 2 : 0); }
        elsif (!$in && $l =~ /^\s*(?:- )?run:\s*\S.*\$\{\{[^}]*github\.(?:ref_name|head_ref)/) { push @bad, "$n: $l"; }
    }
    ok(!@bad, '100-03 A5-IN-01 no run block expands ${{ github.ref_name }} (or head_ref / event text): the tag goes through the environment')
        or diag(join "\n", @bad);
}
unlike($workflow, qr/version-sorted/, '100-03 A5-IN-04 no comment still describes the replaced "version-sorted previous tag" rule');

# The run block of the step `id: prev` inside reuse-binaries
my @prev_block;
{
    my $state = 0;
    my $indent;
    for my $l (split /\n/, $reuse_job) {
        if ($state == 0) { $state = 1 if $l =~ /^\s*id:\s*prev\s*$/; next; }
        if ($state == 1) { $state = 2 if $l =~ /^\s*run:\s*\|\s*$/; next; }
        if ($state == 2) {
            if ($l =~ /^\s*$/) { push @prev_block, ''; next; }
            my ($ws) = $l =~ /^(\s*)/;
            $indent //= length($ws);
            last if length($ws) < $indent;
            push @prev_block, substr($l, $indent);
        }
    }
}

# Runs the step as GitHub would with PREV_TAG from the step env; a stub gh on
# PATH answers nothing, so no network is ever touched.
sub run_prev_step {
    my ($prev_tag) = @_;
    my $dir = "$tmp/prev-step";
    system('mkdir', '-p', "$dir/bin") == 0 or die "mkdir";
    open(my $g, '>', "$dir/bin/gh") or die $!; print $g "#!/bin/sh\nexit 0\n"; close($g);
    chmod 0755, "$dir/bin/gh";
    my $script = "$dir/prev.sh";
    open(my $fh, '>', $script) or die $!; print $fh join("\n", @prev_block) . "\n"; close($fh);
    my $out_file = "$dir/github_output";
    open(my $t, '>', $out_file) or die $!; close($t);
    local %ENV = (%ENV, PATH => "$dir/bin:$ENV{PATH}", PREV_TAG => $prev_tag,
                  GITHUB_OUTPUT => $out_file, GITHUB_REF_NAME => 'v4.2.0-beta.9',
                  GITHUB_REPOSITORY => 'example/example');
    my $pid = fork();
    die "fork: $!" unless defined $pid;
    if (!$pid) { open(STDOUT, '>', '/dev/null'); open(STDERR, '>&', \*STDOUT); exec('bash', '-e', $script) or die "exec: $!"; }
    waitpid($pid, 0);
    my $rc = $? >> 8;
    my ($pt) = slurp($out_file) =~ /^prev_tag=(.*)$/m;
    return ($rc, $pt // 'unset');
}

SKIP: {
    skip 'bash is not installed', 1 if system('bash --version >/dev/null 2>&1') != 0;
    my ($rc_empty, $pt_empty) = @prev_block ? run_prev_step('')               : (0, 'unset');
    my ($rc_set,   $pt_set)   = @prev_block ? run_prev_step('v4.2.0-beta.8')  : (1, 'unset');
    diag("RW-04: empty -> rc=$rc_empty prev_tag=$pt_empty; set -> rc=$rc_set prev_tag=$pt_set");
    ok(scalar(@prev_block) > 0 && $rc_empty != 0 && $pt_empty ne 'v4.2.0-beta.8'
       && $rc_set == 0 && $pt_set eq 'v4.2.0-beta.8',
       '97.1.1 RW-04 reuse-binaries stops with an error on an empty prev_tag and passes a set one on');
}

SKIP: {
    skip 'git is not installed', 3 if system('git --version >/dev/null 2>&1') != 0;
    skip 'bash is not installed', 3 if system('bash --version >/dev/null 2>&1') != 0;

    # Scenario cross-line: v4.1.0, Rust change, v4.2.0-beta.8, then v4.1.1 on a side
    # branch off v4.1.0 (created later), then README-only, v4.2.0-beta.9
    my $repo = new_repo('cross-line');
    commit_file($repo, 'README.md', 'base', 'base');
    commit_file($repo, 'librespot-spoton/src/main.rs', 'fn a() {}', 'rust base');
    sh_in($repo, 'git', 'tag', 'v4.1.0') == 0 or die;
    sh_in($repo, 'git', 'branch', 'work41', 'v4.1.0') == 0 or die;
    commit_file($repo, 'librespot-spoton/src/main.rs', 'fn b() {}', 'rust change 4.2');
    sh_in($repo, 'git', 'tag', 'v4.2.0-beta.8') == 0 or die;
    my (undef, $r8, undef, undef, $pt8) = run_detect($repo, 'v4.2.0-beta.8');
    my $line = do { local %ENV = (%ENV, %git_env); my $h = `git -C '$repo' rev-parse --abbrev-ref HEAD`; chomp $h; $h };
    sh_in($repo, 'git', 'checkout', '-q', 'work41') == 0 or die;
    commit_file($repo, 'Plugins/SpotOn/ChristmasGreeting.pm', '1;', 'greeting 4.1.1');
    sh_in($repo, 'git', 'tag', 'v4.1.1') == 0 or die;
    my (undef, $r411, undef, undef, $pt411) = run_detect($repo, 'v4.1.1');
    sh_in($repo, 'git', 'checkout', '-q', $line) == 0 or die;
    commit_file($repo, 'README.md', 'doc only', 'readme only');
    sh_in($repo, 'git', 'tag', 'v4.2.0-beta.9') == 0 or die;
    my (undef, $r9, undef, undef, $pt9) = run_detect($repo, 'v4.2.0-beta.9');
    diag("cross-line: beta.8 rust_changed=$r8 prev_tag=$pt8; v4.1.1 rust_changed=$r411 prev_tag=[$pt411]; beta.9 rust_changed=$r9 prev_tag=$pt9");

    ok($pt8 eq 'v4.1.0' && $pt411 eq 'v4.1.0' && $r411 eq 'false',
       '100-02 RW-02 check step writes prev_tag to GITHUB_OUTPUT (the compared tag by ancestry; v4.1.1 on its side branch compares against v4.1.0 and reuses an equal Rust tree)');
    is($pt9, 'v4.2.0-beta.8', '97.1.1 RW-05 beta.9 after v4.1.1 (made later on a side branch) takes prev_tag v4.2.0-beta.8, never v4.1.1');
    is($r9, 'false', '97.1.1 RW-05 beta.9 after a README-only change reuses (rust_changed=false)');
}

# ---------------------------------------------------------------------------
# 100-02: previous tag by ancestry (WR-01), diff errors stop the step (WR-02),
# a tag without pre-release marker reuses an equal Rust tree (WR-03)
# ---------------------------------------------------------------------------

SKIP: {
    skip 'git is not installed', 6 if system('git --version >/dev/null 2>&1') != 0;
    skip 'bash is not installed', 6 if system('bash --version >/dev/null 2>&1') != 0;

    my $real_git = `sh -c 'command -v git'`;
    chomp $real_git;
    die "cannot locate the real git for the WR-02 wrapper" unless $real_git ne '' && -x $real_git;

    # README base commit and a Rust base commit in a fresh repository
    my $mk = sub {
        my ($name) = @_;
        my $r = new_repo($name);
        commit_file($r, 'README.md', 'base', 'base');
        commit_file($r, 'librespot-spoton/src/main.rs', 'fn a() {}', 'rust base');
        return $r;
    };
    my $tag = sub { my ($r, $t) = @_; sh_in($r, 'git', 'tag', $t) == 0 or die "git tag $t"; };

    # WR-01a: re-run of an older tag with a newer one present
    {
        my $repo = $mk->('wr01a');
        $tag->($repo, 'v4.1.0');
        commit_file($repo, 'librespot-spoton/src/main.rs', 'fn b() {}', 'rust change');
        $tag->($repo, 'v4.2.0-beta.1');
        commit_file($repo, 'README.md', 'doc only', 'readme only');
        $tag->($repo, 'v4.2.0-beta.2');
        my (undef, $r, undef, undef, $pt) = run_detect($repo, 'v4.2.0-beta.1');
        diag("100-02 WR-01a: re-run of v4.2.0-beta.1 prev_tag=[$pt] rust_changed=$r");
        ok($pt eq 'v4.1.0' && $r eq 'true',
           '100-02 WR-01a re-run of an older tag with a newer one present compares against its own ancestor (prev_tag v4.1.0, rust_changed true)');
    }

    # WR-01b: a plain tag after its -ci tag with a Rust change in between
    {
        my $repo = $mk->('wr01b');
        $tag->($repo, 'v4.2.0-beta.10');
        commit_file($repo, 'librespot-spoton/src/main.rs', 'fn b() {}', 'rust change 1');
        $tag->($repo, 'v4.2.0-beta.11-ci.1');
        commit_file($repo, 'librespot-spoton/src/main.rs', 'fn c() {}', 'rust change 2');
        $tag->($repo, 'v4.2.0-beta.11');
        my (undef, $r, undef, undef, $pt) = run_detect($repo, 'v4.2.0-beta.11');
        diag("100-02 WR-01b: v4.2.0-beta.11 after its -ci tag prev_tag=[$pt] rust_changed=$r");
        ok($pt ne 'v4.2.0-beta.11' && $pt ne 'unset' && $pt ne '' && $r eq 'true',
           '100-02 WR-01b a plain tag after its -ci tag with a Rust change in between never compares against itself (rust_changed true)');
    }

    # WR-01c (guard): the first v* tag of a repository forces a full build
    {
        my $repo = $mk->('wr01c');
        commit_file($repo, 'librespot-spoton/src/main.rs', 'fn b() {}', 'rust change');
        $tag->($repo, 'v4.0.0-beta.1');
        my ($prev, $r, $rc, undef, $pt) = run_detect($repo, 'v4.0.0-beta.1');
        diag("100-02 WR-01c: first tag rc=$rc prev=$prev prev_tag=[$pt] rust_changed=$r");
        ok($rc == 0 && $pt eq '' && $r eq 'true',
           '100-02 WR-01c a repository without any earlier v* tag forces a full build with an empty prev_tag');
    }

    # WR-02: a failing git diff stops the step, it never answers rust_changed=false
    {
        my $repo = $mk->('wr02');
        $tag->($repo, 'v4.2.0-beta.1');
        commit_file($repo, 'README.md', 'doc only', 'readme only');
        $tag->($repo, 'v4.2.0-beta.2');
        my $bin = dirname($repo) . '/bin';
        system('mkdir', '-p', $bin) == 0 or die "mkdir $bin";
        open(my $w, '>', "$bin/git") or die $!;
        print $w "#!/bin/sh\nif [ \"\$1\" = diff ]; then echo 'fatal: simulated diff failure' >&2; exit 128; fi\nexec '$real_git' \"\$@\"\n";
        close($w);
        chmod 0755, "$bin/git";
        my (undef, $r, $rc, undef, undef) = run_detect($repo, 'v4.2.0-beta.2', { PATH => "$bin:$ENV{PATH}" });
        diag("100-02 WR-02: failing diff rc=$rc rust_changed=$r");
        ok($rc != 0 && $r ne 'false',
           '100-02 WR-02 a failing git diff stops the step with an error and writes no rust_changed=false');
    }

    # WR-03a: the final tag after betas reuses the last beta when the Rust tree is equal
    {
        my $repo = $mk->('wr03a');
        $tag->($repo, 'v4.1.0');
        commit_file($repo, 'librespot-spoton/src/main.rs', 'fn b() {}', 'rust change');
        $tag->($repo, 'v4.2.0-beta.1');
        commit_file($repo, 'README.md', 'doc only', 'readme only');
        $tag->($repo, 'v4.2.0-beta.2');
        commit_file($repo, 'README.md', 'beta repository commit', 'beta repository commit');
        $tag->($repo, 'v4.2.0');
        my (undef, $r, undef, undef, $pt) = run_detect($repo, 'v4.2.0');
        diag("100-02 WR-03a: v4.2.0 prev_tag=[$pt] rust_changed=$r");
        ok($pt eq 'v4.2.0-beta.2' && $r eq 'false',
           '100-02 WR-03a the final tag compares against the last beta and reuses its binaries on an equal Rust tree');
    }

    # WR-03b: the final tag after a Rust change since the last beta rebuilds
    {
        my $repo = $mk->('wr03b');
        commit_file($repo, 'librespot-spoton/src/main.rs', 'fn b() {}', 'rust change 1');
        $tag->($repo, 'v4.2.0-beta.1');
        commit_file($repo, 'librespot-spoton/src/main.rs', 'fn c() {}', 'rust change 2');
        $tag->($repo, 'v4.2.0');
        my (undef, $r, undef, undef, $pt) = run_detect($repo, 'v4.2.0');
        diag("100-02 WR-03b: v4.2.0 prev_tag=[$pt] rust_changed=$r");
        ok($pt eq 'v4.2.0-beta.1' && $r eq 'true',
           '100-02 WR-03b the final tag compares against the last beta and rebuilds when the Rust tree changed since');
    }
}

done_testing();
