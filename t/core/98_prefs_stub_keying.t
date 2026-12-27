#!/usr/bin/perl
use strict;
use warnings;
use Test::More;
use File::Basename qw(dirname);
use File::Find ();
use Cwd qw(abs_path);

# 98-01 (HARD-01, D-21): no test file may key the Slim::Utils::Prefs stub per
# client by the stringified client object.
#
# Why: "$client" of a blessed ref is its memory address. Perl hands the address
# of an object freed at a subtest boundary to the next object blessed, so a
# stub keyed by address lets a fresh player inherit an earlier case's prefs
# (debug ci-quality-case11-flake: CI red, locally ~1 % per run). The real
# Slim::Utils::Prefs::Namespace::client keys by the player id; so must the stub
# (template: t/soloist/50_soloist_quality.t, `$client->id`).
#
# The gate is a pure function over file text, asserted twice: on the real tree
# (empty list) and on named in-memory mutants of a stub sample (non-empty list).
# `ok($mut ne $real)` comes first so a mutation that did not apply fails instead
# of passing silently. Nothing here writes a file or touches the checkout.
# There is NO exemption list: a file added later is scanned like the rest.
#
# Forms (the stubs sit in interpolating heredocs, so the file text carries a
# backslash before the dollar; a plain stub carries none, both are matched):
#   F1  the client-id variable assigned from the stringified client
#   F2  the client concatenated into the namespace as a bare value
#   F3  inside `sub client` of a Prefs stub: any other operand after the
#       '_client_' concatenation than the id variable
# The patterns are built from pieces so this file contains neither literal.
#
# Core modules only (CI has no LMS tree).

# Resolve the project root: t/<group>/x.t sits two levels below it.
# Wrong depth must die, never skip (84-09: a silent skip-all reads as green).
my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

my $BS  = '\\\\?';                  # an optional backslash, as a regex piece
my $CLI = $BS . '\$client';         # client variable, escaped or not
my $F1  = qr/\bref\s+$CLI\s*\?\s*"$CLI"/;
my $F2  = qr/'_client_'\s*\.\s*\(\s*$CLI\s*\/\/\s*'default'\s*\)/;
my $F3  = qr/'_client_'\s*\.\s*([^\s;,)}]+)/;
my $IDV = qr/^$BS\$(?:id|client_id)$/;

# stub_keying_offenders($text) -> list of "<line>:<F1|F2|F3>", in line order
sub stub_keying_offenders {
    my ($text) = @_;
    my $is_prefs = ($text =~ /\bpackage\s+Slim::Utils::Prefs\b/);
    my @hits;
    my $cur_sub = '';
    my $n       = 0;
    for my $line (split /\n/, $text, -1) {
        $n++;
        $cur_sub = $1 if $line =~ /^\s*sub\s+(\w+)/;
        if ($line =~ $F1) {
            push @hits, "$n:F1";
        }
        elsif ($line =~ $F2) {
            push @hits, "$n:F2";
        }
        elsif ($is_prefs && $cur_sub eq 'client' && $line =~ $F3) {
            my $operand = $1;
            push @hits, "$n:F3" unless $operand =~ $IDV;
        }
    }
    return @hits;
}

sub slurp {
    my ($file) = @_;
    open(my $fh, '<:raw', $file) or die "cannot read $file: $!";
    local $/;
    my $t = <$fh>;
    close $fh;
    return $t;
}

# --- the real tree -----------------------------------------------------------

my $self_path = abs_path($0);
my @files;
File::Find::find(
    {
        no_chdir => 1,
        wanted   => sub {
            return unless -f $_ && /\.t$/;
            my $abs = abs_path($_);
            return if defined $abs && $abs eq $self_path;
            push @files, $_;
        },
    },
    "$project_dir/t"
);
@files = sort @files;

cmp_ok(scalar(@files), '>=', 50, 'guard scanned at least 50 .t files (a guard that scans nothing must not pass)');

my @offenders;
for my $f (@files) {
    my @h = stub_keying_offenders(slurp($f));
    (my $rel = $f) =~ s{^\Q$project_dir\E/}{};
    push @offenders, map { my ($l, $form) = split /:/; "$rel:$l $form" } @h;
}

is(scalar(@offenders), 0, 'no test file keys the prefs stub by memory address (F1, F2, F3)')
    or diag(join("\n", map { "OFFENDER $_" } @offenders));

# --- in-memory mutants of a stub sample --------------------------------------

# The accepted shape: keyed by ->id, as the real Namespace::client and
# t/soloist/50 do. Heredoc-escaped, like the stubs in the test files.
my $sample = <<'SAMPLE';
package Slim::Utils::Prefs;
my %_store;
sub client {
    my (\$self, \$client) = \@_;
    my \$client_id = ref \$client ? \$client->id : (\$client // 'default');
    return bless { _ns => \$self->{_ns} . '_client_' . \$client_id }, 'Slim::Utils::Prefs';
}
sub reset_store { %_store = (); }
1;
SAMPLE

my @acc = stub_keying_offenders($sample);
is(scalar(@acc), 0, 'accepted stub shape (->id) yields no hit') or diag("hits: @acc");

(my $plain = $sample) =~ s{\\([\$\@])}{$1}g;
is(scalar(stub_keying_offenders($plain)), 0, 'accepted shape without heredoc escapes yields no hit');

{
    (my $mut = $sample) =~ s{\\\$client->id}{"\\\$client"};
    ok($mut ne $sample, 'mutant F1 applied: ->id swapped back to the stringified client');
    my @h = stub_keying_offenders($mut);
    is(scalar(@h), 1, 'in-memory mutant F1 is reported once') or diag("hits: @h");
    like($h[0] // '', qr/:F1$/, 'in-memory mutant F1 carries the F1 tag');

    (my $mut2 = $plain) =~ s{\$client->id}{"\$client"};
    ok($mut2 ne $plain, 'mutant F1 (no escapes) applied');
    is(scalar(stub_keying_offenders($mut2)), 1, 'in-memory mutant F1 without heredoc escapes is reported');
}

{
    (my $mut = $sample) =~ s{\. \\\$client_id}{. (\\\$client // 'default')};
    ok($mut ne $sample, 'mutant F2 applied: id variable swapped for the bare client');
    my @h = stub_keying_offenders($mut);
    is(scalar(@h), 1, 'in-memory mutant F2 is reported once') or diag("hits: @h");
    like($h[0] // '', qr/:F2$/, 'in-memory mutant F2 carries the F2 tag');
}

{
    (my $mut = $sample) =~ s#\. \\\$client_id \}#. \\\$client }#;
    ok($mut ne $sample, 'mutant F3 applied: another operand after the namespace concatenation');
    my @h = stub_keying_offenders($mut);
    is(scalar(@h), 1, 'in-memory mutant F3 is reported once') or diag("hits: @h");
    like($h[0] // '', qr/:F3$/, 'in-memory mutant F3 carries the F3 tag');
}

# An operand outside `sub client` (allClients builds a prefix, not a namespace
# for a client) and a file that is no Prefs stub stay quiet.
{
    my $other = "package Slim::Utils::Prefs;\nsub allClients {\n    my \$prefix = \$self->{_ns} . '_client_' . \$suffix;\n}\n1;\n";
    is(scalar(stub_keying_offenders($other)), 0, 'a concatenation outside sub client is not reported');
}

done_testing();
