#!/usr/bin/perl
use strict;
use warnings;
no warnings 'once';
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Path qw(make_path remove_tree);
use Cwd qw(abs_path);

# ============================================================
# 97.1-11 (D-20, D-21, GH #241): the one Soloist prefs write module
# (Plugins::SpotOn::Soloist::Prefs) and its call at every daemon start.
#
# PW-1..PW-11: the D-20 write contract clause by clause (allow-list, rest
# byte-identical, copy then rename, backup and restore, only while the daemon
# is stopped, never a value in the log) and the wiring in SoloistDaemon start.
#
# The real Soloist.pm (dataDirForClient, isPairedForClient), the real
# SoloistDaemon.pm and the real Prefs.pm are loaded with Slim stubs (the set of
# t/soloist/30 and t/soloist/96). Fixture prefs files hold dummy bytes only;
# the tests print file NAMES and byte counts, never contents.
#
# 261214-wm0 PE-1..PE-5: the pairing edge of deferred item 11 - a daemon
# spawned unpaired whose player is paired now restarts once, never mid-title.
# ============================================================

my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

my $stub_dir = tempdir(CLEANUP => 1);

sub write_stub {
    my ($pkg, $code) = @_;
    my @parts = split /::/, $pkg;
    my $file  = pop @parts;
    my $path  = $stub_dir . '/' . join('/', @parts);
    make_path($path) unless -d $path;
    open(my $fh, '>', "$path/$file.pm") or die "Cannot write stub $pkg: $!";
    print $fh $code;
    close($fh);
}

write_stub('Log::Log4perl::Logger', <<'END');
package Log::Log4perl::Logger;
sub new { bless {}, shift }
sub AUTOLOAD { }
sub can { 1 }
1;
END

write_stub('Log::Log4perl', <<'END');
package Log::Log4perl;
sub get_logger { return bless {}, 'Log::Log4perl::Logger' }
sub init { }
1;
END

write_stub('Slim::Utils::Log', <<'END');
package Slim::Utils::Log;
our (@INFO, @WARN, @ERROR);
sub import {
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::logger"} = \&logger;
}
sub logger   { return bless {}, 'Slim::Utils::Log' }
sub info     { shift; push @INFO,  join('', @_); }
sub warn     { shift; push @WARN,  join('', @_); }
sub error    { shift; push @ERROR, join('', @_); }
sub debug    { }
sub is_info  { 1 }
sub is_debug { 0 }
sub is_warn  { 1 }
sub AUTOLOAD { }
1;
END

write_stub('Slim::Utils::Prefs', <<'END');
package Slim::Utils::Prefs;
our (%STORE, @CHANGE);
sub import {
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::preferences"} = \&preferences;
}
sub preferences { my $ns = $_[0] eq 'Slim::Utils::Prefs' ? $_[1] : $_[0]; return bless { ns => $ns }, 'Slim::Utils::Prefs' }
sub get { my ($self, $key) = @_; return $STORE{ $self->{ns} }{$key}; }
sub set {
    my ($self, $key, $val) = @_;
    $STORE{ $self->{ns} }{$key} = $val;
    for my $c (@CHANGE) {
        next unless $c->[0] eq $self->{ns} && grep { $_ eq $key } @{ $c->[2] };
        $c->[1]->($key, $val);
    }
}
sub setChange { my ($self, $cb, @keys) = @_; push @CHANGE, [ $self->{ns}, $cb, [@keys] ]; }
sub init { }
sub client { return bless {}, 'Slim::Utils::Prefs::Client' }
package Slim::Utils::Prefs::Client;
sub get { return undef }
1;
END

write_stub('Slim::Utils::OSDetect', <<'END');
package Slim::Utils::OSDetect;
sub details { return { osArch => 'x86_64' } }
1;
END

write_stub('Slim::Networking::SimpleAsyncHTTP', <<'END');
package Slim::Networking::SimpleAsyncHTTP;
sub new { bless {}, shift }
1;
END

write_stub('JSON::XS::VersionOneAndTwo', <<'END');
package JSON::XS::VersionOneAndTwo;
use parent 'Exporter';
our @EXPORT = qw(from_json to_json);
use JSON::PP ();
sub from_json { JSON::PP::decode_json($_[0]) }
sub to_json   { JSON::PP::encode_json($_[0]) }
1;
END

write_stub('Plugins::SpotOn::Plugin', <<'END');
package Plugins::SpotOn::Plugin;
sub _pluginDataFor { return 'test-basedir' }
sub SPOTON_CACHE_VERSION { 1 }
sub _bitrateConfigForClient { 320 }
1;
END

write_stub('Slim::Utils::Strings', <<'END');
package Slim::Utils::Strings;
use parent 'Exporter';
our @EXPORT_OK = qw(cstring string);
sub cstring { return $_[1] }
sub string  { return $_[0] }
1;
END

write_stub('Slim::Utils::Accessor', <<'END');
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
        *{"${class}::${name}"} = sub {
            my $self = shift;
            if (@_) {
                $self->[$n] = shift;
                weaken($self->[$n]) if $type eq 'weak' && ref $self->[$n];
            }
            return $self->[$n];
        };
    }
}
1;
END

write_stub('Slim::Utils::Cache', <<'END');
package Slim::Utils::Cache;
sub new { bless {}, shift }
sub set { }
sub get { }
sub remove { }
1;
END

write_stub('Slim::Utils::Timers', <<'END');
package Slim::Utils::Timers;
sub setTimer { }
sub killTimers { }
1;
END

write_stub('Slim::Networking::Select', <<'END');
package Slim::Networking::Select;
sub addRead { }
sub removeRead { }
1;
END

write_stub('Plugins::SpotOn::Status', <<'END');
package Plugins::SpotOn::Status;
our (@RECORDED, @CLEARED);
sub recordError { shift; push @RECORDED, [@_] }
sub clearError { shift; push @CLEARED, [@_] }
sub hasError { 0 }
1;
END

write_stub('Slim::Player::Client', <<'END');
package Slim::Player::Client;
our %KNOWN;
sub getClient { my ($id) = @_; return $KNOWN{ lc($id // '') } ? bless({ id => $id }, 'FakeClient') : undef; }
package FakeClient;
sub id { $_[0]{id} }
sub volume { 40 }
sub name { 'Player' }
sub isSynced { 0 }
sub master { $_[0] }
# 97.1-14 WR-2: the play state DaemonManager::_lazyBusy reads (a stopped, powered player, no song)
sub isStopped { 1 }
sub power { 1 }
sub playingSong { undef }
sub streamingSong { undef }
1;
END

BEGIN {
    no warnings 'redefine';
    *main::TRANSCODING = sub () { 0 };
    *main::WEBUI       = sub () { 0 };
    *main::SCANNER     = sub () { 0 };
    *main::INFOLOG     = sub () { 1 };
    *main::DEBUGLOG    = sub () { 0 };
    *main::ISWINDOWS   = sub () { 0 };
    *main::ISMAC       = sub () { 0 };
    *main::PERFMON     = sub () { 0 };
}

unshift @INC, $stub_dir, $project_dir;

require Slim::Utils::Log;
require Slim::Utils::Prefs;
Slim::Utils::Prefs->import();
require Slim::Player::Client;
require Plugins::SpotOn::Soloist;
require Plugins::SpotOn::Unified::SoloistDaemon;

my $PP      = 'Plugins::SpotOn::Soloist::Prefs';
my $HAVE_PM = eval { require Plugins::SpotOn::Soloist::Prefs; 1 } ? 1 : 0;
my $LOADERR = $@;
diag("Prefs.pm did not load: " . ($LOADERR =~ /^(.*)$/m)[0]) unless $HAVE_PM;

umask(022);

my $KEY  = 'audio.normalize_v2';
my $MAC  = '02:00:00:00:97:11';
my $USER = 'dummyuser4711';

# the plain proc root of every cell but PW-11: an empty dir (no process at all)
my $EMPTY_PROC = tempdir(CLEANUP => 1);
{ no strict 'refs'; ${"${PP}::PROC_ROOT"} = $EMPTY_PROC if $HAVE_PM; }

my $BASE = "app.lang=en\nautologin.blob=SECRET-DUMMY\nautologin.username=$USER\naudio.sync_bitrate_enumeration=4\n";

sub slurp {
    my ($path) = @_;
    open(my $fh, '<:raw', $path) or return undef;
    local $/;
    my $b = <$fh>;
    close($fh);
    return defined $b ? $b : '';
}

sub put {
    my ($path, $bytes, $mode) = @_;
    (my $dir = $path) =~ s{/[^/]+\z}{};
    make_path($dir) unless -d $dir;
    open(my $fh, '>:raw', $path) or die "put: $!";
    print $fh $bytes;
    close($fh);
    chmod($mode // 0600, $path);
}

sub inode { return (stat($_[0]))[1] }

# fixture(%o): a cachedir with players/<mac>/data; o{users} (default [$USER]),
# o{no_users} (no settings/Users at all), o{no_prefs}, o{bytes} (default $BASE).
# Returns ($dataDir, $prefsPath of the first user dir).
sub fixture {
    my (%o) = @_;
    my $cache = tempdir(CLEANUP => 1);
    $Slim::Utils::Prefs::STORE{server}{cachedir} = $cache;
    my $data = Plugins::SpotOn::Soloist::dataDirForClient($MAC);
    make_path($data);
    my @users = @{ $o{users} || [$USER] };
    my $prefs = "$data/settings/Users/$users[0]/prefs";
    return ($data, $prefs) if $o{no_users};
    make_path("$data/settings/Users/$_") for @users;
    put($prefs, defined $o{bytes} ? $o{bytes} : $BASE) unless $o{no_prefs};
    return ($data, $prefs);
}

sub dir_of { (my $d = $_[0]) =~ s{/[^/]+\z}{}; return $d }
sub tmp_of    { return dir_of($_[0]) . '/prefs.spoton-new' }
sub backup_of { return dir_of($_[0]) . '/prefs.spoton-backup' }

sub apply_ { return $PP->apply(@_) }

sub clear_log { @Slim::Utils::Log::INFO = (); @Slim::Utils::Log::WARN = (); @Slim::Utils::Log::ERROR = (); }

# ------------------------------------------------------------
subtest '97.1-11 PW-1: append - the key absent, the old bytes stay an exact prefix' => sub {
    ok($HAVE_PM, 'Prefs.pm loads') or return;
    my ($data, $path) = fixture();
    my $res = apply_($data, { $KEY => 'false' }, $MAC);
    my $new = slurp($path);
    is($new, $BASE . "$KEY=false\n", 'new bytes are the old bytes plus the key line');
    is(index($new, $BASE), 0, 'the old bytes are an exact prefix');
    is($res->{key}, $KEY, 'result key');
    is($res->{changed}, 'yes', 'changed=yes');
    is($res->{reason}, 'written', 'reason=written');
    ok(Plugins::SpotOn::Soloist::isPairedForClient($MAC), 'the fixture is the dir isPairedForClient reads');
};

subtest '97.1-11 PW-2: replace in place - only the value, the CRLF of that line stays' => sub {
    ok($HAVE_PM, 'Prefs.pm loads') or return;
    my $old = "app.lang=en\r\nautologin.blob=SECRET-DUMMY\n$KEY=true\r\nui.zoom=1\n";
    my ($data, $path) = fixture(bytes => $old);
    my $res = apply_($data, { $KEY => 'false' }, $MAC);
    my $new = slurp($path);
    (my $want = $old) =~ s/\Q$KEY\E=true/$KEY=false/;
    is($new, $want, 'only the value changed, every other byte identical');
    is(scalar(() = $new =~ /\n/g), scalar(() = $old =~ /\n/g), 'line count unchanged');
    like($new, qr/\Q$KEY\E=false\r\n/, 'its CRLF stays');
    is($res->{reason}, 'written', 'reason=written');
};

subtest '97.1-11 PW-3: same - the wanted value already there, nothing is touched' => sub {
    ok($HAVE_PM, 'Prefs.pm loads') or return;
    my $old = "a=1\n$KEY=false\nb=2\n";
    my ($data, $path) = fixture(bytes => $old);
    utime(time() - 1000, time() - 1000, $path);
    my ($ino, $mt) = (stat($path))[1, 9];
    my $res = apply_($data, { $KEY => 'false' }, $MAC);
    is(slurp($path), $old, 'bytes unchanged');
    is(inode($path), $ino, 'inode unchanged');
    is((stat($path))[9], $mt, 'mtime unchanged');
    ok(!-e backup_of($path), 'no backup file');
    ok(!-e tmp_of($path), 'no temp file');
    is($res->{changed}, 'no', 'changed=no');
    is($res->{reason}, 'same', 'reason=same');
};

subtest '97.1-11 PW-4: not allowed - another key or another value is refused before the file is opened' => sub {
    ok($HAVE_PM, 'Prefs.pm loads') or return;
    my $al = $PP->ALLOWED_KEYS;
    is_deeply($al, { $KEY => [qw(true false)] }, 'ALLOWED_KEYS holds audio.normalize_v2 with true and false only');
    for my $case ([ 'audio.crossfade.time_v2', '0' ], [ $KEY, 'yes' ], [ 'connect.debug_level', '1' ]) {
        my ($data, $path) = fixture();
        my $ino = inode($path);
        my $opened = 0;
        no warnings 'redefine';
        my $orig = \&Plugins::SpotOn::Soloist::Prefs::_readBytes;
        local *Plugins::SpotOn::Soloist::Prefs::_readBytes = sub { $opened++; return $orig->(@_) };
        my $res = apply_($data, { $case->[0] => $case->[1] }, $MAC);
        is($res->{reason}, 'not_allowed', "$case->[0] -> reason=not_allowed");
        is($opened, 0, "$case->[0]: the file was never read");
        is(slurp($path), $BASE, "$case->[0]: bytes untouched");
        is(inode($path), $ino, "$case->[0]: inode untouched");
        ok(!-e backup_of($path), "$case->[0]: no backup");
    }
    my ($data, $path) = fixture();
    my $res = apply_($data, { $KEY => 'false', 'audio.gapless_v2' => 'false' }, $MAC);
    is($res->{reason}, 'not_allowed', 'one allowed key beside a refused one -> not_allowed, nothing written');
    is(slurp($path), $BASE, 'mixed set: bytes untouched');
};

subtest '97.1-11 PW-5: copy then rename - a new inode, no temp left; a failing rename keeps the old bytes' => sub {
    ok($HAVE_PM, 'Prefs.pm loads') or return;
    my ($data, $path) = fixture();
    my $ino = inode($path);
    my $res = apply_($data, { $KEY => 'true' }, $MAC);
    is($res->{reason}, 'written', 'reason=written');
    is(slurp($path), $BASE . "$KEY=true\n", 'new bytes');
    isnt(inode($path), $ino, 'the inode differs (renamed over, not written in place)');
    ok(!-e tmp_of($path), 'no prefs.spoton-new remains');

    ($data, $path) = fixture();
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Prefs::_rename = sub { return 0 };
        $res = apply_($data, { $KEY => 'true' }, $MAC);
    }
    is(slurp($path), $BASE, 'rename failed: the old bytes stay');
    ok(!-e tmp_of($path), 'rename failed: the temp file is gone');
    is($res->{reason}, 'write_failed_restored', 'reason=write_failed_restored');
    is($res->{changed}, 'no', 'changed=no');
};

subtest '97.1-11 PW-6: backup and restore - a bad read-back is restored from prefs.spoton-backup' => sub {
    ok($HAVE_PM, 'Prefs.pm loads') or return;
    my ($data, $path) = fixture();
    my $res;
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Prefs::_readBack = sub { return 'garbage' };
        $res = apply_($data, { $KEY => 'true' }, $MAC);
    }
    is(slurp($path), $BASE, 'the old bytes are back');
    is(slurp(backup_of($path)), $BASE, 'prefs.spoton-backup holds the old bytes');
    ok(!-e tmp_of($path), 'no temp file');
    is($res->{reason}, 'write_failed_restored', 'reason=write_failed_restored');

    ($data, $path) = fixture();
    clear_log();
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Prefs::_readBack    = sub { return 'garbage' };
        local *Plugins::SpotOn::Soloist::Prefs::_restoreFrom = sub { return 0 };
        $res = apply_($data, { $KEY => 'true' }, $MAC);
    }
    is($res->{reason}, 'restore_failed', 'restore failing too -> reason=restore_failed');
    ok((grep { /reason=restore_failed/ } @Slim::Utils::Log::WARN), 'restore_failed is a WARN');
    ok(!-e tmp_of($path), 'restore failed: no temp file');

    # the backup stays as the last good copy after a normal write
    ($data, $path) = fixture();
    $res = apply_($data, { $KEY => 'false' }, $MAC);
    is(slurp(backup_of($path)), $BASE, 'after a normal write the backup holds the bytes before it');
};

subtest '97.1-11 PW-7: file states - unpaired, no prefs, the key twice, no final newline' => sub {
    ok($HAVE_PM, 'Prefs.pm loads') or return;
    my ($data, $path) = fixture(no_users => 1);
    my $res = apply_($data, { $KEY => 'false' }, $MAC);
    is($res->{reason}, 'no_user_dir', 'no settings/Users -> no_user_dir');
    ok(!-e "$data/settings", 'no_user_dir: nothing created');

    ($data, $path) = fixture(no_prefs => 1);
    $res = apply_($data, { $KEY => 'false' }, $MAC);
    is($res->{reason}, 'no_prefs', 'a user dir without prefs -> no_prefs');
    ok(!-e $path, 'no_prefs: no file created');

    my $dup = "a=1\n$KEY=true\nb=2\n$KEY=true\n";
    ($data, $path) = fixture(bytes => $dup);
    $res = apply_($data, { $KEY => 'false' }, $MAC);
    is($res->{reason}, 'duplicate_key', 'the key twice -> duplicate_key');
    is(slurp($path), $dup, 'duplicate_key: untouched');
    ok(!-e backup_of($path), 'duplicate_key: no backup');

    my $nonl = "a=1\nb=2";
    ($data, $path) = fixture(bytes => $nonl);
    $res = apply_($data, { $KEY => 'false' }, $MAC);
    is(slurp($path), "$nonl\n$KEY=false\n", 'no final newline: "\n" then the key line');
    is(index(slurp($path), $nonl), 0, 'no final newline: the old bytes still a prefix');
    is($res->{reason}, 'written', 'no final newline: written');
};

subtest '97.1-11 PW-8: log - key and changed only, never a value, a secret, the user dir or the path' => sub {
    ok($HAVE_PM, 'Prefs.pm loads') or return;
    clear_log();
    my ($data, $path) = fixture();
    apply_($data, { $KEY => 'false' }, $MAC);                      # written
    apply_($data, { $KEY => 'false' }, $MAC);                      # same
    apply_($data, { $KEY => 'yes' }, $MAC);                        # not_allowed
    ($data, $path) = fixture(bytes => "a=1\n$KEY=true\n");
    apply_($data, { $KEY => 'false' }, $MAC);                      # replace
    ($data, $path) = fixture(no_prefs => 1);
    apply_($data, { $KEY => 'true' }, $MAC);                       # no_prefs
    ($data, $path) = fixture();
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Prefs::_readBack = sub { return 'garbage' };
        apply_($data, { $KEY => 'true' }, $MAC);                   # write_failed_restored
    }
    my @lines = (@Slim::Utils::Log::INFO, @Slim::Utils::Log::WARN, @Slim::Utils::Log::ERROR);
    cmp_ok(scalar(@lines), '>=', 6, 'one line per apply (' . scalar(@lines) . ' lines)');
    is(scalar(grep { !/key=audio\.normalize_v2 changed=(yes|no) reason=[a-z_]+/ } @lines), 0, 'every line holds key= and changed= with a reason');
    for my $bad ('normalize_v2=', 'SECRET-DUMMY', $USER, 'settings/Users', '=true', '=false') {
        is(scalar(grep { index($_, $bad) >= 0 } @lines), 0, "no line holds '$bad'");
    }
    ok((grep { /changed=yes reason=written \(\Q$MAC\E\)/ } @Slim::Utils::Log::INFO), 'the written line is INFO and names the player');
};

subtest '97.1-11 PW-9: start wiring - clear port files, then prefs, then spawn args; a dying apply never blocks the start' => sub {
    open(my $fh, '<', "$project_dir/Plugins/SpotOn/Unified/SoloistDaemon.pm") or die $!;
    my @src = <$fh>;
    close($fh);
    my ($in, $a, $b, $c) = (0);
    for my $i (0 .. $#src) {
        $in = 1 if $src[$i] =~ /^sub start \{/;
        next unless $in;
        $a = $i if $src[$i] =~ /_clearStalePortFiles\(\$dataDir\)/;
        $b = $i if $src[$i] =~ /_applySoloistPrefs\(/;
        $c = $i if $src[$i] =~ /_spawnArgs\(/;
        last if $src[$i] =~ /^\}/;
    }
    ok(defined $a && defined $b && defined $c && $a < $b && $b < $c, 'in sub start: _clearStalePortFiles, then _applySoloistPrefs, then _spawnArgs');

    ok($HAVE_PM, 'Prefs.pm loads') or return;
    my $D = 'Plugins::SpotOn::Unified::SoloistDaemon';
    ok($D->can('_applySoloistPrefs'), 'SoloistDaemon has _applySoloistPrefs') or return;
    ok($D->can('_prefsSpawn'), 'SoloistDaemon has the _prefsSpawn accessor') or return;

    my $client = bless({ id => $MAC }, 'FakeClient');
    my $daemon = bless [], $D;
    $daemon->mac($MAC);

    # end to end: the SpotOn setting -> the bytes of the file
    my ($data, $path) = fixture();
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 1;
    $daemon->_applySoloistPrefs($client, $data);
    is(slurp($path), $BASE . "$KEY=true\n", "normalization=1 -> $KEY=true in the file");
    is_deeply($daemon->_prefsSpawn, { $KEY => 'true' }, 'the spawn-time wanted set is recorded');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
    $daemon->_applySoloistPrefs($client, $data);
    is(slurp($path), $BASE . "$KEY=false\n", "normalization=0 -> $KEY=false, replaced in place");
    is_deeply($daemon->_prefsSpawn, { $KEY => 'false' }, 'the spawn-time wanted set follows');

    clear_log();
    my $ret = eval {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Prefs::apply = sub { die "boom\n" };
        $daemon->_applySoloistPrefs($client, $data);
        1;
    };
    ok($ret, 'a dying apply does not die out of _applySoloistPrefs (the start goes on)');
    ok((grep { /prefs/i } @Slim::Utils::Log::WARN), 'a dying apply logs a WARN');
};

subtest '97.1-11 PW-10: mode - the written file and its backup keep the old permission bits' => sub {
    ok($HAVE_PM, 'Prefs.pm loads') or return;
    my ($data, $path) = fixture();
    is((stat($path))[2] & 07777, 0600, 'fixture mode 0600');
    my $res = apply_($data, { $KEY => 'false' }, $MAC);
    is($res->{reason}, 'written', 'written');
    is(sprintf('%04o', (stat($path))[2] & 07777), '0600', 'the written prefs file is 0600');
    is(sprintf('%04o', (stat(backup_of($path)))[2] & 07777), '0600', 'the backup is 0600');
};

# 97.1-14 WR-5 (Fable review): a second entry under settings/Users (a second account that logged in over ZeroConf
# on this daemon) no longer switches the write off for good: every user dir's prefs file is treated on its own under
# the same contract, one log line per file (key, changed, reason and file=<i>/<n>, never the dir name).
subtest '97.1-14 WR-5 PW-13: several user dirs - each prefs file on its own, one line per file, never the dir name' => sub {
    ok($HAVE_PM, 'Prefs.pm loads') or return;
    my $other = 'dummyother0815';
    my ($data, $path) = fixture(users => [ $USER, $other ]);
    my $p2 = "$data/settings/Users/$other/prefs";
    my $b2 = "app.lang=de\nautologin.blob=SECRET-OTHER\n$KEY=true\n";
    put($p2, $b2);
    clear_log();
    my $res = apply_($data, { $KEY => 'false' }, $MAC);
    is($res->{reason}, 'written', 'two user dirs -> written');
    is($res->{changed}, 'yes', 'changed=yes');
    is(slurp($path), $BASE . "$KEY=false\n", 'the first dir: key appended, the rest byte-identical');
    is(slurp($p2), "app.lang=de\nautologin.blob=SECRET-OTHER\n$KEY=false\n", 'the second dir: value replaced, the rest byte-identical');
    is(slurp(backup_of($p2)), $b2, 'the second dir has its own backup of its old bytes');
    my @lines = grep { /Soloist prefs:/ } (@Slim::Utils::Log::INFO, @Slim::Utils::Log::WARN);
    is(scalar(@lines), 2, 'one log line per file');
    is(scalar(grep { m{ file=[12]/2 } } @lines), 2, 'each line names its file by number');
    is(scalar(grep { index($_, $USER) >= 0 || index($_, $other) >= 0 || /\b(true|false)\b/ } @lines), 0,
        'no dir name and no value in the lines');

    # a second dir without a prefs file: the first is written, the second answers no_prefs
    ($data, $path) = fixture(users => [ $USER, $other ]);
    $res = apply_($data, { $KEY => 'false' }, $MAC);
    is($res->{reason}, 'written', 'one dir without prefs -> written overall');
    is(slurp($path), $BASE . "$KEY=false\n", 'the dir with prefs is written');
    ok(!-e "$data/settings/Users/$other/prefs", 'nothing created in the dir without prefs');
};

# 97.1-14 WR-7 (Fable review): the write failures that happen in practice - the backup write, a temp write that
# fails half-way (disk full), the symlink refusal and a backup that does not hold the old bytes.
subtest '97.1-14 WR-7 PW-14: failures - backup write, half-written temp, symlink, a backup that differs' => sub {
    ok($HAVE_PM, 'Prefs.pm loads') or return;
    my $orig = \&Plugins::SpotOn::Soloist::Prefs::_writeFile;
    my ($data, $path) = fixture();
    my $ino = inode($path);
    my $res;
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Prefs::_writeFile = sub { return $_[0] =~ m{/prefs\.spoton-backup\z} ? 0 : $orig->(@_) };
        $res = apply_($data, { $KEY => 'true' }, $MAC);
    }
    is($res->{reason}, 'backup_failed', '(1) the backup write fails -> backup_failed');
    is(slurp($path), $BASE, '(1) the old bytes stay');
    is(inode($path), $ino, '(1) prefs is not replaced');
    ok(!-e tmp_of($path), '(1) no temp file');

    ($data, $path) = fixture();
    $ino = inode($path);
    {
        no warnings 'redefine';
        # disk full: half of the bytes reach the temp file, then the write fails
        local *Plugins::SpotOn::Soloist::Prefs::_writeFile = sub {
            my ($p, $b, $m) = @_;
            return $orig->(@_) unless $p =~ m{/prefs\.spoton-new\z};
            $orig->($p, substr($b, 0, int(length($b) / 2)), $m);
            return 0;
        };
        $res = apply_($data, { $KEY => 'true' }, $MAC);
    }
    is($res->{reason}, 'write_failed_restored', '(2) a half-written temp -> write_failed_restored');
    is(slurp($path), $BASE, '(2) the old bytes stay');
    is(inode($path), $ino, '(2) the half-written temp is never renamed over prefs');
    ok(!-e tmp_of($path), '(2) the temp file is removed');

    ($data, $path) = fixture();
    my $target = dir_of($path) . '/real-prefs';
    rename($path, $target) or die "rename: $!";
    symlink($target, $path) or die "symlink: $!";
    $res = apply_($data, { $KEY => 'true' }, $MAC);
    is($res->{reason}, 'no_prefs', '(3) prefs a symlink -> no_prefs');
    ok(-l $path, '(3) the link stays a link');
    is(slurp($target), $BASE, '(3) the link target is untouched');
    ok(!-e backup_of($path), '(3) no backup');

    ($data, $path) = fixture();
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Prefs::_writeFile = sub {
            my ($p, $b, $m) = @_;
            return $orig->($p, "CORRUPT\n", $m) if $p =~ m{/prefs\.spoton-backup\z};
            return $orig->(@_);
        };
        local *Plugins::SpotOn::Soloist::Prefs::_readBack = sub { return 'garbage' };
        $res = apply_($data, { $KEY => 'true' }, $MAC);
    }
    is($res->{reason}, 'restore_failed', '(4) a backup that does not hold the old bytes is never restored -> restore_failed');
    isnt(slurp($path), "CORRUPT\n", '(4) prefs never receives the differing backup bytes');
};

# 97.1-14 IN-1 (Fable review): the restore never writes the login file in place (copy then rename, as the write),
# and after restore_failed the next start neither writes nor overwrites the backup (the last good copy) until the
# file equals the backup again.
subtest '97.1-14 IN-1 PW-15: restore by rename; after restore_failed the dir is held until prefs equals the backup' => sub {
    ok($HAVE_PM, 'Prefs.pm loads') or return;
    my ($data, $path) = fixture();
    my @ren;
    my $res;
    {
        no warnings 'redefine';
        my $ren = \&Plugins::SpotOn::Soloist::Prefs::_rename;
        local *Plugins::SpotOn::Soloist::Prefs::_rename   = sub { my ($f, $t) = @_; (my $a = $f) =~ s{.*/}{}; (my $b = $t) =~ s{.*/}{}; push @ren, "$a>$b"; return $ren->(@_) };
        local *Plugins::SpotOn::Soloist::Prefs::_readBack = sub { return 'garbage' };
        $res = apply_($data, { $KEY => 'true' }, $MAC);
    }
    is($res->{reason}, 'write_failed_restored', '(a) a bad read-back is restored');
    is(slurp($path), $BASE, '(a) the old bytes are back');
    is(join(',', @ren), 'prefs.spoton-new>prefs,prefs.spoton-new>prefs', '(a) the restore renames a copy over prefs too (never in place)');
    ok(!-e tmp_of($path), '(a) no temp file');

    ($data, $path) = fixture();
    my $marker = dir_of($path) . '/prefs.spoton-failed';
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Prefs::_readBack    = sub { return 'garbage' };
        local *Plugins::SpotOn::Soloist::Prefs::_restoreFrom = sub { return 0 };
        $res = apply_($data, { $KEY => 'true' }, $MAC);
    }
    is($res->{reason}, 'restore_failed', '(b) restore_failed');
    ok(-e $marker, '(b) a marker stands beside the backup');
    my $held = slurp($path);
    {
        # 97.1-14 IN-8: the next apply retries the restore; here it still fails
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Prefs::_restoreFrom = sub { return 0 };
        $res = apply_($data, { $KEY => 'false' }, $MAC);
    }
    is($res->{reason}, 'restore_pending', '(b) the next apply refuses while prefs differs from the backup and the restore still fails');
    is(slurp(backup_of($path)), $BASE, '(b) the backup (the last good copy) is not overwritten');
    is(slurp($path), $held, '(b) prefs is not touched');
    put($path, $BASE);
    $res = apply_($data, { $KEY => 'false' }, $MAC);
    is($res->{reason}, 'written', '(b) prefs equal to the backup again: the marker goes and the write runs');
    ok(!-e $marker, '(b) the marker is gone');
};

# 97.1-14 IN-5 (Fable review): a refused or failed write is recorded as applied (no retry loop), so the player keeps
# the old value silently; the status page's error ring now shows it (key and reason only) until a later apply succeeds.
subtest '97.1-14 IN-5 PW-16: status ring - a WARN reason is recorded for the player, a later success clears it' => sub {
    ok($HAVE_PM, 'Prefs.pm loads') or return;
    @Plugins::SpotOn::Status::RECORDED = ();
    @Plugins::SpotOn::Status::CLEARED  = ();
    my $orig = \&Plugins::SpotOn::Soloist::Prefs::_writeFile;
    my ($data, $path) = fixture();
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Prefs::_writeFile = sub { return $_[0] =~ m{/prefs\.spoton-backup\z} ? 0 : $orig->(@_) };
        apply_($data, { $KEY => 'true' }, $MAC);
    }
    my @rec = @Plugins::SpotOn::Status::RECORDED;
    is(scalar(@rec), 1, 'one ring entry for backup_failed');
    my ($level, $module, $msg, $key) = @{ $rec[0] || [] };
    is("$level/$module/$key", "error/soloist-prefs/soloist-prefs:$MAC", 'level error, module soloist-prefs, keyed by the player');
    like($msg // '', qr/reason=backup_failed/, 'the entry names the reason');
    like($msg // '', qr/key=audio\.normalize_v2/, 'and the key');
    ok(defined $msg && $msg !~ /\b(true|false)\b/ && index($msg, $USER) < 0 && index($msg, $data) < 0, 'never a value, the user dir or a path');
    apply_($data, { $KEY => 'true' }, $MAC);
    ok((grep { $_->[0] eq 'soloist-prefs' && $_->[1] eq "soloist-prefs:$MAC" } @Plugins::SpotOn::Status::CLEARED),
        'a later written clears the entry');
    is(scalar(@Plugins::SpotOn::Status::RECORDED), 1, 'and records nothing new');
};

# 97.1-14 IN-8 (Fable delta review 1): after restore_failed the next start retries the restore while prefs still
# holds the bytes the failure left (the marker carries their MD5); bytes changed since (Soloist wrote the file
# itself, the only other writer) are newer than the backup, so the marker goes and the write runs on them. The
# ring entry names a way out that works for its reason.
subtest '97.1-14 IN-8 PW-17: restore retried at the next start, a file Soloist rewrote is trusted, the ring text names a working way out' => sub {
    ok($HAVE_PM, 'Prefs.pm loads') or return;
    my $fail = sub {
        my ($data) = @_;
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Prefs::_readBack    = sub { return 'garbage' };
        local *Plugins::SpotOn::Soloist::Prefs::_restoreFrom = sub { return 0 };
        return apply_($data, { $KEY => 'true' }, $MAC);
    };
    # (a) prefs still as the failure left it: the retry restores, then the write runs
    my ($data, $path) = fixture();
    my $marker = dir_of($path) . '/prefs.spoton-failed';
    is($fail->($data)->{reason}, 'restore_failed', '(a) restore_failed first');
    my $res = apply_($data, { $KEY => 'false' }, $MAC);
    is($res->{reason}, 'written', '(a) the next start restores from the backup and writes');
    is(slurp($path), $BASE . "$KEY=false\n", '(a) on the backup bytes');
    ok(!-e $marker, '(a) the marker is gone');
    # (b) Soloist rewrote prefs after the failure: its bytes are newer, no restore over them
    ($data, $path) = fixture();
    $fail->($data);
    my $newer = "app.lang=de\nautologin.blob=SECRET-DUMMY-2\nautologin.username=$USER\n";
    put($path, $newer);
    $res = apply_($data, { $KEY => 'false' }, $MAC);
    is($res->{reason}, 'written', '(b) prefs changed since the failure: the write runs');
    is(slurp($path), $newer . "$KEY=false\n", '(b) on the newer bytes, the backup is not restored over them');
    is(slurp(backup_of($path)), $newer, '(b) the newer bytes are the backup now');
    ok(!-e $marker, '(b) the marker is gone');
    # (c) the ring text by reason
    @Plugins::SpotOn::Status::RECORDED = ();
    ($data, $path) = fixture();
    $fail->($data);
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Prefs::_restoreFrom = sub { return 0 };
        apply_($data, { $KEY => 'false' }, $MAC);
    }
    my ($pend) = map { $_->[2] } grep { ($_->[2] // '') =~ /reason=restore_pending/ } @Plugins::SpotOn::Status::RECORDED;
    like($pend // '', qr/unpair/i, '(c) restore_pending: the entry names unpairing and pairing again');
    unlike($pend // '', qr/until its daemon restarts/, '(c) restore_pending: no restart remedy');
    {
        no strict 'refs';
        local ${"${PP}::PROC_ROOT"} = '/nonexistent-97-1-14';
        ($data, $path) = fixture();
        @Plugins::SpotOn::Status::RECORDED = ();
        apply_($data, { $KEY => 'true' }, $MAC);
    }
    my ($np) = map { $_->[2] } grep { ($_->[2] // '') =~ /reason=no_proc/ } @Plugins::SpotOn::Status::RECORDED;
    like($np // '', qr{/proc}, '(c) no_proc: the entry names the process list');
    unlike($np // '', qr/until its daemon restarts/, '(c) no_proc: no restart remedy');
};

# 97.1-14 WR-9 (Fable delta review 2): the retried restore keeps the comparison of the first attempt. The marker
# carries the MD5 of the old bytes too; a backup that does not hold them is never written over prefs, also at a later
# start. A marker without the MD5 of the left bytes restores only into an unreadable or empty prefs, never over one
# Soloist may have rewritten.
subtest '97.1-14 WR-9 PW-18: the retried restore never writes a backup that differs from the old bytes, nor over an unknown prefs' => sub {
    ok($HAVE_PM, 'Prefs.pm loads') or return;
    my $orig = \&Plugins::SpotOn::Soloist::Prefs::_writeFile;
    # (a) PW-14 (4) then a second start: prefs untouched, restore_pending
    my ($data, $path) = fixture();
    my $res;
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Prefs::_writeFile = sub {
            my ($p, $b, $m) = @_;
            return $orig->($p, "CORRUPT\n", $m) if $p =~ m{/prefs\.spoton-backup\z};
            return $orig->(@_);
        };
        local *Plugins::SpotOn::Soloist::Prefs::_readBack = sub { return 'garbage' };
        $res = apply_($data, { $KEY => 'true' }, $MAC);
    }
    is($res->{reason}, 'restore_failed', '(a) restore_failed with a backup that differs');
    my $left = slurp($path);
    $res = apply_($data, { $KEY => 'false' }, $MAC);
    is($res->{reason}, 'restore_pending', '(a) the next start holds: the backup does not hold the old bytes');
    is(slurp($path), $left, '(a) prefs untouched (the login stays)');
    is(slurp(backup_of($path)), "CORRUPT\n", '(a) the backup is not overwritten either');
    # (b) a marker without the MD5 of the left bytes and a prefs that may be Soloist's own: no restore
    ($data, $path) = fixture();
    my $dir = dir_of($path);
    put("$dir/prefs.spoton-backup", $BASE);
    my $newer = "app.lang=de\nautologin.blob=SECRET-DUMMY-2\nautologin.username=$USER\n";
    put($path, $newer);
    put("$dir/prefs.spoton-failed", '');
    $res = apply_($data, { $KEY => 'false' }, $MAC);
    is($res->{reason}, 'restore_pending', '(b) an empty marker over a readable prefs: hold');
    is(slurp($path), $newer, '(b) prefs untouched');
    # (c) the same marker over an empty prefs: the restore runs, then the write
    put($path, '');
    $res = apply_($data, { $KEY => 'false' }, $MAC);
    is($res->{reason}, 'restore_pending', '(c) an empty marker without the MD5 of the old bytes: hold even over an empty prefs');
    # (d) a marker with the MD5 of the old bytes but none of the left bytes (prefs was unreadable at the failure):
    # over an empty prefs the backup that matches is restored and the write runs; over a readable prefs it holds
    require Digest::MD5;
    put("$dir/prefs.spoton-failed", "left=\nold=" . Digest::MD5::md5_hex($BASE) . "\n");
    put($path, $newer);
    $res = apply_($data, { $KEY => 'false' }, $MAC);
    is($res->{reason}, 'restore_pending', '(d) no left MD5, a readable prefs: hold');
    is(slurp($path), $newer, '(d) prefs untouched');
    put($path, '');
    $res = apply_($data, { $KEY => 'false' }, $MAC);
    is($res->{reason}, 'written', '(d) no left MD5, an empty prefs, the backup holds the old bytes: restore, then write');
    is(slurp($path), $BASE . "$KEY=false\n", '(d) on the backup bytes');
};

# 97.1-14 WR-4 (Fable review): durable, not only atomic - the backup and the temp file are synced to disk before
# the rename (a power cut inside the writeback delay must not leave the new name without data), the directory after
# it; a failing sync counts as a failed write.
subtest '97.1-14 WR-4 PW-12: sync - backup and temp synced before the rename, the dir after it; a failing sync fails the write' => sub {
    ok($HAVE_PM, 'Prefs.pm loads') or return;
    my ($data, $path) = fixture();
    my @calls;
    my $res;
    {
        no warnings 'redefine';
        my $ren = \&Plugins::SpotOn::Soloist::Prefs::_rename;
        local *Plugins::SpotOn::Soloist::Prefs::_sync    = sub { my (undef, $p) = @_; (my $b = $p) =~ s{.*/}{}; push @calls, "sync:$b"; return 1 };
        local *Plugins::SpotOn::Soloist::Prefs::_syncDir = sub { push @calls, 'syncdir'; return 1 };
        local *Plugins::SpotOn::Soloist::Prefs::_rename  = sub { push @calls, 'rename'; return $ren->(@_) };
        $res = apply_($data, { $KEY => 'true' }, $MAC);
    }
    is($res->{reason}, 'written', 'written');
    is(join(',', @calls), 'sync:prefs.spoton-backup,sync:prefs.spoton-new,rename,syncdir',
        'order: backup synced, temp synced, rename, dir synced');

    for my $case (['prefs.spoton-backup', 'backup_failed'], ['prefs.spoton-new', 'write_failed_restored']) {
        my ($name, $want) = @$case;
        ($data, $path) = fixture();
        {
            no warnings 'redefine';
            local *Plugins::SpotOn::Soloist::Prefs::_sync = sub { my (undef, $p) = @_; return $p =~ m{/\Q$name\E\z} ? 0 : 1 };
            $res = apply_($data, { $KEY => 'true' }, $MAC);
        }
        is($res->{reason}, $want, "a failing sync of $name -> $want");
        is(slurp($path), $BASE, "a failing sync of $name: the old bytes stay");
        ok(!-e tmp_of($path), "a failing sync of $name: no temp file left");
    }
};

subtest '97.1-11 PW-11: daemon alive - a Soloist process for this data dir blocks the write' => sub {
    ok($HAVE_PM, 'Prefs.pm loads') or return;
    no strict 'refs';
    my $proc = tempdir(CLEANUP => 1);
    local ${"${PP}::PROC_ROOT"} = $proc;

    my ($data, $path) = fixture();
    my $ino = inode($path);
    put("$proc/1/cmdline", "/sbin/init\0", 0644);
    put("$proc/4711/cmdline", "soloist\0-n\0Player\0-D\0$data\0-C\0/x/cache\0", 0644);
    put("$proc/self/cmdline", "perl\0", 0644);
    clear_log();
    my $res = apply_($data, { $KEY => 'false' }, $MAC);
    is($res->{reason}, 'daemon_alive', 'reason=daemon_alive');
    ok((grep { /reason=daemon_alive/ } @Slim::Utils::Log::WARN), 'daemon_alive is a WARN');
    is(slurp($path), $BASE, 'bytes untouched');
    is(inode($path), $ino, 'inode untouched');
    ok(!-e backup_of($path), 'no backup');

    my $D = 'Plugins::SpotOn::Unified::SoloistDaemon';
    if ($D->can('_applySoloistPrefs') && $D->can('_prefsSpawn')) {
        my $daemon = bless [], $D;
        $daemon->mac($MAC);
        $daemon->_prefsSpawn({ $KEY => 'true' });
        $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
        $daemon->_applySoloistPrefs(bless({ id => $MAC }, 'FakeClient'), $data);
        is_deeply($daemon->_prefsSpawn, { $KEY => 'true' }, 'after daemon_alive _prefsSpawn stays as it was (the change stays pending)');
    }
    else {
        fail('SoloistDaemon has _applySoloistPrefs and _prefsSpawn');
    }

    put("$proc/4711/cmdline", "soloist\0-n\0Player\0-D\0$data-other\0-C\0/x/cache\0", 0644);
    $res = apply_($data, { $KEY => 'false' }, $MAC);
    is($res->{reason}, 'written', 'a Soloist process for another data dir does not block');

    ${"${PP}::PROC_ROOT"} = "$proc/missing";
    ($data, $path) = fixture();
    $res = apply_($data, { $KEY => 'false' }, $MAC);
    is($res->{reason}, 'no_proc', 'a missing proc root -> no_proc');
    is(slurp($path), $BASE, 'no_proc: nothing written');
};

# ============================================================
# Task 3 (start rule of NORMALISE_DECISION_97_1: follow_setting): the setChange
# hook from the Soloist role's bootstrap, the pending key and the deferred
# restart through the real DaemonManager (92-03 rule, never mid-title).
# Seams not under test are replaced; startHelper, _pendingChanges,
# pendingRestartReasons and stopHelper are the real ones.
# ============================================================
my $DM = 'Plugins::SpotOn::Unified::DaemonManager';
my $SD = 'Plugins::SpotOn::Unified::SoloistDaemon';
my $HAVE_DM = eval { require Plugins::SpotOn::Unified::DaemonManager; 1 } ? 1 : 0;
diag("DaemonManager did not load: " . ($@ =~ /^(.*)$/m)[0]) unless $HAVE_DM;
my $HAVE_SR = eval { require Plugins::SpotOn::Backend::Soloist; 1 } ? 1 : 0;
diag("Backend::Soloist did not load: " . ($@ =~ /^(.*)$/m)[0]) unless $HAVE_SR;

our ($STREAM, $LIVE, $SCHEDULED, @STOPPED) = (0, 1, 0);
my $PROC_PID = 5000;
{
    package Test::FakeProc97;
    sub new   { my ($c) = @_; return bless { alive => 1, pid => ++$PROC_PID }, $c }
    sub alive { $_[0]{alive} }
    sub pid   { $_[0]{pid} }
    sub die   { $_[0]{alive} = 0 }
}
if ($HAVE_DM) {
    no warnings 'redefine';
    *Plugins::SpotOn::Unified::DaemonManager::backendName           = sub { 'soloist' };
    *Plugins::SpotOn::Unified::DaemonManager::backendPrereqState    = sub { 'soloist_ready' };
    *Plugins::SpotOn::Unified::DaemonManager::_daemonClass          = sub { $SD };
    *Plugins::SpotOn::Unified::DaemonManager::_predecessorTerminating = sub { 0 };
    *Plugins::SpotOn::Unified::DaemonManager::_noteGenerationStart  = sub { };
    *Plugins::SpotOn::Unified::DaemonManager::_handOffPendingTrackRequest = sub { };
    *Plugins::SpotOn::Unified::DaemonManager::_ensureStreamAlivePoll = sub { };
    *Plugins::SpotOn::Unified::DaemonManager::_lazySkipStart        = sub { 0 };
    *Plugins::SpotOn::Unified::DaemonManager::_lazyApplies          = sub { 0 };
    *Plugins::SpotOn::Unified::DaemonManager::_lazyIdleLmsStop      = sub { };
    *Plugins::SpotOn::Unified::DaemonManager::_isStreamActive       = sub { $STREAM };
    *Plugins::SpotOn::Unified::DaemonManager::_isLivePlayback       = sub { $LIVE };
    *Plugins::SpotOn::Unified::DaemonManager::deviceNameForClient   = sub { 'Player' };
    *Plugins::SpotOn::Unified::DaemonManager::_isConnectEnabled     = sub { 1 };
    *Plugins::SpotOn::Unified::DaemonManager::resolvePassthroughForClient = sub { 0 };
    *Plugins::SpotOn::Unified::DaemonManager::scheduleInit          = sub { $SCHEDULED++ };
    my $origStop = \&Plugins::SpotOn::Unified::DaemonManager::stopHelper;
    *Plugins::SpotOn::Unified::DaemonManager::stopHelper = sub { push @STOPPED, $_[1]; goto &$origStop };
    # the daemon process: start runs the real prefs write of start (the step under test), no spawn
    *Plugins::SpotOn::Unified::SoloistDaemon::start = sub {
        my $self = shift;
        $self->name('Player');
        my $client = Slim::Player::Client::getClient($self->mac);
        $self->_applySoloistPrefs($client, Plugins::SpotOn::Soloist::dataDirForClient($self->mac)) if $self->can('_applySoloistPrefs');
        $self->_proc(Test::FakeProc97->new);
        return 1;
    };
    *Plugins::SpotOn::Unified::SoloistDaemon::stop = sub { my $self = shift; $self->_proc->die if $self->_proc; return 1 };
}
if ($HAVE_SR) {
    no warnings 'redefine';
    *Plugins::SpotOn::Soloist::init         = sub { };
    *Plugins::SpotOn::Soloist::ensureBinary = sub { };
}
$Slim::Player::Client::KNOWN{ lc $MAC } = 1;

sub norm_hooks { return grep { $_->[0] eq 'plugin.spoton' && grep { $_ eq 'normalization' } @{ $_->[2] } } @Slim::Utils::Prefs::CHANGE }

subtest '97.1-11 PS-2: hook - registered by the Soloist role bootstrap once, a change schedules the daemon init' => sub {
    ok($HAVE_SR && $HAVE_PM && $HAVE_DM, 'Backend::Soloist, Prefs.pm and DaemonManager load') or return;
    my $src = do { local $/; open(my $fh, '<', "$project_dir/Plugins/SpotOn/Backend/Soloist.pm") or die; <$fh> };
    my ($boot) = $src =~ /(\nsub bootstrap \{.*?\n\}\n)/s;
    like($boot // '', qr/\n[^#\n]*Soloist::Prefs->registerHook\(/, 'sub bootstrap calls Soloist::Prefs->registerHook');
    is(scalar(norm_hooks()), 0, 'no hook on normalization before the bootstrap');
    Plugins::SpotOn::Backend::Soloist::bootstrap();
    is(scalar(norm_hooks()), 1, 'bootstrap registers one setChange callback on normalization');
    Plugins::SpotOn::Backend::Soloist::bootstrap();
    is(scalar(norm_hooks()), 1, 'a second bootstrap (backend switch) adds no second callback');
    $SCHEDULED = 0;
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalizationTouched} = undef;
    Slim::Utils::Prefs::preferences('plugin.spoton')->set('normalization', 1);
    is($SCHEDULED, 1, 'a change of normalization calls scheduleInit once');
    ok(!defined $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalizationTouched}, 'follow_setting: no touched flag pref is set');
    Slim::Utils::Prefs::preferences('plugin.spoton')->set('normalization', 0);
    is($SCHEDULED, 2, 'the change back schedules again');
};

subtest '97.1-11 PS-1: mapping (follow_setting) - 0 -> false, 1 -> true, from the first start' => sub {
    ok($HAVE_PM, 'Prefs.pm loads') or return;
    my $client = bless({ id => $MAC }, 'FakeClient');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
    is_deeply($PP->wantedFor($client), { $KEY => 'false' }, 'normalization 0 -> false');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 1;
    is_deeply($PP->wantedFor($client), { $KEY => 'true' }, 'normalization 1 -> true');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = undef;
    is_deeply($PP->wantedFor($client), { $KEY => 'false' }, 'normalization unset (never touched) -> false');
    # the first start after the update, the setting never touched: the key is written
    my ($data, $path) = fixture();
    my $daemon = bless [], $SD;
    $daemon->mac($MAC);
    $daemon->_applySoloistPrefs($client, $data) if $daemon->can('_applySoloistPrefs');
    is(slurp($path), $BASE . "$KEY=false\n", 'first start, untouched setting: false is written');
};

subtest '97.1-11 PS-3: pending - a Soloist helper spawned with false and the setting now 1 reports normalisation' => sub {
    ok($HAVE_DM && $HAVE_PM, 'DaemonManager and Prefs.pm load') or return;
    ok($SD->can('pendingSpawnChanges'), 'SoloistDaemon has pendingSpawnChanges') or return;
    my ($data, $path) = fixture();
    my $client = bless({ id => $MAC }, 'FakeClient');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
    ($STREAM, @STOPPED) = (0);
    $DM->stopHelper($MAC);
    my $h = $DM->startHelper($MAC);
    ok($h && $h->alive, 'a Soloist helper is alive');
    is_deeply($h->_prefsSpawn, { $KEY => 'false' }, 'spawned with false');
    my %c0 = $DM->_pendingChanges($h, $client);
    is_deeply(\%c0, {}, 'equal setting: nothing pending');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 1;
    my %c1 = $DM->_pendingChanges($h, $client);
    ok(exists $c1{normalisation}, '_pendingChanges holds normalisation');
    is_deeply([ sort keys %c1 ], ['normalisation'], 'and nothing else');
    $STREAM = 1; $LIVE = 1;
    is_deeply($DM->pendingRestartReasons($client), { branch => 'live', reasons => ['normalisation'] },
        'pendingRestartReasons lists it while the player pulls audio (branch live)');
    $STREAM = 0;
    is($DM->pendingRestartReasons($client), undef, 'not listed when the player pulls nothing (the restart is due)');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
};

subtest '97.1-11 PS-4: deferral - the change waits while the player pulls audio, then the restart writes the file' => sub {
    ok($HAVE_DM && $HAVE_PM && $SD->can('pendingSpawnChanges'), 'DaemonManager, Prefs.pm and pendingSpawnChanges') or return;
    my ($data, $path) = fixture();
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
    ($STREAM, @STOPPED) = (0);
    $DM->stopHelper($MAC);
    @STOPPED = ();
    my $h = $DM->startHelper($MAC);
    is(slurp($path), $BASE . "$KEY=false\n", 'the first start wrote false');

    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 1;
    $STREAM = 1;
    @Slim::Utils::Log::INFO = ();
    my $r = $DM->startHelper($MAC);
    is(scalar(@STOPPED), 0, 'stream active: nothing stopped');
    ok($h->alive, 'stream active: the helper stays alive');
    is($r, $h, 'stream active: the same helper');
    ok((grep { /normalisation/ && /deferred - stream active/ } @Slim::Utils::Log::INFO), 'stream active: the deferred line names the key');
    is(slurp($path), $BASE . "$KEY=false\n", 'stream active: the file is not touched');

    $STREAM = 0;
    @Slim::Utils::Log::INFO = ();
    my $n = $DM->startHelper($MAC);
    is_deeply(\@STOPPED, [$MAC], 'stream idle: the helper is stopped');
    ok(!$h->alive, 'stream idle: the old process is gone');
    ok($n && $n != $h && $n->alive, 'stream idle: a new helper runs');
    ok((grep { /normalisation/ && /restarting daemon/ } @Slim::Utils::Log::INFO), 'the restart line names the key');
    is(slurp($path), $BASE . "$KEY=true\n", 'the next start wrote true');

    @STOPPED = ();
    my $same = $DM->startHelper($MAC);
    is(scalar(@STOPPED), 0, 'an equal setting leaves the helper alone');
    is($same, $n, 'the same helper');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
};

subtest '97.1-11 PS-5: unchanged neighbours - the Soloist name rule keeps its line, a librespot helper never merges the hook' => sub {
    ok($HAVE_DM && $HAVE_PM && $SD->can('pendingSpawnChanges'), 'DaemonManager, Prefs.pm and pendingSpawnChanges') or return;
    my ($data, $path) = fixture();
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
    ($STREAM, @STOPPED) = (0);
    $DM->stopHelper($MAC);
    @STOPPED = ();
    my $h = $DM->startHelper($MAC);
    $h->name('Old name');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 1;
    @Slim::Utils::Log::INFO = ();
    my $n = $DM->startHelper($MAC);
    is_deeply(\@STOPPED, [$MAC], 'name and normalisation pending: one stop');
    ok((grep { /^Soloist name changed for \Q$MAC\E \(was 'Old name', now 'Player'\) - restarting daemon$/ } @Slim::Utils::Log::INFO),
        'the name change keeps its own line');
    is(scalar(grep { /restarting daemon/ } @Slim::Utils::Log::INFO), 1, 'one restart line only');
    is(slurp($path), $BASE . "$KEY=true\n", 'the restart for the name also carries the new key');

    my $lib = bless { name => 'Player' }, 'Test::LibrespotHelper97';
    {
        package Test::LibrespotHelper97;
        sub name { $_[0]{name} }
        sub backendName { 'librespot' }
        sub _connectEnabled { 1 }
        sub _passthrough { 0 }
        sub _bitrate { 320 }
        sub pendingSpawnChanges { return (normalisation => 1) }
    }
    my %c = $DM->_pendingChanges($lib, bless({ id => $MAC }, 'FakeClient'));
    is_deeply(\%c, {}, 'a librespot helper: the pending keys are the same as before (no spawn hook merged)');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
    $DM->stopHelper($MAC);
};

# ============================================================
# 261214-wm0 (deferred item 11 of phase 97.1): the pairing edge. A daemon
# spawned while its player was unpaired (isPairedForClient 0 at spawn) whose
# player is paired now (exactly 1) reports the pending key `pairing`; the
# next pass with nothing playing restarts it once, and that start writes the
# key. Same harness as Task 3 above (real startHelper, _pendingChanges,
# pendingRestartReasons, stopHelper; the fake start runs the real
# _applySoloistPrefs).
# ============================================================

# pair_wm0($data, %o): pair the data dir after an unpaired spawn -
# settings/Users/$USER with a prefs file of $BASE (unless o{no_prefs}), and a
# second user dir when o{second}. Returns the prefs path of $USER.
sub pair_wm0 {
    my ($data, %o) = @_;
    my $prefs = "$data/settings/Users/$USER/prefs";
    make_path("$data/settings/Users/$USER");
    make_path("$data/settings/Users/${USER}-second") if $o{second};
    put($prefs, $BASE) unless $o{no_prefs};
    return $prefs;
}

# wm0_unpaired_spawn(): stop the helper, a fresh fixture without settings/Users,
# start one helper (spawn record 0); @STOPPED is empty afterwards.
sub wm0_unpaired_spawn {
    $DM->stopHelper($MAC);
    my ($data, $path) = fixture(no_users => 1);
    @STOPPED = ();
    my $h = $DM->startHelper($MAC);
    return ($data, $path, $h);
}

sub wm0_guard { return $HAVE_DM && $HAVE_PM && $SD->can('_prefsSpawnPaired') }

subtest '261214-wm0 PE-1: no edge - paired at spawn, still unpaired, unknown spawn state or nothing wanted never restart' => sub {
    ok(wm0_guard(), 'DaemonManager, Prefs.pm and _prefsSpawnPaired') or return;
    my $client = bless({ id => $MAC }, 'FakeClient');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
    ($STREAM, @STOPPED) = (0);

    # (a) paired at spawn
    $DM->stopHelper($MAC);
    my ($data, $path) = fixture();
    @STOPPED = ();
    my $h = $DM->startHelper($MAC);
    is($h->_prefsSpawnPaired, 1, '(a) paired at spawn: the record is 1');
    my @r = map { $DM->startHelper($MAC) } 1 .. 3;
    is(scalar(@STOPPED), 0, '(a) three idle passes stop nothing');
    is(scalar(grep { defined $_ && $_ == $h } @r), 3, '(a) and return the same helper');
    my %c = $DM->_pendingChanges($h, $client);
    is_deeply(\%c, {}, '(a) nothing pending');

    # (b) unpaired at spawn and still unpaired
    ($data, $path, $h) = wm0_unpaired_spawn();
    ok(defined $h->_prefsSpawnPaired && $h->_prefsSpawnPaired == 0, '(b) unpaired at spawn: the record is a defined 0');
    @r = map { $DM->startHelper($MAC) } 1 .. 3;
    is(scalar(@STOPPED), 0, '(b) three idle passes stop nothing');
    %c = $DM->_pendingChanges($h, $client);
    is_deeply(\%c, {}, '(b) nothing pending');

    # (c) unknown spawn state, then paired
    ($data, $path, $h) = wm0_unpaired_spawn();
    $h->_prefsSpawnPaired(undef);
    pair_wm0($data);
    %c = $DM->_pendingChanges($h, $client);
    ok(!exists $c{pairing}, '(c) unknown spawn state: no pairing pending');
    my $r = $DM->startHelper($MAC);
    is(scalar(@STOPPED), 0, '(c) an idle pass stops nothing');
    ok(defined $r && $r == $h, '(c) and returns the same helper');

    # (d) nothing wanted
    ($data, $path, $h) = wm0_unpaired_spawn();
    pair_wm0($data);
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Soloist::Prefs::wantedFor = sub { return {} };
        my %d = $DM->_pendingChanges($h, $client);
        ok(!exists $d{pairing}, '(d) an empty wanted set: no pairing pending');
    }
    $DM->stopHelper($MAC);
};

subtest '261214-wm0 PE-2: deferral - the pairing edge waits while a SpotOn title plays, nothing stopped, the file untouched' => sub {
    ok(wm0_guard(), 'DaemonManager, Prefs.pm and _prefsSpawnPaired') or return;
    my $client = bless({ id => $MAC }, 'FakeClient');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
    ($STREAM, @STOPPED) = (0);
    my ($data, $path, $h) = wm0_unpaired_spawn();
    my $prefs = pair_wm0($data);
    ($STREAM, $LIVE) = (1, 1);
    my %c = $DM->_pendingChanges($h, $client);
    is_deeply(\%c, { pairing => 1 }, 'the pending key is pairing and nothing else');
    is_deeply($DM->pendingRestartReasons($client), { branch => 'live', reasons => ['pairing'] },
        'pendingRestartReasons lists pairing while a title plays (branch live)');
    clear_log();
    my @r = map { $DM->startHelper($MAC) } 1 .. 3;
    is(scalar(@STOPPED), 0, 'three passes while playing stop nothing');
    ok($h->alive, 'the helper stays alive');
    is(scalar(grep { defined $_ && $_ == $h } @r), 3, 'every pass returns the same helper');
    is(slurp($prefs), $BASE, 'the prefs file is not touched');
    ok((grep { /\(pairing\) change for \Q$MAC\E deferred - stream active/ } @Slim::Utils::Log::INFO),
        'the deferred line names the key pairing');
    $STREAM = 0;
    $DM->stopHelper($MAC);
};

subtest '261214-wm0 PE-3: once per edge - the first idle pass restarts once and writes the key, a new pairing after an unpair once more' => sub {
    ok(wm0_guard(), 'DaemonManager, Prefs.pm and _prefsSpawnPaired') or return;
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 1;
    ($STREAM, @STOPPED) = (0);
    my ($data, $path, $h) = wm0_unpaired_spawn();
    my $prefs = pair_wm0($data);
    clear_log();
    my $n = $DM->startHelper($MAC);
    is_deeply(\@STOPPED, [$MAC], 'one idle pass: exactly one stop');
    ok(!$h->alive, 'the old helper is gone');
    ok($n && $n != $h && $n->alive, 'a new helper runs');
    ok((grep { /Soloist spawn setting \(pairing\) changed for \Q$MAC\E - restarting daemon/ } @Slim::Utils::Log::INFO),
        'the restart line names the key pairing');
    is(slurp($prefs), $BASE . "$KEY=true\n", 'the restart start wrote the key');
    is($n && $n->_prefsSpawnPaired, 1, 'the new helper recorded paired');
    my @r = map { $DM->startHelper($MAC) } 1 .. 3;
    is(scalar(@STOPPED), 1, 'three more passes add no stop');
    is(scalar(grep { defined $_ && $n && $_ == $n } @r), 3, 'and return the same helper');

    # unpair, spawn unpaired, pair again
    $DM->stopHelper($MAC);
    remove_tree("$data/settings/Users");
    @STOPPED = ();
    my $u = $DM->startHelper($MAC);
    ok($u && defined $u->_prefsSpawnPaired && $u->_prefsSpawnPaired == 0, 'spawned after the unpair: the record is 0');
    pair_wm0($data);
    my $m = $DM->startHelper($MAC);
    is_deeply(\@STOPPED, [$MAC], 'the new pairing: exactly one more stop');
    ok($m && $u && $m != $u && $m->alive, 'a new helper runs');
    is(slurp($prefs), $BASE . "$KEY=true\n", 'the key is written again');
    @r = map { $DM->startHelper($MAC) } 1 .. 3;
    is(scalar(@STOPPED), 1, 'three more passes add none');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
    $DM->stopHelper($MAC);
};

subtest '261214-wm0 PE-4: no loop - a write that still refuses after the edge restart restarts nothing more' => sub {
    ok(wm0_guard(), 'DaemonManager, Prefs.pm and _prefsSpawnPaired') or return;
    my $client = bless({ id => $MAC }, 'FakeClient');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
    ($STREAM, @STOPPED) = (0);

    # (a) the user dir only: paired, the write answers no_prefs
    my ($data, $path, $h) = wm0_unpaired_spawn();
    pair_wm0($data, no_prefs => 1);
    clear_log();
    $DM->startHelper($MAC);
    is_deeply(\@STOPPED, [$MAC], '(a) no prefs file: the edge restarts once');
    ok((grep { /reason=no_prefs/ } @Slim::Utils::Log::INFO), '(a) the restart start answered no_prefs');
    $DM->startHelper($MAC) for 1 .. 3;
    is(scalar(@STOPPED), 1, '(a) three more passes add no stop');

    # (b) two user dirs (97.1-14 WR-5: each on its own; the second has no prefs file)
    ($data, $path, $h) = wm0_unpaired_spawn();
    pair_wm0($data, second => 1);
    clear_log();
    $DM->startHelper($MAC);
    is_deeply(\@STOPPED, [$MAC], '(b) two user dirs: the edge restarts once');
    ok((grep { m{reason=written file=1/2} } @Slim::Utils::Log::INFO), '(b) the restart start wrote the first dir');
    ok((grep { m{reason=no_prefs file=2/2} } @Slim::Utils::Log::INFO), '(b) and answered no_prefs for the second');
    $DM->startHelper($MAC) for 1 .. 3;
    is(scalar(@STOPPED), 1, '(b) three more passes add no stop');

    # (c) a Soloist process for this data dir at the edge restart: daemon_alive
    ($data, $path, $h) = wm0_unpaired_spawn();
    pair_wm0($data);
    {
        no strict 'refs';
        my $proc = tempdir(CLEANUP => 1);
        local ${"${PP}::PROC_ROOT"} = $proc;
        put("$proc/4711/cmdline", "soloist\0-n\0Player\0-D\0$data\0-C\0/x/cache\0", 0644);
        clear_log();
        my $n = $DM->startHelper($MAC);
        is_deeply(\@STOPPED, [$MAC], '(c) the edge restarts once');
        ok((grep { /reason=daemon_alive/ } @Slim::Utils::Log::WARN), '(c) the restart start answered daemon_alive');
        is($n && $n->_prefsSpawnPaired, 1, '(c) the new helper recorded paired all the same');
        my %c = $n ? $DM->_pendingChanges($n, $client) : (pairing => 1);
        ok(!exists $c{pairing}, '(c) no pairing pending (the normalisation retry is the 97.1-11 rule)');
        # 97.1-14 WR-1: the process stays (a leftover Soloist of a killed LMS). The normalisation retry is
        # bounded: five further idle passes add at most one more stop, and nothing is pending after them.
        $DM->startHelper($MAC) for 1 .. 5;
        cmp_ok(scalar(@STOPPED), '<=', 2, '(c) WR-1: five further passes with the process still there add at most one stop')
            or diag('stops: ' . scalar(@STOPPED));
        my $last = $DM->helperForClient($client);
        my %p = ($last && $last->alive) ? $DM->_pendingChanges($last, $client) : (none => 1);
        is_deeply(\%p, {}, '(c) WR-1: nothing pending after them (the refusal is no endless restart)');
    }
    $DM->stopHelper($MAC);
};

# 97.1-14 WR-2 (Fable review): the two new spawn keys wait as well while the daemon is the account's active
# Spotify device (the tap in the app's device picker that is the pairing makes it so with nothing playing) and
# while a track request is in flight (_lazyBusy); the settings page shows that wait (branch session).
{
    package Test::FakeCtl97;
    sub new      { my ($c, %o) = @_; return bless { observed => { %o } }, $c }
    sub observed { $_[0]{observed} }
}

subtest '97.1-14 WR-2 PE-6: the pairing edge waits while the daemon is the active Spotify device or a track request is in flight' => sub {
    ok(wm0_guard(), 'DaemonManager, Prefs.pm and _prefsSpawnPaired') or return;
    my $client = bless({ id => $MAC }, 'FakeClient');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
    ($STREAM, @STOPPED) = (0);

    # (a) the daemon is the active Spotify device, nothing plays
    my ($data, $path, $h) = wm0_unpaired_spawn();
    my $prefs = pair_wm0($data);
    $h->_control(Test::FakeCtl97->new(is_active => 1));
    clear_log();
    my @r = map { $DM->startHelper($MAC) } 1 .. 3;
    is(scalar(@STOPPED), 0, '(a) three idle passes while the daemon is the active device stop nothing');
    ok($h->alive, '(a) the helper stays alive');
    is(slurp($prefs), $BASE, '(a) the prefs file is not touched');
    is_deeply(scalar($DM->pendingRestartReasons($client)), { branch => 'session', reasons => ['pairing'] },
        '(a) the settings page shows the wait (branch session)');
    ok((grep { /\(pairing\) change for \Q$MAC\E deferred - active Spotify device/ } @Slim::Utils::Log::INFO),
        '(a) the deferred line names the reason');
    $h->_control->observed->{is_active} = 0;
    $DM->startHelper($MAC);
    is_deeply(\@STOPPED, [$MAC], '(a) the device no longer active: exactly one restart');

    # (b) a track request in flight (LMS waits for the daemon's start)
    ($data, $path, $h) = wm0_unpaired_spawn();
    pair_wm0($data);
    $h->_pendingTrackRequest({ uri => 'spotify:track:11dFghVXANMlKmJXsNCbNl', posMs => 0, opts => {} });
    @r = map { $DM->startHelper($MAC) } 1 .. 3;
    is(scalar(@STOPPED), 0, '(b) three idle passes with a track request in flight stop nothing');
    ok($h->alive, '(b) the helper stays alive');
    $h->_pendingTrackRequest(undef);
    $DM->startHelper($MAC);
    is_deeply(\@STOPPED, [$MAC], '(b) the request served: exactly one restart');
    $DM->stopHelper($MAC);
};

# 97.1-14 WR-8 (Fable delta review 1): the 'device' wait has an end SpotOn controls. SpotOn's own Browse start makes
# the daemon the account's active device and a stop leaves it so, so is_active alone can hold a saved change for good.
# The wait on the device ends SPAWN_DEVICE_WAIT_S (600 s) after the first pass that waited on it with nothing else
# holding the restart; playback or a start in flight restarts that clock; the page read never starts it; the deferred
# line is written once per wait, not once per watchdog pass.
subtest '97.1-14 WR-8 PE-7: the device wait ends 10 minutes without playback, logs once, and a start in between restarts its clock' => sub {
    ok(wm0_guard(), 'DaemonManager, Prefs.pm and _prefsSpawnPaired') or return;
    my $client = bless({ id => $MAC }, 'FakeClient');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
    ($STREAM, @STOPPED) = (0);
    no strict 'refs';
    my $since = \%{"${DM}::SPAWN_DEVICE_SINCE"};

    # (a) within the bound: no restart, one deferred line for three passes, the page read starts no clock
    my ($data, $path, $h) = wm0_unpaired_spawn();
    my $prefs = pair_wm0($data);
    $h->_control(Test::FakeCtl97->new(is_active => 1));
    delete $since->{$MAC};
    my $page = $DM->pendingRestartReasons($client);
    ok(!exists $since->{$MAC}, '(a) the settings page read starts no clock');
    clear_log();
    $DM->startHelper($MAC) for 1 .. 3;
    is(scalar(@STOPPED), 0, '(a) three passes within the bound stop nothing');
    is(scalar(grep { /\(pairing\) change for \Q$MAC\E deferred - active Spotify device/ } @Slim::Utils::Log::INFO), 1,
        '(a) the deferred line is written once per wait, not once per pass');
    ok(defined $since->{$MAC}, '(a) the first waiting pass started the clock');

    # (b) the bound passed with the device still active: exactly one restart on the next pass
    $since->{$MAC} -= 601 if defined $since->{$MAC};
    clear_log();
    $DM->startHelper($MAC);
    is_deeply(\@STOPPED, [$MAC], '(b) 10 minutes on the device alone: exactly one restart');
    ok((grep { /\(pairing\) changed for \Q$MAC\E - restarting daemon/ } @Slim::Utils::Log::INFO), '(b) the restart line');
    ok(!exists $since->{$MAC}, '(b) the clock is gone with the restart');

    # (c) a start in flight in between restarts the clock
    ($data, $path, $h) = wm0_unpaired_spawn();
    pair_wm0($data);
    $h->_control(Test::FakeCtl97->new(is_active => 1));
    $DM->startHelper($MAC);
    $since->{$MAC} -= 601 if defined $since->{$MAC};
    $h->_pendingTrackRequest({ uri => 'spotify:track:11dFghVXANMlKmJXsNCbNl', posMs => 0, opts => {} });
    $DM->startHelper($MAC);
    $h->_pendingTrackRequest(undef);
    $DM->startHelper($MAC);
    is(scalar(@STOPPED), 0, '(c) a start in flight between restarts the clock: no restart on the next pass');
    $DM->stopHelper($MAC);
};

# 97.1-14 IN-10 / IN-11 (Fable delta review 2): a wait that ends without a restart (the change taken back) drops
# its clock and its logged mark; stopHelper drops them for every stop; a failing Connect read waits within the bound.
subtest '97.1-14 IN-10 PE-7d: a change taken back while it waits drops the clock, a later change waits anew' => sub {
    ok(wm0_guard(), 'DaemonManager, Prefs.pm and _prefsSpawnPaired') or return;
    ($STREAM, @STOPPED) = (0);
    no strict 'refs';
    my $since = \%{"${DM}::SPAWN_DEVICE_SINCE"};
    my $logged = \%{"${DM}::SPAWN_WAIT_LOGGED"};
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
    $DM->stopHelper($MAC);
    fixture();
    my $h = $DM->startHelper($MAC);
    @STOPPED = ();
    $h->_control(Test::FakeCtl97->new(is_active => 1));
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 1;
    $DM->startHelper($MAC);
    ok(defined $since->{$MAC}, 'the change waits on the device: the clock runs');
    $since->{$MAC} -= 601 if defined $since->{$MAC};
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
    $DM->startHelper($MAC) for 1 .. 3;
    ok(!exists $since->{$MAC} && !exists $logged->{$MAC}, 'taken back: clock and mark are gone');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 1;
    clear_log();
    $DM->startHelper($MAC);
    is(scalar(@STOPPED), 0, 'a later change waits anew: no restart on its first pass');
    ok((grep { /\(normalisation\) change for \Q$MAC\E deferred - active Spotify device/ } @Slim::Utils::Log::INFO),
        'and writes its deferred line');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
    $DM->stopHelper($MAC);
};

subtest '97.1-14 IN-11 PE-7e: stopHelper drops the clock and the mark' => sub {
    ok(wm0_guard(), 'DaemonManager, Prefs.pm and _prefsSpawnPaired') or return;
    ($STREAM, @STOPPED) = (0);
    no strict 'refs';
    my $since = \%{"${DM}::SPAWN_DEVICE_SINCE"};
    my $logged = \%{"${DM}::SPAWN_WAIT_LOGGED"};
    my ($data, $path, $h) = wm0_unpaired_spawn();
    pair_wm0($data);
    $h->_control(Test::FakeCtl97->new(is_active => 1));
    $DM->startHelper($MAC);
    ok(defined $since->{$MAC} && defined $logged->{$MAC}, 'the wait runs');
    $DM->stopHelper($MAC);
    ok(!exists $since->{$MAC} && !exists $logged->{$MAC}, 'stopHelper dropped both');
};

subtest '97.1-14 IN-11 PE-6d: a failing Connect read holds the spawn-key restart (within the bound)' => sub {
    ok(wm0_guard(), 'DaemonManager, Prefs.pm and _prefsSpawnPaired') or return;
    ($STREAM, @STOPPED) = (0);
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
    ok(eval { require Plugins::SpotOn::Connect; 1 }, 'Connect.pm loads') or return;
    my ($data, $path, $h) = wm0_unpaired_spawn();
    pair_wm0($data);
    $h->_control(Test::FakeCtl97->new(is_active => 0));
    my $fail = 1;
    no warnings 'redefine';
    local *Plugins::SpotOn::Connect::isSpotifyConnect = sub { die "boom\n" if $fail; 0 };
    $DM->startHelper($MAC) for 1 .. 3;
    is(scalar(@STOPPED), 0, 'three idle passes with a failing Connect read stop nothing');
    $fail = 0;
    $DM->startHelper($MAC);
    is_deeply(\@STOPPED, [$MAC], 'the read works again and says no claim: exactly one restart');
    $DM->stopHelper($MAC);
};

# 97.1-14 IN-7 (Fable delta review 1): the Connect claim holds the spawn-key restart on its own (is_active 0).
subtest '97.1-14 IN-7 PE-6c: the Connect claim alone holds the spawn-key restart' => sub {
    ok(wm0_guard(), 'DaemonManager, Prefs.pm and _prefsSpawnPaired') or return;
    my $client = bless({ id => $MAC }, 'FakeClient');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
    ($STREAM, @STOPPED) = (0);
    ok(eval { require Plugins::SpotOn::Connect; 1 }, 'Connect.pm loads') or return;
    my ($data, $path, $h) = wm0_unpaired_spawn();
    pair_wm0($data);
    $h->_control(Test::FakeCtl97->new(is_active => 0));
    my $claim = 1;
    no warnings 'redefine';
    local *Plugins::SpotOn::Connect::isSpotifyConnect = sub { $claim };
    $DM->startHelper($MAC) for 1 .. 3;
    is(scalar(@STOPPED), 0, 'three idle passes with the claim held stop nothing');
    $claim = 0;
    $DM->startHelper($MAC);
    is_deeply(\@STOPPED, [$MAC], 'the claim released: exactly one restart');
    $DM->stopHelper($MAC);
};

# 97.1-14 IN-7: the refusal count is reset by any other answer, so a later single refusal keeps its one retry.
subtest '97.1-14 IN-7 PE-4d: refusal, a clean write, refusal again - the change is pending again (the count was reset)' => sub {
    ok(wm0_guard(), 'DaemonManager, Prefs.pm and _prefsSpawnPaired') or return;
    my $client = bless({ id => $MAC }, 'FakeClient');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
    ($STREAM, @STOPPED) = (0);
    $DM->stopHelper($MAC);
    my ($data, $path) = fixture();
    no strict 'refs';
    my $proc = tempdir(CLEANUP => 1);
    local ${"${PP}::PROC_ROOT"} = $proc;
    # 1. the spawn meets a Soloist process on the data dir: refusal 1, the change stays pending
    put("$proc/4711/cmdline", "soloist\0-n\0Player\0-D\0$data\0-C\0/x/cache\0", 0644);
    my $h = $DM->startHelper($MAC);
    my %c = $DM->_pendingChanges($h, $client);
    ok(exists $c{normalisation}, '1. the first refusal leaves the change pending');
    # 2. the process is gone: the retry writes (any other answer resets the count)
    unlink("$proc/4711/cmdline"); rmdir("$proc/4711");
    $h = $DM->startHelper($MAC);
    %c = $DM->_pendingChanges($h, $client);
    is_deeply(\%c, {}, '2. the retry wrote, nothing pending');
    # 3. a new change and a Soloist process again: the first refusal after a clean write keeps its retry
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 1;
    put("$proc/4711/cmdline", "soloist\0-n\0Player\0-D\0$data\0-C\0/x/cache\0", 0644);
    $h = $DM->startHelper($MAC);
    my $last = $DM->helperForClient($client);
    %c = ($last && $last->alive) ? $DM->_pendingChanges($last, $client) : ();
    ok(exists $c{normalisation}, '3. one refusal after a clean write: the change is pending again (its one retry)')
        or diag('stops: ' . scalar(@STOPPED));
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
    $DM->stopHelper($MAC);
};

# 97.1-14 IN-8: a player whose Soloist daemon goes away for good with a backend switch loses its ring entry.
subtest '97.1-14 IN-8 PE-8: a backend switch away from Soloist clears the player\'s prefs ring entry' => sub {
    ok(wm0_guard(), 'DaemonManager, Prefs.pm and _prefsSpawnPaired') or return;
    ($STREAM, @STOPPED) = (0);
    $DM->stopHelper($MAC);
    fixture();
    $DM->startHelper($MAC);
    @STOPPED = ();
    @Plugins::SpotOn::Status::CLEARED = ();
    {
        no warnings 'redefine';
        local *Plugins::SpotOn::Unified::DaemonManager::backendName = sub { 'librespot' };
        local *Plugins::SpotOn::Unified::DaemonManager::backendPrereqState = sub { 'librespot_missing' };
        eval { $DM->startHelper($MAC); 1 } or diag("startHelper died: $@");
    }
    is_deeply(\@STOPPED, [$MAC], 'the switch stopped the Soloist helper');
    ok((grep { $_->[0] eq 'soloist-prefs' && $_->[1] eq "soloist-prefs:$MAC" } @Plugins::SpotOn::Status::CLEARED),
        'and cleared its prefs ring entry');
    $DM->stopHelper($MAC);
};

subtest '261214-wm0 PE-5: log - the deferred, restart and prefs lines name the key only, never a value, the user dir or a path' => sub {
    ok(wm0_guard(), 'DaemonManager, Prefs.pm and _prefsSpawnPaired') or return;
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 1;
    ($STREAM, @STOPPED) = (0);
    my ($data, $path, $h) = wm0_unpaired_spawn();
    pair_wm0($data);
    clear_log();
    ($STREAM, $LIVE) = (1, 1);
    $DM->startHelper($MAC);
    $STREAM = 0;
    $DM->startHelper($MAC);
    my @lines = (@Slim::Utils::Log::INFO, @Slim::Utils::Log::WARN, @Slim::Utils::Log::ERROR);
    ok((grep { /\(pairing[^)]*\) change for .* deferred - stream active/ } @lines), 'a deferred line for the pairing key');
    ok((grep { /\(pairing[^)]*\) changed for .* - restarting daemon/ } @lines), 'a restart line for the pairing key');
    ok((grep { /Soloist prefs: key=audio\.normalize_v2 changed=yes reason=written/ } @lines), 'the prefs line of the restart start');
    my @rel = grep { /pairing|Soloist prefs:/ } @lines;
    ok(scalar(@rel) >= 3, 'the lines under check were collected (' . scalar(@rel) . ')');
    my @bad = grep { /\b(true|false)\b/ || index($_, $USER) >= 0 || index($_, $data) >= 0 || index($_, 'SECRET-DUMMY') >= 0 } @rel;
    is(scalar(@bad), 0, 'no value, user dir, data dir path or prefs byte in them');
    $Slim::Utils::Prefs::STORE{'plugin.spoton'}{normalization} = 0;
    $STREAM = 0;
    $DM->stopHelper($MAC);
};

done_testing();
