#!/usr/bin/perl
# 94-01 (CONN-01, core half): the lazy decision of the core follows the backend ROLE HOOK, never a
# Soloist class or name. The REAL DaemonManager runs over LMS stubs; both backend roles are per-file
# MOCKS (the core half never loads Backend/Librespot.pm or Backend/Soloist.pm - the CI amputation
# legs delete one of them). backendFor is replaced by a FAKE role whose lazyWhenConnectOff answers 1
# and whose backendName is NOT 'soloist'.
use strict;
use warnings;
no warnings 'once';
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Cwd qw(abs_path);

our $FAKE_NOW;
BEGIN { *CORE::GLOBAL::time = sub () { defined $main::FAKE_NOW ? $main::FAKE_NOW : CORE::time() }; }

my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));   # t/<group>/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

my $module = "$project_dir/Plugins/SpotOn/Unified/DaemonManager.pm";
unless (-f $module) {
    die "Plugins/SpotOn/Unified/DaemonManager.pm not yet present in this checkout -- wrong project root or broken checkout (84-09: die, never skip)\n";
}

my $stub_dir = tempdir(CLEANUP => 1);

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
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::logger"} = \&logger;
}
sub logger { return bless {}, 'Slim::Utils::Log' }
sub info  { }
sub warn  { }
sub error { }
sub debug { }
sub is_info  { 1 }
sub is_debug { 0 }
sub is_warn  { 1 }
sub AUTOLOAD { }
sub can { 1 }
1;
END

write_stub($stub_dir, 'Slim::Utils::Prefs', <<'END');
package Slim::Utils::Prefs;
our %FAKE_VALUES = ( cachedir => '/tmp/spoton-test-cachedir', backend => 'soloist', enableSpotifyConnect => 0 );
our %CLIENT;
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::preferences"} = \&preferences;
}
sub preferences { return bless { _id => undef }, 'Slim::Utils::Prefs' }
sub get {
    my ($self, $key) = @_;
    return $FAKE_VALUES{$key} unless defined $self->{_id};
    my $per = $CLIENT{ $self->{_id} };
    return $per->{$key} if $per && exists $per->{$key};
    return $FAKE_VALUES{$key};
}
sub set {
    my ($self, $key, $val) = @_;
    if (defined $self->{_id}) { $CLIENT{ $self->{_id} }{$key} = $val } else { $FAKE_VALUES{$key} = $val }
}
sub client {
    my ($self, $c) = @_;
    return bless { _id => (ref $c ? $c->id : $c) }, 'Slim::Utils::Prefs';
}
sub setChange { }
1;
END

write_stub($stub_dir, 'Slim::Utils::Cache', <<'END');
package Slim::Utils::Cache;
my %STORE;
sub new    { return bless {}, shift }
sub get    { my ($self, $k) = @_; return $STORE{$k}; }
sub set    { my ($self, $k, $v, $ttl) = @_; $STORE{$k} = $v; }
sub remove { my ($self, $k) = @_; delete $STORE{$k}; }
1;
END

write_stub($stub_dir, 'Slim::Utils::Strings', <<'END');
package Slim::Utils::Strings;
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::cstring"} = sub { '' };
    *{"${caller}::string"}  = sub { '' };
}
1;
END

write_stub($stub_dir, 'Slim::Utils::Timers', <<'END');
package Slim::Utils::Timers;
our @TIMERS;
sub killTimers {
    my ($obj, $cb) = @_;
    @TIMERS = grep { !($_->[0] eq $obj && $_->[2] == $cb) } @TIMERS;
}
sub setTimer { push @TIMERS, [@_]; }
1;
END

write_stub($stub_dir, 'Slim::Networking::Select', <<'END');
package Slim::Networking::Select;
sub addRead    { }
sub removeRead { }
1;
END

write_stub($stub_dir, 'Slim::Networking::SimpleAsyncHTTP', <<'END');
package Slim::Networking::SimpleAsyncHTTP;
sub new { return bless {}, shift }
sub get { }
sub post { }
1;
END

write_stub($stub_dir, 'JSON::XS::VersionOneAndTwo', <<'END');
package JSON::XS::VersionOneAndTwo;
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::to_json"}   = sub { '{}' };
    *{"${caller}::from_json"} = sub { {} };
}
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::Plugin', <<'END');
package Plugins::SpotOn::Plugin;
use constant SPOTON_CACHE_VERSION => 4;
our $FAKE_BASEDIR = 'test-basedir';
sub _pluginDataFor { return $FAKE_BASEDIR }
1;
END

BEGIN {
    no warnings 'redefine';
    *main::TRANSCODING = sub () { 0 };
    *main::WEBUI       = sub () { 0 };
    *main::SCANNER     = sub () { 0 };
    *main::INFOLOG     = sub () { 0 };
    *main::DEBUGLOG    = sub () { 0 };
    *main::PERFMON     = sub () { 0 };
}
our $FAKE_ISWINDOWS = 0;
our $FAKE_ISMAC     = 0;
BEGIN {
    no warnings 'redefine';
    *main::ISWINDOWS   = sub () { $main::FAKE_ISWINDOWS };
    *main::ISMAC       = sub () { $main::FAKE_ISMAC };
}

unshift @INC, $stub_dir, $project_dir;

require_ok('Plugins::SpotOn::Unified::DaemonManager')
    or BAIL_OUT("Failed to load Plugins::SpotOn::Unified::DaemonManager");

my $DM = 'Plugins::SpotOn::Unified::DaemonManager';

# ------------------------------------------------------------
# Doubles: a client, and a FAKE role that is NOT called 'soloist'
# ------------------------------------------------------------
{
    package Test::Song;
    sub new   { return bless { url => $_[1] }, $_[0]; }
    sub track { return $_[0]; }
    sub url   { return $_[0]->{url}; }

    package Test::Client;
    sub new {
        my ($c, $id, %a) = @_;
        return bless { id => $id, stopped => 1, paused => 0, url => undef, %a }, $c;
    }
    sub id          { return $_[0]->{id}; }
    sub master      { return $_[0]; }
    sub isStopped   { die "client gone\n" if $_[0]->{dies}; return $_[0]->{stopped} ? 1 : 0; }
    sub isPaused    { return $_[0]->{paused} ? 1 : 0; }
    sub playingSong { return $_[0]->{url} ? Test::Song->new($_[0]->{url}) : undef; }

    package Test::FakeLazyRole;
    our %HOOK = ( lazy => 1, paired => 1 );
    sub new            { return bless {}, shift; }
    sub backendName    { return 'fakeback'; }
    sub lazyWhenConnectOff { return $HOOK{lazy}; }
    sub pairedForMac   { die "pair read failed\n" if defined $HOOK{paired} && $HOOK{paired} eq 'DIE'; return $HOOK{paired}; }
}
{
    no warnings 'redefine';
    # the core reaches the role ONLY through backendFor: hand it the fake one
    *Plugins::SpotOn::Unified::DaemonManager::backendFor = sub { return Test::FakeLazyRole->new; };
}

sub lazy      { my ($c) = @_; my $r = eval { $DM->_lazyApplies($c) }; return $r ? 1 : 0; }
sub reset_hook { %Test::FakeLazyRole::HOOK = ( lazy => 1, paired => 1 ); %Slim::Utils::Prefs::CLIENT = (); }

# ============================================================
# prohibition 1: the decision follows the role hook, not a Soloist class or name
# ============================================================
{
    reset_hook();
    my $c = Test::Client->new('aa:94:22:00:00:01');
    is(lazy($c), 1, 'fake role (hook 1, backendName fakeback, paired, Connect off): the player is lazy - the decision follows the hook');

    $Test::FakeLazyRole::HOOK{lazy} = 0;
    is(lazy($c), 0, 'hook 0: not lazy (the same player, the hook alone flipped it)');
    $Test::FakeLazyRole::HOOK{lazy} = 1;

    $Slim::Utils::Prefs::CLIENT{ $c->id }{enableSpotifyConnect} = 1;
    is(lazy($c), 0, 'Connect ON: not lazy');
    $Slim::Utils::Prefs::CLIENT{ $c->id }{enableSpotifyConnect} = 0;
    is(lazy($c), 1, 'Connect off again: lazy');

    for my $case ([ 'unpaired (0)', 0 ], [ 'pairing unknown (undef)', undef ], [ 'pairing read dies', 'DIE' ]) {
        $Test::FakeLazyRole::HOOK{paired} = $case->[1];
        is(lazy($c), 0, "paired state $case->[0]: not lazy (only pairedForMac == 1 is lazy)");
    }
    $Test::FakeLazyRole::HOOK{paired} = 1;
    is(lazy(undef), 0, 'no client: not lazy');
}

# _lazySkipStart: demand bypasses, busy keeps, no-demand idle skips
{
    reset_hook();
    my $c = Test::Client->new('aa:94:22:00:00:02');
    my $skip = sub { my ($opts) = @_; my $r = eval { $DM->_lazySkipStart($c, $opts) }; return $r ? 1 : 0; };
    is($skip->({}), 1, '_lazySkipStart: an idle lazy player is skipped');
    is($skip->({ demand => 1 }), 0, '_lazySkipStart: a demand start is never skipped');
    $c->{stopped} = 0; $c->{url} = 'spoton://track:0000000000000000000000';
    is($skip->({}), 0, '_lazySkipStart: a playing Browse title is busy, not skipped');
    $c->{stopped} = 0; $c->{paused} = 1;
    is($skip->({}), 0, '_lazySkipStart: a paused Browse title is busy, not skipped');
    $c->{stopped} = 1; $c->{paused} = 0;                # stale spoton playingSong after a stop
    is($skip->({}), 1, '_lazySkipStart: stopped with a stale playingSong is idle');
    $c->{dies} = 1;
    is($skip->({}), 0, '_lazySkipStart: a client that dies in the busy check counts as busy (fail safe: keep the daemon)');
}

done_testing();
