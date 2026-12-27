package Plugins::SpotOn::Connect;

use strict;
use warnings;

use Digest::MD5 qw(md5_hex);
use File::Path qw(mkpath);
use File::Spec::Functions qw(catdir catfile);
use JSON::XS::VersionOneAndTwo;
use Scalar::Util qw(blessed weaken refaddr);
use Time::HiRes;

use Slim::Utils::Log;
use Slim::Utils::Cache;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;
use Slim::Networking::SimpleAsyncHTTP;

# Seconds; delta threshold to trigger a seek on change events
use constant SEEK_THRESHOLD => 3;
# 101-07 (GH #236, D-15): a daemon seek within PREV_SEEK_WINDOW_S of a forwarded Previous (/control/prev) is that
# Previous; its position is announced once more POSBAR_RENOTIFY_S after the startOffset write (past the 1.3 s
# status-push delay of Queries::statusQuery_filter), so the client reads the final offset.
use constant PREV_SEEK_WINDOW_S => 5;
use constant POSBAR_RENOTIFY_S  => 1.5;

# Fallback artwork for stream-mode metadata updates
use constant IMG_TRACK => '/html/images/cover.png';

# Seconds; CON-11 — ignore volume events within this window after daemon start.
# The binary's suppress_next_volume AtomicBool handles the very first VolumeChanged after
# SessionConnected. This grace period suppresses subsequent echoes during session setup.
use constant VOLUME_GRACE_PERIOD => 3;

# Seconds; suppress spurious stop events during session setup (mid-playback transfer)
use constant CONNECT_START_GRACE => 12;

# Seconds; Phase 76 (ROADMAP: auto-play after LMS restart) — a freshly
# (re)spawned daemon re-announces an existing dormant Spirc session as
# track_changed/start with NO user action (live-captured sequence, 76-05
# SUMMARY: daemon spawn +0.43s -> 'start' -> unconditional playlist play ->
# the real paused state arrives as 'stop' +45ms later and is swallowed by
# CONNECT_START_GRACE). A genuine app-initiated transfer cannot arrive this
# close to the daemon's own spawn: the device only becomes transferable
# after the daemon has connected to Spotify, and a human still has to tap
# it. All captured re-announcements arrived at daemon uptime < 1s.
use constant RESTART_START_GRACE => 5;

# Volume debounce: merge rapid volume events into one (0.5s window)
use constant VOLUME_DEBOUNCE => 0.5;

# Seek debounce: coalesce rapid seek events (0.3s window)
use constant SEEK_DEBOUNCE => 0.3;

# 101-04 (GH #247, D-09): a seek remembered while the session is moved away is applied after the pull-back only
# within this many seconds (the transfer wait is 8 s, Backend::Librespot TRANSFER_WAIT_S); older marks are dropped.
use constant PENDING_SEEK_TTL => 60;
# 101-09 (rig sm247): how long a remembered seek waits for the title id after a pull-back that was confirmed with
# another id (the `change` of a relinked title follows its `start` within 15-51 ms on the rig; 3 s is the rig's own
# budget for the seek, gh247.json SEEK_APPLY_BUDGET_S). 101-08 RR6-WR-A1-1: the start's own `playlist stop` (its
# stop-before-play) does not end the wait while newTrack is set (_onPause), so a slow helper `change` still fits.
use constant PENDING_SEEK_TITLE_WAIT_S => 3;
# 101-08 A1-CR-02 (D-11): how long an LMS-side unpause carries the changed-while-paused mark to the daemon's resume
# (the /control/play round trip; the app answers within a second, 5 s leaves room for a slow daemon).
use constant CHANGED_UNPAUSE_CARRY_S => 5;
# 101-08 SM247-FIX (the sibling of 101-09's PENDING_SEEK_TITLE_WAIT_S): how long the changed-while-paused mark set by a
# change to another id waits for the change that names the paused title again (a relinked title: `change <loaded id>`
# from TrackChanged, then `change <title id>` from Playing, back to back on the rig; the same 3 s budget).
use constant CHANGE_MARK_RELINK_WAIT_S => 3;

# H7: newTrack flag fallback — the flag only needs to suppress the transitional
# stop-before-play burst (~1-2s); 10s is generous. Without a fallback, a failed
# metadata fetch leaves the flag set forever and ALL stop events get swallowed.
use constant NEW_TRACK_FALLBACK => 10;

# 84-02 (cluster 4, D-21): how far a player-reported stream elapsed may exceed
# the wall time since the current Soloist per-track stream was dispatched
# before it is judged to belong to the PREVIOUS stream (squeezelite reports the
# old stream's elapsed until the new one plays; timer granularity and the
# dispatch-to-first-byte latency stay well inside one second).
use constant STREAM_ELAPSED_SLACK => 1.0;

# 84-26 F-24-2: the floor below which a resume position never becomes LMS's resume position. Mirrors
# Soloist::Control ENTRY_MIN_TARGET_MS (Control.pm:73, 1000 ms): `_anchorPosSec` passes sub-second reset
# figures (the daemon's new-item reset reads 0.000..0.9) and the reactivation resume is always emitted, so
# a jumpToTime(0.112) would restart the title -- the 82-24/84-14 defect class.
use constant RESUME_JUMP_MIN_MS => 1000;

# 84.3-01 (D-04): the ONE context-end discriminator -- the LMS clock at the stop instant is
# within this many seconds of the title duration. 2.0 s is >60x the observed 0.000-0.03 s
# deviation of the clock from the duration at a real context end (RESEARCH A1).
use constant CTX_END_MARGIN_S => 2.0;

# 84.3-01 (D-02): seconds the grace timer waits before it re-validates a playing-but-not-stuck
# context end from the stored snapshot (D-02 says ~1-2 s; RESEARCH A2).
use constant SETTLE_GRACE_S => 1.5;

# 79-69 (GH #151, D-36): the power-off after a Connect session is a per-player
# opt-in (pref connectPowerOff, unset reads 0) and runs CONNECT_POWER_OFF_DELAY_S
# seconds after the session end, unless Connect resumes or other playback
# starts inside the wait.
use constant CONNECT_POWER_OFF_DELAY_S => 30;

# 79-69: LMS's Client::pluginData writes only `if ( defined $value )`
# (/usr/share/perl5/Slim/Player/Client.pm:1253): an undef value is a READ, so
# `pluginData(connectPrevPower => undef)` never cleared anything and the first
# value saved after an LMS start stuck until the next restart (beta.3: the
# power-off after Connect never ran, GH #151). A cleared state is therefore
# written as this DEFINED sentinel; _prevPowerGet reads it as undef.
use constant PREV_POWER_NONE => -1;

my $prefs       = preferences('plugin.spoton');

# 79-69: client ids with a power-off wait pending (set when the timer is armed,
# dropped when it fires or is cancelled).
my %_powerOffArmed;
my $serverPrefs = preferences('server');
my $log         = logger('plugin.spoton');

my $initialized;
# M5: cache version lives in Plugin.pm (single source of truth). Plugin.pm is
# always compiled first in production (this module is runtime-require'd).
my $cache = Slim::Utils::Cache->new('spoton', Plugins::SpotOn::Plugin::SPOTON_CACHE_VERSION());

# 90.1-03 (GH #231, D-01): the Connect claim is kept PER PLAYER, mac => 1.
# Used by _onPause to suppress stale stop events from old players when switching.
# It used to be one server-wide scalar: a transfer of a second account moved the
# single claim, and the connect-guard then dropped the first player's events. A
# bind now releases only the holders of the SAME known account (_claimGroupPeers);
# the librespot role (capability claimPerAccount 0) stays one group = one claim.
my %_claim;

# 83.1-02 Task 2 (D-D2): timestamp of the last bindConnectClaim write -- a
# log DETAIL only (the near-simultaneous-bind case gets "within <ms> ms"
# appended to the warn line), never a time-window DECISION -- last message
# always wins regardless of how close together the two binds arrived.
my $_lastBindAt;

# 84.1-08 (WR-02, D-02): the LMS Song object playing when the Connect
# claim was bound, held weakly (Pitfall 4 -- identity, never a time
# window; a freed entry song can never match). Keyed on client id.
my %_connectEntrySong;

# 84-17 (L1 repair): the open hold per client id, see the block above
# _onPause for the shape and the lifecycle.
my %_hold;

# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

sub initConnectHandlers {
    my ($class) = @_;

    return if $initialized;

    Slim::Control::Request::addDispatch(['spottyconnect', '_cmd'],
                                                            [1, 0, 1, \&_connectEvent]
    );

    Slim::Control::Request::subscribe(\&_onNewSong, [['playlist'], ['newsong']]);
    Slim::Control::Request::subscribe(\&_onPause, [['playlist'], ['pause', 'stop']]);
    Slim::Control::Request::subscribe(\&_onVolume, [['mixer'], ['volume']]);
    Slim::Control::Request::subscribe(\&_onSeek, [['time']]);
    Slim::Control::Request::subscribe(\&_onPlaylistJump, [['playlist'], ['jump', 'index']]);
    # 84.1 D-01(b): a bare `stop` on an already-stopped player is `_NoOp`
    # in StreamingController (no `playlist stop` notified), but
    # Request::execute notifies every completed command regardless -- this
    # is the notification-independent-of-state trigger D-01(b) needs
    # (live-confirmed, 84.1-01: A_NOOP_SEEN=yes, A_NOTIFY_STOP_SEEN=no for
    # the ['playlist']-scoped subscription above). `playlist clear` is a
    # notified command too (Commands.pm playlistClearCommand ->
    # Slim::Player::Playlist::stopAndClear).
    # 84.1-08 CR-01: LMS keys its %listeners by the coderef itself
    # (Request.pm:797), so each subscription needs its OWN coderef -- a
    # second subscribe of the same coderef silently REPLACES the first
    # (84.1-REVIEW.md CR-01, introduced in 833f85bd: both lines used to
    # pass \&_onLmsStop, so only the ['playlist'],['clear'] entry
    # survived and the bare ['stop'] trigger was never registered).
    Slim::Control::Request::subscribe(\&_onLmsStop, [['stop']]);
    Slim::Control::Request::subscribe(\&_onLmsClear, [['playlist'], ['clear']]);
    # 84.2-02 (CAUSE-2, D-08): an LMS playlist change in browse re-evaluates
    # the prefetch (the B6 runner adds the successor AFTER the title started).
    # Own coderef per the CR-01 rule above.
    Slim::Control::Request::subscribe(\&_onLmsPlaylistChanged, [['playlist'], ['add', 'insert', 'addtracks', 'inserttracks', 'move', 'delete', 'repeat', 'shuffle']]);
    # 79-70 BR4-02 (GH #151): a power-on by anyone but SpotOn inside the power-off wait means the player is in use
    # and cancels the wait. Own coderef per the CR-01 rule above.
    Slim::Control::Request::subscribe(\&_onPower, [['power']]);
    # 96.3 (GH #247): an LMS play after a seek while the session is paused re-opens the stream with no unpause
    # notification, so _onPause never runs. Own coderef per the CR-01 rule above.
    Slim::Control::Request::subscribe(\&_onLmsPlay, [['play', 'pause']]);

    $initialized = 1;
}

# isSpotifyConnect($class, $client)
# Returns true if the given player is currently in active Spotify Connect mode.
# Used by ProtocolHandler to suppress the LMS-side stream restart on seek
# (getSeekData returns undef; the seek is forwarded to the binary instead).
sub isSpotifyConnect {
    my ($class, $client) = @_;

    return unless $client;
    $client = $client->master if $client->can('master');

    return $_claim{ $client->id } ? 1 : 0;
}

# _accountKeyOf($clientOrMac) -- 90.1-03 (D-02): the 8-hex account key the
# player's daemon is signed in as, through the backend role (Connect.pm names no
# Soloist module: state()->{account} = { key, short } or undef). undef on any
# failure and for every role without an account (librespot).
sub _accountKeyOf {
    my ($c) = @_;
    my $key;
    eval {
        require Plugins::SpotOn::Unified::DaemonManager;
        my $be  = Plugins::SpotOn::Unified::DaemonManager->backendFor($c);
        my $acc = $be ? $be->state->{account} : undef;
        $key = $acc->{key} if ref $acc eq 'HASH' && defined $acc->{key} && length $acc->{key};
        1;
    };
    return $key;
}

# _perAccount($client) -- 90.1-03 (D-03): the role's claimPerAccount capability;
# a missing key or any failure = 0 = one claim for everybody (the old semantics).
sub _perAccount {
    my ($client) = @_;
    my $per = 0;
    eval {
        require Plugins::SpotOn::Unified::DaemonManager;
        my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
        $per = ($be && $be->capabilities->{claimPerAccount}) ? 1 : 0;
        1;
    };
    return $per;
}

# _claimGroupPeers($client) -- 90.1-03 (D-01, D-02, D-16): the OTHER holders that
# this player's claim replaces. claimPerAccount 0 (librespot): every other holder.
# claimPerAccount 1 (Soloist): only holders whose account key is KNOWN and EQUAL
# to this player's; an unknown key on either side is a different account.
sub _claimGroupPeers {
    my ($client) = @_;
    my $id     = $client->id;
    my @others = sort { $a cmp $b } grep { $_ ne $id } keys %_claim;
    return @others unless _perAccount($client);
    my $key = _accountKeyOf($client);
    return () unless defined $key;
    return grep { my $k = _accountKeyOf($_); defined $k && $k eq $key } @others;
}

# _claimSet($client, $why) -- 90.1-03: the claim write of the paths that never
# notified a loser (start, resume): the group peers are dropped silently, the
# own entry is set.
sub _claimSet {
    my ($client, $why) = @_;
    delete $_claim{$_} for _claimGroupPeers($client);
    $_claim{ $client->id } = 1;
    return;
}

# _clearPausedSeekMark($client, $why) -- 96.4 (D-02, 96.3-REVIEW IN-01): the ONE writer that ends the
# paused-seek mark (connectPausedSeek, stamped by _onSeek) at the sites where a paused session resumes or
# starts: _onNewSong, _dispatchChangePlay, _onPlaylistJump and the four resume/start/change paths of
# _connectEvent. `stop inactive` deliberately does NOT call it (the stale forward of _onLmsPlay needs the
# mark after the session ended); _onPause and _onLmsPlay clear it inline. Only a set mark is written and logged.
sub _clearPausedSeekMark {
    my ($client, $why) = @_;
    return unless ($client->pluginData('connectPausedSeek') // 0) == 1;
    $client->pluginData(connectPausedSeek => 0);
    main::DEBUGLOG && $log->is_debug && $log->debug(
        "paused-seek mark cleared (" . ($why // '?') . ") for " . ($client->id // '?')
    );
    return;
}

# _setGuardStop($client, $site) / _clearGuardStop($client, $why) -- 101-04 (GH #247, D-08): the ONE writer pair of
# the guard-stop mark (connectGuardStop, a timestamp). Set right after the plugin's own source-marked LMS `stop` at the
# three GH #230 sites (paused-start, stuck rebuffer, never-started app pause): LMS is then STOPPED on the player's own
# entry while the daemon stays paused, and a later LMS play from STOPPED is forwarded once (_forwardPlayAfterGuardStop).
# Cleared by the user's own LMS stop outside the 1 s echo window (_onPause, user_stop: cell A7's shape stays silent),
# at every site that clears connectPausedStart (resume, start, session_end) and when the play is forwarded. Only a
# backend role with connectClaimGate (librespot) gets the mark; Soloist never does. Written and logged only on change.
sub _setGuardStop {
    my ($client, $site) = @_;
    return unless $client;
    my $be = eval {
        require Plugins::SpotOn::Unified::DaemonManager;
        Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
    };
    return unless $be && $be->capabilities->{connectClaimGate};
    $client->pluginData(connectGuardStop => Time::HiRes::time());
    main::INFOLOG && $log->is_info && $log->info(
        "guard-stop mark set (" . ($client->id // '?') . ") at " . ($site // '?')
    );
    return;
}

sub _clearGuardStop {
    my ($client, $why) = @_;
    return unless $client && ($client->pluginData('connectGuardStop') // 0);
    $client->pluginData(connectGuardStop => 0);
    main::INFOLOG && $log->is_info && $log->info(
        "guard-stop mark cleared (" . ($why // '?') . ") for " . ($client->id // '?')
    );
    return;
}

# _notePausedAt($client) / _setChangedWhilePaused($client, $why) / _clearChangedWhilePaused($client, $why) -- 101-07
# (GH #247, D-11): the ONE writer set of the changed-while-paused mark (connectChangedWhilePaused) and its companion
# (connectPausedAt: the LMS song time and the item uri at the pause, stamped at the sites that remember the session
# pause). A daemon `seek` while the session is paused more than SEEK_THRESHOLD away from the pause position, or a
# daemon `change` to another item, sets the mark; the next `resume` then restarts the stream (the re-entry `playlist
# play`) instead of the strm-u unpause, so the player's buffer of the old title or position is dropped. Only a backend
# role with connectClaimGate (librespot) gets the mark; Soloist never does. Cleared at resume, start and session end.
# 101-08 SM247-FIX: _withdrawChangedWhilePaused is the third writer (the reload pair of a paused relinked title).
sub _notePausedAt {
    my ($client) = @_;
    return unless $client;
    my $pos = eval { Slim::Player::Source::songTime($client) } || 0;
    $client->pluginData(connectPausedAt => { pos => $pos, track => ($client->pluginData('eventTrackUri') // '') });
    return;
}

# _noteNoClaim($client, $what, $titleId) -- 98-08 (D-10): one INFO line when a daemon `change` or `seek` event is dropped
# because the player holds no Connect claim (the connect-guard of _connectEvent). Once per player, event kind and title:
# the hash keeps the last title noted per player and kind, so a new title writes one more line and a repeat of the same
# title none (T-98-22). Names only the player mac and the title id (T-50-01).
my %_noClaimNoted;
sub _noteNoClaim {
    my ($client, $what, $titleId) = @_;
    return unless $client;
    my $mac   = $client->id // '?';
    my $title = (defined $titleId && length $titleId) ? $titleId : '-';
    return if (($_noClaimNoted{$mac}{$what} // '') eq $title);
    $_noClaimNoted{$mac}{$what} = $title;
    main::INFOLOG && $log->is_info && $log->info(
        "SpotOn Connect: daemon $what event ignored without a claim (mac=$mac title=$title)"
    );
    return;
}

# _pausedForChangeMark($client) -- 101-08 RR2-WR-A1-1 (D-11): the seek and the change handler set the mark while the
# session is paused, or within CHANGED_UNPAUSE_CARRY_S of the LMS unpause of the paused session (_onPause stamps
# connectChangedLmsUnpauseTs for every such unpause, mark or not): a Play in Material can come before the daemon's
# `change` (librespot sends it at TrackChanged, after the load) or its seek. Cleared with the mark at resume.
sub _pausedForChangeMark {
    my ($client) = @_;
    return 1 if ($client->pluginData('connectSessionPaused') // 0) == 1;
    my $ts = $client->pluginData('connectChangedLmsUnpauseTs') || 0;
    return ($ts && Time::HiRes::time() - $ts <= CHANGED_UNPAUSE_CARRY_S) ? 1 : 0;   # 101-08 unpause window
}

sub _setChangedWhilePaused {
    my ($client, $why) = @_;
    return unless $client;
    my $be = eval {
        require Plugins::SpotOn::Unified::DaemonManager;
        Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
    };
    return unless $be && $be->capabilities->{connectClaimGate};
    if ($client->pluginData('connectChangedWhilePaused') // 0) {
        # 101-08 SM247-FIX: a second reason (a seek, another change) - the mark no longer waits to be withdrawn
        my $at = $client->pluginData('connectPausedAt');
        delete $at->{relink} if ref $at;   # 101-08 relink second reason
        return;
    }
    $client->pluginData(connectChangedWhilePaused => 1);
    main::INFOLOG && $log->is_info && $log->info(
        "changed-while-paused mark set (" . ($client->id // '?') . ") by " . ($why // '?')
    );
    return;
}

sub _clearChangedWhilePaused {
    my ($client, $why) = @_;
    return unless $client;
    $client->pluginData(connectPausedAt => 0) if ref $client->pluginData('connectPausedAt');
    $client->pluginData(connectChangedLmsUnpauseTs => 0);   # 101-08 A1-CR-02: the carry goes with the mark
    return unless ($client->pluginData('connectChangedWhilePaused') // 0);
    $client->pluginData(connectChangedWhilePaused => 0);
    main::INFOLOG && $log->is_info && $log->info(
        "changed-while-paused mark cleared (" . ($why // '?') . ") for " . ($client->id // '?')
    );
    return;
}

# _withdrawChangedWhilePaused($client, $loaded, $title) -- 101-08 SM247-FIX (the sibling of 101-09's title wait of the
# pending seek): the third writer of the mark. The change that set it named $loaded, the next one names the paused
# title $title again: under librespot that is ONE relinked title (`change <loaded>` from TrackChanged, `change <title>`
# from Playing), reloaded while paused - not another item. A title that is not relinked sends no change at all for the
# same reload, so the mark goes; the pause record (connectPausedAt) and the unpause carry stay.
# 101-08 RR6-WR-A1-2: provisionally. The pair says "same title", not "same position": a load with play from 0:00 (the
# user taps the paused title in the app) sends the same pair, and its position arrives only with the `resume <pos>`.
# So the pause record keeps `withdrawn`, and the resume puts the mark back unless it resumes within SEEK_THRESHOLD of
# the pause position (the restart as before the withdrawal; a wrong "changed" only costs that restart).
sub _withdrawChangedWhilePaused {
    my ($client, $loaded, $title) = @_;
    return unless $client && ($client->pluginData('connectChangedWhilePaused') // 0);
    $client->pluginData(connectChangedWhilePaused => 0);
    my $at = $client->pluginData('connectPausedAt');
    $at->{withdrawn} = 1 if ref $at;   # 101-08 withdrawn note
    main::INFOLOG && $log->is_info && $log->info(
        "changed-while-paused mark withdrawn (relinked title: " . ($loaded // '?') . " is the loaded id of "
        . ($title // '?') . ") for " . ($client->id // '?')
    );
    return;
}

# _posbarRenotify($client) -- 101-07 (GH #236, D-15): the one extra position announcement after a Previous. A
# `['newmetadata']` notification only: no `time`, `playlist pause` or `playlist newsong`, so _onSeek, _onPause and
# _onNewSong are not re-entered (101-08 A1-IN-01: the plugin's only newmetadata listener is
# ChristmasGreeting::onNewMetadata, Plugin.pm, which only re-arms its own timer, as for the seek's newmetadata).
# One per Previous (the stamp goes). The stamp is written only for a /control/prev sent ok under the claim gate
# with the claim held (_onPlaylistJump).
sub _posbarRenotify {
    my ($client) = @_;
    return unless $client;
    $client->pluginData(connectPrevSentTs => 0);
    Slim::Control::Request::notifyFromArray($client, ['newmetadata']);   # 101-07 renotify
    main::INFOLOG && $log->is_info && $log->info(
        "Previous: position re-announced once the offset is final (" . ($client->id // '?') . ")"
    );
    return;
}

# _forwardPlayAfterGuardStop($client, $be, $via) -- 101-04 (GH #247, D-08): an LMS play from STOPPED (`play` ->
# playcontrolCommand -> `playlist jump <index>`, or Material's `playlist jump <current index>`) after the GH #230 guard
# stop reaches the daemon as ONE /control/play, so the session resumes at its pause point. Conditions: claim held,
# session paused, guard-stop mark set (the plugin's own stop, not the user's: a user stop cleared it, A7), the 96.3
# state gate (LMS neither paused, stopped nor strictly playing at delivery: BUFFERING after the re-open of a play from
# STOPPED) and the own-entry gate (the re-open's fresh Song is the player's own live entry, GH #250 row a; 101-08
# A1-WR-02: _isOwnLiveConnectEntry, not the looser _songIsLiveConnect, which passes a foreign Connect entry). One play
# per mark: the mark is cleared on the forward, so the `play` notification and the jump's own one cannot both send.
# Returns 1 when it forwarded, else 0 (the caller goes on as before).
sub _forwardPlayAfterGuardStop {
    my ($client, $be, $via) = @_;
    return 0 unless $client && $be && $be->capabilities->{connectClaimGate};
    return 0 unless __PACKAGE__->isSpotifyConnect($client);
    return 0 unless ($client->pluginData('connectSessionPaused') // 0) == 1;
    return 0 unless ($client->pluginData('connectGuardStop') // 0);
    return 0 if $client->isPaused || $client->isStopped || $client->isPlaying(1);   # 101-04 guard state gate (96.3)
    return 0 unless _isOwnLiveConnectEntry($client);   # 101-08 A1-WR-02 own-entry gate
    $client->pluginData(connectSessionPaused => 0);
    $client->pluginData(connectFollowUpPause => 0);
    $client->pluginData(connectPausedSeek => 0);   # inline, as _onLmsPlay does (the one-writer keeps its seven sites)
    _clearGuardStop($client, 'forwarded');
    main::INFOLOG && $log->is_info && $log->info(
        "LMS play after the GH #230 guard stop (" . ($via // '?') . ") - forwarding play to daemon after the guard stop ("
        . $client->id . ")"
    );
    my $outcome = $be->control('play', source => 'lms_play_after_guard_stop');
    main::INFOLOG && $log->is_info && $log->info(
        "LMS play on paused Connect session - control(play) -> " . ($outcome // 'undef') . " (" . $client->id . ")"
    );
    return 1;
}

# _setPendingSeek($client, $ms, $url) / _clearPendingSeek($client, $why) -- 101-04 (GH #247, D-09): the ONE writer
# pair of connectPendingSeek ({ ms, at, url }): an LMS seek while the session is moved away (claim released, no peer
# holds it, LMS on its own last Connect entry) is remembered here, the last seek wins; _transferConfirmed applies it
# once after the pull-back (_pendingSeekAfterConfirm). Dropped after PENDING_SEEK_TTL (ttl), on a start/change that is
# not the pull-back (session_change), at the session end of another entry (session_change), on the user's own LMS
# stop (user_stop) and when the pull-back falls back to Browse (pullback_fallback, ProtocolHandler's waiter, 101-08). No LMS-side position is written for it: LMS's bar follows the daemon's seek event after the apply
# (the existing startOffset adjust). Written and logged only on change.
# 101-09: _waitPendingSeek is the third writer (the same record plus `wait`, see there).
sub _setPendingSeek {
    my ($client, $ms, $url) = @_;
    return unless $client && defined $ms;
    # 101-08 A1-CR-01: the title the seek was made on (eventTrackUri), checked against the confirming item.
    $client->pluginData(connectPendingSeek => {
        ms => $ms, at => Time::HiRes::time(), url => $url, item => ($client->pluginData('eventTrackUri') // ''),
    });
    main::INFOLOG && $log->is_info && $log->info(
        "seek remembered for the pull-back: $ms ms (" . ($client->id // '?') . ")"
    );
    return;
}

sub _clearPendingSeek {
    my ($client, $why) = @_;
    return unless $client && ref $client->pluginData('connectPendingSeek') eq 'HASH';
    $client->pluginData(connectPendingSeek => 0);
    if (($why // '') eq 'applied') {
        main::DEBUGLOG && $log->is_debug && $log->debug("pending seek cleared (applied) for " . ($client->id // '?'));
    }
    else {
        main::INFOLOG && $log->is_info && $log->info(
            "pending seek dropped (" . ($why // '?') . ", " . ($client->id // '?') . ")"
        );
    }
    return;
}

# _waitPendingSeek($client, $p, $url, $cmd, $itemUri) -- 101-09 (rig sm247, V2 seek_not_applied): the pull-back was
# confirmed by an event that names ANOTHER id than the one the seek was made on. Under librespot that does not say
# "another title": `start` (and a `change` sent from PlayerEvent::TrackChanged) carries the id of the LOADED file, a
# relinked title has a second id, the title's own, and that one follows as `change <title id> <loaded id>` (sent from
# PlayerEvent::Playing; it is also what eventTrackUri holds). So the record is kept and marked as waiting: `wait`
# (the stamp) and `url` (the entry the pull-back was confirmed on, the start's own `playlist play` when it issued
# one). The next `change` decides (_pendingSeekAfterConfirm), the end of the wait drops it (_pendingSeekWaitOver).
sub _waitPendingSeek {
    my ($client, $p, $url, $cmd, $itemUri) = @_;
    my $now = Time::HiRes::time();
    $client->pluginData(connectPendingSeek => { %$p, url => $url, wait => $now });
    main::INFOLOG && $log->is_info && $log->info(
        "pending seek waits for the title: " . ($cmd // '?') . " names " . (_itemId($itemUri) || 'no item')
        . ", the seek was made on " . _itemId($p->{item}) . " (" . ($client->id // '?') . ")"
    );
    require Slim::Utils::Timers;
    Slim::Utils::Timers::setTimer($client, $now + PENDING_SEEK_TITLE_WAIT_S, \&_applyPendingSeek, undef, $now);   # 101-09 wait end
    return;
}

# _pendingSeekAfterConfirm($client, $cmd, $pullback, $issuedPlay, $itemUri) -- 101-04 (GH #247, D-09): called by
# _transferConfirmed after the role. A pending seek is applied only by the confirmation of a pull-back that was in
# flight ($pullback), younger than PENDING_SEEK_TTL, and for the entry it was remembered on (its url is still the
# last play URL; when the start issued its own `playlist play` the entry was just replaced by that start of the same
# session). It is sent one tick later (after the waiters, which run from their own zero-delay timer) through the
# librespot seek path; the mark is cleared here, so a second confirmation applies nothing.
# 101-08 A1-CR-01: a seek remembered on a known title is applied only when the confirming item ($itemUri, the
# start/change event's own item) is that title.
# 101-09 (rig sm247): another or an unknown item does not drop it at once, the seek waits for the title id
# (_waitPendingSeek). While it waits the pull-back is confirmed already and only a `change` decides: on the entry
# the pull-back was confirmed on, inside PENDING_SEEK_TITLE_WAIT_S and naming the remembered title it applies the
# seek, any other start/change drops it (session_change). A1-CR-01 holds: the seek only goes to the title it was
# made on.
sub _pendingSeekAfterConfirm {
    my ($client, $cmd, $pullback, $issuedPlay, $itemUri) = @_;
    my $p = $client ? $client->pluginData('connectPendingSeek') : undef;
    return unless ref $p eq 'HASH';
    if (Time::HiRes::time() - ($p->{at} // 0) > PENDING_SEEK_TTL) {   # 101-04 pending ttl
        _clearPendingSeek($client, 'ttl');
        return;
    }
    my $last = __PACKAGE__->lastConnectPlayUrl($client);
    # 101-08 RR1-WR-A1-1: ids, not URIs - librespot's item is always spotify:track:<id>, while eventTrackUri of an
    # episode is flipped to spotify:episode:<id> after the getTrack 404 (_fetchTrackMetadata).
    my $seekId = _itemId($p->{item});
    if ($p->{wait}) {   # 101-09 title wait
        require Slim::Utils::Timers;
        Slim::Utils::Timers::killTimers($client, \&_applyPendingSeek);   # 101-09 wait end: decided here
        my $named = ($cmd // '') eq 'change'
            && Time::HiRes::time() - $p->{wait} <= PENDING_SEEK_TITLE_WAIT_S   # 101-09 wait window
            && defined $last && defined $p->{url} && $last eq $p->{url}   # 101-09 wait entry
            && _itemId($itemUri) eq $seekId;   # 101-09 wait title
        unless ($named) {
            _clearPendingSeek($client, 'session_change');
            return;
        }
    }
    else {
        unless ($pullback && ($issuedPlay || (defined $last && defined $p->{url} && $last eq $p->{url}))) {   # 101-04 pending url
            _clearPendingSeek($client, 'session_change');
            return;
        }
        if ($seekId ne '' && _itemId($itemUri) ne $seekId) {   # 101-08 pending item
            _waitPendingSeek($client, $p, $last, $cmd, $itemUri);   # 101-09 title wait
            return;
        }
    }
    _clearPendingSeek($client, 'applied');
    require Slim::Utils::Timers;
    Slim::Utils::Timers::setTimer($client, Time::HiRes::time(), \&_applyPendingSeek, $p->{ms});
    return;
}

# _applyPendingSeek($client, $ms, $wait) -- the timer target of the pending seek (101-04, D-09): one tick after the
# confirmation with the seek ($ms). 101-09: without $ms it is the end of the title wait stamped $wait
# (_waitPendingSeek arms it PENDING_SEEK_TITLE_WAIT_S ahead).
sub _applyPendingSeek {
    my ($client, $ms, $wait) = @_;
    return _pendingSeekWaitOver($client, $wait) unless $client && defined $ms;
    unless (__PACKAGE__->isSpotifyConnect($client)) {
        main::INFOLOG && $log->is_info && $log->info(
            "pending seek dropped (no_claim, " . ($client->id // '?') . ")"
        );
        return;
    }
    main::INFOLOG && $log->is_info && $log->info(
        "pending seek applied after transfer-back: $ms ms (" . $client->id . ")"
    );
    _forwardLibrespotSeek($client, $ms);
    return;
}

# _pendingSeekWaitOver($client, $wait) -- 101-09: the end of the title wait stamped $wait. No change named the
# title in time, so the pull-back did not bring the title the seek was made on: dropped (session_change). A seek
# that is gone by now, or one that waits since another stamp, is left alone.
sub _pendingSeekWaitOver {
    my ($client, $wait) = @_;
    my $p = ($client && $wait) ? $client->pluginData('connectPendingSeek') : undef;
    _clearPendingSeek($client, 'session_change') if ref $p eq 'HASH' && ($p->{wait} // 0) == $wait;   # 101-09 wait stamp
    return;
}

# bindConnectClaim($class, $client, $source) -- D-D1 (83.1-02 Task 1): the
# ONE write path for the Soloist Connect claim (%_claim, per player, 90.1-03).
# Called from Control's transfer-class handler (_onFrameDeviceChanged,
# is_active:true, source 'transfer') and from the resume re-entry path
# below (source 'resume'). The generic `spottyconnect start` dispatch no
# longer writes here for a Soloist helper (see the cmd eq 'start' branch) --
# D-D2's conflict-vs-clean distinction lives in this sub so both callers
# share it.
sub bindConnectClaim {
    my ($class, $client, $source) = @_;
    return unless $client;
    $client = $client->master if $client->can('master');

    my $now = Time::HiRes::time();

    my @peers = _claimGroupPeers($client);
    for my $oldId (@peers) {
        # D-D2: last message wins -- protokolliert statt still ueberschrieben.
        # Distinguish a CLEAN handover (the old player's own Control is no
        # longer mid-session) from an UNCLEAN one (the old Control still
        # thinks it is live) -- Messung B's validity boundary covers only
        # "ein sauberer Einzeltransfer"; this branch is what happens outside
        # that boundary (two fast switches, a dropped connection with a
        # fresh sign-in, or two simultaneous reports).
        my $unclean  = 0;

        # 84-08 (SEAM-6.2): the OLD player's backend role answers "still
        # live?" (state mode connect + active); a backend without a player
        # engine (librespot: mode undef) always takes the clean path.
        eval {
            require Plugins::SpotOn::Unified::DaemonManager;
            my $oldClient = Slim::Player::Client::getClient($oldId);
            my $oldBe     = $oldClient ? Plugins::SpotOn::Unified::DaemonManager->backendFor($oldClient) : undef;
            my $oldSt     = $oldBe ? $oldBe->state : {};
            if (($oldSt->{mode} // '') eq 'connect' && $oldSt->{active}) {
                $unclean = 1;

                my $detail = (defined $_lastBindAt && ($now - $_lastBindAt) < 1)
                    ? sprintf(' (within %dms)', int(($now - $_lastBindAt) * 1000))
                    : '';

                $log->warn(
                    "Connect claim: last message wins -- " . $client->id . " replaces " . $oldId
                    . " while " . $oldId . " still reports an active session (D-D2)" . $detail
                );
                $oldBe->notify('recordErrorOnce', key => 'claim-conflict:' . $oldId, level => 'warn',
                    message => $oldId . ": Connect claim: last message wins -- " . $client->id
                    . " replaces it while " . $oldId . " still reports an active session (D-D2)");
                # The loser merely lost the claim -- its OWN daemon will
                # report is_active:false itself; do not emit stop for it
                # (that would be the player engine's job for a real session end).
                $oldBe->notify('claimLost', reason => 'last-message-wins');
            }
            1;
        };

        unless ($unclean) {
            main::INFOLOG && $log->is_info && $log->info(
                "Connect claim: last message wins -- " . $client->id . " replaces " . $oldId
            );
        }
    }

    # 90.1-03 (D-01): the holders that stay -- another account, or an unknown one
    # (D-02) -- are logged once each; they keep their claim.
    my %isPeer = map { $_ => 1 } @peers;
    for my $keptId (sort { $a cmp $b } grep { $_ ne $client->id && !$isPeer{$_} } keys %_claim) {
        main::INFOLOG && $log->is_info && $log->info(
            "Connect claim: kept " . $keptId . " (other account) while " . $client->id . " binds"
        );
    }
    delete $_claim{$_} for @peers;
    $_claim{ $client->id } = 1;
    $_lastBindAt = $now;

    # 84.1-08 (WR-02, D-02): record the Song that was playing AT THIS
    # CONNECT ENTRY, held weakly. _onNewSong compares an announced song
    # against this one by object identity -- a title-change re-announce of
    # the SAME song (LMS reuses the Song object, Info.pm:520-534) never
    # ends the session, while a fresh Song (a real content switch, even to
    # the same url -- _getNextTrack always creates a new object) does.
    if ($client->can('playingSong') && (my $entrySong = $client->playingSong())) {
        $_connectEntrySong{ $client->id } = $entrySong;
        weaken($_connectEntrySong{ $client->id });
    }
    else {
        delete $_connectEntrySong{ $client->id };
    }

    # 90.1 review WR-03 (a): a Don't Stop the Music timer armed before this session (DSTM's onPlaylistChange arms it at
    # half the remaining time of a one-title play) would fire into it. LMS's dontStopTheMusic does not ask the conflict
    # hook (disableDSTM) when its timer fires: it calls the provider, and an empty answer makes LMS append
    # `randomplay://track`. Every session entry binds here, so the pending timer dies with the bind. Nothing in the
    # queue is touched (D-14). DSTM keys its timer on the master client ($client is the master here).
    if (defined &Slim::Plugin::DontStopTheMusic::Plugin::dontStopTheMusic) {
        Slim::Utils::Timers::killTimers($client, \&Slim::Plugin::DontStopTheMusic::Plugin::dontStopTheMusic);
    }

    main::INFOLOG && $log->is_info && $log->info(
        "Connect claim: bound " . $client->id . " source=" . ($source // '?')
    );
}

# _isConnectEntrySong($client, $song) -- WR-02 (D-02): true only when
# $song is the SAME object (refaddr) as the one recorded at this client's
# most recent bindConnectClaim. Never a url comparison (a re-started
# station is new content, N6b) and never a clock read (Pitfall 4). An
# undef stored entry (freed weak ref, or none recorded) never matches.
sub _isConnectEntrySong {
    my ($client, $song) = @_;
    return 0 unless $client && $song;
    my $entry = $_connectEntrySong{ $client->id };
    return 0 unless defined $entry;
    return (refaddr($entry) == refaddr($song)) ? 1 : 0;
}

# releaseConnectClaim($class, $client, $source) -- public counterpart to
# bindConnectClaim (D-D1). 83.1-07: the legacy underscore-prefixed one-line
# alias that used to wrap this call (0 callers -- git grep proves) is removed.
sub releaseConnectClaim {
    my ($class, $client, $source) = @_;
    return unless $client;
    $client = $client->master if $client->can('master');
    _settleCancel($client, 'claim_release');    # 84.3-01: no grace settle after the claim is gone
    # 84.2-05: hygiene clear of the one-shot dispatch marker -- unconditional (a
    # release without a bound claim, e.g. ProtocolHandler's browse-entry release
    # on every Browse getNextTrack, clears it too). False scalar, never undef
    # (pluginData treats undef as a read).
    $client->pluginData(connectOwnPlayUri => '');
    # 79-70 BR4-03 (GH #151): the saved pre-Connect power state belongs to ONE session. The normal end
    # (Connect's own `stop inactive` handler releases with 'inactive' right after _restorePowerAfterConnect, GH #216,
    # and Soloist's Control repeats it) hands it to the power-off wait; any other release
    # (foreign content, a Browse entry, ...) ends the session without that path, so a saved "was off" would
    # survive into a LATER session of a player that was on and power it off. Unconditional on the claim: the
    # Browse entry releases without a bound claim too, and Browse playback is "other playback" for the wait.
    # 79-70 BR4-R1-01: the 'inactive' exemption holds only while the `stop inactive` handler really took the state
    # over, i.e. a wait is armed (every other branch of _restorePowerAfterConnect clears the state). Control releases
    # with 'inactive' even when its `stop inactive` emission was dropped (Connect switched off for the player,
    # _emitAllowed); then nothing consumed the state and it must go like any other stale one.
    $class->discardPowerState($client, "claim released (" . ($source // '?') . ")")
        unless ($source // '') eq 'inactive' && $_powerOffArmed{ $client->id };
    if ($_claim{ $client->id }) {
        delete $_claim{ $client->id };
        $client->pluginData(pendingConnect => 0);
        main::INFOLOG && $log->is_info && $log->info(
            "Connect claim: released " . $client->id . " source=" . ($source // '?')
        );
    }
}

# discardPowerState($class, $client, $reason) -- 79-70 BR4-03 (GH #151): the saved pre-Connect power state and a
# pending power-off wait are dropped WITHOUT powering anything off. Called where a Connect session ends without the
# `stop inactive` marker: releaseConnectClaim for every reason except an 'inactive' release that finds
# an armed wait, and Control::shutdown of a Connect session (daemon gone, restart, backend switch). The safe direction: a dropped state means the player is left as it
# is (the opt-in never powers off on a guess). A no-op when nothing is saved or armed.
sub discardPowerState {
    my ($class, $client, $reason) = @_;
    return unless $client;
    $client = $client->master if $client->can('master');

    my $armed = $_powerOffArmed{ $client->id };
    return unless $armed || defined _prevPowerGet($client);

    _powerOffCancel($client, $reason // 'session ended');
    _prevPowerClear($client);
    main::INFOLOG && $log->is_info && $log->info(
        "Discarding saved pre-Connect power state for " . $client->id . " - session ended without the inactive marker ("
        . ($reason // '?') . ") (GH #151)"
    );
    return;
}

# _isDeadHistoryUrl($url)
# Returns true if a spoton://connect-* URL is a dead history record (not a live session).
# Detection: cache entry with spotifyUri field exists — set by _fetchTrackMetadata.
# NOTE: live Connect tracks ALSO get spotifyUri cached during playback. Callers must
# additionally check $song->pluginData('info') to distinguish live from history.
sub _isDeadHistoryUrl {
    my ($url) = @_;
    return 0 unless $url && $url =~ m{spoton://connect-};
    my $meta = $cache->get('spoton_meta_' . md5_hex($url));
    return ($meta && $meta->{spotifyUri}) ? 1 : 0;
}

# _songIsLiveConnect($song, $client) -- the live-stream classification _onPause hoisted (GH #159, GH #216 D-16)
# and 88-06's stop-inactive clause shares: the song's url (track url, else streamUrl) is a
# spoton://connect-* entry, and not a dead history record (a cached spotifyUri WITHOUT the
# live song's 'info' pluginData; a live track also gets its spotifyUri cached during playback,
# so the cache entry alone would false-positive).
# 101-04 (GH #250, D-06): every Song LMS creates in _getNextTrack (a re-fetch, a play from STOPPED) has no
# `info`, so the heuristic read the player's own live entry as dead history. With $client given (every caller
# passes it; the song is the client's playing song), the own live entry (_isOwnLiveConnectEntry) is live
# before the dead-history test.
sub _songIsLiveConnect {
    my ($song, $client) = @_;
    return 0 unless $song;
    my $url = $song->track->url || $song->streamUrl || '';
    return 0 unless $url =~ m{spoton://connect-};
    return 1 if $client && _isOwnLiveConnectEntry($client);   # 101-04 own live entry
    return (!$song->pluginData('info') && _isDeadHistoryUrl($url)) ? 0 : 1;
}

# _isOwnLiveConnectEntry($client) -- 101-04 (GH #250, D-06; RESEARCH Pattern 1): 1 only when the player's
# playing song is its OWN live Connect entry, read without the `info` pluginData: the url is a
# spoton://connect-* entry, equals lastConnectPlayUrl (the entry this module last put into `playlist play`),
# the Connect claim is held, the streamUrl is not a per-track Browse translation (spoton://track|episode:),
# and the backend role has connectClaimGate (librespot; Soloist plays per-track entries and is never asked).
# A genuine history entry (another URL with a cached spotifyUri) is not the own entry: the dead-history
# guard stays for it.
sub _isOwnLiveConnectEntry {
    my ($client) = @_;
    return 0 unless $client;
    my $song = $client->playingSong() or return 0;
    my $url = $song->track->url || $song->streamUrl || '';
    return 0 unless $url =~ m{^spoton://connect-};
    my $last = __PACKAGE__->lastConnectPlayUrl($client);
    return 0 unless defined $last && $last eq $url;   # 101-04 own url
    return 0 unless __PACKAGE__->isSpotifyConnect($client);   # 101-04 own claim
    return 0 if ($song->streamUrl || '') =~ m{^spoton://(?:track|episode):};   # 101-04 own per-track
    my $be = eval {
        require Plugins::SpotOn::Unified::DaemonManager;
        Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
    };
    return 0 unless $be && $be->capabilities->{connectClaimGate};
    return 1;
}

# _playsOwnLiveConnectStream($client) -- 88-06 (D-05): the player's playing song is its own LIVE
# connect stream and not a Browse fallback: a translated entry (getNextTrack set the song's
# streamUrl to spoton://track|episode:<id>) is the Browse playback of a history track, not
# the Connect session, even while its pluginData still carries the live song's 'info'.
sub _playsOwnLiveConnectStream {
    my ($client) = @_;
    my $song = $client ? $client->playingSong() : undef;
    return 0 unless _songIsLiveConnect($song, $client);
    my $streamUrl = $song->streamUrl || '';
    return ($streamUrl =~ m{^spoton://(?:track|episode):}) ? 0 : 1;
}

# _playsOwnPerTrackConnectEntry($client, $be) -- 97.3-02 (D-01 item 2): the per-track backend's (Soloist)
# counterpart of _playsOwnLiveConnectStream. Its Connect session plays spoton://track|episode:<id> entries, the
# URL shape of a Browse title as well; the role's own mode tells them apart (the resume handler's
# actuallyInConnect reads the same fact): mode connect with an observed track. The librespot role has no mode -> 0,
# so its rule (T-92-41: a buffering Browse title is never stopped) is unchanged.
sub _playsOwnPerTrackConnectEntry {
    my ($client, $be) = @_;
    return 0 unless $client && $be;
    my $st = eval { $be->state } || {};
    return 0 unless ($st->{mode} // '') eq 'connect' && $st->{observedTrack};
    my $song = $client->playingSong() or return 0;
    my $url = $song->track->url || $song->streamUrl || '';
    # 97.3-06 (review IN-03): the entry must be the session's own title, not any spoton://track|episode: entry
    # (an old Browse entry LMS stands on after a suppressed start is not the session's).
    my ($sessionId) = $st->{observedTrack} =~ m{^spotify:(?:track|episode):([^:?#/]+)};
    my ($entryId)   = $url =~ m{^spoton://(?:track|episode):([^:?#/]+)};
    return (defined $sessionId && defined $entryId && $entryId eq $sessionId) ? 1 : 0;
}

# _rememberConnectPlayUrl($client, $url) -- 88-06 (D-03): the spoton://connect-<ts> URL
# this module last put into `playlist play` for the player, stored per player (keyed by
# the master's id, like isSpotifyConnect) in the persistent plugin cache so the pull-back
# also applies after an LMS restart. ProtocolHandler::getNextTrack compares the entry LMS
# opens with it: only the player's OWN last Connect entry, opened as an explicit Play,
# may pull a moved session back (T-88-31). Any other URL is not stored.
# 88 review WR-04: a new entry also ends the "this entry's pull-back fell back to
# Browse" record ProtocolHandler keeps for the old one (connectPullbackFellBack;
# 0, not undef - LMS's pluginData does not write undef).
sub _rememberConnectPlayUrl {
    my ($client, $url) = @_;
    return unless $client && defined $url && $url =~ m{^spoton://connect-};
    $client = $client->master if $client->can('master') && $client->master;
    $cache->set('spoton_connect_last_' . $client->id, $url, 30 * 86400);
    $client->pluginData(connectPullbackFellBack => 0);
    return;
}

# _transferConfirmed($be, $client, $cmd, $issuedPlay, $itemUri) -- 88-06 (D-03): tell the backend role that
# the session reached this player (`start`/`change`) and whether the handler issued its own
# `playlist play`. Only the librespot role owns a pull-back (D-06: a role without
# transferConfirmed, Soloist, is not asked); the role delivers the outcome to the open that
# waits for it, one main-loop tick after this handler finished its own commands.
# 101-04 (GH #247, D-09): it is also the one consumer of connectPendingSeek (_pendingSeekAfterConfirm); whether a
# pull-back was in flight is read before the role ends it.
sub _transferConfirmed {
    my ($be, $client, $cmd, $issuedPlay, $itemUri) = @_;
    return unless $be && $be->can('transferConfirmed');
    my $pullback = ($be->can('transferPending') && $be->transferPending($client)) ? 1 : 0;
    $be->transferConfirmed($client, $cmd, $issuedPlay ? 1 : 0);
    _pendingSeekAfterConfirm($client, $cmd, $pullback, $issuedPlay, $itemUri);
    return;
}

# lastConnectPlayUrl($class, $client) -- the stored URL or undef (88-06).
sub lastConnectPlayUrl {
    my ($class, $client) = @_;
    return unless $client;
    $client = $client->master if $client->can('master') && $client->master;
    return $cache->get('spoton_connect_last_' . $client->id);
}

# shutdown($class)
# Cleanly unsubscribes all event handlers.
# Daemon shutdown is handled by Unified::DaemonManager via Plugin.pm shutdownPlugin().
sub shutdown {
    if ($initialized) {
        Slim::Control::Request::unsubscribe(\&_onNewSong);
        Slim::Control::Request::unsubscribe(\&_onPause);
        Slim::Control::Request::unsubscribe(\&_onVolume);
        Slim::Control::Request::unsubscribe(\&_onSeek);
        Slim::Control::Request::unsubscribe(\&_onPlaylistJump);
        Slim::Control::Request::unsubscribe(\&_onLmsStop);
        Slim::Control::Request::unsubscribe(\&_onLmsClear);
        Slim::Control::Request::unsubscribe(\&_onLmsPlaylistChanged);
        Slim::Control::Request::unsubscribe(\&_onPower);
        Slim::Control::Request::unsubscribe(\&_onLmsPlay);

        # 92-06 (84 review WR-02, closes 79 IN-02/IN-03): a pending hold's _holdCheck timer
        # must not outlive the subscribers - its cap fallback could start a title after
        # shutdown. Kill the timer of every open hold (the client is resolved by id; one that
        # is gone took its timers with it), then empty the hold state.
        for my $holdId (keys %_hold) {
            my $holdClient = Slim::Player::Client::getClient($holdId);
            Slim::Utils::Timers::killTimers($holdClient, \&_holdCheck) if $holdClient;
        }
        %_hold = ();

        %_claim = ();
        %_connectEntrySong = ();
        $initialized = 0;
    }
}

# ---------------------------------------------------------------------------
# Private helpers
# ---------------------------------------------------------------------------

# H7: newTrack lifecycle helpers.
# _armNewTrackFallback: called wherever newTrack => 1 is set — guarantees the
# flag clears within NEW_TRACK_FALLBACK seconds even if the metadata callback
# never completes (API failure, early return).
sub _armNewTrackFallback {
    my ($client) = @_;
    Slim::Utils::Timers::killTimers($client, \&_clearNewTrack);
    Slim::Utils::Timers::setTimer($client,
        Time::HiRes::time() + NEW_TRACK_FALLBACK, \&_clearNewTrack);
}

# Timer callback — clears the flag after the fallback window.
sub _clearNewTrack {
    my ($client) = @_;
    main::DEBUGLOG && $log->is_debug && $log->debug(
        "newTrack fallback timer fired - clearing flag for " . $client->id . " (H7)");
    $client->pluginData(newTrack => 0);
}

# _finishNewTrack: normal-path clear — kills the fallback timer and clears the flag.
sub _finishNewTrack {
    my ($client) = @_;
    Slim::Utils::Timers::killTimers($client, \&_clearNewTrack);
    $client->pluginData(newTrack => 0);
}

# ---------------------------------------------------------------------------
# 84.3-01: Connect context-end settle (D-01..D-07).
#
# At a Connect context end Spotify sends a pause ('stop' event) and the stop
# branch forwards ['pause',1] to LMS. When LMS is rebuffering at that moment
# (StreamingController Pause row BUFFERING -> _NoOp, SC:133-139) the pause is
# discarded and LMS stays BUFFERING for good: the C5 race. These subs detect
# exactly that state right after the pause and settle it with one source-marked
# ['stop']. Every LMS accessor is read through can() (D-05 "when in doubt,
# wait"): a double or an older LMS without it means no settle, never a die --
# a die here would abort the stop branch after the pause.
# ---------------------------------------------------------------------------

# _lmsController($client) -- the StreamingController, or undef (no accessor).
sub _lmsController {
    my ($client) = @_;
    return undef unless $client->can('controller');
    my $ctl = $client->controller;
    return (blessed($ctl) ? $ctl : undef);
}

# _settleSongUrl($client) -- the playing song's track url, '' when unreadable.
sub _settleSongUrl {
    my ($client) = @_;
    my $song = $client->can('playingSong') ? $client->playingSong : undef;
    return '' unless blessed($song) && $song->can('track');
    my $track = $song->track;
    return '' unless blessed($track) && $track->can('url');
    my $url = $track->url;
    return (defined $url ? $url : '');
}

# _ctxEndSnapshot($client) -- the LMS clock, duration, url and buffer fullness
# at the stop instant, taken BEFORE the pause is sent (KF-3: the seek echo
# zeroes the clock 3 ms after the stop, so it is never read later). undef when
# the duration is unknown (episode, no controller): D-05, never settle.
sub _ctxEndSnapshot {
    my ($client) = @_;
    my $ctl = _lmsController($client);
    return undef unless $ctl && $ctl->can('playingSongDuration') && $ctl->can('playingSongElapsed');
    my $duration = $ctl->playingSongDuration;
    return undef unless defined $duration && $duration > 0;

    return {
        songTime => ($ctl->playingSongElapsed // 0),
        duration => $duration,
        uri      => _settleSongUrl($client),
        fullness => ($client->can('bufferFullness') ? $client->bufferFullness : undef),
    };
}

# _isCtxEnd($snap) -- D-04, the ONE context-end discriminator: the LMS clock at
# the stop instant is within CTX_END_MARGIN_S of the title duration.
sub _isCtxEnd {
    my ($snap) = @_;
    return ($snap && $snap->{songTime} >= $snap->{duration} - CTX_END_MARGIN_S) ? 1 : 0;
}

# _stuckRebuffer($client) -- LMS reports "playing" (non-strict) but the strict
# isPlaying(1) is false and the controller says rebuffering (buffering() == 2,
# SC:1697-1702): the state the discarded pause leaves behind.
sub _stuckRebuffer {
    my ($client) = @_;
    return 0 unless $client->isPlaying && !$client->isPlaying(1);
    my $ctl = _lmsController($client);
    return 0 unless $ctl && $ctl->can('buffering');
    return (($ctl->buffering // 0) == 2) ? 1 : 0;
}

# _neverStarted($client) -- 79-51 runaway D3 (E6): LMS reports "playing" (non-strict), the strict isPlaying(1) is
# false and the controller says INITIAL buffering (buffering() == 1, SC:1697-1702): the playing song has not started
# output yet. The same accessor pair _stuckRebuffer reads, the other value (1 instead of 2).
sub _neverStarted {
    my ($client) = @_;
    return 0 unless $client->isPlaying && !$client->isPlaying(1);
    my $ctl = _lmsController($client);
    return 0 unless $ctl && $ctl->can('buffering');
    return (($ctl->buffering // 0) == 1) ? 1 : 0;
}

# _settleCheck($client, $snap) -- called right after the stop branch's
# ['pause',1]. One info line per evaluation records the outcome and the
# discriminator (PASS-by-pause runs are recorded too).
sub _settleCheck {
    my ($client, $snap) = @_;

    my $paused  = ($client->can('isPaused')  && $client->isPaused)  ? 1 : 0;
    my $stopped = ($client->can('isStopped') && $client->isStopped) ? 1 : 0;
    my $synced  = ($client->can('isSynced')  && $client->isSynced)  ? 1 : 0;
    my $stuck   = _stuckRebuffer($client);
    my $ctl     = _lmsController($client);
    my $state   = $paused ? 'paused' : $stopped ? 'stopped' : $stuck ? 'rebuffering'
                : ($ctl && $ctl->can('buffering') && ($ctl->buffering // 0) == 1) ? 'buffering'
                : $client->isPlaying ? 'playing' : '-';

    my $log_outcome = sub {
        my ($outcome) = @_;
        main::INFOLOG && $log->is_info && $log->info(sprintf(
            'Connect: context-end check -- %s %s songTime=%s duration=%s state=%s stuck=%d',
            $outcome, $client->id,
            ($snap ? sprintf('%.3f', $snap->{songTime}) : '-'),
            ($snap ? sprintf('%.3f', $snap->{duration}) : '-'),
            $state, $stuck,
        ));
    };

    unless ($snap)              { $log_outcome->('no settle (duration_unknown)'); return; }
    if ($synced)                { $log_outcome->('no settle (synced)');           return; }   # D-05: unmeasured, deferred
    if ($paused)                { $log_outcome->('no settle (pause_honoured)');   return; }
    if ($stopped)               { $log_outcome->('no settle (stopped)');          return; }
    unless (_isCtxEnd($snap))   { $log_outcome->('no settle (not_context_end)');  return; }

    if ($stuck) {
        $log_outcome->('settling');
        _settleNow($client, $snap, 'immediate');
        return;
    }

    # D-02: a context end, LMS still playing-but-not-stuck -- the discarded pause may only
    # show up a moment later. ONE grace timer re-validates from this snapshot (never the LMS
    # clock, KF-3: the seek echo zeroes it); one timer per client at most.
    $client->pluginData(connectCtxEnd => { %$snap });   # 84.3-rev IN-03: ONE fullness field, the snapshot's
    Slim::Utils::Timers::killTimers($client, \&_settleFire);
    Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + SETTLE_GRACE_S, \&_settleFire);
    $log_outcome->('grace armed');
    return;
}

# _settleFire($client) -- the grace timer callback. Re-validates the LMS state from the
# stored snapshot and settles at most once; any veto settles nothing.
sub _settleFire {
    my ($client) = @_;

    my $ctx = $client->pluginData('connectCtxEnd');
    $client->pluginData(connectCtxEnd => 0);      # false scalar, never undef (a read)
    return unless ref($ctx) eq 'HASH';            # cancelled meanwhile

    my $skip = sub {
        my ($reason) = @_;
        main::INFOLOG && $log->is_info && $log->info(
            "Connect: context-end check -- grace skipped ($reason) " . $client->id
        );
    };

    return $skip->('url_changed')      if _settleSongUrl($client) ne $ctx->{uri};
    return $skip->('claim_released')   unless __PACKAGE__->isSpotifyConnect($client);
    return $skip->('session_resumed')  unless ($client->pluginData('connectSessionPaused') // 0) == 1;
    return $skip->('not_stuck')        unless _stuckRebuffer($client);
    return $skip->('synced')           if $client->can('isSynced') && $client->isSynced;
    my $fullness = $client->can('bufferFullness') ? $client->bufferFullness : undef;
    return $skip->('fullness_unknown') unless defined $fullness && defined $ctx->{fullness};
    if ($fullness > $ctx->{fullness}) {
        # 84.3-rev WR-01: the stop-instant fullness is a start-buffering reading and not comparable
        # with the post-underrun residue, so the FIRST growth is a deferral, not a verdict: re-arm
        # ONCE with the current fullness as the new baseline (still one timer per client, D-02).
        # A second growth is a real "LMS is recovering" and stays terminal.
        return $skip->('data_arriving') if $ctx->{rearmed};
        $client->pluginData(connectCtxEnd => { %$ctx, fullness => $fullness, rearmed => 1 });
        Slim::Utils::Timers::killTimers($client, \&_settleFire);
        Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + SETTLE_GRACE_S, \&_settleFire);
        # 84.3-rev IN-05: old -> new, because the re-armed settle's warn line only shows the new
        # baseline and the stop-instant reading would otherwise be lost
        main::INFOLOG && $log->is_info && $log->info(
            "Connect: context-end check -- grace re-armed (data_arriving) fullness="
            . $ctx->{fullness} . '->' . $fullness . ' ' . $client->id
        );
        return;
    }

    _settleNow($client, $ctx, 'grace');
    return;
}

# _settleCancel($client, $why) -- drop an armed grace timer and its snapshot. Safe on every
# client double: a killTimers plus a pluginData read only.
sub _settleCancel {
    my ($client, $why) = @_;
    return unless $client;
    Slim::Utils::Timers::killTimers($client, \&_settleFire);
    if ($client->pluginData('connectCtxEnd')) {
        $client->pluginData(connectCtxEnd => 0);
        main::INFOLOG && $log->is_info && $log->info(
            "Connect: context-end check -- grace cancelled ($why) " . $client->id
        );
    }
    return;
}

# _settleNow($client, $snap, $via) -- the settle itself: a plain, source-marked
# ['stop'] (D-03/D-06). No playlist clear, no power request, no session-end
# power restore; connectSessionPaused and the Connect claim stay untouched.
# Loop prevention is _onLmsStop's existing early return for our own source.
sub _settleNow {
    my ($client, $snap, $via) = @_;

    # 84.3-rev IN-02: an earlier-armed grace timer of this client must not fire after the settle
    _settleCancel($client, 'settled');

    $log->warn(sprintf(
        'Connect: context-end settle -- LMS discarded the pause while rebuffering, stopping %s via=%s songTime=%.3f duration=%.3f fullness=%s',
        $client->id, $via, $snap->{songTime}, $snap->{duration},
        (defined $snap->{fullness} ? $snap->{fullness} : '-'),
    ));

    my $stopReq = Slim::Control::Request->new($client->id, ['stop']);
    $stopReq->source(__PACKAGE__);
    $stopReq->execute();
    return;
}

# _currentSpotonTrackUrl($client)
# Returns the current song URL if it matches ^spoton://(?:track|episode):,
# or '' otherwise.  Uses track->url first (authoritative spoton:// URI),
# then streamUrl fallback — during a track transition only streamingSong
# carries the new URL, so check streamingSong before playingSong (Phase 44
# pattern).  Shared by the echo/confirmation guard in _connectEvent and
# plan 78-04's ownership criterion (82-05: _soloistBrowseWs itself is
# retired -- the bounded-model criterion it implemented now lives in
# Plugins::SpotOn::Soloist::Control's `mode`).
sub _currentSpotonTrackUrl {
    my ($client) = @_;
    return '' unless $client;
    $client = $client->master if $client->can('master');

    # Check streamingSong first (carries the new URL during a transition),
    # then fall back to playingSong (stable after the transition completes).
    for my $accessor (qw(streamingSong playingSong)) {
        my $song = $client->controller->$accessor();
        next unless $song;
        my $url = $song->track->url || '';
        return $url if $url =~ m{^spoton://(?:track|episode):};
    }
    return '';
}

# _seekPositionFromRequest($client, $request)
# Shared by the Connect and soloist-browse seek forwarders (GH #129
# pattern): extracts the absolute target position (seconds) from a
# ['time', N] request, resolving relative (+N/-N) deltas against the
# current songTime. Never negative.
sub _seekPositionFromRequest {
    my ($client, $request) = @_;

    my $newvalue = $request->getParam('_newvalue');
    my $position;
    if (defined $newvalue && $newvalue =~ /^[+-]/) {
        my $now = Slim::Player::Source::songTime($client) || 0;
        # 96.3 (WR-01): while PAUSED LMS (_JumpPaused) has already stored old + delta as the resume time and
        # songTime returns it, so the delta must not be added a second time. isPaused is read when the
        # notification is DELIVERED (one per idle pass), not when `time` ran: a `time +N` executed while PLAYING and a
        # pause executed before that delivery reads PAUSED here and forwards the old position without the delta (scripts,
        # or an app pause landing in the same pass; RR1-IN-01). The same helper serves Soloist connect (RR1-IN-02).
        $position = $client->isPaused ? $now : $now + $newvalue;
    } elsif (defined $newvalue) {
        $position = $newvalue;
    } else {
        $position = Slim::Player::Source::songTime($client) || 0;
    }
    $position = 0 if $position < 0;
    return $position;
}

# _streamElapsedSeconds($client) -- 84-02 (cluster 4, D-21). The player's
# elapsed seconds OF THE CURRENT STREAM, for the CON-13 startOffset arithmetic
# (LMS clock = song->startOffset + songElapsedSeconds, StreamingController::
# playingSongElapsed; songElapsedSeconds counts from the current stream start).
#
# On a per-track Soloist entry (`start`/`change` dispatch a new
# `playlist play spoton://track:<id>`; connectStreamDispatchTs marks that
# moment) the daemon's seek/resume echo arrives a few ms after the dispatch,
# when LMS already holds the NEW song but squeezelite still reports the OLD
# stream's elapsed (frozen window 2026-09-24 23:45:18.7586-.7672: 87.5 s, so
# `position 0 - elapsed` = startOffset -87.498 and the clock sat at 0.0 for
# ~88 s). A stream dispatched $since seconds ago cannot have played longer than
# that, so a larger elapsed belongs to the previous stream and the new one has
# played 0 s. Without the marker (librespot: one repeating stream that never
# restarts) the raw elapsed is returned unchanged.
sub _streamElapsedSeconds {
    my ($client) = @_;

    my $elapsed = $client->songElapsedSeconds() || 0;
    my $dispatchTs = $client->pluginData('connectStreamDispatchTs');
    return $elapsed unless $dispatchTs;

    my $since = Time::HiRes::time() - $dispatchTs;
    return $elapsed if $elapsed <= $since + STREAM_ELAPSED_SLACK;

    main::INFOLOG && $log->is_info && $log->info(sprintf(
        "Stream elapsed %.3f exceeds the %.3fs since the last dispatch -- belongs to the previous stream, using 0 (84-02)",
        $elapsed, $since
    ));
    return 0;
}

# _queuedNextSong($client) -- 84-26 F-24-2: true when the controller holds a queued NEXT song, i.e. its
# streamingSong is defined and is not the same object as its playingSong (the PAUSED-TRACKWAIT shape; after
# StreamingController::_pauseStreaming the queue holds the playing song only, SC:473-476). Covers the
# `_getNextTrack` entry into TRACKWAIT (SC:683-684) but not necessarily the `updateOnStream` (SC:1179) and
# retry (SC:1469) entries -- a stated limit, not a claim.
sub _queuedNextSong {
    my ($client) = @_;
    my $ctl = $client->controller or return 0;
    my $ss = $ctl->streamingSong;
    return 0 unless defined $ss;
    my $ps = $ctl->playingSong;
    return (defined $ps && refaddr($ss) == refaddr($ps)) ? 0 : 1;
}

# _pausedStreamGone($client) -- 84-26 F-24-2: LMS is PAUSED and the stream is gone (the PAUSED-IDLE state).
# StreamingController state table: the Pause/Resume rows send `Pause`/`Resume` to `_JumpOrResume` in the IDLE
# column only (SC:138 / SC:145 -- Resume x PAUSED-IDLE), and `_JumpOrResume` (SC:1605-1618) turns a plain
# `['pause', 0]` there into a `_JumpToTime(resumeTime)`: LMS re-opens the title at its OWN stale resume time
# (84-24 C6: 31.2 s while the app was at 53.4 s), and the seek chain then forwards that LMS-originated figure to
# the daemon as if it were a user seek. `Client::isPaused` delegates to the controller (Client.pm:1352);
# `isStreaming` / `isStreamout` (SC:1685-1691) are the two public streaming-state accessors, so the predicate
# names the IDLE column. PAUSED-TRACKWAIT also satisfies both accessors but is EXCLUDED by the queued-next-song
# test: there `Pause` dispatches to `_Resume` (SC:138 column 4), and a jump would run `_pauseStreaming` -- stop
# every client, close the stream and shift the queued next song out of the queue (SC:461-476). The live
# unpause (PAUSED-STREAMING / STREAMOUT, `Resume` -> `_Resume`, SC:145 columns 1-2) is untouched.
sub _pausedStreamGone {
    my ($client) = @_;
    return 0 unless $client->isPaused;
    my $ctl = $client->controller or return 0;
    return 0 if $ctl->isStreaming || $ctl->isStreamout;
    return 0 if _queuedNextSong($client);
    return 1;
}

# _isStreamMode($client)
# Returns true if the unified daemon for this client has an active stream port.
sub _isStreamMode {
    my ($client) = @_;
    return unless $client;
    $client = $client->master if $client->can('master');
    require Plugins::SpotOn::Unified::DaemonManager;
    my $helper = Plugins::SpotOn::Unified::DaemonManager->helperForClient($client->id);
    return $helper && $helper->alive && $helper->_streamPort;
}

# _stopConnectDaemon($class, $client)
# Stops the active daemon for this client (D-08: Browse→Connect mutual exclusion).
# In unified mode the Rust ActiveMode mutex handles this internally (D-09/D-10).
# This method is retained for compatibility but is not called in unified mode
# (ProtocolHandler.pm new() skips it when daemonMode=unified).
sub _stopConnectDaemon {
    my ($class, $client) = @_;
    return unless $client;
    $client = $client->master if $client->can('master');

    main::INFOLOG && $log->is_info && $log->info(
        "D-08 mutual exclusion: stopping daemon for Browse start on " . $client->id
    );

    require Plugins::SpotOn::Unified::DaemonManager;
    Plugins::SpotOn::Unified::DaemonManager->stopHelper($client->id);

    delete $_claim{ $client->id };
}

# ---------------------------------------------------------------------------
# Event subscribers (LMS → Binary direction, D-14)
# ---------------------------------------------------------------------------

# _onNewSong($request)
# Handles CON-17: when a Connect session triggers a new LMS track, apply
# previously-stored progress offset so playback resumes at the correct position.
sub _onNewSong {
    my $request = shift;

    # Source-marking loop prevention: skip our own requests
    return if $request->source && $request->source eq __PACKAGE__;

    my $client = $request->client();
    return if !defined $client;
    $client = $client->master;

    # D-16: extract the new song's URL once, using the Phase-44-safe pattern
    # (track->url first, then streamUrl fallback). Phase 44 lesson (§935-940):
    # track->url is the original spoton://connect-* URL; streamUrl becomes the
    # http://…/stream proxy URL after canDirectStream resolves it — a
    # streamUrl-only check false-negatives on live direct-streamed sessions.
    # Shared by WR-06, CON-17, and the D-16 stale-claim release below.
    my $song = $client->playingSong();
    my $url  = $song ? ($song->track->url || $song->streamUrl || '') : '';

    # 84-17: an open hold ends with the newsong of ITS deferred item (the
    # audible switch: LMS advanced by itself) -- the previous item is pruned
    # by its recorded index, nothing from the hold is applied to the new song
    # (it starts at 0: every position seen during a hold is the daemon's
    # write-side position, 20-35 s ahead of the audible one). A newsong for
    # any other url cancels the hold (H-c).
    if (my $hold = $_hold{ $client->id }) {
        if ($url eq $hold->{uri}) {
            _holdClose($client, 'newsong');    # an advanced hold prunes in _holdClose (90.2 R2 CR-01)
            if (!$hold->{pruned} && _holdItemUrlAt($client, $hold->{playingIdx}) eq $hold->{oldUrl}) {
                _holdRequest($client, 'playlist', 'delete', $hold->{playingIdx});
            }
            $client->pluginData(progress => 0);
            $client->pluginData(connectSessionPaused => 0);
            _clearPausedSeekMark($client, 'new_song');
            $client->pluginData(connectFollowUpPause => 0);   # 92-06 WR-02: one-shot mark goes with the pause mark
            $client->pluginData(connectStreamDispatchTs => Time::HiRes::time());
        }
        else {
            _holdCancel($client, 'foreign-newsong');
        }
    }

    # CR-04 (82-REVIEW.md, T-4): the missing `browse` -> `idle` path.
    # A Soloist Control in `browse` mode never saw a `device_changed` (that
    # is the ONLY other way `mode` changes, and only ever towards
    # `connect`) -- so without this, `mode` stays `browse` forever once
    # entered, and requestPause/requestResume/requestVolume's CR-04 guard
    # would need to distinguish "genuinely idle" from "left browse a while
    # ago" using nothing but the LMS song check on every single call.
    # Firing this off the SAME LMS event that already tells us the current
    # song changed avoids a second decision path (Prinzip 3.1(4)): if the
    # new title isn't ours, we are definitely not in a browse session
    # anymore. leaveBrowse only resets state -- no command goes out.
    # 84-08 (SEAM-6.2): through the backend role. $mode re-reads the role's
    # state on every call (the former $ctl->mode did the same after
    # leaveBrowse/leaveConnect changed it); librespot: always undef.
    require Plugins::SpotOn::Unified::DaemonManager;
    my $be   = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
    my $mode = sub { $be ? $be->state->{mode} : undef };
    if (($mode->() // '') eq 'browse' && $url !~ m{^spoton://(?:track|episode):}) {
        main::DEBUGLOG && $log->is_debug && $log->debug(
            "CR-04: new LMS song is not ours -- leaveBrowse (" . $client->id . ")"
        );
        $be->notify('leaveBrowse');
    }

    # 79-69 (GH #151, D-36): other playback starting inside the power-off wait
    # cancels it. The two discard sites below only see a session whose claim is
    # still bound (mode connect); after the session end Control has already left
    # connect and released the claim, so the wait would otherwise run on. A
    # newsong is "other playback" when it carries a url, is no Connect stream
    # and the role is not in connect (a new Connect session cancels at its
    # start / change / resume event instead).
    if ($_powerOffArmed{ $client->id } && $url =~ /\S/ && $url !~ m{^spoton://connect-}
        && ($mode->() // '') ne 'connect') {
        _powerOffCancel($client, 'other playback');
        _prevPowerClear($client);
    }

    # 84.1-07 (D-02): foreign LMS content while in a Connect session ends
    # the session cleanly. Placed BEFORE CON-17, which returns early while
    # mode is connect -- exactly why the D-16 release below never fired
    # for this case pre-fix. The guard is a url class only (Pitfall 4):
    # non-empty and not spoton:// (requestTrack owns spoton transitions;
    # this is deliberately broader than a track/episode-only match so a
    # spoton:// playlist or album entry never ends a session).
    if (($mode->() // '') eq 'connect' && $url =~ /\S/ && $url !~ m{^spoton://}) {
        # WR-02 (84.1-08, D-02): a title-change re-announce of the SAME
        # song that was already playing when the Connect claim was bound
        # (LMS reuses the Song object for an in-stream title change,
        # Info.pm:520-534 -- Bug 17174) is not a user starting foreign
        # content; it is our own radio stream continuing. The
        # discriminator is Song object identity (weak, recorded at
        # bindConnectClaim), never a url compare (a re-started station is
        # new content even at the same url, N6b) and never a clock read
        # (Pitfall 4). A real track start always creates a fresh Song in
        # _getNextTrack, so a genuine foreign switch still leaves. `_p2`
        # cannot serve as the discriminator instead: StreamingController
        # .pm:382-390 notifies ['playlist','newsong',$title,$index] for
        # every real track start too, so every real switch would also
        # carry a `_p2` and that filter would disable D-02 entirely.
        if (_isConnectEntrySong($client, $song)) {
            main::INFOLOG && $log->is_info && $log->info(
                "D-02: newsong re-announces the song playing at connect entry -- staying, no leaveConnect (" . $client->id . ")"
            );
        }
        else {
        $be->notify('leaveConnect', reason => 'foreign-lms-content');

        # GH #151: session over because the user started other playback --
        # discard the saved power state WITHOUT powering off (the player
        # is obviously in use). Copied from the D-16 block below:
        # leaveConnect releases the claim first, so that block no longer
        # fires for this case.
        if (defined _prevPowerGet($client)) {
            main::INFOLOG && $log->is_info && $log->info(
                "Discarding saved pre-Connect power state for " . $client->id
                . " - user started other playback (GH #151)"
            );
            _powerOffCancel($client, 'other playback');
            _prevPowerClear($client);
        }
        }
    }
    elsif (($mode->() // '') eq 'connect' && $url !~ /\S/) {
        main::INFOLOG && $log->is_info && $log->info(
            "D-02: newsong without a url in connect -- staying, no leaveConnect (" . $client->id . ")"
        );
    }

    # CON-17: Apply stored progress for Connect sessions.
    # D-16 fix: the old predicate was `isSpotifyConnect($client)` alone, which
    # tested the same condition as the release block below ($_ activeConnectPlayer
    # eq $client->id) — making the release block dead code. Now requires BOTH the
    # ownership claim AND an actual connect-* URL (librespot) or a Soloist
    # session Control itself reports as 'connect' (83.1-07: replaces the
    # former Soloist track-ID URL-matching heuristic -- Control's mode is
    # the single answer source since the claim is bound by the transfer
    # class, plan 02). Progress application only makes sense on a real
    # Connect stream, not on a dormant claim-set-but-Browse-playing state.
    if (__PACKAGE__->isSpotifyConnect($client)
        && ($url =~ m{spoton://connect-} || ($mode->() // '') eq 'connect'))
    {
        if (my $progress = $client->pluginData('progress')) {
            $client->pluginData(progress => 0);

            if (_isStreamMode($client)) {
                # Stream-mode: binary streams from current position. Adjust
                # startOffset so songTime reports the correct position without
                # triggering _JumpToTime → _Stop + _Stream.
                if ($song) {
                    my $elapsed = _streamElapsedSeconds($client);
                    $song->startOffset(int($progress) - $elapsed);
                    $log->warn(sprintf("[DIAG] startOffset_adjust: mac=%s old=0 new=%d progress=%s elapsed=%.1f", $client->id, $song->startOffset(), $progress, $elapsed)) if $prefs->get('diagnosticMode');
                    main::INFOLOG && $log->is_info && $log->info(
                        "Stream mode mid-song connect: startOffset=" . $song->startOffset()
                    );
                }
            } else {
                my $seekReq = Slim::Control::Request->new($client->id, ['time', int($progress)]);
                $seekReq->source(__PACKAGE__);
                $seekReq->execute();
            }
        }

        # 92-06 (GH #230 R3 WR-02): the app paused inside the start grace while LMS still buffered
        # (the grace branch only marked it: LMS discards a pause in BUFFERING). Now the session's
        # stream is PLAYING and the mark is still set (a resume would have cleared it): send the
        # pause once. The mark is cleared first, so a second newsong never pauses again.
        if (($client->pluginData('connectFollowUpPause') // 0) == 1
            && ($client->pluginData('connectSessionPaused') // 0) == 1
            && $client->isPlaying(1))
        {
            $client->pluginData(connectFollowUpPause => 0);
            $client->pluginData(connectPauseTs => Time::HiRes::time());
            main::INFOLOG && $log->is_info && $log->info(
                "GH #230 WR-02: session was paused while LMS buffered - pausing now: " . $client->id
            );
            my $followUpReq = Slim::Control::Request->new($client->id, ['pause', 1]);
            $followUpReq->source(__PACKAGE__);
            $followUpReq->execute();
        }
        return;
    }

    # D-16: Stale-claim release — re-keyed for D-04.  Release the Connect
    # claim when the new song is NOT a live Connect stream: for librespot
    # that means no connect- URL; for Soloist that means Control's own mode
    # is no longer 'connect' (83.1-07: replaces the former Soloist track-ID
    # URL-matching heuristic).  Under D-04 every Soloist Connect track fires
    # a newsong with a track: URL — this re-key prevents the claim from
    # being released on each track transition (Pitfall 2).
    # Accepted edge (inline per plan): a user manually Browse-playing the
    # exact track the daemon announces will not release the claim until
    # the next differing track.
    if ($_claim{ $client->id }) {
        unless ($url =~ m{spoton://connect-} || ($mode->() // '') eq 'connect') {
            main::INFOLOG && $log->is_info && $log->info(
                "D-16: new song without Connect URL - releasing stale Connect claim for " . $client->id
            );
            # 83.1-07 (D-C3 group E): D-D2's "unclean cases visible" intent
            # applies to every retained release path, not just the
            # last-message-wins conflict in bindConnectClaim -- log it here
            # too so a Soloist claim release (now largely redundant since
            # the claim is bound by the transfer class, plan 02) stays
            # traceable if it ever fires.
            $log->warn("Connect claim released by _onNewSong (D-D2)");
            delete $_claim{ $client->id };
            # D-16: belt-and-braces with Task 1 — a stale claim implies a
            # stale pending flag.
            $client->pluginData(pendingConnect => 0);

            # GH #151: session over because the user started other playback —
            # discard the saved power state WITHOUT powering off (the player
            # is obviously in use).
            if (defined _prevPowerGet($client)) {
                main::INFOLOG && $log->is_info && $log->info(
                    "Discarding saved pre-Connect power state for " . $client->id
                    . " - user started other playback (GH #151)"
                );
                _powerOffCancel($client, 'other playback');
                _prevPowerClear($client);
            }
        }
    }
}

# _onLmsStop($request) -- 84.1 D-01(b): a bare `stop` on an
# already-stopped player is `_NoOp` in StreamingController (no `playlist
# stop` notified), but Request::execute notifies every completed command
# whether or not it caused a state transition -- this is the
# notification-independent-of-state trigger D-01(b) needs. A double
# delivery (`stop` + `playlist stop` on a real transition) is harmless:
# the second call meets mode idle in requestPause and returns 0. Connect
# mode is deliberately excluded -- per the D-01 clarification (CONTEXT.md,
# locked, user 2026-09-27) an LMS stop in connect stays a session pause so
# the app's resume keeps working (t/44 A5 pins it). The leftConnectForeign
# marker clear now shares requestPause's playmode classification (WR-08,
# quick 260928-q2k) -- see the comment at the endForeignLeave call below.
sub _onLmsStop {
    my ($request, $cmd) = @_;
    $cmd //= 'stop';

    # Source-marking loop prevention (mirrors _onPause).
    return if $request->source && $request->source eq __PACKAGE__;

    my $client = $request->client() or return;
    $client = $client->master;

    # 84-17 (H-c): an LMS-side stop/clear is a user action -- an open hold is
    # cancelled (the deferred entry removed, no late `playlist play`).
    # 90.2 review R2 CR-01: EXCEPT the stop LMS queues for the jump that advanced the
    # hold. Every jump onto another entry runs StreamingController::_Stop, which
    # queues LMS's own `playlist stop` behind the jump's notification, so it reaches
    # this handler right after _onPlaylistJump marked the hold advanced. LMS is then
    # already on the deferred entry with playmode `play` (TRACKWAIT/BUFFERING, not
    # STOPPED+IDLE). Cancelling there closed the hold one notification after its
    # advance and B's newsong never pruned the old entry (playlist [old, B]; a later
    # LMS Next wrapped onto the old title). A user stop leaves playmode `stop` and
    # still cancels; the hold then prunes the old entry in _holdClose.
    my $stopHold = $_hold{ $client->id };
    if (_holdAdvancedPlaying($client, $stopHold)
        && (Slim::Player::Source::playmode($client) // '') eq 'play') {
        main::INFOLOG && $log->is_info && $log->info(
            "Connect: hold advanced by foreign jump stays open on LMS stop (" . $client->id . ")"
        );
    }
    else {
        _holdCancel($client, 'lms_stop');
    }

    # 84-07 (SEAM-6.2): through the backend role. Only a backend with a
    # mode (Soloist with a Control instance) acts; librespot has none.
    require Plugins::SpotOn::Unified::DaemonManager;

    # 96.4-09 WR-01 (Fable review): a title request that still waits before Control exists (the daemon store, the
    # daemon's own deferral) is ended by this stop, in every mode - Control's own release (leaveBrowse) never sees
    # it, and the login would start the play seconds later. Same playmode rule as endForeignLeave below: LMS's own
    # internal stop with playmode play (a jump, a station change) is not the user's stop.
    if ((Slim::Player::Source::playmode($client) // '') ne 'play') {
        Plugins::SpotOn::Unified::DaemonManager->releaseTrackRequestOnStop($client->id);
    }

    my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);

    # 101-08 A1-WR-01 (GH #247, D-08): after the guard stop LMS is STOPPED, so the user's own `stop` (or power off)
    # there is a no-op that notifies no `playlist stop` (_onPause never sees it); this bare `stop` is its only trace.
    # Same rule as _onPause's user_stop: outside the 1 s echo window of the plugin's guard stop, not LMS's internal
    # stop of a jump (playmode play). Only a connectClaimGate role (librespot) ever holds the mark.
    _clearGuardStop($client, 'user_stop')
        if $cmd eq 'stop' && $be->capabilities->{connectClaimGate}
        && (Slim::Player::Source::playmode($client) // '') ne 'play'
        && Time::HiRes::time() - ($client->pluginData('connectPauseTs') || 0) >= 1;   # 101-08 A1-WR-01 user stop

    my $st = $be->state;
    return unless defined $st->{mode};

    main::INFOLOG && $log->is_info && $log->info(
        "D-01(b): LMS $cmd notification -- mode=" . $st->{mode} . " (" . $client->id . ")"
    );

    # WR-08 (quick 260928-q2k), Befund 3 -- same rule as requestPause
    # (Control.pm:632-640). LMS's own internal `['playlist','stop']`
    # (StreamingController::_notifyStopped, :405-413) also reaches this
    # handler through the unanchored `\bstop\b` match (Request.pm:2021),
    # and on a station change it is delivered with playmode already
    # 'play' -- the foreign content did NOT end, so the D-02 hold
    # `_holdAfterForeignLeave` (Control.pm:4868-4886) must keep its
    # marker. A stop delivered with any other playmode is a genuine end
    # of the foreign content and clears it as before.
    if ((Slim::Player::Source::playmode($client) // '') ne 'play') {
        $be->notify('endForeignLeave', reason => 'lms-stop');
    }
    return unless $st->{mode} eq 'browse';

    $be->control('pause', isStop => 1, source => 'lms_stop');
}

# _onLmsClear($request) -- 84.1-08 CR-01: a distinct coderef for the
# ['playlist'],['clear'] subscription (LMS keys %listeners by coderef,
# Request.pm:797, so this cannot share \&_onLmsStop's coderef without one
# subscription silently replacing the other).
sub _onLmsClear {
    return _onLmsStop($_[0], 'playlist clear');
}

# _onLmsPlaylistChanged($request) -- 84.2-02 (CAUSE-2, D-08): the only
# prefetch trigger used to be the echo of SpotOn's own play, which fires
# before the B6 runner has added the successor (play-then-add), so the
# first Browse title never got its successor queued. Any LMS playlist
# change (add/insert/addtracks/inserttracks/move/delete, and the repeat and
# shuffle switches that change the next index) sets Control's prefetch
# wish; Control consumes it only at a settle point (no pending command), so
# an open seek/set_volume slot is never superseded (WR-02). Browse only --
# in connect the daemon owns the queue (Pitfall 4). A distinct coderef per
# the 84.1-08 CR-01 rule (LMS keys %listeners by coderef, Request.pm:797).
sub _onLmsPlaylistChanged {
    my $request = shift;

    # Source-marking loop prevention (mirrors _onPause/_onLmsStop).
    return if $request->source && $request->source eq __PACKAGE__;

    my $client = $request->client() or return;
    $client = $client->master;

    # 84-08 (SEAM-6.2, revision 8): through the backend role -- the wish is
    # noted only in browse (librespot: mode undef -> nothing, no daemon
    # queue to tell). A 'down' outcome is logged once at info, nothing else.
    require Plugins::SpotOn::Unified::DaemonManager;
    my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($client) or return;
    return unless ($be->state->{mode} // '') eq 'browse';
    my $outcome = $be->notify('notePlaylistChanged');
    main::INFOLOG && $log->is_info && $log->info(
        "_onLmsPlaylistChanged: notify(notePlaylistChanged) -> $outcome for " . $client->id
    ) if $outcome eq 'down';
    return;
}

# ---------------------------------------------------------------------------
# 84-17 (L1 repair) -- the hold on a natural title end.
#
# The audio shim (fake-libpulse) classifies every title change at the moment
# of POST /boundary: `via=live` = the old title was still being streamed to
# LMS = a natural end (the daemon decoded the whole tail ahead of the audible
# position: 12-37 s still sit in the player's buffers and the loopback socket
# buffers, none of it in the shim ring); `departed` = the old client was
# already closed by a skip's flush. Control reads that classification and
# hands it to this handler as the `change`'s 4th positional (`_p4`).
#
# On `live` the immediate `playlist play` is exactly what destroys the tail
# (LMS `_Stop`s and the player flushes its buffers), so it is NOT issued.
# Shape B (84-L1-ATTRIBUTION.md `## 84-17 hold design`): the new title is
# inserted as the NEXT playlist entry (`playlist insert`) and LMS advances by
# itself -- the bounded EOF the shim gives the old stream ends it, the player's
# STMd makes LMS open the deferred item (Control->requestTrack: the daemon is
# already on that title, a hit), STMs at the audible end is the newsong that
# closes the hold. Everything else (departed/none/unknown/timeout/undef, a
# repeat-one or duration-less playlist, a paused LMS) keeps today's immediate
# `playlist play` -- the safe direction.
#
# State per client id (module scope, like %_connectEntrySong):
#   uri, trackId   the deferred item (spoton://track:<id>)
#   oldUrl         the playing url when the hold opened
#   playingIdx     Slim::Player::Source::playingSongIndex at insert time
#   since/capAt/maxAt  Time::HiRes instants (HOLD_CAP_S / HOLD_MAX_S in Control)
#   held_s, lastCheck  accumulated PLAYING time on the old url (the ceiling)
#   advanced  1 once a foreign jump landed on the deferred entry (90.2-01, GH #234)
# (declared at the top of the file next to %_connectEntrySong: _onNewSong,
# _onSeek and the other handlers above this block read it)
# ---------------------------------------------------------------------------

# The three constants live ONCE in Control.pm (both sides compute the same
# instants); 84-08: read through the backend role's capabilities
# (holdCapS/holdRecheckS/holdMaxS), not redefined and not named here.
sub _holdCaps    { require Plugins::SpotOn::Unified::DaemonManager; return Plugins::SpotOn::Unified::DaemonManager->backendFor($_[0])->capabilities; }
sub _holdCap     { return _holdCaps($_[0])->{holdCapS}; }
sub _holdRecheck { return _holdCaps($_[0])->{holdRecheckS}; }
sub _holdMax     { return _holdCaps($_[0])->{holdMaxS}; }

# _holdSkipReason($client) -- H-i: the hold is taken ONLY when LMS's own
# advance will open the deferred item. undef = take it.
#   repeat_one   `Slim::Player::Playlist::repeat == 1`: `nextsong` returns the
#                current index (StreamingController.pm:871) -- LMS would
#                re-open the OLD url.
#   no_duration  the playing song has no duration: `_RetryOrNext` (:925,
#                `!$song->duration() && $song->isLive()`) re-streams the OLD
#                url as a radio retry after 10 s of play.
#   not_playing  a paused/stopped LMS has no buffered tail to protect.
#   not_started  79-51 runaway D3 (E6): LMS is in initial buffering (isPlaying, not isPlaying(1), buffering() == 1,
#                `_neverStarted`; WAITING_TO_SYNC reads the same): it has not started output of the playing song, and
#                a never-fed stream can never leave that state (StreamingController.pm:1676-1701), so there is no
#                tail to protect and LMS's own advance would never open the deferred item (094204: `via=live hold=1`
#                on a Redbone stream that never got a byte). Limits: (1) a stream re-opened by an LMS-side seek near
#                the title end is in the same state with bytes already delivered: that remainder is cut instead of
#                held. (2) STOPPED with TRACKWAIT/STREAMING (non-strict isPlaying true, buffering() 0) still takes
#                the hold. A rebuffer (buffering() == 2) keeps the hold: the old title's tail is still in LMS's
#                pipeline.
sub _holdSkipReason {
    my ($client) = @_;

    my $repeat = eval { Slim::Player::Playlist::repeat($client) } // 0;
    return 'repeat_one' if $repeat == 1;

    my $song = $client->playingSong();
    my $dur  = $song ? ($song->duration() // 0) : 0;
    return 'no_duration' unless $dur > 0;

    return 'not_playing' unless $client->isPlaying;
    return 'not_started' if _neverStarted($client);
    return undef;
}

# _holdItemUrlAt($client, $idx) -- the url at playlist index $idx, or ''.
sub _holdItemUrlAt {
    my ($client, $idx) = @_;
    return '' unless defined $idx;
    my $item = eval { Slim::Player::Playlist::song($client, $idx) };
    return '' unless $item;
    return eval { $item->can('url') ? $item->url : ($item->track ? $item->track->url : '') } // '';
}

# _holdRequest($client, @cmd) -- a source-marked request (our own, ignored by
# the Connect subscribers).
sub _holdRequest {
    my ($client, @cmd) = @_;
    my $req = Slim::Control::Request->new($client->id, [ @cmd ]);
    $req->source(__PACKAGE__);
    $req->execute();
}

# _holdRemoveDeferred($client, $hold) -- removes the still-unplayed deferred
# playlist entry (index playing+1) if it is still THAT item; a playlist that
# was replaced by a `playlist play` no longer holds it and nothing is sent.
sub _holdRemoveDeferred {
    my ($client, $hold) = @_;
    my $idx = $hold->{playingIdx};
    return unless defined $idx;
    my $at = $idx + 1;
    if (_holdItemUrlAt($client, $at) eq $hold->{uri}) {
        # 90.2-01 (GH #234): never delete the entry LMS is PLAYING -- removing it
        # makes LMS stop and jump back to the old title (Playlist.pm removeTrack).
        # A streaming-only entry stays deletable: LMS then just flushes it (no
        # stop, no jump), the intended 84-17 cancel in the pre-stream window.
        my $playing = eval { Slim::Player::Source::playingSongIndex($client) } // -1;
        if ($playing == $at) {
            main::INFOLOG && $log->is_info && $log->info(
                "Connect: hold advanced by LMS idx=$at, deferred entry kept (" . $client->id . ")"
            );
            return;
        }
        _holdRequest($client, 'playlist', 'delete', $at);
    }
}

# _holdJumpLanded($client, $hold, $index) -- 90.2-01 (GH #234): the deferred
# index (playingIdx + 1) when a foreign jump `$index` landed on the hold's own
# deferred entry, else undef. LMS has already EXECUTED the jump (Play(n)) when its
# notification reaches _onPlaylistJump, so the handler sees LMS already on that
# entry; cancelling there deleted the entry LMS had just started (removeTrack:
# LMS stops and jumps back to the old title). The entry at the deferred index
# must still be the hold's uri AND one of:
#   (a) $index is the plain absolute number of that index,
#   (b) LMS's playingSongIndex is that index (covers `+1` with LMS on the entry),
#   (c) DEFENSIVE: LMS's streamingSongIndex is that index AND the jump's own
#       target resolves to it (absolute index, or playingIdx plus a signed
#       offset). In real LMS Play(n), skip and `+0` reset the song queue, so the
#       streaming index follows the jump target and (b) already decides; (c) never
#       lets a streaming deferred entry turn a jump elsewhere into an advance.
# Keys on playlist state only (deferred index, its uri, LMS's indexes), never on
# who issued the jump. Source calls run in eval, -1 = "not landed".
sub _holdJumpLanded {
    my ($client, $hold, $index) = @_;

    my $idx = $hold->{playingIdx};
    return undef unless defined $idx;
    my $at = $idx + 1;
    return undef unless _holdItemUrlAt($client, $at) eq $hold->{uri};

    my $plain = (defined $index && $index =~ /^\d+$/) ? $index + 0 : undef;
    return $at if defined $plain && $plain == $at;

    my $playing = eval { Slim::Player::Source::playingSongIndex($client) } // -1;
    return $at if $playing == $at;

    my $target;
    if (defined $plain) { $target = $plain; }
    elsif (defined $index && $index =~ /^([+-])(\d+)$/) { $target = $idx + ($1 eq '-' ? -$2 : $2); }
    if (defined $target && $target == $at) {
        my $streaming = eval { Slim::Player::Source::streamingSongIndex($client) } // -1;
        return $at if $streaming == $at;
    }
    return undef;
}

# _holdAdvancedPlaying($client, $hold) -- 90.2 review R2 CR-01: 1 when $hold was
# advanced by a foreign jump AND LMS plays its deferred entry (playing index
# playingIdx + 1, still the hold's uri), else 0. Source calls run in eval.
sub _holdAdvancedPlaying {
    my ($client, $hold) = @_;
    return 0 unless $hold && $hold->{advanced} && defined $hold->{playingIdx};
    my $at = $hold->{playingIdx} + 1;
    my $playing = eval { Slim::Player::Source::playingSongIndex($client) } // -1;
    return 0 unless $playing == $at;
    return _holdItemUrlAt($client, $at) eq $hold->{uri} ? 1 : 0;
}

# _holdPruneAdvanced($client, $hold) -- 90.2 review R2 CR-01: an advanced hold
# prunes the OLD entry (at playingIdx, still oldUrl) whatever closes it: the
# newsong, a user stop/seek/jump cancel, the cap re-check's seen_by_check, a
# session end or a replacing hold. LMS plays the entry after it, so this is
# Playlist.pm removeTrack below the playing index: a splice plus an index shift,
# no stop, no jump (removeTrack stops only when the PLAYING entry is removed).
# Marks the hold `pruned` so the newsong close does not prune a second time.
sub _holdPruneAdvanced {
    my ($client, $hold) = @_;
    return unless _holdAdvancedPlaying($client, $hold);
    return unless _holdItemUrlAt($client, $hold->{playingIdx}) eq $hold->{oldUrl};
    $hold->{pruned} = 1;
    _holdRequest($client, 'playlist', 'delete', $hold->{playingIdx});
}

# _holdClose($client, $by) -- the ONE close path: forgets the hold, kills the
# re-check timer, tells Control (its record stops marking seeks/resumes),
# logs `Connect: hold closed by <by>`. Returns the closed hold (or undef when
# none was open).
sub _holdClose {
    my ($client, $by) = @_;

    my $hold = delete $_hold{ $client->id } or return;
    # 84.2-05: a hold that closes without its advance (every _holdCancel -- the
    # deferred entry is removed, LMS never opens it) must not leave the
    # _holdOpen stamp behind, or an unmarked user play of that title into a
    # dormant session would read as Connect's own re-open. On the natural
    # advance the getNextTrack consumed it before the newsong (no-op here); on
    # the cap fallback _dispatchChangePlay re-stamps after this close.
    $client->pluginData(connectOwnPlayUri => '') if ($client->pluginData('connectOwnPlayUri') // '') eq $hold->{uri};
    Slim::Utils::Timers::killTimers($client, \&_holdCheck);
    _holdPruneAdvanced($client, $hold);    # 90.2 review R2 CR-01: no-op unless advanced

    # 84-08: the player engine drops its own hold mark (no engine -> 'down').
    require Plugins::SpotOn::Unified::DaemonManager;
    Plugins::SpotOn::Unified::DaemonManager->backendFor($client)->notify('clearHold', trackId => $hold->{trackId});
    main::INFOLOG && $log->is_info && $log->info(
        "Connect: hold closed by $by (" . $client->id . ")"
    );
    return $hold;
}

# _holdCancel($client, $reason) -- H-c: a cancelling event (a new session, a
# second change, a session end, an LMS-side user action, a foreign newsong).
# The deferred playlist entry is removed, no late `playlist play` fires, the
# hold is closed `cancel:<reason>`. A no-op when no hold is open.
sub _holdCancel {
    my ($client, $reason) = @_;

    my $hold = $_hold{ $client->id } or return;
    _holdRemoveDeferred($client, $hold);
    _holdClose($client, "cancel:$reason");
    return;
}

# _holdOpen($client, $newTrackId, $kind) -- called from the change handler for a
# `live` change that passed the H-i predicates. Inserts the deferred item,
# records the playing index, arms the cap re-check, logs the opening.
# 79-68: $kind (track|episode) says which spoton:// entry is inserted.
sub _holdOpen {
    my ($client, $newTrackId, $kind) = @_;
    $kind ||= 'track';

    my $id  = $client->id;
    my $now = Time::HiRes::time();

    # A second `live` change replaces the still-unplayed deferred entry.
    if (my $prev = $_hold{$id}) {
        _holdRemoveDeferred($client, $prev);
        _holdPruneAdvanced($client, $prev);    # 90.2 review R2 CR-01, before playingIdx is read below
        delete $_hold{$id};
        Slim::Utils::Timers::killTimers($client, \&_holdCheck);
    }

    my $song = $client->playingSong();
    my $hold = {
        uri        => _itemUrl($kind, $newTrackId),
        trackId    => $newTrackId,
        kind       => $kind,
        oldUrl     => ($song && $song->track ? ($song->track->url // '') : ''),
        playingIdx => Slim::Player::Source::playingSongIndex($client),
        since      => $now,
        capAt      => $now + _holdCap($client),
        maxAt      => $now + _holdMax($client),
        held_s     => 0,
        lastCheck  => $now,
    };
    $_hold{$id} = $hold;

    # The new title becomes the NEXT playlist entry; LMS advances by itself.
    # 84.2-05: the insert IS Connect's own dispatch -- LMS's later advance to the
    # inserted item is its getNextTrack (producer P6), so it carries the one-shot
    # dispatch marker (cleared again in _holdClose if the hold closes without it;
    # a replaced hold's marker is overwritten here before the new insert).
    $client->pluginData(connectOwnPlayUri => $hold->{uri});
    _holdRequest($client, 'playlist', 'insert', $hold->{uri});

    Slim::Utils::Timers::setTimer($client, $hold->{capAt}, \&_holdCheck);

    main::INFOLOG && $log->is_info && $log->info(
        "Connect: hold opened uri=$hold->{uri} cap_at=" . int($hold->{capAt})
        . " max_at=" . int($hold->{maxAt}) . " (" . $id . ")"
    );
}

# _dispatchChangePlay($client, $newTrackId) -- the hold's fallback copy of the
# immediate path's tail (the change handler keeps its own inline copy: t/37
# pins the literal `playlist play` dispatch in that block): the per-track
# `playlist play` (D-05: the daemon's flush-disconnect is the EOF of the old
# track; this playlist play starts the next one).
sub _dispatchChangePlay {
    my ($client, $newTrackId, $kind) = @_;

    my $changePlayUrl = _itemUrl($kind || 'track', $newTrackId);
    $client->pluginData(connectSessionPaused => 0);
    _clearPausedSeekMark($client, 'change_play');
    $client->pluginData(connectFollowUpPause => 0);   # 92-06 WR-02: one-shot mark goes with the pause mark
    $client->pluginData(connectStartTime => Time::HiRes::time());
    $client->pluginData(connectStreamDispatchTs => Time::HiRes::time());   # 84-02: _streamElapsedSeconds
    # 84.2-05 (debug b6-prefetch-b7-africa-replay): the one-shot dispatch marker
    # `connectOwnPlayUri` -- uri-tagged, stamped at every own Soloist
    # `playlist play spoton://track:` dispatch (here, the resume re-entry, the
    # start, the change handler, the Spirc ready re-issue) and in _holdOpen
    # before its insert; consumed by ProtocolHandler::getNextTrack whatever the
    # url it asks for and read there as `origin` (connect only when it names the
    # requested url); cleared in _holdClose while unconsumed and in
    # releaseConnectClaim. A user `playlist play` never sets it. Control's
    # same-uri connect rule keeps the session for a marked re-open and hands a
    # dormant one over to browse for an unmarked one.
    $client->pluginData(connectOwnPlayUri => $changePlayUrl);
    my $changePlayReq = Slim::Control::Request->new($client->id, [
        'playlist', 'play', $changePlayUrl
    ]);
    $changePlayReq->source(__PACKAGE__);
    $changePlayReq->execute();
    return $changePlayUrl;
}

# _holdFallback($client, $reason) -- the cap/ceiling fallback: the hold
# closes `cap reason=<r>` (clearHold BEFORE the play, via _holdClose) and the
# deferred item is played the way the immediate path would have: exactly ONE
# `playlist play`.
sub _holdFallback {
    my ($client, $reason) = @_;

    my $hold = $_hold{ $client->id } or return;
    _holdClose($client, "cap reason=$reason");
    _dispatchChangePlay($client, $hold->{trackId}, $hold->{kind});
}

# _holdCheck($client) -- the safety timer, ONE rule with a fixed precedence;
# the LMS clock is never consulted. Fires at HOLD_CAP_S, then every
# HOLD_RECHECK_S while the hold is open:
#   d1  playmode stop              -> the tail drained and LMS did not
#                                     advance: ONE fallback `playlist play`
#   d4  any paused state           -> no play; re-arm; the ceiling clock does
#                                     not run (LMS pause or the app's pause)
#   d3  accumulated PLAYING time on the old url >= HOLD_MAX_S -> `playlist
#                                     play` (reason=ceiling, the safety net)
#   d2  LMS still plays the old url -> no play; re-arm
# A newsong for the deferred item kills the timer in every state (_holdClose).
sub _holdCheck {
    my ($client) = @_;

    my $hold = $_hold{ $client->id } or return;
    my $now   = Time::HiRes::time();
    my $delta = $now - ($hold->{lastCheck} // $now);
    $delta = 0 if $delta < 0;

    my $mode = Slim::Player::Source::playmode($client) // '';
    my $song = $client->playingSong();
    my $url  = ($song && $song->track) ? ($song->track->url // '') : '';

    # Defensive: LMS already plays the deferred item but its newsong did not
    # reach us -- close without playing anything.
    # 90.2 review R3 WR-02: not when a powered-on player is STOPPED on it (B's
    # open failed without a `playlist stop`, so the hold kept through the jump's
    # stop never heard of it): that is d1, the one fallback `playlist play`.
    # A powered-off player also reads `stop` (Source.pm) and keeps this branch.
    if ($url eq $hold->{uri} && !($mode eq 'stop' && $client->power)) {
        _holdClose($client, 'newsong reason=seen_by_check');
        return;
    }

    if ($mode eq 'stop') {                                              # d1
        _holdFallback($client, 'lms_stopped');
        return;
    }

    my $paused = ($mode eq 'pause') || $client->pluginData('connectSessionPaused');
    if ($paused) {                                                      # d4
        $hold->{lastCheck} = $now;
        Slim::Utils::Timers::setTimer($client, $now + _holdRecheck($client), \&_holdCheck);
        return;
    }

    $hold->{held_s} += $delta if $url eq $hold->{oldUrl};
    $hold->{lastCheck} = $now;

    if ($hold->{held_s} >= _holdMax($client)) {                         # d3
        _holdFallback($client, 'ceiling');
        return;
    }

    Slim::Utils::Timers::setTimer($client, $now + _holdRecheck($client), \&_holdCheck);   # d2
}

# _onPause($request)
# Forwards LMS pause/stop events to the binary's HTTP control endpoint (D-14).
sub _onPause {
    my $request = shift;

    # Source-marking loop prevention (T-05-13): skip our own requests
    if ($request->source && $request->source eq __PACKAGE__) {
        main::DEBUGLOG && $log->is_debug && $log->debug("SpotOn G3-INSTR: _onPause skip=source");
        return;
    }

    # D-34 (79-48): an app pause/play during LMS-started Browse is forwarded to
    # LMS by Control (its request filter decided the daemon did it, not LMS);
    # the pause notification that request causes must not travel back to the
    # daemon. Control's source marker is BROWSE_FORWARD_SOURCE (Control.pm); the
    # token is repeated here, as a literal inside this sub (t/core/37 evals the
    # sub text on its own), because this module must not load Control or spell
    # a Soloist package (t/soloist/44 pins the two literals together).
    if ($request->source && $request->source eq 'spoton-browse-forward') {
        main::DEBUGLOG && $log->is_debug && $log->debug("SpotOn D-34: _onPause skip=control-forward");
        return;
    }

    my $isUnpause = $request->isCommand([['playlist'], ['pause']]) && !$request->getParam('_newvalue');
    my $isStop    = $request->isCommand([['playlist'], ['stop']]) ? 1 : 0;

    my $client = $request->client();
    unless (defined $client) {
        main::DEBUGLOG && $log->is_debug && $log->debug("SpotOn G3-INSTR: _onPause skip=noclient");
        return;
    }
    $client = $client->master;

    # 96.3 (GH #247): a stop ends the paused seek (LMS's _Stop emits `playlist stop` whenever the player was
    # PAUSED or playing; path B's own _Stop(..., 'suppressNotification') and _JumpPaused's _pauseStreaming emit
    # none), so a play from STOPPED after a paused seek stays silent (cell A7).
    $client->pluginData(connectPausedSeek => 0) if $isStop;   # 96.3 stop clear

    # Phase 82 (Befund 3, T-4): a Soloist Browse session (NOT an active
    # Connect session) forwards pause/unpause to the daemon via Control.
    # Checked BEFORE the Connect-claim gate below, same position as the
    # retired 78-02 finder, so browse forwarding is not shadowed by it.
    # The old play-confirm time-window suppression is GONE:
    # Control->requestPause classifies against LMS' CURRENT playmode at
    # notification-delivery time instead -- notifications are always
    # delivered AFTER the synchronous command that caused them, so a stale
    # internal stop (LMS already back on 'play') is recognized and dropped
    # there, not here. Pause/Stop are never deadened (Note Section 1.2).
    # 84-07 (SEAM-6.2): the command reaches its daemon through the backend
    # role -- Soloist: Control's requestPause/requestResume; librespot: the
    # HTTP /control/* sender (moved to Backend::Librespot).
    require Plugins::SpotOn::Unified::DaemonManager;
    my $be     = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
    my $beMode = $be->state->{mode};

    # 97.3-06 (review CR-01, T-92-42 for the per-track role): the unmarked LMS echo of the paused-start's own `stop`
    # (StreamingController _Stop -> _notifyStopped) reaches no daemon. The librespot role suppresses it through
    # connectPauseTs inside its connectClaimGate chain below; Soloist goes straight to control(), where
    # requestPause(isStop) would pause a hand-over that is about to play. Only inside the 1 s window after that
    # stop and only while its episode is open (connectPausedStart): any later LMS stop is the user's.
    if ($isStop && !$be->capabilities->{connectClaimGate}
        && $client->pluginData('connectPausedStart')
        && Time::HiRes::time() - ($client->pluginData('connectPauseTs') || 0) < 1) {
        main::INFOLOG && $log->is_info && $log->info(
            "GH #230: the LMS stop of the paused-start reaches no daemon (echo within 1 s): " . $client->id
        );
        return;
    }

    # G3-MESS (82-20): visibility for the LMS-stop -> daemon chain -- DEBUG
    # only, no behavior change. See 82-G3-MESSUNG.md Hypothesenregister H-D.
    main::DEBUGLOG && $log->is_debug && $log->debug(
        "SpotOn G3-INSTR: _onPause mac=" . ($client->id // '?')
        . " isUnpause=" . ($isUnpause ? 1 : 0)
        . " isStop=" . $isStop
        . " ctl=" . (defined $beMode ? 1 : 0)
        . " mode=" . ($beMode // 'noctl')
    );

    # 83.1-03 (D-08): both modes now route through Control's request
    # primitives -- Control's own playmode-at-delivery classification
    # (Befund 3, above) already covers the stop-before-play echo the
    # connectPauseTs/connectStartTime grace windows below exist for, and
    # the source-marked 'stop inactive' request is skipped at the top of
    # this sub regardless of mode. The connect-only suppression chain
    # below (connectPauseTs echo <1s, connectStartTime grace 3s,
    # player-switch guard, dead-history guard) is reached only when NO
    # Control exists for this player (librespot) -- plan 06's code walk
    # must confirm, hop by hop at a title boundary, that Control covers
    # each of those four suppressions BEFORE plan 07 deletes this
    # fallthrough; this bypass lands here, ahead of that proof.
    # 84-07: that chain is now gated by the role's connectClaimGate
    # capability (librespot 1, soloist 0) instead of "no Control instance";
    # its text below is unchanged. A Soloist player -- with or without a
    # Control instance -- goes straight to control(); without Control the
    # role answers 'down' and nothing else happens (84-07 decision, user
    # 2026-10-11: no fallthrough into the librespot HTTP/Web-API path).
    my $staleEject = 0;    # GH #159 pass-through taken (see the unless block below); read by the outcome line
    if ($be->capabilities->{connectClaimGate}) {
        # 101-04 (GH #247, D-08): the user's own LMS stop (outside the 1 s echo window of the plugin's guard stop)
        # ends the guard-stop mark, so a later play from STOPPED stays silent (cell A7's shape).
        _clearGuardStop($client, 'user_stop')
            if $isStop && Time::HiRes::time() - ($client->pluginData('connectPauseTs') || 0) >= 1;   # 101-04 user stop
        # 101-04 (GH #247, D-09): the same user stop ends a seek remembered for the pull-back - but not the LMS stop of
        # the pull-back's own open (the refused /stream GET makes LMS stop while the transfer-back is in flight).
        # 101-08 RR6-WR-A1-1: nor the stop-before-play of the start's own `playlist play` while the seek waits for the
        # title (_waitPendingSeek): the start sets newTrack right before that play and its metadata callback (or the
        # NEW_TRACK_FALLBACK timer) clears it, so the transitional stop that reaches here before the title's `change`
        # keeps the record; a user stop after the start's metadata still drops it.
        my $pend = $client->pluginData('connectPendingSeek');
        _clearPendingSeek($client, 'user_stop')
            if $isStop && Time::HiRes::time() - ($client->pluginData('connectPauseTs') || 0) >= 1
            && !($be->can('transferPending') && $be->transferPending($client))
            && !(ref $pend eq 'HASH' && $pend->{wait} && $client->pluginData('newTrack'));   # 101-08 wait stop

        # Live-stream classification (hoisted for the GH #159 pass-through
        # below and read again by the D-16 guard).
        my $onPauseSong = $client->playingSong();
        my $isLiveConnectStream = _songIsLiveConnect($onPauseSong, $client);

        unless (__PACKAGE__->isSpotifyConnect($client)) {
            # GH #159 kept alive by the GH #216 release: with the claim gone at
            # session end, an LMS unpause of the paused stale connect stream
            # would return here and hang in BUFFERING. The daemon is the
            # authority (409 -> Backend::Librespot ejects the stream and reopens
            # the entry, whose open tries the pull-back). Only an unpause, only a
            # live connect-* stream.
            # 88-06 (D-05): also while ANOTHER player holds the claim. The session moved
            # from this LMS player P1 to P2 (e.g. P2's `start` took the claim), and Play on
            # P1 must pull it back the same way as Play on a stopped P1 (the open path).
            # The daemon of P1 answers 409 for a deselected device, so the forward is
            # harmless when P1 is not active; plain pause/stop/Browse stay on the early
            # return (only this exact gesture passes: unpause + live connect stream).
            return unless $isUnpause && $isLiveConnectStream;
            # GH #216 review IN-04: only a flag here. The echo/grace/history guards below can
            # still return without forwarding, so the log text belongs to the outcome line at
            # the end (written only when control() really ran).
            $staleEject = 1;
        }

        # D-16 stale-claim guard (RC-2): the ownership claim is set but this
        # pause/stop does NOT belong to a live Connect session.  Without this
        # guard a Browse 'playlist play' (which internally stops the previous
        # item) would fall through to the isSpotifyConnect gate — true via the
        # dormant claim — and forward /control/pause to the daemon, pausing
        # the very session the Browse play is trying to start.
        # Guards: (a) no live connect-* song URL on the player — protects live
        # sessions including direct-streamed ones (track->url stays
        # spoton://connect-*); (b) pendingConnect is not set — protects the
        # legitimate start window where the claim exists before the connect-*
        # song does; (c) connectStartTime grace has expired — also protects
        # the start window.
        #
        # 83.1-07 (D-C3 group E): this code is reached only when $ctl is undef
        # (librespot -- the `if ($ctl) { ...; return; }` above already returns
        # for every Soloist player), so the former helper's Soloist-ownership
        # branch could never contribute true here -- it asked the same
        # for_client() registry this function already found empty. Inlined as
        # the librespot-only check it always was in this call site; no
        # Control-mode question needed (there is no Control instance to ask).
        # 101-04 (GH #250, D-06): the player's own live entry re-created by LMS without `info` is live
        # (_songIsLiveConnect with the client): the release below is not entered and _onPause goes on as for a
        # live stream (echo suppression, history-replay guard, the forward). One line where the `info`
        # heuristic alone would have released the claim.
        if ($isLiveConnectStream && !$onPauseSong->pluginData('info')
            && _isDeadHistoryUrl($onPauseSong->track->url || $onPauseSong->streamUrl || '')
            && !$client->pluginData('pendingConnect')
            && Time::HiRes::time() - ($client->pluginData('connectStartTime') || 0) >= CONNECT_START_GRACE)
        {
            main::INFOLOG && $log->is_info && $log->info(
                "Connect claim kept: own live Connect entry without metadata (" . $client->id . ")"
            );
        }
        if (!$isLiveConnectStream
            && !$client->pluginData('pendingConnect')
            && Time::HiRes::time() - ($client->pluginData('connectStartTime') || 0) >= CONNECT_START_GRACE)
        {
            # Debug session claim-lms-c2-fail (2026-12-01): "no live connect song" is also what
            # a LIVE session looks like right after an LMS `playlist clear`. LMS stops the
            # controller (which queues this `playlist stop` notification) and then empties the
            # song queue, so playingSong() is already undef here. The silent release left the
            # daemon PLAYING without a claim: it answers the next play tap in the app with
            # `change` only, which the connect-guard drops, and never with `resume` (the helper
            # sends that only after a Paused event), so LMS stayed on stop.
            # The two cases are told apart by the rule _onLmsStop and Control::requestPause
            # use (WR-08): LMS's playmode when the notification is delivered. `play` means
            # something else is starting (the Browse `playlist play` this guard was written
            # for) and the release stays silent. A stop delivered with any other playmode, on
            # a session that is not known to be paused, is the user stopping a live session:
            # the daemon is paused first (labelled as a stop, like the tail below does for a
            # stop on a live connect song), then the claim is released as before. A device
            # that is no longer active answers 409, which is harmless (GH #159 comment above).
            my $lmsMode  = Slim::Player::Source::playmode($client) // '';
            my $liveStop = $isStop
                && $lmsMode ne 'play'
                && !($client->pluginData('connectSessionPaused') // 0);
            if ($liveStop) {
                main::INFOLOG && $log->is_info && $log->info(sprintf(
                    "D-16: Connect claim on %s without a connect song after an LMS stop (playmode %s, "
                    . "session not paused, grace expired %.1fs ago) - a live session was stopped in LMS: "
                    . "forwarding pause to daemon, then releasing claim.",
                    $client->id,
                    ($lmsMode eq '' ? 'none' : $lmsMode),
                    Time::HiRes::time() - ($client->pluginData('connectStartTime') || 0)
                ));
                my $outcome = $be->control('pause', isStop => 1, source => 'lms_stop');
                main::INFOLOG && $log->is_info && $log->info(
                    "_onPause: control(pause) -> $outcome for " . ($client->id // '?')
                    . " (live session stopped in LMS, D-16 release follows)"
                );
            }
            else {
                main::INFOLOG && $log->is_info && $log->info(sprintf(
                    "D-16: stale Connect claim on %s - no live connect stream, no pending start, "
                    . "grace expired (%.1fs ago). Releasing claim, NOT forwarding pause to daemon.",
                    $client->id,
                    Time::HiRes::time() - ($client->pluginData('connectStartTime') || 0)
                ));
            }
            # 83.1-07 (D-C3 group E): D-D2 visibility for this retained release
            # path too (see the matching log in _onNewSong's D-16 block).
            $log->warn("Connect claim released by _onPause (D-D2)");
            delete $_claim{ $client->id };
            $client->pluginData(pendingConnect => 0);
            return;
        }

        # Echo suppression: _connectEvent's ['pause', 0/1] triggers a playlist
        # notification without source-marking. Suppress within 1s of our last
        # _connectEvent-initiated pause to prevent spirc.pause()/play() echo.
        my $lastConnectPause = $client->pluginData('connectPauseTs') || 0;
        # 101-08 RR1-WR-A1-3 (D-11): while the last stamp is the jump stamp of a Previous (-1/+0) of a PAUSED session
        # (_onPlaylistJump, RR2-IN-A1-2), the window covers the jump's internal pause/stop only. LMS sends `playlist
        # pause 0` from _Resume alone, never from a jump; _Resume also ends a rebuffer, but after a Previous of a
        # paused session LMS stays PAUSED, so an unpause inside it is the user's Play (Previous then Play in Material)
        # and must reach the daemon and carry the changed-while-paused mark. Every other jump (a Next, a Previous
        # while playing) writes no jump stamp and keeps the window. A later stamp (the plugin's own pause/play)
        # suppresses as before.
        my $jumpStamp = $isUnpause && $lastConnectPause
            && $lastConnectPause == ($client->pluginData('connectJumpPauseTs') || 0);   # 101-08 jump stamp
        if (!$jumpStamp && Time::HiRes::time() - $lastConnectPause < 1) {
            $log->warn("[DIAG] echo_suppressed: mac=" . $client->id . " event=onPause reason=connectPauseTs_within_1s age=" . sprintf('%.3f', Time::HiRes::time() - $lastConnectPause) . "s") if $prefs->get('diagnosticMode');
            main::INFOLOG && $log->is_info && $log->info(
                "Suppressing _onPause echo from _connectEvent (within 1s)"
            );
            return;
        }

        # Grace period: suppress stop/pause events within 3s of our own playlist play.
        # When Connect issues playlist play, LMS internally stops the previous item
        # which generates a stop event that would leak back to the binary as /control/pause.
        my $startTime = $client->pluginData('connectStartTime') || 0;
        if (Time::HiRes::time() - $startTime < 3) {
            $log->warn("[DIAG] echo_suppressed: mac=" . $client->id . " event=onPause reason=connect_start_grace age=" . sprintf('%.3f', Time::HiRes::time() - $startTime) . "s") if $prefs->get('diagnosticMode');
            main::INFOLOG && $log->is_info && $log->info(
                "Suppressing pause/stop during Connect start grace period"
            );
            return;
        }

        # Player-switch guard: if another player has taken over the active Connect
        # session, suppress this player's stop event.
        # 88-06 (D-05): not for the stale-eject gesture -- Play on the player the
        # session moved away from is exactly the command that must reach its daemon.
        my @activeOthers = $staleEject ? () : _claimGroupPeers($client);
        if (@activeOthers) {
            main::INFOLOG && $log->is_info && $log->info(
                "Ignoring stop/pause from " . $client->id . " - active Connect player is " . join(',', @activeOthers)
            );
            return;
        }

        # History-replay guard: skip daemon forward for dead history URLs.
        # IMPORTANT: also check !pluginData('info') — live Connect tracks get spotifyUri
        # cached during playback by _fetchTrackMetadata, so _isDeadHistoryUrl alone
        # would false-positive on live tracks and break unpause.
        if ($isUnpause) {
            my $song = $client->playingSong();
            my $songUrl = $song ? ($song->track->url || $song->streamUrl || '') : '';
            if ($song && !$song->pluginData('info') && _isDeadHistoryUrl($songUrl) && !_isOwnLiveConnectEntry($client)) {
                main::INFOLOG && $log->is_info && $log->info(
                    "Skipping daemon unpause - history replay URL detected: $songUrl"
                );
                return;
            }
        }

        if ($isUnpause) {
            # GH #158: LMS-side unpause resumes the Spotify session — clear the
            # remembered pause state immediately (the daemon's own resume/playing
            # echo would clear it too, but not before the next change could race).
            # (The "forwarding to Connect binary" info lines moved with the
            # sender into Backend::Librespot::control, 84-07.)
            my $wasPaused = ($client->pluginData('connectSessionPaused') // 0) == 1;
            $client->pluginData(connectSessionPaused => 0);
            $client->pluginData(connectFollowUpPause => 0);   # 92-06 WR-02: one-shot mark goes with the pause mark
            $client->pluginData(connectPausedSeek => 0);      # 96.3: this unpause is the play the mark waits for
            # 101-08 A1-CR-02 (D-11): LMS ran its own unpause (strm-u of the old buffer) before this handler, so the
            # daemon's resume will find LMS playing. Carry the changed-while-paused mark through it: the resume then
            # still restarts the stream (CHANGED_UNPAUSE_CARRY_S bounds the carry). RR2-WR-A1-1: stamped for every
            # unpause of the paused session, mark or not - the daemon's change or seek may still be on its way
            # (_pausedForChangeMark).
            $client->pluginData(connectChangedLmsUnpauseTs => Time::HiRes::time())
                if $wasPaused || ($client->pluginData('connectChangedWhilePaused') // 0);   # 101-08 unpause stamp
        }
        elsif (!$isStop) {
            # GH #219: an LMS pause pauses the Spotify session - remember it now, not only
            # when the daemon stop echo arrives (a Next inside that window must see it).
            $client->pluginData(connectSessionPaused => 1);
            $client->pluginData(connectPausedSeek => 0);      # 96.3: a new pause starts without a paused seek
            _notePausedAt($client);                           # 101-07 (D-11): position and item at the pause
        }
    }

    my $verb    = $isUnpause ? 'play' : 'pause';
    my $outcome = $be->control($verb, isStop => $isStop, source => ($isStop ? 'lms_stop' : 'lms_pause'));
    main::INFOLOG && $log->is_info && $log->info(
        "_onPause: control($verb) -> $outcome for " . ($client->id // '?')
        . ($staleEject ? " (stale stream after session end, GH #159)" : '')
    );
}

# _onLmsPlay($request) -- 96.3 (GH #247). Under librespot Connect, Play in LMS after a seek while the
# session is paused must reach the daemon as one /control/play.
#   Path A, pause -> play: `_Resume` (StreamingController.pm:1629) leaves PLAYING, then `playlist pause 0`
#     reaches _onPause, which sends /control/play. Exactly once; this handler must stay silent there.
#   Path B, pause -> `time N` -> play: _JumpPaused leaves PAUSED with the stream closed; the play is a
#     resume -> _JumpOrResume -> _JumpToTime(restartIfNoSeek); getSeekData is undef under librespot, so
#     _Stop(..., 'suppressNotification') + _Stream give BUFFERING and no notification at all. _onPause never
#     runs, the daemon stays paused and LMS shows 0:00.
# Delivery order (Request.pm:1873-1878): a command's own notification is queued BEFORE the command runs and
# its emissions after it, delivery is FIFO, so this handler sees the post-command state and runs before any
# `playlist pause 0`. Own coderef: LMS keys its listeners by the coderef (CR-01).
# The mark connectPausedSeek (stamped in _onSeek, cleared by _onPause on unpause, pause and every stop) is
# the dedupe against _onPause's play in path A: only a seek into PAUSED-IDLE sets it.
# Limits: a player that does not report track start reads PLAYING at delivery, so the handler stays silent
# there (squeezelite and piCorePlayer report it); a play within SEEK_DEBOUNCE (0.3 s) of the seek can reach
# the daemon before the debounced /control/seek (human timing is above that; the daemon's resume and seek
# events both write startOffset, the end state is the seek target). A second shape is worse: `time` and `play`
# both executed before the `time` notification is delivered (one notification per idle pass) -> _onSeek sees
# BUFFERING, stamps no mark, the play is not forwarded and the hang of GH #247 remains (scripts only, two
# commands in one loop pass). Entry points that bypass the `time`, `play` and `pause` commands are not
# covered either: `gototime` (hardware remotes, old CLI), `mode play`, and plugins calling
# Source::gototime / playmode('resume') directly (SongScanner); Material and the default skin use `time`,
# `play`, `pause`. Review 96.3-02 IN-01, IN-03.
# The mark can outlive an app resume or an app pause after the paused seek (only LMS-side pause/stop clears it); the
# session gate, the state gate (LMS neither paused, stopped nor strictly playing) and the live-entry gate are all that
# stand behind it then (IN-02, RR1-IN-04, RR2-IN-03).
# 96.4 (D-01, 96.3-REVIEW WR-01): the stale case. With the Connect claim of this player gone (session ended, or
# moved to another LMS player) and the mark still set, the seek's re-open left LMS BUFFERING on a dead connect
# stream; the claim and session gates are then skipped and the play is still sent once. It is safe for the same
# reason as _onPause's GH #159 pass-through: the daemon is the authority, a deselected device answers 409 and
# Backend::Librespot ejects the stream and re-opens the entry, whose open tries the pull-back. The mark gate,
# the state gate and the live gate apply to both cases (stale but LMS still PAUSED sends nothing). `stop
# inactive` keeps the mark for exactly this (96.4 D-02).
sub _onLmsPlay {
    my $request = shift;

    return unless $request->isCommand([['play', 'pause']]);   # 96.3 isCommand gate
    # 96.4 (D-02, 96.3-REVIEW IN-01): `pause 1` is never a play; with the stale case a re-opened (BUFFERING) stream
    # would otherwise forward one on a pause command
    return if $request->isCommand([['pause']]) && $request->getParam('_newvalue');   # 96.4 pause gate

    # SpotOn's own requests (T-05-13) and Control's browse-forward marker; the token is repeated here as a
    # literal inside this sub, as in _onPause (t/core/37 evals sub texts on their own).
    return if $request->source && ($request->source eq __PACKAGE__ || $request->source eq 'spoton-browse-forward');

    my $client = $request->client();
    return unless defined $client;
    $client = $client->master;

    require Plugins::SpotOn::Unified::DaemonManager;
    my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($client) or return;
    return unless $be->capabilities->{connectClaimGate};
    my $claimed = __PACKAGE__->isSpotifyConnect($client);
    my $stale = !$claimed && ($client->pluginData('connectPausedSeek') // 0) == 1;   # 96.4 stale gate
    return unless $claimed || $stale;   # 96.3 connect gate
    return unless $stale || ($client->pluginData('connectSessionPaused') // 0) == 1;   # 96.3 session gate
    # 101-04 (GH #247, D-08): after the GH #230 guard stop the guard-stop mark stands in for the paused-seek mark
    return if !$stale && _forwardPlayAfterGuardStop($client, $be, 'play');

    my $notFwd;
    $notFwd = 'no_paused_seek' unless ($client->pluginData('connectPausedSeek') // 0) == 1;   # 96.3 mark gate
    $notFwd //= ($client->isPaused ? 'lms_paused' : $client->isStopped ? 'lms_stopped' : 'lms_playing') if $client->isPaused || $client->isStopped || $client->isPlaying(1);   # 96.3 state gate
    $notFwd //= 'not_live_connect' unless _songIsLiveConnect($client->playingSong, $client);   # 96.3 live gate

    if (defined $notFwd) {
        main::DEBUGLOG && $log->is_debug && $log->debug(
            "LMS play on paused Connect session - not forwarded: $notFwd (" . ($client->id // '?') . ")"
            . " connectSessionPaused=" . ((($client->pluginData('connectSessionPaused') // 0) == 1) ? 1 : 0)   # 98-08 (D-10)
            . " connectPausedStart=" . ($client->pluginData('connectPausedStart') // 0)
            . " connectPausedSeek=" . ($client->pluginData('connectPausedSeek') // 0)
            . " isStopped=" . ($client->isStopped ? 1 : 0)
        );
        return;
    }

    $client->pluginData(connectSessionPaused => 0);
    $client->pluginData(connectFollowUpPause => 0);
    $client->pluginData(connectPausedSeek => 0);
    # 96.4 (D-01): the stale case (claim gone, mark set) has its own INFO text and send source; the GH #247
    # literal below stays the one of the claimed case only (rig rules count the two apart)
    main::INFOLOG && $log->is_info && $log->info($stale
        ? "LMS play on paused Connect session after the session left this player (stale stream, paused-seek mark set) - sending play to daemon for eject and pull-back (GH #159/#247 stale, " . $client->id . ")"
        : "LMS play on paused Connect session (stream re-opened after a seek while paused, no unpause notification) - forwarding play to daemon (GH #247, " . $client->id . ")"
    );
    # 96.3 (IN-04): the line above is written before the send; the outcome gets its own line (`ok` or `down`)
    my $outcome = $be->control('play', source => ($stale ? 'lms_play_stale_paused_seek' : 'lms_play_after_paused_seek'));
    main::INFOLOG && $log->is_info && $log->info(
        "LMS play on paused Connect session - control(play) -> " . ($outcome // 'undef') . " (" . $client->id . ")"
    );
}

# _onVolume($request)
# Forwards LMS volume changes to the daemon (Browse, via Control) or the
# binary's HTTP control endpoint (Connect, D-14), with 0.5s debounce.
sub _onVolume {
    my $request = shift;

    # Source-marking loop prevention (T-05-13): skip our own requests
    return if $request->source && $request->source eq __PACKAGE__;

    my $client = $request->client();
    return if !defined $client;
    $client = $client->master;

    # Phase 82 (D-06, T-6): Browse forwards too now -- gated on Control's
    # own mode (idle has no daemon to forward to) rather than the Connect
    # claim alone. 84-08: the mode comes from the backend role (librespot:
    # undef -> only the Connect claim forwards, as before).
    require Plugins::SpotOn::Unified::DaemonManager;
    my $volMode = Plugins::SpotOn::Unified::DaemonManager->backendFor($client)->state->{mode};
    return unless (defined $volMode && $volMode ne 'idle') || __PACKAGE__->isSpotifyConnect($client);

    my $volume = $client->volume;

    # Debounce: merge rapid volume events into one (0.5s window)
    Slim::Utils::Timers::killTimers($client, \&_bufferedSetVolume);
    Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + VOLUME_DEBOUNCE, \&_bufferedSetVolume, $volume);
}

sub _bufferedSetVolume {
    my ($client, $volume) = @_;

    # Phase 82 (D-06, T-6) / 83.1-03 (D-08) / 84-07 (SEAM-6.2): one call
    # through the backend role -- Soloist: Control's requestVolume (Browse/
    # idle/connect-with-daemon); librespot: HTTP /control/volume with the
    # D-15 Web API fallback (Backend::Librespot, which also carries the
    # "Forwarding volume" info and [DIAG] lines).
    require Plugins::SpotOn::Unified::DaemonManager;
    my $outcome = Plugins::SpotOn::Unified::DaemonManager->backendFor($client)
        ->control('set_volume', volume => int($volume));
    main::INFOLOG && $log->is_info && $outcome ne 'ok' && $log->info(
        "_bufferedSetVolume: control(set_volume) -> $outcome for " . ($client->id // '?')
    );
}

# _onSeek($request)
# Observes LMS seek events. 84-07 (SEAM-6.2): through the backend role.
# 79-28 D-23: a backend whose handlers carry the Connect-claim gate
# (librespot) and the capability connectSeekViaControl forwards the seek to
# the daemon -- debounced 0.3 s, then control('seek', position_ms => N) ->
# POST /control/seek -- and getSeekData returns undef so LMS does not restart
# /stream (the daemon's flush carries the jump). A Soloist player in connect
# sends ONE call, control('seek', position_ms => N), for every position
# (Backend::Soloist maps 0 to requestSkip('prev','time0') and N > 0 to an
# acknowledgement -- the LMS restart chain carries the seek, D-B1); in
# browse this is an observer only.
sub _onSeek {
    my $request = shift;

    # Source-marking loop prevention (T-05-13): skip our own requests
    return if $request->source && $request->source eq __PACKAGE__;

    my $client = $request->client();
    return if !defined $client;
    $client = $client->master;

    # 84-17 (H-c): an LMS-side seek is a user action -- an open hold is cancelled.
    _holdCancel($client, 'lms_seek');

    require Plugins::SpotOn::Unified::DaemonManager;
    my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);

    # Librespot (79-28 D-23): the binary has POST /control/seek (unified.rs:1250-1255).
    # The 83.1-04/83.1-07 removal of the v2.x forward left LMS seeks
    # without any effect on the app; the forward is back behind the
    # capability connectSeekViaControl. The target comes from the request
    # (no LMS restart, so while PLAYING songTime still holds the OLD position
    # for a relative seek; while PAUSED it already holds the new one, 96.3);
    # the daemon's Seeked event only adjusts startOffset and
    # issues no LMS request (T-79-92).
    if ($be->capabilities->{connectClaimGate}) {
        unless (__PACKAGE__->isSpotifyConnect($client)) {
            # 101-04 (GH #247, D-09): the session moved away (claim released, e.g. by `stop inactive`) while LMS stays
            # on the player's own last Connect entry and no peer holds the claim: remember the seek for the pull-back
            # (_transferConfirmed applies it once). Any other shape returns as before.
            if ($be->capabilities->{connectSeekViaControl}
                && !_claimGroupPeers($client)) {   # 101-04 pending peer
                my $seekSong = $client->playingSong();
                my $seekUrl  = $seekSong ? ($seekSong->track->url || $seekSong->streamUrl || '') : '';
                my $last     = __PACKAGE__->lastConnectPlayUrl($client);
                # 101-08 A1-WR-03: not on the Browse translation of the own entry (the per-track exclusion of
                # _isOwnLiveConnectEntry): there LMS plays a Browse title, not the moved-away session.
                if ($seekUrl =~ m{^spoton://connect-} && defined $last && $last eq $seekUrl
                    && ($seekSong->streamUrl || '') !~ m{^spoton://(?:track|episode):}) {   # 101-08 A1-WR-03 per-track
                    _setPendingSeek($client, int(_seekPositionFromRequest($client, $request) * 1000), $seekUrl);
                    # rig sm247 (2026-12-20, V1): the seek closed LMS's paused stream (_JumpPaused, PAUSED-IDLE) as the
                    # paused seek of 96.3 does, so it stamps the same mark; the LMS play then re-opens the stream and takes
                    # _onLmsPlay's 96.4 D-01 stale forward (one /control/play, 409 eject and pull-back). Set only, never
                    # cleared here: the clears stay with _clearPausedSeekMark.
                    $client->pluginData(connectPausedSeek => 1) if _pausedStreamGone($client);   # 101-04 moved-away mark
                }
            }
            # 98-08 (D-10): the seek goes nowhere (a remembered one waits for the pull-back, nothing is forwarded now)
            main::DEBUGLOG && $log->is_debug && $log->debug(
                "_onSeek: no claim - seek not forwarded target_ms=" . int(_seekPositionFromRequest($client, $request) * 1000)
            );
            return;
        }
        return unless $be->capabilities->{connectSeekViaControl};

        # 96.3: a seek into PAUSED-IDLE (session paused, stream closed) is what path B of _onLmsPlay needs.
        $client->pluginData(connectPausedSeek => ((($client->pluginData('connectSessionPaused') // 0) == 1 && _pausedStreamGone($client)) ? 1 : 0));

        my $position = _seekPositionFromRequest($client, $request);
        # 98-08 (D-10): one decision line per forwarded seek (the paused-seek mark is read after it was set above). The key carries
        # the `connect` prefix: t/core/37 and t/soloist/44 pin the bare legacy session flag names out of this file.
        main::DEBUGLOG && $log->is_debug && $log->debug(
            "_onSeek: target_ms=" . int($position * 1000) . " claimed=1"
            . " connectSessionPaused=" . ((($client->pluginData('connectSessionPaused') // 0) == 1) ? 1 : 0)
            . " pausedStreamGone=" . (_pausedStreamGone($client) ? 1 : 0)
            . " pausedSeek=" . ($client->pluginData('connectPausedSeek') // 0)
        );
        Slim::Utils::Timers::killTimers($client, \&_forwardLibrespotSeek);
        Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + SEEK_DEBOUNCE, \&_forwardLibrespotSeek, int($position * 1000));
        return;
    }

    # Plan 77-04/82-04 (D-02/D-04): Browse seeks are armed and dispatched
    # exclusively via canDoAction/getSeekData -> onStream -> Control
    # (Prinzip 3.1(4), one entry point) -- never from this handler. In
    # Browse this is a Beobachter only: a debug-level consistency check
    # against Control's own wanted.position_ms, never a second command
    # path (D-04). A Soloist player WITHOUT a Control instance (mode
    # undef) returns here as well -- 84-07 decision (user 2026-10-11): no
    # fallthrough into the librespot path.
    my $mode = $be->state->{mode};
    if (($mode // '') ne 'connect') {
        return unless defined $mode;
        my $want = $be->query('wantedPositionMs');
        my $req  = int(_seekPositionFromRequest($client, $request) * 1000);
        main::DEBUGLOG && $log->is_debug && $log->debug(
            "Soloist browse: ['time'] observer -- request=${req}ms wanted="
            . ($want // 'undef') . "ms (" . $client->id . ")"
        );
        return;
    }

    # 83.1-04 (D-B1): mode=connect -- a seek N > 0 does not command from
    # here: getSeekData (ProtocolHandler.pm) returns {timeOffset} for
    # connect too, so LMS restarts the stream and the restart chain
    # (onStream -> Control's own play-request cascade -> the connect seek
    # row in _reconcilePlan) carries the seek through arm+`send seek`. An
    # exact `time 0` is the one case getSeekData/canDoAction('rew')
    # suppress the LMS-side restart for (ProtocolHandler.pm::canDoAction,
    # D-B2) -- the role routes that one through the skip-backward route,
    # matching Spotify's own "restart-at-0 near the start of a track means
    # previous track" semantics.
    my $position = _seekPositionFromRequest($client, $request);
    my $outcome  = $be->control('seek', position_ms => int($position * 1000));
    main::DEBUGLOG && $log->is_debug && $log->debug(
        "Soloist connect: ['time'] observer -- restart chain carries the seek (D-B1) -- control(seek) -> $outcome ("
        . $client->id . ")"
    );
}

# _forwardLibrespotSeek($client, $positionMs) -- the debounce timer target of
# the librespot connect seek (79-28 D-23). The backend is resolved again: the
# daemon may be gone after the 0.3 s window.
sub _forwardLibrespotSeek {
    my ($client, $positionMs) = @_;
    return unless $client;

    require Plugins::SpotOn::Unified::DaemonManager;
    my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
    return unless $be;
    return unless __PACKAGE__->isSpotifyConnect($client);

    my $outcome = $be->control('seek', position_ms => $positionMs);
    main::DEBUGLOG && $log->is_debug && $log->debug(
        "Librespot connect: control(seek, ${positionMs}ms) -> $outcome (" . $client->id . ")"
    );
}

# _onPlaylistJump($request)
# 83.1-04 (D-B2) / 84-07 (SEAM-6.2): both title keys go through the backend
# role -- control('skip_next'|'skip_prev', reason => ...); `jump +0` asks
# control('restart') first (debug session connect-skip-prev-ton-bleibt,
# decision 1B, see below) and falls back to skip_prev on anything but ok
# (librespot: restart is unsupported -> /control/prev, as before).
sub _onPlaylistJump {
    my $request = shift;

    # Source-marking loop prevention (T-05-13): skip our own requests
    return if $request->source && $request->source eq __PACKAGE__;

    my $client = $request->client();
    return if !defined $client;
    $client = $client->master;

    my $index = $request->getParam('_index');
    return if !defined $index;

    # 84-17 (H-c): an LMS-side jump is a user action -- an open hold is cancelled.
    # 90.2-01 (GH #234): EXCEPT a jump that landed on the hold's own deferred entry
    # (another plugin answering the hold's insert with `playlist index 1`): that is
    # the hold's advance, not a user action. The hold stays open (the entry's newsong
    # closes it and prunes the old entry; the cap re-check stays armed as the safety
    # net) and NO request is sent -- deleting the entry LMS plays makes it stop and
    # jump back to the old title.
    # 90.2 review R2 CR-01: the jump's own `playlist stop`, delivered right after this
    # notification, keeps the advanced hold open (_onLmsStop); any close of an advanced
    # hold prunes the old entry (_holdPruneAdvanced in _holdClose).
    # 90.2 review WR-01: the jump that advances the hold sends no skip either. LMS has just
    # moved onto the title the daemon is already on (a Next `+1`, or a Previous `-1` that
    # wraps on the two-entry hold playlist -- LMS's own wrap, accepted in R2 IN-01), so
    # skip_next/skip_prev would move the daemon one title further. Only THIS jump. The
    # user's NEXT key press normally comes after B's newsong closed the hold and pruned
    # the old entry: it meets no hold on a one-entry playlist and routes like any Connect
    # key press (84-07). A key press before that newsong still meets [old, B] (90.2 review
    # R3 IN-01): while LMS buffers B (BUFFERING/WAITING_TO_SYNC) its Next wraps onto the old
    # title, a documented window (90.2-REVIEW-FIX-R2.md CR-01), not a routed skip. Earlier,
    # in STOPPED/TRACKWAIT, LMS ignores the Next (Skip is _NoOp there) and stays on B; the
    # hold is already advanced, so this handler sends skip_next and the daemon's change
    # cancels the hold. The window ends with B's newsong, at the latest with the cap
    # re-check (HOLD_CAP_S after the hold OPENED, then every HOLD_RECHECK_S).
    my $holdAdvance = 0;
    my $openHold = $_hold{ $client->id };
    if ($openHold && defined(my $landed = _holdJumpLanded($client, $openHold, $index))) {
        unless ($openHold->{advanced}) {
            $openHold->{advanced} = 1;
            $holdAdvance = 1;
            main::INFOLOG && $log->is_info && $log->info(
                "Connect: hold advanced by foreign jump idx=$landed (" . $client->id . ")"
            );
        }
    }
    else {
        _holdCancel($client, 'lms_jump');
    }

    require Plugins::SpotOn::Unified::DaemonManager;
    my $be   = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
    my $gate = $be->capabilities->{connectClaimGate};
    my ($staleEject, $sentVerb, $sentOutcome) = (0, undef, undef);

    if ($gate) {
        unless (__PACKAGE__->isSpotifyConnect($client)) {
            # GH #159 kept alive by the GH #216 release (review IN-06 (1)): with the claim
            # gone at session end, LMS Next/Previous on the paused stale connect stream
            # must eject it like Play does (_onPause pass-through) - the player's own
            # daemon answers 409 and Backend::Librespot ejects the stream. Same narrow
            # conditions as the unpause pass-through: a LIVE connect-* stream (not a dead
            # history URL) and NO player holding the claim. The classification is repeated
            # inline: the handlers are compiled one by one in the role harnesses.
            my $jumpSong = $client->playingSong();
            my $jumpUrl  = $jumpSong ? ($jumpSong->track->url || $jumpSong->streamUrl || '') : '';
            return unless $jumpUrl =~ m{spoton://connect-}
                && ($jumpSong->pluginData('info') || !_isDeadHistoryUrl($jumpUrl))
                && !_claimGroupPeers($client);
            $staleEject = 1;
        }
        else {
            # Suppress _onPause echo: LMS fires internal pause/stop events during
            # playlist jump (old track stops). Without this, _onPause forwards them
            # as /control/pause BEFORE the skip command takes effect. Kept for the
            # librespot path only -- Control's own requestPause historic
            # check (playmode-at-delivery, Befund 3) replaces this suppression for
            # Soloist (D-B2), where the write would be a second, needless
            # command path. (Not stamped on the stale pass-through: no claim, so
            # _onPause forwards nothing but an unpause there.)
            # 101-08 RR1-WR-A1-3: the same value is kept as the jump's own stamp - the jump's internal pause/stop are
            # the echoes it covers; an unpause inside it is the user's Play (_onPause).
            # RR2-IN-A1-2: only for a Previous (-1/+0) of a paused session - LMS stays PAUSED there, its only
            # _Resume is the user's Play; a Next re-opens the stream and resumes the session itself (GH #219).
            my $jumpTs = Time::HiRes::time();
            $client->pluginData(connectPauseTs => $jumpTs);
            my $prevOfPaused = ($index eq '-1' || $index eq '+0')
                && ($client->pluginData('connectSessionPaused') // 0) == 1;   # 101-08 jump scope
            $client->pluginData(connectJumpPauseTs => $prevOfPaused ? $jumpTs : 0);
        }
    }
    else {
        # Phase 82: in Browse, LMS' own playlist movement drives the next
        # track via getNextTrack -- no skip_* command to send (Control is the
        # single entry point, Prinzip 3.1(4)). A Soloist player WITHOUT a
        # Control instance (mode undef) returns here too -- 84-07 decision
        # (user 2026-10-11): no fallthrough into the librespot path.
        return if ($be->state->{mode} // '') ne 'connect';
    }

    # WR-01: no title key for the advancing jump (see the hold block above).
    return if $holdAdvance && ($index eq '+1' || $index eq '-1');

    # 101-04 (GH #247, D-08): Material's `playlist jump <current index>` (and the jump a `play` from STOPPED executes)
    # after the GH #230 guard stop: forwarded once through the shared branch; never for +1/+0/-1. 101-08 A1-WR-02: no
    # index comparison - LMS runs this handler after the jump, so playingSongIndex always equals an absolute target;
    # what keeps another entry out is the own-entry gate inside _forwardPlayAfterGuardStop (the jumped-to song).
    if ($gate && !$staleEject && $index =~ /^\d+$/) {   # 101-04 jump index
        return if _forwardPlayAfterGuardStop($client, $be, 'playlist_jump');
    }

    if ($index eq '+1') {
        main::INFOLOG && !$gate && $log->is_info && $log->info(
            "Connect mode: jump +1 -> Control's skip-forward route (D-B2)"
        );
        ($sentVerb, $sentOutcome) = ('skip_next', $be->control('skip_next', reason => 'jump+1'));
        # GH #219: Next in LMS on a PAUSED player is not a skip inside the pause - LMS has
        # already left PAUSED and re-opened the stream (BUFFERING, mode play). Resume the
        # Spotify session too, as an LMS unpause does (GH #158), or that stream never gets data.
        if ($gate && !$staleEject && ($client->pluginData('connectSessionPaused') // 0)) {
            $client->pluginData(connectSessionPaused => 0);
            _clearPausedSeekMark($client, 'playlist_jump');
            $client->pluginData(connectFollowUpPause => 0);   # 92-06 WR-02: one-shot mark goes with the pause mark
            $be->control('play', source => 'lms_next_while_paused');
        }
    }
    # Debug session connect-skip-prev-ton-bleibt (2026-09-24), user
    # decision 1B -- DEVIATION from D-B2 for `jump +0`: LMS decides, like
    # its own "previous" button (Slim::Buttons::Common 'jump' rew: >= 5 s
    # into the title -> `jump +0`, else `jump -1`). `+0` restarts this
    # title from 0 through the seek path (Control::requestRestart -> LMS
    # stream restart -> armed `seek 0`); a skip_prev here made Spotify
    # restart the title while LMS kept playing buffered old audio and
    # stopped 15-22 s later. Only a real `jump -1` goes to Spotify as
    # skip_prev. The role answers 'declined' where the restart cannot run
    # (LMS paused/stopped, not seekable, daemon on another title) and
    # 'unsupported' on librespot -- `+0` then keeps the skip_prev route.
    elsif ($index eq '+0' && $be->control('restart', reason => 'jump+0') eq 'ok') {
        main::INFOLOG && $log->is_info && $log->info(
            "Connect mode: jump +0 -> restart from the start via the seek path (1B)"
        );
    }
    elsif ($index eq '-1' || $index eq '+0') {
        main::INFOLOG && !$gate && $log->is_info && $log->info(
            "Connect mode: jump $index -> Control's skip-backward route (D-B2)"
        );
        ($sentVerb, $sentOutcome) = ('skip_prev', $be->control('skip_prev', reason => 'jump' . $index));
        # 101-07 (D-15): the seek it causes re-announces. 101-08 A1-IN-01: only a Previous sent ok under the claim
        # gate with the claim held (not the stale pass-through, not a failed send, not a role without the gate).
        $client->pluginData(connectPrevSentTs => Time::HiRes::time())
            if $gate && !$staleEject && ($sentOutcome // '') eq 'ok';
    }
    else {
        # 98-08 (D-10): an index the chain above does not route (+2, an absolute index nothing forwarded) fell through silently
        main::DEBUGLOG && $log->is_debug && $log->debug(
            "_onPlaylistJump: index " . ($index // 'undef') . " not handled (mac=" . ($client->id // '?') . ")"
        );
    }

    # Outcome line of the stale pass-through (review IN-04 rule: logged only after control() really ran).
    main::INFOLOG && $staleEject && defined $sentVerb && $log->is_info && $log->info(
        "_onPlaylistJump: control($sentVerb) -> $sentOutcome for " . ($client->id // '?')
        . " (stale stream after session end, GH #159)"
    );
}

# _liveCaps($client) -- the backend role's capabilities for a player whose
# daemon is up (84-08, SEAM-6.2). Replaces the former
# `helperForClient($client->id) && isa(<Soloist daemon class>)` checks of
# _connectEvent one for one: no running daemon -> {} so every per-backend
# branch falls to the generic path exactly as before; a running daemon ->
# the role says what differs (claimOnStart, connectEntry, holdOnChange,
# readyReplaysLastTrack) -- never a class name or a backend name here.
sub _liveCaps {
    my ($client) = @_;
    require Plugins::SpotOn::Unified::DaemonManager;
    return {} unless Plugins::SpotOn::Unified::DaemonManager->helperForClient($client->id);
    my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($client) or return {};
    return $be->capabilities;
}

# _connectItem($raw) -- 79-68 (GH #167, D-35, T-79-291): parse an item string
# into (kind, id, known): spotify:episode:<id> -> (episode, id, 1),
# spotify:track:<id> -> (track, id, 1), a bare id -> (track, id, 0: the kind
# is not known from the string). Anything else yields the empty list. The ONE
# place an item string is parsed (the wire's `_p2`, a stored eventTrackUri);
# every URI and URL below is built from the result (_itemUri, _itemUrl).
sub _connectItem {
    my ($raw) = @_;
    return () unless defined $raw;
    return ($1, $2, 1) if $raw =~ /^spotify:(track|episode):([A-Za-z0-9]{1,64})\z/;
    return ('track', $1, 0) if $raw =~ /^([A-Za-z0-9]{1,64})\z/;
    return ();
}

# _requestItem($request) -- 79-68: the item of a spottyconnect start/change/resume REQUEST as (kind, id, known).
# On the wire `_p2` is always a bare id (LMS turns any `name:value` token into a named parameter, so a
# `spotify:episode:<id>` could never arrive as `_p2`); Soloist::Control marks an episode or chapter with the extra
# tagged token `kind:episode` (param `kind`). librespot sends the bare id alone (known 0). The empty list means
# "no item" (an absent or empty `_p2`) or a refused one (anything _connectItem does not accept).
sub _requestItem {
    my ($request) = @_;
    my ($kind, $id, $known) = _connectItem($request->getParam('_p2'));
    return () unless defined $id;
    if (!$known && ($request->getParam('kind') // '') eq 'episode') {
        ($kind, $known) = ('episode', 1);
    }
    return ($kind, $id, $known);
}

# _itemId($raw) -- 101-08 RR1-WR-A1-1: the id of an item string (a URI or a bare id) through _connectItem, '' for
# none or a refused one. Titles are compared by id: the kind of the same item differs between the wire (bare id,
# track) and a stored eventTrackUri (spotify:episode:<id> after the episode retry).
sub _itemId {
    my ($raw) = @_;
    my (undef, $id) = _connectItem($raw);
    return $id // '';
}

# _itemUri($kind, $id) -- the Spotify URI of a Connect item (eventTrackUri).
sub _itemUri {
    my ($kind, $id) = @_;
    return "spotify:$kind:$id";
}

# _itemUrl($kind, $id) -- the LMS entry URL of a Connect item.
sub _itemUrl {
    my ($kind, $id) = @_;
    return "spoton://$kind:$id";
}

# _playUrlFor($client, $trackId, $kind) -- the LMS playlist URL a Connect entry
# plays (D-04 backend dispatch, 84-08 on capabilities->{connectEntry}):
#   pertrack  (and an item id) -> spoton://<kind>:<id> -- one LMS entry per
#             Spotify item (same audio contract as Browse); $kind is track
#             (default) or episode (79-68)
#   otherwise                  -> spoton://connect-<ms> -- the repeating
#             stream with a unique timestamp URL (librespot, Windows
#             constraint; also a per-track backend without a track id)
sub _playUrlFor {
    my ($client, $trackId, $kind) = @_;
    return _itemUrl($kind || 'track', $trackId)
        if $trackId && (_liveCaps($client)->{connectEntry} // '') eq 'pertrack';
    my $ts = int(Time::HiRes::time() * 1000);
    return sprintf("spoton://connect-%u", $ts);
}


# ---------------------------------------------------------------------------
# spottyconnect JSON-RPC dispatch handler (Binary → LMS direction, CON-03)
#
# Wire vocabulary (librespot-spoton connect.rs):
#   (79-68: start/change/resume of an episode or chapter from Soloist carry one extra TAGGED token `kind:episode`
#    after the positional arguments -> request param `kind`; the ids stay bare base62)
#   start  — new track begins (None -> Some);  p1=track_id(base62), p2=""
#   change — track changes mid-playback;        p1=new_track_id, p2=previous_track_id
#   stop   — PlayerEvent::Paused OR Stopped;    p1="", p2=""  (NOTE: no 'pause' event)
#   volume — VolumeChanged (after suppress);    p1=volume 0-100, p2=""
#   seek   — Seeked mid-playback;               p1=position in seconds (3 decimals), p2=""
#   resume — Playing after Pause (same track); p1=track_id(base62), p2=position (seconds, 3 decimals)
#   ready  — Spirc reconnected internally;      p1="", p2=""
# ---------------------------------------------------------------------------


sub _connectEvent {
    my $request = shift;
    my $client  = $request->client();
    return unless defined $client;
    $client = $client->master;

    my $cmd = $request->getParam('_cmd');

    main::INFOLOG && $log->is_info && $log->info(sprintf(
        'Got spottyconnect event for %s: %s', $client->id, $cmd
    ));

    # 79-68 (T-79-291): a non-empty item of a start/change/resume that
    # _connectItem does not accept is refused here, before the start claim and
    # before any handler state. The WARN names the command and the length only.
    if ($cmd eq 'start' || $cmd eq 'change' || $cmd eq 'resume') {
        my $rawItem = $request->getParam('_p2');
        if (defined $rawItem && length($rawItem) && !(my @accepted = _requestItem($request))) {
            $log->warn(sprintf('Connect: refused item (%d chars) for %s', length($rawItem), $cmd));
            return;
        }
        # 79-69 (GH #151, D-36): the session is back inside the power-off wait -
        # cancel the wait, keep the saved state (the next session end re-arms it).
        _powerOffCancel($client, 'connect resumed');
    }

    # Diagnostic timing (#3): capture entry timestamp when diagnosticMode is active
    my $diagMode = $prefs->get('diagnosticMode');
    my $diagTs = $diagMode ? sprintf('%.3f', Time::HiRes::time()) : '';

    # 83.1-07 (EIGENTUMSFRAGE point 3): resolved once per event for the
    # sharpened change/seek guards below -- asks the player engine's own
    # mode as a second, independent signal alongside the
    # %_claim claim of this player (90.1-03). 84-08 (SEAM-6.2): through the backend
    # role; $ctlMode re-reads its state on every call (librespot: undef).
    require Plugins::SpotOn::Unified::DaemonManager;
    my $evBe    = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
    my $ctlMode = sub { $evBe ? $evBe->state->{mode} : undef };

    # KE: browse-connect-gating -- Phase 82: Browse/Connect discrimination
    # for the Soloist backend now lives in Plugins::SpotOn::Soloist::Control
    # (`mode`), UPSTREAM of this handler. In `mode=browse`, Control's own
    # Mode-Policy (`_emit`) only ever surfaces `volume` -- every other cmd
    # (start/change/stop/resume/seek) simply never dispatches a spottyconnect
    # request while browse holds, so this handler never sees a Soloist
    # Browse echo or auto-advance for those.

    # Claim active Connect ownership on 'start' (must be synchronous, before async ops)
    if ($cmd eq 'start') {
        $client->pluginData(pendingConnect => 1);

        # D-D1: a backend whose claim is bound ONLY by its player engine's
        # transfer class (bindConnectClaim, source 'transfer';
        # capabilities->{claimOnStart} 0) must not let this generic 'start'
        # dispatch -- it fires for ANY spottyconnect start request, including
        # a stray/foreign one -- silently claim ownership. 84-08: asked of
        # the role (_liveCaps: no running daemon -> the generic path, as
        # before).
        my $startCaps = _liveCaps($client);
        if (%$startCaps && !$startCaps->{claimOnStart}) {
            if (my @startPeers = _claimGroupPeers($client)) {
                $log->warn(
                    "Connect claim: unclean source start (claim=" . join(',', @startPeers) . ", player=" . $client->id . ")"
                );
            }
        }
        else {
            # If another player had Connect, clear its state
            for my $peerId (_claimGroupPeers($client)) {
                my $oldClient = Slim::Player::Client::getClient($peerId);
                if ($oldClient) {
                    $oldClient = $oldClient->master;
                    main::INFOLOG && $log->is_info && $log->info(
                        "Player switch: clearing Connect on " . $peerId . " for " . $client->id
                    );
                }
            }

            _claimSet($client, 'start');
        }
    }

    # -----------------------------------------------------------------
    # Volume handler (CON-11): check grace period before forwarding
    # -----------------------------------------------------------------
    if ($cmd eq 'volume') {
        # Phase 82 (D-06): H6-Guard entfernt -- Control emittiert `volume`
        # nur fuer Fremdwerte (Echo ueber pending, Schonfrist in Control);
        # der strukturelle Ersatz ist der Volume-Push beim Browse-Eintritt.
        # Reversibility costly: der Guard war gegen `connect-metadata-bleed`
        # gebaut (RESEARCH/CONTEXT D-06) -- ihn wieder einzuziehen hiesse,
        # den strukturellen Ersatz erneut durch eine Ausnahme zu ersetzen.

        # Skip source-marked requests (would be from our own _onVolume, not from binary)
        return if $request->source && $request->source eq __PACKAGE__;

        my $volume = $request->getParam('_p2');
        return unless defined $volume && $volume ne '';

        # CON-11: VOLUME_GRACE_PERIOD — ignore volume events within the first N seconds
        # after daemon start. The binary's suppress_next_volume AtomicBool handles the very
        # first VolumeChanged; this grace period covers subsequent echoes during session setup.
        require Plugins::SpotOn::Unified::DaemonManager;
        if (Plugins::SpotOn::Unified::DaemonManager->uptime($client->id) < VOLUME_GRACE_PERIOD) {
            main::INFOLOG && $log->is_info && $log->info(
                "Ignoring initial volume reset right after daemon start (CON-11 grace period)"
            );
            return;
        }

        main::INFOLOG && $log->is_info && $log->info("Binary reported volume change: $volume");
        $log->warn("[DIAG] volume_from_binary: mac=" . $client->id . " volume=$volume uptime=" . sprintf('%.1f', Plugins::SpotOn::Unified::DaemonManager->uptime($client->id)) . "s") if $prefs->get('diagnosticMode');

        # Source-mark to prevent _onVolume from echoing back to binary (T-05-13)
        my $volReq = Slim::Control::Request->new($client->id, ['mixer', 'volume', $volume]);
        $volReq->source(__PACKAGE__);
        $volReq->execute();
        return;
    }

    # -----------------------------------------------------------------
    # Seek handler (CON-13): always use startOffset, NEVER ['time', N] in stream mode
    # -----------------------------------------------------------------
    if ($cmd eq 'seek') {
        # Guard (formerly grouped under "H6", 46-01): ignore Spirc seek
        # events for players not in an active Connect session (metadata/
        # position bleed fix). Unrelated to the Volume-H6 that Phase 82
        # (D-06) removed -- this one stays, Phase 83 territory. CON-17
        # exception: seek can arrive BEFORE playlist play — accept while
        # pendingConnect is set.
        #
        # D-34 (79-48): an app seek during LMS-started Browse on Soloist is
        # marked `browse` by Control (its _p4, the 4th positional). It takes
        # the same startOffset rewrite below -- never ['time', N], which would
        # re-open the stream -- but only while Control's mode really is
        # browse; every other seek keeps both guards exactly as they were.
        my $browseSeek = (($request->getParam('_p4') // '') eq 'browse') ? 1 : 0;
        if ($browseSeek && (($ctlMode->() // '') ne 'browse')) {
            main::DEBUGLOG && $log->is_debug && $log->debug(
                "Dropping browse-marked seek for " . $client->id . " (Control mode is not browse)");
            return;
        }
        unless ($browseSeek || __PACKAGE__->isSpotifyConnect($client) || $client->pluginData('pendingConnect')) {
            main::DEBUGLOG && $log->is_debug && $log->debug(
                "Dropping Connect seek event for non-Connect player " . $client->id . " (connect-guard)");
            _noteNoClaim($client, 'seek', _itemId($client->pluginData('eventTrackUri')));   # 98-08 (D-10)
            return;
        }

        # 83.1-07 (EIGENTUMSFRAGE point 3): sharpen the guard -- claim AND
        # Control mode. The guard's second purpose (D-D2 visibility) fires
        # when the claim and Control disagree; the guard's first purpose
        # (keep a Browse player out of the per-track playlist-play path
        # that would collapse the Browse playlist) is served the same way.
        if (!$browseSeek && defined $ctlMode->() && $ctlMode->() ne 'connect') {
            $log->warn("Connect claim vs Control mode disagree -- dropping change for " . $client->id
                . " (claim=" . (__PACKAGE__->isSpotifyConnect($client) ? 1 : 0)
                . " mode=" . $ctlMode->() . ", D-D2)");
            return;
        }

        my $position = $request->getParam('_p2');
        # 84-17: Control marks the seek that echoes a just-changed item
        # (queued behind the pending `change`) with `deferred`. Logged here;
        # handled as today in this task (Task 2: dropped while a hold is open).
        my $seekDeferred = $request->getParam('_p4');
        main::INFOLOG && $log->is_info && $log->info("Connect seek marked $seekDeferred (84-17)")
            if defined $seekDeferred && $seekDeferred eq 'deferred';
        # 84-17 (H-e): while a hold is open EVERY `seek ... deferred` is the
        # daemon's write-side position (the end-of-write position_sync pair,
        # the echo of the changed item): 20-35 s ahead of the audible one. It
        # is dropped -- never written to the playing song's startOffset, never
        # stored for the new song. Without a hold the marker changes nothing.
        if (defined $seekDeferred && $seekDeferred eq 'deferred'
            && defined $position && $position ne '' && $_hold{ $client->id })
        {
            main::INFOLOG && $log->is_info && $log->info(
                "Connect: deferred position dropped pos=$position (" . $client->id . ")"
            );
            return;
        }
        if (defined $position && $position ne '') {
            main::INFOLOG && $log->is_info && $log->info("Binary reported seek to: $position");
            # 101-07 (GH #247, D-11): a seek while the session is paused away from the pause position (Previous
            # in the app: seek to 0:00) marks the pause as changed; the next resume restarts the stream.
            # 101-08 RR2-WR-A1-1: or within CHANGED_UNPAUSE_CARRY_S of the LMS Play of the paused session
            if (!$browseSeek && _pausedForChangeMark($client)) {
                my $at = $client->pluginData('connectPausedAt');
                my $pausePos = ref $at ? ($at->{pos} // 0) : (eval { Slim::Player::Source::songTime($client) } || 0);
                _setChangedWhilePaused($client, 'seek') if abs($position - $pausePos) > SEEK_THRESHOLD;   # 101-07 seek mark
            }
            $log->warn("[DIAG] seek_from_binary: mac=" . $client->id . " position=$position") if $prefs->get('diagnosticMode');

            if (!$browseSeek && $client->pluginData('pendingConnect')) {
                # Seek arrived before playlist play — store for _onNewSong to apply
                # AFTER the new song object is created (CON-17 race prevention)
                $client->pluginData(progress => $position);
                $client->pluginData(pendingConnect => 0);
                main::INFOLOG && $log->is_info && $log->info(
                    "Stream mode seek deferred: progress=$position (pending connect)"
                );
            } else {
                # CON-13: Use startOffset to adjust position without triggering
                # _JumpToTime → _Stop + _Stream (which would restart the HTTP stream)
                my $song = $client->playingSong();
                if ($song) {
                    my $elapsed = _streamElapsedSeconds($client);
                    $song->startOffset($position - $elapsed);
                    # 98-08 (D-10): songTime after the adjust and whether the status push went out (a push that dies reads `failed`)
                    my $statusPush = eval { Slim::Control::Request::notifyFromArray($client, ['newmetadata']); 1 } ? 'ok' : 'failed';
                    main::INFOLOG && $log->is_info && $log->info(
                        "Stream mode seek: adjusted startOffset to " . $song->startOffset()
                        . " songTime=" . sprintf('%.3f', eval { Slim::Player::Source::songTime($client) } || 0)
                        . " status_push=$statusPush"
                    );
                    # 101-07 (GH #236, D-15): the seek of a forwarded Previous is announced once more when the
                    # offset is final; a later seek inside the window moves the one re-announce (killTimers).
                    my $prevTs = $client->pluginData('connectPrevSentTs') || 0;
                    if ($prevTs && Time::HiRes::time() - $prevTs <= PREV_SEEK_WINDOW_S) {   # 101-07 prev window
                        Slim::Utils::Timers::killTimers($client, \&_posbarRenotify);
                        Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + POSBAR_RENOTIFY_S, \&_posbarRenotify);
                    }
                }
            }
        }
        return;
    }

    # -----------------------------------------------------------------
    # Resume handler (CON-05, D-02): binary sends resume notify after Pause->Playing
    # transition on same track. Unpauses squeezelite via ['pause', 0] (source-marked
    # to prevent _onPause echo, T-05-13). Adjusts startOffset per CON-13.
    # -----------------------------------------------------------------
    if ($cmd eq 'resume') {
        _settleCancel($client, 'resume');    # 84.3-01
        my ($kind, $trackId, $kindKnown) = _requestItem($request);    # 79-68
        $kind ||= 'track';
        my $position = $request->getParam('_p3');

        # Check actual playing URL, not just the %_claim flag.
        # The flag stays set after source switch because 'stop' from Spotify
        # (pause forwarding) doesn't clear it — only _onNewSong clears it.
        # Phase 44 fix: use track->url (the original spoton://connect-* URL),
        # not streamUrl (which becomes the direct-streamed http://…/stream
        # proxy URL after canDirectStream resolves it).
        my $song = $client->playingSong();
        my $currentUrl = $song ? ($song->track->url || $song->streamUrl || '') : '';

        # Determine if the player is on a live Connect stream.
        # pluginData('info') is set by _fetchTrackMetadata for live sessions.
        # _isDeadHistoryUrl alone is insufficient: live tracks also get spotifyUri
        # cached during playback, so we must check pluginData to avoid false positives.
        # Phase 78-04: Soloist Connect sessions use spoton://track:ID URLs, so
        # also ask Control's own mode as "on Connect stream" (83.1-07:
        # replaces the former Soloist track-ID URL-matching heuristic --
        # Control reporting mode='connect' with an observed track, on a
        # current spoton://track:/episode: URL, is the same fact the
        # heuristic inferred from the daemon's lastTrackId, now asked
        # directly).
        my $hasLiveMetadata = $song && $song->pluginData('info');
        my $isDeadHistory = $currentUrl =~ m{spoton://connect-} ? _isDeadHistoryUrl($currentUrl) : 0;
        # 101-04 (GH #250, D-06): the own live entry LMS re-created without `info` is the session, not history
        my $ownLive = _isOwnLiveConnectEntry($client);
        my $actuallyInConnect = (($currentUrl =~ m{spoton://connect-})
                             && ($hasLiveMetadata || !$isDeadHistory || $ownLive))
                             || (($ctlMode->() // '') eq 'connect' && $evBe->state->{observedTrack}
                                 && $currentUrl =~ m{^spoton://(?:track|episode):});

        $log->warn("[DIAG] resume_check: streamUrl=" . ($currentUrl || 'undef')
            . " trackUrl=" . ($song ? ($song->track->url || 'undef') : 'no_song')
            . " hasLiveMetadata=" . ($hasLiveMetadata ? 1 : 0)
            . " isDeadHistory=" . ($isDeadHistory ? 1 : 0)
            . " actuallyInConnect=" . ($actuallyInConnect ? 1 : 0)
            . " isPlaying=" . ($client->isPlaying ? 1 : 0)
            . " isPaused=" . ($client->isPaused ? 1 : 0)
            . " ownLive=" . ($ownLive ? 1 : 0)
        ) if $diagMode;
        main::INFOLOG && $ownLive && !$hasLiveMetadata && $isDeadHistory && $log->is_info && $log->info(
            "resume on own live Connect entry without metadata - not dropped (" . $client->id . ")"
        );

        # 92-06 (GH #230, review HIGH): after `stop paused-start` (or the never-started stop) LMS
        # is STOPPED while its playing song still is the player's own live `spoton://connect-`
        # entry and the claim is held. The plain path below would send `pause 0`, which on a
        # stopped player is LMS's own unmarked `playlist jump` without the newTrack and
        # connectStartTime protection: that case takes the re-entry branch (source-marked
        # `playlist play`). A PAUSED LMS keeps the plain `pause 0`.
        # 97.3-02 (D-01 item 2): the same for the per-track backend (Soloist) after ITS paused-start
        # (connectPausedStart, set in the stop branch): its own entry is a spoton://track:<id>, and `pause 0`
        # would re-open it at 0:00 instead of the daemon's position. Any other stopped Soloist entry keeps
        # the plain path (84.3 S10, KF-1: the app Play after a settled stop).
        my $stoppedOnOwnEntry = ($actuallyInConnect && !$client->isPlaying && !$client->isPaused
            && ($currentUrl =~ m{spoton://connect-}
                || ($client->pluginData('connectPausedStart') && _playsOwnPerTrackConnectEntry($client, $evBe)))
            && __PACKAGE__->isSpotifyConnect($client)) ? 1 : 0;
        # 97.3-06 (re-review R1-WR-01): since the own-entry test compares ids (IN-03), a stopped LMS on a per-track
        # entry that is NOT the session's (a start the restart gate suppressed while LMS stood on an older Browse
        # entry) fell to the plain `pause 0` = `playlist jump` to that old entry. Stopped only: a PLAYING foreign
        # entry is the 84-17 hold and keeps the plain path.
        my $perTrackConnect = (($ctlMode->() // '') eq 'connect' && $evBe->state->{observedTrack}
            && $currentUrl =~ m{^spoton://(?:track|episode):}) ? 1 : 0;
        my $stoppedOnForeignEntry = ($perTrackConnect && !$client->isPlaying && !$client->isPaused
            && !_playsOwnPerTrackConnectEntry($client, $evBe)) ? 1 : 0;
        # 101-07 (GH #247, D-11): the title or the position changed while the session was paused and LMS still
        # holds the old stream PAUSED: the strm-u unpause would play the player's buffer of the old audio, so the
        # resume restarts the stream through the re-entry below. Path B (stream gone) keeps the jumpToTime path.
        # 101-08 A1-CR-02: or LMS is already playing that old stream because the Play came from LMS (its own
        # unpause ran first, _onPause carried the mark).
        my $lmsUnpauseTs = $client->pluginData('connectChangedLmsUnpauseTs') || 0;
        my $lmsUnpaused  = ($lmsUnpauseTs && Time::HiRes::time() - $lmsUnpauseTs <= CHANGED_UNPAUSE_CARRY_S
            && $client->isPlaying) ? 1 : 0;
        # 101-08 RR6-WR-A1-2: a mark the reload pair of a relinked title withdrew (_withdrawChangedWhilePaused) is
        # decided by this resume's position: within SEEK_THRESHOLD of the pause position it stays withdrawn (the
        # plain unpause), otherwise (or without a position) it is set again and the stream restarts.
        my $pausedAt = $client->pluginData('connectPausedAt');
        if (ref $pausedAt && delete $pausedAt->{withdrawn}) {
            _setChangedWhilePaused($client, 'resume position')
                unless defined $position && $position =~ /^\d+(?:\.\d+)?$/
                && abs($position - ($pausedAt->{pos} // 0)) <= SEEK_THRESHOLD;   # 101-08 withdrawn position
        }
        my $changedWhilePaused = (($client->pluginData('connectChangedWhilePaused') // 0)
            && (($client->isPaused && !_pausedStreamGone($client)) || $lmsUnpaused)) ? 1 : 0;   # 101-07 restart gate
        _clearChangedWhilePaused($client, 'resume');   # 101-07 resume clear
        $client->pluginData(connectPausedStart => 0);    # 97.3-02: a resume ends the paused-start episode
        _clearGuardStop($client, 'resume');              # 101-04

        if (!$actuallyInConnect || $stoppedOnOwnEntry || $stoppedOnForeignEntry || $changedWhilePaused) {
            if ($changedWhilePaused) {
                main::INFOLOG && $log->is_info && $log->info(
                    "unpause after a change during pause - restarting the stream (" . $client->id . ")"
                );
            }
            elsif ($stoppedOnOwnEntry) {
                main::INFOLOG && $log->is_info && $log->info(
                    "GH #230: resume on a stopped player standing on its own Connect entry - re-entering Connect via playlist play: " . $client->id
                );
            }
            elsif ($stoppedOnForeignEntry) {
                main::INFOLOG && $log->is_info && $log->info(
                    "GH #230: resume on a stopped player standing on another title's entry - re-entering Connect via playlist play: " . $client->id
                );
            }
            # History replay: _onPause already skipped the daemon forward, so this
            # resume event is spurious — drop it and let getNextTrack do the translation.
            if ($currentUrl =~ m{spoton://connect-}
                && !$hasLiveMetadata && _isDeadHistoryUrl($currentUrl) && !_isOwnLiveConnectEntry($client)) {
                # 98-08 (D-10): WARN, not INFO - a resume the app sent that nobody acted on must be visible at the default level
                $log->warn(
                    "Dropping spurious resume for dead history URL - Browse pipeline handles playback"
                );

                $log->warn("[DIAG] [$diagTs] resume: player=" . $client->id
                    . " track=" . ($trackId || 'none')
                    . " position=" . ($position || 'none')
                    . " actuallyInConnect=0 deadHistory=1"
                    . " elapsed=" . sprintf('%.3f', Time::HiRes::time() - $diagTs)
                ) if $diagMode;

                return;
            }

            main::INFOLOG && $log->is_info && $log->info(
                "Resume while not on Connect stream - re-entering Connect via playlist play"
            );

            # GH #151: this re-entry powers the player on (playlist play
            # below) — save the pre-Connect power state if no session save
            # exists yet (e.g. a restart-suppressed session resuming here;
            # first save wins, same rule as the start handler).
            if (!defined _prevPowerGet($client)) {
                _prevPowerSet($client, $client->power ? 1 : 0);
                main::INFOLOG && $log->is_info && $log->info(
                    "Saved pre-Connect power state for " . $client->id . ": "
                    . (_prevPowerGet($client) ? 'on' : 'off') . " (GH #151)"
                );
            }

            # CR-01: re-establish ownership — 'resume' is the only entry path
            # after a D-16 stale-claim release; 'start' will not fire for a
            # restored session that already has a current track.
            # D-D2: unclean-source warn for a Soloist helper's resume
            # re-entry, mirroring the 'start' branch's check above -- the
            # resume write itself stays in place (EIGENTUMSFRAGE point 3,
            # D-C1 ordering; only a log line is added here).
            my @resumePeers = _claimGroupPeers($client);
            if ((_liveCaps($client)->{connectEntry} // '') eq 'pertrack' && @resumePeers) {
                $log->warn(
                    "Connect claim: unclean source resume (claim=" . join(',', @resumePeers) . ", player=" . $client->id . ")"
                );
            }
            if (@resumePeers) {
                main::INFOLOG && $log->is_info && $log->info(
                    "Player switch on resume re-entry: " . join(',', @resumePeers) . " -> " . $client->id);
            }
            _claimSet($client, 'resume');

            # Suppress transitional pause/stop events (same as 'start' handler):
            # newTrack prevents _onPause from forwarding the LMS stop-before-play
            # sequence to the binary, which would immediately re-pause Spotify.
            $client->pluginData(connectPauseTs => 0);
            $client->pluginData(connectSessionPaused => 0);   # GH #158: resuming
            _clearPausedSeekMark($client, 'resume_reentry');
            $client->pluginData(connectFollowUpPause => 0);   # 92-06 WR-02: one-shot mark goes with the pause mark
            $client->pluginData(newTrack => 1);
            _armNewTrackFallback($client);   # H7
            $client->pluginData(connectStartTime => Time::HiRes::time());

            if ($currentUrl =~ m{^spoton://} && $currentUrl !~ m{spoton://connect-}) {
                my $stopReq = Slim::Control::Request->new($client->id, ['stop']);
                $stopReq->source(__PACKAGE__);
                $stopReq->execute();
            }

            if ($trackId) {
                $client->pluginData(eventTrackUri => _itemUri($kind, $trackId));
            }

            # D-04 backend dispatch: Soloist Connect uses spoton://track:ID
            # entries (same audio contract as Browse); librespot keeps the
            # repeating-stream spoton://connect-<ts> URL (Windows constraint).
            # 84-08: _playUrlFor asks the role's connectEntry.
            my $playUrl = _playUrlFor($client, $trackId, $kind);
            if ($playUrl =~ m{^spoton://(?:track|episode):}) {
                $client->pluginData(connectStreamDispatchTs => Time::HiRes::time());   # 84-02: _streamElapsedSeconds
                $client->pluginData(connectOwnPlayUri => $playUrl);   # 84.2-05: one-shot dispatch marker (see _dispatchChangePlay)
                # 84-02 C4-c: the reactivation transfer-in (seek + resume while
                # LMS holds no song): the seek echo had no song to adjust, this
                # re-entry is where the app position is still known -- hand it
                # to _onNewSong like the start handler does.
                if (defined $position && $position ne '' && $position > 0) {
                    $client->pluginData(progress => $position);
                }
            }
            _rememberConnectPlayUrl($client, $playUrl);    # 88-06: the player's own last Connect entry
            my $playReq = Slim::Control::Request->new($client->id, [
                'playlist', 'play', $playUrl
            ]);
            $playReq->source(__PACKAGE__);
            $playReq->execute();

            $client->pluginData(pendingConnect => 0);

            if ($trackId) {
                _fetchTrackMetadata($client, $trackId, $kind, $kindKnown);
            }

            $log->warn("[DIAG] [$diagTs] resume: player=" . $client->id
                . " track=" . ($trackId || 'none')
                . " position=" . ($position || 'none')
                . " actuallyInConnect=0 reEntering=1"
                . " url=$playUrl"
                . " elapsed=" . sprintf('%.3f', Time::HiRes::time() - $diagTs)
            ) if $diagMode;

            return;
        }

        main::INFOLOG && $log->is_info && $log->info(
            "Resume event: trackId=$trackId position=$position"
        );

        # GH #151 (79-69, found live on lavender-UAT 2026-11-02): a session can be entered by this
        # `resume` alone - the daemon still holds its paused session, no `start` arrives, the player
        # already holds the Connect stream - and the `pause 0` below powers the player on. The
        # pre-Connect power state is saved HERE too (first save wins, same rule as the start handler
        # and the re-entry above); without it the session end finds nothing saved and the opt-in
        # power-off never runs.
        if (!defined _prevPowerGet($client)) {
            _prevPowerSet($client, $client->power ? 1 : 0);
            main::INFOLOG && $log->is_info && $log->info(
                "Saved pre-Connect power state for " . $client->id . ": "
                . (_prevPowerGet($client) ? 'on' : 'off') . " (GH #151)"
            );
        }

        # Unpause squeezelite — CRITICAL: use ['pause', 0] NOT ['play'].
        # ['play'] would open a new HTTP stream connection and break the
        # continuous PCM stream (Pitfall 1). Source-mark for T-05-13 loop prevention.
        $client->pluginData(connectSessionPaused => 0);   # GH #158: session resumed
        _clearPausedSeekMark($client, 'resume_unpause');
        $client->pluginData(connectFollowUpPause => 0);   # 92-06 WR-02: one-shot mark goes with the pause mark
        $client->pluginData(connectPauseTs => Time::HiRes::time());

        # 84-26 F-24-2 (C6, 84-24): LMS PAUSED with the stream gone (PAUSED-IDLE) -- the plain
        # `['pause', 0]` below reaches `_JumpOrResume` and re-opens the title at LMS's stale
        # `resumeTime` (see _pausedStreamGone for the state-table columns). Set LMS's resume position
        # to the DAEMON's first, so the re-open and the seek chain carry the daemon's figure:
        # `controller->jumpToTime` while PAUSED -> `_JumpPaused` (SC:166, :1051-1090) sets
        # `resumeTime = $position` and calls `_pauseStreaming` (a no-op on an idle stream). A direct
        # controller call, never `Slim::Control::Request ['time']`: no `['time']` notification exists
        # for `_onSeek` (:1278-1282) to loop on. The floor RESUME_JUMP_MIN_MS keeps a sub-second reset
        # figure from restarting the title.
        my $jumped = 0;
        if (defined $position && $position ne '' && $position * 1000 >= RESUME_JUMP_MIN_MS
            && _pausedStreamGone($client))
        {
            $client->controller->jumpToTime($position);
            $jumped = 1;
            main::INFOLOG && $log->is_info && $log->info(
                "Connect: resume while LMS paused with the stream gone -- resume position set to the daemon's $position s, startOffset adjust skipped ("
                . $client->id . ")"
            );
        }

        # GH #201 round 2 (P1): read the player's elapsed BEFORE the unpause. While PAUSED
        # Squeezebox2::songElapsedSeconds returns the last STAT's elapsed raw; once `['pause', 0]`
        # has made the player PLAYING it adds (now - that STAT's timestamp), i.e. the whole gap since
        # the last PAUSED heartbeat (Squeezebox2.pm:454-456) although the player did not move. Read
        # after the unpause, `position - elapsed` carried that gap and LMS's clamped clock sat at 0
        # for exactly the gap (0.3-3.1 s, six rig runs). Only the startOffset write below uses it, so
        # it is read under the same gating; the write itself stays AFTER the unpause, where
        # StreamingController::_Resume still sees the startOffset it saw before this change (its
        # sync start point derives from it).
        my $elapsedBeforeUnpause;
        if (defined $position && $position ne '' && !$jumped && $client->playingSong()) {
            $elapsedBeforeUnpause = _streamElapsedSeconds($client);
        }

        # 98-08 (D-10, GH #247): the plain unpause below plays the buffer of the stream LMS holds PAUSED. When the title the
        # app resumes is not the one paused (connectPausedAt, set at the pause) and no changed-while-paused mark made this
        # resume restart the stream (that case returned above), the listener hears the old title's audio. One WARN with both
        # ids; a stream already gone (PAUSED-IDLE) re-opens fresh data and does not count.
        if (!$jumped && $trackId && $client->isPaused && !_pausedStreamGone($client)) {
            my $pausedTitle = ref $pausedAt ? _itemId($pausedAt->{track}) : '';
            $log->warn(
                "SpotOn Connect: unpause resumes buffered data of a changed title (mac=" . $client->id
                . " paused_title=$pausedTitle current_title=$trackId)"
            ) if length $pausedTitle && $pausedTitle ne $trackId;
        }

        my $unPauseReq = Slim::Control::Request->new($client->id, ['pause', 0]);
        $unPauseReq->source(__PACKAGE__);
        $unPauseReq->execute();

        # CON-13: Sync position via startOffset — NEVER use ['time', N] in stream mode.
        # startOffset adjusts songTime without triggering _JumpToTime -> _Stop + _Stream.
        #
        # 84-17 (H-e): not during a hold. A `resume` for the deferred track
        # (or marked `deferred` by Control) carries the daemon's write-side
        # position; written to the PLAYING song's startOffset it would jump
        # the old title's clock by the whole downstream buffer (+31.8 s in
        # run 3). Dropped with one line; the `['pause', 0]` above stays (a
        # no-op on a playing player).
        my $resumeDeferred = $request->getParam('_p4');
        my $holdNow = $_hold{ $client->id };
        if ($holdNow && defined $position && $position ne ''
            && ((defined $resumeDeferred && $resumeDeferred eq 'deferred')
                || (defined $trackId && $trackId eq $holdNow->{trackId})))
        {
            main::INFOLOG && $log->is_info && $log->info(
                "Connect: deferred position dropped pos=$position (" . $client->id . ")"
            );
        }
        elsif (defined $position && $position ne '' && !$jumped) {
            # 84-26 F-24-2: skipped when the jump was taken -- this write is `position - the OLD stream's
            # elapsed` (84-24 C6 extract.txt:162 `Resume: adjusted startOffset to 25.191`), the re-opened
            # song's clock comes from the seekdata instead (onStream sets its startOffset to the seek target).
            my $song = $client->playingSong();
            if ($song && defined $elapsedBeforeUnpause) {
                my $elapsed = $elapsedBeforeUnpause;   # P1: the PAUSED player's elapsed, read above
                $song->startOffset($position - $elapsed);
                main::INFOLOG && $log->is_info && $log->info(
                    "Resume: adjusted startOffset to " . $song->startOffset()
                );
            }
        }

        $log->warn("[DIAG] [$diagTs] resume: player=" . $client->id
            . " track=" . ($trackId || 'none')
            . " position=" . ($position || 'none')
            . " actuallyInConnect=1"
            . " elapsed=" . sprintf('%.3f', Time::HiRes::time() - $diagTs)
        ) if $diagMode;

        return;
    }

    # -----------------------------------------------------------------
    # Ignore stop events during initial new-track window (newTrack flag prevents
    # race between start event processing and LMS stop-before-play sequence)
    # 79-61 (FULL-2 WR-04): a session end (stop 'inactive') is never a
    # transitional stop -- it reaches its handler below inside this window too
    # (a transfer away 1-2 s after the start used to be swallowed here).
    # -----------------------------------------------------------------
    # 92-06 (GH #230 R3 WR-01): the same trust as fix A below - both setters of newTrack issue
    # `playlist play` right after, so strict PLAYING with the claim held means the new stream and
    # the stop is the user's app pause, not the transitional stop-before-play. While LMS buffers
    # (not strictly playing) the filter still swallows it.
    # 92-06 (GH #230 paused transfer): `stop paused-start` (92-05: a transfer that arrived
    # paused and got no Playing) is no transitional stop either - it passes this filter and
    # the start grace below, and is decided in the stop branch.
    if ($cmd eq 'stop' && $client->pluginData('newTrack')
        && ($request->getParam('_p2') || '') ne 'inactive'
        && ($request->getParam('_p2') || '') ne 'paused-start'
        && !($client->isPlaying(1) && __PACKAGE__->isSpotifyConnect($client))) {
        main::INFOLOG && $log->is_info && $log->info(
            "Ignoring stop event while starting new track"
        );
        return;
    }

    # -----------------------------------------------------------------
    # Start: issue playlist play with spoton://connect-<ts> URL
    # (CON-17: progress stored BEFORE playlist play command)
    # -----------------------------------------------------------------
    if ($cmd eq 'start') {
        # 88-10 (D-20, IN-05 of the #216 review): the helper's session counter rides on _p4
        # (`start <id> <pos> <counter>`, 88-05 wire). Stored FIRST, above the restart-gate
        # suppression return below: a suppressed start is still the current session, and its own
        # later `stop inactive` would otherwise compare against an older counter and be ignored.
        # Digits only: Soloist's 'restored' marker in the same slot keeps its meaning and stores
        # nothing (D-06).
        {
            my $sessionCounter = $request->getParam('_p4');
            if (defined $sessionCounter && $sessionCounter =~ /^\d+$/) {
                $client->pluginData(connectSessionCounter => $sessionCounter);
            }
        }
        _holdCancel($client, 'start');    # 84-17 (H-c): a new session
        _settleCancel($client, 'start');  # 84.3-01
        $client->pluginData(connectPausedStart => 0);    # 97.3-02: a new session ends the paused-start episode
        _clearGuardStop($client, 'start');               # 101-04
        _clearChangedWhilePaused($client, 'start');      # 101-07
        my ($kind, $trackId, $kindKnown) = _requestItem($request);    # 79-68
        $kind ||= 'track';
        # 84-02 C4-c: Control's transfer-in passes the app position (seconds,
        # '%.3f') as the third parameter; '' when unknown. It becomes the
        # CON-17 progress that _onNewSong applies to the new Song's clock --
        # the same hand-over the deferred seek echo uses for librespot.
        my $startPosition = $request->getParam('_p3');

        # KE: browse-connect-gating -- the old 78-02 echo guard here (trackId
        # match against _currentSpotonTrackUrl) is gone. A Soloist Browse
        # echo never reaches this handler at all now: Control's own
        # Mode-Policy (mode=browse) suppresses it at the source (82-05). Any
        # 'start' that arrives here for a Soloist backend is by construction
        # a genuine Connect transfer (device_changed(is_active:true) is what
        # switches Control's mode to connect right before it emits).

        # ROADMAP Phase 76 (auto-play after LMS restart): provenance gate.
        # A 'start' arriving within RESTART_START_GRACE of the daemon's own
        # (re)spawn while the LMS player is idle is a re-announcement of a
        # restored/dormant session — NOT a fresh user transfer (see constant
        # comment for the captured event sequence). Suppress the playlist
        # play (no self-starting audio), but keep the session visible and
        # manually resumable: metadata is still fetched, and a later play
        # tap in the Spotify app arrives as 'resume' whose not-on-Connect-
        # stream branch re-enters via playlist play normally.
        #
        # D-16 (RC-2 stale-claim hygiene): the ownership claim
        # the player's %_claim entry deliberately STAYS (the dormant session
        # remains identifiable and manually resumable), but pendingConnect
        # must NOT — it is strictly the start-event-precedes-playlist-play
        # window flag (used by the change/seek handlers' || pendingConnect
        # exceptions), and leaking it lets those handlers manipulate
        # whatever the player is actually doing (metadata bleed, KE
        # connect-metadata-bleed) for the lifetime of the dormant session.
        # The non-suppressed path clears it at the playlist-play site
        # (line after $playReq->execute); the resume re-entry path clears
        # it likewise. This suppressed branch must clear it too.
        #
        # The isPlaying exception preserves daemon-crash recovery: if the
        # player was already audibly playing when the daemon respawned,
        # resuming the stream is not a "self-start".
        # (Unrelated to pref_enableAutoplay — that is DSTM autoplay.)
        require Plugins::SpotOn::Unified::DaemonManager;
        my $daemonUptime = Plugins::SpotOn::Unified::DaemonManager->uptime($client->id) || 0;
        # 79-61 (FULL-2 WR-06): a backend that knows the start re-announces a
        # restored session marks it 'restored' (_p4); that start is suppressed
        # whatever the uptime -- a Soloist daemon adopts its restored session
        # up to 8.4 s after spawn, past this 5 s window (DaemonManager.pm:84-89).
        my $restoredStart = (($request->getParam('_p4') // '') eq 'restored') ? 1 : 0;
        if (!$client->isPlaying
            && ($restoredStart || ($daemonUptime > 0 && $daemonUptime < RESTART_START_GRACE))) {
            main::INFOLOG && $log->is_info && $log->info(sprintf(
                "Suppressing Connect autoplay for %s: start event %.2fs after daemon spawn "
                . "with idle player - restored session, not a user transfer (Phase 76 restart gate)",
                $client->id, $daemonUptime
            ));

            if ($trackId) {
                $client->pluginData(eventTrackUri => _itemUri($kind, $trackId));
                _fetchTrackMetadata($client, $trackId, $kind, $kindKnown);
            }

            $log->warn("[DIAG] [$diagTs] start_suppressed: player=" . $client->id
                . " track=" . ($trackId || 'none')
                . " daemonUptime=" . sprintf('%.2f', $daemonUptime)
            ) if $diagMode;

            # D-16: clear the start-window flag — the playlist play was
            # suppressed, so there is no pending start to protect.
            $client->pluginData(pendingConnect => 0);

            # 88-06 (D-03): a pull-back waits for this start; no play was issued, so the
            # pending open continues on the live stream itself (issuedPlay 0).
            _transferConfirmed($evBe, $client, 'start', 0, ($trackId ? _itemUri($kind, $trackId) : undef));

            return;
        }

        # GH #151: save the pre-Connect power state ONCE per session, BEFORE
        # the playlist play below powers the player on. First save wins:
        # repeated start events within one session (transfer away/back,
        # Spirc reconnect) must not overwrite the saved value with the
        # now-on state. Cleared at a real session end (stop 'inactive'
        # marker) or when the user starts other playback (_onNewSong).
        if (!defined _prevPowerGet($client)) {
            _prevPowerSet($client, $client->power ? 1 : 0);
            main::INFOLOG && $log->is_info && $log->info(
                "Saved pre-Connect power state for " . $client->id . ": "
                . (_prevPowerGet($client) ? 'on' : 'off') . " (GH #151)"
            );
        }

        # Clear echo suppression — new track start is authoritative
        $client->pluginData(connectPauseTs => 0);
        # GH #158: a fresh session start supersedes any remembered pause state
        $client->pluginData(connectSessionPaused => 0);
        _clearPausedSeekMark($client, 'start');
        $client->pluginData(connectFollowUpPause => 0);   # 92-06 WR-02: one-shot mark goes with the pause mark

        # D-08 mutual exclusion: stop any Browse playback on this player.
        # Phase 78-04: do not stop a Soloist-owned Connect session (the
        # Connect re-start is re-announcing the same daemon session).
        # 83.1-07: replaces the former Soloist track-ID URL-matching
        # heuristic with Control's own mode.
        my $song = $client->playingSong();
        my $currentUrl = $song ? ($song->streamUrl || '') : '';
        if ($currentUrl =~ m{^spoton://} && $currentUrl !~ m{spoton://connect-}
            && ($ctlMode->() // '') ne 'connect')
        {
            main::INFOLOG && $log->is_info && $log->info(
                "D-08: Connect start stopping Browse playback on " . $client->id
            );
            my $stopReq = Slim::Control::Request->new($client->id, ['stop']);
            $stopReq->source(__PACKAGE__);
            $stopReq->execute();
        }

        # Mark new track in progress (prevents premature newsong handling)
        $client->pluginData(newTrack => 1);
        _armNewTrackFallback($client);   # H7
        $client->pluginData(connectStartTime => Time::HiRes::time());

        # CON-17: store progress from initial seek event (already set in 'seek' handler above)
        # The progress is stored in pluginData BEFORE we issue playlist play.
        # _onNewSong will read and apply it after the new Song object is created.

        # Stale-API-fallback: if API returns no track, use the binary's track_id
        if ($trackId) {
            $client->pluginData(eventTrackUri => _itemUri($kind, $trackId));
        }

        # D-04 backend dispatch: Soloist Connect uses spoton://track:ID
        # entries (same audio contract as Browse); librespot keeps the
        # repeating-stream spoton://connect-<ts> URL (Windows constraint).
        # $trackId is already in scope from _p2 above.
        # 84-08: _playUrlFor asks the role's connectEntry.
        my $startPlayUrl = _playUrlFor($client, $trackId, $kind);
        {
            if ($startPlayUrl =~ m{^spoton://(?:track|episode):}) {
                $client->pluginData(connectStreamDispatchTs => Time::HiRes::time());   # 84-02: _streamElapsedSeconds
                $client->pluginData(connectOwnPlayUri => $startPlayUrl);   # 84.2-05: one-shot dispatch marker (see _dispatchChangePlay)
                # 84-02 C4-c: a transfer-in enters mid-title and no seek echo
                # follows (live 2026-09-30 11:03:46: verbs = start only) --
                # hand the app position to _onNewSong as the initial clock.
                if (defined $startPosition && $startPosition ne '' && $startPosition > 0) {
                    $client->pluginData(progress => $startPosition);
                }
            }
        }
        _rememberConnectPlayUrl($client, $startPlayUrl);    # 88-06: the player's own last Connect entry
        my $playReq = Slim::Control::Request->new($client->id, [
            'playlist', 'play', $startPlayUrl
        ]);
        $playReq->source(__PACKAGE__);
        $playReq->execute();

        $client->pluginData(pendingConnect => 0);

        # 88-06 (D-03): the session came back while a pull-back is pending -- the
        # open waiting for it was superseded by the `playlist play` just issued.
        _transferConfirmed($evBe, $client, 'start', 1, ($trackId ? _itemUri($kind, $trackId) : undef));

        # Fetch metadata for NowPlaying display via API::SpClient (D-08/D-13)
        if ($trackId) {
            _fetchTrackMetadata($client, $trackId, $kind, $kindKnown);
        }

        $log->warn("[DIAG] [$diagTs] start: player=" . $client->id
            . " track=" . ($trackId || 'none')
            . " url=$startPlayUrl"
            . " elapsed=" . sprintf('%.3f', Time::HiRes::time() - $diagTs)
        ) if $diagMode;

        return;
    }

    # -----------------------------------------------------------------
    # Change: track changed mid-playback (stream continues, metadata updates)
    # -----------------------------------------------------------------
    if ($cmd eq 'change') {
        _settleCancel($client, 'change');    # 84.3-01
        # 88-06 (D-03): a change while a pull-back is pending is the session's arrival
        # on this player. Reported BEFORE the connect-guard below, which drops a change
        # for a player that holds no claim yet; no play was issued here (issuedPlay 0),
        # so the pending open continues on the live stream.
        # 88 review WR-05: ... and the player that continues on the live stream must
        # HOLD the claim. The claim was only written on `start` and on the resume
        # re-entry, so a pull-back confirmed by `change` left a player streaming the
        # session with isSpotifyConnect false: later changes were dropped by the guard
        # below (stale title), an app pause was not applied and LMS pause/stop were not
        # forwarded. Bound here, only while a pull-back is pending for this player (a
        # change for a player with nothing pending keeps the guard), and the handler
        # then goes on like for any claim holder (metadata of the new title), with
        # two exceptions marked $confirmsPullback below: LMS holds the opened song in
        # TRACKWAIT, so there is no running clock to reset, and the forced unpause
        # would be a `pause 0` on a STOPPED player, which LMS turns into a second
        # `playlist jump` (Commands::playcontrolCommand) on top of the open that
        # continues by itself.
        # 88 review round 2 R2-WR-02: ... and only while the player still sits on the open
        # the pull-back belongs to, i.e. its own last Connect entry. The pending record
        # outlives an open that other content superseded (until the session arrives or
        # TRANSFER_WAIT_S); a change then must not bind a claim for a player that plays a
        # radio station or a local file (connect-metadata-bleed). _transferConfirmed below
        # keeps running unconditionally.
        my $confirmsPullback = 0;
        if ($evBe && $evBe->can('transferPending') && $evBe->transferPending($client)) {
            my $open    = $client->playingSong();
            my $openUrl = $open ? ($open->track->url // '') : '';
            my $last    = __PACKAGE__->lastConnectPlayUrl($client);
            $confirmsPullback = 1 if defined $last && $openUrl eq $last;
        }
        __PACKAGE__->bindConnectClaim($client, 'transfer-back') if $confirmsPullback;
        {
            my ($cKind, $cId) = _requestItem($request);   # 101-08 A1-CR-01: the confirming item
            _transferConfirmed($evBe, $client, 'change', 0, ($cId ? _itemUri($cKind, $cId) : undef));
        }
        # Guard (formerly grouped under "H6", 46-01): ignore Spirc change
        # events for players not in an active Connect session — a change for
        # a player back in Browse mode would overwrite Browse metadata
        # (known error: connect-metadata-bleed). Unrelated to the Volume-H6
        # that Phase 82 (D-06) removed -- this one stays, Phase 83
        # territory. pendingConnect exception mirrors the seek handler
        # (event may precede playlist play).
        unless (__PACKAGE__->isSpotifyConnect($client) || $client->pluginData('pendingConnect')) {
            main::DEBUGLOG && $log->is_debug && $log->debug(
                "Dropping Connect change event for non-Connect player " . $client->id . " (connect-guard)");
            {
                my (undef, $ncId) = _requestItem($request);   # 98-08 (D-10): the title the daemon announced
                _noteNoClaim($client, 'change', $ncId);
            }
            return;
        }

        # 83.1-07 (EIGENTUMSFRAGE point 3): sharpen the guard -- claim AND
        # Control mode. The guard's second purpose (D-D2 visibility) fires
        # when the claim and Control disagree; the guard's first purpose
        # (keep a Browse player out of the per-track playlist-play path
        # that would collapse the Browse playlist) is served the same way.
        if (defined $ctlMode->() && $ctlMode->() ne 'connect') {
            $log->warn("Connect claim vs Control mode disagree -- dropping change for " . $client->id
                . " (claim=" . (__PACKAGE__->isSpotifyConnect($client) ? 1 : 0)
                . " mode=" . $ctlMode->() . ", D-D2)");
            return;
        }

        my ($kind, $newTrackId, $kindKnown) = _requestItem($request);    # 79-68
        $kind ||= 'track';
        my $prevTrackId = $request->getParam('_p3');
        # 84-17 (L1 repair): the 4th positional is the audio shim's own
        # classification of this title change, read by Soloist::Control from
        # the POST /boundary reply -- live (the old title was still being
        # streamed = a natural end), departed (the old client was already
        # closed by the skip's flush), none, timeout, unknown. Undef on the
        # librespot path and on every `nachziehen` re-emit. `live` takes the
        # hold (below); every other value keeps the immediate `playlist play`.
        my $via = $request->getParam('_p4');

        # Clear echo suppression — track change is authoritative
        $client->pluginData(connectPauseTs => 0);

        main::INFOLOG && $log->is_info && $log->info(
            "Track change: $prevTrackId -> $newTrackId via=" . ((defined $via && $via ne '') ? $via : 'none')
        );

        # 101-07 (GH #247, D-11): a change to another item while the session is paused (Previous in the app to
        # the previous title) marks the pause as changed; the next resume restarts the stream.
        # 101-08 RR2-WR-A1-1: or within CHANGED_UNPAUSE_CARRY_S of the LMS Play of the paused session
        if ($newTrackId && _pausedForChangeMark($client)) {
            my $at = $client->pluginData('connectPausedAt');
            my $pauseUri = ref $at ? ($at->{track} // '') : '';
            # 101-08 SM247-FIX: the change after the one that set the mark decides it (any change ends the wait)
            my $relink = ref $at ? delete $at->{relink} : undef;   # 101-08 relink next change
            my $marked = ($client->pluginData('connectChangedWhilePaused') // 0);
            # 101-08 RR1-WR-A1-1: the id, not the URI (a paused episode's eventTrackUri is spotify:episode:<id>,
            # librespot's change carries the bare id)
            _setChangedWhilePaused($client, 'change') if _itemId($pauseUri) ne $newTrackId;   # 101-07 change mark
            # 101-08 SM247-FIX: `another id` is not `another item` for a relinked title (the 101-09 pending seek, same
            # class): the mark this change set waits CHANGE_MARK_RELINK_WAIT_S for the next change; if that one names
            # the paused title, it was the paused title's loaded file and the mark is withdrawn. A seek in between, a
            # mark set before, another title next or the end of the wait keep it (the restart as before).
            if (ref $relink) {
                _withdrawChangedWhilePaused($client, $relink->{loaded}, $newTrackId)
                    if _itemId($pauseUri) eq $newTrackId   # 101-08 relink title
                    && Time::HiRes::time() - $relink->{at} <= CHANGE_MARK_RELINK_WAIT_S;   # 101-08 relink window
            }
            elsif (ref $at && !$marked && ($client->pluginData('connectChangedWhilePaused') // 0)) {   # 101-08 relink fresh
                $at->{relink} = { loaded => $newTrackId, at => Time::HiRes::time() };
            }
        }

        # 84-17 (L1 repair): decide the hold BEFORE anything touches the
        # playing song. Only a `live` change on the Soloist backend that
        # passes the H-i predicates (LMS's own advance will open the deferred
        # item) is held; a second change while a hold is open either replaces
        # it (live) or cancels it (anything else -- its `playlist play`
        # replaces the playlist, the deferred entry goes with it).
        my $wantHold = 0;
        {
            # 84-08: only a backend with the change hold (capabilities->
            # {holdOnChange}) and a running daemon.
            if (defined $via && $via eq 'live' && $newTrackId
                && _liveCaps($client)->{holdOnChange})
            {
                my $skip = _holdSkipReason($client);
                if (defined $skip) {
                    main::INFOLOG && $log->is_info && $log->info(
                        "Connect: hold skipped reason=$skip (" . $client->id . ")"
                    );
                }
                else {
                    $wantHold = 1;
                }
            }
            _holdCancel($client, 'change') if !$wantHold && $_hold{ $client->id };
        }

        my $song = $client->playingSong();
        if ($wantHold) {
            # The old title keeps playing: its clock must not be reset (that
            # would put it to 0:00 while its tail plays) and its play point
            # stays; only the stored progress is dropped -- nothing the
            # daemon reports during the hold applies to the new song.
            $client->pluginData(progress => 0);
        }
        elsif ($confirmsPullback) {
            # 88 review WR-05: the open this change confirms has not streamed yet
            # (TRACKWAIT) - nothing to reset.
        }
        elsif ($song) {
            # Reset progress bar for the new track: in stream mode,
            # songElapsedSeconds counts from the original stream start,
            # so startOffset must compensate to reset songTime to ~0.
            # The client push for this reset happens later, from
            # _fetchTrackMetadata's exit paths (Phase 58) -- pushing it here
            # would announce position=0 before the real position is known.
            my $elapsed = $client->songElapsedSeconds() || 0;
            $song->startOffset(0 - $elapsed);
            # 84-21 (D-26): this writer was silent -- the attribution of a
            # negative startOffset (L1) could not tell it from the seek
            # writer. NOT the seek writer's wording: the midtitle attribution
            # counts that line as a negative-offset SpotOn write and the
            # change reset is negative on every natural change.
            main::INFOLOG && $log->is_info && $log->info(
                "Stream mode change reset: startOffset=" . $song->startOffset()
                . " elapsed=" . sprintf('%.3f', $elapsed) . " (" . $client->id . ")"
                # 101.1-04 (D-15, GH #252): both title ids and the duration the reset leaves behind; the new
                # duration is only known after _fetchTrackMetadata ("Track metadata updated ... duration=").
                . " old=" . ($prevTrackId || 'none') . " new=" . ($newTrackId || 'none')
                . " old_dur=" . do { my $d = $song->can('duration') ? $song->duration : undef; $d ? 0 + sprintf('%.3f', $d) : 'none' }
                . " new_dur=pending"
            );
            $client->playPoint(undef);
            $client->pluginData(progress => 0);
        }

        # Ensure player is playing — stop→change from skip leaves squeezelite paused.
        # (isSpotifyConnect re-check kept although the H6 top guard makes it
        # near-redundant: pendingConnect-only entry must not force playback.)
        # GH #158: NEVER force-unpause while the Spotify session itself is
        # paused (connectSessionPaused, tracked from stop/resume events). A
        # skip while user-paused delivers a 'change' with Spotify STILL
        # paused — the old unconditional unpause here made LMS stream
        # against a paused (data-less) source, which on sync groups spirals
        # into a rebuffer/restart loop ("song starts over and over"). The
        # later user play arrives as 'resume' and unpauses normally.
        #
        # 84-26 F-24-2 (sibling of the resume branch): on a PAUSED player with the stream gone this
        # unpause reaches the same `_JumpOrResume` at a stale `resumeTime` and re-opens the OLD title,
        # right before the `playlist play` of the new title (below) replaces it. For the Soloist backend
        # WITH a new track id (the condition that gates that `playlist play`; without one no play follows
        # and the unpause stays) it is skipped; the librespot path stays byte-identical (its repeating
        # `connect-<ts>` stream needs the re-open).
        my $skipChangeUnpause = 0;
        if (!$client->isPlaying && $client->isPaused && $newTrackId) {
            # 84-08: the per-track entry backends (connectEntry pertrack).
            if ((_liveCaps($client)->{connectEntry} // '') eq 'pertrack'
                && _pausedStreamGone($client))
            {
                $skipChangeUnpause = 1;
                main::INFOLOG && $log->is_info && $log->info(
                    "Connect: change while LMS paused with the stream gone -- unpause skipped, the playlist play re-opens the new title ("
                    . $client->id . ")"
                );
            }
        }
        # 90.1 review WR-01 (#225 chain, third site): on a STOPPED player `pause 0` is LMS's `playlist jump
        # <playingSongIndex>` (Commands.pm), which re-opens the stale entry LMS stands on (after an LMS restart, an
        # adopted session, a wake refused inside the own-echo window); its getNextTrack names another title than the
        # daemon's and Control hands the session to browse. For the per-track backend the `playlist play` of the new
        # title below opens it by itself. librespot is untouched (connectEntry is not pertrack).
        # 92-06 (GH #230): the resume handler keeps the same rule for a stopped player on its own connect entry
        # (`$stoppedOnOwnEntry`: re-entry via `playlist play`, never `pause 0`).
        elsif (!$client->isPlaying && !$client->isPaused && $newTrackId && !$wantHold
            && (_liveCaps($client)->{connectEntry} // '') eq 'pertrack')
        {
            $skipChangeUnpause = 1;
            main::INFOLOG && $log->is_info && $log->info(
                "Connect: change while LMS stopped -- unpause skipped, the playlist play opens the new title ("
                . $client->id . ")"
            );
        }
        # 88 review WR-05: nor for the change that confirms a pull-back - the pending
        # open starts the stream itself ($confirmsPullback above).
        if (!$client->isPlaying && __PACKAGE__->isSpotifyConnect($client)
            && !$client->pluginData('connectSessionPaused') && !$skipChangeUnpause
            && !$confirmsPullback) {
            $client->pluginData(connectPauseTs => Time::HiRes::time());
            my $playReq = Slim::Control::Request->new($client->id, ['pause', 0]);
            $playReq->source(__PACKAGE__);
            $playReq->execute();
        }

        # D-04 backend dispatch (change handler): Soloist Connect dispatches
        # a new spoton://track:$newTrackId entry for EVERY track change.
        # D-05 makes the daemon's flush-disconnect itself the EOF, so the
        # forced-reconnect special-path below (librespot only, 82-05: the
        # Soloist-side flag it used to consume is retired) never applies to
        # Soloist. librespot 'change' handling stays byte-identical below
        # this block.
        {
            # 84-08: the per-track entry branch (connectEntry pertrack).
            if ((_liveCaps($client)->{connectEntry} // '') eq 'pertrack' && $newTrackId) {
                $client->pluginData(eventTrackUri => _itemUri($kind, $newTrackId));
                _fetchTrackMetadata($client, $newTrackId, $kind, $kindKnown);

                if ($wantHold) {
                    # 84-17: no `playlist play` -- the deferred item is the
                    # NEXT playlist entry and LMS advances by itself.
                    _holdOpen($client, $newTrackId, $kind);
                    $log->warn("[DIAG] [$diagTs] change: player=" . $client->id
                        . " prev=" . ($prevTrackId || 'none')
                        . " new=" . ($newTrackId || 'none')
                        . " via=live hold=1 backend=soloist"
                        . " elapsed=" . sprintf('%.3f', Time::HiRes::time() - $diagTs)
                    ) if $diagMode;
                    return;
                }

                # Every Soloist 'change' dispatches a new playlist entry —
                # flush-disconnect (D-05) delivers the EOF for the previous
                # track; this playlist play starts the next one.
                my $changePlayUrl = _itemUrl($kind, $newTrackId);
                $client->pluginData(connectSessionPaused => 0);
                _clearPausedSeekMark($client, 'change_dispatch');
                $client->pluginData(connectFollowUpPause => 0);   # 92-06 WR-02: one-shot mark goes with the pause mark
                $client->pluginData(connectStartTime => Time::HiRes::time());
                $client->pluginData(connectStreamDispatchTs => Time::HiRes::time());   # 84-02: _streamElapsedSeconds
                $client->pluginData(connectOwnPlayUri => $changePlayUrl);   # 84.2-05: one-shot dispatch marker (see _dispatchChangePlay)
                my $changePlayReq = Slim::Control::Request->new($client->id, [
                    'playlist', 'play', $changePlayUrl
                ]);
                $changePlayReq->source(__PACKAGE__);
                $changePlayReq->execute();

                $log->warn("[DIAG] [$diagTs] change: player=" . $client->id
                    . " prev=" . ($prevTrackId || 'none')
                    . " new=" . ($newTrackId || 'none')
                    . " url=$changePlayUrl backend=soloist"
                    . " elapsed=" . sprintf('%.3f', Time::HiRes::time() - $diagTs)
                ) if $diagMode;

                return;
            }
        }

        # Fetch metadata for the new track (D-13) — librespot path
        if ($newTrackId) {
            $client->pluginData(eventTrackUri => _itemUri($kind, $newTrackId));
            _fetchTrackMetadata($client, $newTrackId, $kind, $kindKnown);
        }

        # 82-05: the 260827-of9 forced-reconnect block that used to sit
        # here (keyed off a since-retired per-daemon flag) is deleted --
        # RESEARCH confirmed it unreachable in every configuration (a
        # Soloist-backend player already `return`s above, in the D-04
        # dispatch block; for a librespot player, the flag's lookup always
        # returned undef, since the librespot helper never was the Soloist
        # backend's daemon class).

        $log->warn("[DIAG] [$diagTs] change: player=" . $client->id
            . " prev=" . ($prevTrackId || 'none')
            . " new=" . ($newTrackId || 'none')
            . " streamRestart=0"
            . " elapsed=" . sprintf('%.3f', Time::HiRes::time() - $diagTs)
        ) if $diagMode;

        return;
    }

    # -----------------------------------------------------------------
    # Stop: forward pause to LMS player (source-marked to prevent echo)
    # -----------------------------------------------------------------
    if ($cmd eq 'stop') {
        # GH #151: SESSION-END path — the daemon marks the stop 'inactive'
        # when this device stopped being the active Connect target (device
        # deselected / transfer-away / disconnect). This is an authoritative
        # daemon-side state change, not a transitional stop, so it is
        # handled BEFORE the newTrack/grace suppressions below. Pause the
        # stream (mirrors the plain-stop behavior), then restore the saved
        # pre-Connect power state. The generic un-marked stop (app pause)
        # never restores power. 92-06 (D-09a): only a deliberate device switch arms
        # the power-off wait; `_p4 = lost` (failed recovery) skips it, absent marker =
        # today (old helper, Soloist).
        if (($request->getParam('_p2') || '') eq 'inactive') {
            # 88-10 (D-20, IN-05): a late `stop inactive` of an EARLIER session (counter in _p3)
            # must not end the current one. Compared before anything is touched - no hold/settle
            # cancel, no pause, no power restore, no claim release. Absent or non-digit counter
            # (Soloist, old helper) or no stored counter = a match: today's rule (D-06).
            my $stopCounter   = $request->getParam('_p3');
            my $storedCounter = $client->pluginData('connectSessionCounter');
            if (defined $stopCounter && $stopCounter =~ /^\d+$/
                && defined $storedCounter && $storedCounter =~ /^\d+$/
                && $stopCounter != $storedCounter)
            {
                main::INFOLOG && $log->is_info && $log->info(
                    "stale stop inactive (counter $stopCounter, current $storedCounter) ignored for " . $client->id
                );
                return;
            }
            # the session is over: its counter goes with it ('' - LMS ignores an undef write)
            $client->pluginData(connectSessionCounter => '');
            $client->pluginData(connectPausedStart => 0);    # 97.3-02
            _clearGuardStop($client, 'session_end');         # 101-04
            _clearChangedWhilePaused($client, 'session_end');   # 101-07
            # 101-04 (D-09): the end of a session on another entry ends a seek remembered for the old one
            {
                my $pend = $client->pluginData('connectPendingSeek');
                my $endSong = $client->playingSong();
                my $endUrl = $endSong ? ($endSong->track->url || $endSong->streamUrl || '') : '';
                _clearPendingSeek($client, 'session_change') if ref $pend eq 'HASH' && ($pend->{url} // '') ne $endUrl;
            }

            _holdCancel($client, 'session_end');    # 84-17 (H-c)
            _settleCancel($client, 'session_end');  # 84.3-01
            # 79-61 (FULL-2 WR-03): in a two-player transfer the NEW player's
            # claim can arrive first; bindConnectClaim then moved the claim
            # away (D-D2: no stop for the loser), and this player's own
            # session end failed the claim test and was never paused. Its
            # Control emits this stop BEFORE leaving connect mode, so a
            # connect-mode emitter is paused as well.
            # 88-06 (D-05, #159): "P2 stops" in BOTH arrival orders. When the session
            # was pulled back to P1, P1's `start` moved the claim to P1 BEFORE P2's own
            # `stop inactive` arrived: P2 then fails the claim test, and the librespot
            # role has no mode (state()->{mode} undef), so P2 kept playing a silent
            # connect-* stream. Third clause, librespot only (connectClaimGate role;
            # Soloist keeps today's two-part rule, D-06): the player plays its OWN live
            # connect stream, claim or not. A Browse playback of a translated entry is
            # never paused here (_playsOwnLiveConnectStream).
            my $endsOwnSession = __PACKAGE__->isSpotifyConnect($client)
                || (($ctlMode->() // '') eq 'connect')
                || ($evBe && $evBe->capabilities->{connectClaimGate} && _playsOwnLiveConnectStream($client));
            if ($client->isPlaying && $endsOwnSession) {
                main::INFOLOG && $log->is_info && $log->info(
                    "Connect session ended (device inactive) - pausing " . $client->id
                );
                $client->pluginData(connectPauseTs => Time::HiRes::time());
                my $pauseReq = Slim::Control::Request->new($client->id, ['pause', 1]);
                $pauseReq->source(__PACKAGE__);
                $pauseReq->execute();
            }

            # GH #158: session over — drop the remembered pause state
            # 96.4 (D-02): the paused-seek mark is NOT cleared here; _onLmsPlay's stale forward needs it after the
            # session ended (a later play, pause, stop, resume or start ends it)
            $client->pluginData(connectSessionPaused => 0);
            $client->pluginData(connectFollowUpPause => 0);   # 92-06 WR-02: one-shot mark goes with the pause mark

            # 92-06 (GH #151 T6, D-09a): only a deliberate device switch arms the power-off.
            # The helper marks the session end of a failed or given-up recovery as
            # `_p4 = lost` (92-05): a dropped connection leaves the player on. The marker
            # is compared exactly; absent or any other value = unmarked = today's rule (old
            # helper, Soloist, whose Control emits no marker). Read after the D-20 counter
            # check above, so a stale marked stop never gets here.
            my $lost = (($request->getParam('_p4') // '') eq 'lost') ? 1 : 0;
            _restorePowerAfterConnect($client, $lost ? 'lost' : undef);

            # GH #216: the claim must not outlive the session - a Spirc ready
            # hours later re-issued play on a switched-off player. Placed after
            # the pause (D-D1: the pause needs isSpotifyConnect) and after
            # _restorePowerAfterConnect, which has either armed the GH #151 wait
            # (source 'inactive' then skips discardPowerState via the exemption
            # in releaseConnectClaim) or cleared the saved state in every other
            # branch (discardPowerState then finds nothing). Soloist: Control's
            # _emit dispatches synchronously, Control's own 'inactive' release
            # right after it finds no claim and repeats only no-op hygiene.
            # Backend-neutral by design: no capability gate, no backend name.
            __PACKAGE__->releaseConnectClaim($client, 'inactive');

            $log->warn("[DIAG] [$diagTs] stop: player=" . $client->id
                . " sessionEnd=1"
                . " elapsed=" . sprintf('%.3f', Time::HiRes::time() - $diagTs)
            ) if $diagMode;

            return;
        }
        # 92-06 (GH #230 paused transfer): the helper reports a transfer that arrived paused and
        # stayed paused (`stop paused-start`, 92-05). LMS plays the entry (`playlist play`) and
        # sits at BUFFERING/playing 0:00, where it DISCARDS `pause 1` (StreamingController state
        # table, row Pause) - so the stop must be an LMS `stop`. Only on the player's OWN live
        # Connect stream: a buffering Browse title (the claim outlives a source switch) is never
        # stopped (T-92-41). connectPauseTs goes first, so the unmarked LMS echo of this stop
        # (_onPause, within 1 s) reaches no daemon (T-92-42): on the librespot role through its
        # connectClaimGate chain, on the per-track role (Soloist) through the connectPausedStart guard at
        # the top of _onPause (97.3-06 review CR-01; before it the echo became a daemon pause). The claim and the session counter
        # stay: the app's Play re-enters through the resume handler. With LMS strictly playing
        # the stop takes the normal pause path below (fix A).
        if (($request->getParam('_p2') || '') eq 'paused-start') {
            unless (__PACKAGE__->isSpotifyConnect($client)) {
                main::INFOLOG && $log->is_info && $log->info(
                    "GH #230: paused-start ignored - " . $client->id . " holds no Connect claim"
                );
                return;
            }
            # 97.3-02 (D-01 item 2): Soloist's Control sends the same verb; its own entry is per-track.
            my $ownEntry = _playsOwnLiveConnectStream($client) || _playsOwnPerTrackConnectEntry($client, $evBe);
            if (!$client->isPlaying(1)) {
                if (_neverStarted($client) && $ownEntry) {
                    main::INFOLOG && $log->is_info && $log->info(
                        "GH #230: transfer arrived paused and LMS never started - stopping instead of pausing: " . $client->id
                    );
                    $client->pluginData(connectPauseTs => Time::HiRes::time());
                    # 97.3-02: the resume re-enters (per-track entry). 97.3-06: written before the stop for reading order;
                    # LMS delivers the stop notification later from its queue either way (R1-IN-03, equivalent)
                    $client->pluginData(connectPausedStart => 1);
                    my $pausedStopReq = Slim::Control::Request->new($client->id, ['stop']);
                    $pausedStopReq->source(__PACKAGE__);
                    $pausedStopReq->execute();
                    _setGuardStop($client, 'paused_start');   # 101-04 guard set paused-start
                    $client->pluginData(connectSessionPaused => 1);
                    _notePausedAt($client);                    # 101-07 (D-11)
                }
                elsif ($ownEntry) {
                    # 92-08 (review WR-04): the player IS on its own live Connect stream but past INITIAL
                    # buffering - LMS rebuffers (the stream ran dry behind an app pause inside the helper's
                    # grace), is paused already, or stopped. The helper has declared the session paused, so it
                    # is remembered like the sibling branches do (GH #158, an LMS Next then resumes it). Only a
                    # stuck rebuffer needs the LMS stop (LMS discards `pause 1` while BUFFERING); connectPauseTs
                    # goes first so the unmarked echo of that stop reaches no daemon.
                    $client->pluginData(connectSessionPaused => 1);
                    _notePausedAt($client);                          # 101-07 (D-11)
                    $client->pluginData(connectPausedStart => 1);    # 97.3-02: the resume re-enters (per-track entry)
                    if (_stuckRebuffer($client)) {
                        main::INFOLOG && $log->is_info && $log->info(
                            "GH #230: paused-start while LMS rebuffers on its own Connect stream - stopping instead of pausing: " . $client->id
                        );
                        $client->pluginData(connectPauseTs => Time::HiRes::time());
                        my $rebufferStopReq = Slim::Control::Request->new($client->id, ['stop']);
                        $rebufferStopReq->source(__PACKAGE__);
                        $rebufferStopReq->execute();
                        _setGuardStop($client, 'stuck_rebuffer');   # 101-04 guard set rebuffer
                    }
                    else {
                        main::INFOLOG && $log->is_info && $log->info(
                            "GH #230: paused-start - LMS is already not playing its own Connect stream, session remembered as paused: " . $client->id
                        );
                    }
                }
                else {
                    main::INFOLOG && $log->is_info && $log->info(
                        "GH #230: paused-start ignored - " . $client->id . " is not on its own Connect stream"
                    );
                }
                return;
            }
        }

        # Grace period: ignore spurious stop events during Connect session setup.
        # This is librespot's grace: its old binary fired Stopped between
        # TrackChanged and Playing, which must not pause the LMS player.
        # D-33 FULL-2 CR-01: Soloist's Control classifies its own frames (stop
        # only on a real paused/stopped), so on that role (connectClaimGate 0) a
        # stop inside the window is a genuine app pause. No role known keeps the
        # grace.
        # GH #230 fix A: once LMS REALLY plays (strict isPlaying(1), not the
        # non-strict view that is already true right after playlist play) and
        # the claim is held, a stop inside the window is the user's app pause:
        # fall through to the normal pause path. Without this LMS played out its
        # buffer and ended at 0:00 while the app showed paused. While LMS still
        # buffers the grace stays as before - LMS discards a pause in BUFFERING
        # (StreamingController state table, row Pause).
        my $needsStartGrace = $evBe ? ($evBe->capabilities->{connectClaimGate} ? 1 : 0) : 1;
        my $inStartGrace = $needsStartGrace
            && (Time::HiRes::time() - ($client->pluginData('connectStartTime') || 0)) < CONNECT_START_GRACE;
        # 98-08 (D-09, GH #237): how far into the start grace the stop came; appended at the end of the three
        # ignored-stop lines below (grace_left_ms=0 outside the grace or on a role without the grace)
        my $sinceStartMs = int((Time::HiRes::time() - ($client->pluginData('connectStartTime') || 0)) * 1000);
        my $graceLeftMs  = $inStartGrace ? (CONNECT_START_GRACE * 1000 - $sinceStartMs) : 0;
        $graceLeftMs = 0 if $graceLeftMs < 0;
        my $graceFields  = " since_start_ms=$sinceStartMs grace_left_ms=$graceLeftMs";
        if ($inStartGrace && $client->isPlaying(1) && __PACKAGE__->isSpotifyConnect($client)) {
            main::INFOLOG && $log->is_info && $log->info(
                "GH #230: stop inside the start grace while LMS really plays - honouring the app pause: " . $client->id
            );
        }
        elsif ($inStartGrace)
        {
            main::INFOLOG && $log->is_info && $log->info(
                "Ignoring spurious stop during Connect session setup grace period" . $graceFields
            );

            # 88-10 (D-19, #219 residual IN-03): only the echo forwarding is spurious here. The app
            # pause itself is real, so remember it like the post-grace branch below does (GH #158):
            # a later Next in LMS then follows the paused session (/control/next, /control/play).
            if (__PACKAGE__->isSpotifyConnect($client)) {
                $client->pluginData(connectSessionPaused => 1);
                _notePausedAt($client);    # 101-07 (D-11)
                # 92-06 (GH #230 R3 WR-02): LMS discarded nothing here, it was only not asked - the
                # pause is followed up ONCE when the session's stream reaches PLAYING (_onNewSong).
                $client->pluginData(connectFollowUpPause => 1);
            }

            $log->warn("[DIAG] [$diagTs] stop: player=" . $client->id
                . " isPlaying=" . ($client->isPlaying ? 1 : 0)
                . " gracePeriod=1"
                . " elapsed=" . sprintf('%.3f', Time::HiRes::time() - $diagTs)
                . $graceFields
            ) if $diagMode;

            return;
        }

        # GH #158: a genuine (post-grace) stop means the Spotify session is
        # paused — remember it so the 'change' handler does not force-unpause
        # a skip-while-paused sequence. Cleared on start/resume/unpause.
        if (__PACKAGE__->isSpotifyConnect($client)) {
            $client->pluginData(connectSessionPaused => 1);
            _notePausedAt($client);    # 101-07 (D-11): position and item at the pause
        }

        if ($client->isPlaying && __PACKAGE__->isSpotifyConnect($client)) {
            main::INFOLOG && $log->is_info && $log->info(
                "Spotify told us to pause: " . $client->id
            );

            # 84.3-01: the context-end snapshot is taken BEFORE the pause (KF-3).
            my $snap = _ctxEndSnapshot($client);

            $client->pluginData(connectPauseTs => Time::HiRes::time());
            $client->pluginData(connectFollowUpPause => 0);   # 92-06 WR-02: this pause is the follow-up
            if (_neverStarted($client) && _playsOwnLiveConnectStream($client)) {
                # 92-06 (GH #230): LMS never started the own stream (INITIAL buffering): it would
                # discard `pause 1` and play the buffer out at 0:00 - stop it (connectPauseTs is
                # already stamped above: the echo is suppressed). Same condition as paused-start.
                main::INFOLOG && $log->is_info && $log->info(
                    "GH #230: app paused and LMS never started - stopping instead of pausing: " . $client->id
                );
                my $neverStopReq = Slim::Control::Request->new($client->id, ['stop']);
                $neverStopReq->source(__PACKAGE__);
                $neverStopReq->execute();
                _setGuardStop($client, 'never_started');   # 101-04 guard set never-started
            }
            else {
                my $pauseReq = Slim::Control::Request->new($client->id, ['pause', 1]);
                $pauseReq->source(__PACKAGE__);
                $pauseReq->execute();

                # 84.3-01 (D-01): did LMS honour the pause? If it discarded it while
                # rebuffering at a context end, settle with one source-marked stop.
                _settleCheck($client, $snap);
            }
        }

        $log->warn("[DIAG] [$diagTs] stop: player=" . $client->id
            . " isPlaying=" . ($client->isPlaying ? 1 : 0)
            . " gracePeriod=0"
            . " elapsed=" . sprintf('%.3f', Time::HiRes::time() - $diagTs)
            . $graceFields
        ) if $diagMode;

        return;
    }

    # -----------------------------------------------------------------
    # Ready: Spirc reconnected internally (after session expiry or source switch).
    # Binary sends this after successfully completing a Spirc::new() reconnect.
    # Re-issue playlist play so LMS resumes streaming without user intervention.
    # T-05.3-06: guard checks the player's own %_claim entry before acting.
    # Guards in order: claim, M11 (paused), GH #216 (powered off). The
    # "re-issuing" line is logged only when play is really re-issued; a ready
    # for a player without the claim logs one "ignored" line instead.
    # T-05.3-07: source(__PACKAGE__) prevents the resulting playlist events from
    # echoing back to the binary (T-05-13 loop prevention).
    # -----------------------------------------------------------------
    if ($cmd eq 'ready') {
        _settleCancel($client, 'ready');    # 84.3-01

        # Only re-issue if this player was previously the active Connect player.
        # If not (e.g. another player took over), ignore.
        if ($_claim{ $client->id }) {
            # M11: do not force-start playback if the user paused — a Spirc
            # reconnect must not override the paused state.
            if ($client->isPaused()) {
                main::INFOLOG && $log->is_info && $log->info(
                    "Spirc ready but player is paused - not forcing playback (M11)"
                );
                return;
            }
            # GH #216: a switched-off player is never switched on by a Spirc reconnect
            if (!$client->power) {
                main::INFOLOG && $log->is_info && $log->info(
                    "Spirc ready but player is off - not forcing playback, releasing the claim (GH #216)"
                );
                # The claim outlived its session (no `stop inactive` reached the handler:
                # playback ended before the device was deselected, or the Spirc task was
                # torn down first). It has no purpose left - a real continuation arrives
                # as `start` and binds it again - and kept, the next ready on the
                # switched-on, idle player would re-issue play. Source is NOT 'inactive':
                # no `stop inactive` handler took the saved power state over, and the
                # player is already off, so a saved pre-Connect state and a pending GH #151
                # power-off wait are stale and go (discardPowerState powers nothing off).
                __PACKAGE__->releaseConnectClaim($client, 'ready-power-off');
                return;
            }
            main::INFOLOG && $log->is_info && $log->info(
                "Spirc reconnected (ready event) for " . $client->id . " - re-issuing Connect play"
            );
            $client->pluginData(connectStartTime => Time::HiRes::time());

            # D-04 backend dispatch: Soloist Connect uses spoton://track:ID
            # entries; librespot keeps the repeating-stream URL.
            my $readyPlayUrl;
            {
                # 84-08: capabilities->{readyReplaysLastTrack} -- the backend
                # re-enters with the last announced track as its own entry.
                if (_liveCaps($client)->{readyReplaysLastTrack}) {
                    # Derive trackId from eventTrackUri (last announced track)
                    my $readyTrackUri = $client->pluginData('eventTrackUri') || '';
                    if (my ($readyKind, $readyId) = _connectItem($readyTrackUri)) {
                        $readyPlayUrl = _itemUrl($readyKind, $readyId);
                        # 84.2-05 (producer P5): practically unreachable today, stamped anyway --
                        # a reach while the daemon is paused must not drop the session.
                        $client->pluginData(connectOwnPlayUri => $readyPlayUrl);
                    }
                }
                unless ($readyPlayUrl) {
                    # librespot path (or Soloist fallback if no trackId available):
                    # repeating-stream with unique timestamp URL
                    my $ts = int(Time::HiRes::time() * 1000);
                    $readyPlayUrl = sprintf("spoton://connect-%u", $ts);
                }
            }
            _rememberConnectPlayUrl($client, $readyPlayUrl);    # 88-06: the player's own last Connect entry
            my $playReq = Slim::Control::Request->new($client->id, [
                'playlist', 'play', $readyPlayUrl
            ]);
            $playReq->source(__PACKAGE__);
            $playReq->execute();
        }
        else {
            main::INFOLOG && $log->is_info && $log->info(
                "Spirc reconnected (ready event) for " . $client->id
                . " - ignored, not the active Connect player (claim=" . (join(',', sort { $a cmp $b } keys %_claim) || 'none') . ")"
            );
        }
        return;
    }

    main::INFOLOG && $log->is_info && $log->info("Unhandled spottyconnect command: $cmd");
}

# _prevPowerGet($client) -> 0 | 1 | undef
# 79-69: the saved pre-Connect power state. The cleared sentinel
# (PREV_POWER_NONE) and anything else read as undef ("nothing saved").
sub _prevPowerGet {
    my ($client) = @_;
    my $v = $client->pluginData('connectPrevPower');
    return (defined $v && ($v eq '0' || $v eq '1')) ? ($v + 0) : undef;
}

# _prevPowerSet($client, $on) -- saves 1 or 0 (always a defined value).
sub _prevPowerSet {
    my ($client, $on) = @_;
    $client->pluginData(connectPrevPower => ($on ? 1 : 0));
    return;
}

# _prevPowerClear($client) -- the clear: a DEFINED sentinel, because LMS
# ignores an undef write (Client.pm:1253, see PREV_POWER_NONE).
sub _prevPowerClear {
    my ($client) = @_;
    $client->pluginData(connectPrevPower => PREV_POWER_NONE);
    return;
}

# _playsForeign($client, $roleMode) -> 1 when the player plays something that
# is not the Connect session (a url that is neither a spoton://connect- stream
# nor the role's own connect mode). Phase 78-04: a Soloist Connect session is
# recognised by the role's mode (83.1-07), not by the url.
sub _playsForeign {
    my ($client, $roleMode) = @_;
    my $song = $client->playingSong();
    my $url  = $song ? ($song->track->url || $song->streamUrl || '') : '';
    return ($client->isPlaying && $url !~ m{spoton://connect-} && ($roleMode // '') ne 'connect') ? 1 : 0;
}

sub _roleMode {
    my ($client) = @_;
    require Plugins::SpotOn::Unified::DaemonManager;
    my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
    return $be ? $be->state->{mode} : undef;
}

# _restorePowerAfterConnect($client, $cause)
# 92-06 (GH #151 T6, D-09a): $cause is 'lost' when the helper marked the session end as a lost
# connection (`stop inactive <n> lost`): the saved state is cleared and NO wait is armed - a
# dropped connection never switches the player off (side effect: after a drop the player stays
# on until it is switched off by hand). Any other value, or none, is the deliberate end.
# GH #151 (D-36): at Connect session end, power the player OFF again if it was
# off before the session - as a per-player opt-in (pref connectPowerOff,
# default off) and CONNECT_POWER_OFF_DELAY_S seconds later (_powerOffDue),
# not at once. Only powers OFF (never on): a player that was already on
# before the session simply stays on. Guards:
#   - no-op unless a power state was saved for this session
#   - a state that is not going to be used is cleared at once, so a stale
#     value can never leak into a later session (first-save-wins contract);
#     while a wait is pending the state is KEPT (the session may resume)
#   - no wait is armed while the player plays something that is not the
#     Connect stream (user started local playback during/after the session)
# Sync groups: _connectEvent normalizes to the master client (the daemon
# lives on the master), so save/restore applies to the player that received
# the event and the master's setting counts.
sub _restorePowerAfterConnect {
    my ($client, $cause) = @_;

    my $prev = _prevPowerGet($client);
    return unless defined $prev;

    if ($prev) {
        _prevPowerClear($client);
        # INFO, not DEBUG (maintainer promise in GH #151, 2026-11-14)
        main::INFOLOG && $log->is_info && $log->info(
            "Session end: player " . $client->id . " was on before Connect - leaving on (GH #151)"
        );
        return;
    }

    if (defined $cause && $cause eq 'lost') {
        _prevPowerClear($client);
        main::INFOLOG && $log->is_info && $log->info(
            "Session end: connection to Spotify lost - leaving " . $client->id . " on, no power-off (GH #151 T6)"
        );
        return;
    }

    unless ($prefs->client($client)->get('connectPowerOff')) {
        _prevPowerClear($client);
        main::INFOLOG && $log->is_info && $log->info(
            "Session end: power-off after Connect is off for " . $client->id . " - leaving on (GH #151)"
        );
        return;
    }

    if (_playsForeign($client, _roleMode($client))) {
        _prevPowerClear($client);
        main::INFOLOG && $log->is_info && $log->info(
            "Session end: " . $client->id . " is playing something else - skipping power-off (GH #151)"
        );
        return;
    }

    _powerOffCancel($client);
    $_powerOffArmed{ $client->id } = 1;
    Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + CONNECT_POWER_OFF_DELAY_S, \&_powerOffDue);
    main::INFOLOG && $log->is_info && $log->info(
        "Session end: power-off in " . CONNECT_POWER_OFF_DELAY_S . " s for " . $client->id
        . " unless Connect resumes (GH #151)"
    );
}

# _powerOffDue($client) -- the timer callback of the wait: switch the player
# off now, unless anything changed since the session end (setting, saved
# state, Connect active again, other content playing, already off).
sub _powerOffDue {
    my ($client) = @_;

    delete $_powerOffArmed{ $client->id };

    my $prev = _prevPowerGet($client);
    return unless defined $prev;

    unless ($prev == 0 && $prefs->client($client)->get('connectPowerOff')) {
        _prevPowerClear($client);
        main::INFOLOG && $log->is_info && $log->info(
            "power-off cancelled - setting or saved state changed (" . $client->id . ") (GH #151)"
        );
        return;
    }

    my $mode = _roleMode($client);
    if (($mode // '') eq 'connect') {
        # a Connect session is active again: its own session end re-arms the wait
        main::INFOLOG && $log->is_info && $log->info(
            "power-off cancelled - Connect is active again (" . $client->id . ") (GH #151)"
        );
        return;
    }
    if (_playsForeign($client, $mode)) {
        _prevPowerClear($client);
        main::INFOLOG && $log->is_info && $log->info(
            "power-off cancelled - " . $client->id . " is playing something else (GH #151)"
        );
        return;
    }

    _prevPowerClear($client);

    unless ($client->power) {
        main::INFOLOG && $log->is_info && $log->info(
            "power-off skipped - " . $client->id . " is already off (GH #151)"
        );
        return;
    }

    main::INFOLOG && $log->is_info && $log->info(
        "Session end: restoring pre-Connect power state (off) for " . $client->id . " after the wait (GH #151)"
    );

    my $powerReq = Slim::Control::Request->new($client->id, ['power', 0]);
    $powerReq->source(__PACKAGE__);
    $powerReq->execute();
}

# _onPower($request) -- 79-70 BR4-02 (GH #151, D-36): a `power` notification while the power-off wait is armed.
# Someone other than SpotOn switched the player ON inside the 30 s (a press on the player, the LMS web UI, a
# controller): the player is in use, so the wait is cancelled and the saved state discarded WITHOUT a power-off.
# - SpotOn's own power 0 (source-marked, dispatched by _powerOffDue after the wait is already disarmed) is skipped
#   by the source check, like _onPause / _onLmsStop.
# - Only an armed wait is touched: during a live session the saved state must wait for the session end, and the
#   start's own `playlist play` powering the player on is not a cancel.
# - Only an ON player counts (a power-off notification inside the wait changes nothing; _powerOffDue skips an
#   already-off player).
sub _onPower {
    my ($request) = @_;

    return if $request->source && $request->source eq __PACKAGE__;

    my $client = $request->client() or return;
    $client = $client->master;

    return unless $_powerOffArmed{ $client->id };
    return unless $client->power;

    _powerOffCancel($client, 'player powered on by someone else');
    _prevPowerClear($client);
}

# _powerOffCancel($client, $reason) -- drops a pending wait (no-op without
# one); logs the reason when a wait was really pending. The saved state is
# NOT touched here (callers decide: resume keeps it, other playback clears it).
sub _powerOffCancel {
    my ($client, $reason) = @_;
    my $was = delete $_powerOffArmed{ $client->id };
    Slim::Utils::Timers::killTimers($client, \&_powerOffDue);
    if ($was && defined $reason) {
        main::INFOLOG && $log->is_info && $log->info(
            "power-off cancelled - $reason (" . $client->id . ") (GH #151)"
        );
    }
    return;
}

# _fetchTrackMetadata($client, $trackId, $kind, $known)
# Fetches track metadata over spclient and updates NowPlaying display.
# Uses API::SpClient->getTrack() (D-08, 85-07 D-11): spclient is the only
# metadata source -- there is no Web API fallback, a network error is
# retried inside getTrack, and a failure here just resets the NowPlaying
# progress (this is NOT a sender of noteMetadataMissing; only the
# ProtocolHandler refetch classifies a real 404).
#
# 79-68 (GH #167, D-35): $kind is track (default) or episode. An episode
# goes straight to getEpisode (the existing facade; 79-71 moves it onto
# Pathfinder). $known says whether the kind came from the wire: librespot
# always sends a bare id ($known 0, kind track), and a bare id whose
# getTrack yields no data is asked ONCE as an episode (eventTrackUri is
# flipped to the episode URI first, so the stale guard keeps the answer).
# Callers that pass no $known keep today's behaviour (no fallback).
sub _fetchTrackMetadata {
    my ($client, $trackId, $kind, $known) = @_;

    return unless $trackId;
    $kind ||= 'track';
    # A per-track backend (Soloist) tags an episode on the wire itself, so its bare id IS a track: no fallback there.
    $known = 1 if (_liveCaps($client)->{connectEntry} // '') eq 'pertrack';

    require Plugins::SpotOn::API::SpClient;

    my $accountId = $prefs->client($client)->get('activeAccount')
                 || $prefs->get('activeAccount')
                 || '';
    $log->warn("[DIAG] metadata_fetch: mac=" . $client->id . " track=$trackId account=$accountId") if $prefs->get('diagnosticMode');

    my $onInfo = sub {
        my ($trackInfo) = @_;

        # Stale-API protection (T-05-14 / Pitfall 5): the binary's event track_id
        # has priority over the API response. If event says different track, trust event.
        my $eventUri = $client->pluginData('eventTrackUri') || '';
        if ($trackInfo && $trackInfo->{uri} && $eventUri
            && $eventUri ne $trackInfo->{uri})
        {
            main::INFOLOG && $log->is_info && $log->info(
                "Stale API response: event=$eventUri, API=" . $trackInfo->{uri} . " - using event (T-05-14)"
            );
            $log->warn("[DIAG] metadata_stale: mac=" . $client->id . " event_uri=$eventUri api_uri=" . ($trackInfo->{uri} || 'none')) if $prefs->get('diagnosticMode');
            # Push the change handler's progress reset now -- the API response
            # is discarded, but clients still need to see the reset (Phase 58).
            Slim::Control::Request::notifyFromArray($client, ['newmetadata']);
            _finishNewTrack($client);   # H7
            return;
        }

        # H7: EVERY exit path of this callback must clear newTrack — a leaked
        # flag swallows all subsequent stop events.
        unless ($trackInfo && $trackInfo->{name}) {
            # Push the change handler's progress reset now -- metadata fetch
            # failed (429 backoff / parse error / no data), so this is the
            # only remaining chance to notify clients (Phase 58, preserves #126).
            Slim::Control::Request::notifyFromArray($client, ['newmetadata']);
            _finishNewTrack($client);
            return;
        }

        my $song = $client->playingSong();
        unless ($song) {
            _finishNewTrack($client);
            return;
        }

        # browse-stale-metadata-elapsed: this callback resolves after an
        # async Spotify API round-trip -- by then playback may already have
        # moved on from Connect entirely (most commonly a Browse `playlist
        # play` racing a session-restore fetch right after an LMS restart).
        # The stale-API-protection check above only catches a wrong TRACK
        # within Connect (event vs API mismatch); it does not catch playback
        # having left Connect mode altogether. Same guard idiom as
        # _restorePowerAfterConnect (GH #151): only a spoton://connect-*
        # song is a valid target for Connect metadata. Without this, a late
        # callback overwrites the CURRENT (Browse) song's title/duration
        # with the stale Connect track's data.
        my $songUrl = ($song->track && $song->track->url) || $song->streamUrl || '';
        unless ($songUrl =~ m{spoton://connect-}) {
            main::INFOLOG && $log->is_info && $log->info(
                "_fetchTrackMetadata: playingSong is no longer a Connect stream ($songUrl)"
                . " -- discarding stale metadata for track=$trackId"
            );
            # Let clients re-query the (correct) current metadata instead.
            Slim::Control::Request::notifyFromArray($client, ['newmetadata']);
            _finishNewTrack($client);
            return;
        }

        my $title    = $trackInfo->{name};
        my ($artist, $album, $cover, $year);
        my $duration = ($trackInfo->{duration_ms} || 0) / 1000;
        if (($trackInfo->{uri} // '') =~ /^spotify:episode:/) {
            # 79-68: an episode or chapter -- the show is both the artist and the album line; the episode's own
            # image wins over the show's
            my $show = ref($trackInfo->{show}) eq 'HASH' ? $trackInfo->{show} : {};
            $artist = $album = $show->{name} || '';
            $cover  = _largestImage($trackInfo->{images}) || _largestImage($show->{images}) || IMG_TRACK;
            $year   = Plugins::SpotOn::Plugin::_releaseYear($trackInfo->{release_date});
        }
        else {
            $artist = join(', ', map { $_->{name} } @{ $trackInfo->{artists} || [] });
            $album  = ($trackInfo->{album} || {})->{name} || '';
            $cover  = _largestImage(($trackInfo->{album} || {})->{images}) || IMG_TRACK;
            $year   = Plugins::SpotOn::Plugin::_releaseYear(($trackInfo->{album} || {})->{release_date});
        }

        # Instant display update — set on both logical and stream URL so renderers
        # that key their display off the stream URL (e.g. UPnPBridge) also get the title
        my $logicalUrl = ($song->track && $song->track->url)
            ? $song->track->url
            : $song->streamUrl;
        my $streamUrl = $song->streamUrl;
        my $displayTitle = "$artist - $title";

        Slim::Music::Info::setCurrentTitle(
            $logicalUrl,
            $displayTitle,
            $client
        );
        if ($streamUrl && $streamUrl ne $logicalUrl) {
            Slim::Music::Info::setCurrentTitle(
                $streamUrl,
                $displayTitle,
            );
        }

        # Full metadata for Now Playing display
        require Plugins::SpotOn::Plugin;
        my $type_str = Plugins::SpotOn::Plugin->_typeShortForClient($client);   # 79-67: the mode is in the track info item
        my $bitrate  = Plugins::SpotOn::Plugin->_bitrateLabelForClient($client);
        $song->pluginData(info => {
            title        => $title,
            artist       => $artist,
            album        => $album,
            duration     => $duration,
            cover        => $cover,
            icon         => $cover,
            year         => $year,
            url          => $logicalUrl,
            bitrate      => $bitrate,
            originalType => $type_str,
            type         => $type_str,
        });

        # D-01/D-02: Persist Connect metadata to cache for history replay
        # Cache key uses connect-timestamp URL; spotifyUri enables future Browse translation.
        my $cacheUrl = $song->track->url || $song->streamUrl;
        if ($cacheUrl) {
            my %trackIds = Plugins::SpotOn::Plugin::_extractTrackIds($trackInfo);
            require Plugins::SpotOn::API::SpClient;   # 79-43 (D-33 FULL-3 CR-01): the format marker of spoton_meta records
            $cache->set(
                'spoton_meta_' . md5_hex($cacheUrl),
                {
                    _spoton_fmt => Plugins::SpotOn::API::SpClient::TRACK_META_FORMAT(),
                    title      => $title,
                    artist     => $artist,
                    album      => $album,
                    duration   => $duration,
                    cover      => $cover,
                    icon       => $cover,
                    year       => $year,
                    bitrate    => $bitrate . 'k',
                    type       => $type_str,
                    spotifyUri => $trackInfo->{uri},
                    %trackIds,
                },
                604800,
            );
        }

        # Update song duration for progress bar
        if ($duration) {
            $song->duration($duration);
            $client->streamingProgressBar({
                url      => $song->streamUrl,
                duration => $duration,
            });
        }

        # Update playlist timestamp so polling clients (WiiM, web UI) detect the change
        # (96 RV-RR1-WR-02: through DaemonManager, which also carries a lazy resume record along; a test world without it keeps the plain write)
        if (Plugins::SpotOn::Unified::DaemonManager->can('bumpPlaylistUpdateTime')) {
            Plugins::SpotOn::Unified::DaemonManager->bumpPlaylistUpdateTime($client);
        }
        elsif ($client->can('currentPlaylistUpdateTime')) {
            $client->currentPlaylistUpdateTime(Time::HiRes::time());
        }

        # Fire newmetadata notification so LMS refreshes Now Playing
        Slim::Control::Request::notifyFromArray($client, ['newmetadata']);

        # Clear newTrack flag — initial metadata fetch complete (H7: also
        # kills the fallback timer)
        _finishNewTrack($client);

        main::INFOLOG && $log->is_info && $log->info(
            "Track metadata updated: $title - $artist"
            . " track=$trackId duration=" . ($duration ? $duration : 'none')    # 101.1-04 (D-15, GH #252)
        );
        $log->warn("[DIAG] metadata_success: mac=" . $client->id . " track=$trackId title=$title duration=$duration") if $prefs->get('diagnosticMode');
    };

    if ($kind eq 'episode') {
        Plugins::SpotOn::API::SpClient->getEpisode($accountId, $trackId, $onInfo);
        return;
    }

    Plugins::SpotOn::API::SpClient->getTrack($accountId, $trackId, sub {
        my ($trackInfo, $err) = @_;

        # 79-68: a bare id from librespot (kind not known from the wire) that is no track: ask once as an episode.
        # 79-70 BR4-01: only on a DEFINITIVE not-found (spclient HTTP 404). A timeout / transport error (code 0), a
        # 5xx, a 429 (also rate_limited_local), no_token or an empty 200 prove nothing about the id: guessing
        # "episode" there would flip eventTrackUri for a real track and add a second request exactly while the
        # service is throttling.
        my $noSuchTrack = !($trackInfo && $trackInfo->{name})
            && ref($err) eq 'HASH' && defined $err->{code} && $err->{code} == 404;
        if (defined $known && !$known && $noSuchTrack) {
            $client->pluginData(eventTrackUri => _itemUri('episode', $trackId));
            Plugins::SpotOn::API::SpClient->getEpisode($accountId, $trackId, $onInfo);
            return;
        }

        $onInfo->($trackInfo);
    }, { refresh => 1 });   # 79-27 D-20: a Connect track start is fetched fresh (overwrites the cached entry)
}

sub _largestImage { Plugins::SpotOn::Plugin::_largestImage(@_) }

1;
