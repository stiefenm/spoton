#!/usr/bin/perl
use strict;
use warnings;
use Test::More;
use File::Basename qw(dirname);
use Cwd qw(abs_path);

my $project_dir;
BEGIN {
    $project_dir = dirname(dirname(dirname(abs_path($0))));
    die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";
}

# Inline stubs for the LMS modules Net.pm depends on
BEGIN {
    package Slim::Utils::Prefs;
    our %store;
    sub preferences { return bless {}, 'Slim::Utils::Prefs' }
    sub import { my $c = caller; no strict 'refs'; *{"${c}::preferences"} = \&preferences }
    sub get { return $store{$_[1]} }
    sub set { $store{$_[1]} = $_[2] }
    $INC{'Slim/Utils/Prefs.pm'} = 1;

    package Slim::Utils::Log;
    sub logger { return bless {}, 'Slim::Utils::Log' }
    sub import { my $c = caller; no strict 'refs'; *{"${c}::logger"} = \&logger }
    sub AUTOLOAD { }
    sub DESTROY { }
    $INC{'Slim/Utils/Log.pm'} = 1;

    package Slim::Networking::SimpleAsyncHTTP;
    sub new { my ($class, @args) = @_; return bless { args => \@args }, $class }
    $INC{'Slim/Networking/SimpleAsyncHTTP.pm'} = 1;

    package Plugins::SpotOn::Helper;
    our %caps;
    sub getCapability { $caps{$_[1]} }
    $INC{'Plugins/SpotOn/Helper.pm'} = 1;
}

use lib $project_dir;
use Plugins::SpotOn::Net qw(validateProxyFields currentProxy proxyFor binaryProxyArgs
    proxyEnv proxyEnvNames proxyBlockedReason);

my @warnings;
local $SIG{__WARN__} = sub { push @warnings, @_ };

sub set_prefs {
    my %a = @_;
    $Slim::Utils::Prefs::store{networkProxyType} = $a{type} // 'http';
    $Slim::Utils::Prefs::store{networkProxyHost} = $a{host};
    $Slim::Utils::Prefs::store{networkProxyPort} = $a{port};
}
sub set_capability { my %a = @_; $Plugins::SpotOn::Helper::caps{$_} = $a{$_} for keys %a }

# validateProxyFields
is_deeply([validateProxyFields('http', '', '')], [undef, {}], 'empty host and port = direct');
is_deeply((validateProxyFields('http', ' Proxy.LAN ', '3128'))[0],
    {type => 'http', host => 'proxy.lan', port => 3128, url => 'http://proxy.lan:3128'}, 'trim + lowercase');
is((validateProxyFields('http', 'fd00::10', '8080'))[0]{url}, 'http://[fd00::10]:8080', 'IPv6 url has brackets');
is((validateProxyFields('http', '127.0.0.1', '8888'))[0]{host}, '127.0.0.1', 'local proxy allowed');
is_deeply((validateProxyFields('http', 'h', ''))[1],        {port => 'port'},   'host without port');
is_deeply((validateProxyFields('http', 'h', '80'))[1],      {port => 'port80'}, 'port 80 rejected');
is_deeply((validateProxyFields('http', 'h', '0'))[1],       {port => 'port'},   'port 0');
is_deeply((validateProxyFields('http', 'h', '70000'))[1],   {port => 'port'},   'port too large');
is_deeply((validateProxyFields('http', '', '3128'))[1],     {port => 'port_without_host'}, 'port without host');
is_deeply((validateProxyFields('http', 'a<b', '3128'))[1],  {host => 'host'},   'bad host chars');
is_deeply((validateProxyFields('http', 'a b', '3128'))[1],  {host => 'host'},   'host with space');
is_deeply((validateProxyFields('socks5', 'h', '1080'))[1],  {type => 'type'},   'only http type');
is_deeply((validateProxyFields('http', 'h', "\x{663}"))[1], {port => 'port'},   'non-ASCII digit port');

# proxyFor / args / env
set_prefs(host => 'p', port => 3128);
is_deeply([proxyFor('https://login5.spotify.com/v3/login')], ['p', 3128], 'proxied destination');
is_deeply([proxyFor('http://127.0.0.1:9000/x')], [], 'loopback v4 bypass');
is_deeply([proxyFor('http://[::1]:1/')], [], 'loopback v6 bypass');
is_deeply([proxyFor('https://127.example.com/')], ['p', 3128], '127.example.com is not loopback');
is_deeply([proxyFor('https://x/', undef)], [], 'explicit undef proxy = direct');
is_deeply([binaryProxyArgs()], ['--proxy', 'http://p:3128'], 'binary args');
is_deeply({proxyEnv()}, {
    (map { $_ => 'http://p:3128' } qw(HTTPS_PROXY https_proxy HTTP_PROXY http_proxy)),
    (map { $_ => 'localhost,127.0.0.1,::1' } qw(NO_PROXY no_proxy)),
}, 'proxyEnv');
is_deeply([proxyEnvNames()], [qw(HTTPS_PROXY https_proxy HTTP_PROXY http_proxy NO_PROXY no_proxy)], 'proxyEnvNames');

set_prefs(host => 'h', port => '');   # invalid -> no proxy
is(currentProxy(), undef, 'invalid prefs give no proxy');

set_prefs(host => '', port => '');
is_deeply([binaryProxyArgs()], [], 'no args without proxy');
is_deeply([proxyEnv()], [], 'no env without proxy');
is(ref Plugins::SpotOn::Net->http(sub {}, sub {}, {}), 'Slim::Networking::SimpleAsyncHTTP', 'stock http');

set_prefs(host => 'p', port => 3128);
set_capability(proxy => undef);
is(proxyBlockedReason(), 'binary_no_proxy', 'blocked without capability');
set_capability(proxy => 1);
is(proxyBlockedReason(), undef, 'not blocked with capability');

is_deeply(\@warnings, [], 'no warnings');
done_testing;
