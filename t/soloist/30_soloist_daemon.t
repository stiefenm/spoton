#!/usr/bin/perl
use strict;
use warnings;
no warnings 'once';
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Cwd qw(abs_path);
use File::Spec::Functions qw(catdir catfile);

# Resolve project root (t/<group>/x.t sits two levels below it)
my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));   # t/<group>/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

my $module = "$project_dir/Plugins/SpotOn/Soloist.pm";
unless (-f $module) {
    die "Plugins/SpotOn/Soloist.pm not yet present in this checkout -- wrong project root or broken checkout (84-09: die, never skip)\n";
}

my $stub_dir  = tempdir(CLEANUP => 1);
my $cache_dir = tempdir(CLEANUP => 1);
my $base_dir  = tempdir(CLEANUP => 1);

sub write_stub {
    my ($dir, $pkg, $code) = @_;
    my @parts = split /::/, $pkg;
    my $file  = pop @parts;
    my $path  = $dir . '/' . join('/', @parts);
    make_path($path) unless -d $path;
    open(my $fh, '>', "$path/$file.pm") or die "Cannot write stub $pkg: $!";
    print $fh $code;
    close($fh);
}

# ============================================================
# LMS Module Stubs required by Soloist.pm / SoloistDaemon.pm
# (mirrors t/26/t/27/t/28's harness)
# ============================================================

write_stub($stub_dir, 'Log::Log4perl::Logger', <<'END');
package Log::Log4perl::Logger;
sub new { bless {}, shift }
sub AUTOLOAD { }
sub can { 1 }
1;
END

write_stub($stub_dir, 'Log::Log4perl', <<'END');
package Log::Log4perl;
sub get_logger { return bless {}, 'Log::Log4perl::Logger' }
sub init { }
1;
END

write_stub($stub_dir, 'Slim::Utils::Log', <<'END');
package Slim::Utils::Log;
use parent 'Exporter';
our @EXPORT_OK = qw(logger);
our @logged = ();
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::logger"} = \&logger;
}
sub addLogCategory { return bless {}, 'Slim::Utils::Log' }
sub logger { return bless {}, 'Slim::Utils::Log' }
sub info  { push @logged, $_[1] if defined $_[1]; }
sub warn  { push @logged, $_[1] if defined $_[1]; }
sub error { push @logged, $_[1] if defined $_[1]; }
sub debug { push @logged, $_[1] if defined $_[1]; }
sub is_info  { 1 }
sub is_debug { 0 }
sub AUTOLOAD { }
sub can { 1 }
1;
END

my $prefs_cache_dir = $cache_dir;
write_stub($stub_dir, 'Slim::Utils::Prefs', <<"END");
package Slim::Utils::Prefs;
my \%_store;
my \%_ns_store = ( server => { cachedir => '$prefs_cache_dir', httpport => 9000 } );
my \%_change_cbs;

sub import {
    my \$class = shift;
    my \$caller = caller;
    no strict 'refs';
    *{"\${caller}::preferences"} = \\\&preferences;
}

sub preferences {
    my \$ns = \$_[0] eq 'Slim::Utils::Prefs' ? \$_[1] : \$_[0];
    return bless { _ns => \$ns }, 'Slim::Utils::Prefs';
}

sub get {
    my (\$self, \$key) = \@_;
    if (exists \$_ns_store{ \$self->{_ns} }) {
        return \$_ns_store{ \$self->{_ns} }{\$key};
    }
    return \$_store{ \$self->{_ns} }{\$key};
}

sub set {
    my (\$self, \$key, \$val) = \@_;
    \$_store{ \$self->{_ns} }{\$key} = \$val;
    \$_ns_store{ \$self->{_ns} }{\$key} = \$val if exists \$_ns_store{ \$self->{_ns} };   # 96.4-13: the fixed-store namespaces answer a set too
    if (\$_change_cbs{ \$self->{_ns} }{\$key}) {
        \$_->(\$self, \$val) for \@{ \$_change_cbs{ \$self->{_ns} }{\$key} };
    }
}

sub client { return bless { _ns => \$_[0]->{_ns} . '_client' }, 'Slim::Utils::Prefs' }

sub setChange {
    my (\$self, \$cb, \$key) = \@_;
    push \@{ \$_change_cbs{ \$self->{_ns} }{\$key} }, \$cb;
}

sub AUTOLOAD  { }
1;
END

write_stub($stub_dir, 'Slim::Utils::OSDetect', <<'END');
package Slim::Utils::OSDetect;
our $osArch = 'x86_64';
sub details { return { osArch => $osArch } }
sub OS      { 'unix' }
sub getOS   { return bless {}, 'Slim::Utils::OSDetect' }
1;
END

write_stub($stub_dir, 'Slim::Networking::SimpleAsyncHTTP', <<'END');
package Slim::Networking::SimpleAsyncHTTP;
sub new { bless {}, shift }
sub get { }
1;
END

my $stub_base_dir = $base_dir;
write_stub($stub_dir, 'Plugins::SpotOn::Plugin', <<"END");
package Plugins::SpotOn::Plugin;
sub _pluginDataFor { return '$stub_base_dir' }
1;
END

# Needed for Plugins::SpotOn::Unified::SoloistDaemon (isolated require target
# below), which `use base qw(Slim::Utils::Accessor)`.
write_stub($stub_dir, 'Slim::Utils::Accessor', <<'END');
package Slim::Utils::Accessor;
use Scalar::Util qw(weaken);
my %slot;
sub new { return bless [], shift }
sub mk_accessor {
    my ($class, $type, @names) = @_;
    no strict 'refs';
    for my $name (@names) {
        my $n = $slot{$class}{$name};
        if (!defined $n) {
            $n = keys %{ $slot{$class} };
            $slot{$class}{$name} = $n;
        }
        if ($type eq 'weak') {
            *{"${class}::${name}"} = sub {
                my $self = shift;
                if (@_) {
                    $self->[$n] = shift;
                    weaken($self->[$n]) if ref $self->[$n];
                }
                return $self->[$n];
            };
        }
        else {
            *{"${class}::${name}"} = sub {
                my $self = shift;
                $self->[$n] = shift if @_;
                return $self->[$n];
            };
        }
    }
}
1;
END

# 74b-04: minimal recording Cache stub, defined up front (a require that
# failed earlier in the run is never retried), used by the _parseExpiryDays
# offset-clamp cell.
write_stub($stub_dir, 'Slim::Utils::Cache', <<'END');
package Slim::Utils::Cache;
our %SET;
sub new { bless {}, shift }
sub set { $SET{$_[1]} = $_[2] }
sub get { $SET{$_[1]} }
sub remove { delete $SET{$_[1]} }
1;
END

# WR-02 (82-12, 82-REVIEW.md, Fall C): @TIMERS bookkeeping added on top of
# the pre-existing no-op API (killTimers/setTimer still no-op for every
# EXISTING test here -- nothing reads @TIMERS elsewhere in this file) so
# the new "no orphaned timer" test can assert against the registry
# directly instead of only on "a new instance exists".
write_stub($stub_dir, 'Slim::Utils::Timers', <<'END');
package Slim::Utils::Timers;
our @TIMERS;
sub setTimer {
    my ($obj, $when, $cb, @args) = @_;
    push @TIMERS, [$obj, $when, $cb, @args];
}
sub killTimers {
    my ($obj, $cb) = @_;
    @TIMERS = grep { !($_->[0] == $obj && $_->[2] == $cb) } @TIMERS;
}
# 260914-qn1 (Signature C, Fall d): fire_due($now) fires (and removes)
# every timer whose $when <= $now, in order -- identical shape to
# t/44_soloist_control.t:89-97.
sub fire_due {
    my ($now) = @_;
    my @due = grep { $_->[1] <= $now } @TIMERS;
    @TIMERS = grep { $_->[1] > $now } @TIMERS;
    for my $t (@due) {
        my ($obj, undef, $cb, @extra) = @$t;
        $cb->($obj, @extra);
    }
}
1;
END

# Task 1 (83.3-03, D-06): Slim::Networking::Select stub for the smoke test's
# event-driven pipe read -- records every addRead/removeRead call as
# ($fh, $cb) so a test can invoke the recorded callback directly (mirroring
# how the real LMS select() loop would call it once $fh becomes readable).
write_stub($stub_dir, 'Slim::Networking::Select', <<'END');
package Slim::Networking::Select;
our @ADD_READ_CALLS;
our @REMOVE_READ_CALLS;
sub addRead {
    my ($fh, $cb) = @_;
    push @ADD_READ_CALLS, [$fh, $cb];
}
sub removeRead {
    my ($fh) = @_;
    push @REMOVE_READ_CALLS, [$fh];
}
sub reset_calls { @ADD_READ_CALLS = (); @REMOVE_READ_CALLS = (); }
1;
END

# 260914-qn1 (Signature C, Fall d): errors[] recorder -- identical shape to
# t/44_soloist_control.t:275-303 (Control's own Status stub).
write_stub($stub_dir, 'Plugins::SpotOn::Status', <<'END');
package Plugins::SpotOn::Status;
our @RECORDED;
sub recordError {
    my $class = shift;
    push @RECORDED, [@_];
    shift @RECORDED while scalar @RECORDED > 30;
}
sub clearError {
    my ($class, $module, $key) = @_;
    return unless defined $key;
    @RECORDED = grep {
        !(($_->[1] // '') eq $module && defined($_->[3]) && $_->[3] eq $key)
    } @RECORDED;
}
sub hasError {
    my ($class, $module, $key) = @_;
    return 0 unless defined $key;
    return scalar grep {
        ($_->[1] // '') eq $module && defined($_->[3]) && $_->[3] eq $key
    } @RECORDED;
}
1;
END

# Phase 74: Soloist.pm now `use`s JSON::XS::VersionOneAndTwo (auto-patch
# JSON parsing) -- stub it so `require Plugins::SpotOn::Soloist` still
# loads in this sandbox (delegates to JSON::PP, mirrors t/07/t/09/etc.).
write_stub($stub_dir, 'JSON::XS::VersionOneAndTwo', <<'END');
package JSON::XS::VersionOneAndTwo;
use parent 'Exporter';
our @EXPORT = qw(from_json to_json);
use JSON::PP ();
sub from_json { JSON::PP::decode_json($_[0]) }
sub to_json   { JSON::PP::encode_json($_[0]) }
1;
END

# ============================================================
# main:: constants
# ============================================================
BEGIN {
    no warnings 'redefine';
    *main::TRANSCODING = sub () { 0 };
    *main::WEBUI       = sub () { 0 };
    *main::SCANNER     = sub () { 0 };
    *main::INFOLOG     = sub () { 0 };
    *main::ISWINDOWS   = sub () { 0 };
    *main::ISMAC       = sub () { 0 };
    *main::PERFMON     = sub () { 0 };
}

unshift @INC, $stub_dir, $project_dir;

require Slim::Utils::Prefs;
Slim::Utils::Prefs->import();
require Slim::Utils::Log;
Slim::Utils::Log->import();
require Slim::Utils::OSDetect;
require Slim::Networking::SimpleAsyncHTTP;
require Plugins::SpotOn::Plugin;

require_ok('Plugins::SpotOn::Soloist')
    or BAIL_OUT("Failed to load Plugins::SpotOn::Soloist");

Plugins::SpotOn::Soloist::init();

# Force the arch path deterministically for the whole file.
$Slim::Utils::OSDetect::osArch = 'x86_64';

# ============================================================
# D-03 completion: the Phase-72 per-track launcher generator is retired --
# none of its symbols exist on the module anymore.
# ============================================================
{
    ok(!Plugins::SpotOn::Soloist->can('ensureLauncher'), "ensureLauncher() no longer exists (D-03 retirement)");
    ok(!Plugins::SpotOn::Soloist->can('_launcherScript'), "_launcherScript() no longer exists (D-03 retirement)");
    ok(!Plugins::SpotOn::Soloist->can('launcherPath'),    "launcherPath() no longer exists (D-03 retirement)");
    ok(!Plugins::SpotOn::Soloist->can('dataDir'),         "the Phase-72 shared dataDir() no longer exists (D-03 retirement)");
    ok(!Plugins::SpotOn::Soloist->can('isPaired'),         "the Phase-72 shared isPaired() no longer exists (D-03 retirement)");
}

# ============================================================
# Test: dataDirForClient() / cacheDirForClient() shapes (D-01/D-02) --
# mac cleaning (colons stripped) + players/<mac>/{data,cache} prefix.
# ============================================================
{
    my $dataDir = Plugins::SpotOn::Soloist::dataDirForClient('aa:bb:cc:dd:ee:ff');
    like($dataDir, qr{players/aabbccddeeff/data$}, "dataDirForClient() strips colons and nests under players/<mac>/data");

    my $cacheDir = Plugins::SpotOn::Soloist::cacheDirForClient('aa:bb:cc:dd:ee:ff');
    like($cacheDir, qr{players/aabbccddeeff/cache$}, "cacheDirForClient() strips colons and nests under players/<mac>/cache");

    isnt($dataDir, $cacheDir, "data and cache dirs for the same player are distinct paths");

    my $dataDir2 = Plugins::SpotOn::Soloist::dataDirForClient('11:22:33:44:55:66');
    isnt($dataDir, $dataDir2, "different players get different data dirs");
}

# ============================================================
# Test: isPairedForClient() -- settings/Users/ non-empty (Phase 82, § S-10).
# Replaces the retired "any non-dot entry in the data dir" heuristic, which
# false-positived on a never-paired daemon's own startup artefacts.
# ============================================================
{
    is(Plugins::SpotOn::Soloist::isPairedForClient('aa:bb:cc:dd:ee:01'), 0,
        "isPairedForClient() is 0 when the per-player data dir does not exist");

    my $mac = 'aa:bb:cc:dd:ee:02';
    my $dir = Plugins::SpotOn::Soloist::dataDirForClient($mac);
    make_path($dir);

    is(Plugins::SpotOn::Soloist::isPairedForClient($mac), 0,
        "isPairedForClient() is 0 on an empty data dir");

    # S-10 false-positive case: only the daemon's own startup artefacts
    # exist (soloist.pid, ws.port, ws.addr, cache/, crashpad/) -- no
    # settings/ at all. The old heuristic (any non-dot entry) said 1 here;
    # the replacement must say 0.
    open(my $pidfh, '>', "$dir/soloist.pid") or die $!;
    print $pidfh '12345';
    close($pidfh);
    open(my $portfh, '>', "$dir/ws.port") or die $!;
    print $portfh '1234';
    close($portfh);
    open(my $addrfh, '>', "$dir/ws.addr") or die $!;
    print $addrfh '127.0.0.1';
    close($addrfh);
    make_path("$dir/cache", "$dir/crashpad");

    is(Plugins::SpotOn::Soloist::isPairedForClient($mac), 0,
        "isPairedForClient() is 0 when only daemon start artefacts exist (soloist.pid, ws.port, cache/, crashpad/) -- the S-10 false-positive case");

    make_path("$dir/settings/Users/testuser-user");
    open(my $prefsfh, '>', "$dir/settings/Users/testuser-user/prefs") or die $!;
    print $prefsfh 'core.clock_delta=0';
    close($prefsfh);

    is(Plugins::SpotOn::Soloist::isPairedForClient($mac), 1,
        "isPairedForClient() is 1 once settings/Users/<user>/prefs exists");

    my $mac2 = 'aa:bb:cc:dd:ee:03';
    my $dir2 = Plugins::SpotOn::Soloist::dataDirForClient($mac2);
    make_path("$dir2/settings/Users");

    is(Plugins::SpotOn::Soloist::isPairedForClient($mac2), 0,
        "isPairedForClient() is 0 when settings/Users exists but is empty");
}

# ============================================================
# Test: readKey() -- returns stored key content, undef when absent.
# ============================================================
{
    is(Plugins::SpotOn::Soloist::readKey(), undef, "readKey() returns undef when no spak-key is stored");

    my $KEY = 'spak_' . ('Z' x 40) . '_daemon_test_key';
    Plugins::SpotOn::Soloist->storeKey($KEY);

    is(Plugins::SpotOn::Soloist::readKey(), $KEY, "readKey() returns the stored spak-key content verbatim");

    Plugins::SpotOn::Soloist->clearKey();
    is(Plugins::SpotOn::Soloist::readKey(), undef, "readKey() returns undef again after clearKey()");
}

# ============================================================
# Test: Plugins::SpotOn::Unified::SoloistDaemon isolated-require + _spawnArgs()
# (D-05, T-73-01 -- hard-coded 127.0.0.1:0 WS bind, both per-player dirs)
# ============================================================
require_ok('Plugins::SpotOn::Unified::SoloistDaemon')
    or BAIL_OUT("Failed to load Plugins::SpotOn::Unified::SoloistDaemon");

{
    my $dataDir  = Plugins::SpotOn::Soloist::dataDirForClient('aa:bb:cc:dd:ee:ff');
    my $cacheDir = Plugins::SpotOn::Soloist::cacheDirForClient('aa:bb:cc:dd:ee:ff');

    my @args = Plugins::SpotOn::Unified::SoloistDaemon->_spawnArgs(
        '/fake/soloist', 'the-spak-key', 'Living Room',
        $dataDir, $cacheDir, 40,
    );

    is_deeply(
        \@args,
        [ '/fake/soloist', '-n', 'Living Room', '-k', 'the-spak-key',
          '-D', $dataDir, '-C', $cacheDir, '-z', 1024, '-w', '127.0.0.1:0', '-i', 40 ],
        "j58 argv: _spawnArgs() builds the expected argv, carrying -z 1024, -w 127.0.0.1:0 and both per-player dirs (D-05, GH #208)"
    );
}

# ============================================================
# Task 1 (83.2-01, D-03): _spawnArgs() optional 7th $verbose parameter --
# '-v' appended as the LAST element when the daemon runs with
# diagnosticMode on (D-03 measurement need, RESEARCH Sec 1: -v is a pure
# log-level switch, CHANGELOG-1.3.8.68.md's only CLI addition). Existing
# fourteen-element ordering must stay unchanged so t/28 and the 6-arg case
# above keep passing.
# ============================================================
{
    my $dataDir  = Plugins::SpotOn::Soloist::dataDirForClient('aa:bb:cc:dd:ee:ff');
    my $cacheDir = Plugins::SpotOn::Soloist::cacheDirForClient('aa:bb:cc:dd:ee:ff');

    my @args = Plugins::SpotOn::Unified::SoloistDaemon->_spawnArgs(
        '/fake/soloist', 'the-spak-key', 'Living Room',
        $dataDir, $cacheDir, 40, 1,
    );

    is_deeply(
        \@args,
        [ '/fake/soloist', '-n', 'Living Room', '-k', 'the-spak-key',
          '-D', $dataDir, '-C', $cacheDir, '-z', 1024, '-w', '127.0.0.1:0', '-i', 40, '-v' ],
        "j58 argv: _spawnArgs() with verbose=1 appends '-v' as the 16th and last element (D-03)"
    );
}

{
    my $dataDir  = Plugins::SpotOn::Soloist::dataDirForClient('aa:bb:cc:dd:ee:ff');
    my $cacheDir = Plugins::SpotOn::Soloist::cacheDirForClient('aa:bb:cc:dd:ee:ff');

    my @args = Plugins::SpotOn::Unified::SoloistDaemon->_spawnArgs(
        '/fake/soloist', 'the-spak-key', 'Living Room',
        $dataDir, $cacheDir, 40, 0,
    );

    is_deeply(
        \@args,
        [ '/fake/soloist', '-n', 'Living Room', '-k', 'the-spak-key',
          '-D', $dataDir, '-C', $cacheDir, '-z', 1024, '-w', '127.0.0.1:0', '-i', 40 ],
        "j58 argv: _spawnArgs() with verbose=0 leaves the argv unchanged, no '-v' (D-03)"
    );
}

# GH #208 (quick 261111-j58): the cache-size limit is a named constant; the
# literal 1024 is used on purpose so a changed constant is caught.
is( Plugins::SpotOn::Unified::SoloistDaemon->can('SOLOIST_CACHE_LIMIT_MB')
        ? Plugins::SpotOn::Unified::SoloistDaemon->SOLOIST_CACHE_LIMIT_MB : undef,
    1024, 'j58 argv: SOLOIST_CACHE_LIMIT_MB is 1024 (GH #208)' );

# ============================================================
# CR-S3 (Phase 77 Plan 02, RESEARCH Pitfall 4): first-ever coverage for
# _pollWsPort/_pollHttpPort. These two functions look structurally
# identical but diverge in failure semantics (WS calls stop() on
# exhaustion, HTTP does NOT -- WR-07 idle-daemon protection). These tests
# pin that divergence through the shared _pollPortScaffold() extraction.
#
# Instances are constructed directly via the stubbed Accessor::new (bless
# []) rather than SoloistDaemon->new(...), which would spawn a real
# process -- these tests exercise the poll functions in isolation.
# ============================================================

package Test::FakeDaemonProc;
sub new   { my ($class, $alive) = @_; return bless { alive => $alive }, $class; }
sub alive { return $_[0]->{alive}; }
sub die   { $_[0]->{alive} = 0; }

package main;

my $CRS3_MAX_ATTEMPTS = Plugins::SpotOn::Unified::SoloistDaemon::PORT_POLL_MAX_ATTEMPTS();

# Test 1: _pollWsPort exhausting max attempts with the process alive calls
# $self->stop() (failure semantics preserved).
{
    my $daemon = bless [], 'Plugins::SpotOn::Unified::SoloistDaemon';
    $daemon->mac('aa:bb:cc:dd:ee:10');
    $daemon->_proc(Test::FakeDaemonProc->new(1));
    $daemon->_wsPortPollAttempts(0);
    my $dataDir = tempdir(CLEANUP => 1);    # ws.port never written

    my $stopped = 0;
    no warnings 'redefine';
    local *Plugins::SpotOn::Unified::SoloistDaemon::stop = sub { $stopped++; };

    for (1 .. $CRS3_MAX_ATTEMPTS) {
        Plugins::SpotOn::Unified::SoloistDaemon::_pollWsPort($daemon, $dataDir);
    }

    is($stopped, 1,
        "CR-S3: _pollWsPort exhausting max attempts with process alive calls stop() (failure semantics preserved)");
}

# Test 2: _pollHttpPort exhausting max attempts does NOT call stop() and
# leaves the daemon runnable (WR-07 idle-daemon protection preserved).
{
    my $daemon = bless [], 'Plugins::SpotOn::Unified::SoloistDaemon';
    $daemon->mac('aa:bb:cc:dd:ee:11');
    $daemon->_proc(Test::FakeDaemonProc->new(1));
    $daemon->_httpPortPollAttempts(0);

    my ($fh, $tmppath) = File::Temp::tempfile(UNLINK => 1);
    close($fh);    # empty file -- -s is false, port never "announced"
    $daemon->_httpPortTmpfile($tmppath);

    my $stopped = 0;
    no warnings 'redefine';
    local *Plugins::SpotOn::Unified::SoloistDaemon::stop = sub { $stopped++; };

    for (1 .. $CRS3_MAX_ATTEMPTS) {
        Plugins::SpotOn::Unified::SoloistDaemon::_pollHttpPort($daemon);
    }

    is($stopped, 0,
        "CR-S3: _pollHttpPort exhausting max attempts does NOT call stop() (WR-07 idle-daemon protection preserved)");
    ok(defined $daemon->_httpPortTmpfile,
        "CR-S3: exhausted HTTP-port poll leaves the tmpfile path intact -- daemon stays pollable on demand (WR-07)");
}

# Test 3: a port file appearing on attempt N (< max) resolves the poll
# successfully for both variants (scaffold reschedule-then-resolve works).

# -- HTTP variant --
{
    my $daemon = bless [], 'Plugins::SpotOn::Unified::SoloistDaemon';
    $daemon->mac('aa:bb:cc:dd:ee:12');
    $daemon->_proc(Test::FakeDaemonProc->new(1));
    $daemon->_httpPortPollAttempts(0);

    my ($fh, $tmppath) = File::Temp::tempfile(UNLINK => 1);
    close($fh);
    $daemon->_httpPortTmpfile($tmppath);

    Plugins::SpotOn::Unified::SoloistDaemon::_pollHttpPort($daemon);
    is($daemon->_streamPort, undef,
        "CR-S3: _pollHttpPort attempt 1 (no port yet) does not resolve");
    ok(defined $daemon->_httpPortTmpfile,
        "CR-S3: _pollHttpPort attempt 1 reschedules, tmpfile path untouched");

    open(my $wfh, '>', $tmppath) or die $!;
    print $wfh "54321\n";
    close($wfh);

    Plugins::SpotOn::Unified::SoloistDaemon::_pollHttpPort($daemon);
    is($daemon->_streamPort, 54321,
        "CR-S3: _pollHttpPort resolves once the port file is written (scaffold reschedule works)");
    is($daemon->_httpPortTmpfile, undef,
        "CR-S3: _pollHttpPort success unlinks-and-clears the tmpfile (WR-07)");
    ok(!-f $tmppath, "CR-S3: _pollHttpPort success unlinks the tmpfile from disk");
}

# -- WS variant -- (stubs Plugins::SpotOn::Unified::SoloistWS so the
# on_found success body's require/new/connect never touches a real socket;
# the stub shadows the real module because $stub_dir precedes $project_dir
# in @INC)
{
    write_stub($stub_dir, 'Plugins::SpotOn::Unified::SoloistWS', <<'END');
package Plugins::SpotOn::Unified::SoloistWS;
our @NEW_CALLS;
sub new {
    my ($class, %args) = @_;
    push @NEW_CALLS, \%args;
    return bless { %args, connect_called => 0 }, $class;
}
sub connect { $_[0]->{connect_called}++; return 1; }
# Phase 82 Plan 01 Task 2: on_found now also does
# `$self->_ws->onEvent(sub { $ctl->onEvent(@_) });` before connect() -- this
# file-local stub is a test double for SoloistWS itself (not Control), so
# it just needs the accessor to exist, not do anything with the coderef.
sub onEvent    { my $self = shift; $self->{onEvent} = shift if @_; return $self->{onEvent}; }
sub disconnect { }
1;
END
    require Plugins::SpotOn::Unified::SoloistWS;

    # Phase 82 Plan 01 Task 2: Control recorder stub -- t/30 tests
    # SoloistDaemon's wiring, not Control's own state machine (that is
    # t/44_soloist_control.t's job), so a plain constructor recorder
    # suffices here.
    write_stub($stub_dir, 'Plugins::SpotOn::Soloist::Control', <<'END');
package Plugins::SpotOn::Soloist::Control;
our @NEW_CALLS;
our @REQUESTTRACK_CALLS;
sub new {
    my ($class, %args) = @_;
    push @NEW_CALLS, \%args;
    return bless { %args }, $class;
}
sub onEvent  { }
sub shutdown { }
sub for_client { return undef; }
# 260914-qn1 (Signature C, Fall b): recorder for on_found's replay of a
# pending deferred track request through the freshly-built Control.
sub requestTrack { my $self = shift; push @REQUESTTRACK_CALLS, [@_]; }
1;
END
    require Plugins::SpotOn::Soloist::Control;

    # 83.3-02 (D-12b/D-13): on_found now also calls
    # Quality->onDaemonReady($mac) right after _parseExpiryDays -- stub
    # Quality itself (not its Slim::Player::Client/SimpleAsyncHTTP/Login5
    # dependency chain, which t/50_soloist_quality.t already covers
    # exhaustively) so this file keeps testing SoloistDaemon's wiring only.
    # The stub shadows the real module because $stub_dir precedes
    # $project_dir in @INC, same convention as SoloistWS/Control above.
    write_stub($stub_dir, 'Plugins::SpotOn::Soloist::Quality', <<'END');
package Plugins::SpotOn::Soloist::Quality;
our @ON_DAEMON_READY_CALLS;
sub onDaemonReady { my ($class, $mac) = @_; push @ON_DAEMON_READY_CALLS, $mac; }
1;
END
    require Plugins::SpotOn::Soloist::Quality;

    my $daemon = bless [], 'Plugins::SpotOn::Unified::SoloistDaemon';
    $daemon->mac('aa:bb:cc:dd:ee:13');
    $daemon->_proc(Test::FakeDaemonProc->new(1));
    $daemon->_wsPortPollAttempts(0);
    $daemon->_spawnTime(time() - 5);

    my $dataDir    = tempdir(CLEANUP => 1);
    my $wsPortFile = catfile($dataDir, 'ws.port');

    Plugins::SpotOn::Unified::SoloistDaemon::_pollWsPort($daemon, $dataDir);
    is($daemon->_wsPort, undef,
        "CR-S3: _pollWsPort attempt 1 (no ws.port file yet) does not resolve");

    open(my $wfh, '>', $wsPortFile) or die $!;
    print $wfh "23456\n";
    close($wfh);

    Plugins::SpotOn::Unified::SoloistDaemon::_pollWsPort($daemon, $dataDir);
    is($daemon->_wsPort, 23456,
        "CR-S3: _pollWsPort resolves once ws.port is written with a fresh mtime (scaffold reschedule works)");
    is(scalar(@Plugins::SpotOn::Unified::SoloistWS::NEW_CALLS), 1,
        "CR-S3: _pollWsPort success path constructs exactly one SoloistWS instance");
    is(scalar(@Plugins::SpotOn::Soloist::Control::NEW_CALLS), 1,
        "on_found constructs exactly one Control (Phase 82)");
    ok((ref($Plugins::SpotOn::Unified::SoloistWS::NEW_CALLS[0]) eq 'HASH'
            && ref($daemon->_ws->onEvent) eq 'CODE'),
        "on_found hands Control->onEvent to the ws");
    is_deeply(\@Plugins::SpotOn::Soloist::Quality::ON_DAEMON_READY_CALLS, ['aa:bb:cc:dd:ee:13'],
        "83.3-02: on_found calls Quality->onDaemonReady(mac) exactly once, after _parseExpiryDays");

    Plugins::SpotOn::Unified::SoloistDaemon::stop($daemon);
    is($daemon->_control, undef, "stop() clears _control");
}

# Test 4 (GH #244, replaces the former mtime-vs-_spawnTime rule): the
# stale-file guard is an IDENTITY check. start() records the identity of a
# ws.port that survived its pre-spawn unlink (_staleWsPortSig); exactly that
# file is refused, and the daemon's own replacement of it is accepted.
{
    require Plugins::SpotOn::Unified::WsPortFile;
    my $daemon = bless [], 'Plugins::SpotOn::Unified::SoloistDaemon';
    $daemon->mac('aa:bb:cc:dd:ee:14');
    $daemon->_proc(Test::FakeDaemonProc->new(1));
    $daemon->_wsPortPollAttempts(0);
    $daemon->_spawnTime(time());

    my $dataDir    = tempdir(CLEANUP => 1);
    my $wsPortFile = catfile($dataDir, 'ws.port');
    open(my $wfh, '>', $wsPortFile) or die $!;
    print $wfh "9999\n";
    close($wfh);
    my (undef, $staleId) = Plugins::SpotOn::Unified::WsPortFile::readPort($wsPortFile);
    $daemon->_staleWsPortSig($staleId);

    Plugins::SpotOn::Unified::SoloistDaemon::_pollWsPort($daemon, $dataDir);
    is($daemon->_wsPort, undef,
        "#244: _pollWsPort refuses the ws.port that existed before the spawn (recorded stale identity)");

    open($wfh, '>', $wsPortFile) or die $!;
    print $wfh "23457\n";
    close($wfh);
    Plugins::SpotOn::Unified::SoloistDaemon::_pollWsPort($daemon, $dataDir);
    is($daemon->_wsPort, 23457,
        "#244: _pollWsPort accepts the daemon's own replacement of that file");
    Plugins::SpotOn::Unified::SoloistDaemon::stop($daemon);
}

# Test 5 (GH #244, THE regression): a filesystem whose clock lags the LMS host
# (network/FUSE-backed /config) stamps every fresh ws.port with an mtime BEFORE
# _spawnTime. The old guard `mtime >= _spawnTime` refused it on all 100 polls,
# stop()ped a healthy daemon after 10 s and looped forever with the backoff.
{
    my $daemon = bless [], 'Plugins::SpotOn::Unified::SoloistDaemon';
    $daemon->mac('aa:bb:cc:dd:ee:15');
    $daemon->_proc(Test::FakeDaemonProc->new(1));
    $daemon->_wsPortPollAttempts(0);
    $daemon->_spawnTime(time());

    my $dataDir    = tempdir(CLEANUP => 1);
    my $wsPortFile = catfile($dataDir, 'ws.port');
    open(my $wfh, '>', $wsPortFile) or die $!;
    print $wfh "34567\n";
    close($wfh);
    utime(time() - 100, time() - 100, $wsPortFile);    # the FS clock is 100 s behind the host

    Plugins::SpotOn::Unified::SoloistDaemon::_pollWsPort($daemon, $dataDir);
    is($daemon->_wsPort, 34567,
        "#244: _pollWsPort accepts a fresh ws.port whose mtime lags the host clock (no clock comparison)");
    Plugins::SpotOn::Unified::SoloistDaemon::stop($daemon);
}

# Test 6 (GH #244): start() removes the stale port files and remembers the
# identity of a ws.port it could NOT remove (_clearStalePortFiles).
{
    my $daemon = bless [], 'Plugins::SpotOn::Unified::SoloistDaemon';
    my $dataDir = tempdir(CLEANUP => 1);
    for my $f (qw(ws.addr ws.port soloist.pid)) {
        open(my $fh, '>', catfile($dataDir, $f)) or die $!;
        print $fh "12345\n";
        close($fh);
    }
    $daemon->_clearStalePortFiles($dataDir);
    ok(!-e catfile($dataDir, $_), "#244: _clearStalePortFiles removes stale $_") for qw(ws.addr ws.port soloist.pid);
    is($daemon->_staleWsPortSig, undef, "#244: nothing survived -> no stale identity recorded");
}

SKIP: {
    skip 'unlink cannot be made to fail as root', 4 if $> == 0;

    my $daemon = bless [], 'Plugins::SpotOn::Unified::SoloistDaemon';
    $daemon->mac('aa:bb:cc:dd:ee:17');
    $daemon->_proc(Test::FakeDaemonProc->new(1));
    $daemon->_wsPortPollAttempts(0);
    $daemon->_spawnTime(time());

    my $dataDir    = tempdir(CLEANUP => 1);
    my $wsPortFile = catfile($dataDir, 'ws.port');
    open(my $wfh, '>', $wsPortFile) or die $!;
    print $wfh "8888\n";
    close($wfh);
    chmod 0500, $dataDir;    # unlink() now fails: the stale file survives
    $daemon->_clearStalePortFiles($dataDir);
    ok(-e $wsPortFile, "#244 precondition: the stale ws.port survived the unlink");
    ok(defined $daemon->_staleWsPortSig, "#244: _clearStalePortFiles recorded the identity of the survivor");

    Plugins::SpotOn::Unified::SoloistDaemon::_pollWsPort($daemon, $dataDir);
    is($daemon->_wsPort, undef, "#244: the surviving stale ws.port is not read as this run's port");

    chmod 0700, $dataDir;
    open($wfh, '>', $wsPortFile) or die $!;
    print $wfh "8889\n";
    close($wfh);
    Plugins::SpotOn::Unified::SoloistDaemon::_pollWsPort($daemon, $dataDir);
    is($daemon->_wsPort, 8889, "#244: the daemon's replacement of the stale file is accepted");
    Plugins::SpotOn::Unified::SoloistDaemon::stop($daemon);
}

# Test 7 (GH #244): when the poll is exhausted, a second WARN names the state
# of ws.port (present/absent, size, mtime minus spawn, content shape, entries,
# fs type), so a report from an environment we cannot reproduce decides the
# cause instead of guessing it.
{
    require Plugins::SpotOn::Unified::WsPortFile;
    my $daemon = bless [], 'Plugins::SpotOn::Unified::SoloistDaemon';
    $daemon->mac('aa:bb:cc:dd:ee:18');
    $daemon->_proc(Test::FakeDaemonProc->new(1));
    $daemon->_wsPortPollAttempts(0);
    $daemon->_spawnTime(time());

    my $dataDir    = tempdir(CLEANUP => 1);
    my $wsPortFile = catfile($dataDir, 'ws.port');
    open(my $wfh, '>', $wsPortFile) or die $!;
    print $wfh "7777\n";
    close($wfh);
    my (undef, $id) = Plugins::SpotOn::Unified::WsPortFile::readPort($wsPortFile);
    $daemon->_staleWsPortSig($id);    # refused on every poll -> exhaustion

    @Slim::Utils::Log::logged = ();
    no warnings 'redefine';
    local *Plugins::SpotOn::Unified::SoloistDaemon::stop = sub { 1 };
    Plugins::SpotOn::Unified::SoloistDaemon::_pollWsPort($daemon, $dataDir) for 1 .. $CRS3_MAX_ATTEMPTS;

    my @state = grep { defined $_ && /ws\.port state/ } @Slim::Utils::Log::logged;
    is(scalar(@state), 1, "#244: exhaustion with a live process logs exactly one ws.port state line");
    like($state[0] // '', qr/mac=aa:bb:cc:dd:ee:18/, "#244: the state line names the player");
    like($state[0] // '', qr/ws\.port present.*size=5.*mtime_minus_spawn=-?\d+s.*content=decimal/,
        "#244: the state line carries size, mtime-minus-spawn and content shape of the refused file");
    ok(scalar(grep { defined $_ && /did not announce ws\.port in time - stopping/ } @Slim::Utils::Log::logged),
        "#244: the original did-not-announce warning is still logged unchanged");

    # no file at all
    my $daemon2 = bless [], 'Plugins::SpotOn::Unified::SoloistDaemon';
    $daemon2->mac('aa:bb:cc:dd:ee:19');
    $daemon2->_proc(Test::FakeDaemonProc->new(1));
    $daemon2->_wsPortPollAttempts(0);
    $daemon2->_spawnTime(time());
    my $emptyDir = tempdir(CLEANUP => 1);
    @Slim::Utils::Log::logged = ();
    Plugins::SpotOn::Unified::SoloistDaemon::_pollWsPort($daemon2, $emptyDir) for 1 .. $CRS3_MAX_ATTEMPTS;
    my ($absent) = grep { defined $_ && /ws\.port state/ } @Slim::Utils::Log::logged;
    like($absent // '', qr/ws\.port absent/, "#244: the state line says absent when the daemon never wrote the file");
}

# ============================================================
# 82-12 Task 3, WR-02 (82-REVIEW.md): start() tears down an existing
# Control/WS pair BEFORE building new ones -- the crash-respawn path calls
# start() without a preceding stop(), and without this teardown the old
# Control's watchdog timer used to survive to fire `playlist jump +1`
# against the NEW daemon up to WATCHDOG_ROUND_S later (D-02/D-03's blind
# jump, now from an instance nobody observes).
#
# start() does much more than the teardown (Proc::Background spawn,
# tempfile, env juggling, ...) -- these tests stub
# Slim::Player::Client::getClient to return undef, so start() warns "no
# client found" and returns IMMEDIATELY after the teardown call, without
# touching any of that. Proc::Background is stubbed too (not installed in
# this sandbox) purely so the unconditional `require Proc::Background;`
# a few lines above the client check does not abort the whole test file --
# nothing here calls Proc::Background->new.
# ============================================================

# Task 1 (83.3-03, D-06): extended beyond the original bare-bless stub --
# the smoke test below needs `new` to record its args (so a test can inspect
# the argv/opts a real spawn would have received) and return a
# Test::FakeSmokeProc with settable alive/wait (status word, i.e. rc << 8)
# and a counted `die`, plus a $SPAWN_DIE switch that makes `new` die (proves
# smokeTest's spawn-failure branch). None of the EXISTING tests below this
# point ever reach Proc::Background->new (start() bails out earlier on "no
# client found"), so this extension is purely additive.
write_stub($stub_dir, 'Proc::Background', <<'END');
package Proc::Background;
our $SPAWN_DIE = 0;
our @NEW_CALLS;
sub new {
    my ($class, $opts, @args) = @_;
    die "Proc::Background::SPAWN_DIE: simulated spawn failure\n" if $SPAWN_DIE;
    my $proc = Test::FakeSmokeProc->new($opts);
    # 79-55: env snapshot at spawn time (additive; older blocks ignore it)
    push @NEW_CALLS, { opts => $opts, args => [@args], proc => $proc, env => { %ENV } };
    return $proc;
}
sub reset_calls { @NEW_CALLS = (); $SPAWN_DIE = 0; }

# Test::FakeSmokeProc -- unlike the bare-bless stub the pre-83.3-03 tests
# used (never reached, since start() bails before Proc::Background->new),
# this one actually dup()s the stdout handle it was given (mirroring what a
# REAL fork()+exec() child does with its inherited fd) -- smokeTest()
# legitimately closes its own copy of the pipe write-end right after
# spawning (matching production behavior against a real child), so a test
# needs its OWN independent fd to write "child output" into after that
# point. write_handle() exposes that dup so a test can feed bytes into the
# same pipe the module's sysread() reads from.
package Test::FakeSmokeProc;
sub new {
    my ($class, $opts) = @_;
    my $self = bless { alive => 1, status => 0, die_count => 0 }, $class;
    if ($opts && $opts->{stdout}) {
        open(my $dup, '>&', $opts->{stdout}) or warn "Test::FakeSmokeProc: dup failed: $!";
        $self->{stdout_dup} = $dup;
    }
    return $self;
}
sub alive        { return $_[0]->{alive}; }
sub wait         { return $_[0]->{status}; }
sub die          { $_[0]->{alive} = 0; $_[0]->{die_count}++; }
sub die_count    { return $_[0]->{die_count}; }
sub pid          { return 99999; }
sub write_handle { return $_[0]->{stdout_dup}; }
sub set_alive    { $_[0]->{alive}  = $_[1]; }
sub set_status   { $_[0]->{status} = $_[1]; }
1;
END
require Proc::Background;

write_stub($stub_dir, 'Slim::Player::Client', <<'END');
package Slim::Player::Client;
sub getClient { return undef; }
1;
END
require Slim::Player::Client;

# --- WR-02: Fall A -- start() on a Helper with an existing Control AND an
# existing WS: shutdown()/disconnect() run, Control BEFORE WS, both
# before start() bails out on "no client found" ---
{
    my @order;
    no warnings 'redefine';
    local *Plugins::SpotOn::Soloist::Control::shutdown    = sub { push @order, 'control_shutdown'; };
    local *Plugins::SpotOn::Unified::SoloistWS::disconnect = sub { push @order, 'ws_disconnect'; };

    my $daemon = bless [], 'Plugins::SpotOn::Unified::SoloistDaemon';
    $daemon->mac('aa:bb:cc:dd:ee:20');
    my $oldControl = Plugins::SpotOn::Soloist::Control->new(mac => $daemon->mac);
    my $oldWs      = Plugins::SpotOn::Unified::SoloistWS->new(mac => $daemon->mac);
    $daemon->_control($oldControl);
    $daemon->_ws($oldWs);

    Plugins::SpotOn::Unified::SoloistDaemon::start($daemon);

    is_deeply(\@order, [ 'control_shutdown', 'ws_disconnect' ],
        "WR-02: Fall A -- start() tears down the old Control before the old WS, both before returning");
    is($daemon->_control, undef, "WR-02: Fall A -- _control is undef after the teardown");
    is($daemon->_ws, undef, "WR-02: Fall A -- _ws is undef after the teardown");
}

# --- WR-02: Fall B -- start() on a fresh Helper without _control/_ws:
# nothing to tear down, no error ---
{
    my $daemon = bless [], 'Plugins::SpotOn::Unified::SoloistDaemon';
    $daemon->mac('aa:bb:cc:dd:ee:21');

    my $ok = eval { Plugins::SpotOn::Unified::SoloistDaemon::start($daemon); 1 };
    ok($ok, "WR-02: Fall B -- start() on a fresh Helper (no _control/_ws) does not die" . ($ok ? '' : ": $@"));
    is($daemon->_control, undef, "WR-02: Fall B -- _control stays undef");
    is($daemon->_ws, undef, "WR-02: Fall B -- _ws stays undef");
}

# --- WR-02: Fall C -- no orphaned timer: the OLD Control's own armed
# timer is gone from the registry after the respawn teardown runs -- not
# merely "a new instance exists" (see the @TIMERS enhancement above) ---
{
    no warnings 'redefine';
    local *Plugins::SpotOn::Soloist::Control::shutdown = sub {
        my $self = shift;
        Slim::Utils::Timers::killTimers($self, \&Test::WR02FakeWatchdog::fire);
    };

    my $daemon = bless [], 'Plugins::SpotOn::Unified::SoloistDaemon';
    $daemon->mac('aa:bb:cc:dd:ee:22');
    my $oldControl = Plugins::SpotOn::Soloist::Control->new(mac => $daemon->mac);
    $daemon->_control($oldControl);

    # Simulate the old Control's own armed watchdog-style timer
    # (WATCHDOG_ROUND_S, Control.pm), registered against the OLD instance.
    Slim::Utils::Timers::setTimer($oldControl, time() + 10, \&Test::WR02FakeWatchdog::fire);
    ok((grep { $_->[0] == $oldControl } @Slim::Utils::Timers::TIMERS),
        "WR-02: Fall C -- precondition: the old Control's timer is registered before the respawn");

    Plugins::SpotOn::Unified::SoloistDaemon::start($daemon);

    ok(!(grep { $_->[0] == $oldControl } @Slim::Utils::Timers::TIMERS),
        "WR-02: Fall C -- no timer entry points at the OLD Control instance after the respawn teardown");
}

# ============================================================
# Signature C (260914-qn1): SoloistDaemon-level deferral
# ============================================================

# Fall a (unit-level, mirrors Control's own Schritt-1 assertions): a direct
# deferTrackRequest call sets _pendingTrackRequest, neither callback fires.
# Must-fail proof: a no-op deferTrackRequest (or one that does not set the
# field) leaves _pendingTrackRequest undef -- this assertion goes red.
{
    my $daemon = bless [], 'Plugins::SpotOn::Unified::SoloistDaemon';
    $daemon->mac('aa:bb:cc:dd:ee:30');

    my ($success_called, $error_called);
    Plugins::SpotOn::Unified::SoloistDaemon::deferTrackRequest($daemon, 'spoton://track:sigc01', 1500, {
        successCb => sub { $success_called = 1; },
        errorCb   => sub { $error_called = 1; },
    });

    ok(defined $daemon->_pendingTrackRequest, "Fall a: _pendingTrackRequest is set after deferTrackRequest");
    ok(!$success_called, "Fall a: successCb does not fire on defer");
    ok(!$error_called, "Fall a: errorCb does not fire on defer");

    # Cleanup: this Fall's deferral is deliberately left unresolved (its
    # own precondition) -- kill the timer explicitly so it does not bleed
    # into Fall d's fire_due(now+TTL+1) sweep below (global registry, not
    # scoped per-Fall).
    Slim::Utils::Timers::killTimers($daemon, \&Plugins::SpotOn::Unified::SoloistDaemon::_pendingTrackTimeout);
}

# Fall a-2 (Fall-5 supersession, same convention as Control.pm:818-821): a
# second deferTrackRequest on the SAME daemon before the first resolves
# supersedes it. Must-fail proof: without the killTimers+supersede step,
# the first request's errorCb stays silent and two timer entries end up
# pointing at $daemon (the @Slim::Utils::Timers::TIMERS grep count for this
# daemon goes to 2, not 1) -- both assertions below go red.
{
    my $daemon = bless [], 'Plugins::SpotOn::Unified::SoloistDaemon';
    $daemon->mac('aa:bb:cc:dd:ee:31');

    my ($first_error_count, @first_error_args);
    Plugins::SpotOn::Unified::SoloistDaemon::deferTrackRequest($daemon, 'spoton://track:sigc02a', 0, {
        errorCb => sub { $first_error_count++; @first_error_args = @_; },
    });
    Plugins::SpotOn::Unified::SoloistDaemon::deferTrackRequest($daemon, 'spoton://track:sigc02b', 0, {
        errorCb => sub { },
    });

    is($first_error_count, 1, "Fall a-2: the FIRST request's errorCb fires exactly once on supersession");
    is_deeply(\@first_error_args, ['PROBLEM_OPENING', 'superseded'], "Fall a-2: the FIRST request's errorCb fires with PROBLEM_OPENING/superseded");
    is($daemon->_pendingTrackRequest->{uri}, 'spoton://track:sigc02b', "Fall a-2: the SECOND request is now the one held in _pendingTrackRequest");
    is(scalar(grep { $_->[0] == $daemon } @Slim::Utils::Timers::TIMERS), 1, "Fall a-2: only ONE timer entry points at this daemon (the old one was killed)");

    # Cleanup: the SECOND request's timer is a deliberately-unresolved
    # precondition of THIS Fall (it is never meant to fire here) -- left
    # armed it would bleed into Fall d's fire_due(now+TTL+1) sweep below
    # (a global timer registry, not scoped per-Fall) and double-count its
    # Status::RECORDED entry. Kill it explicitly once this Fall's own
    # assertions are done with it.
    Slim::Utils::Timers::killTimers($daemon, \&Plugins::SpotOn::Unified::SoloistDaemon::_pendingTrackTimeout);
}

# Fall-0 (value gate, 82-44/D-12): superseded -- PENDING_TRACK_TTL_S no
# longer holds an independent 25s value; it delegates to
# Plugins::SpotOn::Unified::DeferBudget::TOTAL_DEFER_BUDGET_S, the ONE 20s
# budget shared with Control::WS_RETRY_TTL_S (D-12). This gate now asserts
# the exact value. Must-fail proof: a revert to
# `Time::HiRes::time() + 25` in SoloistDaemon.pm (bypassing DeferBudget)
# turns this red while leaving Fall d below green (proving THIS gate, not
# that one, catches the regression).
{
    is(Plugins::SpotOn::Unified::SoloistDaemon::PENDING_TRACK_TTL_S(), 20, "Fall-0: PENDING_TRACK_TTL_S == 20 (82-44/D-12, EIN Gesamtbudget statt der bisherigen Einzel-TTL 25)");
}

# --- D-12 (82-46 Task 2, WR-04, DeferBudget direkt): deadlineFor liest
# eine bereits gesetzte deferDeadline weiter, statt sie neu zu berechnen;
# ein leerer Hashref bekommt beim ersten Aufruf eine Frist, ein zweiter
# Aufruf auf DEMSELBEN Hashref liefert dieselbe Frist zurueck (kein
# Neuberechnen bei wiederholter Weiterreichung). Muss-Fehlschlag (M-E,
# mechanisch in diesem Plans <verify> vorgefuehrt): ein Rueckbau von
# `//=` auf `=` in DeferBudget.pm laesst die erste Assertion hier rot
# fallen (42 wird ignoriert, eine frische Zeit kommt zurueck). ---
{
    require Plugins::SpotOn::Unified::DeferBudget;

    is(Plugins::SpotOn::Unified::DeferBudget::deadlineFor({ deferDeadline => 42 }), 42,
        "D-12: deadlineFor liest eine vorgesetzte deferDeadline anstatt neu zu rechnen (M-E)");

    my $o = {};
    my $d = Plugins::SpotOn::Unified::DeferBudget::deadlineFor($o);
    is(Plugins::SpotOn::Unified::DeferBudget::deadlineFor($o), $d,
        "D-12: ein zweiter deadlineFor-Aufruf auf DEMSELBEN Hashref liefert dieselbe Frist zurueck");
    is($o->{deferDeadline}, $d,
        "D-12: deadlineFor persistiert die berechnete Frist in \$opts");
}

# --- D-12 (82-46 Task 2, WR-04, SoloistDaemon als Verbraucher):
# deferTrackRequest liest eine vorgesetzte deferDeadline aus $opts,
# statt selbst Time::HiRes::time()+PENDING_TRACK_TTL_S zu rechnen.
# Muss-Fehlschlag (M-O, namentlich benannt, nicht in diesem Plans
# <verify> mechanisch vorgefuehrt -- s. SUMMARY): ein Rueckbau von
# SoloistDaemon.pm's `deadlineFor($opts)`-Aufruf auf eine unabhaengige
# `Time::HiRes::time() + PENDING_TRACK_TTL_S`-Berechnung laesst die
# Assertion unten rot fallen (der Timer-Eintrag traegt dann eine
# FRISCHE Zeit statt der vorgesetzten 1234567890.5). ---
{
    my $daemon = bless [], 'Plugins::SpotOn::Unified::SoloistDaemon';
    $daemon->mac('aa:bb:cc:dd:ee:46');

    Plugins::SpotOn::Unified::SoloistDaemon::deferTrackRequest($daemon, 'spoton://track:d12', 0, {
        errorCb => sub { }, deferDeadline => 1234567890.5,
    });

    my ($entry) = grep { $_->[0] == $daemon } @Slim::Utils::Timers::TIMERS;
    is($entry->[1], 1234567890.5,
        "D-12: SoloistDaemon liest die vorgesetzte Frist anstatt sie selbst zu berechnen (M-O)");

    # Cleanup: same convention as Fall a/a-2 above -- do not leave this
    # Fall's own timer armed for Fall d's later fire_due() sweep.
    Slim::Utils::Timers::killTimers($daemon, \&Plugins::SpotOn::Unified::SoloistDaemon::_pendingTrackTimeout);
}

# Fall b (on_found resolves the deferral): build a daemon exactly like the
# earlier "Test 3" WS-variant setup. Must-fail proof: removing the
# on_found replay insertion leaves @REQUESTTRACK_CALLS empty and
# _pendingTrackRequest still set after _pollWsPort resolves.
{
    @Plugins::SpotOn::Soloist::Control::REQUESTTRACK_CALLS = ();

    my $daemon = bless [], 'Plugins::SpotOn::Unified::SoloistDaemon';
    $daemon->mac('aa:bb:cc:dd:ee:32');
    $daemon->_proc(Test::FakeDaemonProc->new(1));
    $daemon->_wsPortPollAttempts(0);
    $daemon->_spawnTime(time() - 5);

    my $successCb = sub { };
    my $errorCb   = sub { };
    Plugins::SpotOn::Unified::SoloistDaemon::deferTrackRequest($daemon, 'spoton://track:sigc03', 4200, {
        successCb => $successCb, errorCb => $errorCb,
    });

    my $dataDir    = tempdir(CLEANUP => 1);
    my $wsPortFile = catfile($dataDir, 'ws.port');

    Plugins::SpotOn::Unified::SoloistDaemon::_pollWsPort($daemon, $dataDir);

    open(my $wfh, '>', $wsPortFile) or die $!;
    print $wfh "34567\n";
    close($wfh);

    Plugins::SpotOn::Unified::SoloistDaemon::_pollWsPort($daemon, $dataDir);

    is(scalar(@Plugins::SpotOn::Soloist::Control::REQUESTTRACK_CALLS), 1, "Fall b: exactly one Control->requestTrack call after on_found resolves");
    is($Plugins::SpotOn::Soloist::Control::REQUESTTRACK_CALLS[0][0], 'spoton://track:sigc03', "Fall b: the replayed call carries the deferred uri");
    is($Plugins::SpotOn::Soloist::Control::REQUESTTRACK_CALLS[0][1], 4200, "Fall b: the replayed call carries the deferred posMs");
    ok($Plugins::SpotOn::Soloist::Control::REQUESTTRACK_CALLS[0][2]{successCb} == $successCb, "Fall b: the replayed call carries the SAME successCb reference (not a copy)");
    ok($Plugins::SpotOn::Soloist::Control::REQUESTTRACK_CALLS[0][2]{errorCb} == $errorCb, "Fall b: the replayed call carries the SAME errorCb reference (not a copy)");
    is($daemon->_pendingTrackRequest, undef, "Fall b: _pendingTrackRequest is undef after on_found resolves it");
}

# Fall d (TTL fallback, mirrors t/44:5245-5277 almost exactly): must-fail
# proof: a _pendingTrackTimeout that fires errorCb but skips the
# recordError call passes the errorCb assertion but fails the RECORDED
# count assertion -- both must be present, not just one.
{
    @Plugins::SpotOn::Status::RECORDED = ();

    my $daemon = bless [], 'Plugins::SpotOn::Unified::SoloistDaemon';
    $daemon->mac('aa:bb:cc:dd:ee:33');

    my ($success_called, $error_called, @error_args);
    Plugins::SpotOn::Unified::SoloistDaemon::deferTrackRequest($daemon, 'spoton://track:sigc04', 0, {
        successCb => sub { $success_called = 1; },
        errorCb   => sub { $error_called++; @error_args = @_; },
    });
    ok(defined $daemon->_pendingTrackRequest, "Fall d: precondition -- deferred before the TTL fires");

    Slim::Utils::Timers::fire_due(Time::HiRes::time() + Plugins::SpotOn::Unified::SoloistDaemon::PENDING_TRACK_TTL_S() + 1);

    is($daemon->_pendingTrackRequest, undef, "Fall d: _pendingTrackRequest is undef after the TTL fires");
    ok(!$success_called, "Fall d: successCb never fires on TTL expiry");
    ok($error_called, "Fall d: errorCb fires on TTL expiry");
    is_deeply(\@error_args, ['PROBLEM_OPENING', 'Soloist daemon not ready'], "Fall d: errorCb fires with the exact unchanged error shape");
    is(scalar(@Plugins::SpotOn::Status::RECORDED), 1, "Fall d: exactly one Status errors[] entry recorded");
    is($Plugins::SpotOn::Status::RECORDED[0][0], 'warn', "Fall d: RECORDED entry level is warn");
    is($Plugins::SpotOn::Status::RECORDED[0][1], 'Soloist', "Fall d: RECORDED entry module is Soloist");
    like($Plugins::SpotOn::Status::RECORDED[0][2], qr/timed out/, "Fall d: RECORDED entry message mentions timed out");
}

# Fall e (teardown release, mirrors the WR-02 block's own shape): must-fail
# proof: without Task 1 step 6, errorCb never fires and the timer survives
# teardown -- both assertions below go red.
{
    my $daemon = bless [], 'Plugins::SpotOn::Unified::SoloistDaemon';
    $daemon->mac('aa:bb:cc:dd:ee:34');

    my ($error_called, @error_args);
    Plugins::SpotOn::Unified::SoloistDaemon::deferTrackRequest($daemon, 'spoton://track:sigc05', 0, {
        errorCb => sub { $error_called++; @error_args = @_; },
    });

    ok((grep { $_->[0] == $daemon } @Slim::Utils::Timers::TIMERS),
        "Fall e: precondition -- a timer is registered against this daemon before teardown");

    Plugins::SpotOn::Unified::SoloistDaemon::_shutdownExistingControl($daemon);

    is($daemon->_pendingTrackRequest, undef, "Fall e: _pendingTrackRequest is undef after teardown");
    ok($error_called, "Fall e: errorCb fires on teardown");
    is_deeply(\@error_args, ['PROBLEM_OPENING', 'Soloist daemon shut down'], "Fall e: errorCb fires with PROBLEM_OPENING/Soloist daemon shut down");
    ok(!(grep { $_->[0] == $daemon } @Slim::Utils::Timers::TIMERS),
        "Fall e: no timer entry still points at this daemon after teardown");
}

# ============================================================
# Task 1 (83.3-03, D-06): _smokeVerdict() table -- pure classifier, no I/O.
# ============================================================
{
    my $class = 'Plugins::SpotOn::Unified::SoloistDaemon';
    my $MAX   = Plugins::SpotOn::Unified::SoloistDaemon::SMOKE_POLL_MAX_ATTEMPTS();

    my @cases = (
        [ "soloist 1.3.8.70 build 1 (20260101) (gabc123) (linux/x86_64)\nclient expires in 89 days\n",
          1, undef, 3, [ 'found', 89, '1.3.8.70' ], "found (days 89, version parsed)" ],
        [ '', 0, 10, 5, [ 'expired' ], "expired (dead, rc 10)" ],
        [ '', 0, 1,  5, [ 'exited', 1 ], "exited (dead, rc 1)" ],
        [ '', 1, undef, $MAX, [ 'timeout' ], "timeout (alive, attempts $MAX)" ],
        [ '', 1, undef, 3, [ 'pending' ], "pending (alive, attempts 3, no line)" ],
    );

    for my $case (@cases) {
        my ($head, $alive, $exitCode, $attempts, $expected, $desc) = @$case;
        my @got = $class->_smokeVerdict($head, $alive, $exitCode, $attempts);
        is_deeply(\@got, $expected, "_smokeVerdict: $desc");
    }
}

# ============================================================
# Task 1 (83.3-03, D-06): smokeTest() branch tests -- drives the REAL sub
# against the extended Proc::Background stub + the Select stub above.
# readKey()/_rootDir() are glob-overridden so no real spak-key or a real
# player's cache dir is ever touched -- every smoke dir lives under a fresh
# tempdir, never a real player's dir (Soloist.pm anti-pattern).
# ============================================================

# _fire_last_timer() -- fires (and removes) the MOST RECENTLY registered
# timer directly, rather than Slim::Utils::Timers::fire_due()'s "any timer
# whose $when has passed" sweep -- the smoke test's own poll timer is the
# only one alive at each of these points, but firing by identity (not by
# wall-clock $when) keeps these tests immune to any unrelated leftover
# timer entry elsewhere in this large file.
sub _fire_last_timer {
    my $entry = $Slim::Utils::Timers::TIMERS[-1];
    return unless $entry;
    my ($obj, undef, $cb, @extra) = @$entry;
    @Slim::Utils::Timers::TIMERS = grep { $_ != $entry } @Slim::Utils::Timers::TIMERS;
    $cb->($obj, @extra);
}

# -- found --
{
    my $tmpRoot = tempdir(CLEANUP => 1);
    no warnings 'redefine';
    local *Plugins::SpotOn::Soloist::readKey  = sub { return 'fake-spak-key-83-3-03'; };
    local *Plugins::SpotOn::Soloist::_rootDir = sub { return $tmpRoot; };

    Proc::Background::reset_calls();
    Slim::Networking::Select::reset_calls();

    my ($cb_ok, $cb_info, $cb_calls) = (undef, undef, 0);
    Plugins::SpotOn::Unified::SoloistDaemon->smokeTest('/fake/candidate/soloist', sub {
        ($cb_ok, $cb_info) = @_;
        $cb_calls++;
    });

    is(scalar(@Slim::Networking::Select::ADD_READ_CALLS), 1,
        "smokeTest: found -- addRead registered exactly once");

    {
        my @sargs = @{ $Proc::Background::NEW_CALLS[-1]{args} };
        my ($zi) = grep { $sargs[$_] eq '-z' } 0 .. $#sargs - 1;
        ok(defined $zi && $sargs[$zi + 1] eq '1024',
            'j58 argv: smokeTest spawns with -z 1024 (GH #208)');
    }

    my $proc = $Proc::Background::NEW_CALLS[-1]{proc};
    my $wfh  = $proc->write_handle;
    ok(defined $wfh, "smokeTest: found -- FakeSmokeProc dup'd the stdout pipe handle");

    syswrite($wfh, "soloist 1.3.8.70 build 1 (20260101) (gabc123) (linux/x86_64)\nclient expires in 89 days\n");

    my $readCb = $Slim::Networking::Select::ADD_READ_CALLS[-1][1];
    $readCb->();

    is($cb_calls, 1, "smokeTest: found -- cb fires exactly once");
    ok($cb_ok, "smokeTest: found -- cb ok=1");
    is($cb_info->{days}, 89, "smokeTest: found -- days parsed from the banner line");
    is($cb_info->{version}, '1.3.8.70', "smokeTest: found -- version parsed from the banner line");
    is($cb_info->{ready_seen_before_kill}, 0, "smokeTest: found -- no 'ready,' line seen before the kill");
    is($proc->die_count, 1, "smokeTest: found -- proc->die() called exactly once");
    ok((scalar(@Slim::Networking::Select::REMOVE_READ_CALLS) >= 1), "smokeTest: found -- removeRead called");
    my @leftover = glob("$tmpRoot/smoke/*");
    is(scalar(@leftover), 0, "smokeTest: found -- smoke dir removed");
}

# -- found, variant: a 'ready,' line precedes the expiry line --
{
    my $tmpRoot = tempdir(CLEANUP => 1);
    no warnings 'redefine';
    local *Plugins::SpotOn::Soloist::readKey  = sub { return 'fake-spak-key-83-3-03'; };
    local *Plugins::SpotOn::Soloist::_rootDir = sub { return $tmpRoot; };

    Proc::Background::reset_calls();
    Slim::Networking::Select::reset_calls();

    my ($cb_ok, $cb_info, $cb_calls) = (undef, undef, 0);
    Plugins::SpotOn::Unified::SoloistDaemon->smokeTest('/fake/candidate/soloist', sub {
        ($cb_ok, $cb_info) = @_;
        $cb_calls++;
    });

    my $proc = $Proc::Background::NEW_CALLS[-1]{proc};
    my $wfh  = $proc->write_handle;
    syswrite($wfh, "soloist 1.3.8.70 build 1 (20260101) (gabc123) (linux/x86_64)\nready, ...\nclient expires in 89 days\n");

    my $readCb = $Slim::Networking::Select::ADD_READ_CALLS[-1][1];
    $readCb->();

    is($cb_calls, 1, "smokeTest: found+ready -- cb fires exactly once");
    is($cb_info->{ready_seen_before_kill}, 1, "smokeTest: found+ready -- ready_seen_before_kill is 1 when 'ready,' precedes the kill");
}

# -- Phase 83.3 plan 15 (G-83.3-3): smokeTest() arms the exit-status watcher
#    exactly once per spawn. Glob-overridden here purely to COUNT
#    invocations against the real smokeTest() code path -- this harness
#    never loads the LMS-bundled EV, so the real _watchExit would no-op
#    (return 0) anyway; the override just makes the call itself observable.
{
    my $tmpRoot = tempdir(CLEANUP => 1);
    no warnings 'redefine';
    local *Plugins::SpotOn::Soloist::readKey  = sub { return 'fake-spak-key-83-3-03'; };
    local *Plugins::SpotOn::Soloist::_rootDir = sub { return $tmpRoot; };

    my $watchCalls = 0;
    local *Plugins::SpotOn::Unified::SoloistDaemon::_watchExit = sub { $watchCalls++; return 0; };

    Proc::Background::reset_calls();
    Slim::Networking::Select::reset_calls();

    my ($cb_ok, $cb_info, $cb_calls) = (undef, undef, 0);
    Plugins::SpotOn::Unified::SoloistDaemon->smokeTest('/fake/candidate/soloist', sub {
        ($cb_ok, $cb_info) = @_;
        $cb_calls++;
    });

    my $proc = $Proc::Background::NEW_CALLS[-1]{proc};
    $proc->set_alive(0);
    $proc->set_status(1 << 8);
    _fire_last_timer();

    is($cb_calls, 1, "smokeTest: _watchExit wiring -- cb fires exactly once");
    is($watchCalls, 1, "smokeTest: _watchExit is armed exactly once per spawn");
}

# -- expired --
{
    my $tmpRoot = tempdir(CLEANUP => 1);
    no warnings 'redefine';
    local *Plugins::SpotOn::Soloist::readKey  = sub { return 'fake-spak-key-83-3-03'; };
    local *Plugins::SpotOn::Soloist::_rootDir = sub { return $tmpRoot; };

    Proc::Background::reset_calls();
    Slim::Networking::Select::reset_calls();

    my ($cb_ok, $cb_info, $cb_calls) = (undef, undef, 0);
    Plugins::SpotOn::Unified::SoloistDaemon->smokeTest('/fake/candidate/soloist', sub {
        ($cb_ok, $cb_info) = @_;
        $cb_calls++;
    });

    my $proc = $Proc::Background::NEW_CALLS[-1]{proc};
    $proc->set_alive(0);
    $proc->set_status(10 << 8);

    _fire_last_timer();

    is($cb_calls, 1, "smokeTest: expired -- cb fires exactly once");
    ok(!$cb_ok, "smokeTest: expired -- cb ok=0");
    is($cb_info->{reason}, 'expired', "smokeTest: expired -- reason is 'expired'");
    ok((scalar(@Slim::Networking::Select::REMOVE_READ_CALLS) >= 1), "smokeTest: expired -- removeRead called");
    my @leftover = glob("$tmpRoot/smoke/*");
    is(scalar(@leftover), 0, "smokeTest: expired -- smoke dir removed");
}

# -- exited --
{
    my $tmpRoot = tempdir(CLEANUP => 1);
    no warnings 'redefine';
    local *Plugins::SpotOn::Soloist::readKey  = sub { return 'fake-spak-key-83-3-03'; };
    local *Plugins::SpotOn::Soloist::_rootDir = sub { return $tmpRoot; };

    Proc::Background::reset_calls();
    Slim::Networking::Select::reset_calls();

    my ($cb_ok, $cb_info, $cb_calls) = (undef, undef, 0);
    Plugins::SpotOn::Unified::SoloistDaemon->smokeTest('/fake/candidate/soloist', sub {
        ($cb_ok, $cb_info) = @_;
        $cb_calls++;
    });

    my $proc = $Proc::Background::NEW_CALLS[-1]{proc};
    $proc->set_alive(0);
    $proc->set_status(1 << 8);

    _fire_last_timer();

    is($cb_calls, 1, "smokeTest: exited -- cb fires exactly once");
    ok(!$cb_ok, "smokeTest: exited -- cb ok=0");
    is($cb_info->{reason}, 'exited_rc_1', "smokeTest: exited -- reason is 'exited_rc_1'");
    ok((scalar(@Slim::Networking::Select::REMOVE_READ_CALLS) >= 1), "smokeTest: exited -- removeRead called");
    my @leftover = glob("$tmpRoot/smoke/*");
    is(scalar(@leftover), 0, "smokeTest: exited -- smoke dir removed");
}

# -- timeout --
{
    my $tmpRoot = tempdir(CLEANUP => 1);
    no warnings 'redefine';
    local *Plugins::SpotOn::Soloist::readKey  = sub { return 'fake-spak-key-83-3-03'; };
    local *Plugins::SpotOn::Soloist::_rootDir = sub { return $tmpRoot; };

    Proc::Background::reset_calls();
    Slim::Networking::Select::reset_calls();

    my ($cb_ok, $cb_info, $cb_calls) = (undef, undef, 0);
    Plugins::SpotOn::Unified::SoloistDaemon->smokeTest('/fake/candidate/soloist', sub {
        ($cb_ok, $cb_info) = @_;
        $cb_calls++;
    });

    my $proc = $Proc::Background::NEW_CALLS[-1]{proc};
    my $maxAttempts = Plugins::SpotOn::Unified::SoloistDaemon::SMOKE_POLL_MAX_ATTEMPTS();
    for (1 .. $maxAttempts) {
        last if $cb_calls;
        _fire_last_timer();
    }

    is($cb_calls, 1, "smokeTest: timeout -- cb fires exactly once");
    ok(!$cb_ok, "smokeTest: timeout -- cb ok=0");
    is($cb_info->{reason}, 'no_expiry_line', "smokeTest: timeout -- reason is 'no_expiry_line'");
    is($proc->die_count, 1, "smokeTest: timeout -- proc->die() called exactly once (kills the stuck process)");
    my @leftover = glob("$tmpRoot/smoke/*");
    is(scalar(@leftover), 0, "smokeTest: timeout -- smoke dir removed");
}

# -- spawn_failed --
{
    my $tmpRoot = tempdir(CLEANUP => 1);
    no warnings 'redefine';
    local *Plugins::SpotOn::Soloist::readKey  = sub { return 'fake-spak-key-83-3-03'; };
    local *Plugins::SpotOn::Soloist::_rootDir = sub { return $tmpRoot; };

    Proc::Background::reset_calls();
    Slim::Networking::Select::reset_calls();
    $Proc::Background::SPAWN_DIE = 1;

    my ($cb_ok, $cb_info, $cb_calls) = (undef, undef, 0);
    Plugins::SpotOn::Unified::SoloistDaemon->smokeTest('/fake/candidate/soloist', sub {
        ($cb_ok, $cb_info) = @_;
        $cb_calls++;
    });

    $Proc::Background::SPAWN_DIE = 0;

    is($cb_calls, 1, "smokeTest: spawn_failed -- cb fires exactly once");
    ok(!$cb_ok, "smokeTest: spawn_failed -- cb ok=0");
    is($cb_info->{reason}, 'spawn_failed', "smokeTest: spawn_failed -- reason is 'spawn_failed'");
    is(scalar(@Slim::Networking::Select::ADD_READ_CALLS), 0,
        "smokeTest: spawn_failed -- no addRead ever registered (the watcher never existed)");
    my @leftover = glob("$tmpRoot/smoke/*");
    is(scalar(@leftover), 0, "smokeTest: spawn_failed -- smoke dir removed");
}

# -- end-of-stream: writer closed with no data, THEN the poll observes the exit --
{
    my $tmpRoot = tempdir(CLEANUP => 1);
    no warnings 'redefine';
    local *Plugins::SpotOn::Soloist::readKey  = sub { return 'fake-spak-key-83-3-03'; };
    local *Plugins::SpotOn::Soloist::_rootDir = sub { return $tmpRoot; };

    Proc::Background::reset_calls();
    Slim::Networking::Select::reset_calls();

    my ($cb_ok, $cb_info, $cb_calls) = (undef, undef, 0);
    Plugins::SpotOn::Unified::SoloistDaemon->smokeTest('/fake/candidate/soloist', sub {
        ($cb_ok, $cb_info) = @_;
        $cb_calls++;
    });

    my $proc = $Proc::Background::NEW_CALLS[-1]{proc};
    my $wfh  = $proc->write_handle;
    close($wfh);    # writer end closed without writing anything -- real EOF on $rd

    my $readCb = $Slim::Networking::Select::ADD_READ_CALLS[-1][1];
    $readCb->();

    is($cb_calls, 0, "smokeTest: end-of-stream -- EOF alone does not fire cb yet (verdict left to the poll)");
    is(scalar(@Slim::Networking::Select::REMOVE_READ_CALLS), 1,
        "smokeTest: end-of-stream -- removeRead called exactly once, directly from the read callback");

    $proc->set_alive(0);
    $proc->set_status(1 << 8);
    _fire_last_timer();

    is($cb_calls, 1, "smokeTest: end-of-stream -- cb fires exactly once once the fallback poll observes the exit");
    ok(!$cb_ok, "smokeTest: end-of-stream -- cb ok=0");
    is($cb_info->{reason}, 'exited_rc_1', "smokeTest: end-of-stream -- reason is 'exited_rc_1'");
    my @leftover = glob("$tmpRoot/smoke/*");
    is(scalar(@leftover), 0, "smokeTest: end-of-stream -- smoke dir removed");
}

# ============================================================
# 74b-04 Task 2 (T-74b-13, T-74b-15): the Soloist log is bounded. Rotation at
# start (above 10 MB -> .1; above the 50 MB cap -> only the last 5 MB in .1,
# so an already huge log never survives whole), a runtime cap, an offset clamp
# for stderrTail/_parseExpiryDays after any truncation, and an append-mode
# open. Fixtures are SPARSE files in a tempdir (seek, then write a known
# pattern) - never multi-GB, never the real log.
# ============================================================
{
    my $D  = 'Plugins::SpotOn::Unified::SoloistDaemon';
    my $MB = 1024 * 1024;

    is($D->can('LOG_ROTATE_AT_START_BYTES') ? $D->LOG_ROTATE_AT_START_BYTES : undef, 10 * $MB,
        '74b-04: LOG_ROTATE_AT_START_BYTES is 10 MB');
    is($D->can('LOG_RUNTIME_CAP_BYTES') ? $D->LOG_RUNTIME_CAP_BYTES : undef, 50 * $MB,
        '74b-04: LOG_RUNTIME_CAP_BYTES is 50 MB');
    is($D->can('LOG_KEEP_TAIL_BYTES') ? $D->LOG_KEEP_TAIL_BYTES : undef, 5 * $MB,
        '74b-04: LOG_KEEP_TAIL_BYTES is 5 MB');
    is($D->can('LOG_CAP_INTERVAL') ? $D->LOG_CAP_INTERVAL : undef, 30,
        '74b-04: LOG_CAP_INTERVAL is 30 s');

    # build a sparse log: $head bytes of marker at offset 0, then $tail_mb
    # megabytes of pattern ending at $total_mb (one distinct letter per MB).
    my $build = sub {
        my ($path, $total_mb, $pattern_mb) = @_;
        open(my $fh, '>:raw', $path) or die "build $path: $!";
        print $fh "HEADMARK";
        seek($fh, ($total_mb - $pattern_mb) * $MB, 0);
        for my $i (0 .. $pattern_mb - 1) {
            print $fh chr(ord('A') + $i) x $MB;
        }
        close($fh);
    };
    my $slurp = sub {
        my ($path, $from, $len) = @_;
        open(my $fh, '<:raw', $path) or return undef;
        seek($fh, $from // 0, 0);
        local $/;
        my $d = defined $len ? do { read($fh, my $b, $len); $b } : <$fh>;
        close($fh);
        return $d;
    };

    # ---- rotate at start: 11 MB -> .1 whole, previous .1 replaced
    {
        my $dir  = tempdir(CLEANUP => 1);
        my $file = "$dir/x-soloist.log";
        $build->($file, 11, 1);
        open(my $o, '>', "$file.1") or die; print $o "PREVIOUS"; close($o);
        eval { $D->_rotateLogAtStart($file); 1 };
        ok(!$@ && -f "$file.1" && (-s "$file.1") == 11 * $MB,
            '74b-04: _rotateLogAtStart moves an 11 MB log whole to .1 (replacing the previous .1)');
        is($slurp->("$file.1", 0, 8), 'HEADMARK', '74b-04: the rotated .1 holds the old bytes');
        ok(!-e $file || -z $file, '74b-04: the live file is gone or empty after the start rotation');
    }

    # ---- below the start threshold: untouched
    {
        my $dir  = tempdir(CLEANUP => 1);
        my $file = "$dir/x-soloist.log";
        $build->($file, 9, 1);
        eval { $D->_rotateLogAtStart($file); 1 };
        ok(-s $file == 9 * $MB && !-e "$file.1", '74b-04: a 9 MB log is left untouched at start');
    }

    # ---- oversize fixture: 51 MB log (first start with the cap code)
    {
        my $dir  = tempdir(CLEANUP => 1);
        my $file = "$dir/x-soloist.log";
        $build->($file, 51, 6);
        my $expectTail = $slurp->($file, 46 * $MB, 5 * $MB);
        open(my $o, '>', "$file.1") or die; print $o "PREVIOUS"; close($o);
        eval { $D->_rotateLogAtStart($file); 1 };
        is(-s "$file.1", 5 * $MB, 'oversize: .1 is exactly LOG_KEEP_TAIL_BYTES for a log above the runtime cap');
        ok(defined $slurp->("$file.1") && $slurp->("$file.1") eq $expectTail,
            'oversize: .1 equals the last 5 MB of the original (not the whole log)');
        ok(!-e $file || -z $file, 'oversize: the live file is gone or empty');
    }

    # ---- _capLogNow
    {
        my $dir  = tempdir(CLEANUP => 1);
        my $file = "$dir/x-soloist.log";
        $build->($file, 51, 6);
        my $expectTail = $slurp->($file, 46 * $MB, 5 * $MB);
        my $daemon = bless [], $D;
        $daemon->_stderrFile($file);
        $daemon->_stderrStartOffset(777);
        eval { $daemon->_capLogNow; 1 };
        is(-s $file, 0, '74b-04: _capLogNow truncates a 51 MB live log to 0');
        is(-s "$file.1", 5 * $MB, '74b-04: _capLogNow keeps exactly LOG_KEEP_TAIL_BYTES in .1');
        ok(defined $slurp->("$file.1") && $slurp->("$file.1") eq $expectTail,
            '74b-04: _capLogNow .1 equals the last 5 MB of the original');
        is($daemon->_stderrStartOffset, 0, '74b-04: _capLogNow resets _stderrStartOffset to 0');

        my $file2 = "$dir/y-soloist.log";
        $build->($file2, 49, 1);
        my $d2 = bless [], $D;
        $d2->_stderrFile($file2);
        $d2->_stderrStartOffset(5);
        eval { $d2->_capLogNow; 1 };
        ok(-s $file2 == 49 * $MB && !-e "$file2.1" && $d2->_stderrStartOffset == 5,
            '74b-04: _capLogNow leaves a 49 MB log untouched');
    }

    # ---- _copyLogTail (74b WR-02): a failed copy must not leave <dest>.tmp
    {
        my $dir = tempdir(CLEANUP => 1);
        my $src = "$dir/src.log";
        open(my $o, '>:raw', $src) or die; print $o 'abcdefghij' x 10; close($o);
        my $copy = $D->can('_copyLogTail');    # a plain function, not a method

        # success: the last 30 bytes land in dest, no .tmp stays
        my $dest = "$dir/ok.log.1";
        is($copy->($src, $dest, 30), 1, '74b WR-02: _copyLogTail reports success');
        is($slurp->($dest), 'abcdefghij' x 3, '74b WR-02: _copyLogTail writes the last N bytes');
        ok(!-e "$dest.tmp", '74b WR-02: a successful copy leaves no .tmp behind');

        # failure after the temp file exists: dest is a directory, so the
        # final rename fails
        my $badDest = "$dir/bad.log.1";
        mkdir $badDest or die "mkdir $badDest: $!";
        is($copy->($src, $badDest, 30), 0, '74b WR-02: _copyLogTail reports failure when the rename fails');
        ok(!-e "$badDest.tmp", '74b WR-02: a failed copy removes its .tmp (rename failure path)');
        ok(-d $badDest, '74b WR-02: the failed copy leaves the destination as it was');

        # failure before the temp file exists: nothing to leave behind either
        is($copy->("$dir/missing.log", "$dir/miss.log.1", 30), 0, '74b WR-02: _copyLogTail reports failure for a missing source');
        ok(!-e "$dir/miss.log.1.tmp" && !-e "$dir/miss.log.1", '74b WR-02: a missing source leaves neither .tmp nor dest');
    }

    # ---- _logCapTick: alive -> caps and re-arms; dead -> neither
    {
        my $dir  = tempdir(CLEANUP => 1);
        my $file = "$dir/x-soloist.log";
        $build->($file, 51, 6);
        my $daemon = bless [], $D;
        $daemon->_stderrFile($file);
        $daemon->_proc(Test::FakeDaemonProc->new(0));
        @Slim::Utils::Timers::TIMERS = ();
        eval { Plugins::SpotOn::Unified::SoloistDaemon::_logCapTick($daemon); 1 };
        ok(-s $file == 51 * $MB && !@Slim::Utils::Timers::TIMERS,
            '74b-04: _logCapTick on a dead daemon neither caps nor re-arms');

        $daemon->_proc(Test::FakeDaemonProc->new(1));
        eval { Plugins::SpotOn::Unified::SoloistDaemon::_logCapTick($daemon); 1 };
        is(-s $file, 0, '74b-04: _logCapTick on a live daemon caps the log');
        my @armed = grep { $_->[2] == \&Plugins::SpotOn::Unified::SoloistDaemon::_logCapTick } @Slim::Utils::Timers::TIMERS;
        is(scalar(@armed), 1, '74b-04: _logCapTick re-arms itself exactly once');

        # stop() and stopForSync() kill the cap timer
        my $d3 = bless [], $D;
        $d3->mac('aa:bb:cc:dd:ee:74');
        $d3->_proc(Test::FakeDaemonProc->new(1));
        Slim::Utils::Timers::setTimer($d3, time() + 30, \&Plugins::SpotOn::Unified::SoloistDaemon::_logCapTick);
        $d3->stop;
        ok(!(grep { $_->[0] == $d3 } @Slim::Utils::Timers::TIMERS), '74b-04: stop() kills the cap timer');

        my $d4 = bless [], $D;
        $d4->mac('aa:bb:cc:dd:ee:75');
        $d4->_proc(Test::FakeDaemonProc->new(1));
        Slim::Utils::Timers::setTimer($d4, time() + 30, \&Plugins::SpotOn::Unified::SoloistDaemon::_logCapTick);
        $d4->stopForSync;
        ok(!(grep { $_->[0] == $d4 } @Slim::Utils::Timers::TIMERS), '74b-04: stopForSync() kills the cap timer');
    }

    # ---- stderrTail recovers after an external truncate (offset clamp)
    {
        my $dir  = tempdir(CLEANUP => 1);
        my $file = "$dir/x-soloist.log";
        open(my $o, '>', $file) or die; print $o ("old line\n" x 200); close($o);
        my $daemon = bless [], $D;
        $daemon->_stderrFile($file);
        $daemon->_stderrStartOffset(-s $file);
        open($o, '>', $file) or die; close($o);                 # external truncate to 0
        open($o, '>>', $file) or die; print $o "fresh line\n"; close($o);
        is($daemon->stderrTail(8192), "fresh line\n",
            '74b-04: stderrTail returns the new content after a truncate (offset clamped to the file size)');

        # 98-11 RR1-IN-4: same window rule as Unified::Daemon's copy
        $daemon->_stderrStartOffset(0);
        open($o, '>', $file) or die; print $o "first line\nsecond line\n"; close($o);
        is($daemon->stderrTail(15), "second line\n", '98-11 RR1-IN-4: a window that starts mid-line drops that partial line');
        is($daemon->stderrTail(12), "second line\n", '98-11 RR1-IN-4: a window at a line start keeps its line');

        # _parseExpiryDays shares the clamp
        no warnings 'once';
        *Plugins::SpotOn::Plugin::SPOTON_CACHE_VERSION = sub { 1 };
        $daemon->_stderrStartOffset(100000);
        open($o, '>', $file) or die; print $o "client expires in 42 days\n"; close($o);
        $daemon->_parseExpiryDays;
        is($Slim::Utils::Cache::SET{spoton_soloist_expiry_days} && $Slim::Utils::Cache::SET{spoton_soloist_expiry_days}{days}, 42,
            '74b-04: _parseExpiryDays reads from 0 when the start offset lies beyond the file size');
    }

    # ---- start() opens the log in append mode whatever diagnosticMode is
    # (source pin: start() cannot be driven in this harness, getClient is undef)
    {
        open(my $fh, '<', "$project_dir/Plugins/SpotOn/Unified/SoloistDaemon.pm") or die $!;
        my $src = do { local $/; <$fh> };
        close($fh);
        my ($body) = $src =~ /(\nsub start \{.*?)(?=\n(?:# [^\n]*\n)*sub \w)/s;
        ok(defined $body && $body =~ /open\(\$stderr_fh,\s*'>>'/ && $body !~ /\?\s*'>>'\s*:\s*'>'/,
            '74b-04: start() opens the Soloist log with >> unconditionally');
        ok(defined $body && $body =~ /_rotateLogAtStart/ && $body =~ /_logCapTick/,
            '74b-04: start() rotates before the open and arms the cap timer');
    }
}

# ============================================================
# 79-55 (GH #184, forum #329): piCorePlayer starts LMS as root with
# --user tc and LMS drops only the effective ids, so every child is exec'd
# with AT_SECURE=1 and the loader strips LD_PRELOAD / LD_LIBRARY_PATH (the
# fake-libpulse shim never loads). When real and effective ids differ,
# _spawnProcess spawns through a perl wrapper that sets the real ids to the
# effective ones and then execs the unchanged soloist argv in place.
# The _idsDiffer seam is overridden; no test here needs root.
# ============================================================
{
    my $SD = 'Plugins::SpotOn::Unified::SoloistDaemon';
    my @SIX = qw(LD_LIBRARY_PATH LD_PRELOAD PIPEWIRE_REMOTE PIPEWIRE_RUNTIME_DIR
                 SPOTON_FAKEPULSE_DEBUG SPOTON_SOLOIST_HTTP_PORT_FILE
                 SPOTON_FAKEPULSE_LMS_HTTP_PORT);   # seven since 96.4-13; the name stays @SIX

    my %envSave = %ENV;
    delete @ENV{ @SIX, 'XDG_RUNTIME_DIR' };

    my $shimDir  = tempdir(CLEANUP => 1);
    my $decoyDir = tempdir(CLEANUP => 1);
    open(my $sf, '>', "$shimDir/libpulse.so.0") or die "79-55 shim stub: $!";
    close($sf);
    my $searchPath = "$shimDir:$decoyDir";

    no warnings 'redefine';
    local *Plugins::SpotOn::Soloist::libPath       = sub { return $shimDir; };
    local *Plugins::SpotOn::Soloist::libSearchPath = sub { return $searchPath; };

    my $idsDiffer = 0;
    local *Plugins::SpotOn::Unified::SoloistDaemon::_idsDiffer = sub { return $idsDiffer; };

    # 79-57 IN-01 R3: S10's loader assertion runs only on glibc. The detection
    # is DaemonManager's glibcVersion() when it loads here, else its own first
    # probe (getconf GNU_LIBC_VERSION), the same rule.
    my $glibcForS10 = eval {
        require Plugins::SpotOn::Unified::DaemonManager;
        Plugins::SpotOn::Unified::DaemonManager->glibcVersion();
    };
    unless (defined $glibcForS10) {
        my $l = `getconf GNU_LIBC_VERSION 2>/dev/null` // '';
        $glibcForS10 = "$1.$2" if $l =~ /^glibc\s+(\d+)\.(\d+)/;
    }

    my $portFile = "$shimDir/port";
    my @input    = ('/fake/bin/soloist', '-x');

    # ---- S1 ids equal: argv and env exactly as before 79-55 ----
    my $s1env;
    {
        $idsDiffer = 0;
        Proc::Background::reset_calls();
        my %before = %ENV;
        my ($proc, $err) = (bless [], $SD)->_spawnProcess([@input], undef, $portFile);
        my $call = $Proc::Background::NEW_CALLS[-1];
        ok($proc && $call, '79-55 S1: ids equal -- Proc::Background->new was called');
        is_deeply($call->{args}, \@input, '79-55 S1: ids equal -- argv identical to the input');
        $s1env = $call->{env};
        is($s1env->{LD_PRELOAD}, "$shimDir/libpulse.so.0", '79-55 S1: LD_PRELOAD is the shim');
        like($s1env->{LD_LIBRARY_PATH} // '', qr/^\Q$searchPath\E/, '79-55 S1: LD_LIBRARY_PATH begins with the search path');
        is($s1env->{SPOTON_SOLOIST_HTTP_PORT_FILE}, $portFile, '79-55 S1: port file exported');
        is($s1env->{SPOTON_FAKEPULSE_DEBUG}, 1, '79-55 S1: SPOTON_FAKEPULSE_DEBUG=1');
        is($s1env->{PIPEWIRE_RUNTIME_DIR}, '/nonexistent', '79-55 S1: PIPEWIRE_RUNTIME_DIR blocked');
        is($s1env->{PIPEWIRE_REMOTE}, '/nonexistent', '79-55 S1: PIPEWIRE_REMOTE blocked');
        is($s1env->{SPOTON_FAKEPULSE_LMS_HTTP_PORT}, 9000, '96.4-13 D-A S1: SPOTON_FAKEPULSE_LMS_HTTP_PORT is the server pref httpport (9000)');
        ok(!exists $ENV{SPOTON_FAKEPULSE_LMS_HTTP_PORT}, '96.4-13 D-A S1: SPOTON_FAKEPULSE_LMS_HTTP_PORT is not left in the parent %ENV after the spawn');
        for my $bad ('abc', '70000', '0', '', '90 00') {
            Slim::Utils::Prefs::preferences('server')->set('httpport', $bad);
            Proc::Background::reset_calls();
            (bless [], $SD)->_spawnProcess([@input], undef, $portFile);
            my $bcall = $Proc::Background::NEW_CALLS[-1];
            ok($bcall && !exists $bcall->{env}{SPOTON_FAKEPULSE_LMS_HTTP_PORT},
               "96.4-13 D-A S1: SPOTON_FAKEPULSE_LMS_HTTP_PORT is absent in the child env for httpport '$bad'");
        }
        Slim::Utils::Prefs::preferences('server')->set('httpport', 9000);
        ok(!exists $s1env->{XDG_RUNTIME_DIR}, '79-55 S1: no XDG_RUNTIME_DIR in the child env');
        is_deeply({ %ENV }, \%before, '79-55 S1: parent %ENV restored after the spawn');
    }

    # ---- S2 ids differ: wrapper argv; S8 the test process ids never change ----
    {
        $idsDiffer = 1;
        Proc::Background::reset_calls();
        my @idsBefore = ($<, $>, "$(", "$)");
        my ($proc, $err) = (bless [], $SD)->_spawnProcess([@input], undef, $portFile);
        my @idsAfter  = ($<, $>, "$(", "$)");
        my $call = $Proc::Background::NEW_CALLS[-1];
        my @a = $call ? @{ $call->{args} } : ();
        my @pairs = map { "$_=$s1env->{$_}" } grep { defined $s1env->{$_} } sort @SIX;
        is(scalar(@pairs), 7, '79-55 S2: all seven pair names (96.4-13: SPOTON_FAKEPULSE_LMS_HTTP_PORT) are defined in the S1 env');
        is($a[0], $^X, '79-55 S2: ids differ -- argv[0] is $^X');
        is($a[1], '-e', '79-55 S2: ids differ -- argv[1] is -e');
        ok(defined $a[2] && length $a[2], '79-55 S2: ids differ -- argv[2] is a non-empty code string');
        # 79-55 R1 (WR-01): a perl-level -- right after the code ends perl's own
        # switch parsing, so the wrapper's literal -- survives even with zero pairs
        is($a[3], '--', '79-55 R1 S2: argv[3] is the perl-level -- (WR-01)');
        is_deeply([ @a[4 .. ($#a < 10 ? $#a : 10)] ], \@pairs, '79-55 S2: exactly the seven NAME=VALUE items, sorted, with the S1 values (incl. SPOTON_FAKEPULSE_LMS_HTTP_PORT)');
        is($a[11], '--', '79-55 S2: a literal -- follows the pairs');
        is_deeply([ @a[12 .. $#a] ], \@input, '79-55 S2: the input args follow unchanged');
        # 79-57 N3: the wrapper spawn drops PERL5LIB, PERLLIB and PERL5OPT
        # (set e.g. by a PERL5OPT=-M... harness around this suite); else S1's env.
        my %s2want = %$s1env;
        delete @s2want{qw(PERL5LIB PERLLIB PERL5OPT)};
        is_deeply($call ? $call->{env} : undef, \%s2want, '79-55 S2: the recorded env equals S1 (79-57: without PERL5LIB, PERLLIB, PERL5OPT)');
        is_deeply(\@idsAfter, \@idsBefore, '79-55 S8: the test process ids are unchanged by the spawn');
    }

    # ---- S3 the smoke spawn goes through the same argv choice ----
    {
        $idsDiffer = 1;
        my $tmpRoot = tempdir(CLEANUP => 1);
        local *Plugins::SpotOn::Soloist::readKey  = sub { return 'fake-spak-key-79-55'; };
        local *Plugins::SpotOn::Soloist::_rootDir = sub { return $tmpRoot; };
        Proc::Background::reset_calls();
        Slim::Networking::Select::reset_calls();

        my ($cb_ok, $cb_info, $cb_calls) = (undef, undef, 0);
        $SD->smokeTest('/fake/candidate/soloist', sub { ($cb_ok, $cb_info) = @_; $cb_calls++; });

        my $call = $Proc::Background::NEW_CALLS[-1];
        my @a = $call ? @{ $call->{args} } : ();
        is($a[0], $^X, '79-55 S3: smoke spawn with ids differing -- argv[0] is $^X');
        # the wrapper's own separator: index 3 holds the perl-level -- (79-55 R1, asserted in S2)
        my ($sep) = grep { $_ > 3 && $a[$_] eq '--' } 0 .. $#a;
        if (defined $sep) {
            my @tail = @a[($sep + 1) .. $#a];
            my %opt;
            for (my $i = 0; $i < $#tail; $i++) { $opt{ $tail[$i] } = $tail[$i + 1] if $tail[$i] =~ /^-[DC]$/; }
            my @expect = $SD->_spawnArgs('/fake/candidate/soloist', 'fake-spak-key-79-55',
                Plugins::SpotOn::Unified::SoloistDaemon::SMOKE_DEVICE_NAME(), $opt{'-D'}, $opt{'-C'}, 0, 0);
            is_deeply(\@tail, \@expect, '79-55 S3: the items after -- are the _spawnArgs list, -k and key unchanged');
        }
        else {
            fail('79-55 S3: the items after -- are the _spawnArgs list (no -- separator in the smoke argv)');
        }

        if ($call) {
            my $wfh = $call->{proc}->write_handle;
            syswrite($wfh, "soloist 1.3.8.70 build 1 (20260101) (gabc123) (linux/x86_64)\nclient expires in 77 days\n");
            my $readCb = $Slim::Networking::Select::ADD_READ_CALLS[-1][1];
            $readCb->() if $readCb;
        }
        is($cb_calls, 1, '79-55 S3: smoke cb fires once');
        ok($cb_ok, '79-55 S3: smoke cb ok=1');
        is($cb_info && $cb_info->{days}, 77, '79-55 S3: smoke cb days parsed from the banner');
    }

    # real wrapper runs (no root): argv from the builder, target prints its pid and env
    my $target = 'print join("|", $$, map { defined $ENV{$_} ? $ENV{$_} : "UNDEF" } qw(LD_LIBRARY_PATH SPOTON_SOLOIST_HTTP_PORT_FILE SPOTON_FAKEPULSE_DEBUG)), "\n"';
    my $wdir = tempdir(CLEANUP => 1);
    my %wpairs = (LD_LIBRARY_PATH => $wdir, SPOTON_SOLOIST_HTTP_PORT_FILE => "$wdir/p", SPOTON_FAKEPULSE_DEBUG => 1);
    my $canBuild = $SD->can('_secureExecArgv');

    my $runList = sub {
        my @argv = @_;
        local @ENV{qw(LD_LIBRARY_PATH SPOTON_SOLOIST_HTTP_PORT_FILE SPOTON_FAKEPULSE_DEBUG)};
        delete @ENV{qw(LD_LIBRARY_PATH SPOTON_SOLOIST_HTTP_PORT_FILE SPOTON_FAKEPULSE_DEBUG)};
        my $pid = open(my $fh, '-|', @argv);
        return (undef, undef, undef) unless $pid;
        my $out = do { local $/; <$fh> };
        close($fh);
        return ($pid, $?, $out);
    };

    # ---- S4 real wrapper run ----
    if ($canBuild) {
        my @argv = $canBuild->(\%wpairs, $^X, '-e', $target);
        my ($pid, $st, $out) = $runList->(@argv);
        is($out, "$pid|$wdir|$wdir/p|1\n", '79-55 S4: the target sees the three values and runs under the pid open returned (exec in place)');
        is($st, 0, '79-55 S4: wrapper exit status 0');
    }
    else {
        fail('79-55 S4: real wrapper run (no _secureExecArgv builder in SoloistDaemon)');
    }

    # ---- S5 the same under -T ----
    if ($canBuild) {
        local $ENV{PATH} = '/usr/bin:/bin';
        my @argv = $canBuild->(\%wpairs, $^X, '-e', $target);
        splice(@argv, 1, 0, '-T');
        my ($pid, $st, $out) = $runList->(@argv);
        is($out, "$pid|$wdir|$wdir/p|1\n", '79-55 S5: under -T the target sees the same values and pid');
        is($st, 0, '79-55 S5: wrapper exit status 0 under -T');
    }
    else {
        fail('79-55 S5: real wrapper run under -T (no _secureExecArgv builder in SoloistDaemon)');
    }

    # ---- S6 a pair named outside the six ----
    if ($canBuild) {
        my @argv = $canBuild->({ SPOTON_NOT_ALLOWED => 'x' }, $^X, '-e', 'print "TARGET-RAN\n"');
        my $pid = open(my $fh, '-|');
        die "79-55 S6 fork: $!" unless defined $pid;
        if (!$pid) {
            open(STDERR, '>&', \*STDOUT);
            exec { $argv[0] } @argv or do { print "S6-EXEC-FAILED\n"; require POSIX; POSIX::_exit(127); };
        }
        my $out = do { local $/; <$fh> };
        close($fh);
        my $st = $?;
        is($st >> 8, 2, '79-55 S6: a name outside the six -- exit status 2');
        unlike($out, qr/TARGET-RAN/, '79-55 S6: the target never ran');
        my @bad = grep { /^\[spoton-exec\] bad wrapper arguments/ } split /\n/, $out;
        is(scalar(@bad), 1, '79-55 S6: exactly one [spoton-exec] bad wrapper arguments line on stderr');
    }
    else {
        fail('79-55 S6: bad wrapper arguments (no _secureExecArgv builder in SoloistDaemon)');
    }

    # ---- S9 (79-55 R1, WR-01) zero NAME=VALUE pairs: the target argv arrives intact ----
    if ($canBuild) {
        my @argv = $canBuild->({}, $^X, '-e', 'print join("|", $$, scalar(@ARGV), @ARGV), "\n"', 'a', '-b');
        my ($pid, $st, $out) = $runList->(@argv);
        is($out, "$pid|2|a|-b\n", '79-55 R1 S9: zero pairs -- the target runs with its own argv intact');
        is($st, 0, '79-55 R1 S9: zero pairs -- wrapper exit status 0');
    }
    else {
        fail('79-55 R1 S9: zero pairs (no _secureExecArgv builder in SoloistDaemon)');
    }

    # ---- S10 (79-55 R1, WR-02) one allowlist: the constant feeds the wrapper ----
    {
        open(my $sfh, '<', "$project_dir/Plugins/SpotOn/Unified/SoloistDaemon.pm") or die $!;
        my $src = do { local $/; <$sfh> };
        close($sfh);
        my ($body) = $src =~ /(\nsub _secureExecWrapperCode \{.*?\nEND_WRAPPER\n.*?\n\})/s;
        my @hard = $body ? grep { index($body, $_) >= 0 } @SIX : @SIX;
        is_deeply(\@hard, [], '79-55 R1 S10: the wrapper code names none of the six variables literally (WR-02, one source)');
        my $code = $SD->can('_secureExecWrapperCode') ? $SD->_secureExecWrapperCode() : '';
        my @consts = $SD->can('SECURE_EXEC_ENV_NAMES') ? $SD->SECURE_EXEC_ENV_NAMES() : ();
        my $want = 'qw(' . join(' ', @consts) . ')';
        ok(@consts == 7 && index($code, $want) >= 0, '79-55 R1 S10: the wrapper allowlist is the seven-name SECURE_EXEC_ENV_NAMES list (incl. SPOTON_FAKEPULSE_LMS_HTTP_PORT), interpolated');
    }
    if ($canBuild) {
        # 79-55 R2 (WR-01 R2): the real-run list comes from the constant,
        # not from a hand-kept copy, and the loader's stderr is kept: its
        # complaint about the fake LD_PRELOAD value is the proof that the
        # target's loader saw LD_PRELOAD (no secure exec past the wrapper).
        my @names = $SD->can('SECURE_EXEC_ENV_NAMES') ? $SD->SECURE_EXEC_ENV_NAMES() : @SIX;
        my %six = map { $_ => "v-$_" } @names;
        my $t6 = 'print join("|", $$, map { defined $ENV{$_} ? $ENV{$_} : "UNDEF" } qw(' . join(' ', @names) . ')), "\n"';
        my @argv = $canBuild->(\%six, $^X, '-e', $t6);
        local @ENV{@names};
        delete @ENV{@names};
        my ($errFh, $errFile) = File::Temp::tempfile(UNLINK => 1);
        open(my $saveErr, '>&', \*STDERR) or die $!;
        open(STDERR, '>&', $errFh) or die $!;
        my $pid = open(my $fh, '-|', @argv);
        my $out = $pid ? do { local $/; <$fh> } : undef;
        close($fh) if $pid;
        my $status = $?;
        open(STDERR, '>&', $saveErr) or die $!;
        my $err = do { local $/; open(my $r, '<', $errFile) or die $!; <$r> };
        is($out, join('|', $pid, map { "v-$_" } @names) . "\n", '79-55 R1 S10: the real wrapper exports all seven names (incl. SPOTON_FAKEPULSE_LMS_HTTP_PORT)');
        is($status, 0, '79-55 R1 S10: wrapper exit status 0 with all seven names');
        # 79-57 (79-REVIEW-55-FIX-R3 IN-01): the complaint is glibc ld.so wording;
        # a musl or macOS perl ignores a failed preload silently.
        SKIP: {
            skip '79-57 IN-01 R3: perl is not on glibc (the loader complaint is glibc ld.so wording)', 1
                unless defined $glibcForS10;
            like($err // '', qr/\Q'v-LD_PRELOAD'\E/, '79-55 R2 S10: the target loader saw LD_PRELOAD (its stderr complaint is kept, not lost)');
        }
    }
    else {
        fail('79-55 R1 S10: all six names (no _secureExecArgv builder in SoloistDaemon)');
    }

    # ---- S11 (79-55 R2, WR-01 R2) %ok is the only name gate in the wrapper ----
    # A future allowlist entry with a digit must pass the wrapper's parser:
    # the code's own allowlist is extended in place and the real wrapper runs.
    {
        my $code = $SD->can('_secureExecWrapperCode') ? $SD->_secureExecWrapperCode() : '';
        (my $ext = $code) =~ s/\bqw\(([^)]*)\)/qw($1 SPOTON_X2)/;
        my $t = 'print defined $ENV{SPOTON_X2} ? $ENV{SPOTON_X2} : "UNDEF"';
        local $ENV{SPOTON_X2};
        delete $ENV{SPOTON_X2};
        my $pid = $ext ne $code
            ? open(my $fh, '-|', $^X, '-e', $ext, '--', 'SPOTON_X2=v-x2', '--', $^X, '-e', $t)
            : undef;
        my $out = $pid ? do { local $/; <$fh> } : undef;
        close($fh) if $pid;
        is($out, 'v-x2', '79-55 R2 S11: an allowlisted name with a digit reaches the target (the regex is not a second allowlist)');
    }

    # ---- S7 ids differ but $^X is not executable: direct spawn plus one warn line ----
    {
        $idsDiffer = 1;
        Proc::Background::reset_calls();
        @Slim::Utils::Log::logged = ();
        {
            local $^X = '/nonexistent/perl';
            (bless [], $SD)->_spawnProcess([@input], undef, $portFile);
        }
        my $call = $Proc::Background::NEW_CALLS[-1];
        is_deeply($call ? $call->{args} : undef, \@input, '79-55 S7: perl not executable -- argv identical to the input');
        my @w = grep { /cannot re-exec through perl/ && /\/nonexistent\/perl/ } @Slim::Utils::Log::logged;
        is(scalar(@w), 1, '79-55 S7: one warn line naming the missing perl');
    }

    # ---- 79-57 N3: the wrapper perl starts without PERL5LIB/PERLLIB/PERL5OPT
    # and loads no module. A marker warnings.pm on PERL5LIB and a marker
    # module in PERL5OPT would print on the wrapper's stderr if loaded. ----
    {
        my $mdir = tempdir(CLEANUP => 1);
        open(my $wfh, '>', "$mdir/warnings.pm") or die $!;
        print $wfh "package warnings; BEGIN { print STDERR \"N3-MARKER-warnings\\n\" } sub import {} sub unimport {} 1;\n";
        close $wfh;
        open(my $mfh, '>', "$mdir/N3Marker.pm") or die $!;
        print $mfh "package N3Marker; BEGIN { print STDERR \"N3-MARKER-perl5opt\\n\" } 1;\n";
        close $mfh;
        my @target = ($^X, '-e', 'print "N3-TARGET\n"');

        local $ENV{PERL5LIB} = $mdir;
        local $ENV{PERLLIB}  = $mdir;
        local $ENV{PERL5OPT} = '-MN3Marker';

        # ids differ: the recorded spawn env has none of the three, the
        # parent keeps them
        $idsDiffer = 1;
        Proc::Background::reset_calls();
        (bless [], $SD)->_spawnProcess([@target], undef, $portFile);
        my $call = $Proc::Background::NEW_CALLS[-1];
        my $env = $call ? $call->{env} : {};
        ok(!exists $env->{PERL5LIB} && !exists $env->{PERLLIB} && !exists $env->{PERL5OPT},
            '79-57 N3: ids differ -- the wrapper spawn env has no PERL5LIB, PERLLIB, PERL5OPT');
        is(join('|', map { $ENV{$_} // 'UNDEF' } qw(PERL5LIB PERLLIB PERL5OPT)), "$mdir|$mdir|-MN3Marker",
            '79-57 N3: the parent env keeps all three after the spawn');

        # the wrapper exactly as Proc::Background would exec it: the
        # recorded argv under the recorded env
        my @argv = $call ? @{ $call->{args} } : ();
        my $out = '';
        if (@argv) {
            local %ENV = %$env;
            delete $ENV{LD_PRELOAD};    # the stub shim is an empty file
            my $pid = open(my $fh, '-|');
            die "79-57 N3 fork: $!" unless defined $pid;
            if (!$pid) {
                open(STDERR, '>&', \*STDOUT);
                exec { $argv[0] } @argv or do { print "N3-EXEC-FAILED\n"; require POSIX; POSIX::_exit(127); };
            }
            $out = do { local $/; <$fh> } // '';
            close($fh);
        }
        like($out, qr/N3-TARGET/, '79-57 N3: the wrapper ran the target');
        unlike($out, qr/N3-MARKER/, '79-57 N3: the wrapper run loads no module from PERL5LIB or PERL5OPT');

        # the wrapper code itself loads no module, even with PERL5LIB set
        my $code = $SD->can('_secureExecWrapperCode') ? $SD->_secureExecWrapperCode() : '';
        my $pid2 = open(my $fh2, '-|');
        die "79-57 N3 fork: $!" unless defined $pid2;
        if (!$pid2) {
            delete $ENV{PERL5OPT};
            open(STDERR, '>&', \*STDOUT);
            exec { $^X } $^X, '-e', $code, '--', '--', @target or do { print "N3-EXEC-FAILED\n"; require POSIX; POSIX::_exit(127); };
        }
        my $out2 = do { local $/; <$fh2> } // '';
        close($fh2);
        unlike($out2, qr/N3-MARKER-warnings/, '79-57 N3: the wrapper code loads no warnings.pm through PERL5LIB (no `no warnings` block)');

        # ids equal: argv and env byte-identical, the three stay in the env
        $idsDiffer = 0;
        Proc::Background::reset_calls();
        (bless [], $SD)->_spawnProcess([@target], undef, $portFile);
        my $eq = $Proc::Background::NEW_CALLS[-1];
        is_deeply($eq ? $eq->{args} : undef, \@target, '79-57 N3: ids equal -- argv identical to the input');
        is(join('|', map { $eq->{env}{$_} // 'UNDEF' } qw(PERL5LIB PERLLIB PERL5OPT)), "$mdir|$mdir|-MN3Marker",
            '79-57 N3: ids equal -- the spawn env keeps PERL5LIB, PERLLIB, PERL5OPT (byte-identical spawn)');
    }

    # ---- 79-57 (79-REVIEW-55-FIX IN-01): a target that cannot be exec'd ----
    if ($canBuild) {
        my $noexec = "$wdir/not-executable";
        open(my $nf, '>', $noexec) or die $!;
        print $nf "#!/bin/sh\necho NOEXEC-RAN\n";
        close $nf;
        chmod 0644, $noexec;
        for my $case ([ 'nonexistent target', "$wdir/no-such-target" ], [ 'non-executable file', $noexec ]) {
            my ($name, $t) = @$case;
            my @argv = $canBuild->({}, $t);
            my $pid = open(my $fh, '-|');
            die "79-57 IN-01 fork: $!" unless defined $pid;
            if (!$pid) {
                open(STDERR, '>&', \*STDOUT);
                exec { $argv[0] } @argv or do { print "IN01-EXEC-FAILED\n"; require POSIX; POSIX::_exit(126); };
            }
            my $out = do { local $/; <$fh> } // '';
            close($fh);
            my $st = $?;
            is($st >> 8, 127, "79-57 IN-01: $name -- wrapper exit status 127");
            my @lines = grep { /^\[spoton-exec\] exec failed:/ } split /\n/, $out;
            is(scalar(@lines), 1, "79-57 IN-01: $name -- exactly one [spoton-exec] exec failed: line");
        }
    }
    else {
        fail('79-57 IN-01: exec-failure path (no _secureExecArgv builder in SoloistDaemon)');
    }

    # ---- 79-57 (79-REVIEW-55-FIX IN-07): under -T with a world-writable PATH
    # element the wrapper still runs the absolute target ----
    if ($canBuild) {
        my $ww = tempdir(CLEANUP => 1);
        chmod 0777, $ww;
        local $ENV{PATH} = "$ww:/usr/bin:/bin";
        my @argv = $canBuild->(\%wpairs, $^X, '-e', $target);
        splice(@argv, 1, 0, '-T');
        my ($pid, $st, $out) = $runList->(@argv);
        is($st, 0, '79-57 IN-07: under -T with a world-writable PATH directory the wrapper exits 0');
        is($out, "$pid|$wdir|$wdir/p|1\n", '79-57 IN-07: and the absolute target ran in place');
    }
    else {
        fail('79-57 IN-07: taint PATH (no _secureExecArgv builder in SoloistDaemon)');
    }

    %ENV = %envSave;
}

# ============================================================
# 97.1-07 (Fable review H1): the BOUNDARY trace of the fake-libpulse shim is switched on in the RIG only, by a systemd drop-in on the guest LMS
# (Environment=SPOTON_BOUNDARY_SPIKE=1, tools/vm-rig/cmd/meas97.sh --prep boundary-trace-on). The plugin never sets, names or removes the variable,
# so with equal ids the soloist child inherits exactly what the LMS process has. BS-1 pins the production default (nothing set in the parent: the
# child carries nothing), BS-2 pins the inheritance the rig switch relies on (set in the parent: the child carries it). Both pass at the commit
# that adds them: they are guard cells, their ability to fail is shown by the mutants M07-BSENV (the plugin sets the variable) and M07-BSDEL (the
# plugin deletes it).
# ============================================================
{
    my $SD = 'Plugins::SpotOn::Unified::SoloistDaemon';
    my $shimDir = tempdir(CLEANUP => 1);
    open(my $sf, '>', "$shimDir/libpulse.so.0") or die "97.1-07 shim stub: $!";
    close($sf);

    no warnings 'redefine';
    local *Plugins::SpotOn::Soloist::libPath       = sub { return $shimDir; };
    local *Plugins::SpotOn::Soloist::libSearchPath = sub { return $shimDir; };
    local *Plugins::SpotOn::Unified::SoloistDaemon::_idsDiffer = sub { return 0; };

    my $portFile = "$shimDir/port";
    my @input    = ('/fake/bin/soloist', '-x');
    my $name     = 'SPOTON_BOUNDARY_SPIKE';

    {
        local $ENV{SPOTON_BOUNDARY_SPIKE};
        delete $ENV{SPOTON_BOUNDARY_SPIKE};
        my %before = %ENV;
        Proc::Background::reset_calls();
        (bless [], $SD)->_spawnProcess([@input], undef, $portFile);
        my $call = $Proc::Background::NEW_CALLS[-1];
        ok($call && !exists $call->{env}{$name} && eq_hash({ %ENV }, \%before),
           '97.1-07 BS-1: the variable is absent in the parent %ENV -> the child env has none and the parent %ENV is unchanged (production default, the plugin never sets it)');
    }
    {
        local $ENV{SPOTON_BOUNDARY_SPIKE} = '1';
        Proc::Background::reset_calls();
        (bless [], $SD)->_spawnProcess([@input], undef, $portFile);
        my $call = $Proc::Background::NEW_CALLS[-1];
        ok($call && defined $call->{env}{$name} && $call->{env}{$name} eq '1' && ($ENV{SPOTON_BOUNDARY_SPIKE} // '') eq '1',
           '97.1-07 BS-2: the variable is 1 in the parent %ENV (what the rig drop-in does) -> the child env carries 1 and the parent keeps it (inheritance the rig switch relies on)');
    }
}

# ---- 79-57 I-4: the wrapper is never used when the effective uid is 0 ----
{
    my $SD = 'Plugins::SpotOn::Unified::SoloistDaemon';
    my $use = $SD->can('_useSecureExec');
    ok($use, '79-57 I-4: _useSecureExec exists');
    my @table = (
        [ [0, 0, 0, 0],             0, 'all ids 0' ],
        [ [1000, 1000, 1000, 1000], 0, 'all ids equal' ],
        [ [1000, 0, 1000, 0],       0, 'effective uid 0 (the wrapper would raise the real uid to 0)' ],
        [ [1000, 0, 1000, 1000],    0, 'effective uid 0, gids equal' ],
        [ [0, 1001, 0, 1001],       1, 'real 0, effective 1001 (piCorePlayer)' ],
        [ [1001, 1001, 1001, 1002], 1, 'uids equal, gids differ, effective uid not 0' ],
    );
    for my $row (@table) {
        my ($ids, $want, $name) = @$row;
        is($use ? ($use->(@$ids) ? 1 : 0) : undef, $want, "79-57 I-4: _useSecureExec(@$ids) -> $want ($name)");
    }
}

# ---- 79-57 (79-REVIEW-55-FIX IN-05): smokeTest registers its pid in
# smokePids() until the verdict, so the orphan sweep (through
# DaemonManager->helperPids) spares a running smoke test ----
{
    my $SD = 'Plugins::SpotOn::Unified::SoloistDaemon';
    my $sp = $SD->can('smokePids');
    ok($sp, '79-57 IN-05: smokePids exists');
    for my $branch (qw(found timeout)) {
        my $tmpRoot = tempdir(CLEANUP => 1);
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::readKey  = sub { return 'fake-spak-key-79-57'; };
        local *Plugins::SpotOn::Soloist::_rootDir = sub { return $tmpRoot; };
        Proc::Background::reset_calls();
        Slim::Networking::Select::reset_calls();
        @Slim::Utils::Timers::TIMERS = ();
        my $calls = 0;
        $SD->smokeTest('/fake/candidate/soloist', sub { $calls++ });
        my $proc = $Proc::Background::NEW_CALLS[-1]{proc};
        is_deeply([ $sp ? $sp->($SD) : () ], [ 99999 ], "79-57 IN-05 ($branch): the running smoke pid is in smokePids()");
        if ($branch eq 'found') {
            syswrite($proc->write_handle, "soloist 1.3.8.70 build 1 (20260101) (gabc123) (linux/x86_64)\nclient expires in 80 days\n");
            $Slim::Networking::Select::ADD_READ_CALLS[-1][1]->();
        }
        else {
            no warnings 'once';
            local *Plugins::SpotOn::Unified::SoloistDaemon::_smokeVerdict = sub { return ('timeout') };
            _fire_last_timer();
        }
        is($calls, 1, "79-57 IN-05 ($branch): the verdict fired");
        is_deeply([ $sp ? $sp->($SD) : () ], [], "79-57 IN-05 ($branch): the pid left smokePids() at the verdict");
    }
}

# ============================================================
# 79-61 (79-REVIEW-FULL-2 WR-01): every daemon stop blocked the LMS event
# loop until the child exited. SoloistDaemon::stop called Proc::Background's
# die() with its default sequence (TERM 2 TERM 8 KILL 3 KILL 7) and a
# blocking waitpid after each signal: a daemon that ignores SIGTERM held the
# server for up to 10 s. Test::RealTermProc wraps a REAL forked child and
# implements die() exactly like the bundled Proc::Background::Unix
# (_terminate + _waitpid with alarm), so the HEAD code blocks here for real.
# The child traps TERM and sleeps 3 s; stop() must return within 200 ms while
# the child is still alive, and the TERM-then-KILL bound must still end it.
# ============================================================
{
    package Test::RealTermProc;
    use POSIX ();
    sub spawn {
        my ($class, $ignoreTermSeconds) = @_;
        my $pid = fork();
        die "fork: $!" unless defined $pid;
        if (!$pid) {
            $SIG{TERM} = 'IGNORE';
            my $end = time() + $ignoreTermSeconds;
            sleep 1 while time() < $end;
            POSIX::_exit(0);
        }
        return bless { pid => $pid, autoterminate => 1 }, $class;
    }
    sub pid   { $_[0]{pid} }
    sub autoterminate { my $s = shift; $s->{autoterminate} = $_[0] ? 1 : 0 if @_; $s->{autoterminate} }
    sub _waitpid {
        my ($self, $blocking, $wait) = @_;
        return 1 if $self->{reaped};
        my $r;
        if ($blocking && $wait) {
            local $SIG{ALRM} = sub { die "alarm\n" };
            alarm($wait);
            eval { $r = waitpid($self->{pid}, 0); };
            alarm(0);
        } else {
            $r = waitpid($self->{pid}, $blocking ? 0 : POSIX::WNOHANG());
        }
        if (defined $r && ($r == $self->{pid} || $r == -1)) { $self->{reaped} = 1; return 1; }
        return 0;
    }
    sub alive { my $self = shift; return $self->_waitpid(0) ? 0 : 1; }
    sub die {
        my $self = shift;
        return 1 unless $self->alive;
        my @seq = @_ ? @_ : qw(TERM 2 TERM 8 KILL 3 KILL 7);
        while (@seq && $self->alive) {
            my $sig = shift @seq;
            my $delay = shift @seq;
            kill($sig, $self->{pid});
            next unless defined $delay;
            last if $self->_waitpid(1, $delay);
        }
        return !$self->alive;
    }
    sub DESTROY { my $s = shift; kill('KILL', $s->{pid}) unless $s->{reaped}; waitpid($s->{pid}, 0) unless $s->{reaped}; }
}
{
    require Time::HiRes;
    my $SD = 'Plugins::SpotOn::Unified::SoloistDaemon';
    @Slim::Utils::Timers::TIMERS = ();

    # (a) a child that ignores TERM for 3 s, then exits by itself
    my $proc = Test::RealTermProc->spawn(3);
    my $daemon = bless [], $SD;
    $daemon->mac('aa:bb:cc:dd:61:01');
    $daemon->_proc($proc);
    select(undef, undef, undef, 0.2);    # the child has installed its TERM trap
    my $t0 = Time::HiRes::time();
    $daemon->stop;
    my $ms = int((Time::HiRes::time() - $t0) * 1000);
    diag("79-61 WR-01: stop() of a TERM-ignoring child returned after $ms ms");
    cmp_ok($ms, '<', 200, "79-61 WR-01: stop() returns within 200 ms although the child ignores SIGTERM (blocked_ms=$ms)");
    ok($proc->alive, '79-61 WR-01: the child is still alive when stop() returns (no blocking wait)');
    ok(scalar(@Slim::Utils::Timers::TIMERS) >= 1, '79-61 WR-01: the TERM-then-KILL escalation is left to a timer');

    # the child exits on its own after ~3 s; the next escalation step finds it gone
    my $deadline = Time::HiRes::time() + 6;
    while ($proc->alive && Time::HiRes::time() < $deadline) { select(undef, undef, undef, 0.1); }
    ok(!$proc->alive, '79-61 WR-01: the child that ends by itself is reaped without blocking the caller');
    Slim::Utils::Timers::fire_due(Time::HiRes::time() + 60) for 1 .. 5;
    is(scalar(@Slim::Utils::Timers::TIMERS), 0, '79-61 WR-01: no escalation timer is left once the child is gone');

    # (b) a child that ignores TERM for 60 s: the KILL step of the bound ends it
    @Slim::Utils::Timers::TIMERS = ();
    my $hard = Test::RealTermProc->spawn(60);
    my $d2 = bless [], $SD;
    $d2->mac('aa:bb:cc:dd:61:02');
    $d2->_proc($hard);
    select(undef, undef, undef, 0.2);
    $t0 = Time::HiRes::time();
    $d2->stop;
    my $ms2 = int((Time::HiRes::time() - $t0) * 1000);
    cmp_ok($ms2, '<', 200, "79-61 WR-01: stop() of a child that never reacts to TERM also returns at once ($ms2 ms)");
    ok(Plugins::SpotOn::Unified::ProcStop->can('terminatingFor')
        && Plugins::SpotOn::Unified::ProcStop->terminatingFor('aa:bb:cc:dd:61:02'),
        '79-61 WR-01: the player is registered as still terminating (no new daemon on top of it)');
    # walk the escalation: +2 s TERM again, +8 s KILL
    my $now = Time::HiRes::time();
    for my $step (2, 10, 13, 20) {
        Slim::Utils::Timers::fire_due($now + $step + 0.01);
        select(undef, undef, undef, 0.2);
    }
    ok(!$hard->alive, '79-61 WR-01: the child is gone after the TERM-then-KILL bound (KILL at +10 s)');
    ok(!Plugins::SpotOn::Unified::ProcStop->terminatingFor('aa:bb:cc:dd:61:02'),
        '79-61 WR-01: the terminating registration is cleared once the child is gone');
    is($hard->autoterminate, 0, '79-61 WR-01: autoterminate is off for a process under async stop (DESTROY never blocks)');
    @Slim::Utils::Timers::TIMERS = ();
}

# ---- 79-61 (FULL-2 WR-01) callers that relied on the synchronous stop ----
# (c) stopForSync: the sync subscription's initHelpers runs 0.1 s later; a
#     daemon still exiting then would miss its restart -- initHelpers is
#     re-armed once the process is gone.
# (d) smokeTest: the throwaway dir and the smokePids() entry (spared by the
#     orphan sweep) stay until the smoke process is gone.
{
    package Test::SlowProc;
    sub new   { bless { alive => 1, sig => [] }, shift }
    sub alive { $_[0]{alive} }
    sub pid   { 99999 }
    sub die   { my $s = shift; push @{ $s->{sig} }, @_ ? @_ : 'DEFAULT'; $s->{alive} = 0 if $s->{dies}; return 0; }
    sub autoterminate { 0 }
    sub write_handle { undef }
}
{
    my $SD = 'Plugins::SpotOn::Unified::SoloistDaemon';
    @Slim::Utils::Timers::TIMERS = ();
    my $p = Test::SlowProc->new;
    my $d = bless [], $SD;
    $d->mac('aa:bb:cc:dd:61:03');
    $d->_proc($p);
    $d->stopForSync;
    is_deeply($p->{sig}, ['TERM'], '79-61 WR-01 (c): stopForSync sends one non-blocking TERM');
    ok(!(grep { ($_->[0] // '') eq 'Plugins::SpotOn::Unified::DaemonManager' } @Slim::Utils::Timers::TIMERS),
        '79-61 WR-01 (c): no initHelpers re-run while the process still exits');
    # The real DaemonManager does not load in this harness; a minimal one
    # (initHelpers only) stands in so the re-arm is observable.
    unless (defined &Plugins::SpotOn::Unified::DaemonManager::initHelpers) {
        no strict 'refs';
        *{'Plugins::SpotOn::Unified::DaemonManager::initHelpers'} = sub { };
    }
    unless ($INC{'Plugins/SpotOn/Unified/DaemonManager.pm'}) { delete $INC{'Plugins/SpotOn/Unified/DaemonManager.pm'}; $INC{'Plugins/SpotOn/Unified/DaemonManager.pm'} = __FILE__; }
    $p->{alive} = 0;
    Slim::Utils::Timers::fire_due(Time::HiRes::time() + 3);
    my @reArmed = grep { ($_->[0] // '') eq 'Plugins::SpotOn::Unified::DaemonManager'
        && $_->[2] == \&Plugins::SpotOn::Unified::DaemonManager::initHelpers } @Slim::Utils::Timers::TIMERS;
    is(scalar(@reArmed), 1, '79-61 WR-01 (c): initHelpers is re-armed once the process is gone');
    @Slim::Utils::Timers::TIMERS = ();
}
{
    my $SD = 'Plugins::SpotOn::Unified::SoloistDaemon';
    my $tmpRoot = tempdir(CLEANUP => 1);
    no warnings 'redefine';
    local *Plugins::SpotOn::Soloist::readKey  = sub { return 'fake-spak-key-79-61'; };
    local *Plugins::SpotOn::Soloist::_rootDir = sub { return $tmpRoot; };
    Proc::Background::reset_calls();
    Slim::Networking::Select::reset_calls();
    @Slim::Utils::Timers::TIMERS = ();
    my $calls = 0;
    $SD->smokeTest('/fake/candidate/soloist', sub { $calls++ });
    my $proc = $Proc::Background::NEW_CALLS[-1]{proc};
    # this smoke process ignores TERM: die() leaves it alive
    local *Test::FakeSmokeProc::die = sub { $_[0]->{die_count}++; return 0; };
    syswrite($proc->write_handle, "soloist 1.3.8.70 build 1 (20260101) (gabc123) (linux/x86_64)\nclient expires in 80 days\n");
    $Slim::Networking::Select::ADD_READ_CALLS[-1][1]->();
    is($calls, 1, '79-61 WR-01 (d): the verdict fires without waiting for the smoke process');
    is_deeply([ $SD->smokePids ], [ 99999 ], '79-61 WR-01 (d): a smoke process that is still exiting stays spared by the orphan sweep');
    my @dirs = grep { -d $_ } glob("$tmpRoot/smoke/*");
    ok(scalar(@dirs) >= 1, '79-61 WR-01 (d): its throwaway data dir is kept while it still runs');
    $proc->set_alive(0);
    Slim::Utils::Timers::fire_due(Time::HiRes::time() + 60) for 1 .. 5;
    is_deeply([ $SD->smokePids ], [], '79-61 WR-01 (d): once it is gone the pid leaves smokePids()');
    @dirs = grep { -d $_ } glob("$tmpRoot/smoke/*");
    is(scalar(@dirs), 0, '79-61 WR-01 (d): ... and the throwaway data dir is removed');
    @Slim::Utils::Timers::TIMERS = ();
}

# ============================================================
# GH #208 (quick 261111-j58): _pruneSoloistCache() deletes the oldest files of
# the Soloist audio cache (<cacheDir>/cache/<2 hex>/<40 hex>.file, format
# string "%s%.2x/%s.file" of the binary) until the total is at or below the
# limit. Full scan (not budgeted), then at least one unlink and at most
# SOLOIST_PRUNE_BUDGET_S seconds of deletions per call. The sub returns
# (deleted, freed, incomplete). Fixtures live in fresh tempdirs only; files
# are sparse (truncate). Names carry "j58 prune: <ID> " (the gate greps by ID).
# A missing sub fails by name (-1 triple), it never kills the test file.
# ============================================================
{
    require Fcntl;
    require Time::HiRes;
    my $CLS = 'Plugins::SpotOn::Unified::SoloistDaemon';
    my $P   = $CLS->can('_pruneSoloistCache');

    my $pid = sub { my ($pfx, $n) = @_; return $pfx . sprintf('%038x', $n) };
    my $pf  = sub { my ($pfx, $n) = @_; return $pid->($pfx, $n) . '.file' };
    my $mk  = sub {
        my ($path, $bytes, $mtime) = @_;
        make_path(dirname($path));
        open(my $fh, '>:raw', $path) or die "mk $path: $!";
        truncate($fh, $bytes) or die "truncate $path: $!";
        close($fh);
        utime($mtime, $mtime, $path) if defined $mtime;
    };
    my $call = sub {
        my @r = eval { $P ? $P->($CLS, @_) : (-1, -1, -1) };
        return $@ ? ("DIED: $@") : @r;
    };
    # fresh player cache dir: $pc = <player>/cache, $root = <pc>/cache
    my $fresh = sub {
        my $player = tempdir(CLEANUP => 1);
        return ($player, "$player/cache", "$player/cache/cache");
    };
    my $now = time();
    my $K = 614400;

    ok(defined $P, 'j58 prune: P1 _pruneSoloistCache exists');
    is($CLS->can('SOLOIST_PRUNE_BUDGET_S') ? $CLS->SOLOIST_PRUNE_BUDGET_S : undef, 2,
        'j58 prune: P2 SOLOIST_PRUNE_BUDGET_S is 2');

    # ---- A: oldest first across two sub dirs
    {
        my ($player, $pc, $root) = $fresh->();
        my @f = ("$root/ab/" . $pf->('ab', 1), "$root/cd/" . $pf->('cd', 2), "$root/ab/" . $pf->('ab', 3));
        $mk->($f[0], $K, $now - 300); $mk->($f[1], $K, $now - 200); $mk->($f[2], $K, $now - 100);
        my @r = $call->($pc, 716800);
        is_deeply(\@r, [ 2, 1228800, 0 ], 'j58 prune: A1 the two oldest files are deleted, (deleted, freed, incomplete) returned');
        ok(!-e $f[0] && !-e $f[1], 'j58 prune: A2 the two oldest files are gone');
        ok(-e $f[2], 'j58 prune: A3 the newest file stays');
    }

    # ---- T: mtime tie, the lexically smaller path goes first
    {
        my ($player, $pc, $root) = $fresh->();
        my @f = ("$root/ab/" . $pf->('ab', 1), "$root/cd/" . $pf->('cd', 2));
        $mk->($f[0], $K, $now - 200); $mk->($f[1], $K, $now - 200);
        my @r = $call->($pc, 716800);
        is_deeply(\@r, [ 1, 614400, 0 ], 'j58 prune: T1 one file of a mtime tie is deleted');
        ok(!-e $f[0], 'j58 prune: T2 the lexically smaller path (ab) is the one that is gone');
        ok(-e $f[1], 'j58 prune: T3 the larger path (cd) stays');
    }

    # ---- B: default limit (1 GiB) and default budget
    {
        my ($player, $pc, $root) = $fresh->();
        my @f = map { "$root/0$_/" . $pf->("0$_", $_) } 1 .. 3;
        $mk->($f[$_], 419430400, $now - 300 + $_ * 100) for 0 .. 2;
        my @r = $call->($pc, undef, undef);
        is_deeply(\@r, [ 1, 419430400, 0 ], 'j58 prune: B1 undef limit means 1 GiB, undef budget does not stop it');
        ok(!-e $f[0] && -e $f[1] && -e $f[2], 'j58 prune: B2 only the oldest of three 400 MB files is gone');
    }

    # ---- C: only strict names in <pc>/cache/<2 hex>/ are ever deleted
    {
        my ($player, $pc, $root) = $fresh->();
        my @strict = ("$root/ab/" . $pf->('ab', 1), "$root/ef/" . $pf->('ef', 2));
        $mk->($_, 100, $now - 500) for @strict;
        my %keep = (
            C1 => [ "$root/ab/" . $pid->('ab', 3) . '.tmp', "$root/ab/" . $pid->('ab', 4) ],
            C2 => [ "$root/ab/" . uc($pid->('ab', 255)) . '.file',
                    # 98-07 (D-14 pt6, mutant C2): a lower-case prefix with an UPPER-case tail
                    "$root/ab/ab" . uc(substr($pid->('ab', 255), 2)) . '.file' ],
            C3 => [ "$root/ab/" . substr($pid->('ab', 5), 1) . '.file', "$root/ab/" . $pid->('ab', 6) . '0.file' ],
            C4 => [ "$root/ab/" . $pf->('cd', 5) ],
            C5 => [ "$root/zz/" . $pf->('ab', 6), "$root/abc/" . $pf->('ab', 7) ],
            C6 => [ "$root/" . $pf->('ab', 8) ],
            C7 => [ "$pc/ab/" . $pf->('ab', 9) ],
            C8 => [ "$player/data/cache/ab/" . $pf->('ab', 10) ],
        );
        $mk->($_, 100, $now - 900) for map { @$_ } values %keep;
        my @r = $call->($pc, 1);
        is_deeply(\@r, [ 2, 200, 0 ], 'j58 prune: C0 exactly the two strict files are deleted, limit 1');
        my %why = (
            C1 => 'a .tmp name and a bare 40-hex name survive',
            C2 => 'an upper-case id, and an upper-case tail after a lower-case prefix, survive',
            C3 => 'a 39-hex and a 41-hex .file name survive',
            C4 => 'a name whose prefix differs from its dir survives',
            C5 => 'files in a non-hex dir and in a 3-char dir survive',
            C6 => 'a file loose in the cache root survives',
            C7 => 'a 2-hex dir directly under the player cache dir (outside cache/) survives',
            C8 => 'the sibling data/cache store (Soloist state) is never touched',
        );
        for my $id (qw(C1 C2 C3 C4 C5 C6 C7 C8)) {
            ok((scalar(grep { -e $_ } @{ $keep{$id} }) == scalar(@{ $keep{$id} })), "j58 prune: $id $why{$id}");
        }
    }

    # ---- D: symlinks are never followed
    {
        my ($player, $pc, $root) = $fresh->();
        my $outside = tempdir(CLEANUP => 1);
        $mk->("$outside/cd/" . $pf->('cd', 1), 100, $now - 800);
        $mk->("$outside/target.file", 100, $now - 800);
        make_path($root, "$root/ef", "$root/ab");
        symlink("$outside/cd", "$root/cd") or die "symlink: $!";
        symlink("$outside/target.file", "$root/ef/" . $pf->('ef', 2)) or die "symlink: $!";
        $mk->("$root/ab/" . $pf->('ab', 3), 100, $now - 700);
        my @r = $call->($pc, 1);
        is_deeply(\@r, [ 1, 100, 0 ], 'j58 prune: D1 only the real file is deleted, symlinks do not count');
        ok(-l "$root/cd" && -e "$outside/cd/" . $pf->('cd', 1), 'j58 prune: D2 a symlinked 2-hex dir is not followed, its target file is untouched');
        ok(-l "$root/ef/" . $pf->('ef', 2) && -e "$outside/target.file", 'j58 prune: D3 a symlinked .file stays and its target is untouched');

        my $pc2      = tempdir(CLEANUP => 1);
        my $outside2 = tempdir(CLEANUP => 1);
        my $victim   = "$outside2/ab/" . $pf->('ab', 4);
        $mk->($victim, 100, $now - 800);
        symlink($outside2, "$pc2/cache") or die "symlink: $!";
        my @r2 = $call->($pc2, 1);
        ok(eq_array(\@r2, [ 0, 0, 0 ]) && -e $victim, 'j58 prune: D4 a symlinked cache root yields (0, 0, 0) and its file is untouched');
    }

    # ---- E: edges, never die
    {
        my ($player, $pc, $root) = $fresh->();
        my $f = "$root/ab/" . $pf->('ab', 1);
        $mk->($f, 100, $now - 100);
        my @r = $call->($pc, 1000);
        ok(eq_array(\@r, [ 0, 0, 0 ]) && -e $f, 'j58 prune: E1 below the limit nothing is deleted');

        my ($p2, $pc2, $root2) = $fresh->();
        make_path($root2);
        is_deeply([ $call->($pc2, 1) ], [ 0, 0, 0 ], 'j58 prune: E2 an empty cache dir returns (0, 0, 0)');

        my $p3 = tempdir(CLEANUP => 1);
        is_deeply([ $call->($p3, 1) ], [ 0, 0, 0 ], 'j58 prune: E3 a dir without a cache/ subdir returns (0, 0, 0)');
        is_deeply([ $call->("$p3/does-not-exist", 1) ], [ 0, 0, 0 ], 'j58 prune: E4 a nonexistent dir returns (0, 0, 0) without dying');
        is_deeply([ $call->(undef, 1) ], [ 0, 0, 0 ], 'j58 prune: E5 undef returns (0, 0, 0) without dying');
        is_deeply([ $call->('', 1) ], [ 0, 0, 0 ], 'j58 prune: E6 the empty string returns (0, 0, 0) without dying');
    }

    # ---- G: time budget of the deletion phase
    {
        no warnings 'redefine';

        # G1: budget 0 still deletes one file (guaranteed progress)
        my ($player, $pc, $root) = $fresh->();
        my @f = ("$root/ab/" . $pf->('ab', 1), "$root/ab/" . $pf->('ab', 2));
        $mk->($f[0], $K, $now - 200); $mk->($f[1], $K, $now - 100);
        my @r = $call->($pc, 1, 0);
        ok(eq_array(\@r, [ 1, 614400, 1 ]) && !-e $f[0] && -e $f[1],
            'j58 prune: G1 budget 0 still deletes the oldest file and reports incomplete');

        # G2: partial run on a fake clock, exactly three reads
        ($player, $pc, $root) = $fresh->();
        @f = map { "$root/ab/" . $pf->('ab', $_) } 1 .. 4;
        $mk->($f[$_], $K, $now - 400 + $_ * 100) for 0 .. 3;
        my $fake = 0; my $reads = 0;
        {
            local *Time::HiRes::time = sub { $reads++; return ++$fake };
            @r = $call->($pc, 716800, 2);
        }
        ok(eq_array(\@r, [ 2, 1228800, 1 ]) && !-e $f[0] && !-e $f[1] && -e $f[2] && -e $f[3] && $reads == 3,
            'j58 prune: G2 on a fake clock two files go, the budget stops the rest, exactly three clock reads');

        # G3: scan time is not charged to the deletion budget
        ($player, $pc, $root) = $fresh->();
        @f = map { "$root/ab/" . $pf->('ab', $_) } 1 .. 3;
        $mk->($f[$_], $K, $now - 300 + $_ * 100) for 0 .. 2;
        my $vt = 0;
        {
            local *Time::HiRes::time = sub { return $vt };
            local *Plugins::SpotOn::Unified::SoloistDaemon::S_ISDIR = sub { $vt += 10; return Fcntl::S_ISDIR($_[0]) };
            @r = $call->($pc, 716800, 2);
        }
        ok(eq_array(\@r, [ 2, 1228800, 0 ]) && !-e $f[0] && !-e $f[1] && -e $f[2],
            'j58 prune: G3 a slow scan does not eat the deletion budget');

        # G4: budget gone at the first check, still one file of progress
        ($player, $pc, $root) = $fresh->();
        @f = map { "$root/ab/" . $pf->('ab', $_) } 1 .. 3;
        $mk->($f[$_], $K, $now - 300 + $_ * 100) for 0 .. 2;
        my $v4 = 0;
        {
            local *Time::HiRes::time = sub { $v4 += 10; return $v4 };
            @r = $call->($pc, 716800, 2);
        }
        ok(eq_array(\@r, [ 1, 614400, 1 ]) && !-e $f[0] && -e $f[1] && -e $f[2],
            'j58 prune: G4 budget gone at the first check still deletes exactly the oldest file');
    }

    # ---- H: 98-07 (D-14 pt1/pt2): one summary WARN for failed unlinks, one line for a symlinked root
    {
        no warnings 'redefine';
        my ($player, $pc, $root) = $fresh->();
        my @f = map { "$root/ab/" . $pf->('ab', $_) } 1 .. 5;
        $mk->($f[$_], $K, $now - 500 + $_ * 10) for 0 .. 4;
        @Slim::Utils::Log::logged = ();
        my @r;
        {
            local *Plugins::SpotOn::Unified::SoloistDaemon::_unlinkFile = sub { $! = 13; return 0 };
            @r = $call->($pc, 1);
        }
        my @sum  = grep { defined $_ && /cache prune could not delete 5 file\(s\)/ } @Slim::Utils::Log::logged;
        my @each = grep { defined $_ && /cannot prune cache file/ } @Slim::Utils::Log::logged;
        is_deeply(\@r, [ 0, 0, 1 ], 'j58 prune: H1 five failed unlinks: nothing deleted, incomplete is 1 (still over the limit)');
        is(scalar(@sum), 1, 'j58 prune: H2 exactly one summary WARN with the count');
        like($sum[0] // '', qr/under \Q$root\E .*first error: .*\S/, 'j58 prune: H3 the summary names the root and the first error text');
        is(scalar(@each), 0, 'j58 prune: H4 no per-file WARN');
        ok((scalar(grep { -e $_ } @f) == 5), 'j58 prune: H5 all five files are still there');

        # a run that deletes everything logs no summary WARN
        ($player, $pc, $root) = $fresh->();
        $mk->("$root/ab/" . $pf->('ab', 1), $K, $now - 100);
        @Slim::Utils::Log::logged = ();
        @r = $call->($pc, 1);
        is(scalar(grep { defined $_ && /could not delete/ } @Slim::Utils::Log::logged), 0, 'j58 prune: H6 a clean run logs no failure summary');

        # symlinked root: one line, nothing deleted
        my $pc2      = tempdir(CLEANUP => 1);
        my $outside2 = tempdir(CLEANUP => 1);
        my $victim   = "$outside2/ab/" . $pf->('ab', 4);
        $mk->($victim, $K, $now - 800);
        symlink($outside2, "$pc2/cache") or die "symlink: $!";
        @Slim::Utils::Log::logged = ();
        my @r2 = $call->($pc2, 1);
        my @sl = grep { defined $_ && /cache prune skipped: .* is a symlink/ } @Slim::Utils::Log::logged;
        is(scalar(@sl), 1, 'j58 prune: H7 a symlinked cache root logs exactly one skipped line');
        like($sl[0] // '', qr/\Q$pc2\E\/cache/, 'j58 prune: H8 the line names the root');
        ok(eq_array(\@r2, [ 0, 0, 0 ]) && -e $victim, 'j58 prune: H9 nothing behind the link is deleted');
    }

    # ---- I: 98-07 (D-14 pt3, release IN-01): the prune leaves the demand start
    {
        no warnings 'redefine';
        my $MIB    = 1024 * 1024;
        my $SLICE  = \&Plugins::SpotOn::Unified::SoloistDaemon::_pruneSlice;
        my $isSlice = sub { grep { ref($_->[2]) eq 'CODE' && $_->[2] == $SLICE } @Slim::Utils::Timers::TIMERS };
        my $mkd = sub {
            my ($mac, $pc, $alive) = @_;
            my $d = bless [], $CLS;
            $d->mac($mac);
            my $p = Test::SlowProc->new;
            $p->{alive} = $alive ? 1 : 0;
            $d->_proc($p);
            $d->_pruneCacheDir($pc) if defined $pc && $d->can('_pruneCacheDir');
            return ($d, $p);
        };
        # a player cache of N sparse files of 600 MiB (limit 1024 MiB: the oldest go first)
        my $big = sub {
            my ($n) = @_;
            my ($player, $pc, $root) = $fresh->();
            my @f = map { "$root/ab/" . $pf->('ab', $_) } 1 .. $n;
            $mk->($f[$_ - 1], 600 * $MIB, $now - 1000 + $_ * 10) for 1 .. $n;
            return ($player, $pc, \@f);
        };
        my $left = sub { scalar(grep { -e $_ } @{ $_[0] }) };

        ok(defined &Plugins::SpotOn::Unified::SoloistDaemon::_pruneSlice, 'I0 _pruneSlice exists');
        is($CLS->can('SOLOIST_PRUNE_SLICE_S') ? $CLS->SOLOIST_PRUNE_SLICE_S : undef, 0.25, 'I0 SOLOIST_PRUNE_SLICE_S is 0.25');

        # ---- stop with SYNC unset: a slice timer once the process is gone, not before
        {
            @Slim::Utils::Timers::TIMERS = ();
            local $Plugins::SpotOn::Unified::ProcStop::SYNC = 0;
            my ($player, $pc, $f) = $big->(3);
            my ($d, $p) = $mkd->('aa:bb:cc:dd:98:01', $pc, 1);
            my $cb = 0;
            $d->stop(onGone => sub { $cb++ });
            is(scalar($isSlice->()), 0, 'I1 no slice timer while the process still exits');
            is($left->($f), 3, 'I1 nothing deleted while the process still exits');
            $p->{alive} = 0;
            Slim::Utils::Timers::fire_due(Time::HiRes::time() + 3);
            is($cb, 1, 'I2 the caller onGone ran once');
            is(scalar($isSlice->()), 1, 'I2 one slice timer is set once the process is gone');
            is($left->($f), 3, 'I2 and nothing is deleted before that timer fires');
            @Slim::Utils::Timers::TIMERS = ();
        }

        # ---- the slice: bounded per slice by SOLOIST_PRUNE_SLICE_S, re-arms, ends at the run budget
        {
            @Slim::Utils::Timers::TIMERS = ();
            local $Plugins::SpotOn::Unified::ProcStop::SYNC = 0;
            my ($player, $pc, $f) = $big->(5);
            my ($d) = $mkd->('aa:bb:cc:dd:98:02', $pc, 0);
            $d->stop;
            is(scalar($isSlice->()), 1, 'stop_without_callback_prunes: a stop without callback sets a slice timer once the process is gone');
            is($left->($f), 5, 'stop_without_callback_prunes: and nothing dies before that timer fires');
            my $v = 0;
            local *Time::HiRes::time = sub { return $v += 0.3 };
            Slim::Utils::Timers::fire_due(1e12);
            is($left->($f), 4, 'I3 the first slice deleted one file (a 0.25 s slice is over after the first unlink)');
            is(scalar($isSlice->()), 1, 'I3 and re-armed itself');
            my $n = 0;
            while ($isSlice->() && $n++ < 20) { Slim::Utils::Timers::fire_due(1e12) }
            ok($n < 20, 'I4 the re-arming ends (the run budget is used)');
            ok($left->($f) >= 1 && $left->($f) < 4, 'I4 further slices deleted more, but the run stopped at the budget with files left');
            is(scalar($isSlice->()), 0, 'I4 no slice timer left after the run');
            @Slim::Utils::Timers::TIMERS = ();
        }
        {
            @Slim::Utils::Timers::TIMERS = ();
            local $Plugins::SpotOn::Unified::ProcStop::SYNC = 0;
            my ($player, $pc, $f) = $big->(3);
            my ($d) = $mkd->('aa:bb:cc:dd:98:03', $pc, 0);
            $d->stop;
            my $n = 0;
            while ($isSlice->() && $n++ < 20) { Slim::Utils::Timers::fire_due(1e12) }
            is($left->($f), 1, 'I5 an ordinary clock: the slices bring the cache under the limit (one 600 MiB file of three left)');
            is(scalar($isSlice->()), 0, 'I5 and stop re-arming once under the limit');
            @Slim::Utils::Timers::TIMERS = ();
        }

        # ---- 98-11 A2-IN-2: one summary line per run, not one per slice
        {
            @Slim::Utils::Timers::TIMERS = ();
            local $Plugins::SpotOn::Unified::ProcStop::SYNC = 0;
            my ($player, $pc, $f) = $big->(5);
            my ($d) = $mkd->('aa:bb:cc:dd:98:14', $pc, 0);
            my @lines;    # one entry per summary line (INFOLOG is compiled out here)
            local *Plugins::SpotOn::Unified::SoloistDaemon::_logPruned = sub { push @lines, [@_] if $_[1] || $_[3] };
            $d->stop;
            my $v = 0;
            local *Time::HiRes::time = sub { return $v += 0.3 };
            my $n = 0;
            while ($isSlice->() && $n++ < 20) { Slim::Utils::Timers::fire_due(1e12) }
            my $gone = 5 - $left->($f);
            ok($gone >= 2, 'a2_in_2: the run took more than one slice');
            is(scalar(@lines), 1, 'a2_in_2: a sliced run writes one summary line');
            is_deeply([ @{ $lines[-1] || [] }[1 .. 3] ], [ $gone, $gone * 600 * $MIB, 1 ],
                'a2_in_2: with the sum of files and bytes of the run, still over the limit');
            @Slim::Utils::Timers::TIMERS = ();
        }

        # ---- never under a live daemon
        {
            @Slim::Utils::Timers::TIMERS = ();
            local $Plugins::SpotOn::Unified::ProcStop::SYNC = 0;
            my ($player, $pc, $f) = $big->(3);
            my ($d) = $mkd->('aa:bb:cc:dd:98:04', $pc, 0);
            $d->stop;
            is(scalar($isSlice->()), 1, 'I6 a slice is pending');
            local $Plugins::SpotOn::Unified::SoloistDaemon::liveCacheDir{$pc} = 4242;
            Slim::Utils::Timers::fire_due(1e12);
            is($left->($f), 3, 'I6 a slice that finds a live daemon for its cache dir deletes nothing');
            is(scalar($isSlice->()), 0, 'I6 and does not re-arm');
            # a stop while another daemon of that cache dir is alive sets no slice timer at all
            my ($d2) = $mkd->('aa:bb:cc:dd:98:05', $pc, 0);
            $d2->stop;
            is(scalar($isSlice->()), 0, 'I7 a stop while another daemon of the cache dir is alive sets no slice timer');
            @Slim::Utils::Timers::TIMERS = ();
        }

        # ---- a start kills the pending slice (any object of that cache dir)
        {
            @Slim::Utils::Timers::TIMERS = ();
            local $Plugins::SpotOn::Unified::ProcStop::SYNC = 0;
            my ($player, $pc, $f) = $big->(3);
            my ($d) = $mkd->('aa:bb:cc:dd:98:06', $pc, 0);
            $d->stop;
            is(scalar($isSlice->()), 1, 'I8 a slice is pending');
            my $cancel = $CLS->can('_cancelPruneSlice'); $cancel->($pc) if $cancel;
            is(scalar($isSlice->()), 0, 'I8 _cancelPruneSlice (the start path) kills it');
            Slim::Utils::Timers::fire_due(1e12);
            is($left->($f), 3, 'I8 and nothing is deleted afterwards');
        }

        # ---- second stop: exactly one pending slice
        {
            @Slim::Utils::Timers::TIMERS = ();
            local $Plugins::SpotOn::Unified::ProcStop::SYNC = 0;
            my ($player, $pc, $f) = $big->(3);
            my ($d1) = $mkd->('aa:bb:cc:dd:98:07', $pc, 0);
            my ($d2) = $mkd->('aa:bb:cc:dd:98:08', $pc, 0);
            $d1->stop; $d2->stop;
            is(scalar($isSlice->()), 1, 'second_stop_one_slice_timer: two stops of the same cache dir leave one pending slice');
            @Slim::Utils::Timers::TIMERS = ();
        }

        # ---- stop before any start: nothing
        {
            @Slim::Utils::Timers::TIMERS = ();
            local $Plugins::SpotOn::Unified::ProcStop::SYNC = 0;
            my $calls = 0;
            local *Plugins::SpotOn::Unified::SoloistDaemon::_pruneSoloistCache = sub { $calls++; return (0, 0, 0) };
            my ($d) = $mkd->('aa:bb:cc:dd:98:09', undef, 0);
            my $cb = 0;
            $d->stop(onGone => sub { $cb++ });
            is($calls, 0, 'stop_before_start_prunes_nothing: no prune call');
            is(scalar($isSlice->()), 0, 'stop_before_start_prunes_nothing: no slice timer');
            is($cb, 1, 'stop_before_start_prunes_nothing: the caller onGone ran once');
            local $Plugins::SpotOn::Unified::ProcStop::SYNC = 1;
            local $Plugins::SpotOn::Unified::SoloistDaemon::syncPruneDone;
            my ($d2) = $mkd->('aa:bb:cc:dd:98:10', undef, 1);
            $d2->stop;
            is($calls, 0, 'stop_before_start_prunes_nothing: also under SYNC no prune call');
            ok(!$Plugins::SpotOn::Unified::SoloistDaemon::syncPruneDone, 'stop_before_start_prunes_nothing: a no-op stop does not use up the once-per-process prune');
        }

        # ---- SYNC (permanent shutdown): one synchronous prune in onGone, before the caller's callback, no timer
        {
            @Slim::Utils::Timers::TIMERS = ();
            local $Plugins::SpotOn::Unified::ProcStop::SYNC = 1;
            local $Plugins::SpotOn::Unified::SoloistDaemon::syncPruneDone;
            my ($player, $pc, $f) = $big->(3);
            my ($d, $p) = $mkd->('aa:bb:cc:dd:98:11', $pc, 1);
            $p->{dies} = 1;    # the blocking die ends it
            my $seen;
            $d->stop(onGone => sub { $seen = $left->($f) });
            is($seen, 1, 'I9 under SYNC the prune ran synchronously before the caller onGone (one 600 MiB file left of three)');
            is(scalar($isSlice->()), 0, 'I9 under SYNC no slice timer is set');
            ok($Plugins::SpotOn::Unified::SoloistDaemon::syncPruneDone, 'I9 the once-per-process flag is set');
        }

        # ---- once per LMS process: two players' stops at shutdown, one synchronous prune
        {
            @Slim::Utils::Timers::TIMERS = ();
            local $Plugins::SpotOn::Unified::ProcStop::SYNC = 1;
            local $Plugins::SpotOn::Unified::SoloistDaemon::syncPruneDone;
            my ($pA, $pcA, $fA) = $big->(3);
            my ($pB, $pcB, $fB) = $big->(3);
            my $calls = 0;
            my $orig = \&Plugins::SpotOn::Unified::SoloistDaemon::_pruneSoloistCache;
            local *Plugins::SpotOn::Unified::SoloistDaemon::_pruneSoloistCache = sub { $calls++; return $orig->(@_) };
            my ($dA, $qA) = $mkd->('aa:bb:cc:dd:98:12', $pcA, 1);
            my ($dB, $qB) = $mkd->('aa:bb:cc:dd:98:13', $pcB, 1);
            $_->{dies} = 1 for $qA, $qB;
            $dA->stop; $dB->stop;
            is($calls, 1, 'sync_prune_once_per_process: one synchronous prune call in total');
            is($left->($fA), 1, 'sync_prune_once_per_process: the first cache was pruned');
            is($left->($fB), 3, 'sync_prune_once_per_process: the second stays for the next ordinary stop');
            is(scalar($isSlice->()), 0, 'sync_prune_once_per_process: no slice timer');
        }
    }

    # ---- K: 98-11 A2-IN-3: the one shutdown prune is not used up by a player that needs none
    {
        my $MIB = 1024 * 1024;
        @Slim::Utils::Timers::TIMERS = ();
        local $Plugins::SpotOn::Unified::ProcStop::SYNC = 1;
        local $Plugins::SpotOn::Unified::SoloistDaemon::syncPruneDone;
        my ($pA, $pcA, $rootA) = $fresh->();
        my @fA = ("$rootA/ab/" . $pf->('ab', 1));
        $mk->($fA[0], 600 * $MIB, $now - 900);
        my ($pB, $pcB, $rootB) = $fresh->();
        my @fB = map { "$rootB/ab/" . $pf->('ab', $_) } 1 .. 3;
        $mk->($fB[$_ - 1], 600 * $MIB, $now - 1000 + $_ * 10) for 1 .. 3;
        for my $pair ([ 'aa:bb:cc:dd:13:01', $pcA ], [ 'aa:bb:cc:dd:13:02', $pcB ]) {
            my $d = bless [], $CLS;
            $d->mac($pair->[0]);
            my $p = Test::SlowProc->new;
            $p->{dies} = 1;
            $d->_proc($p);
            $d->_pruneCacheDir($pair->[1]);
            $d->stop;
        }
        is(scalar(grep { -e $_ } @fA), 1, 'a2_in_3: the player under the limit keeps its file');
        is(scalar(grep { -e $_ } @fB), 1, 'a2_in_3: the player over the limit is still pruned at this shutdown');
        ok($Plugins::SpotOn::Unified::SoloistDaemon::syncPruneDone, 'a2_in_3: and now the one prune is used up');
    }

    # ---- J: 98-11 A2-IN-1: ProcStop runs onGone although the process still lives
    {
        no warnings 'redefine';
        for my $sync (1, 0) {
            my $how = $sync ? 'SYNC' : 'giving up';
            @Slim::Utils::Timers::TIMERS = ();
            local $Plugins::SpotOn::Unified::ProcStop::SYNC = $sync;
            local $Plugins::SpotOn::Unified::SoloistDaemon::syncPruneDone;
            my $calls = 0;
            local *Plugins::SpotOn::Unified::SoloistDaemon::_pruneSoloistCache = sub { $calls++; return (0, 0, 0) };
            my $pc = "$cache_dir/a2in1-$sync";
            my $d = bless [], $CLS;
            $d->mac("aa:bb:cc:dd:11:0$sync");
            my $p = Test::SlowProc->new;    # no signal ends it
            $d->_proc($p);
            $d->_pruneCacheDir($pc);
            local $Plugins::SpotOn::Unified::SoloistDaemon::liveCacheDir{$pc} = Scalar::Util::refaddr($p);
            my $cb = 0;
            $d->stop(onGone => sub { $cb++ });
            my $n = 0;
            while (!$cb && @Slim::Utils::Timers::TIMERS && $n++ < 20) { Slim::Utils::Timers::fire_due(1e12) }
            is($cb, 1, "a2_in_1 $how: onGone ran with the process still alive");
            ok($Plugins::SpotOn::Unified::SoloistDaemon::liveCacheDir{$pc}, "a2_in_1 $how: the live mark of that process stays");
            my $slices = grep { ref($_->[2]) eq 'CODE' && $_->[2] == \&Plugins::SpotOn::Unified::SoloistDaemon::_pruneSlice } @Slim::Utils::Timers::TIMERS;
            is($calls + $slices, 0, "a2_in_1 $how: nothing is pruned under the live process");
            @Slim::Utils::Timers::TIMERS = ();
        }
    }

    # ---- F: wiring in start(), source pins (98-07: start no longer prunes)
    {
        open(my $fh, '<', "$project_dir/Plugins/SpotOn/Unified/SoloistDaemon.pm") or die $!;
        my $src = do { local $/; <$fh> };
        close($fh);
        my ($body) = $src =~ /(\nsub start \{.*?)(?=\n(?:# [^\n]*\n)*sub \w)/s;
        ok(defined $body && $body !~ /_pruneSoloistCache\(/ && $body !~ /_pruneSlice\(/,
            'j58 prune: F1 start() never calls the prune (D-14 pt3)');
        my $ok = 0;
        if (defined $body && $body =~ /_cancelPruneSlice\(\s*\$cacheDir\s*\)/) {
            my $at = $-[0];
            $ok = index($body, '_spawnArgs(') > $at ? 1 : 0;
        }
        ok($ok, 'j58 prune: F3 start() cancels a pending slice of its cache dir before the spawn');
        ok(defined $body && $body =~ /_pruneCacheDir\(\s*\$cacheDir\s*\)/ && $body =~ /\$liveCacheDir\{\s*\$cacheDir\s*\}\s*=/,
            'j58 prune: F4 start() records the cache dir and marks it live after the spawn');

        my ($sbody) = $src =~ /(\nsub smokeTest \{.*?\n\}\n)/s;
        ok(defined $sbody && $sbody =~ /_spawnArgs\(/ && $sbody !~ /_pruneSoloistCache/,
            'j58 prune: F2 smokeTest spawns via _spawnArgs and never prunes');
    }
}

done_testing();
