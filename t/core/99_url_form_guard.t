#!/usr/bin/perl
# 98-04 (HARD-02): every SpotOn URL check anchors with \z, never with $ (or \Z).
#
# `$` matches before a trailing newline, so `spoton://track:<id>\n` passes a `...$` check as a
# clean SpotOn URL. The guard is a pure function over the text of one .pm file; it is asserted on
# the real tree (empty list), on an in-memory mutant (a \z site turned back to $, non-empty) and on
# the accepted reference shape (Plugin.pm _trackInfoItemsCLI, \z, no hit).
#
# Filter (the one the research counted with): per line, skip lines that start with optional space
# and '#', strip a trailing ' # comment'; an offender has (spoton|spotify): AND an end anchor $
# preceded by one of \w ) ] + * } and followed by one of } / ). Form F2 flags \Z in the same
# position (it closes the obvious workaround). The patterns are built from pieces so this file
# never matches its own filter.
use strict;
use warnings;
use Test::More;
use File::Basename qw(dirname);
use File::Find ();
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Cwd qw(abs_path);

my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));   # t/<group>/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

my $PRE   = '[\w)\]+*}]';
my $POST  = '[}/)]';
my $F1_RE = qr/$PRE\$$POST/;
my $F2_RE = qr/$PRE\\Z$POST/;
my $URL_RE = qr/(?:spoton|spotify):/;

# url_form_offenders($text) -> list of [line, form]; line is 1-based, in file order.
sub url_form_offenders {
    my ($text) = @_;
    my @out;
    my $n = 0;
    for my $line (split /\n/, $text, -1) {
        $n++;
        next if $line =~ /^\s*#/;
        (my $code = $line) =~ s/\s#\s.*\z//;
        next unless $code =~ $URL_RE;
        if ($code =~ $F1_RE) {
            push @out, [$n, 'F1'];
        }
        elsif ($code =~ $F2_RE) {
            push @out, [$n, 'F2'];
        }
    }
    return @out;
}

sub slurp {
    my ($path) = @_;
    open(my $fh, '<:raw', $path) or die "cannot read $path: $!";
    local $/;
    my $t = <$fh>;
    close $fh;
    return $t;
}

# Scan the real tree, sorted by relative path (byte order), then line number.
my @files;
File::Find::find({ no_chdir => 1, wanted => sub { push @files, $File::Find::name if -f $_ && /\.pm\z/ } },
    "$project_dir/Plugins/SpotOn");
my $root_len = length("$project_dir/");
my @rel = sort map { substr($_, $root_len) } @files;

# pm_floor($root) -> the least number of .pm files the scan has to see in that tree:
# 25 on the soloist-amputated CI tree (it leaves 28 files), 40 everywhere else.
sub pm_floor {
    my ($root) = @_;
    return -d "$root/Plugins/SpotOn/Soloist" ? 40 : 25;
}

cmp_ok(scalar(@rel), '>=', pm_floor($project_dir), 'guard scanned at least the floor of .pm files under Plugins/SpotOn');

# 98-11 RR1-IN-3 and RR2-IN-2: the floor follows the tree shape; the librespot amputation
# removes two .pm files and keeps the high floor
{
    my %shape = (
        full               => [ 'librespot-spoton', 'Plugins/SpotOn/Soloist' ],
        'no librespot side' => [ 'Plugins/SpotOn/Soloist' ],
        'no soloist side'   => [ 'librespot-spoton' ],
    );
    my %want = (full => 40, 'no librespot side' => 40, 'no soloist side' => 25);
    for my $name (sort keys %shape) {
        my $root = tempdir(CLEANUP => 1);
        make_path(map { "$root/$_" } @{ $shape{$name} });
        is(pm_floor($root), $want{$name}, "floor of a tree: $name -> $want{$name}");
    }
}

my (@offenders, %count);
my %texts;
for my $r (@rel) {
    my $t = $texts{$r} = slurp("$project_dir/$r");
    for my $o (url_form_offenders($t)) {
        push @offenders, [$r, $o->[0], $o->[1]];
        my ($line) = (split /\n/, $t, -1)[$o->[0] - 1];
        $count{ $line =~ /spoton:/ ? 'spoton' : 'spotify' }++;
    }
}
@offenders = sort { $a->[0] cmp $b->[0] || $a->[1] <=> $b->[1] } @offenders;

is(scalar(@offenders), 0, 'no $-anchored (or \Z-anchored) spoton:/spotify: URL check under Plugins/SpotOn')
    or diag(join("\n", map { "OFFENDER $_->[0]:$_->[1] $_->[2]" } @offenders));
diag(sprintf('COUNT spoton=%d spotify=%d', $count{spoton} // 0, $count{spotify} // 0));

# --- accepted reference shape: Plugin.pm _trackInfoItemsCLI uses \z -------------------------------
{
    my $plugin = $texts{'Plugins/SpotOn/Plugin.pm'};
    my @ref = grep { /spoton:\/\/\(\?:track\|episode\):\[A-Za-z0-9\]\+\\z/ } split /\n/, $plugin;
    cmp_ok(scalar(@ref), '>=', 1, 'reference shape (Plugin.pm, \z) is present in the tree');
    is(scalar(url_form_offenders(join("\n", @ref))), 0, 'the \z reference shape yields no hit');
}

# --- in-memory mutants -----------------------------------------------------------------------------
{
    my $real = $texts{'Plugins/SpotOn/Plugin.pm'};
    (my $mut = $real) =~ s{(spoton://\(\?:track\|episode\):\[A-Za-z0-9\]\+)\\z}{$1\$};
    ok($mut ne $real, 'mutant applied: a \z site turned back to $');
    cmp_ok(scalar(url_form_offenders($mut)), '>=', 1, 'the $ mutant is reported');

    (my $mut2 = $real) =~ s{(spoton://\(\?:track\|episode\):\[A-Za-z0-9\]\+)\\z}{$1\\Z};
    ok($mut2 ne $real, 'mutant applied: a \z site turned into \Z');
    cmp_ok(scalar(url_form_offenders($mut2)), '>=', 1, 'the \Z mutant is reported (F2)');

    # a comment line carrying the $ form is not an offender
    my $commented = '# m{^spoton://track:[A-Za-z0-9]+$}' . "\n";
    is(scalar(url_form_offenders($commented)), 0, 'a full-line comment is skipped');
    # empty text
    is(scalar(url_form_offenders('')), 0, 'empty text yields no hit');
}

# --- ordering: sorted by path then line, two runs identical ---------------------------------------
{
    my @fmt = map { "$_->[0]:$_->[1]" } @offenders;
    my $sorted = join("\n", sort { my ($pa, $la) = split /:/, $a; my ($pb, $lb) = split /:/, $b;
                                   $pa cmp $pb || $la <=> $lb } @fmt);
    is(join("\n", @fmt), $sorted, 'offender list is sorted by path, then line number');

    # second scan over the same tree gives the identical list
    my @again;
    for my $r (@rel) {
        push @again, map { "$r:$_->[0]" } url_form_offenders(slurp("$project_dir/$r"));
    }
    is(join("\n", @again), join("\n", @fmt), 'two scans of the same tree list the identical offenders');
}

# --- the mutant ordering: an unsorted input would be reported in a stable sorted order -----------
{
    my $text = join("\n", 'm{^spoton://track:[a-z]+$}', 'x', 'm{^spotify:track:(.+)$}');
    my @o = url_form_offenders($text);
    is_deeply([map { $_->[0] } @o], [1, 3], 'offenders within one file come in line order');
}

done_testing();
