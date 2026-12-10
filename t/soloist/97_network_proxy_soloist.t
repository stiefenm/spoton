#!/usr/bin/perl
# Network proxy: the proxy environment reaches Soloist (and only then), LMS's
# own %ENV is restored exactly, the secure-exec wrapper allowlists the names,
# and smokeTest spawns through the same path.
use strict;
use warnings;
no warnings 'once';
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Cwd qw(abs_path);

my $project_dir = dirname(dirname(dirname(abs_path($0))));
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

my $stub_dir = tempdir(CLEANUP => 1);
sub write_stub {
    my ($pkg, $code) = @_;
    my @parts = split /::/, $pkg;
    my $file  = pop @parts;
    my $path  = join('/', $stub_dir, @parts);
    make_path($path) unless -d $path;
    open(my $fh, '>', "$path/$file.pm") or die "Cannot write stub $pkg: $!";
    print $fh $code;
    close($fh);
}

write_stub('Slim::Utils::Log', <<'END');
package Slim::Utils::Log;
sub import { my $c = caller; no strict 'refs'; *{"${c}::logger"} = \&logger }
sub logger { return bless {}, 'Slim::Utils::Log' }
sub is_info { 0 }
sub AUTOLOAD { }
sub DESTROY { }
1;
END
write_stub('Slim::Utils::Prefs', <<'END');
package Slim::Utils::Prefs;
our %STORE;
sub import { my $c = caller; no strict 'refs'; *{"${c}::preferences"} = \&preferences }
sub preferences { return bless {}, 'Slim::Utils::Prefs' }
sub get { return $STORE{$_[1]} }
sub set { $STORE{$_[1]} = $_[2] }
1;
END
write_stub('Slim::Utils::Accessor', <<'END');
package Slim::Utils::Accessor;
use Scalar::Util qw(refaddr);
my %V;
sub new { bless [], shift }
sub mk_accessor {
    my ($class, $type, @names) = @_;
    no strict 'refs';
    for my $n (@names) {
        *{"${class}::$n"} = sub { my $s = shift; $V{refaddr $s}{$n} = shift if @_; $V{refaddr $s}{$n} };
    }
}
1;
END
write_stub('Slim::Utils::Timers', "package Slim::Utils::Timers;\nsub setTimer { }\nsub killTimers { }\n1;\n");
write_stub('Slim::Networking::Select', "package Slim::Networking::Select;\nsub addRead { }\nsub removeRead { }\n1;\n");
write_stub('Slim::Networking::SimpleAsyncHTTP', "package Slim::Networking::SimpleAsyncHTTP;\nsub new { bless {}, shift }\n1;\n");
write_stub('Plugins::SpotOn::Helper', "package Plugins::SpotOn::Helper;\nsub getCapability { 1 }\n1;\n");
write_stub('Plugins::SpotOn::Soloist', <<'END');
package Plugins::SpotOn::Soloist;
sub libPath { undef }
sub libSearchPath { undef }
sub readKey { 'fake-key' }
sub _rootDir { $main::ROOT }
1;
END
write_stub('Proc::Background', <<'END');
package Proc::Background;
our @ENV_AT_NEW;
our @ARGV_AT_NEW;
sub new { my ($c, $o, @a) = @_; push @ENV_AT_NEW, { %ENV }; push @ARGV_AT_NEW, [@a]; return bless {}, $c }
sub alive { 1 }
sub pid { 4242 }
sub die { }
sub wait { 0 }
1;
END

BEGIN {
    *main::INFOLOG  = sub () { 0 };
    *main::DEBUGLOG = sub () { 0 };
    *main::ISWINDOWS = sub () { 0 };
}
unshift @INC, $stub_dir, $project_dir;

our $ROOT = tempdir(CLEANUP => 1);
require Slim::Utils::Prefs;
require Plugins::SpotOn::Net;
require Plugins::SpotOn::Unified::SoloistDaemon;
my $D     = 'Plugins::SpotOn::Unified::SoloistDaemon';
my $prefs = Slim::Utils::Prefs->preferences('plugin.spoton');
my @NAMES = Plugins::SpotOn::Net::proxyEnvNames();

sub set_proxy { $prefs->set(networkProxyHost => $_[0]); $prefs->set(networkProxyPort => $_[1]); }
sub spawn {
    @Proc::Background::ENV_AT_NEW = ();
    my $self = bless [], $D;
    $self->_spawnProcess(['/fake/soloist'], undef, undef);
    return $Proc::Background::ENV_AT_NEW[-1];
}
sub clean_env { delete @ENV{@NAMES}; }

clean_env();
$prefs->set(networkProxyType => 'http');

# with a proxy: the six variables are set for the child only
set_proxy('p', 3128);
my $env = spawn();
is($env->{HTTPS_PROXY}, 'http://p:3128', 'HTTPS_PROXY set for the child');
is($env->{http_proxy},  'http://p:3128', 'http_proxy set for the child');
is($env->{no_proxy}, 'localhost,127.0.0.1,::1', 'no_proxy set for the child');
is($env->{NO_PROXY}, 'localhost,127.0.0.1,::1', 'NO_PROXY set for the child');
ok(!(grep { exists $ENV{$_} } @NAMES), 'LMS env restored after spawn (nothing leaked)');

# no proxy, but LMS's own environment has one: removed for the child, restored after
{
    local $ENV{HTTPS_PROXY} = 'http://inherited:1';
    local $ENV{no_proxy}    = 'inherited.example';
    set_proxy('', '');
    $env = spawn();
    ok(!(grep { exists $env->{$_} } @NAMES), 'empty proxy: all six variables absent for the child');
    is($ENV{HTTPS_PROXY}, 'http://inherited:1', 'inherited HTTPS_PROXY restored');
    is($ENV{no_proxy}, 'inherited.example', 'inherited no_proxy restored');
    ok(!exists $ENV{HTTP_PROXY}, 'unrelated name stays unset');
}

# a proxy overrides an inherited value for the child, the inherited one comes back
{
    local $ENV{HTTPS_PROXY} = 'http://inherited:1';
    set_proxy('p', 3128);
    $env = spawn();
    is($env->{HTTPS_PROXY}, 'http://p:3128', 'configured proxy wins over inherited value');
    is($ENV{HTTPS_PROXY}, 'http://inherited:1', 'inherited value restored');
}

# secure-exec allowlist
my @allowed = $D->can('SECURE_EXEC_ENV_NAMES') ? Plugins::SpotOn::Unified::SoloistDaemon::SECURE_EXEC_ENV_NAMES() : ();
ok((grep { $_ eq 'HTTPS_PROXY' } @allowed), 'HTTPS_PROXY is allowlisted for the secure-exec wrapper');
is_deeply([sort grep { /proxy/i } @allowed], [sort @NAMES], 'exactly the six proxy names are allowlisted');

# secure-exec path carries the variables through the wrapper argv
{
    no warnings 'redefine';
    local *Plugins::SpotOn::Unified::SoloistDaemon::_useSecureExec = sub { 1 };
    set_proxy('p', 3128);
    spawn();
    my @argv = @{ $Proc::Background::ARGV_AT_NEW[-1] };
    ok((grep { $_ eq 'HTTPS_PROXY=http://p:3128' } @argv), 'wrapper argv carries HTTPS_PROXY');
    ok((grep { $_ eq 'no_proxy=localhost,127.0.0.1,::1' } @argv), 'wrapper argv carries no_proxy');
    set_proxy('', '');
    local $ENV{HTTPS_PROXY} = 'http://inherited:1';
    spawn();
    @argv = @{ $Proc::Background::ARGV_AT_NEW[-1] };
    ok(!(grep { /^(?:HTTPS?_PROXY|https?_proxy|NO_PROXY|no_proxy)=/ } @argv),
        'wrapper argv carries no proxy variable when the proxy is empty');
}

# smokeTest spawns through _spawnProcess
{
    no warnings 'redefine';
    local *Plugins::SpotOn::Unified::SoloistDaemon::_spawnArgs = sub { ('/fake/soloist') };
    set_proxy('p', 3128);
    @Proc::Background::ENV_AT_NEW = ();
    $D->smokeTest('/fake/candidate', sub { });
    is($Proc::Background::ENV_AT_NEW[-1]{HTTPS_PROXY}, 'http://p:3128', 'smokeTest goes through _spawnProcess');
}

done_testing;
