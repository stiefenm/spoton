package Plugins::SpotOn::Net;

# Network proxy support: proxy field validation, bypass rules, environment and
# the HTTP factory. The proxied transport lives in Net::SimpleAsyncHTTP /
# Net::AsyncHTTP / Net::Socket::HTTPSConnect. Common code: it names no
# backend module.

use strict;
use warnings;
use Exporter 'import';

use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Networking::SimpleAsyncHTTP;

our @EXPORT_OK = qw(validateProxyFields currentProxy proxyFor binaryProxyArgs
    proxyEnv proxyEnvNames proxyBlockedReason);

my $prefs = preferences('plugin.spoton');
my $log   = logger('plugin.spoton');

# validateProxyFields($type, $host, $port) -> ($proxy|undef, \%errors)
# Empty host and port mean "direct": (undef, {}). Errors map field => key.
sub validateProxyFields {
    my ($type, $host, $port) = @_;

    for ($type, $host, $port) {
        $_ = '' unless defined $_;
        s/^\s+|\s+$//g;
    }
    $type = 'http' unless length $type;

    return (undef, {}) unless length $host || length $port;

    my %errors;
    $errors{type} = 'type' if lc $type ne 'http';

    if (!length $host) {
        $errors{port} = 'port_without_host';
        return (undef, \%errors);
    }

    $errors{host} = 'host' unless _validHost($host);

    if ($port !~ /^[0-9]+$/a || $port < 1 || $port > 65535) {
        $errors{port} = 'port';
    }
    # librespot's proxy socket has no default port and the url crate drops
    # ":80", so the binary refuses --proxy on port 80; reject it up front.
    elsif ($port == 80) {
        $errors{port} = 'port80';
    }

    return (undef, \%errors) if %errors;

    $host = lc $host;
    $port += 0;
    my $url = 'http://' . ($host =~ /:/ ? "[$host]" : $host) . ':' . $port;

    return ({ type => 'http', host => $host, port => $port, url => $url }, {});
}

# Host syntax at least as strict as the binary's Url::parse, so a saved proxy
# is never one the binary rejects (it would exit and the daemon crash-loop):
# hostname chars (underscore allowed, as in Url::parse), a dotted-quad IPv4,
# or an IPv6 literal without brackets.
sub _validHost {
    my ($host) = @_;

    return 0 unless defined $host && length $host;

    if ($host =~ /:/) {
        return 0 unless $host =~ /^[0-9a-f:.]+$/i;
        require Socket;
        return defined Socket::inet_pton(Socket::AF_INET6(), $host) ? 1 : 0;
    }

    return 0 unless $host =~ /^[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)*\.?$/;

    # Url::parse treats a host whose last label is numeric as IPv4.
    my ($last) = $host =~ /([^.]+)\.?$/;
    if ($last =~ /^(?:[0-9]+|0x[0-9a-f]*)$/i) {
        my @octets = split /\./, $host;
        return 0 unless $host =~ /^[0-9.]+$/ && @octets == 4;
        return 0 if grep { !/^[0-9]{1,3}$/ || $_ > 255 } @octets;
    }

    return 1;
}

# Invalid stored prefs already warned about: "type\0host\0port" => 1
my %warnedInvalid;

# The configured proxy, or undef (direct). Invalid stored prefs mean direct,
# with one warning per distinct invalid value.
sub currentProxy {
    my @fields = map { $prefs->get($_) } qw(networkProxyType networkProxyHost networkProxyPort);
    my ($proxy, $errors) = validateProxyFields(@fields);

    if (!$proxy && %$errors) {
        my $key = join "\0", map { defined $_ ? $_ : '' } @fields;
        if (!$warnedInvalid{$key}++) {
            $log->warn('Network proxy settings are invalid ('
                . join(', ', map { "$_=$errors->{$_}" } sort keys %$errors)
                . '), connecting directly');
        }
    }

    return $proxy;
}

# proxyFor($uri, $proxy?) -> ($host, $port) or ()
# A second argument (even undef) overrides the configured proxy.
sub proxyFor {
    my ($uri) = @_;
    my $proxy = @_ >= 2 ? $_[1] : currentProxy();

    return () unless $proxy;

    my $str = "$uri";
    if ($str =~ m{^[a-z][a-z0-9+.-]*://(?:[^@/?#]*@)?(\[[^\]]*\]|[^:/?#]*)}i) {
        my $dest = lc $1;
        $dest =~ s/^\[|\]$//g;
        return () if $dest eq 'localhost' || $dest eq '::1' || $dest =~ /^127(?:\.[0-9]{1,3}){3}$/;
    }

    return ($proxy->{host}, $proxy->{port});
}

sub binaryProxyArgs {
    my $proxy = currentProxy() or return ();
    return ('--proxy', $proxy->{url});
}

sub proxyEnvNames {
    return qw(HTTPS_PROXY https_proxy HTTP_PROXY http_proxy NO_PROXY no_proxy);
}

# Environment for child processes; () without a proxy.
sub proxyEnv {
    my $proxy = currentProxy() or return ();
    my $noProxy = 'localhost,127.0.0.1,::1';
    return (
        HTTPS_PROXY => $proxy->{url},
        https_proxy => $proxy->{url},
        HTTP_PROXY  => $proxy->{url},
        http_proxy  => $proxy->{url},
        NO_PROXY    => $noProxy,
        no_proxy    => $noProxy,
    );
}

# Fail-closed guard for spawning the spoton binary: a proxy is configured but
# the binary cannot take --proxy. Returns undef (ok) or 'binary_no_proxy'.
# Helper->get loads the binary and its capabilities first (cached once found;
# reset by a 'binary' pref change), so the answer is never "unknown". Without
# any helper binary there is nothing to block: the spawn paths stop on the
# missing binary themselves.
sub proxyBlockedReason {
    return undef unless currentProxy();
    require Plugins::SpotOn::Helper;
    Plugins::SpotOn::Helper->get() or return undef;
    return Plugins::SpotOn::Helper->getCapability('proxy') ? undef : 'binary_no_proxy';
}

# Class method, drop-in for Slim::Networking::SimpleAsyncHTTP->new.
# Without a proxy (and without a proxyOverride key in %params) this is exactly
# the stock class. Otherwise the subclass routes the request via the proxy
# (proxyOverride: hashref from validateProxyFields = that proxy, undef =
# direct). Proxy failures reach $ecb as "proxy: ..." errors.
sub http {
    my ($class, $cb, $ecb, $params) = @_;

    if ((ref $params eq 'HASH' && exists $params->{proxyOverride}) || currentProxy()) {
        require Plugins::SpotOn::Net::SimpleAsyncHTTP;
        return Plugins::SpotOn::Net::SimpleAsyncHTTP->new($cb, $ecb, $params);
    }

    return Slim::Networking::SimpleAsyncHTTP->new($cb, $ecb, $params);
}

1;
