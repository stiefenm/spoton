package Plugins::SpotOn::Soloist::Quality;

# Phase 83.3 Plan 02 (D-12/D-13/D-14/D-15): Spotify streaming-quality setting
# for the Soloist backend. Reads/writes the per-device server-side quality
# via spclient's undocumented playback-settings service, authenticated with
# SpotOn's own login5 bearer token (same idiom as SpClient.pm) -- NOT the
# server-to-client push (that direction is never sent from here, see the
# module header note below).
#
# D-12: the app can change this server-side value at any time. SpotOn writes
# (a) when the LMS setting is actually changed and (b) once per Soloist daemon
# start (quick 261112-ca5, reworked by R1; per start since GH #254):
# onDaemonReady re-opens the reconcile (Pending), the logged_in 0 -> 1 flank
# writes the wished level once and UNCONDITIONALLY -- also when the server
# already reads it, because the daemon takes the level only from the server
# push such a write triggers -- and soloistQualityVerifiedPaired (carrying the
# device id) with Pending 0 closes it until the next daemon start. A freshly
# started daemon plays the base level until a write's push reaches it, also
# when it was verified before (GH #254). This replaces a level chosen in the
# Spotify app once per daemon start (accepted by the user 2026-12-30); inside
# a daemon start this module does not fight the app (onDeliveredMismatch,
# outcome app_choice). D-13: the default is Automatic
# (level 0). D-14: a write is verified with a one-second read-back; a
# "rejected" answer (grpc-status != 0, an HTTP error code, or a read-back that
# differs from what was written) shows a notice and, ONLY on a settings change
# (not on the reconcile) and ONLY for a confirmed pairing, resets the supplying
# pref to the effective value (the reconcile counts the rejection instead and
# stops after RECONCILE_REJECT_CAP); an "unreachable" answer (no HTTP status at
# all, or a login5 mint failure) keeps the pref and retries on the next
# occasion; after the logged_in flank an "unreachable" write is also retried
# (WR-01), bounded: UNREACHABLE_RETRY_S waits, three attempts, one-shot timers,
# every request through SpClient->gate. D-15: the settings page states a change takes effect from the next
# track (not applied by this module -- Perl module logic only).
#
# Deliberately self-contained: no coupling to any other SpotOn playback
# control module -- Phase 84 relocates this file behind a backend
# abstraction by a plain move, no rewiring. Two-callback async only, same
# discipline as SpClient.pm's _doRequest.

use strict;
use warnings;

use File::Spec::Functions qw(catfile);
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Player::Client;
use Slim::Utils::Cache;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;
use Time::HiRes;

# ------------------------------------------------------------
# Constants
# ------------------------------------------------------------
use constant PLAYBACK_SETTINGS_URL =>
    'https://spclient.wg.spotify.com/playback-settings/spotify.playbacksettings.PlaybackSettingsService/';
use constant REQUEST_TIMEOUT      => 15;
use constant READBACK_DELAY_S     => 1;
use constant EFFECTIVE_TTL        => 300;
# ca5 reconcile: cap of rejected reconcile writes per device, settle and retry
# timing of the logged_in flank, stale limit of the serial queue.
use constant RECONCILE_REJECT_CAP => 3;
use constant LOGIN_SETTLE_S       => 3;
use constant LOGIN_RETRY_MAX      => 3;
use constant LOGIN_RETRY_S        => 5;
use constant RECONCILE_STALE_S    => 120;
# WR-01: bounded retry of a reconcile write that ended "unreachable" (429, login5
# throttle, 5xx, network) -- three one-shot attempts, no permanent timer. A
# 429-class failure (gate lock, login5 throttle) waits at least
# UNREACHABLE_RATE_MIN_S: the retry must not land inside the lock.
use constant UNREACHABLE_RETRY_S    => (60, 300, 900);
use constant UNREACHABLE_RATE_MIN_S => 300;
use constant FIELD_AUDIO_QUALITY  => 1;    # the settings-message field id identifying the AUDIO_QUALITY setting
use constant LEVEL_LOSSLESS       => 5;    # write 5 for Lossless -- never 6 (binary clamps 6->5 anyway)
use constant SUPPORTED_LEVELS     => (0, 2, 3, 4, 5);    # offered in Settings: Low(1) is never surfaced

# D-14 classification (review CR-01): a status carried in these sets is a
# TRANSIENT transport/auth condition -- "unreachable" (keep the pref, retry
# on the next occasion), never "rejected" (which resets the pref). Everything
# else in the semantic-refusal range (4xx HTTP not listed here; any grpc
# status not listed here) is a genuine "the server does not hold this value"
# answer.
my %TRANSIENT_HTTP = map { $_ => 1 } (401, 408, 429);
my %TRANSIENT_GRPC = map { $_ => 1 } (1, 4, 8, 13, 14, 16);    # CANCELLED, DEADLINE_EXCEEDED, RESOURCE_EXHAUSTED, INTERNAL, UNAVAILABLE, UNAUTHENTICATED

# Level -> i18n key (0..6; 1 and 6 are storable via a D-14 reset/app choice
# but never offered as a select option -- see SUPPORTED_LEVELS above).
my %LEVEL_STRING = (
    0 => 'PLUGIN_SPOTON_SOLOIST_QUALITY_AUTOMATIC',
    1 => 'PLUGIN_SPOTON_SOLOIST_QUALITY_LOW',
    2 => 'PLUGIN_SPOTON_SOLOIST_QUALITY_NORMAL',
    3 => 'PLUGIN_SPOTON_SOLOIST_QUALITY_HIGH',
    4 => 'PLUGIN_SPOTON_SOLOIST_QUALITY_VERY_HIGH',
    5 => 'PLUGIN_SPOTON_SOLOIST_QUALITY_LOSSLESS',
    6 => 'PLUGIN_SPOTON_SOLOIST_QUALITY_LOSSLESS_24',
);

my $log   = logger('plugin.spoton');
my $prefs = preferences('plugin.spoton');
# M5: cache version lives in Plugin.pm (single source of truth). Plugin.pm is
# always compiled first in production (this module is runtime-require'd).
my $cache = Slim::Utils::Cache->new('spoton', Plugins::SpotOn::Plugin::SPOTON_CACHE_VERSION());

# ca5: serial reconcile queue (one player at a time against the shared rate
# limit), per-mac flank retry budget, busy marker with a stale limit.
my @RECONCILE_QUEUE;
my %RECONCILE_QUEUED;
my %FLANK_RETRIES;
my %UNREACH_TRIES;    # mac -> retries of the unreachable write used so far (WR-01)
my %UNREACH_TIMER;    # mac -> the pending retry timer's callback (killable)
my $RECONCILE_BUSY_SINCE = 0;
my $RECONCILE_BUSY_MAC;
my $RECONCILE_GEN = 0;
my %HANDLED;    # 98-06: mac => 1 once the delivered-format net acted in this daemon start
my %GEN;        # 98-06: mac => daemon start counter (a read-back from an older start is stale)
my %NET_OPEN;   # GH #254: mac => daemon start counter whose flank write failed for good

# ============================================================
# Pure helpers
# ============================================================

# levels($class) -> arrayref of { value => N, string => 'PLUGIN_SPOTON_...' }
# for the levels this setting offers in the UI (SUPPORTED_LEVELS).
sub levels {
    my ($class) = @_;
    return [ map { { value => $_, string => $LEVEL_STRING{$_} } } (SUPPORTED_LEVELS) ];
}

# isValidLevel($class, $v) -> true only for a level this setting may WRITE.
sub isValidLevel {
    my ($class, $v) = @_;
    return 0 unless defined $v;
    return $v =~ /^(?:0|2|3|4|5)$/ ? 1 : 0;
}

# isStorableLevel($class, $v) -> true for anything a D-14 reset (or an
# app-side choice observed via read-back) may legitimately leave in a pref
# -- includes 1 (Low) and 6 (Lossless 24-bit) even though this module never
# WRITES either.
sub isStorableLevel {
    my ($class, $v) = @_;
    return 0 unless defined $v;
    return $v =~ /^[0-6]$/ ? 1 : 0;
}

# labelFor($class, $level) -> the i18n KEY for a level (never the rendered
# text -- this module has no Slim::Utils::Strings dependency by design;
# callers render via string($key)).
sub labelFor {
    my ($class, $level) = @_;
    return '' unless defined $level && exists $LEVEL_STRING{$level};
    return $LEVEL_STRING{$level};
}

# effectiveLevelForClient($class, $client) -> the level this module would
# currently write for $client: the client's own storable override first,
# else the storable global default, else 0 (Automatic, D-13).
sub effectiveLevelForClient {
    my ($class, $client) = @_;
    return 0 unless $client;

    my $clientStored = $prefs->client($client)->get('soloistQuality');
    if (defined $clientStored && $clientStored ne 'global' && $class->isStorableLevel($clientStored)) {
        return $clientStored;
    }

    my $globalStored = $prefs->get('soloistQuality');
    if (defined $globalStored && $class->isStorableLevel($globalStored)) {
        return $globalStored;
    }

    return 0;
}

# deviceIdForMac($class, $mac) -> the 36-char UUID this player's Soloist
# daemon wrote to its data dir (byte-identical to the app's own dealer id),
# or undef when the daemon has never started (no request is possible yet).
sub deviceIdForMac {
    my ($class, $mac) = @_;
    return undef unless $mac;

    require Plugins::SpotOn::Soloist;
    my $path = catfile(Plugins::SpotOn::Soloist::dataDirForClient($mac), '.device_id');
    return undef unless -f $path;

    open(my $fh, '<', $path) or return undef;
    my $id = <$fh>;
    close($fh);
    return undef unless defined $id;
    chomp $id;
    return undef unless $id =~ /^[0-9a-f]{8}-[0-9a-f-]{27}$/i;
    return $id;
}

# deviceNameForMac($class, $mac) -> the same display name DaemonManager
# gives this player's daemon (undef when the player is not currently known).
sub deviceNameForMac {
    my ($class, $mac) = @_;
    my $client = Slim::Player::Client::getClient($mac) or return undef;
    require Plugins::SpotOn::Unified::DaemonManager;
    return Plugins::SpotOn::Unified::DaemonManager->deviceNameForClient($client);
}

# ------------------------------------------------------------
# Wire encoders/decoder (live-verified 2026-09-25, spike 012a probe.pl) --
# pure, no network/side effects.
# ------------------------------------------------------------

sub _encodeRead {
    my ($class, $id, $name) = @_;
    require Plugins::SpotOn::API::ProtobufLite;
    # 79-43 (D-33 FULL-3 WR-02): the device name is a character string from LMS; its Latin-1 representation
    # ("K\x{fc}che" unflagged) is upgraded on a copy so encode_field sends it as UTF-8 like the flagged one.
    if (defined $name) { $name = "$name"; utf8::upgrade($name); }
    my $descriptor = Plugins::SpotOn::API::ProtobufLite::encode_field(1, 2, $id)
                    . Plugins::SpotOn::API::ProtobufLite::encode_field(2, 2, $name);
    return Plugins::SpotOn::API::ProtobufLite::encode_field(1, 2,
        Plugins::SpotOn::API::ProtobufLite::encode_field(1, 2, $descriptor));
}

sub _encodeWrite {
    my ($class, $id, $name, $level) = @_;
    require Plugins::SpotOn::API::ProtobufLite;
    if (defined $name) { $name = "$name"; utf8::upgrade($name); }   # 79-43: see _encodeRead
    my $descriptor = Plugins::SpotOn::API::ProtobufLite::encode_field(1, 2, $id)
                    . Plugins::SpotOn::API::ProtobufLite::encode_field(2, 2, $name);
    my $valueMsg   = Plugins::SpotOn::API::ProtobufLite::encode_field(1, 0, FIELD_AUDIO_QUALITY)
                    . Plugins::SpotOn::API::ProtobufLite::encode_field(2, 2,
                        Plugins::SpotOn::API::ProtobufLite::encode_field(3, 0, $level));
    return Plugins::SpotOn::API::ProtobufLite::encode_field(1, 2, $descriptor)
         . Plugins::SpotOn::API::ProtobufLite::encode_field(2, 2, $valueMsg);
}

sub _decodeLevel {
    my ($class, $content) = @_;
    require Plugins::SpotOn::API::ProtobufLite;

    my $top = Plugins::SpotOn::API::ProtobufLite::parse_fields($content);
    return undef unless $top;

    my $settingsMsg = Plugins::SpotOn::API::ProtobufLite::field_first($top, 2);
    return undef unless defined $settingsMsg;

    my $inner = Plugins::SpotOn::API::ProtobufLite::parse_fields($settingsMsg);
    return undef unless $inner;

    # WINDOWS #30 (W30): proto3 omits a scalar field on the wire when it
    # equals its type's default (here 0, Automatic) -- a settings message
    # that IS present but carries no field 1 is level 0, not a parse error.
    # The three undef guards above stay: no top-level parse, no settings
    # message at all (field 2 absent), and an unparseable settings message
    # remain parse errors -- only "settings message present, field 1 absent"
    # becomes 0.
    my $level = Plugins::SpotOn::API::ProtobufLite::field_first($inner, 1);
    return defined $level ? $level : 0;
}

# _classifyHttpError($class, $code) -- pure, no I/O. D-14 split (review
# CR-01): a defined HTTP status in the semantic 4xx range (400 <= code < 500)
# that is NOT one of %TRANSIENT_HTTP is a genuine refusal ('rejected'); a 5xx,
# a transient 4xx (401/408/429), or the absence of any status code at all is
# a transport/auth condition ('unreachable').
sub _classifyHttpError {
    my ($class, $code) = @_;
    if (defined $code && $code >= 400 && $code < 500 && !$TRANSIENT_HTTP{$code}) {
        return 'rejected';
    }
    return 'unreachable';
}

# _classifyGrpcStatus($class, $status) -- pure, no I/O. A grpc status in
# %TRANSIENT_GRPC (CANCELLED/DEADLINE_EXCEEDED/RESOURCE_EXHAUSTED/INTERNAL/
# UNAVAILABLE/UNAUTHENTICATED) is a transport/auth condition ('unreachable');
# every other non-zero status (e.g. INVALID_ARGUMENT/PERMISSION_DENIED/
# FAILED_PRECONDITION) is a genuine refusal ('rejected').
sub _classifyGrpcStatus {
    my ($class, $status) = @_;
    return $TRANSIENT_GRPC{$status} ? 'unreachable' : 'rejected';
}

# ============================================================
# Network primitive
# ============================================================

# _request($class, $method, $body, $cb) -- mints a login5 token for the
# active account, POSTs $body to spclient's PlaybackSettingsService/$method,
# and normalizes the outcome to exactly one of: $cb->($content) on a clean
# HTTP 200/grpc-status 0 answer, or $cb->(undef, { class => ... }) with class
# one of no_token | rejected | unreachable. 'rejected' means the server
# answered with a semantic refusal (D-14: reset the pref to the read-back
# value); 'unreachable' means a transient transport/auth condition -- no HTTP
# status, a 5xx/401/408/429, or a transient grpc status (D-14: keep the pref,
# retry). A login5 throttle (getToken detail throttled => 1 or code 429: the
# HTTP 429 and the protobuf TIMEOUT/TOO_MANY_ATTEMPTS/TRY_AGAIN_LATER answers,
# live or damped replay) is 'unreachable' too, because a throttle is transient
# and the user's authorization is fine (quick-261018-ife, WR-18), and so is a
# minting failure login5 marks transient (network, 5xx; R4 WR-02); every other
# token failure stays 'no_token'. Never logs the token, headers, or body -- method name + outcome
# class only (T-02-10 idiom).
#
# 79-61 (FULL-3 WR-03): every request passes SpClient's central gate (the
# shared concurrency cap and 429 key); a cached rate limit answers
# 'unreachable' without any HTTP, and a 429 from playback-settings is recorded
# in the shared key (SpClient->noteRateLimit).
sub _request {
    my ($class, $method, $body, $cb) = @_;

    require Plugins::SpotOn::API::SpClient;
    Plugins::SpotOn::API::SpClient->gate("playback-settings $method", sub {
        my ($release) = @_;
        $class->_requestUngated($method, $body, sub { $release->(); $cb->(@_); });
    }, sub {
        my ($why) = @_;
        main::INFOLOG && $log->info("Soloist::Quality: $method class=unreachable (spclient gate: $why)");
        $cb->(undef, { class => 'unreachable', http => 429, source => 'spclient_gate', reason => $why });
    });
}

sub _requestUngated {
    my ($class, $method, $body, $cb) = @_;

    require Plugins::SpotOn::API::Login5;
    my $accountId = $prefs->get('activeAccount') || '';
    my $called    = 0;

    Plugins::SpotOn::API::Login5->getToken($accountId, sub {
        my ($token, $reason, $detail) = @_;

        unless ($token) {
            return if $called++;
            if ($detail && ref $detail eq 'HASH' && ($detail->{throttled} || ($detail->{code} // 0) == 429)) {
                main::INFOLOG && $log->info("Soloist::Quality: $method class=unreachable (login5 throttle)");
                $cb->(undef, { class => 'unreachable', http => ($detail->{code} // undef), source => 'login5', reason => $reason });
                return;
            }
            # R4 WR-02: login5 itself marks a minting failure that is the network or a 5xx
            # (Login5.pm:343-348, detail->{transient}) as transient: nothing is wrong with
            # the user's authorization, so it is 'unreachable' like the throttle -- but with
            # its own source, so the 300 s minimum of a throttle does not apply (login5
            # damps an ordinary failed attempt for 15 s only). Directly after an LMS start
            # the token has to be minted first, i.e. exactly at the login flank.
            if ($detail && ref $detail eq 'HASH' && $detail->{transient}) {
                main::INFOLOG && $log->info("Soloist::Quality: $method class=unreachable (login5 transient)");
                $cb->(undef, { class => 'unreachable', source => 'login5_transient', reason => $reason });
                return;
            }
            main::INFOLOG && $log->info("Soloist::Quality: $method class=no_token");
            $cb->(undef, { class => 'no_token', reason => $reason });
            return;
        }

        my $url = PLAYBACK_SETTINGS_URL . $method;

        my $http = Slim::Networking::SimpleAsyncHTTP->new(
            sub {
                my $httpResp = shift;
                return if $called++;

                # G-83.3-1b: $httpResp IS the SimpleAsyncHTTP instance itself
                # (onBody:134 `$self->cb->( $self )`), not a wrapper carrying
                # a ->response accessor -- the gRPC trailers live on its own
                # ->headers (an HTTP::Headers, filled at onBody:113-115).
                my $headers     = $httpResp->headers;
                my $grpcStatus  = $headers ? $headers->header('grpc-status') : undef;
                my $grpcMessage = $headers ? $headers->header('grpc-message') : undef;
                my $grpcValid   = defined($grpcStatus) && $grpcStatus =~ /^\d+$/;

                if ($grpcValid && $grpcStatus != 0) {
                    my $grpcClass = $class->_classifyGrpcStatus($grpcStatus);
                    main::INFOLOG && $log->info("Soloist::Quality: $method class=$grpcClass (grpc $grpcStatus)");
                    $cb->(undef, {
                        class => $grpcClass,
                        grpc => $grpcStatus,
                        message => $grpcMessage,
                    });
                    return;
                }

                $cb->($httpResp->content // '');
            },
            sub {
                my ($httpResp, $error, $response) = @_;
                return if $called++;

                my $code = ($response && ref $response && $response->can('code'))
                    ? ($response->code || 0) : 0;
                if (!$code && $error && $error =~ /^(\d{3})\b/) {
                    $code = $1;
                }

                if (($code || 0) == 429) {
                    my $retryAfter = ($response && ref $response && $response->can('header'))
                        ? $response->header('Retry-After') : undef;
                    Plugins::SpotOn::API::SpClient->noteRateLimit($retryAfter);
                }

                my $httpClass = $class->_classifyHttpError($code || undef);
                main::INFOLOG && $log->info("Soloist::Quality: $method class=$httpClass (http " . ($code || 'none') . ")");
                $cb->(undef, { class => $httpClass, http => ($code || undef), error => $error });
            },
            { timeout => REQUEST_TIMEOUT },
        );

        # 79-43 (D-33 FULL-3 WR-02): a transport-layer die (HTTP::Message "content must be bytes", a socket
        # error raised synchronously) is classified as unreachable through the same once-only guard instead of
        # escaping into the daemon poll or the settings handler.
        eval {
            $http->post(
                $url,
                'Authorization'   => "Bearer $token",
                'Content-Type'    => 'application/x-protobuf',
                'Accept'          => 'application/x-protobuf',
                'Accept-Encoding' => 'identity',
                $body,
            );
            1;
        } or do {
            my $error = "$@";
            return if $called++;
            main::INFOLOG && $log->info("Soloist::Quality: $method class=unreachable (post died)");
            $cb->(undef, { class => 'unreachable', error => $error });
        };
    });
}

# ============================================================
# Read / write
# ============================================================

# read($class, $mac, $cb) -> $cb->($level, undef) or $cb->(undef, $err)
sub read {
    my ($class, $mac, $cb) = @_;

    my $id = $class->deviceIdForMac($mac);
    unless ($id) {
        $cb->(undef, { class => 'no_device_id' });
        return;
    }
    my $name = $class->deviceNameForMac($mac) || $mac;

    $class->_request('GetDeviceSettings', $class->_encodeRead($id, $name), sub {
        my ($content, $err) = @_;
        if ($err) {
            $cb->(undef, $err);
            return;
        }
        my $level = $class->_decodeLevel($content);
        unless (defined $level) {
            $cb->(undef, { class => 'parse_error' });
            return;
        }
        $cb->($level, undef);
    });
}

# write($class, $mac, $level, $cb) -> $cb->(1) or $cb->(undef, $err)
sub write {
    my ($class, $mac, $level, $cb) = @_;

    my $id = $class->deviceIdForMac($mac);
    unless ($id) {
        $cb->(undef, { class => 'no_device_id' });
        return;
    }
    my $name = $class->deviceNameForMac($mac) || $mac;

    $class->_request('WriteDeviceValue', $class->_encodeWrite($id, $name, $level), sub {
        my (undef, $err) = @_;
        if ($err) {
            $cb->(undef, $err);
            return;
        }
        $cb->(1);
    });
}

# ============================================================
# D-14 outcome handling (private)
# ============================================================

sub _storeEffectiveCache {
    my ($class, $mac, $level) = @_;
    (my $macClean = $mac || '') =~ s/://g;
    $cache->set("spoton_soloist_quality_effective_$macClean", { level => $level, checked_at => time() }, EFFECTIVE_TTL);
}

sub _setNotice {
    my ($class, $mac, $notice) = @_;
    (my $macClean = $mac || '') =~ s/://g;
    $cache->set("spoton_soloist_quality_notice_$macClean", $notice, 'never');
}

# clearNotice($class, $mac) -- cleared by the next successful verified write.
sub clearNotice {
    my ($class, $mac) = @_;
    (my $macClean = $mac || '') =~ s/://g;
    $cache->remove("spoton_soloist_quality_notice_$macClean");
}

sub noticeFor {
    my ($class, $mac) = @_;
    (my $macClean = $mac || '') =~ s/://g;
    return $cache->get("spoton_soloist_quality_notice_$macClean");
}

sub effectiveCached {
    my ($class, $mac) = @_;
    (my $macClean = $mac || '') =~ s/://g;
    return $cache->get("spoton_soloist_quality_effective_$macClean");
}

# refreshEffective($class, $mac) -- fire-and-forget async read into the
# effective cache (Settings.pm's first async-populated-param pattern).
sub refreshEffective {
    my ($class, $mac) = @_;
    $class->read($mac, sub {
        my ($level) = @_;
        $class->_storeEffectiveCache($mac, $level) if defined $level;
    });
}

sub _setScopePref {
    my ($class, $scope, $level) = @_;
    return unless $scope && ref $scope eq 'HASH';

    if (($scope->{kind} || '') eq 'client' && $scope->{client}) {
        $prefs->client($scope->{client})->set('soloistQuality', $level);
    }
    else {
        $prefs->set('soloistQuality', $level);
    }
}

# _pairedNow($class, $mac) -> 1 only when the pairing folder confirms a paired
# device at THIS moment, 0 when it is confirmed unpaired, undef when unknown.
# Only 1 counts as paired (CTX-3): an unregistered device must never write or
# tip a pref.
sub _pairedNow {
    my ($class, $mac) = @_;
    my $paired = eval {
        require Plugins::SpotOn::Soloist;
        Plugins::SpotOn::Soloist::isPairedForClient($mac);
    };
    return undef unless defined $paired;
    return $paired == 1 ? 1 : 0;
}

# _markInitialised($class, $mac) -- the server has answered AND an effective
# value is known. It is only a marker, WRITE-ONLY since ca5: no production code
# reads soloistQualityInitialised any more -- closing the reconcile is
# soloistQualityVerifiedPaired's job (_markVerified). It is still written so a
# downgrade to beta.9 (which reads it) keeps seeing an initialised player.
sub _markInitialised {
    my ($class, $mac) = @_;
    my $client = Slim::Player::Client::getClient($mac) or return;
    $prefs->client($client)->set('soloistQualityInitialised', 1);
}

# _loggedInNow($class, $mac) -> 1 only when this player's OWN Soloist daemon is
# alive and logged in at this moment, else 0 (fail closed). The daemon takes the
# quality only from the server push a write on a paired AND logged-in device
# triggers (spike, Rig 2026-11-12), so a write without that daemon reaches
# nobody. helperForClient falls back to the Sync master for a slave
# (DaemonManager.pm:3542-3549); that daemon is another player's, hence the MAC
# comparison.
# A failure INSIDE the lookup (a renamed accessor, another return format, a
# failing require) also answers 0, but is logged (R4 WR-01): the guard stops every
# write, so it must not do that in silence. A plain absence (no daemon) is a
# state, not a failure, and is not logged here. The names it reads are bound to
# the real classes by t/soloist/53.
sub _loggedInNow {
    my ($class, $mac) = @_;
    my $ok = eval {
        require Plugins::SpotOn::Unified::DaemonManager;
        my $h = Plugins::SpotOn::Unified::DaemonManager->helperForClient($mac);
        ($h && $h->alive && lc($h->mac // '') eq lc($mac // '') && $h->can('_ws') && $h->_ws
            && (($h->_ws->authState || {})->{logged_in})) ? 1 : 0;
    };
    if (my $err = $@) {
        $err =~ s/\s+\z//;
        $log->warn("Soloist::Quality: login state of " . ($mac // '?') . " unknown: $err");
    }
    return $ok ? 1 : 0;
}

# _markVerified($class, $mac, $level, $gen) -- the server holds the wanted level.
# Only when the device is confirmed paired at this moment AND its own daemon is
# logged in (the push reached it) AND no new daemon start happened since the
# write was sent ($gen, the %GEN value at send time; GH #254: the push went to
# the old daemon otherwise) the reconcile is closed (VerifiedPaired); otherwise
# it is noted (Pending); if the start moved, the run callback in _reconcileOne
# attempts again (99.1-06 A2-WR-1), else the next logged_in flank writes again
# (BL-01: the read-back says nothing about the daemon). $gen is required; a call
# without it never closes the reconcile (99.1-06 A2-IN-4).
sub _markVerified {
    my ($class, $mac, $level, $gen) = @_;
    $class->_storeEffectiveCache($mac, $level);
    $class->clearNotice($mac);
    $class->_markInitialised($mac);

    my $client = Slim::Player::Client::getClient($mac) or return;
    my $sameStart = defined $gen && ($GEN{$mac} // 0) == $gen;
    if ($sameStart && ($class->_pairedNow($mac) // 0) == 1 && $class->_loggedInNow($mac)) {
        # WR-07: the server value lives per DEVICE ID, so the flag carries it --
        # a new .device_id is a new device and is reconciled again.
        $prefs->client($client)->set('soloistQualityVerifiedPaired', $class->deviceIdForMac($mac) || 1);
        $prefs->client($client)->set('soloistQualityPending', 0);
        $prefs->client($client)->set('soloistQualityRejectCount', 0);
        $class->_cancelUnreachableRetry($mac);
        delete $NET_OPEN{$mac};
    }
    else {
        $prefs->client($client)->set('soloistQualityPending', 1);
    }
}

# _handleRejected($class, $mac, $wanted, $scope, $effective, $err, $opts) --
# D-14 "rejected": the server refused $wanted SEMANTICALLY AND a known
# effective level exists (a read-back, or a fresh read after a semantic
# HTTP/grpc refusal). $effective undefined means the refusal could not be
# corrected -- there is nothing to reset to -- so this delegates to
# _handleUnreachable: keep the pref, mark pending (T-83.3-31); on the reconcile
# path the refusal is still counted against the cap (WR-04).
# ca5 (CTX-4/W3): the pref is reset to $effective ONLY on a non-reconcile path
# AND when the device is confirmed paired; an unconfirmed device must never tip
# the global wish. Every other case keeps the pref and marks pending. The
# reconcile path additionally counts the rejection (cap per device). A
# rejection never closes the reconcile.
sub _handleRejected {
    my ($class, $mac, $wanted, $scope, $effective, $err, $opts) = @_;

    unless (defined $effective) {
        # WR-04: a refused write whose read-back failed too is still a refusal --
        # on the reconcile path it counts against the cap (else every flank writes
        # again without limit). Without an effective value there is nothing to
        # say "rejected" about, so the notice is the plain unreachable one.
        if ($opts && $opts->{reconcile} && (my $client = Slim::Player::Client::getClient($mac))) {
            my $count = $prefs->client($client)->get('soloistQualityRejectCount') || 0;
            $prefs->client($client)->set('soloistQualityRejectCount', $count + 1);
        }
        my %e = %{ $err || {} };
        $e{class} = 'unreachable' if !$e{class} || $e{class} eq 'rejected';
        $class->_handleUnreachable($mac, \%e);
        return;
    }

    my $reconcile = ($opts && $opts->{reconcile}) ? 1 : 0;
    my $client    = Slim::Player::Client::getClient($mac);
    my $didReset  = (!$reconcile && ($class->_pairedNow($mac) // 0) == 1) ? 1 : 0;

    if ($didReset) {
        $class->_setScopePref($scope, $effective);
    }
    elsif ($client) {
        $prefs->client($client)->set('soloistQualityPending', 1);
    }
    if ($reconcile && $client) {
        my $count = $prefs->client($client)->get('soloistQualityRejectCount') || 0;
        $prefs->client($client)->set('soloistQualityRejectCount', $count + 1);
    }

    $class->_storeEffectiveCache($mac, $effective);
    # WR-03: the notice says whether the pref really was reset, so the text
    # never claims a reset that did not happen.
    $class->_setNotice($mac, { kind => 'rejected', wanted => $wanted, effective => $effective,
                               reset => $didReset, at => time() });
}

# _handleUnreachable($class, $mac, $err) -- D-14 "unreachable"/no_token: no
# server answer at all. Keep the pref, mark pending so the next occasion
# (next change, or next daemon start) retries.
sub _handleUnreachable {
    my ($class, $mac, $err) = @_;

    my $kind = ($err && $err->{class}) || 'unreachable';
    if (my $client = Slim::Player::Client::getClient($mac)) {
        $prefs->client($client)->set('soloistQualityPending', 1);
    }
    $class->_setNotice($mac, { kind => $kind, at => time() });
}

# _writeAndVerify($class, $mac, $level, $scope, $cb, $opts) -- write, then a
# READBACK_DELAY_S read-back to classify the D-14 outcome. $scope names the
# pref this $level came from ({ kind => 'global' } or { kind => 'client',
# client => $c }), so a rejection can be corrected at the source. $opts is
# forwarded to _handleRejected ({ reconcile => 1 }: reset no pref, count it).
sub _writeAndVerify {
    my ($class, $mac, $level, $scope, $cb, $opts) = @_;

    my $gen = $GEN{$mac} // 0;    # GH #254: the daemon start this write goes to
    $class->write($mac, $level, sub {
        my ($ok, $err) = @_;

        unless ($ok) {
            if ($err && ($err->{class} || '') eq 'rejected') {
                # The write was refused semantically (transient codes never
                # reach this branch -- Task 1's classifier already routes
                # them to 'unreachable'). Only a successful read-back can
                # supply the value to reset to; a fresh read discovers the
                # effective level the server actually holds.
                $class->read($mac, sub {
                    my ($readLevel, $readErr) = @_;
                    $class->_handleRejected($mac, $level, $scope, $readLevel, $readErr, $opts);
                    if (defined $readLevel) {
                        $cb->(1) if $cb;
                    }
                    else {
                        $cb->(0, $readErr) if $cb;
                    }
                });
                return;
            }
            $class->_handleUnreachable($mac, $err);
            $cb->(0, $err) if $cb;
            return;
        }

        Slim::Utils::Timers::setTimer($class, Time::HiRes::time() + READBACK_DELAY_S, sub {
            $class->read($mac, sub {
                my ($readLevel, $readErr) = @_;

                if (defined $readLevel && $readLevel == $level) {
                    $class->_markVerified($mac, $readLevel, $gen);
                    $cb->(1) if $cb;
                    return;
                }

                if (defined $readLevel) {
                    # The write succeeded but the read-back differs -- a
                    # known effective value, so this is a genuine D-14
                    # rejection (symmetric with the rejected-write branch
                    # above: only a defined effective level reaches
                    # _handleRejected).
                    $class->_handleRejected($mac, $level, $scope, $readLevel, undef, $opts);
                    $cb->(1) if $cb;
                    return;
                }

                # No effective value could be read at all -- unreachable,
                # same as an undefined read-back in the rejected-write
                # branch above.
                $class->_handleUnreachable($mac, $readErr);
                $cb->(0, $readErr) if $cb;
            });
        });
    });
}

# ============================================================
# Entry points
# ============================================================

# applyChange($class, scope => 'global'|'client', client => $c, level => N)
# -- called only from a change-detect guard in a save handler (Settings.pm /
# Settings/Player.pm), never blocking the handler (async only).
sub applyChange {
    my ($class, %o) = @_;

    my $scopeKind = $o{scope} || 'global';
    my $level     = $o{level};
    return unless $class->isValidLevel($level) || $class->isStorableLevel($level);

    if ($scopeKind eq 'client' && $o{client}) {
        my $client = $o{client};
        my $mac    = $client->id;
        return unless $class->deviceIdForMac($mac);    # first-start hook will write once it exists
        $prefs->client($client)->set('soloistQualityRejectCount', 0);
        # 99.1-06 A2-IN-2: a settings change is a new occasion; while it is
        # pending the delivered-format net stays neutral (a verified write closes
        # it as before).
        delete $NET_OPEN{$mac};
        $class->_writeAndVerify($mac, $level, { kind => 'client', client => $client });
        return;
    }

    my @macs;
    my %online;
    for my $c (Slim::Player::Client::clients()) {
        $online{ $c->id } = 1;
        my $stored = $prefs->client($c)->get('soloistQuality');
        next if defined $stored && $stored ne 'global';    # this player has its own override

        my $mac = $c->id;
        next unless $class->deviceIdForMac($mac);          # first-start hook will write once it exists

        $prefs->client($c)->set('soloistQualityRejectCount', 0);
        delete $NET_OPEN{$mac};
        push @macs, $mac;
    }

    # ca5 (CTX-5): a player that is not connected cannot be written now. Mark
    # every stored player without an own level pending, so its next start or
    # login flank reconciles it. An own level (0 = Automatic included) stays.
    eval {
        for my $cp ($prefs->allClients) {
            my $id = $cp && $cp->{clientid};
            next if !defined $id || $online{$id};
            my $own = $cp->get('soloistQuality');
            next if defined $own && $own ne 'global';
            $cp->set('soloistQualityPending', 1);
            $cp->set('soloistQualityRejectCount', 0);
        }
        1;
    } or do {
        $log->warn("Soloist::Quality: offline pending marking failed: $@");
    };
    # 79-61 (FULL-3 WR-03): one player at a time -- the next write starts
    # when the previous write-and-verify has finished, instead of a burst of
    # one write (plus read-backs) per player against the shared rate limit.
    $class->_applyGlobalSerial($level, @macs);
}

sub _applyGlobalSerial {
    my ($class, $level, @macs) = @_;
    my $mac = shift @macs;
    return unless defined $mac;
    $class->_writeAndVerify($mac, $level, { kind => 'global' }, sub {
        $class->_applyGlobalSerial($level, @macs);
    });
}

# _needsReconcile($class, $client) -- does this player still need the
# reconcile write? Not once it is verified paired FOR ITS CURRENT DEVICE ID and
# nothing is pending (a flag without the current id, e.g. the 1 an interim build
# stored, counts as open); not once the rejection cap is reached. Since GH #254
# onDaemonReady sets Pending at every daemon start, so the first condition only
# closes repeated flanks inside one daemon start.
sub _needsReconcile {
    my ($class, $client) = @_;

    my $verified = $prefs->client($client)->get('soloistQualityVerifiedPaired');
    my $deviceId = $class->deviceIdForMac($client->id);
    my $sameDevice = (defined $verified && length $verified && defined $deviceId && $verified eq $deviceId) ? 1 : 0;
    my $pending    = $prefs->client($client)->get('soloistQualityPending') ? 1 : 0;
    return 0 if $sameDevice && !$pending;    # ca5 gate: verified_paired

    my $rejects = $prefs->client($client)->get('soloistQualityRejectCount') || 0;
    if ($rejects >= RECONCILE_REJECT_CAP) {
        main::INFOLOG && $log->is_info && $log->info(
            "SpotOn quality reconcile (mac=" . ($client->id // '?') . "): cap reached ($rejects), no request"
        );
        return 0;
    }
    return 1;
}

# onDeliveredMismatch($class, $mac) -- 98-06 (HARD-04, D-05, D-19): FormatGuard saw
# FORMAT_STREAK_N titles in a row delivered below this player's setting. Once per
# daemon start per player, and only when the server still holds OUR level:
#   - our wanted level is one this module never writes (1, 6; isValidLevel) -> nothing
#     is read or written (outcome=not_writable)
#   - the daemon is not logged in -> nothing (not_logged_in)
#   - read-back failed or unparsable -> nothing written (no_readback)
#   - the player left while the read-back was on its way -> nothing (player_gone)
#   - the setting changed while the read-back was on its way -> nothing written,
#     whatever the answer holds (setting_changed); the change wrote itself
#     (98-11 A2-WR-1, RR1-IN-2)
#   - read-back differs -> the user chose it in the Spotify app: logged, nothing
#     written (app_choice)
#   - read-back equals the wanted level -> ONE re-push through _writeAndVerify with
#     { reconcile => 1 } (a rejection resets no pref) (outcome=rewrite)
# The read and the write go through read/_writeAndVerify, i.e. SpClient->gate (D-07);
# the Soloist prefs file is not touched (97.1 D-20). No message on the player (D-05).
# A read-back that arrives after a new daemon start (generation changed) writes nothing.
sub onDeliveredMismatch {
    my ($class, $mac) = @_;
    return unless defined $mac && length $mac;
    return if $HANDLED{$mac}++;    # once per daemon start

    my $outcome = sub {
        my ($what, $readback) = @_;
        main::INFOLOG && $log->is_info && $log->info(
            "SpotOn Soloist delivered format read-back: mac=$mac outcome=$what readback=" . (defined $readback ? $readback : 'none')
        );
    };

    my $client = Slim::Player::Client::getClient($mac);
    my $wanted = $client ? $class->effectiveLevelForClient($client) : undef;
    unless ($client && $class->isValidLevel($wanted)) {
        $outcome->('not_writable');
        return;
    }
    unless ($class->_loggedInNow($mac)) {
        $outcome->('not_logged_in');
        return;
    }

    my $gen = $GEN{$mac} // 0;

    $class->read($mac, sub {
        my ($level, $err) = @_;
        return if ($GEN{$mac} // 0) != $gen;    # a new daemon start since: stale reply

        unless (defined $level) {
            $outcome->('no_readback');
            return;
        }
        my $label = $class->labelFor($level) || 'unknown';
        # 98-11 (A2-WR-1, RR1-IN-2): the read can take seconds. Look at the player
        # and its setting again before judging the answer: a level saved meanwhile
        # is never overwritten and never blamed on the Spotify app.
        my $now = Slim::Player::Client::getClient($mac);
        unless ($now) {
            $outcome->('player_gone', $label);
            return;
        }
        unless ($class->effectiveLevelForClient($now) == $wanted) {
            $outcome->('setting_changed', $label);
            return;
        }
        unless ($level == $wanted) {
            $outcome->('app_choice', $label);
            return;
        }
        # the scope that holds the level now
        my $own   = $prefs->client($now)->get('soloistQuality');
        my $scope = (defined $own && $own ne 'global' && $class->isStorableLevel($own))
            ? { kind => 'client', client => $now }
            : { kind => 'global' };
        $outcome->('rewrite', $label);
        $class->_writeAndVerify($mac, $wanted, $scope, sub { }, { reconcile => 1 });
    });
}

# onDaemonReady($class, $mac) -- called once per daemon start from
# SoloistDaemon's on_found. R1 (quick 261112-ca5 rework): the daemon is not
# logged in at this point, so this occasion posts NOTHING -- a write before the
# login never reaches the daemon (it takes the level only from the server push
# a write on a paired, logged-in device triggers). It re-opens the reconcile on
# every daemon start (GH #254), also for a player verified before, by noting it
# as Pending; the logged_in flank (onLoginFlank) does the work.
sub onDaemonReady {
    my ($class, $mac) = @_;

    return unless (($prefs->get('backend') || 'librespot') eq 'soloist');

    # 98-06 (HARD-04): a new daemon start is a new occasion for the delivered-format
    # safety net: forget the streak and the once-guard, and invalidate a read-back
    # still on its way from the old start. Before any early return below.
    $GEN{$mac}++;
    delete $HANDLED{$mac};
    eval {
        require Plugins::SpotOn::Soloist::FormatGuard;
        Plugins::SpotOn::Soloist::FormatGuard->reset($mac);
        1;
    } or $log->warn("Soloist::Quality: FormatGuard reset failed: " . ($@ // 'unknown'));

    my $client = Slim::Player::Client::getClient($mac) or return;
    $prefs->client($client)->set('soloistQualityPending', 1);
}

# onLoginFlank($class, $mac) -- the one occasion that writes: the daemon's
# logged_in went 0 -> 1 (SoloistWS), right after a pairing or on a start of an
# already paired daemon. It writes once per daemon start (GH #254): the verified
# write closes later flanks of the same start. The pairing folder may lag behind
# the flank, so wait LOGIN_SETTLE_S, and a result "still unpaired" is retried up
# to LOGIN_RETRY_MAX times, LOGIN_RETRY_S apart (no permanent timer).
sub onLoginFlank {
    my ($class, $mac) = @_;

    return unless (($prefs->get('backend') || 'librespot') eq 'soloist');

    my $client = Slim::Player::Client::getClient($mac) or return;
    return unless $class->_needsReconcile($client);

    $FLANK_RETRIES{$mac} = LOGIN_RETRY_MAX;
    $class->_cancelUnreachableRetry($mac);    # a new flank is a new occasion with a fresh budget
    delete $NET_OPEN{$mac};
    Slim::Utils::Timers::setTimer($class, Time::HiRes::time() + LOGIN_SETTLE_S, sub {
        $class->_attemptReconcile($mac);
    });
}

# netOpen($class, $mac) -- GH #254: the flank write of this daemon start failed
# and no retry is left. Pending stays set (the next flank writes again), but
# FormatGuard judges titles again, so its read-back/rewrite can still rescue the
# player in this start.
sub netOpen {
    my ($class, $mac) = @_;
    return (defined $NET_OPEN{$mac} && $NET_OPEN{$mac} == ($GEN{$mac} // 0)) ? 1 : 0;
}

# 96.4 CROSSFADE_BEGIN
# D-16 / D-06 route (2), GH #245: the Spotify account's Crossfade setting. Up to
# 4.2.0-beta.8 titles from SpotOn's menus ended about 10 s early with it on; that
# was SpotOn's own D-34 skip, fixed in 97.1, and Soloist now crossfades as set.
# SpotOn only READS the account state here (never writes it, D-06) for an INFO
# line on each change and the diagnostic report (97.1-14 D-16: the settings
# notice and the WARN are gone).
#
# Read: GetSettingsDeviceSelection, body = field 2 (packed ids 9,10,11) + field
# 5 = 1 (the bytes of tools/vm-rig/usersettings-read.pl). Answer: user_settings is
# field 3, crossfade is field 10 inside it (1 = on; present-but-absent or 0 =
# off, proto3 default omission like W30); field 11 (the duration, default 5000)
# alone never reads on (Pitfall 2). Anything else is unknown.
#
# Rate (P-01): through _request, i.e. SpClient->gate. One read per account per
# CROSSFADE_TTL; one request serves every player flanking at once (in-flight
# guard); a failed or unknown read is not repeated for CROSSFADE_FAIL_TTL, equal
# to UNREACHABLE_RATE_MIN_S so a 429-class failure is never retried inside the
# lock, whoever asks (login flank or settings render).
use constant CROSSFADE_TTL      => 600;
use constant CROSSFADE_FAIL_TTL => 300;
use constant CROSSFADE_STALE_S  => 120;    # an in-flight read whose answer never came is released after this
# 97.1-02 D-03: the diagnostic report reads the account value fresh (through checkCrossfade, i.e. SpClient->gate) when
# the stored one is older than this; a younger value causes no request.
use constant CROSSFADE_REPORT_REFRESH_S => 86400;

my %CROSSFADE_INFLIGHT;    # account => start time of the read in flight
my %CROSSFADE_FAIL_AT;     # account => time of the last failed or unknown attempt
my %CROSSFADE_LAST;        # account => last state read (on|off), for the once-per-change log lines
my %CROSSFADE_WAITERS;     # account => [ done callbacks waiting for the read in flight ] (97.1-02 D-03a)

sub _resetCrossfade {
    %CROSSFADE_INFLIGHT = ();
    %CROSSFADE_FAIL_AT  = ();
    %CROSSFADE_LAST     = ();
    %CROSSFADE_WAITERS  = ();
}

sub _encodeUserSettingsRead {
    require Plugins::SpotOn::API::ProtobufLite;
    return Plugins::SpotOn::API::ProtobufLite::encode_field(2, 2, pack('C*', 9, 10, 11))
         . Plugins::SpotOn::API::ProtobufLite::encode_field(5, 0, 1);
}

# _decodeCrossfade($class, $content) -> 'on' | 'off' | 'unknown'. Pure.
sub _decodeCrossfade {
    my ($class, $content) = @_;
    require Plugins::SpotOn::API::ProtobufLite;

    my $top = Plugins::SpotOn::API::ProtobufLite::parse_fields($content);
    return 'unknown' unless $top;

    my $settings = Plugins::SpotOn::API::ProtobufLite::field_first($top, 3);
    return 'unknown' unless defined $settings;

    my $inner = Plugins::SpotOn::API::ProtobufLite::parse_fields($settings);
    return 'unknown' unless $inner;

    my $value = Plugins::SpotOn::API::ProtobufLite::field_first($inner, 10);
    return 'off' unless defined $value;    # proto3 omits a default (false) field
    return 'unknown' unless $value =~ /^\d+$/;
    return 'on'  if $value == 1;
    return 'off' if $value == 0;
    return 'unknown';
}

sub _crossfadeKey {
    my ($class, $account) = @_;
    return 'spoton_soloist_crossfade_' . ($account // '');
}

# _crossfadeEntry($class) -> the cached read of the active account ({ state, at }) or undef.
sub _crossfadeEntry {
    my ($class) = @_;
    my $entry = $cache->get($class->_crossfadeKey($prefs->get('activeAccount') || ''));
    return (ref $entry eq 'HASH' && defined $entry->{state} && defined $entry->{at}) ? $entry : undef;
}

# crossfadeState($class) -> 'on' | 'off' of the active account: the LAST READ state, whatever its age (undef when
# the account was never read, or only failed or unknown). 96.4-09 WR-03 (Fable review): the settings notice and the
# diagnostic line show this, so a page opened more than CROSSFADE_TTL after the login flank still shows what was read;
# the age only decides whether to read again (crossfadeFresh).
sub crossfadeState {
    my ($class) = @_;
    my $entry = $class->_crossfadeEntry or return undef;
    return $entry->{state};
}

# crossfadeAgeS($class) -> whole seconds since the active account's crossfade state was last read, undef when it was
# never read (or only failed or unknown). 97.1-02 D-03a: the diagnostic line shows this beside the state, so a value
# days old is told apart from a fresh one. The cache keeps the entry without expiry (see the write in checkCrossfade),
# so the age can grow past CROSSFADE_REPORT_REFRESH_S and the stale value is still shown instead of 'unknown'.
sub crossfadeAgeS {
    my ($class) = @_;
    my $entry = $class->_crossfadeEntry or return undef;
    my $age = int(Time::HiRes::time() - $entry->{at});
    return $age < 0 ? 0 : $age;
}

# crossfadeFresh($class) -> 1 while the last read is younger than CROSSFADE_TTL, else 0.
sub crossfadeFresh {
    my ($class) = @_;
    my $entry = $class->_crossfadeEntry or return 0;
    return (Time::HiRes::time() - $entry->{at} < CROSSFADE_TTL) ? 1 : 0;
}

# checkCrossfade($class, $mac, $done) -- read of the account's crossfade state
# (login flank, settings render, diagnostic report). Reads nothing unless the
# backend is Soloist, the cached state is older than CROSSFADE_TTL, no read of
# this account is in flight and the last failed or unknown attempt is older than
# CROSSFADE_FAIL_TTL.
#
# 97.1-02 D-03a: $done is an optional code ref, called EXACTLY ONCE on every path
# - not Soloist, fresh, failure lock, answer, error, gate refusal, and for a
# caller that joins the read in flight. It runs after the state, cache and log
# lines of the read are written, so inside $done crossfadeState and crossfadeAgeS
# already show the result. Callers without $done (login flank, settings render)
# behave as before. P-01: one request per account whoever waits - a second
# caller is queued behind the read in flight, never sends a request of its own.
sub checkCrossfade {
    my ($class, $mac, $done) = @_;

    unless (($prefs->get('backend') || 'librespot') eq 'soloist') {
        $done->() if $done;
        return;
    }

    my $account = $prefs->get('activeAccount') || '';
    my $now     = Time::HiRes::time();

    if ($class->crossfadeFresh) {
        $done->() if $done;
        return;
    }
    if (defined $CROSSFADE_INFLIGHT{$account} && $now - $CROSSFADE_INFLIGHT{$account} < CROSSFADE_STALE_S) {
        push @{ $CROSSFADE_WAITERS{$account} }, $done if $done;  # join the read in flight
        return;
    }
    if (defined $CROSSFADE_FAIL_AT{$account} && $now - $CROSSFADE_FAIL_AT{$account} < CROSSFADE_FAIL_TTL) {
        $done->() if $done;
        return;
    }

    $CROSSFADE_INFLIGHT{$account} = $now;
    $CROSSFADE_FAIL_AT{$account}  = $now;    # the attempt stamp; a successful answer clears it
    # The waiters of a stale, replaced read stay in the list: this read answers them as well.
    push @{ $CROSSFADE_WAITERS{$account} }, $done if $done;

    # Each waiting callback runs inside eval: a dying one is logged and does not stop the others.
    my $drain = sub {
        my $waiters = delete $CROSSFADE_WAITERS{$account} or return;
        for my $cb (@$waiters) {
            eval { $cb->(); 1 } or $log->warn('Spotify account crossfade: a waiting callback died: ' . ($@ // 'unknown'));
        }
    };

    my $failed = sub {
        my ($why) = @_;
        delete $CROSSFADE_INFLIGHT{$account};
        $CROSSFADE_FAIL_AT{$account} = Time::HiRes::time();
        main::INFOLOG && $log->info("Spotify account crossfade: read failed ($why)");
        $drain->();
    };

    my $answer = sub {
        my ($content, $err) = @_;
        if ($err) {
            $failed->($err->{class} || 'error');
            return;
        }
        my $state = $class->_decodeCrossfade($content);
        if ($state eq 'unknown') {
            $failed->('unknown_answer');
            return;
        }

        delete $CROSSFADE_INFLIGHT{$account};
        delete $CROSSFADE_FAIL_AT{$account};
        $cache->set($class->_crossfadeKey($account), { state => $state, at => Time::HiRes::time() }, 'never');    # 97.1-02 D-03a: without expiry, the report shows a stale value with its age

        my $last = $CROSSFADE_LAST{$account} // '';
        $CROSSFADE_LAST{$account} = $state;
        if ($state eq 'on' && $last ne 'on') {
            # 97.1-14 D-16 (user: remove): an INFO like the change back; no WARN any more - the early fade-out it named
            # was SpotOn's own D-34 forward, fixed in 97.1. The state stays for the diagnostic report (D-03).
            main::INFOLOG && $log->info('Spotify account crossfade: on');
        }
        elsif ($state eq 'off' && $last eq 'on') {
            main::INFOLOG && $log->info('Spotify account crossfade: off');
        }
        $drain->();
    };

    eval {
        $class->_request('GetSettingsDeviceSelection', $class->_encodeUserSettingsRead, $answer);
        1;
    } or do {
        $failed->('died');
    };
    return;
}
# 96.4 CROSSFADE_END

# _attemptReconcile($class, $mac) -- queue one reconcile attempt, unless the
# player is gone, the backend changed, the reconcile closed meanwhile, or the
# player has no logged-in daemon of its own any more (a write would reach
# nobody; the next flank writes -- BL-01); then the flank's retry budgets are
# dropped as well (they must not be inherited by a later run of the same player).
sub _attemptReconcile {
    my ($class, $mac) = @_;

    my $client = Slim::Player::Client::getClient($mac);
    my $applies = $client
        && (($prefs->get('backend') || 'librespot') eq 'soloist')
        && $class->_needsReconcile($client);
    my $loggedIn = $applies ? $class->_loggedInNow($mac) : 0;
    if (!$applies || !$loggedIn) {
        # R4 WR-01: an attempt that is dropped ONLY for want of a login is the one
        # that would otherwise leave no trace at all (0 requests, 0 lines).
        $class->_logReconcile($mac, undef, undef, 'skipped_no_login') if $applies;
        delete $FLANK_RETRIES{$mac};
        $class->_cancelUnreachableRetry($mac);
        return;
    }
    $class->_enqueueReconcile($mac);
}

# _scheduleUnreachableRetry($class, $mac, $err) -- WR-01: a reconcile write that
# ended "unreachable" (and only that: a rejection is the cap's business, a missing
# token or device id is not transient) gets at most UNREACHABLE_RETRY_S attempts,
# one one-shot timer at a time. _attemptReconcile re-checks player, backend, need
# and login, so a retry that no longer applies simply ends. True when a retry
# was queued.
sub _scheduleUnreachableRetry {
    my ($class, $mac, $err) = @_;

    return unless $err && ($err->{class} || '') eq 'unreachable';

    my @wait = (UNREACHABLE_RETRY_S);
    my $n    = $UNREACH_TRIES{$mac} // 0;
    return if $n >= @wait;
    $UNREACH_TRIES{$mac} = $n + 1;

    my $delay = $wait[$n];
    if ((($err->{http} // 0) == 429 || ($err->{source} // '') eq 'login5') && $delay < UNREACHABLE_RATE_MIN_S) {
        $delay = UNREACHABLE_RATE_MIN_S;
    }

    $class->_killUnreachableTimer($mac);
    my $cb = sub {
        delete $UNREACH_TIMER{$mac};
        $class->_attemptReconcile($mac);
    };
    $UNREACH_TIMER{$mac} = $cb;
    Slim::Utils::Timers::setTimer($class, Time::HiRes::time() + $delay, $cb);
    return 1;    # a retry is queued
}

sub _killUnreachableTimer {
    my ($class, $mac) = @_;
    if (my $t = delete $UNREACH_TIMER{$mac}) {
        Slim::Utils::Timers::killTimers($class, $t);
    }
}

sub _cancelUnreachableRetry {
    my ($class, $mac) = @_;
    delete $UNREACH_TRIES{$mac};
    $class->_killUnreachableTimer($mac);
}

# _expireStaleReconcile($class) -- a run that never reported back (a lost
# answer, a swallowed die) must not block the queue for good (WR-01): after
# RECONCILE_STALE_S the busy marker is dropped, the player's dedupe mark with
# it, and the abandoned run's generation is void, so its late answer cannot
# touch the queue any more. Called BEFORE the dedupe mark is consulted -- the
# mark of the stuck player itself would otherwise hide the stale run for good.
sub _expireStaleReconcile {
    my ($class) = @_;

    return unless $RECONCILE_BUSY_SINCE;
    return if (Time::HiRes::time() - $RECONCILE_BUSY_SINCE) < RECONCILE_STALE_S;

    $log->warn("Soloist::Quality: reconcile of " . ($RECONCILE_BUSY_MAC // '?') . " did not finish in "
        . RECONCILE_STALE_S . "s, moving on");
    delete $RECONCILE_QUEUED{$RECONCILE_BUSY_MAC} if defined $RECONCILE_BUSY_MAC;
    $RECONCILE_BUSY_SINCE = 0;
    $RECONCILE_BUSY_MAC   = undef;
    $RECONCILE_GEN++;    # the late callback of the abandoned run is void from now on
}

sub _enqueueReconcile {
    my ($class, $mac) = @_;

    $class->_expireStaleReconcile;
    unless ($RECONCILE_QUEUED{$mac}) {
        push @RECONCILE_QUEUE, $mac;
        $RECONCILE_QUEUED{$mac} = 1;
    }
    $class->_drainReconcile;
}

sub _drainReconcile {
    my ($class) = @_;

    $class->_expireStaleReconcile;
    return if $RECONCILE_BUSY_SINCE;

    my $mac = shift @RECONCILE_QUEUE;
    return unless defined $mac;

    $RECONCILE_BUSY_SINCE = Time::HiRes::time();
    $RECONCILE_BUSY_MAC   = $mac;
    my $gen      = ++$RECONCILE_GEN;
    my $finished = 0;

    my $finish = sub {
        return if $finished++;
        return if $gen != $RECONCILE_GEN;    # a stale run finishing late must not touch the queue
        delete $RECONCILE_QUEUED{$mac};
        $RECONCILE_BUSY_SINCE = 0;
        $RECONCILE_BUSY_MAC   = undef;
        $class->_drainReconcile;
    };

    # A synchronous die inside the run (a name lookup, a stub) must free the
    # queue at once instead of after RECONCILE_STALE_S.
    eval { $class->_reconcileOne($mac, $finish); 1 } or do {
        $log->warn("Soloist::Quality: reconcile of $mac died: $@");
        $finish->();
    };
}

# Test hook: the flank retry budget left for a player (undef = none).
sub _flankRetriesFor { return $FLANK_RETRIES{ $_[1] } }

# Test hook: the unreachable retries a player has used so far (undef = none).
sub _unreachableTriesFor { return $UNREACH_TRIES{ $_[1] } }

# Test hook: forget queue, busy marker, flank retries and unreachable retries.
sub _resetReconcileQueue {
    @RECONCILE_QUEUE      = ();
    %RECONCILE_QUEUED     = ();
    %FLANK_RETRIES        = ();
    %UNREACH_TRIES        = ();
    %UNREACH_TIMER        = ();
    %NET_OPEN             = ();
    $RECONCILE_BUSY_SINCE = 0;
    $RECONCILE_BUSY_MAC   = undef;
    $RECONCILE_GEN++;    # a callback of the forgotten run is stale from now on
}

sub _logReconcile {
    my ($class, $mac, $wanted, $paired, $action) = @_;
    main::INFOLOG && $log->is_info && $log->info(sprintf(
        'SpotOn quality reconcile (mac=%s): wanted=%s paired=%s -> %s',
        $mac, defined $wanted ? $wanted : '?',
        defined $paired ? $paired : 'unknown', $action
    ));
}

# _reconcileOne($class, $mac, $done) -- R1: no read first. Only a device that
# is confirmed paired and whose own daemon is logged in (re-checked here at
# dequeue, because a queue wait can outlast a daemon restart) gets the wished
# level written ONCE UNCONDITIONALLY, also when the server already reads it (the
# daemon takes the level only from the push such a write triggers), read-back
# verified by _writeAndVerify. An unconfirmed pairing posts nothing, only
# Pending. A write that ends "unreachable" is retried, bounded
# (_scheduleUnreachableRetry). $done runs exactly once per branch.
sub _reconcileOne {
    my ($class, $mac, $done) = @_;

    my $client = Slim::Player::Client::getClient($mac);
    unless ($client) {
        delete $FLANK_RETRIES{$mac};
        $done->();
        return;
    }
    # Re-check at dequeue time: an earlier run may have closed it meanwhile.
    unless ($class->_needsReconcile($client)) {
        delete $FLANK_RETRIES{$mac};
        $done->();
        return;
    }

    my $paired = $class->_pairedNow($mac);
    unless (defined $paired && $paired == 1) {
        $prefs->client($client)->set('soloistQualityPending', 1);
        $class->_logReconcile($mac, undef, $paired, 'deferred_unpaired');

        # A flank that found the device unpaired tries again a few times (the
        # pairing folder may lag the login).
        if (($FLANK_RETRIES{$mac} // 0) > 0) {
            $FLANK_RETRIES{$mac}--;
            $done->();    # first: the queue dedupe would swallow the retry otherwise
            Slim::Utils::Timers::setTimer($class, Time::HiRes::time() + LOGIN_RETRY_S, sub {
                $class->_attemptReconcile($mac);
            });
            return;
        }
        delete $FLANK_RETRIES{$mac};
        $done->();
        return;
    }

    # 99.1-06 A2-IN-1: a queue wait can outlast a daemon restart; a write now
    # would reach nobody, and the new daemon's own flank writes.
    unless ($class->_loggedInNow($mac)) {
        $class->_logReconcile($mac, undef, $paired, 'skipped_no_login');
        delete $FLANK_RETRIES{$mac};
        $class->_cancelUnreachableRetry($mac);    # no budget is inherited by a later run
        $done->();
        return;
    }

    # The wish is formed here, immediately before the write (WR-02): nothing
    # asynchronous sits between this line and the write call.
    my $wanted       = $class->effectiveLevelForClient($client);
    my $clientStored = $prefs->client($client)->get('soloistQuality');
    my $scope = (defined $clientStored && $clientStored ne 'global' && $class->isStorableLevel($clientStored))
        ? { kind => 'client', client => $client }
        : { kind => 'global' };

    $class->_logReconcile($mac, $wanted, $paired, 'write');
    delete $FLANK_RETRIES{$mac};
    my $gen = $GEN{$mac} // 0;
    $class->_writeAndVerify($mac, $wanted, $scope, sub {
        my ($ok, $err) = @_;
        $done->();    # first: the queue dedupe would swallow the retry otherwise
        if (($GEN{$mac} // 0) != $gen) {
            # 99.1-06 A2-WR-1: the write went to an older daemon start, and the
            # flank of the new start may have been swallowed by the dedupe while
            # this run was in flight. _attemptReconcile re-checks player, backend,
            # need and login, so a new daemon that is not logged in yet is left to
            # its own flank. At most one extra write per overtaken run.
            $class->_attemptReconcile($mac);
            return;
        }
        return if $ok;
        # GH #254: no retry left -- the delivered-format net may judge this start again
        $NET_OPEN{$mac} = $gen unless $class->_scheduleUnreachableRetry($mac, $err);
    }, { reconcile => 1 });
}

1;
