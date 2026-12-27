#!/usr/bin/perl
# GH #244 (debug session soloist-wsport-timeout): unit tests for
# Plugins::SpotOn::Unified::WsPortFile -- the one place that reads Soloist's
# <data-dir>/ws.port and decides whether it is the file of THIS spawn.
#
# The rule under test: freshness is an IDENTITY check on the filesystem that
# holds the file (dev/inode/size/mtime/content), never a comparison of the
# file's mtime with the LMS host's clock. A network/FUSE-backed /config can
# stamp mtimes from a clock that lags the host; the old `mtime >= spawnTime`
# guard then refused every fresh ws.port of every spawn.
use strict;
use warnings;
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Spec::Functions qw(catfile);
use Cwd qw(abs_path);

my $project_dir = dirname(dirname(dirname(abs_path($0))));    # t/soloist/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";
unshift @INC, $project_dir;

require_ok('Plugins::SpotOn::Unified::WsPortFile')
    or BAIL_OUT('Plugins::SpotOn::Unified::WsPortFile does not load');

my $W = 'Plugins::SpotOn::Unified::WsPortFile';

sub put {
    my ($file, $content) = @_;
    open(my $fh, '>', $file) or die "cannot write $file: $!";
    print $fh $content;
    close($fh);
}

my $dir  = tempdir(CLEANUP => 1);
my $file = catfile($dir, 'ws.port');

# --- readPort(): what counts as a port file -----------------------------------
is_deeply([ $W->can('readPort')->($file) ], [], 'readPort: missing file -> empty list');

put($file, "23456\n");
my ($port, $id) = $W->can('readPort')->($file);
is($port, 23456, 'readPort: bare decimal with newline -> port');
ok(defined $id && length $id, 'readPort: returns an identity string next to the port');

put($file, "34567");
($port) = $W->can('readPort')->($file);
is($port, 34567, 'readPort: bare decimal without newline (what 1.4.0.23 writes) -> port');

put($file, "not-a-number\n");
is_deeply([ $W->can('readPort')->($file) ], [], 'readPort: non-decimal content -> empty list');

put($file, '');
is_deeply([ $W->can('readPort')->($file) ], [], 'readPort: empty file -> empty list');

# 98-07 (release IN-02): Time::HiRes::stat can answer the empty list for a handle (a platform or filesystem without
# the sub-second variant); the core stat decides then, not "no port file"
{
    put($file, "45678\n");
    no warnings 'redefine';
    local *Time::HiRes::stat = sub { () };
    my ($p, $i) = $W->can('readPort')->($file);
    is($p, 45678, 'readPort: an empty Time::HiRes::stat falls back to the core stat and still returns the port');
    like($i // '', qr/\A\d+:\d+:6:\d+:45678\z/, 'readPort: and the identity is built from the core stat (integer mtime)');
}

{
    my $sub = catfile($dir, 'adir');
    mkdir $sub or die $!;
    is_deeply([ $W->can('readPort')->($sub) ], [], 'readPort: a directory is not a port file');
}

# --- identity: the same file is the same, a replacement is not -------------
put($file, "40001\n");
my (undef, $idA) = $W->can('readPort')->($file);
my (undef, $idA2) = $W->can('readPort')->($file);
is($idA2, $idA, 'identity: re-reading an untouched file gives the same identity');

put($file, "40002\n");
my (undef, $idB) = $W->can('readPort')->($file);
isnt($idB, $idA, 'identity: a rewritten file (new port) has a different identity');

# --- THE REGRESSION: the file's mtime says nothing about freshness ---------
# A lagging filesystem clock = a fresh file whose mtime is far in the past.
put($file, "41000\n");
utime(time() - 3600, time() - 3600, $file);
($port, $id) = $W->can('readPort')->($file);
is($port, 41000, '#244: read does not look at the mtime (file stamped an hour in the past is read)');

# --- describe(): the one-line state that goes into the exhaustion warning ---
{
    my $d = tempdir(CLEANUP => 1);
    my $f = catfile($d, 'ws.port');
    my $spawn = time();

    like($W->can('describe')->($f, $spawn), qr/ws\.port absent/,
        'describe: absent file is reported as absent');

    put($f, "41234\n");
    utime($spawn - 7, $spawn - 7, $f);
    my $text = $W->can('describe')->($f, $spawn);
    like($text, qr/ws\.port present/, 'describe: present file is reported');
    like($text, qr/size=6\b/, 'describe: size is reported');
    like($text, qr/mtime_minus_spawn=-7s/, 'describe: mtime minus spawn second is reported, signed (the lagging-clock discriminator)');
    like($text, qr/content=decimal/, 'describe: content shape is reported');
    unlike($text, qr/41234/, 'describe: the port number itself is not printed');

    put($f, "garbage\n");
    like($W->can('describe')->($f, $spawn), qr/content=other/, 'describe: non-decimal content is reported as other');

    put(catfile($d, 'soloist.pid'), "1\n");
    like($W->can('describe')->($f, $spawn), qr/entries=\S*soloist\.pid/, 'describe: lists the data-dir entry names');

    SKIP: {
        skip '/proc/self/mountinfo not readable here', 1 unless -r '/proc/self/mountinfo';
        like($W->can('describe')->($f, $spawn), qr/fs=\S+/, 'describe: names the filesystem type of the data dir');
    }

    ok(eval { $W->can('describe')->(catfile($d, 'no', 'such', 'dir', 'ws.port'), $spawn); 1 },
        'describe: never dies on an unusable path');
}

done_testing();
