#!/usr/bin/perl
# 99.1-02 (D-08): the third-party notice names every MPL crate the librespot helper ships.
# MPL-2.0 section 3.2(a) asks that recipients of an executable are told where the covered source is.
# The Symphonia crate list is read from librespot-spoton/Cargo.lock, never from a table in this file:
# a lock that gains a symphonia crate fails here until Plugins/SpotOn/THIRD-PARTY-NOTICES.md names it, and a
# notice row whose crate or version left the lock fails too. priority-queue is offered under
# "LGPL-3.0-or-later OR MPL-2.0"; SpotOn takes MPL-2.0, so the same rule holds for it.
# Limit: Cargo.lock carries no licence field, so a NEW MPL crate outside these names is not detected.
use strict;
use warnings;
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempfile);
use Cwd qw(abs_path);

# Resolve project root
my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));   # t/<group>/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

my $lock_file   = "$project_dir/librespot-spoton/Cargo.lock";
my $notice_file = "$project_dir/Plugins/SpotOn/THIRD-PARTY-NOTICES.md";
my $workflow    = "$project_dir/.github/workflows/build-librespot.yml";
die "missing $lock_file -- wrong project root or broken checkout (die, never skip)\n" unless -f $lock_file;

# (name, version) of every crate row of the notice tables.
sub notice_rows {
    my ($notice_text) = @_;
    return map { /^\|\s*`([A-Za-z0-9_-]+)`\s*\|\s*([0-9][^|\s]*)\s*\|/ ? [ $1, $2 ] : () } split /\n/, $notice_text;
}

sub slurp {
    my ($path) = @_;
    open my $fh, '<', $path or die "cannot read $path: $!\n";
    local $/;
    return <$fh>;
}

# (name, version) of every [[package]] block whose name matches, in lock order.
sub lock_pairs {
    my ($lock_text, $name_re) = @_;
    my @pairs;
    for my $block (split /^\[\[package\]\]\s*$/m, $lock_text) {
        my ($name)    = $block =~ /^name = "([^"]+)"/m;
        my ($version) = $block =~ /^version = "([^"]+)"/m;
        next unless defined $name && defined $version && $name =~ $name_re;
        push @pairs, [ $name, $version ];
    }
    return @pairs;
}

sub symphonia_pairs { return lock_pairs($_[0], qr/^symphonia/) }

# Pairs without a notice line that carries the name (as table cell or in backticks), the exact version
# and MPL-2.0. A line naming symphonia-core does not count for symphonia.
sub missing_from_notice {
    my ($notice_text, @pairs) = @_;
    my @lines = split /\n/, $notice_text;
    return grep {
        my ($name, $version) = @$_;
        !grep {
               /(?:`\Q$name\E`|\|\s*\Q$name\E\s*\|)/
            && /(?<![0-9.])\Q$version\E(?![0-9]|\.[0-9])/
            && /MPL-2\.0/
        } @lines;
    } @pairs;
}

# "name version" of every crate row of the notice tables that no [[package]] of the lock carries.
sub stale_in_notice {
    my ($notice_text, @pairs) = @_;
    my %locked = map { ("@$_" => 1) } @pairs;
    return grep { !$locked{$_} } map { "@$_" } notice_rows($notice_text);
}

my $lock   = slurp($lock_file);
my $notice = -f $notice_file ? slurp($notice_file) : '';   # absent: the cells below fail, no skip
my @pairs  = symphonia_pairs($lock);

cmp_ok(scalar @pairs, '>=', 8, '99.1-02 T1 lock parser finds at least 8 symphonia crates');
ok(-f $notice_file, '99.1-02 T1 the notice file sits directly in Plugins/SpotOn/');

for my $pair (@pairs) {
    my ($name, $version) = @$pair;
    is(scalar(missing_from_notice($notice, $pair)), 0,
        "99.1-02 T1 notice names $name $version under MPL-2.0");
}

like($notice, qr{https://www\.mozilla\.org/MPL/2\.0/}, '99.1-02 T1 notice links the MPL-2.0 text');
like($notice, qr{https://github\.com/pdeljanov/Symphonia}, '99.1-02 T1 notice links the Symphonia repository');
like($notice, qr{https://crates\.io/crates/}, '99.1-02 T1 notice links the crates.io pages');
like($notice, qr/Symphonia files are used unmodified/, '99.1-02 T1 notice says the Symphonia files are unmodified');
like($notice, qr/source code of exactly these versions is available at/i,
    '99.1-02 T1 notice says where the source of exactly these versions is');

my @dual = lock_pairs($lock, qr/^priority-queue$/);
cmp_ok(scalar @dual, '>=', 1, '99.1-02 T1 lock parser finds priority-queue (LGPL-3.0-or-later OR MPL-2.0)');
is_deeply([ map { "@$_" } missing_from_notice($notice, @dual) ], [],
    '99.1-02 T1 notice names every locked priority-queue version under MPL-2.0');
like($notice, qr{https://github\.com/garro95/priority-queue},
    '99.1-02 T1 notice links the priority-queue repository');

like(slurp($workflow), qr{zip -r "release-flat/SpotOn-\$\{VERSION\}\.zip" Plugins/SpotOn/},
    '99.1-02 T1 the release workflow still packs Plugins/SpotOn/ into the plugin zip');

# Negative cell: the same read and parse over a lock that gained a crate reports it as missing.
my ($fh, $grown_file) = tempfile(UNLINK => 1);
print {$fh} $lock, qq{\n[[package]]\nname = "symphonia-codec-aac"\nversion = "0.5.5"\n};
close $fh or die "cannot write $grown_file: $!\n";
my @grown = symphonia_pairs(slurp($grown_file));
is_deeply(
    [ grep { $_ eq 'symphonia-codec-aac 0.5.5' } map { "@$_" } missing_from_notice($notice, @grown) ],
    [ 'symphonia-codec-aac 0.5.5' ],
    '99.1-02 T1 a lock that gains symphonia-codec-aac reports it as missing from the notice');

# Matcher controls on a synthetic notice.
my $row = '| `symphonia-core` | 0.5.5 | MPL-2.0 | https://crates.io/crates/symphonia-core/0.5.5 |';
is(scalar(missing_from_notice($row, [ 'symphonia-core', '0.5.5' ])), 0,
    '99.1-02 T1 a table row satisfies its own crate');
is(scalar(missing_from_notice($row, [ 'symphonia', '0.5.5' ])), 1,
    '99.1-02 T1 a symphonia-core row does not satisfy symphonia');
is(scalar(missing_from_notice($row, [ 'symphonia-core', '0.5' ])), 1,
    '99.1-02 T1 a different version does not satisfy the row');

# The other direction: a row whose crate or version left the lock is stale.
cmp_ok(scalar(() = notice_rows($notice)), '>=', 9, '99.1-04 A2-IN-1 row parser finds at least 9 crate rows');
is_deeply([ stale_in_notice($notice, lock_pairs($lock, qr/./)) ], [],
    '99.1-04 A2-IN-1 every crate row of the notice is in the lock with that version');
my $extra = $notice
    . "| `symphonia-codec-aac` | 0.5.5 | MPL-2.0 | https://crates.io/crates/symphonia-codec-aac/0.5.5 |\n"
    . "| `symphonia-core` | 0.4.9 | MPL-2.0 | https://crates.io/crates/symphonia-core/0.4.9 |\n";
is_deeply([ stale_in_notice($extra, lock_pairs($lock, qr/./)) ],
    [ 'symphonia-codec-aac 0.5.5', 'symphonia-core 0.4.9' ],
    '99.1-04 A2-IN-1 a row for a crate or version outside the lock is reported');

done_testing();
