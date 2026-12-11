package Plugins::SpotOn::Status;

use strict;
use warnings;

use JSON::XS::VersionOneAndTwo;

use Slim::Utils::Cache;
use Slim::Utils::Log;
use Slim::Utils::Prefs;

my $log   = Slim::Utils::Log->logger('plugin.spoton');
my $prefs = preferences('plugin.spoton');
# D-01/D-02/D-03 Auth Health Dashboard (moved from Settings.pm): shared cache
# instance for passive reads of the audio-key cohort state and last-API-call
# timestamps written by TokenManager.pm/DaemonManager.pm. Same instantiation
# pattern as those modules (single source of truth: Plugin.pm
# SPOTON_CACHE_VERSION; Plugin.pm always compiles before Status.pm in
# production, matching the M5 convention documented in TokenManager.pm).
my $cache = Slim::Utils::Cache->new('spoton', Plugins::SpotOn::Plugin::SPOTON_CACHE_VERSION());

# Ring-buffer for recent errors (newest at end; returned in reverse order)
my @_errorHistory;
use constant MAX_ERROR_HISTORY => 30;

# 84-19 F-04-02-CLAIM: a 'warn' entry is a one-shot "this happened" notice
# (claim-conflict, refused-action, watchdog, 429 ...) whose condition is
# over by itself; left in the ring it reads as a standing fault for the
# rest of the LMS session. It expires WARN_TTL_S after it was recorded.
# 'error' entries (a standing condition such as 'unpaired') keep their
# lifetime: they leave only through clearError or ring eviction.
use constant WARN_TTL_S => 3600;

# System info cache (D-03): loaded once per LMS session
my $_systemInfo;

# ============================================================
# Constructor
# ============================================================

sub new {
    my $class = shift;

    require Slim::Web::Pages;

    # Register status.html as a page function so LMS serves and TT-processes it
    Slim::Web::Pages->addPageFunction(
        'plugins/SpotOn/status.html',
        \&_statusPageHandler
    );

    # Register JSON data endpoint
    Slim::Web::Pages->addRawFunction(
        'plugins/SpotOn/status/data',
        \&_statusDataHandler
    );

    return bless {}, $class;
}

# ============================================================
# Public class method: recordError
# ============================================================

# _now() -- the clock seam (t/13 overrides it; no sleeping in tests).
sub _now { return time() }

# _expireWarnings() -- drops 'warn' entries older than WARN_TTL_S. Called
# from every reader (and the writer), so an expired entry is never visible
# and hasError() -- which Control._recordErrorOnce asks before trusting its
# dedupe lock -- reports it gone, letting a recurrence be recorded again.
sub _expireWarnings {
    my $now = _now();
    @_errorHistory = grep {
        !(($_->{level} // '') eq 'warn' && ($now - ($_->{ts} // $now)) >= WARN_TTL_S)
    } @_errorHistory;
}

sub recordError {
    my ($class, $level, $module, $message, $key) = @_;

    _expireWarnings();
    push @_errorHistory, {
        ts      => _now(),
        level   => $level,
        module  => $module,
        message => $message,
        (defined $key ? (key => $key) : ()),
    };

    # Trim oldest entries beyond MAX_ERROR_HISTORY
    shift @_errorHistory while scalar @_errorHistory > MAX_ERROR_HISTORY;
}

# clearError($class, $module, $key) -- 82-11 (Todo
# errors-startup-falschmeldung-nicht-paired): the ring above is
# intentionally thin (MAX_ERROR_HISTORY) and has no dedupe -- every write
# therefore needs a NAMED removal path, or a transient condition (a daemon
# still restoring its session at LMS startup, a drift retry that later
# catches up) becomes indistinguishable from a permanent one for the rest
# of the LMS session. Removes every entry whose module AND key both match
# $key; a no-op when nothing matches (e.g. $key undef, or a foreign
# module/key pair).
sub clearError {
    my ($class, $module, $key) = @_;
    return unless defined $key;

    @_errorHistory = grep {
        !(($_->{module} // '') eq $module && defined($_->{key}) && $_->{key} eq $key)
    } @_errorHistory;
}

# hasError($class, $module, $key) -- 82-28 (WR-02, Review Runde 3): a pure
# query, no state change, same module+key comparison as clearError. The
# ring is the source of truth for whether an entry is still visible;
# Control.pm's _recordErrorOnce dedupe lock (observed->{errorsReported})
# does not know when the ring above has evicted an entry via
# MAX_ERROR_HISTORY's shift, so the lock can outlive the entry it mirrors.
# This lets the caller ask the ring directly instead of trusting a lock
# that may be stale.
# 74b WR-01: an optional $level narrows the match to entries of that level
# (a standing 'warn' under a key must not read as the 'error' under it).
sub hasError {
    my ($class, $module, $key, $level) = @_;
    return 0 unless defined $key;

    _expireWarnings();
    return scalar grep {
        ($_->{module} // '') eq $module && defined($_->{key}) && $_->{key} eq $key
            && (!defined $level || ($_->{level} // '') eq $level)
    } @_errorHistory;
}

# ============================================================
# Handler: /plugins/SpotOn/status.html (TT page)
# ============================================================

sub _statusPageHandler {
    my ($client, $params) = @_;
    return Slim::Web::HTTP::filltemplatefile('plugins/SpotOn/status.html', $params);
}

# ============================================================
# Handler: /plugins/SpotOn/status/data
# ============================================================

sub _statusDataHandler {
    my ($httpClient, $response) = @_;

    # No CSRF check — read-only endpoint (D-12)

    # 79-72: one reviewed payload. The diagnostic report (Settings.pm _collectStatus) reads the SAME hash through
    # collectAll(), so the report cannot show more than this endpoint serves (T-85-29, T-66-05).
    _jsonResponse($httpClient, $response, collectAll());
}

# collectAll() -- the payload of /plugins/SpotOn/status/data: daemons, api, errors, tokens, madeForYou, libraryMeta,
# network, system, authHealth. Each collector is eval-guarded so a broken module or missing method at startup returns partial
# data rather than crashing the caller (CR-01).
sub collectAll {
    my %data;

    # --- Daemons ---
    $data{daemons} = eval { _collectDaemons() } // [];
    if ($@) {
        main::INFOLOG && $log->is_info && $log->info("Status: _collectDaemons failed: $@");
    }

    # --- API telemetry ---
    $data{api} = eval {
        require Plugins::SpotOn::API::SpClient;
        Plugins::SpotOn::API::SpClient->statusSnapshot();
    } // {};
    if ($@) {
        main::INFOLOG && $log->is_info && $log->info("Status: statusSnapshot failed: $@");
    }

    # --- Standing conditions (74b-03, D-09): re-assert before the list is
    # read, so an entry evicted from the ring (or lost with an LMS restart)
    # is back in this very response. can-guarded so a DaemonManager that
    # predates the method (or a test double) keeps working.
    eval {
        require Plugins::SpotOn::Unified::DaemonManager;
        Plugins::SpotOn::Unified::DaemonManager->assertStandingConditions()
            if Plugins::SpotOn::Unified::DaemonManager->can('assertStandingConditions');
        1;
    } or main::INFOLOG && $log->is_info && $log->info("Status: assertStandingConditions failed: $@");

    # --- Errors (newest first) ---
    $data{errors} = eval { _errorHistory() } // [];

    # --- Tokens ---
    $data{tokens} = eval { _collectTokens() } // {};
    if ($@) {
        main::INFOLOG && $log->is_info && $log->info("Status: _collectTokens failed: $@");
    }

    # --- Made For You: the Pathfinder health (85-09, D-19; decision-D17
    # pathfinder-login5-plus-rootlist is cookie-free, so no WebPlayer state
    # here). SpClient->madeForYouStatus carries eleven plain keys, no secret.
    $data{madeForYou} = eval { Plugins::SpotOn::API::SpClient->madeForYouStatus() } // {};
    if ($@) {
        main::INFOLOG && $log->is_info && $log->info("Status: madeForYouStatus failed: $@");
    }

    # --- Library metadata (261110-k1b, GH #200): the last real libraryV3 run behind Library > Playlists, as one
    # passive row in the Made for You card. SpClient->libraryMetaStatus carries seven plain keys (no name, no id);
    # no request is made here.
    $data{libraryMeta} = eval { _libraryMetaRow(Plugins::SpotOn::API::SpClient->libraryMetaStatus()) } // {};
    if ($@) {
        main::INFOLOG && $log->is_info && $log->info("Status: libraryMetaStatus failed: $@");
    }

    # --- Network: direct or via the configured proxy (passive prefs read, no request) ---
    $data{network} = eval { _collectNetwork() } // {};
    if ($@) {
        main::INFOLOG && $log->is_info && $log->info("Status: _collectNetwork failed: $@");
    }

    # --- System info (D-05: cached, computed once) ---
    $data{system} = eval { _systemInfo() } // {};
    if ($@) {
        main::INFOLOG && $log->is_info && $log->info("Status: _systemInfo failed: $@");
    }

    # --- Auth Health (D-01/D-02/D-03, moved from Settings.pm) — per-account
    # 4-indicator aggregation (login5, connect, audio key, playback). Every read inside _collectAuthHealth is a
    # passive cache/prefs/accessor query -- zero outbound API calls triggered
    # by page render (T-54-02/T-54-06).
    my %authHealth;
    eval {
        require Plugins::SpotOn::API::TokenManager;
        for my $id (Plugins::SpotOn::API::TokenManager->getAccountIds()) {
            $authHealth{$id} = eval { _collectAuthHealth($id) } // {};
            if ($@) {
                main::INFOLOG && $log->is_info && $log->info("Status: _collectAuthHealth($id) failed: $@");
            }
        }
        1;
    } or main::INFOLOG && $log->is_info && $log->info("Status: getAccountIds failed: $@");
    $data{authHealth} = \%authHealth;

    return \%data;
}

# _collectNetwork() -> { mode, proxy, blocked, title, label, level }
# mode is 'direct' or 'proxy'; proxy is "host:port" (IPv6 host in brackets) or undef; blocked is
# Net::proxyBlockedReason (undef or 'binary_no_proxy'). title/label/level feed the status page row; the label is
# built here from the strings so the page script carries no translated text. Holds no credential: the proxy has none.
sub _collectNetwork {
    require Plugins::SpotOn::Net;
    require Slim::Utils::Strings;

    my $cur     = Plugins::SpotOn::Net::currentProxy();
    my $blocked = Plugins::SpotOn::Net::proxyBlockedReason();
    my $title   = Slim::Utils::Strings::string('PLUGIN_SPOTON_STATUS_NETWORK');

    unless ($cur) {
        return { mode => 'direct', proxy => undef, blocked => undef, title => $title, level => 'ok',
                 label => Slim::Utils::Strings::string('PLUGIN_SPOTON_STATUS_DIRECT') };
    }

    (my $hostPort = $cur->{url} // '') =~ s{^[a-z]+://}{}i;
    my $label = Slim::Utils::Strings::string('PLUGIN_SPOTON_STATUS_VIA_PROXY', $hostPort);
    $label .= ' (' . Slim::Utils::Strings::string('PLUGIN_SPOTON_STATUS_BLOCKED') . ')' if $blocked;
    return { mode => 'proxy', proxy => $hostPort, blocked => $blocked, title => $title,
             level => ($blocked ? 'warn' : 'ok'), label => $label };
}

# _libraryMetaRow($status)
# 261110-k1b: the "Library metadata" row { title, label, level } from SpClient->libraryMetaStatus: not checked yet
# (unknown), ok (last HH:MM) (ok), the same with the number of playlists still missing a cover or owner name (warn),
# the same with how many of them lie beyond the libraryV3 page limit and the limit (warn, 261111-j57), or Fallback
# active since HH:MM (HTTP code) (warn). The texts are in strings.txt; the row holds no name.
sub _libraryMetaRow {
    my ($st) = @_;
    return {} unless ref($st) eq 'HASH';

    require Slim::Utils::Strings;
    my $hhmm = sub {
        my ($epoch) = @_;
        return '?' unless defined $epoch && $epoch =~ /\A\d+\z/;
        return sprintf('%02d:%02d', (localtime($epoch))[2, 1]);
    };

    my $title = Slim::Utils::Strings::string('PLUGIN_SPOTON_STATUS_LIBMETA');
    my $state = $st->{state} // 'unknown';

    if ($state eq 'ok') {
        my $missing = $st->{missing} // 0;
        my $skipped = $st->{skipped} // 0;
        return { title => $title, level => 'warn',
                 label => Slim::Utils::Strings::string('PLUGIN_SPOTON_STATUS_LIBMETA_OK_CAPPED', $hhmm->($st->{at}), $missing, $skipped, $st->{limit} // '?') }
            if $skipped > 0;
        return $missing
            ? { title => $title, level => 'warn',
                label => Slim::Utils::Strings::string('PLUGIN_SPOTON_STATUS_LIBMETA_OK_PARTIAL', $hhmm->($st->{at}), $missing) }
            : { title => $title, level => 'ok',
                label => Slim::Utils::Strings::string('PLUGIN_SPOTON_STATUS_LIBMETA_OK', $hhmm->($st->{at})) };
    }
    if ($state eq 'fallback') {
        return { title => $title, level => 'warn',
                 label => Slim::Utils::Strings::string('PLUGIN_SPOTON_STATUS_LIBMETA_FALLBACK', $hhmm->($st->{since}), $st->{reason} // '?') };
    }
    return { title => $title, level => 'unknown', label => Slim::Utils::Strings::string('PLUGIN_SPOTON_STATUS_LIBMETA_NOT_CHECKED') };
}

# ============================================================
# Data collectors
# ============================================================

# _lazyIdleClients() -> the connected clients that are lazy-idle right now (94-02, D-04/D-05): a paired,
# Connect-off, non-slave player whose Soloist daemon is intentionally not running. One client per mac (LMS may
# hand out several objects for one mac). DaemonManager->lazyIdleFor is the single decision; a DaemonManager
# without it, or a client list that cannot be read, answers an empty list (no lazy entry, never a crash).
sub _lazyIdleClients {
    require Plugins::SpotOn::Unified::DaemonManager;
    require Slim::Player::Client;
    my (@idle, %seen);
    for my $client (eval { Slim::Player::Client::clients() }) {
        next unless $client;
        my $mac = eval { $client->id };
        next unless defined $mac && length $mac && !$seen{$mac}++;
        next unless eval { Plugins::SpotOn::Unified::DaemonManager->lazyIdleFor($client) };
        push @idle, $client;
    }
    return @idle;
}

sub _collectDaemons {
    my @daemons;

    require Plugins::SpotOn::Unified::DaemonManager;
    require Slim::Player::Client;
    for my $helper (Plugins::SpotOn::Unified::DaemonManager->helperInstances()) {
        my $mac  = $helper->mac;
        my $name = $mac;

        # T-7 (Phase 82): paired/wsConnected are signals of a backend with a
        # pairing concept -- the librespot role (Backend::Librespot, Phase
        # 84) has neither settings/Users nor a WS transport, so both stay
        # undef for it and $playing is untouched by the gate below.
        # 84-08 (SEAM-6.2): read from the backend role's state(). For the
        # backend that has them they are always defined (0|1) and carry the
        # SAME truth its player engine's reconcile decisions run on (82-11
        # WR-05: the observed field when the engine made the observation,
        # else the filesystem pairing / the live WS socket -- an unmade
        # observation is not a statement, not even a false one). Eval-
        # guarded: a load failure must not take the status page down.
        my $st = eval {
            Plugins::SpotOn::Unified::DaemonManager->backendFor($mac)->state;
        } || {};
        main::INFOLOG && $log->is_info && $log->info("Status: backend state failed for $mac: $@") if $@;
        my $paired      = $st->{paired};
        my $wsConnected = $st->{wsConnected};
        my $hasPairing  = defined $paired ? 1 : 0;

        my $client = Slim::Player::Client::getClient($mac);
        $name = $client->name if $client && $client->can('name');

        # 90.1-04 (D-05): which account the daemon is signed in as, only for a role with an account concept
        # (capability claimPerAccount, the Soloist role; undef for librespot). `paired` = the daemon's account key is the
        # player's own SpotOn account id (RESEARCH A1); `guest` = another account; `unknown` = state() carries none yet.
        # `short` is the last 4 characters of the account's id; the 8-hex key and the full id never leave this function.
        # capabilitiesDefault (class level, player-independent) holds claimPerAccount for both roles; the instance
        # capabilities() would pull in Soloist::Control's constants for nothing here.
        my $perAccount = eval {
            Plugins::SpotOn::Unified::DaemonManager->backendFor($mac)->capabilitiesDefault->{claimPerAccount} ? 1 : 0;
        } || 0;
        my $account;
        if ($perAccount) {
            my $acc = $st->{account};
            if (ref $acc eq 'HASH' && defined $acc->{key} && length $acc->{key}) {
                my $own = defined &Plugins::SpotOn::Plugin::_getAccountId
                    ? (eval { Plugins::SpotOn::Plugin::_getAccountId($client) } // '')
                    : '';
                $account = { role => ($acc->{key} eq $own ? 'paired' : 'guest'), short => $acc->{short} };
            }
            else {
                $account = { role => 'unknown', short => undef };
            }
        }

        my $playing      = 0;
        my $currentTrack = undef;
        my $syncGroup    = undef;

        if ($client) {
            # Playback status: only report when playing a SpotOn track
            if ($client->isPlaying) {
                my $url = Slim::Player::Playlist::url($client) || '';
                if ($url =~ /^spoton:/) {
                    $playing = 1;
                    require Plugins::SpotOn::ProtocolHandler;
                    my $meta = Plugins::SpotOn::ProtocolHandler->getMetadataFor($client, $url);
                    $currentTrack = $meta->{title} if $meta && $meta->{title};
                }
            }

            # Sync group members
            if ($client->isSynced()) {
                my @members;
                for my $peer ($client->syncGroupActiveMembers()) {
                    push @members, $peer->name if $peer->id ne $mac;
                }
                $syncGroup = \@members if @members;
            }
        }

        # T-7 (Phase 82): a Soloist daemon that is unpaired or whose WS
        # path is dead is not actually playing -- even if LMS itself says
        # isPlaying (todos *ispaired-heuristik-falschpositiv*,
        # *soloistws-veralteter-ws-port-nach-respawn*). 82-11 WR-05: $paired/
        # $wsConnected above carry the player engine's own observation when
        # it made one -- this gate blocks the display on the SAME signal
        # that blocks requests, not on an independent filesystem read that
        # could (and live did) disagree.
        $playing = 0 if $hasPairing && !($paired && $wsConnected);

        # D-54 (79-81, forum #347): the Connect field shows the helper's own
        # flag when it has one (the librespot daemon, started with or without
        # --enable-connect, Daemon.pm:233-235), else the player's effective
        # pref. SoloistDaemon declares _connectEnabled (SoloistDaemon.pm:99)
        # and never sets it, so every Soloist card read "No". The pref is read
        # at render time on purpose: under Soloist the Connect toggle is no
        # daemon start flag and restarts nothing, so a value set at start would
        # go stale. Same expression as DaemonManager::_isConnectEnabled
        # (DaemonManager.pm:310-314): per-player value, else the global one.
        # The rule is backend-agnostic (defined-ness decides), this file names
        # no backend module.
        my $ownFlag = $helper->_connectEnabled;
        my $connectEnabled = defined $ownFlag
            ? ($ownFlag ? 1 : 0)
            : ((($client ? $prefs->client($client)->get('enableSpotifyConnect') : undef)
                    // $prefs->get('enableSpotifyConnect')) ? 1 : 0);

        push @daemons, {
            mac            => $mac,
            name           => $name,
            alive          => $helper->alive ? 1 : 0,
            pid            => $helper->pid || 0,
            uptime         => int($helper->uptime || 0),
            connectEnabled => $connectEnabled,
            streamPort     => $helper->_streamPort // undef,
            playing        => $playing,
            currentTrack   => $currentTrack,
            syncGroup      => $syncGroup,
            sessionHealth  => $helper->_lastHealthSession,
            paired         => $paired,
            wsConnected    => $wsConnected,
            account        => $account,
            # 84.1 plan 03 (D-04/D-05/D-06): controlMode/health exist only
            # for the backend with a player engine (undef for librespot --
            # its state has no mode, and soloistHealthFor only ever gets
            # vivified by DaemonManager's Soloist health tick).
            controlMode    => $st->{mode},
            health         => $hasPairing
                ? Plugins::SpotOn::Unified::DaemonManager->soloistHealthFor($mac)
                : undef,
        };
    }

    # 94-02 (D-04/D-05): a paired Connect-off player with no daemon is idle on purpose (lazy start), so it gets a
    # synthetic entry the page shows as the neutral "idle, starts on playback" - without it an all-lazy install
    # would read "No players configured". Fixed fields only: alive/pid 0, paired 1, and NO account key or short
    # id (T-94-03, there is no daemon to be signed in as). The rig scripts that filter on .alive == 1 or .pid
    # keep working: both stay 0.
    for my $client (_lazyIdleClients()) {
        my $mac  = eval { $client->id };
        my $name = eval { $client->can('name') ? $client->name : undef };
        push @daemons, {
            mac            => $mac,
            name           => (defined $name && length $name) ? $name : $mac,
            alive          => 0,
            pid            => 0,
            uptime         => 0,
            connectEnabled => 0,
            streamPort     => undef,
            playing        => 0,
            currentTrack   => undef,
            syncGroup      => undef,
            sessionHealth  => undef,
            paired         => 1,
            wsConnected    => undef,
            account        => undef,
            controlMode    => undef,
            # 94 review WR-05: the failure history of this player survives its daemon (both
            # reads are MAC-keyed, read-only and outlive stopHelper). A health stop such as
            # no_login or a counted crash must not read like a player that never had a
            # problem: the page keeps the neutral dot only while both are clean. No account
            # data in either (T-94-03 untouched); a crash is reduced to count and time.
            health         => scalar(eval { Plugins::SpotOn::Unified::DaemonManager->soloistHealthFor($mac) }),
            lastCrash      => scalar(eval {
                my $cs = Plugins::SpotOn::Unified::DaemonManager->crashStateSnapshot($mac);
                ($cs && $cs->{count}) ? { count => $cs->{count}, at => $cs->{last_crash_at} } : undef;
            }),
            lazyIdle       => 1,
        };
    }

    return \@daemons;
}

sub _collectTokens {
    require Plugins::SpotOn::API::TokenManager;
    return {
        accountCount => scalar(Plugins::SpotOn::API::TokenManager->getAccountIds()),
    };
}

# ============================================================
# _collectAuthHealth($accountId)
# D-13 (85-09): passive, read-only aggregation of the per-account auth chain
# health indicators consumed by the Status page's Auth Health card
# (status.html). Every value here comes from a cache/prefs/accessor query --
# this helper NEVER makes an outbound HTTP/API call (T-54-02/T-54-06 threat
# mitigation). Returns a hashref with keys: login, connect, audioKey,
# playback. Self-contained (require's its own collaborators) rather than
# relying on _statusDataHandler's requires.
# ============================================================
sub _collectAuthHealth {
    my ($accountId) = @_;

    require Plugins::SpotOn::API::Login5;
    require Plugins::SpotOn::API::Credentials;
    require Plugins::SpotOn::Unified::DaemonManager;

    my %health;

    # 1. Account login (login5, D-13): the last state a mint observed
    # ('ok' | 'invalid_credentials' | 'no_credentials' | 'transient', else
    # 'unknown'), whether usable credentials exist, and whether the account
    # still has to be paired (85-10 sets needsPairing). Never the username or
    # auth_data (T-85-29).
    my $acct = ($prefs->get('accounts') || {})->{$accountId} || {};
    $health{login} = {
        state          => Plugins::SpotOn::API::Login5->loginState($accountId) // 'unknown',
        hasCredentials => (Plugins::SpotOn::API::Credentials->verifyCredentials($accountId) ? 1 : 0),
        needsPairing   => ($acct->{needsPairing} ? 1 : 0),
    };

    # 2. Connect Status -- a single account may drive multiple daemons
    # (multi-player setups). Report the first alive helper for this account,
    # falling back to the first helper found at all if none are alive.
    # 79-60 (forum #333 B) / 79-63 R1 (79-REVIEW-BETA3 CR-01): the helper's
    # OWN role (Backend::classFor($h->backendName), as DaemonManager::_roleOf;
    # this core file names no backend module) says which account a helper
    # serves (accountIdForHelper: librespot from the daemon, Soloist from its
    # player) and whether the row lists players (authHealthListsPlayers:
    # Soloist counts the account's live daemons and names the player whose
    # backend reports a Connect session -- player name only, never a mac).
    require Slim::Player::Client;
    require Plugins::SpotOn::Backend;
    my (@matching, %clientOf, %listed, $listsPlayers);
    for my $h (Plugins::SpotOn::Unified::DaemonManager->helperInstances()) {
        my $role = eval { Plugins::SpotOn::Backend::classFor($h->backendName) } or next;
        next unless (eval { $role->accountIdForHelper($h) } // '') eq $accountId;
        push @matching, $h;
        next unless eval { $role->authHealthListsPlayers };
        $listsPlayers = 1;
        $listed{"$h"} = 1;
        $clientOf{"$h"} = eval { Slim::Player::Client::getClient($h->mac) };
    }
    my @alive = grep { $_->alive } @matching;
    my $chosen = $alive[0] || $matching[0];

    my %connect = (alive => 0, pid => 0, uptime => 0);
    if ($chosen) {
        %connect = (
            alive  => $chosen->alive ? 1 : 0,
            pid    => $chosen->pid || 0,
            uptime => int($chosen->uptime || 0),
        );
    }
    if ($listsPlayers) {
        my $active = '';
        my @aliveListed = grep { $listed{"$_"} } @alive;
        for my $h (@aliveListed) {
            my $mode = eval { Plugins::SpotOn::Unified::DaemonManager->backendFor($h->mac)->query('playingMode') } // '';
            next unless $mode eq 'connect';
            my $client = $clientOf{"$h"};
            $active = ($client && $client->can('name')) ? ($client->name // '') : '';
            last;
        }
        $connect{players}       = scalar(@aliveListed);
        $connect{connectActive} = $active;
    }
    # 94-02 (D-04): an account whose players are all lazy-idle has no alive helper on purpose; the row reads
    # neutral ("Idle (starts on playback)"), never the red "Stopped". Set only when the account has NO helper
    # at all (an alive one is the plain reading; a dead one is a crashed daemon of a Connect-on player and must
    # stay red) and at least one connected lazy-idle player belongs to it. A boolean, no account id.
    if (!@matching) {
        for my $client (_lazyIdleClients()) {
            my $owner = defined &Plugins::SpotOn::Plugin::_getAccountId
                ? (eval { Plugins::SpotOn::Plugin::_getAccountId($client) } // '')
                : '';
            next unless $owner eq $accountId;
            $connect{lazyIdle} = 1;
            last;
        }
    }
    $health{connect} = \%connect;

    # 3. Audio-Key Cohort (D-02, passive) -- innocent-until-proven-guilty
    # default 'ok'. 'throttled' has a 600s TTL and auto-clears back to 'ok'
    # (absence = ok); 'denied' persists permanently (TTL 'never', written by
    # DaemonManager Plan 54-01).
    #
    # D-54 (79-81, GH #188): under a non-librespot backend the row reads
    # 'not_used', never a 'denied' left in the cache by earlier librespot use.
    # Same condition as DaemonManager's errors[] path (DaemonManager.pm:
    # 2631-2634: backendName() eq 'librespot'). SpotOn learns the key state
    # only from librespot's stderr, so under Soloist nothing measures it:
    # 'ok' would claim a health state no source backs (D-02), 'not_used' says
    # why the row says nothing. The cache key is never deleted here, a switch
    # back to librespot shows the stored state. The eval only covers a
    # backendName that dies (a stub without it, a load failure): then the raw
    # cache state shows as before.
    my $backend = eval { Plugins::SpotOn::Unified::DaemonManager->backendName };
    $health{audioKey} = {
        state => (defined $backend && $backend ne 'librespot')
            ? 'not_used'
            : ($cache->get("spoton_audiokey_state_" . $accountId) || 'ok'),
    };

    # 89-02 (D-11a, ACC-03): the platform advice and the docs link of a refused
    # key get their own rows on the page, so the data carries them. `guests` =
    # the players of this account with a live spoton_audiokey_guest_<mac> key
    # (a refusal that was not the paired account's, filed by DaemonManager):
    # the player NAME only, never the mac. `advice` = DaemonManager's platform
    # answer (soloist | linux_server | unavailable) under a denied state or any
    # guest. Nothing is read to refuse or delay a play; this is display only.
    if ($health{audioKey}{state} ne 'not_used') {
        my @guests;
        for my $h (@matching) {
            next unless $cache->get('spoton_audiokey_guest_' . $h->mac);
            my $client = eval { Slim::Player::Client::getClient($h->mac) };
            my $name   = ($client && eval { $client->name }) || '';
            push @guests, { player => $name };
        }
        $health{audioKey}{guests} = \@guests if @guests;

        if ($health{audioKey}{state} eq 'denied' || @guests) {
            my $advice = eval { Plugins::SpotOn::Unified::DaemonManager->audioKeyAdvice };
            $health{audioKey}{advice} = $advice if defined $advice && length $advice;
        }
    }

    # 4. Playback Credentials (D-08, GH #147 plan 66-02) -- the librespot
    # playback credentials, the other half of the chain next to the login5
    # state above: "can this account actually stream". hasCredentials is a
    # passive local file read (verifyCredentials never touches the network);
    # source is the provenance marker written by _installPairedCredentials
    # ('zeroconf' | 'keymaster' | '' for unset/legacy accounts). Never include
    # username or auth_data from the credentials file in this payload (T-66-05).
    my $accountsPref = $prefs->get('accounts') || {};
    $health{playback} = {
        hasCredentials => (Plugins::SpotOn::API::Credentials->verifyCredentials($accountId) ? 1 : 0),
        needsAuth      => Plugins::SpotOn::API::Credentials->needsPlaybackAuth($accountId),
        reason         => Plugins::SpotOn::API::Credentials->playbackAuthReason($accountId),
        source         => ($accountsPref->{$accountId} && $accountsPref->{$accountId}{playbackCredSource}) || '',
    };

    return \%health;
}

sub _errorHistory {
    _expireWarnings();
    return [ reverse @_errorHistory ];
}

sub getErrorHistory {
    return _errorHistory();
}

sub _systemInfo {
    return $_systemInfo if $_systemInfo;

    require Plugins::SpotOn::Helper;
    require Plugins::SpotOn::Plugin;
    my ($helperPath, $helperVersion) = Plugins::SpotOn::Helper->get();

    $_systemInfo = {
        pluginVersion => Plugins::SpotOn::Plugin->_pluginDataFor('version') || 'unknown',
        binaryVersion => $helperVersion || 'unknown',
        lmsVersion    => $::VERSION,
        perlVersion   => $],
        os            => $^O,
    };

    return $_systemInfo;
}

# ============================================================
# JSON response helper (verbatim from Settings.pm lines 466-475)
# ============================================================

sub _jsonResponse {
    my ($httpClient, $response, $data, $code) = @_;
    $code //= 200;
    my $bytes = to_json($data);
    $response->header('Content-Length' => length($bytes));
    $response->code($code);
    $response->header('Connection' => 'close');
    $response->content_type('application/json');
    Slim::Web::HTTP::addHTTPResponse($httpClient, $response, \$bytes);
}

1;
