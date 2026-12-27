// SpotOn librespot-spoton/src/unified.rs
//
// Phase 29-01 implementation: --unified mode
//
// Provides:
//   run_unified(): single entry point combining Browse (GET /track/{id}) and
//   Connect (GET /stream, POST /control/*, Spirc) in one librespot process per player.
//
// Architecture decisions (from 29-RESEARCH.md):
//   D-01: Spirc only starts when --enable-connect is passed
//   D-02: Shared Session for Browse and Connect (audio-key cache reused)
//   D-03: Session connects immediately at daemon start
//   D-04: Dynamic port binding (:0 + stdout announcement)
//   D-05: ONE combined HTTP server on ONE port
//   D-09: Connect takes over Browse — browse_cancel.notify_waiters() -> EOF to LMS
//   D-10: Browse preempts Connect — Spirc pause, Browse loads its own Player
//   D-11: Stream-based EOF for transition notification
//   Pitfall 4: Announce "stream_port=N" (not "unified_port=N") — Perl regex matches this key
//
// PITFALL NOTES (from 29-RESEARCH.md — read before modifying):
//   Pitfall 1: Never let Browse Player and Connect Player call load() simultaneously.
//              ActiveMode mutex enforces sequential Player::load() calls.
//   Pitfall 2: After Browse preemption, drain Connect pcm_rx and close relay's conn_tx.
//              RelayGuard drop clears relay_active. browse_preempting AtomicBool signals relay.
//   Pitfall 3: Race between Spirc TrackChanged and Browse request.
//              Both sides check ActiveMode mutex before proceeding.
//   Pitfall 4: Use "stream_port=N" for stdout announcement (not "unified_port=N").
//   Pitfall 5: Rate-limiting is FORBIDDEN in BrowseHttpSink. Only UnifiedHttpStreamSink (Connect) is rate-limited.

use std::io::Write as IoWrite;
use std::sync::{Arc, atomic::{AtomicBool, AtomicU16, AtomicU32, AtomicU64, Ordering}};
use std::time::{Duration, Instant};

use bytes::Bytes;
use http_body_util::{BodyExt, Full, StreamBody, combinators::BoxBody};
use hyper::{Method, Response, StatusCode};
use hyper::body::Frame;
use hyper::server::conn::http1 as HyperHttp1;
use hyper_util::rt::TokioIo;
use hyper_util::server::graceful::GracefulShutdown;
use tokio::net::TcpListener;
use tokio::sync::{mpsc, watch};
use tokio_stream::wrappers::ReceiverStream;
use tokio_stream::StreamExt as TokioStreamExt;

use librespot_connect::{ConnectConfig, Spirc};
use librespot_core::authentication::Credentials;
use librespot_core::cache::Cache;
use librespot_core::config::SessionConfig;
use librespot_core::Session;
use librespot_playback::audio_backend::{Sink, SinkError, SinkResult};
use librespot_playback::config::{AudioFormat, Bitrate, PlayerConfig};
use librespot_playback::convert::Converter;
use librespot_playback::decoder::AudioPacket;
use librespot_playback::mixer::{Mixer, MixerConfig};
use librespot_playback::player::{Player, PlayerEvent};
use librespot_playback::{NUM_CHANNELS, SAMPLE_RATE};

use librespot_discovery::DeviceType;

use crate::connect::LMS;
use crate::browse::{serve_track_request, empty_response};

// -------------------------------------------------------------------------
// ActiveMode — shared Browse/Connect mode state
// -------------------------------------------------------------------------

/// Tracks which mode currently owns the audio output path.
///
/// Protected by Arc<tokio::sync::Mutex<ActiveMode>> so that the HTTP request
/// handlers and the Spirc event loop can coordinate transitions atomically.
///
/// Transitions (all hold the mutex lock before acting):
///   Idle -> Connect:        Spirc fires TrackChanged/Playing while in Idle
///   Connect -> Browse(id):  GET /track/{id} arrives while Connect is active (D-10)
///   Browse(id) -> Connect:  Spirc fires TrackChanged while Browse is active (D-09)
///   Browse(id) -> Idle:     Browse track completes (EndOfTrack/Stopped)
///   Connect -> Idle:        Spirc session ends (not typical; left for completeness)
///   Idle -> Browse(id):     GET /track/{id} arrives while Idle
#[derive(Debug, Clone, PartialEq)]
enum ActiveMode {
    Idle,
    Connect,
    Browse(String), // String = track_id currently streaming
}

fn advance_connect_track_generation(
    event: &PlayerEvent,
    current_track: &mut Option<String>,
    track_gen: &AtomicU64,
    skip_mark: &SkipMark,
) {
    // 101.1-03 (D-02): the pause flag of the sink's top-up. Set on every Paused, cleared when the
    // pause ends for good; never on Playing (it precedes the sink's start()), a Seeked or a
    // TrackChanged to the same id.
    match event {
        PlayerEvent::Paused { .. } => skip_mark.note_pause(),
        PlayerEvent::Stopped { .. } | PlayerEvent::SessionDisconnected { .. } => {
            skip_mark.clear_pause();
            // 101.1-07 (A1-WR-03): the lead the sink read at its stop() belongs to the old session.
            skip_mark.invalidate_lead();
        }
        _ => {}
    }
    if let Some(landing) = title_landing(event) {
        advance_on_title_landing(landing, current_track, track_gen, skip_mark);
    }
}

/// 101-08 A2-CR-02, RR1-WR-A2-2: an event that lands a title on the player: every
/// TrackChanged (a Next onto the same id included, which leaves the track generation alone)
/// and every Seeked (a Previous after 3 s is a seek to 0 on the same track).
#[derive(Debug, PartialEq, Eq)]
enum TitleLanding {
    Changed(String),
    Seeked,
}

fn title_landing(event: &PlayerEvent) -> Option<TitleLanding> {
    match event {
        PlayerEvent::TrackChanged { audio_item } => Some(TitleLanding::Changed(audio_item.track_id.to_id())),
        PlayerEvent::Seeked { .. } => Some(TitleLanding::Seeked),
        _ => None,
    }
}

/// The production core of `advance_connect_track_generation`: every landing ends the PCM
/// hold-back of a skip (A2-CR-02), a TrackChanged to a new id moves the track generation.
fn advance_on_title_landing(
    landing: TitleLanding,
    current_track: &mut Option<String>,
    track_gen: &AtomicU64,
    skip_mark: &SkipMark,
) {
    skip_mark.note_landing();
    if let TitleLanding::Changed(new_id) = landing {
        if current_track.as_deref() != Some(new_id.as_str()) {
            // 101.1-03 (D-02): another title, so the pause is over.
            skip_mark.clear_pause();
            let prev = current_track.replace(new_id.clone());
            let gen = track_gen.fetch_add(1, Ordering::AcqRel) + 1;
            log::info!(
                "[spoton/unified] Connect TrackChanged {:?} -> {} — track_gen={}",
                prev.as_deref().unwrap_or("none"),
                new_id,
                gen
            );
        }
    }
}

/// How long a Browse `/track/` or `/episode/` request waits for the Player's first real
/// signal (the first audio chunk, or the verdict of `serve_track_request`) before it gives
/// up. 89-09 (ACC-02): the status line is decided by that signal, never by a timer. Before,
/// the handler answered `200 OK` after a fixed 500 ms and a verdict that came later could
/// only end the body with 0 bytes, which LMS starts as a short track.
///
/// The value sits between three other clocks:
/// - above the fork's key timeout chain (`KEY_RESPONSE_TIMEOUT` 1.5 s, three attempts,
///   4.5 s), so a dead key channel still reaches the 404 arm as a verdict and counts
///   toward the reconnect;
/// - below the 15 s LMS waits for a status line when it opens the stream itself (proxy
///   mode, sync groups, transcoding: `Slim::Formats::RemoteStream::request` reads it with
///   a blocking `sysreadline`, server pref `remotestreamtimeout`, default 15). LMS is
///   blocked for that read, so the bound is also the longest such block;
/// - below the about 58 s after which the fork hands back a code-2 refusal (`request`
///   asks again at 3, 8, 18 ... 58 s). Phase 88 Pitfall 4: such a refusal must not reach
///   the 404 arm (it would count toward the reconnect); the request has given up long
///   before, and the give-up arm does not count.
/// squeezelite itself puts no limit on the wait for headers (10 s on the TCP connect only).
const BROWSE_FIRST_SIGNAL_BOUND: Duration = Duration::from_secs(10);

/// The first thing a Browse title request learns from its serve task.
#[derive(Debug, PartialEq)]
enum BrowseFirstSignal {
    /// The first audio chunk: the title plays.
    Audio(Bytes),
    /// `serve_track_request` ended before any audio (404 unavailable, 409 superseded, ...).
    Verdict(StatusCode),
    /// The serve task was dropped before any audio and without a verdict (aborted by the
    /// Connect takeover listener).
    Aborted,
    /// Neither audio nor a verdict within the bound.
    NoAnswer,
}

/// Waits for the first real signal of a Browse title request. Audio wins over a verdict
/// that is ready at the same time (a title that fits the channel whole still plays).
async fn browse_first_signal(
    pcm_rx: &mut mpsc::Receiver<Bytes>,
    status_rx: &mut tokio::sync::oneshot::Receiver<StatusCode>,
    bound: Duration,
) -> BrowseFirstSignal {
    let deadline = tokio::time::sleep(bound);
    tokio::pin!(deadline);
    let mut pcm_open = true;
    loop {
        tokio::select! {
            biased;
            chunk = pcm_rx.recv(), if pcm_open => match chunk {
                Some(chunk) => return BrowseFirstSignal::Audio(chunk),
                // Closed without a byte: the serve task is ending, its verdict follows.
                None => pcm_open = false,
            },
            status = &mut *status_rx => return match status {
                Ok(status) => BrowseFirstSignal::Verdict(status),
                Err(_) => BrowseFirstSignal::Aborted,
            },
            _ = &mut deadline => return BrowseFirstSignal::NoAnswer,
        }
    }
}

/// What a title is answered that ended without a single audio byte and without a 404 or a
/// 409: never a 2xx (an empty 200 is a stream LMS starts as a short track).
fn status_for_an_end_without_audio(status: StatusCode) -> StatusCode {
    if status.is_success() { StatusCode::BAD_GATEWAY } else { status }
}

/// The body of a Browse answer: the chunk that was the first signal, then the rest.
fn browse_audio_body(first: Option<Bytes>, rest: mpsc::Receiver<Bytes>) -> BoxBody<Bytes, hyper::Error> {
    let stream = TokioStreamExt::map(
        TokioStreamExt::chain(tokio_stream::iter(first), ReceiverStream::new(rest)),
        |chunk| Ok::<Frame<Bytes>, hyper::Error>(Frame::data(chunk)),
    );
    BodyExt::boxed(StreamBody::new(stream))
}

// -------------------------------------------------------------------------
// /control status mapping — GH #159
// -------------------------------------------------------------------------

/// Maps a /control/{cmd} dispatch outcome to an HTTP status.
///
/// GH #159: Spirc drops transport commands (play/pause/next/prev) while the
/// device is not the active Connect target ("SpircCommand::X will be ignored
/// while Not Active"), but the channel send itself still succeeds — so
/// `result_present` alone cannot detect the drop. The caller passes the
/// `spirc_active` flag (maintained from SessionConnected/SessionDisconnected
/// player events) as the authoritative activity signal.
///
/// 409 CONFLICT means: the command was (or would have been) dropped because
/// this device is not the active Connect target — a distinct status so the
/// Perl side (Connect.pm) can eject the stale LMS stream instead of buffering
/// forever. Two paths produce it for the four transport commands:
///   1. `spirc_active == false` — SessionDisconnected observed (device
///      deselected in the Spotify app, explicit Disconnect, Spirc shutdown).
///   2. `result_present == false` — the Spirc handle is gone (Browse
///      preemption / ZeroConf reconnect window / never activated) or the
///      command channel is closed (Spirc task ended). Both also mean "not an
///      active Connect target", so 409 is the correct signal here too.
///      (Body-parse failures cannot reach this arm — those exist only for
///      volume/seek, which keep their 422 mapping.)
fn control_status(recovering: bool, spirc_active: bool, result_present: bool, cmd: &str) -> StatusCode {
    match (recovering, spirc_active, result_present, cmd) {
        // GH #207 / D-08 (Fable decision 1 item 7): while the helper rebuilds a dropped
        // AP session the answer is 503 (+ Retry-After 2 from the caller), never 409, so
        // Backend/Librespot.pm does not eject the stream and the D-03 pull-back is not
        // triggered by the helper's own outage.
        (true, _, _, "pause" | "play" | "next" | "prev" | "volume" | "seek") => {
            StatusCode::SERVICE_UNAVAILABLE
        }
        (_, false, _, "pause" | "play" | "next" | "prev") => StatusCode::CONFLICT,
        (_, _, false, "pause" | "play" | "next" | "prev") => StatusCode::CONFLICT,
        (_, _, true, _) => StatusCode::NO_CONTENT,
        (_, _, false, "volume" | "seek") => {
            log::debug!("[spoton/unified] /control/{cmd}: body parse failed, returning 422");
            StatusCode::UNPROCESSABLE_ENTITY
        }
        _ => StatusCode::NOT_FOUND,
    }
}

/// 101-08 A2-WR-03: whether a /control command is held back (not dispatched to Spirc) while
/// a pull-back of this device is pending.
///
/// Since the #1885 merge the fork's `next_command` leaves local commands queued while the
/// transfer POST of `Spirc::transfer(None)` is pending, and the dealer's transfer request
/// activates the device meanwhile. A pause/play/next/prev sent in that window (device not
/// active yet, `spirc_active` false) was then run on the pulled-back session once the POST
/// resolved, although LMS had been told 409. Before the merge Spirc dropped them as "ignored
/// while Not Active". Holding them back restores that outcome: not dispatched, the same 409.
/// The window is a fresh play arm (`TransferState::play_arm_fresh`, TRANSFER_PLAY_WINDOW).
/// Volume is not a transport command and is dispatched as always.
///
/// 101-08 RR1-IN-A2-4: seek is not held either. Its answer was 204 (422 for a malformed body)
/// and it ran on the pulled-back session, so status and outcome matched; held, it got 204 for
/// a seek that never ran. A 409 instead would send Backend::Librespot down its eject path, a
/// change on the Perl side. The Perl side does not send a seek in this window in the normal
/// flow (the pending seek is applied after start/change, when Spirc is already active).
/// A pause held in the window is still followed by `play after takeover`: unchanged pre-fix
/// behaviour.
///
/// Not covered: the Shutdown of a Browse preemption in the same window is the fork's own
/// deferral (Connect activates first, then the preemption ends it); it must still run.
fn hold_for_pull_back(cmd: &str, spirc_active: bool, arm_fresh: bool) -> bool {
    !spirc_active && arm_fresh && matches!(cmd, "pause" | "play" | "next" | "prev")
}

// -------------------------------------------------------------------------
// /control/transfer status mapping and play-after-takeover - phase 88 D-03
// -------------------------------------------------------------------------

// 101-08 RR3-IN-A2-2, fork dependency (no code here): since the #1814 merge in the fork
// (pinned at 5dca9534) the Transfer arm of Spirc replies first and sends its first state PUT
// on the 200 ms `update_state` branch, after the reply. Until that PUT the cluster still
// names the source device, and a cluster push in that window ends the new session in
// upstream librespot. The fork survives it only through its stale-cluster guard
// (`judge_cluster_update` in connect/src/spirc.rs, StaleIgnored for up to 3 s). The pull-back
// below (`play after takeover` queued behind the transfer POST, #1885) and an app-initiated
// transfer both rely on that guard: a fork rebase that drops or narrows it must re-check
// both paths on the rig (no `device became inactive` within 3 s of the transfer).

/// Minimum spacing between two accepted /control/transfer dispatches
/// (T-88-12, proactive burst prevention).
const TRANSFER_MIN_INTERVAL: Duration = Duration::from_secs(3);

/// Maps a /control/transfer dispatch outcome to an HTTP status.
///
/// Deliberately takes NO activity flag: a transfer-back is requested precisely
/// while this device is not the active Connect target, so the 409-when-inactive
/// rule of `control_status` must never apply to it (D-03, Pitfall 5, GH #223).
///
/// - an AP-drop recovery runs (GH #207, `recovering`): 503
/// - no Spirc handle (Browse preemption / reconnect window): 503
/// - last accepted dispatch younger than TRANSFER_MIN_INTERVAL: 503
///   (T-88-12, the caller adds `Retry-After: 2`)
/// - otherwise 204
fn transfer_status(recovering: bool, spirc_present: bool, since_last_dispatch: Option<Duration>) -> StatusCode {
    // GH #207: the old Spirc is being woken and the new one is not up yet.
    if recovering || !spirc_present {
        return StatusCode::SERVICE_UNAVAILABLE;
    }
    match since_last_dispatch {
        Some(d) if d < TRANSFER_MIN_INTERVAL => StatusCode::SERVICE_UNAVAILABLE,
        _ => StatusCode::NO_CONTENT,
    }
}

/// Window in which a takeover still counts as the one a /control/transfer
/// asked for. Derivation: 88-06's TRANSFER_WAIT_S (8 s) plus the 5.33 s
/// connect_transfer latency accepted in phase 84, rounded up. A takeover
/// later than that was not requested by any waiting LMS gesture and must not
/// play by itself (D-09).
const TRANSFER_PLAY_WINDOW: Duration = Duration::from_secs(15);

/// One-shot play-after-takeover decision (D-03, GH #223).
///
/// Spotify's takeover loads PAUSED when the restored remote state was paused
/// (`handle_transfer` loads with `is_playing = !is_paused`), and LMS's start
/// handler then streams a silent /stream. When the takeover is the one this
/// helper itself requested (`armed_at` = instant of the accepted
/// /control/transfer) and it arrives inside TRANSFER_PLAY_WINDOW, the helper
/// sends `play()` once. No arm (app selection, 88-04's recovery takeover) or
/// an expired arm never plays (D-09, T-88-30).
fn play_after_takeover(armed_at: Option<Instant>, now: Instant) -> bool {
    match armed_at {
        Some(t) => now.saturating_duration_since(t) <= TRANSFER_PLAY_WINDOW,
        None => false,
    }
}

/// Shared transfer bookkeeping: the last accepted dispatch (rate limit) and
/// the one-shot play arm consumed by the first SessionConnected.
#[derive(Default)]
struct TransferState {
    last_dispatch: std::sync::Mutex<Option<Instant>>,
    play_armed: std::sync::Mutex<Option<Instant>>,
    /// Phase 95 D-95-03 (CONN-03, GH #236): the time-limited mark a dispatched
    /// `/control/next` / `/control/prev` leaves for the `/stream` relay (never consumed).
    skip_mark: Arc<SkipMark>,
    /// 101-05 D-10 (GH #247): the device is known deselected (the honest `stop inactive` was
    /// forwarded) and no activation cleared it since (101-08 A2-WR-01: a pull-back arm does not
    /// clear it; a fresh arm only lets the GET wait). Lives next to the play arm because both
    /// the dispatchers and `dispatch_transfer` reach it through this shared state.
    device_deselected: AtomicBool,
}

impl TransferState {
    /// Takes (and thereby consumes) the play arm.
    fn take_play_arm(&self) -> Option<Instant> {
        self.play_armed.lock().unwrap_or_else(|e| e.into_inner()).take()
    }

    /// 101-05 D-10: whether a pull-back play is armed, read without taking it. 101-08 A2-WR-01: an arm
    /// counts only inside TRANSFER_PLAY_WINDOW (`play_after_takeover`), the window in which it would
    /// still play; an arm left by a pull-back Spotify never handed over is stale and waives nothing.
    fn play_arm_fresh(&self, now: Instant) -> bool {
        play_after_takeover(*self.play_armed.lock().unwrap_or_else(|e| e.into_inner()), now)
    }

    /// D-03 / 101-05 D-10: arms the one-shot play of an accepted pull-back at `now` and applies
    /// the arm to the deselected flag (`dispatch_transfer`'s bookkeeping after the send).
    fn arm_play_at(&self, now: Instant) {
        *self.play_armed.lock().unwrap_or_else(|e| e.into_inner()) = Some(now);
        // 101-08 A2-WR-01: the arm leaves the flag alone (deselected_after keeps it). While the arm
        // is fresh a GET waits for the takeover; once it expired without one, D-10 refuses again.
        self.note_deselect(DeselectEvent::TransferArmed);
    }

    /// 101-05 D-10: applies one event to the deselected flag.
    /// 101-08 A2-WR-01: an event that keeps the flag stores nothing, so its load-then-store can never
    /// overwrite a concurrent change from another thread.
    fn note_deselect(&self, event: DeselectEvent) {
        let current = self.device_deselected.load(Ordering::Acquire);
        let next = deselected_after(event, current);
        if next != current {
            self.device_deselected.store(next, Ordering::SeqCst);
        }
    }
}

/// POST /control/transfer: ask Spirc to pull a moved session back to this
/// device (`Spirc::transfer(None)`). Success is NOT awaited; it shows later as
/// `start`/`change` to LMS. Returns the HTTP status; the log lines are the
/// extract-run category of 88-03.
fn dispatch_transfer(
    spirc_handle: &std::sync::Mutex<Option<Spirc>>,
    state: &TransferState,
    recovering: bool,
) -> StatusCode {
    let guard = spirc_handle.lock().unwrap_or_else(|e| e.into_inner());
    let present = guard.is_some();
    let since = state
        .last_dispatch
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .map(|t| t.elapsed());
    let status = transfer_status(recovering, present, since);
    if status != StatusCode::NO_CONTENT {
        let reason = if recovering {
            "recovering"
        } else if present {
            "min_interval"
        } else {
            "no_spirc"
        };
        log::info!("[spoton/unified] /control/transfer: refused ({reason})");
        return status;
    }
    let sent = guard.as_ref().map(|s| s.transfer(None).is_ok()).unwrap_or(false);
    if !sent {
        // Command channel closed: the Spirc task is gone, same as no handle.
        log::info!("[spoton/unified] /control/transfer: refused (no_spirc)");
        return StatusCode::SERVICE_UNAVAILABLE;
    }
    let now = Instant::now();
    *state.last_dispatch.lock().unwrap_or_else(|e| e.into_inner()) = Some(now);
    state.arm_play_at(now);
    log::info!("[spoton/unified] /control/transfer: dispatched");
    StatusCode::NO_CONTENT
}

// -------------------------------------------------------------------------
// AP-drop recovery decisions - phase 88 D-07/D-08/D-09, GH #207
// -------------------------------------------------------------------------
//
// Pure decision functions of the helper-internal recovery (Fable decision 1,
// option d). The wiring (poll, intent, wake, rebuild, re-acquire) lives in the
// main loop of `run`; everything that can be decided without I/O is decided here
// so the table tests pin it.

/// How long after a Recovered outcome a Paused/Stopped is still the takeover's
/// own paused load. Derivation: the gh207 rule's recovery budget ("recovered in"
/// within 15 s): a takeover load slower than that already fails the rig row, and
/// a Paused after it is the user's.
const RECOVERY_SETTLE: Duration = Duration::from_secs(15);

/// Age limit of the not-active transfer path (Fable decision 1 item 4): the
/// fallback transfer could otherwise pull a session back from a device the user
/// switched to in the meantime.
const RECOVERY_TRANSFER_MAX_AGE: Duration = Duration::from_secs(30);

/// The player-event kinds the recovery gates look at.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum EventKind {
    SessionDisconnected,
    Paused,
    Stopped,
    Playing,
    TrackChanged,
    Other,
}

fn event_kind(event: &PlayerEvent) -> EventKind {
    match event {
        PlayerEvent::SessionDisconnected { .. } => EventKind::SessionDisconnected,
        PlayerEvent::Paused { .. } => EventKind::Paused,
        PlayerEvent::Stopped { .. } => EventKind::Stopped,
        PlayerEvent::Playing { .. } => EventKind::Playing,
        PlayerEvent::TrackChanged { .. } => EventKind::TrackChanged,
        _ => EventKind::Other,
    }
}

/// What the helper knew when the session was lost (Fable decision 1 item 1).
#[derive(Debug, Clone)]
struct RecoveryIntent {
    was_active: bool,
    was_playing: bool,
    track_id: Option<String>,
    session_id: String,
    at: Instant,
}

/// Next step after the rebuilt Spirc is up (Fable decision 1 item 4).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RecoveryStep {
    Play,
    TransferThenPlay,
    TransferOnly,
    Quiet,
    GiveUp,
}

/// How the recovery ended, as the dispatcher needs to know it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RecoveryOutcome {
    Recovered,
    Failed,
    GaveUp,
}

/// Fable decision 1 item 2: the session end (and the pause/stop the wake-up and
/// the old Spirc cause) is NOT passed to LMS while a recovery runs OR while the
/// session is already invalid at event time (the Spirc task noticed the loss
/// before the poll did). Outside a loss the same events are the honest end /
/// the user's pause and are forwarded.
fn suppress_for_recovery(kind: EventKind, recovering: bool, session_invalid: bool) -> bool {
    match kind {
        EventKind::SessionDisconnected | EventKind::Paused | EventKind::Stopped => {
            recovering || session_invalid
        }
        _ => false,
    }
}

/// What to do once the rebuilt Spirc is up (Fable decision 1 item 4), evaluated
/// in this order. The 30 s age limit belongs ONLY to the not-active transfer
/// path: a takeover that already succeeded is never a failure because of elapsed
/// time. A session that was paused at the loss never plays (D-09), a device that
/// was not active never takes over anything (D-09, T-88-09).
///
/// 88-03 spike (N=1, rig): the session-id carry-over fired the automatic
/// takeover 410 ms after `Spirc::new` (`NORMAL_TAKEOVER_STEP=session-id`), so
/// `active_after_rebuild` is normally already true and the transfer branches are
/// the unexercised fallback (assumption A1 stays open for 88-08).
fn recovery_plan(intent: &RecoveryIntent, active_after_rebuild: bool, age: Duration) -> RecoveryStep {
    if !intent.was_active {
        RecoveryStep::Quiet
    } else if active_after_rebuild {
        if intent.was_playing { RecoveryStep::Play } else { RecoveryStep::Quiet }
    } else if age >= RECOVERY_TRANSFER_MAX_AGE {
        RecoveryStep::GiveUp
    } else if intent.was_playing {
        RecoveryStep::TransferThenPlay
    } else {
        RecoveryStep::TransferOnly
    }
}

/// The event the dispatcher passes to `handle_dispatched_event` (with
/// `replayed` set) once the outcome is known. Recovered: the session continues,
/// nothing is replayed. Failed / GaveUp: the held SessionDisconnected, or one
/// built from the old session's connection id when none was held, so LMS gets
/// `stop inactive <counter> lost` (GH #151 T6) and the cursor is reset. A held
/// Paused/Stopped is never replayed (the replayed disconnect pauses LMS anyway).
fn held_event_after_recovery(
    outcome: RecoveryOutcome,
    held: Option<PlayerEvent>,
    old_connection: &(String, String),
) -> Option<PlayerEvent> {
    match outcome {
        RecoveryOutcome::Recovered => None,
        RecoveryOutcome::Failed | RecoveryOutcome::GaveUp => match held {
            Some(e @ PlayerEvent::SessionDisconnected { .. }) => Some(e),
            _ => Some(PlayerEvent::SessionDisconnected {
                connection_id: old_connection.0.clone(),
                user_name: old_connection.1.clone(),
            }),
        },
    }
}

/// The 1 s loss poll fires ONCE per loss: not while the reconnect arm runs
/// (`connecting`) and not while a recovery runs (`recovering`). Round-3 finding:
/// `connecting` alone is set only in the Spirc-task-died arm, so the poll kept
/// re-firing every second until the old task ended and each re-fire reset the
/// intent's `at`.
fn loss_poll_fires(connecting: bool, recovering: bool, session_invalid: bool) -> bool {
    !connecting && !recovering && session_invalid
}

/// After a Recovered outcome the takeover's own paused load (Spirc loads paused
/// because the intent paused it at the loss; the Play step plays afterwards)
/// must not reach LMS as `stop` + `resume`. Paused/Stopped inside the settle
/// window are suppressed; Playing never is (the caller ends the window on it);
/// a later pause is the user's; a new SessionDisconnected is an honest end or a
/// new recovery and is never hidden by the window.
fn suppress_after_recovery(kind: EventKind, settle_until: Option<Instant>, now: Instant) -> bool {
    matches!(kind, EventKind::Paused | EventKind::Stopped)
        && settle_until.map(|u| now < u).unwrap_or(false)
}

/// GH #230: may the paused-start deadline expiry reach LMS? The expiry is a
/// synthetic Paused, so it passes the gates a Paused event passes today: not
/// while the helper recovers, not on an invalid session, not during Browse
/// playback, not inside the settle window after a recovered takeover.
fn paused_start_expiry_allowed(
    recovering: bool,
    session_invalid: bool,
    browse_active: bool,
    settle_until: Option<Instant>,
    now: Instant,
) -> bool {
    !recovering
        && !session_invalid
        && !browse_active
        && !suppress_after_recovery(EventKind::Paused, settle_until, now)
}

/// GH #230: the sleeper behind the dispatcher's third `select!` arm. Completes at
/// the armed paused-start deadline; stays pending forever while none is armed.
/// A plain future, not a task: the dispatcher re-reads the deadline at the top of
/// every loop pass, so a deadline armed or cancelled by the previous event is
/// always the one selected on.
async fn paused_start_sleep(due: Option<(u64, Instant)>) {
    match due {
        Some((_, at)) => tokio::time::sleep_until(tokio::time::Instant::from_std(at)).await,
        None => std::future::pending::<()>().await,
    }
}

/// GH #207 (88-08 finding 1, V4): the rebuilt Spirc announces the title it takes
/// over a second time - `TrackChanged` first, then `Playing` with the restored
/// position. For a RELINKED title the two carry different ids (88-03 observation
/// 3: `TrackChanged` names the relinked id `0yNtt...`, `Playing` the Spirc-side id
/// `4uLU...`), and the dispatcher cursor holds the `Playing` form from before the
/// loss. `connect.rs` therefore read the takeover's `TrackChanged` as `4uLU ->
/// 0yNtt` and the `Playing` as `0yNtt -> 4uLU`: two `change` notifications, each
/// of which Connect.pm answers with `startOffset = -elapsed`, i.e. the LMS clock
/// restarted at 0 while the helper's position (51261 ms at the loss, 51424 ms at
/// the takeover) was right all along.
///
/// The takeover of the session this helper just lost is the SAME session, not a
/// new title, so its `TrackChanged` is held back from LMS while the recovery runs
/// (`recovering`) and inside the settle window after a Recovered outcome (the
/// event can land on either side of `RecoveryShared::finish`). The cursor then
/// still equals the `Playing` id, which stays a no-op; a takeover that really
/// restored a DIFFERENT title still reaches LMS as `change` through `Playing`
/// (its id differs from the cursor). Needs a cursor: without one the event is a
/// session start (`start`), never held. Only `TrackChanged` is concerned: the
/// caller keeps ending the window on `Playing`, and the pause gates above are
/// separate. Phase 101.1 D-05: the cursor assumption above now holds by construction, because the
/// canonicaliser (`LoadedId`) forwards every `Playing` with the id of the last `TrackChanged`.
fn suppress_takeover_announce(
    kind: EventKind,
    recovering: bool,
    settle_until: Option<Instant>,
    now: Instant,
    has_cursor: bool,
) -> bool {
    kind == EventKind::TrackChanged
        && has_cursor
        && (recovering || settle_until.map(|u| now < u).unwrap_or(false))
}

/// 101.1-04 (D-05, D-14b, GH #252): the id of the file the player loaded.
///
/// `start_playback` sends `TrackChanged { audio_item }` (the LOADED file, after
/// `find_available_alternative`) and then `Playing { track_id }` where `track_id` is the id of
/// the Load command (the Spirc queue id). For a relinked title the two differ (`080uMD` against
/// `71DxDM` in the #252 trace, `0yNtt` against `4uLU6` for rig track A), and `connect.rs`
/// reads the difference as a title change. The canonicaliser makes every `Playing` carry the id
/// of the last `TrackChanged`; `connect.rs` is untouched.
#[derive(Debug, Default)]
struct LoadedId {
    /// The requested id of the last `Loading`, taken by the next `TrackChanged`.
    requested: Option<librespot_core::SpotifyUri>,
    /// The id of the last `TrackChanged`.
    loaded: Option<librespot_core::SpotifyUri>,
    /// 101.1-07 (A1-WR-07): the own (queue) id of the last `Playing`, and the loaded id at that time.
    own: Option<librespot_core::SpotifyUri>,
    own_loaded: Option<librespot_core::SpotifyUri>,
    /// 101.1-07 (A1-WR-07): (own id, previous own id) when the LAST observed event was a `Playing` of
    /// another queue entry that resolved to the file already loaded.
    restart: Option<(String, String)>,
}

/// The id a `Playing` is forwarded with: the loaded one when there is one, else its own.
fn canonical_playing_id(loaded: Option<&librespot_core::SpotifyUri>, own: &librespot_core::SpotifyUri) -> librespot_core::SpotifyUri {
    loaded.unwrap_or(own).clone()
}

/// D-14(b): the log line of a relinked load, once per load.
fn relink_line(requested: &str, loaded: &str) -> String {
    format!("[spoton/unified] relink: requested={requested} loaded={loaded} (linked)")
}

impl LoadedId {
    /// Feed one player event (before any gate, so a held back `TrackChanged` still counts).
    /// Returns the D-14(b) line when this `TrackChanged` names another id than the last `Loading`.
    fn observe(&mut self, event: &PlayerEvent) -> Option<String> {
        self.restart = None;
        match event {
            // 101.1-07 (A1-WR-07): another queue entry (own id) on the SAME loaded file is a restart of
            // the title: the canonical id equals the cursor, so connect.rs would see a no-op.
            PlayerEvent::Playing { track_id, .. } => {
                if let (Some(prev), Some(loaded)) = (self.own.as_ref(), self.loaded.as_ref()) {
                    if prev != track_id && self.own_loaded.as_ref() == Some(loaded) {
                        self.restart = Some((track_id.to_id(), prev.to_id()));
                    }
                }
                self.own = Some(track_id.clone());
                self.own_loaded = self.loaded.clone();
                None
            }
            PlayerEvent::Loading { track_id, .. } => {
                self.requested = Some(track_id.clone());
                None
            }
            PlayerEvent::TrackChanged { audio_item } => {
                // A TrackChanged consumes the last Loading: a preloaded Next has none, so a
                // stale request can never produce a link line for another title.
                let line = self.requested.take().and_then(|requested| {
                    let (req, got) = (requested.to_id(), audio_item.track_id.to_id());
                    (req != got).then(|| relink_line(&req, &got))
                });
                // 101.1-07 (RR2-WR-01): the own id belongs to the file it was seen on; another file
                // loaded in between means LMS was told about the change through this TrackChanged.
                if self.loaded.as_ref() != Some(&audio_item.track_id) {
                    self.own = None;
                    self.own_loaded = None;
                }
                self.loaded = Some(audio_item.track_id.clone());
                line
            }
            // 101.1-07 (RR2-WR-01): a session end starts the next session without a previous entry.
            PlayerEvent::Stopped { .. } | PlayerEvent::SessionDisconnected { .. } => {
                self.own = None;
                self.own_loaded = None;
                None
            }
            _ => None,
        }
    }

    /// 101.1-07 (RR2-WR-01): the takeover of a recovery loads the entry PAUSED under its Spirc id
    /// and no `Playing` follows inside the recovery or its settle window; the dispatcher calls
    /// this for the `Paused` it sees there, so the user's later resume of the same entry is no
    /// "other entry of the same file".
    fn adopt_takeover(&mut self, event: &PlayerEvent) {
        if let PlayerEvent::Paused { track_id, .. } = event {
            self.own = Some(track_id.clone());
            self.own_loaded = self.loaded.clone();
        }
    }

    /// The event to forward: a `Playing` rebuilt with the loaded id, every other event unchanged.
    fn canonical_event(&self, event: PlayerEvent) -> PlayerEvent {
        match event {
            PlayerEvent::Playing { play_request_id, track_id, position_ms } => PlayerEvent::Playing {
                play_request_id,
                track_id: canonical_playing_id(self.loaded.as_ref(), &track_id),
                position_ms,
            },
            other => other,
        }
    }

    /// 101.1-07 (A1-WR-07): (own id, previous own id) when the last observed event was a `Playing` of another
    /// queue entry on the file that was already loaded.
    fn same_file_restart(&self) -> Option<&(String, String)> {
        self.restart.as_ref()
    }

    /// The loaded id as the bare id string, for log lines.
    fn loaded_id(&self) -> Option<String> {
        self.loaded.as_ref().map(|l| l.to_id())
    }
}

/// 101.1-07 (A1-WR-07): whether the restart of an adjacent queue entry on the same file goes to LMS:
/// never for a replayed event, inside a recovery or its settle window (the takeover reloads the SAME
/// entry under its Spirc id) and without a cursor (a session start is a `start`).
fn same_file_restart_allowed(restart: bool, replayed: bool, recovering: bool, settle: bool, has_cursor: bool) -> bool {
    restart && !replayed && !recovering && !settle && has_cursor
}

/// 101.1-07 (A1-WR-07): the D-14a line of that restart, in the form of the D-14a line plus the two queue ids.
fn same_file_restart_line(id: &str, loaded: Option<&str>, own: &str, prev_own: &str) -> String {
    format!(
        "{} restart=same_file own={own} prev_own={prev_own}",
        playing_change_line(id, id, loaded, false, false)
    )
}

/// 101.1-04 (D-14a): the log line of a `Playing` that goes to LMS as a `change`: the cursor, the
/// (canonical) id, the loaded id and the recovery state at that moment.
fn playing_change_line(cursor: &str, id: &str, loaded: Option<&str>, recovering: bool, settle: bool) -> String {
    format!(
        "[spoton/unified] playing forwarded as change: cursor={cursor} id={id} loaded={} recovering={recovering} settle={settle}",
        loaded.unwrap_or("none")
    )
}

/// D-14a decision: a line only for a `Playing` whose (canonical) id differs from a SET cursor
/// (the first Playing of a session is a `start`, a same-id Playing is a no-op). The caller never
/// reaches it for a held event, which `continue`s before the LMS call.
fn playing_change_line_for(
    event: &PlayerEvent,
    cursor: Option<&str>,
    loaded: Option<&str>,
    recovering: bool,
    settle: bool,
) -> Option<String> {
    match (event, cursor) {
        (PlayerEvent::Playing { track_id, .. }, Some(cursor)) => {
            let id = track_id.to_id();
            (id != cursor).then(|| playing_change_line(cursor, &id, loaded, recovering, settle))
        }
        _ => None,
    }
}

/// 101.1-05 (D-14c): the log line of a `Loading` while a recovery or its settle window is open: what
/// the Player is asked to load, what it holds now, why that is a reload and where the old serial ended.
/// The reason is derived from the two ids (never read from the Player): another id than the loaded one is
/// `id_mismatch` (the #252 takeover loading the Spirc id), the same id is `same_id`.
fn reload_line(requested: &str, loaded_now: Option<&str>, start_ms: u32, last_delivered_ms: Option<u64>) -> String {
    let reason = if loaded_now == Some(requested) { "same_id" } else { "id_mismatch" };
    let last = last_delivered_ms.map(|ms| ms.to_string()).unwrap_or_else(|| "unknown".to_string());
    format!(
        "[spoton/unified] reload after recovery: requested={requested} loaded_now={} reason={reason} start_ms={start_ms} last_delivered_ms={last}",
        loaded_now.unwrap_or("none")
    )
}

/// D-14c decision: a line only for a `Loading` while the recovery or its settle window is open.
fn reload_line_for(
    event: &PlayerEvent,
    loaded_now: Option<&str>,
    last_delivered_ms: Option<u64>,
    recovering: bool,
    settle: bool,
) -> Option<String> {
    match event {
        PlayerEvent::Loading { track_id, position_ms, .. } if recovering || settle => {
            Some(reload_line(&track_id.to_id(), loaded_now, *position_ms, last_delivered_ms))
        }
        _ => None,
    }
}

/// D-14c: the last position LMS was given for the old serial, read from the connect.rs position anchor
/// (extrapolated to `now` while it plays), which the dispatcher already reaches through its `LMS`;
/// `None` (`unknown` in the line) without an anchor. Not the sink's timeline: that needs a new cross-thread handle.
fn reload_last_delivered_ms(anchor: &Option<crate::connect::PositionAnchor>, now: Instant) -> Option<u64> {
    anchor.as_ref().map(|_| anchor_position_ms(anchor, now))
}

/// Round-4 safety net: the wake-up command is sent once; if the old Spirc task
/// never leaves (stuck in a network call on the dead session), the recovery
/// would hold `recovering` (503 for /control, no Perl health restart) forever.
/// After RECOVERY_WAKE_TIMEOUT the rebuild is forced.
fn recovery_wake_stuck(recovering: bool, connecting: bool, age: Duration) -> bool {
    recovering && !connecting && age >= RECOVERY_WAKE_TIMEOUT
}

/// 88 review WR-02: the re-acquire step reads `spirc_active == true` as "the
/// rebuilt Spirc took over". The ordinary path into the rebuild (the
/// Spirc-task-ended arm) clears the flag first; the two shortcuts (no Spirc to
/// wake, the forced rebuild of a Spirc that never left) bypass that arm. A Spirc
/// stuck in `handle_disconnect` emits its SessionDisconnected only after the
/// await it hangs in, so the dispatcher never cleared the flag either: the
/// re-acquire then saw a takeover at its first poll and sent `play()` to a
/// rebuilt Spirc that was not active yet, which the fork drops ("will be ignored
/// while Not Active") while the log read `recovered in N ms (playing=1)`.
/// Both shortcuts call this before they set `connecting`.
fn mark_inactive_for_rebuild(spirc_active: &AtomicBool) {
    spirc_active.store(false, Ordering::SeqCst);
}

/// Retry schedule of a failed `Spirc::new` on the recovery path (Fable decision
/// 1 item 6): after 1, 2, 4 s, each with a NEW Session; then give up and let the
/// Perl backoff (GH #147) take over.
fn recovery_retry_delay(attempt: usize) -> Option<Duration> {
    match attempt {
        0 => Some(Duration::from_secs(1)),
        1 => Some(Duration::from_secs(2)),
        2 => Some(Duration::from_secs(4)),
        _ => None,
    }
}

/// 88 review WR-03: upper bound of ONE `Spirc::new` on the recovery path.
///
/// The rebuild is awaited inline in the reconnect arm of the main loop. The fork
/// bounds the TCP connect and the handshake (5 s, `connection::connect`), but
/// `connection::authenticate` awaits the access point's answer with no timeout:
/// an access point that completes the handshake and then goes quiet blocked the
/// arm for good. `recovering` stayed set (503 for /control, no Perl health
/// restart) and neither the loss poll nor Ctrl+C was served.
///
/// 30 s = the fork's own access-point rotation (`Session::connect`: 6 access
/// points, 5 s each): the longest a rebuild can legitimately take before it
/// fails by itself. The limit must not be shorter, because a retry starts with a
/// NEW Session and that rotation starts over. An elapsed limit is an ordinary
/// failed attempt of the 1/2/4 s schedule (`recovery_retry_delay`).
const RECOVERY_SPIRC_NEW_TIMEOUT: Duration = Duration::from_secs(30);

/// Only the recovery path is bounded: outside it `recovering` is not set, so the
/// Perl health restart (GH #149) is still armed and today's await is unchanged.
fn rebuild_limit(on_recovery_path: bool) -> Option<Duration> {
    on_recovery_path.then_some(RECOVERY_SPIRC_NEW_TIMEOUT)
}

/// Await one rebuild attempt, at most `limit` long. An elapsed limit drops the
/// attempt and returns a DeadlineExceeded error, so the caller's retry schedule
/// treats it like any other failed `Spirc::new`.
async fn bounded_rebuild<T, F>(attempt: F, limit: Option<Duration>) -> Result<T, librespot_core::Error>
where
    F: std::future::Future<Output = Result<T, librespot_core::Error>>,
{
    match limit {
        None => attempt.await,
        Some(limit) => match tokio::time::timeout(limit, attempt).await {
            Ok(result) => result,
            Err(_) => Err(librespot_core::Error::deadline_exceeded(format!(
                "Spirc::new timed out after {} ms",
                limit.as_millis()
            ))),
        },
    }
}

/// Upper bound of the shutdown-side wait for the dispatcher's ack of a replayed
/// recovery outcome: notify's TCP bound (5 s, connect.rs) + 1 s.
const OUTCOME_ACK_TIMEOUT: Duration = Duration::from_secs(6);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum AckResult {
    Acked,
    TimedOut,
    Dropped,
}

/// Wait (bounded) for the dispatcher to finish the replay of a recovery outcome.
/// A dropped sender (the dispatcher is gone) returns at once; nothing can still
/// deliver the replay then.
async fn await_outcome_ack(rx: tokio::sync::oneshot::Receiver<()>, timeout: Duration) -> AckResult {
    match tokio::time::timeout(timeout, rx).await {
        Ok(Ok(())) => AckResult::Acked,
        Ok(Err(_)) => AckResult::Dropped,
        Err(_) => AckResult::TimedOut,
    }
}

/// Wait for the old Spirc task to leave after the wake-up before the rebuild is
/// forced. Its exit normally takes about 1.3 s (88-03: two spclient PUTs and the
/// dealer close); 10 s leaves a wide margin without holding `recovering` long.
const RECOVERY_WAKE_TIMEOUT: Duration = Duration::from_secs(10);

/// Fable decision 1 item 4: wait up to 3 s for the automatic takeover
/// (`spirc_active`), then up to 5 s after the fallback `transfer(None)`.
const RECOVERY_ACTIVE_WAIT: Duration = Duration::from_secs(3);
const RECOVERY_TRANSFER_WAIT: Duration = Duration::from_secs(5);

/// Poll `flag` every 50 ms until it is set or `timeout` elapsed.
async fn wait_active(flag: &AtomicBool, timeout: Duration) -> bool {
    let t0 = Instant::now();
    loop {
        if flag.load(Ordering::Acquire) {
            return true;
        }
        if t0.elapsed() >= timeout {
            return false;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

/// Fires the recovery outcome acknowledgement when dropped, so every exit of a
/// dispatcher loop iteration (including `continue`) acknowledges the replay.
struct AckOnDrop(Option<tokio::sync::oneshot::Sender<()>>);

impl Drop for AckOnDrop {
    fn drop(&mut self) {
        if let Some(tx) = self.0.take() {
            let _ = tx.send(());
        }
    }
}

type OutcomeMsg = (RecoveryOutcome, tokio::sync::oneshot::Sender<()>);

/// State shared by the main loop and the player-event dispatchers.
struct RecoveryShared {
    /// A recovery runs: /control answers 503, /health reports it, the session
    /// end is held back.
    recovering: AtomicBool,
    /// Last known "this device was the active Connect target". NOT cleared by a
    /// SessionDisconnected that was suppressed because the session was invalid
    /// (the Spirc task noticed the loss before the poll), so the intent still
    /// knows the device was active.
    active_snapshot: AtomicBool,
    /// The main loop shut the session down ON PURPOSE (ZeroConf credential
    /// rotation, Browse-triggered reconnect). Such an end keeps today's path: its
    /// SessionDisconnected is forwarded, not held back as an AP drop.
    deliberate: AtomicBool,
    settle_until: std::sync::Mutex<Option<Instant>>,
    held: std::sync::Mutex<Option<PlayerEvent>>,
    /// (connection id, user name) of the session that was lost.
    old_connection: std::sync::Mutex<(String, String)>,
    /// Mirror of the dispatcher's LMS cursor (the id form the dispatcher itself
    /// compares, 88-03 observation 3).
    cursor: std::sync::Mutex<Option<String>>,
    lms_configured: bool,
    /// Outcome channel, main loop -> dispatcher. INVARIANT (88 review WR-09):
    /// this struct owns BOTH halves and nothing closes the receiver, so for as
    /// long as a `RecoveryShared` exists a send cannot fail and a receive cannot
    /// report a closed channel. `finish` and `next_outcome` rely on it; do not
    /// hand either half out or call `close()` without revisiting both.
    outcome_tx: mpsc::UnboundedSender<OutcomeMsg>,
    outcome_rx: tokio::sync::Mutex<mpsc::UnboundedReceiver<OutcomeMsg>>,
}

impl RecoveryShared {
    fn new(lms_configured: bool) -> Self {
        let (outcome_tx, outcome_rx) = mpsc::unbounded_channel();
        RecoveryShared {
            recovering: AtomicBool::new(false),
            active_snapshot: AtomicBool::new(false),
            deliberate: AtomicBool::new(false),
            settle_until: std::sync::Mutex::new(None),
            held: std::sync::Mutex::new(None),
            old_connection: std::sync::Mutex::new((String::new(), String::new())),
            cursor: std::sync::Mutex::new(None),
            lms_configured,
            outcome_tx,
            outcome_rx: tokio::sync::Mutex::new(outcome_rx),
        }
    }

    fn is_recovering(&self) -> bool {
        self.recovering.load(Ordering::Acquire)
    }

    /// 88 review WR-06: the main loop or the HTTP handler takes the device off
    /// the session ON PURPOSE (Browse preemption, ZeroConf rotation,
    /// Browse-triggered reconnect, the Spirc task ended). Clears the activity
    /// flag AND the snapshot: the disconnect event that would clear the snapshot
    /// may be suppressed or never emitted (an aborted Spirc task), and a stale
    /// snapshot makes the next loss read `was_active` for a device that was not.
    fn clear_active(&self, spirc_active: &AtomicBool) {
        spirc_active.store(false, Ordering::SeqCst);
        self.active_snapshot.store(false, Ordering::SeqCst);
    }

    /// Hold a suppressed SessionDisconnected until the outcome is known. A
    /// suppressed Paused/Stopped is dropped.
    fn hold(&self, event: &PlayerEvent) {
        if matches!(event, PlayerEvent::SessionDisconnected { .. }) {
            *self.held.lock().unwrap_or_else(|e| e.into_inner()) = Some(event.clone());
        }
    }

    fn take_held(&self) -> Option<PlayerEvent> {
        self.held.lock().unwrap_or_else(|e| e.into_inner()).take()
    }

    fn old_connection(&self) -> (String, String) {
        self.old_connection.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    fn settle_until(&self) -> Option<Instant> {
        *self.settle_until.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn end_settle(&self) {
        *self.settle_until.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }

    fn set_cursor(&self, cursor: &Option<String>) {
        *self.cursor.lock().unwrap_or_else(|e| e.into_inner()) = cursor.clone();
    }

    fn cursor(&self) -> Option<String> {
        self.cursor.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// Next recovery outcome for a dispatcher to act on. Waits while none is
    /// queued; the channel cannot close (see the invariant on `outcome_tx`).
    async fn next_outcome(&self) -> OutcomeMsg {
        self.outcome_rx
            .lock()
            .await
            .recv()
            .await
            .expect("RecoveryShared owns the outcome sender: the channel cannot close")
    }

    /// End the recovery: open the settle window (Recovered), hand the outcome to
    /// the dispatcher and clear `recovering`. The returned receiver fires when the
    /// dispatcher finished the replay; without LMS (`!lms_configured`) no
    /// dispatcher consumes outcomes and it is fired here. Clearing happens last,
    /// so no event slips between the outcome and the window.
    fn finish(&self, outcome: RecoveryOutcome) -> tokio::sync::oneshot::Receiver<()> {
        if outcome == RecoveryOutcome::Recovered {
            *self.settle_until.lock().unwrap_or_else(|e| e.into_inner()) =
                Some(Instant::now() + RECOVERY_SETTLE);
        }
        let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
        if self.lms_configured {
            // Cannot fail (invariant on `outcome_tx`): the receiver lives in `self`.
            let _ = self.outcome_tx.send((outcome, ack_tx));
        } else {
            let _ = ack_tx.send(());
        }
        self.recovering.store(false, Ordering::Release);
        ack_rx
    }
}

/// "This device was the active Connect target when the session was lost": the
/// live flag, or the snapshot a suppressed SessionDisconnected left behind.
fn was_active_at_loss(spirc_active: &AtomicBool, rs: &RecoveryShared) -> bool {
    spirc_active.load(Ordering::Acquire) || rs.active_snapshot.load(Ordering::Acquire)
}

/// 88 review WR-06: the Spirc task ended while the session is still VALID (after
/// a Browse preemption or an internal error) and the main loop shuts the session
/// down to rebuild it. Marked `deliberate` like the ZeroConf rotation and the
/// Browse-triggered reconnect, so an event of the old Spirc that the dispatcher
/// reads after the shutdown is forwarded as the honest end (`stop inactive`)
/// instead of being held as an AP drop and discarded. An already invalid session
/// is the AP drop itself: nothing is shut down, nothing is marked. Returns
/// whether the session was shut down here.
fn end_valid_session_on_purpose(rs: &RecoveryShared, session: &Session) -> bool {
    if session.is_invalid() {
        return false;
    }
    rs.deliberate.store(true, Ordering::Release);
    session.shutdown_with_reason("helper ended the valid session on purpose");
    true
}

/// Extrapolated playback position of the LMS anchor, for the log line only.
fn anchor_position_ms(anchor: &Option<crate::connect::PositionAnchor>, now: Instant) -> u64 {
    match anchor {
        Some(a) if a.playing => {
            u64::from(a.position_ms) + now.saturating_duration_since(a.at).as_millis() as u64
        }
        Some(a) => u64::from(a.position_ms),
        None => 0,
    }
}

/// Build the intent at the moment the loss is seen (Fable decision 1 item 1),
/// set `recovering`, disarm 88-05's one-shot transfer play (the recovery decides
/// play itself, D-09) and log the anchor line. Does NOT wake the Spirc.
async fn begin_recovery(
    rs: &RecoveryShared,
    session: &Session,
    spirc_active: &AtomicBool,
    mode_state: &tokio::sync::Mutex<ActiveMode>,
    lms: &LMS,
    transfer_state: &TransferState,
) -> RecoveryIntent {
    let was_active = was_active_at_loss(spirc_active, rs);
    let in_connect = *mode_state.lock().await == ActiveMode::Connect;
    let anchor = *lms.position_anchor.lock().unwrap_or_else(|e| e.into_inner());
    let was_playing = was_active && in_connect && anchor.map(|a| a.playing).unwrap_or(false);
    let now = Instant::now();
    let track_id = rs.cursor();
    *rs.old_connection.lock().unwrap_or_else(|e| e.into_inner()) =
        (session.connection_id(), session.username());
    rs.recovering.store(true, Ordering::Release);
    let _ = transfer_state.take_play_arm();
    log::info!(
        "[spoton/unified] session lost (active={} playing={} track={} pos={})",
        was_active as u8,
        was_playing as u8,
        track_id.as_deref().unwrap_or("none"),
        anchor_position_ms(&anchor, now)
    );
    RecoveryIntent {
        was_active,
        was_playing,
        track_id,
        session_id: session.session_id(),
        at: now,
    }
}

/// Result of the re-acquire step.
struct Reacquired {
    outcome: RecoveryOutcome,
    /// `play()` was sent (the session was playing at the loss and we took over).
    playing: bool,
    /// Fixed reason text for `recovery failed: <reason>`.
    reason: &'static str,
}

/// Fable decision 1 item 4: after `Spirc::new` succeeded on the recovery path.
/// Wait up to 3 s for the automatic takeover, then act on `recovery_plan`.
async fn reacquire_after_rebuild(
    intent: &RecoveryIntent,
    spirc_handle: &std::sync::Mutex<Option<Spirc>>,
    spirc_active: &AtomicBool,
) -> Reacquired {
    let mut active = if intent.was_active {
        wait_active(spirc_active, RECOVERY_ACTIVE_WAIT).await
    } else {
        spirc_active.load(Ordering::Acquire)
    };
    let step = recovery_plan(intent, active, intent.at.elapsed());
    let send = |f: &dyn Fn(&Spirc) -> bool| -> bool {
        let guard = spirc_handle.lock().unwrap_or_else(|e| e.into_inner());
        guard.as_ref().map(|s| f(s)).unwrap_or(false)
    };
    let failed = |outcome, reason| Reacquired { outcome, playing: false, reason };
    match step {
        RecoveryStep::Quiet => {
            if intent.was_active && active {
                log::info!("[spoton/unified] recovery: takeover via session-id");
            }
            Reacquired { outcome: RecoveryOutcome::Recovered, playing: false, reason: "" }
        }
        RecoveryStep::GiveUp => failed(RecoveryOutcome::GaveUp, "no takeover within 30 s"),
        RecoveryStep::Play => {
            log::info!("[spoton/unified] recovery: takeover via session-id");
            if send(&|s| s.play().is_ok()) {
                Reacquired { outcome: RecoveryOutcome::Recovered, playing: true, reason: "" }
            } else {
                failed(RecoveryOutcome::Failed, "spirc command channel closed")
            }
        }
        RecoveryStep::TransferThenPlay | RecoveryStep::TransferOnly => {
            if !send(&|s| s.transfer(None).is_ok()) {
                return failed(RecoveryOutcome::Failed, "spirc command channel closed");
            }
            active = wait_active(spirc_active, RECOVERY_TRANSFER_WAIT).await;
            if !active {
                return failed(RecoveryOutcome::Failed, "no takeover after transfer");
            }
            log::info!("[spoton/unified] recovery: takeover via transfer");
            let play = step == RecoveryStep::TransferThenPlay;
            if play && !send(&|s| s.play().is_ok()) {
                return failed(RecoveryOutcome::Failed, "spirc command channel closed");
            }
            Reacquired { outcome: RecoveryOutcome::Recovered, playing: play, reason: "" }
        }
    }
}

// -------------------------------------------------------------------------
// PassthroughMixer — GH #144: eliminates PCM double attenuation
// -------------------------------------------------------------------------
//
// A librespot Mixer that tracks Spirc's volume state (so the Spotify app
// slider and VolumeChanged events keep working) but NEVER attenuates audio
// samples. attenuation_factor() always returns 1.0 (the trait's default
// NoOpVolume — see below), making LMS/squeezelite the single attenuator in
// every SpotOn playback mode (Browse, Connect PCM fallback, Connect OGG
// passthrough).
//
// Rationale (GH #144): in PCM fallback mode (normalization on, non-OGG
// player, mixed sync group) users got ~-6 dB extra attenuation at LMS
// volume 50 because both librespot's SoftMixer and squeezelite attenuated
// the same PCM samples. VolumeCtrl::Fixed was also broken in the pinned
// librespot rev (mappings.rs treats Fixed like Linear); upstream compensates
// with disable_volume=true, which SpotOn cannot use because Spirc must keep
// reporting/accepting volume changes for the Spotify app slider to work.
//
// Prior art: Music Assistant's librespot fork carries the identical pattern
// — https://github.com/music-assistant/librespot/commit/1d68d603
struct PassthroughMixer {
    volume: AtomicU16,
}

impl Mixer for PassthroughMixer {
    fn open(_config: MixerConfig) -> Result<Self, librespot_core::Error>
    where
        Self: Sized,
    {
        // MixerConfig::volume_ctrl (Fixed/Linear/Log) is intentionally ignored —
        // ignoring the volume curve IS the GH #144 fix. There is no audio
        // attenuation path left for a curve to apply to.
        Ok(Self {
            // Matches ConnectConfig::default().initial_volume; Spirc overwrites
            // this immediately at startup from the real initial_volume
            // (librespot connect/src/spirc.rs:269-277).
            volume: AtomicU16::new(u16::MAX / 2),
        })
    }

    fn volume(&self) -> u16 {
        self.volume.load(Ordering::Relaxed)
    }

    fn set_volume(&self, volume: u16) {
        log::debug!("[spoton/unified] PassthroughMixer::set_volume({volume})");
        self.volume.store(volume, Ordering::Relaxed);
    }

    // Deliberately NOT overriding get_soft_volume(): the trait's default
    // implementation returns NoOpVolume, whose attenuation_factor() is
    // hardcoded 1.0. Do not "fix" this by adding an override that reads
    // `self.volume` — that would reintroduce the double-attenuation bug
    // this struct exists to eliminate (GH #144).
}

/// MixerFn-compatible constructor for PassthroughMixer — slots into the
/// existing `mixer_fn_opt` reconnect plumbing used by both Spirc creation
/// sites (initial startup and ZeroConf reconnect).
fn passthrough_mixer(config: MixerConfig) -> Result<Arc<dyn Mixer>, librespot_core::Error> {
    Ok(Arc::new(PassthroughMixer::open(config)?))
}

// -------------------------------------------------------------------------
// Fresh-stream burst credit (quick 261109-f4r, C)
// -------------------------------------------------------------------------
//
// squeezelite starts its output only once it holds its OGG output threshold (LMS
// Squeezebox.pm:695, 20 tenths = 88200 frames), and the sink delivers at 1x, so every
// fresh `/stream` connection waits ~2.0 s for sound (claim-lms rows: loud fraction
// 0.790 / 0.770 against 0.8). The credit lets the sink run ahead of wall time by
// threshold + one maximal Spotify OGG page ONCE, at a relay start that coincides with a
// fresh sink timeline, so the player's threshold is met from the burst alone.
//
// Granted by `UnifiedHttpStreamSink::maybe_grant_credit` iff ALL hold at an audio write:
//   (a) the relay armed a start (`BurstArm::arm`) no longer than BURST_ARM_MAX_AGE ago,
//   (b) the sink timeline is younger than BURST_FRESH_WINDOW (since start()/stop()),
//   (c) no credit has been granted since the last start()/stop().
// The arm is consumed by the FIRST audio write after it, granted or not, so a reconnect
// in the middle of a track never leaves a pending arm that a later pause/resume could
// pick up. start() and stop() reset the credit. Never repeated within a start().
//
// Phase 95-10 (CONN-03, lever L5): a passthrough relay start INSIDE the skip mark arms with
// the mark's generation and pre-skip serial (`relay_start_arm`). The sink then
//   (d) leaves that arm pending across audio of the pre-skip serial (the in-flight page), and
//       drops it when such audio is still written later than SKIP_ARM_TTL after the arm (the
//       skip changed nothing; review WR-01),
//   (e) consumes it at the first audio write of another serial and grants a credit re-based
//       to that write (`grant_skip_credit`): rules (b) and (c) do not apply, because the lead
//       the sink built before left with the old connection that LMS dropped at the skip,
//   (f) grants it once per mark generation (a reconnect inside the same mark gets nothing).
// A gapless serial change without a mark and a mid-track reconnect still arm plainly or not at
// all and get no credit. PCM starts always arm plainly.
//
// Phase 101.1-03 (#251, D-01, D-02): a pause/resume has no relay start either, but LMS's pause
// fade drains about 0.29 s of the player buffer at every pause, and a resume that restarts at a
// zero credit never gets it back (six pauses took woorszt's buffer from 784 KB to 31 KB).
//   (g) At the first write after a start() that follows a pause (the dispatcher's pause flag, set
//       on PlayerEvent::Paused for an app and an LMS pause alike) and brought no relay arm, the
//       sink grants a one-off top-up: held = the lead the model read at stop() minus
//       RESUME_DRAIN_EST_FRAMES, credit = BURST_CREDIT_FRAMES - held - refund (`resume_topup`).
//       Never above the cap: the total lead is never larger than after a session start, no
//       fixed per-pause amount. A consumed relay arm (fresh or skip) wins and the top-up is
//       dropped; a held skip arm keeps the resume at 1x; an unknown lead (no grant since the
//       session started, a mid-track relay restart) grants nothing. The lead model is
//       carry + the active mode's pacing timeline - elapsed, see `current_lead`.
//       101.1-08 (repair): after an LMS-side resume the control handler stamps the receipt of
//       /control/play and the sink's start() takes it; the time from the stamp to that start()
//       (at most RESUME_LAG_MAX) is what the player played unfed and comes off held
//       (`resume_topup_lag`), so the top-up grows by it and the cap still bounds the total.
//       The time from start() to the first write is not lag: the pacing clock (began_at) repays
//       it already. An app resume has no stamp and a Paused event drops it; the line ends with
//       lag=<ms>ms (charged), lag=none (no stamp) or lag=0ms capped=<ms>ms (older than the bound).

/// LMS's OGG output threshold (20 tenths of a second at 44.1 kHz) ...
const BURST_THRESHOLD_FRAMES: u64 = 20 * 4410;
/// ... plus one maximal observed Spotify OGG page (230 ms, rounded up to 10240 frames).
const BURST_PAGE_FRAMES: u64 = 10_240;
/// 98440 frames = 2.232 s of lead: the start credit the sink may build once per start() (rule a)
/// and the lead a skip credit re-bases to once per mark generation (95-10 L5, `grant_skip_credit`;
/// the field `credit_frames` then holds timeline + this - elapsed, 0 or more than this when the
/// sink was behind or ahead of wall time). It is also the cap of the resume top-up and of the refund.
const BURST_CREDIT_FRAMES: u64 = BURST_THRESHOLD_FRAMES + BURST_PAGE_FRAMES;
/// 101-08 A2-CR-01 (D-13): the most a mark generation may get back for dropped old-serial
/// pages (the lead of a session start, never more).
const SKIP_REFUND_CAP_FRAMES: u64 = BURST_CREDIT_FRAMES;
/// A sink timeline younger than this is "fresh" (rule b). Covers the LMS reaction time
/// between `Playing` and the GET; older timelines are mid-track and get no credit.
const BURST_FRESH_WINDOW: Duration = Duration::from_secs(5);
/// An arm older than this is stale (rule a). Covers a PCM relay that starts before the
/// sink does (the GET precedes `Playing` by the Spotify transfer-to-resume gap, 2.5 s
/// normal, 4 s slow).
const BURST_ARM_MAX_AGE: Duration = Duration::from_secs(10);
/// 101.1-03 (D-01): what LMS's pause fade drains from the player buffer at one pause, in frames.
/// 290 ms = `drain_est_ms` of the DRAIN_1011 line (101.1-02-EVIDENCE.md, orchestrator decision
/// D10_DECISION_1011): the floor, in steps of 10 ms, of the smallest per-cycle net loss
/// (296 ms) over nine healthy cycles of the before runs
/// 95-skip95-pauseplay-mixed10-1-261222-2347, 95-skip95-pauseplay-mixed10-2-261222-2352 and
/// 95-skip95-pauseplay-pnp-2-261223-0012 (spoton-messdaten).
const RESUME_DRAIN_EST_FRAMES: u64 = 290 * 44_100 / 1000;
/// 101.1-08 (repair, GH #251): the longest resume lag the top-up believes. The lag is the time
/// from the receipt of `/control/play` to the sink's start(), the part of an LMS-side resume
/// the player plays unfed (LMS unpauses the player first, the helper starts later). 20 resumes
/// of the 101.1-08 runs measured 2..7 ms and one 316 ms; a lag above this bound is a stamp that
/// belongs to something else and grants nothing (the line names it, `ResumeLag::Capped`).
const RESUME_LAG_MAX: Duration = Duration::from_secs(1);


/// 101.1-03 (D-01): the arithmetic of the pause top-up. `b_stop` is the lead the model read at
/// stop() (what the player held when the sink stopped), `drain_est` what LMS's pause fade takes
/// from the player buffer, `refund` the refund already open at this start(). Returns (held, topup):
/// held = b_stop - drain_est (floored at 0) is what the player still holds, topup = CAP - held -
/// refund (0 when held + refund reaches the cap) is the one-off credit that fills it up again, so
/// held + topup + refund never exceeds BURST_CREDIT_FRAMES whenever topup > 0.
fn resume_topup(b_stop: u64, drain_est: u64, refund: u64) -> (u64, u64) {
    resume_topup_lag(b_stop, drain_est, 0, refund)
}

/// 101.1-08 (repair, GH #251): `resume_topup` with the resume lag. `lag` is what the player
/// played unfed between the unpause and the start of the sink (`ResumeLag::frames`); it
/// comes off held like the drain, so the top-up grows by it and the cap still bounds the total.
/// With lag 0 this is exactly `resume_topup`.
fn resume_topup_lag(b_stop: u64, drain_est: u64, lag: u64, refund: u64) -> (u64, u64) {
    let held = b_stop.saturating_sub(drain_est).saturating_sub(lag);
    let topup = BURST_CREDIT_FRAMES.saturating_sub(held.saturating_add(refund));
    (held, topup)
}

/// 101.1-08 (repair, GH #251): what the resume line says about the lag, so a log can tell an app
/// resume from a stamp that was too old.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ResumeLag {
    /// No stamp (an app resume, or a resume the stamp does not belong to): lag=none.
    NoStamp,
    /// The lag in frames the top-up charged: lag=<ms>ms.
    Charged(u64),
    /// A stamp older than `RESUME_LAG_MAX`, measured in ms, charged nothing: lag=0ms capped=<ms>ms.
    Capped(u64),
}

impl ResumeLag {
    /// The frames charged against held.
    fn frames(self) -> u64 {
        match self {
            ResumeLag::Charged(f) => f,
            ResumeLag::NoStamp | ResumeLag::Capped(_) => 0,
        }
    }
}

/// 101.1-08 (repair, GH #251): the resume lag from the time between the receipt of
/// `/control/play` and the sink's start() (`began_at`, WR-01: not the first write, the pacing
/// clock repays that part). None (an app resume has no stamp) is `NoStamp`, a time above
/// `RESUME_LAG_MAX` (a stale stamp) is `Capped` and charges nothing.
fn resume_lag(since_stamp: Option<Duration>) -> ResumeLag {
    match since_stamp {
        None => ResumeLag::NoStamp,
        Some(d) if d <= RESUME_LAG_MAX => {
            ResumeLag::Charged(u64::try_from(d.as_nanos() * u128::from(SAMPLE_RATE) / 1_000_000_000u128).unwrap_or(0))
        }
        Some(d) => ResumeLag::Capped(u64::try_from(d.as_millis()).unwrap_or(u64::MAX)),
    }
}

/// 101.1-03 (D-01): the lead model, frames the player holds: what it held when the sink started
/// (`carry`) plus what the sink delivered on its pacing timeline minus what wall time played.
///
/// 101.1-07 (A1-WR-02): `origin_frames` is the signed re-base point (timeline minus elapsed at the
/// grant), so a sink that was behind wall time there does not clamp the model to a deficit.
fn model_lead(carry: u64, timeline_frames: u128, elapsed_frames: u128, origin_frames: i128) -> u64 {
    let lead = i128::try_from(carry)
        .unwrap_or(i128::MAX)
        .saturating_add(i128::try_from(timeline_frames).unwrap_or(i128::MAX))
        .saturating_sub(i128::try_from(elapsed_frames).unwrap_or(i128::MAX))
        .saturating_sub(origin_frames);
    u64::try_from(lead.max(0)).unwrap_or(u64::MAX)
}

/// 101.1-07 (A1-WR-02): the signed re-base point of the lead model.
fn signed_origin(timeline_frames: u128, elapsed_frames: u128) -> i128 {
    i128::try_from(timeline_frames).unwrap_or(i128::MAX)
        - i128::try_from(elapsed_frames).unwrap_or(i128::MAX)
}

/// 101.1-03 (D-13): the line of every start() that follows a stop(), once, at the write that
/// decides it. `credit` is the granted top-up (None: none, `reason` says why: no_pause, no_model,
/// held, arm, cap); `lead` is held + credit + refund right after the decision (None: unknown);
/// `lead_at_stop` the lead the model read at stop(); `lag` (101.1-08, appended last) the resume lag
/// the top-up charged: `lag=<ms>ms`, `lag=none` without a stamp, `lag=0ms capped=<ms>ms` for a stamp
/// older than the bound.
fn resume_line(credit: Option<u64>, reason: &str, lead: Option<u64>, lead_at_stop: Option<u64>, lag: ResumeLag) -> String {
    let ms = |frames: u64| frames.saturating_mul(1000) / u64::from(SAMPLE_RATE);
    let opt = |frames: Option<u64>| frames.map_or_else(|| "unknown".to_string(), |f| format!("{}ms", ms(f)));
    let head = match credit {
        Some(n) => format!("credit={} frames ({}ms)", n, ms(n)),
        None => "credit=none".to_string(),
    };
    let lag_text = match lag {
        ResumeLag::NoStamp => "none".to_string(),
        ResumeLag::Charged(f) => format!("{}ms", ms(f)),
        ResumeLag::Capped(measured) => format!("0ms capped={measured}ms"),
    };
    format!(
        "[spoton/unified] resume: {} reason={} lead={} lead_at_stop={} drain_est={}ms lag={}",
        head,
        reason,
        opt(lead),
        opt(lead_at_stop),
        ms(RESUME_DRAIN_EST_FRAMES),
        lag_text
    )
}

/// Relay -> sink signal "a fresh /stream relay just started" (see the block above).
struct BurstArm {
    armed: AtomicBool,
    at: std::sync::Mutex<Option<Instant>>,
    // 95-10 (L5): (mark generation, pre-skip serial) of a relay start inside the skip mark;
    // None for a plain arm.
    skip: std::sync::Mutex<Option<(u64, u32)>>,
    // D-11 (GH #237): PCM bytes the relay sent since its start or the last track boundary.
    relay_bytes: AtomicU64,
    // 101-08 A2-CR-01 (D-13): (mark generation, frames) of dropped charged old-serial pages
    // the relay reported and the sink has not taken yet.
    refund: std::sync::Mutex<Option<(u64, u64)>>,
    // GH #236 (late skip): the sink granted the fresh-start credit to the arm of the current
    // relay start; every new arm clears it. Read by the relay's late-skip hold.
    fresh_granted: AtomicBool,
    // 101.1-07 (RR1-WR-01): frames of audio pages the relay start KEPT and served from the queue
    // before the arm (OGG only; PCM drains everything). Set by the relay next to the arm, read by
    // the sink with it; every new arm clears it.
    kept_frames: AtomicU64,
}

impl BurstArm {
    fn new() -> Self {
        Self {
            armed: AtomicBool::new(false),
            at: std::sync::Mutex::new(None),
            skip: std::sync::Mutex::new(None),
            relay_bytes: AtomicU64::new(0),
            refund: std::sync::Mutex::new(None),
            fresh_granted: AtomicBool::new(false),
            kept_frames: AtomicU64::new(0),
        }
    }

    /// Sink side: the frames the arm's relay start kept; read once with the arm.
    fn take_kept_frames(&self) -> u64 {
        self.kept_frames.swap(0, Ordering::AcqRel)
    }

    /// Relay side: a relay start was just served. Tests only: the relay start arms through `relay_start_arm_kept`.
    #[cfg(test)]
    fn arm(&self) {
        self.arm_at(Instant::now());
    }

    #[cfg(test)]
    fn arm_at(&self, when: Instant) {
        self.arm_with(when, 0);
    }

    /// 101.1-07 (RR2-IN-01): the arm together with the frames the relay start kept; the frames are
    /// stored BEFORE `armed` is set, so a sink write that consumes the arm always reads them.
    fn arm_with(&self, when: Instant, kept: u64) {
        self.fresh_granted.store(false, Ordering::Release);
        self.kept_frames.store(kept, Ordering::Release);
        *self.skip.lock().unwrap_or_else(|e| e.into_inner()) = None;
        *self.at.lock().unwrap_or_else(|e| e.into_inner()) = Some(when);
        self.armed.store(true, Ordering::Release);
    }

    /// Relay side, 95-10 (L5): a relay start inside the skip mark `gen` whose pre-skip serial
    /// is `s0`. Replaces any pending arm.
    fn arm_skip(&self, gen: u64, s0: u32) {
        self.arm_skip_at(gen, s0, Instant::now());
    }

    fn arm_skip_at(&self, gen: u64, s0: u32, when: Instant) {
        self.arm_skip_with(gen, s0, when, 0);
    }

    fn arm_skip_with(&self, gen: u64, s0: u32, when: Instant, kept: u64) {
        self.fresh_granted.store(false, Ordering::Release);
        self.kept_frames.store(kept, Ordering::Release);
        *self.skip.lock().unwrap_or_else(|e| e.into_inner()) = Some((gen, s0));
        *self.at.lock().unwrap_or_else(|e| e.into_inner()) = Some(when);
        self.armed.store(true, Ordering::Release);
    }

    /// Sink side, 95-10 (L5) rule (d): true while a skip arm is pending and `audio_serial` is
    /// its pre-skip serial; such audio never consumes the arm into a credit. Review WR-01: audio
    /// of the pre-skip serial written later than `hold_max` (the mark's TTL) after the arm
    /// proves the skip changed nothing, so the arm is dropped there, never granted. A slow load
    /// is not affected: no audio of the pre-skip serial is written while the player loads.
    fn held_for(&self, audio_serial: Option<u32>, hold_max: Duration) -> bool {
        if !self.armed.load(Ordering::Acquire) {
            return false;
        }
        let tag = *self.skip.lock().unwrap_or_else(|e| e.into_inner());
        if !matches!((tag, audio_serial), (Some((_, s0)), Some(s)) if s == s0) {
            return false;
        }
        let young = self
            .at
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_some_and(|t| t.elapsed() <= hold_max);
        if !young {
            let _ = self.take(Duration::ZERO);
        }
        true
    }

    /// 101-08 A2-CR-01 (D-13): relay side, the frames of dropped charged old-serial pages of
    /// mark generation `gen`. The same generation adds up, a newer one replaces an untaken
    /// older report, an older one is ignored.
    fn add_skip_refund(&self, gen: u64, frames: u64) {
        let mut r = self.refund.lock().unwrap_or_else(|e| e.into_inner());
        *r = match *r {
            Some((g, f)) if g == gen => Some((g, f.saturating_add(frames))),
            Some((g, f)) if g > gen => Some((g, f)),
            _ => Some((gen, frames)),
        };
    }

    /// 101-08 A2-CR-01 (D-13): sink side, take the pending refund report.
    fn take_skip_refund(&self) -> Option<(u64, u64)> {
        self.refund.lock().unwrap_or_else(|e| e.into_inner()).take()
    }

    /// GH #236 (late skip): sink side, the current arm got the fresh-start credit.
    fn note_fresh_credit(&self) {
        self.fresh_granted.store(true, Ordering::Release);
    }

    /// GH #236 (late skip): relay side, whether the sink answered this relay start's arm with
    /// the fresh-start credit (a session start or a resume, never a mid-track restart).
    fn fresh_credit_granted(&self) -> bool {
        self.fresh_granted.load(Ordering::Acquire)
    }

    /// D-11 (GH #237): the relay adds the PCM bytes it sent (reset at each relay start).
    fn add_relay_bytes(&self, n: u64) {
        self.relay_bytes.fetch_add(n, Ordering::AcqRel);
    }

    /// D-11 (GH #237): the sink takes (and zeroes) the bytes the relay sent, at a track
    /// generation boundary: the next boundary counts from there.
    fn take_relay_bytes(&self) -> u64 {
        self.relay_bytes.swap(0, Ordering::AcqRel)
    }

    /// Sink side: consume the arm. None when there was none or it is older than `max_age` (a
    /// stale arm is consumed, i.e. dropped, too); otherwise Some(the skip tag), None inside
    /// for a plain arm.
    fn take(&self, max_age: Duration) -> Option<Option<(u64, u32)>> {
        if !self.armed.swap(false, Ordering::AcqRel) {
            return None;
        }
        let at = self.at.lock().unwrap_or_else(|e| e.into_inner()).take();
        let tag = self.skip.lock().unwrap_or_else(|e| e.into_inner()).take();
        at.filter(|t| t.elapsed() <= max_age).map(|_| tag)
    }
}

/// 101.1-07 (RR1-WR-01): the frames of audio the kept pages of a relay start span. The pages are
/// evenly sized, so n pages span (last - first) * n / (n - 1) frames; one page counts as
/// BURST_PAGE_FRAMES. Capped at the relay's own backlog bound. Zero for PCM (it keeps nothing)
/// or when nothing was kept.
fn kept_audio_frames(kept: &[Bytes]) -> u64 {
    let granules: Vec<i64> = kept
        .iter()
        .flat_map(|c| ogg_pages(c))
        .filter(|pg| pg.granule > 0)
        .map(|pg| pg.granule)
        .collect();
    let n = granules.len() as u64;
    match (granules.iter().min(), granules.iter().max()) {
        (Some(lo), Some(hi)) if n > 1 => (((hi - lo) as u64).saturating_mul(n) / (n - 1)).min(RELAY_BACKLOG_MAX_FRAMES),
        (Some(_), Some(_)) => BURST_PAGE_FRAMES,
        _ => 0,
    }
}

/// Relay side of the burst arm at a `/stream` relay start. `mark` is the skip mark the
/// start read (`SkipMark::active`, the same read as `relay_start_skip`). 95-10 (L5): a
/// passthrough start inside a mark with a known pre-skip serial arms with the mark (rules d
/// to f above); every other start, PCM included, arms plainly as before.
#[cfg(test)]
fn relay_start_arm(burst: &BurstArm, mark: Option<(u64, u32)>, passthrough: bool) {
    relay_start_arm_kept(burst, mark, passthrough, 0);
}

/// 101.1-07 (RR2-IN-01): `relay_start_arm` with the frames of the pages the relay start kept
/// (OGG), handed over with the arm itself.
fn relay_start_arm_kept(burst: &BurstArm, mark: Option<(u64, u32)>, passthrough: bool, kept: u64) {
    match mark {
        Some((gen, s0)) if passthrough && s0 != 0 => burst.arm_skip_with(gen, s0, Instant::now(), kept),
        _ => burst.arm_with(Instant::now(), kept),
    }
}

/// Phase 96.4 D-11 (GH #236): how long after a relay start a skip (`/control/next` or `/control/prev`)
/// still counts for that relay. A LAN player's `/stream` GET can beat LMS's localhost POST by a
/// few ms (findings: 1-57 ms); 250 ms sits inside the decided 150-300 ms and leaves room for a
/// slow LMS. Inclusive at the window, exclusive one millisecond after it.
const LATE_SKIP_WINDOW: Duration = Duration::from_millis(250);

/// D-11: whether a skip that reaches the relay at `now` arms the burst credit retroactively:
/// inside `LATE_SKIP_WINDOW` of the relay start (inclusive) and while the relay has not yet
/// served audio of a new serial.
fn late_skip_arms(relay_started: Instant, now: Instant, new_serial_served: bool) -> bool {
    !new_serial_served && now.saturating_duration_since(relay_started) <= LATE_SKIP_WINDOW
}

/// D-11: whether the GH #128 position resync of a relay start is still sent once
/// `LATE_SKIP_WINDOW` has passed. `mark_after_window` is the skip mark newer than the start's,
/// read after the wait: a skip changes the track, so the old track's position must not be sent.
fn late_resync_proceeds(mark_after_window: Option<(u64, u32)>) -> bool {
    mark_after_window.is_none()
}

/// The `/stream` line of a late-skip hold that ended with pages in it (`SkipFilter::next_live`).
/// `reason`: skip (a late mark, the pages are dropped), window, serial or fresh (forwarded).
fn late_hold_line(relay_gen: u64, reason: &str, held_chunks: usize, after_ms: u128) -> String {
    format!(
        "[spoton/unified] /stream: late skip hold ended relay_gen={} reason={} held_chunks={} after_ms={}",
        relay_gen, reason, held_chunks, after_ms
    )
}

/// The `/stream` line of a late skip that armed the burst credit (D-11).
fn late_skip_armed_line(relay_gen: u64, gen: u64, s0: u32, after_ms: u128) -> String {
    format!(
        "[spoton/unified] /stream: late skip armed relay_gen={} gen={} s0={} after_ms={}",
        relay_gen, gen, s0, after_ms
    )
}

/// The `/stream` line of a position resync dropped because a skip mark arrived in the
/// window (D-11).
fn resync_cancelled_line(relay_gen: u64, gen: u64) -> String {
    format!(
        "[spoton/unified] /stream: relay start resync cancelled (late skip) relay_gen={} gen={}",
        relay_gen, gen
    )
}

/// D-11 (GH #236/#237): the takeover line. Since the M15 generation takeover this is the normal
/// path of every skip (the old relay is still alive when the next GET arrives), so it is INFO.
fn relay_takeover_line(old_relay_gen: u64, new_relay_gen: u64) -> String {
    format!(
        "[spoton/unified] /stream: relay_active was true - taking over relay_gen {} -> {} (old relay likely stale)",
        old_relay_gen, new_relay_gen
    )
}

/// D-11 (GH #237): the `/stream` GET line with the monotonic ms (the origin of `diag_mono_ms`,
/// the same as the D-04 lines) and the claimed relay generation, plus (96.4-09 IN-03) the ms of the
/// arrival of the request: the line itself is written after the Spirc wait (up to 5 s) and the relay
/// claim, so for the arrival against `/control/next` read `arrived_mono_ms`. The prefix is read by
/// extract-run, skip95_eval and the resume-reopen rule: keep it.
fn get_received_line(mono_ms: u64, relay_gen: u64, arrived_mono_ms: u64) -> String {
    format!(
        "[spoton/unified] /stream: GET request received mono_ms={} relay_gen={} arrived_mono_ms={}",
        mono_ms, relay_gen, arrived_mono_ms
    )
}

/// 96.4-09 IN-03 (GH #236): a GET answered 503 because Spirc stayed inactive after the wait. The line
/// does not start with `GET request received`: extract-run, skip95_eval and the resume-reopen rule read
/// that as a stream opening. `arrived_mono_ms` is when the request came in, before the Spirc wait.
fn get_refused_line(arrived_mono_ms: u64, waited_ms: u64) -> String {
    format!(
        "[spoton/unified] /stream: GET refused 503 (Spirc not active) arrived_mono_ms={} waited_ms={}",
        arrived_mono_ms, waited_ms
    )
}

/// D-10 (98-09): a `/stream` GET that arrives while the session is paused waits for audio that
/// only the resume brings; the line says so once per GET.
fn relay_waiting_paused_line() -> String {
    "[spoton/unified] /stream: relay waiting, session paused".to_string()
}

/// D-08 (98-09): one field of the version triple on the start line. Characters outside
/// `[0-9A-Za-z.+-]` are dropped, the value is cut at 32 characters, nothing left reads `unknown`.
fn version_field(raw: Option<&str>) -> String {
    let kept: String = raw
        .unwrap_or("")
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '+' | '-'))
        .take(32)
        .collect();
    if kept.is_empty() {
        "unknown".to_string()
    } else {
        kept
    }
}

/// 101-05 D-10 (GH #247): the upper bound (in 100 ms steps) of the /stream wait for Spirc. A device
/// known deselected (the honest `stop inactive` was forwarded) with no pull-back armed will not
/// become active by waiting, so the GET is answered at once (0); with a pull-back armed inside
/// TRANSFER_PLAY_WINDOW (101-08 A2-WR-01: an expired arm counts as none), or a device
/// that was never deselected (startup, session rebuild), the 5 s wait is unchanged (50).
fn stream_spirc_wait(deselected: bool, transfer_armed: bool) -> u32 {
    if deselected && !transfer_armed {
        0
    } else {
        50
    }
}

/// 101-05 D-10 (GH #247): the GET answered 503 at once because the device is known deselected. Same
/// form rules as `get_refused_line` (never `GET request received`); extract-run pins the literal.
fn deselected_refused_line(arrived_mono_ms: u64) -> String {
    format!(
        "[spoton/unified] /stream: device deselected - refused without Spirc wait arrived_mono_ms={}",
        arrived_mono_ms
    )
}

/// 101-05 D-10: what an event means for the "device known deselected" flag.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum DeselectEvent {
    /// A SessionDisconnected that is forwarded to LMS as the honest end (`stop inactive`).
    HonestEnd,
    /// SessionConnected / Playing / TrackChanged: the device is the active target again.
    Activated,
    /// `dispatch_transfer` armed the play of a pull-back. 101-08 A2-WR-01: keeps the flag; the
    /// fresh arm (TransferState::play_arm_fresh) is what lets a GET wait for the takeover.
    TransferArmed,
    Other,
}

/// 101-05 D-10: pure transition of the deselected flag.
fn deselected_after(event: DeselectEvent, current: bool) -> bool {
    match event {
        DeselectEvent::HonestEnd => true,
        DeselectEvent::Activated => false,
        DeselectEvent::TransferArmed | DeselectEvent::Other => current,
    }
}

/// 101-05 D-10: maps a dispatcher event. A SessionDisconnected held for an AP-drop recovery
/// (`suppressed`) is not the honest end and leaves the flag alone.
fn deselect_event(event: &PlayerEvent, suppressed: bool) -> DeselectEvent {
    match event {
        PlayerEvent::SessionDisconnected { .. } if !suppressed => DeselectEvent::HonestEnd,
        PlayerEvent::SessionConnected { .. }
        | PlayerEvent::Playing { .. }
        | PlayerEvent::TrackChanged { .. } => DeselectEvent::Activated,
        _ => DeselectEvent::Other,
    }
}

/// D-11 (GH #237): the sink's track generation line with the monotonic ms and the bytes the
/// relay sent for the old track (PCM; 0 in OGG mode, where the relay does not count).
/// 101-07 D-12 (GH #236): `old_track_bytes` counts forwarded bytes only; `dropped_bytes` at
/// the end carries the PCM bytes the sink held back after a skip (prefix unchanged).
///
/// 101.1-06 (D-02, D-13): `credit` is what the boundary itself granted (the PCM-Next skip
/// credit: the frames that leave at once, 98-11 A1-IN-1), None for no grant. The line is written after that decision, so it keeps one
/// line per boundary; `mono_ms` and `lead` are read at the boundary, before the grant.
fn track_generation_line(
    old_gen: u64,
    new_gen: u64,
    mono_ms: u64,
    old_track_bytes: u64,
    dropped_bytes: u64,
    lead: Option<u64>,
    credit: Option<u64>,
) -> String {
    format!(
        "[spoton/unified] Connect track generation {} -> {} mono_ms={} old_track_bytes={} dropped_bytes={}{}",
        old_gen, new_gen, mono_ms, old_track_bytes, dropped_bytes, lead_credit_suffix(lead, credit)
    )
}

/// 101.1-03 (D-13): the end of a serial change or track generation line, the lead the player
/// holds there (None: unknown) and that no credit was granted by the line itself.
fn lead_suffix(lead: Option<u64>) -> String {
    lead_credit_suffix(lead, None)
}

/// 101.1-06 (D-02, D-13): `lead_suffix` with the credit the line's own boundary granted
/// (frames; None: `credit=none`).
fn lead_credit_suffix(lead: Option<u64>, credit: Option<u64>) -> String {
    let credit = credit.map_or_else(|| "none".to_string(), |frames| frames.to_string());
    match lead {
        Some(frames) => format!(" lead={}ms credit={}", frames.saturating_mul(1000) / u64::from(SAMPLE_RATE), credit),
        None => format!(" lead=unknown credit={credit}"),
    }
}

/// 101.1-03 (D-13): the OGG serial change line; the text up to `timeline` is the one of phase
/// 95 and 101, the lead follows it.
fn ogg_serial_change_line(old: u32, new: u32, lead: Option<u64>) -> String {
    format!(
        "[spoton/unified] OGG serial change: {} -> {} \u{2014} continuing rate-limiter timeline{}",
        old,
        new,
        lead_suffix(lead)
    )
}

/// 101-07 D-12 (GH #236): true when the PCM sink holds back a chunk because it is the old
/// title: PCM, a skip mark is active and the track generation has not changed since the mark.
/// OGG never (the relay's serial filter does that), no mark never, after the change never.
/// Bounded by the mark itself (`SKIP_ARM_TTL`).
fn pcm_drop_old_title(mark_active: bool, generation_changed: bool, is_pcm: bool) -> bool {
    is_pcm && mark_active && !generation_changed
}

/// 101-07 D-12 (GH #236): the drop line, once per skip, with the held-back bytes and the mark
/// generation.
fn pcm_drop_line(bytes: u64, gen: u64) -> String {
    format!("[spoton/unified] /stream: pcm old-title bytes dropped bytes={} gen={}", bytes, gen)
}

/// D-11 (GH #237): the effective settings at daemon start (what the daemon runs with after
/// every default and override, not what the plugin meant to send).
fn start_settings_line(
    passthrough: bool,
    bitrate_kbps: u32,
    normalisation: bool,
    device_name: &str,
    plugin: &str,
    helper: &str,
    fork: &str,
) -> String {
    // 98-11 (A1-IN-4): the name is printed right before the version triple; it must not close its
    // own quotes or start a new line.
    let device_name: String = device_name
        .chars()
        .map(|c| match c {
            '"' => '\'',
            c if c.is_control() => ' ',
            c => c,
        })
        .collect();
    format!(
        "[spoton/unified] effective settings: passthrough={} bitrate={} normalisation={} device_name=\"{}\" plugin={} helper={} fork={}",
        passthrough,
        bitrate_kbps,
        if normalisation { "on" } else { "off" },
        device_name,
        plugin,
        helper,
        fork
    )
}

/// 101-08 A2-CR-01 (D-13): the INFO line of an applied refund for dropped old-serial pages.
fn skip_refund_line(gen: u64, frames: u64, total: u64) -> String {
    format!(
        "[spoton/unified] skip refund: {} frames ({}ms) of dropped old-serial pages gen={} refund_total={}",
        frames,
        frames * 1000 / u64::from(SAMPLE_RATE),
        gen,
        total
    )
}

/// 98-11 (A1-WR-1): the frames that leave unpaced at a skip credit write,
/// `elapsed + credit_frames - timeline`. That is the cap (`BURST_CREDIT_FRAMES`) while
/// `credit_frames` is above 0, and the whole gap `elapsed - timeline` (the cap or more) when it
/// is 0. `credit_frames` itself is the pacing offset between sink timeline and wall time.
fn skip_due_frames(credit_frames: u64, timeline: u128, elapsed: u128) -> u64 {
    let due = elapsed.saturating_add(u128::from(credit_frames)).saturating_sub(timeline);
    u64::try_from(due).unwrap_or(u64::MAX)
}

/// The INFO line of a granted skip-driven credit (95-10, L5). Diagnostic only, pinned by
/// `skip95_onset_l5_credit_line_is_pinned`; no acceptance reads it. 98-11 (A1-WR-1): the
/// sentence names what leaves at this write (`skip_due_frames`); `credit_frames=` is the raw
/// field the sink re-based to this write (it can be 0 or above the cap, 98-10 D-12). The line
/// ends with its inputs (`timeline` = the sink's pacing timeline at the write, `elapsed` =
/// frames of wall time since the pacing clock began). The prefix up to `burst credit ` is what
/// extract-run matches.
fn skip_credit_line(gen: u64, serial: u32, credit_frames: u64, timeline: u128, elapsed: u128) -> String {
    let due = skip_due_frames(credit_frames, timeline, elapsed);
    format!(
        "[spoton/unified] skip-driven relay start: burst credit {} frames ({}ms) for the new serial {} gen={} credit_frames={} timeline={} elapsed={}",
        due,
        due.saturating_mul(1000) / u64::from(SAMPLE_RATE),
        serial,
        gen,
        credit_frames,
        timeline,
        elapsed
    )
}

// -------------------------------------------------------------------------
// UnifiedHttpStreamSink — rate-limited PCM sink for Connect path
// -------------------------------------------------------------------------
//
// The only Connect sink. (It started as a reimplementation of connect.rs'
// HttpStreamSink, which was dead for a long time and was removed in quick
// 261109-ath.) It paces at 1x since start() with no hold-back, never blocks the
// librespot player thread (GH #202) and hands chunks to the /stream relay.

/// D-10 / Fable decision 2 item 2: where the time of a reload goes. One DEBUG line per
/// sink start() / OGG serial change:
/// `reload timing: headers at +X ms, first audio page at +Y ms, parked Z ms`,
/// X = first header page written, Y = first audio page written (both measured from the
/// start()/serial-change instant), Z = time the player thread spent in the pacing sleep
/// before Y. Observation only: no behaviour change.
struct ReloadTiming {
    since: Instant,
    headers_at: Option<Duration>,
    parked: Duration,
    done: bool,
}

impl ReloadTiming {
    fn new(since: Instant) -> Self {
        Self { since, headers_at: None, parked: Duration::ZERO, done: false }
    }

    /// A new start()/serial change: measure from `at` again.
    fn restart(&mut self, at: Instant) {
        *self = Self::new(at);
    }

    /// First header page written after the restart (later ones are ignored).
    fn note_headers(&mut self, now: Instant) {
        if !self.done && self.headers_at.is_none() {
            self.headers_at = Some(now.saturating_duration_since(self.since));
        }
    }

    /// Time spent in the pacing sleep (counted until the first audio page is out).
    fn add_parked(&mut self, d: Duration) {
        if !self.done {
            self.parked += d;
        }
    }

    /// First audio page written: yields the line once per restart.
    fn finish(&mut self, now: Instant) -> Option<String> {
        if self.done {
            return None;
        }
        self.done = true;
        let headers = self
            .headers_at
            .map_or_else(|| "n/a".to_owned(), |d| d.as_millis().to_string());
        Some(format!(
            "[spoton/unified] reload timing: headers at +{headers} ms, first audio page at +{} ms, parked {} ms",
            now.saturating_duration_since(self.since).as_millis(),
            self.parked.as_millis()
        ))
    }
}

struct UnifiedHttpStreamSink {
    pcm_tx: mpsc::Sender<Bytes>,
    #[allow(dead_code)]
    flush_tx: watch::Sender<u64>,
    track_gen: Arc<AtomicU64>,
    last_track_gen: u64,
    began_at: Instant,
    frames_consumed: u64,
    // Phase 43 (D-03): shared with the /stream HTTP handler so buffered OGG BOS +
    // Vorbis header pages can be replayed after the handler drains stale chunks
    // from the main channel on each new connection.
    ogg_header_buf: Arc<std::sync::Mutex<Vec<Bytes>>>,
    ogg_header_serial: Arc<AtomicU32>,
    ogg_headers_complete: Arc<AtomicBool>,
    // True while we are still buffering header pages for the current track.
    // Only meaningful when `passthrough` is true; cleared on the first audio page.
    collecting_headers: bool,
    passthrough: bool,
    // Phase 44 fix: granule_position offset captured on the first audio page after
    // each start(). On pause/resume librespot re-sends OGG from the resume position,
    // so granule_position is already deep into the track. Without subtracting this
    // offset, the rate-limiting formula would sleep for the entire track prefix.
    // -1 = sentinel meaning "not yet captured".
    granule_offset: i64,
    // Phase 44 fix: OGG serial number of the current logical bitstream.
    // Gapless Connect transitions can change this without stop()/start().
    ogg_serial: u32,
    // Continuous OGG timeline across serial changes. Librespot may stream
    // gapless track transitions without calling stop()/start(), while OGG
    // granule positions reset per logical bitstream. Keep a synthetic
    // cumulative frame count so the rate-limiter does not add a fresh
    // buffer-latency gap at every track boundary.
    ogg_track_base_frames: u128,
    ogg_timeline_frames: u128,
    // GH #202: set by the sink when it had to drop a chunk because nobody reads
    // pcm_rx; consumed by the /stream relay, which then discards the stale backlog.
    overflow: Arc<AtomicBool>,
    // GH #202: chunks dropped on a full channel since the sink was opened.
    dropped: u64,
    // Rate-limited WARN bookkeeping for the drop counter.
    dropped_since_log: u64,
    last_drop_log: Option<Instant>,
    // Chunks dropped since the channel last accepted one (for the recovery INFO).
    drops_in_episode: u64,
    // Quick 261109-f4r (C): relay -> sink "fresh relay start" signal and the credit it may buy.
    burst: Arc<BurstArm>,
    // Frames of credit in force since the last start()/stop() (0 = none). A start credit sets
    // BURST_CREDIT_FRAMES; a skip credit (95-10 L5) re-bases it to the
    // write (timeline + BURST_CREDIT_FRAMES - elapsed, so it can be 0 or above the constant); a
    // resume top-up sets the top-up (101.1-03). 98-10 (95-10 IN-04): it is not the constant.
    credit_frames: u64,
    // 101-08 A2-CR-01 (D-13): lead given back for old-serial pages the relay dropped after a
    // skip on the same connection (Previous as a seek). Separate from credit_frames so rule (c)
    // stays as it was; zeroed by start(), stop() and a skip credit.
    refund_frames: u64,
    // The mark generation whose refund budget is open and what it has used of it.
    refund_gen: u64,
    refund_gen_used: u64,
    // Rule (b) bound; a field only so tests can shrink it (production: BURST_FRESH_WINDOW).
    burst_fresh_window: Duration,
    // 95-10 (L5) rule (f): the last mark generation that bought a skip credit (0 = none).
    // Mark generations only grow, so start()/stop() keep it.
    skip_credit_gen: u64,
    // D-10: reload timing line state (see ReloadTiming).
    reload_timing: ReloadTiming,
    // 101-07 D-12 (GH #236): the skip mark the /control handler arms (shared, read only here).
    skip_mark: Arc<SkipMark>,
    // Mark generation of the current drop episode (0 = none) and its held-back bytes.
    pcm_drop_gen: u64,
    pcm_drop_episode_bytes: u64,
    // Held-back bytes since the last generation boundary (the generation line's dropped_bytes).
    pcm_dropped_since_gen: u64,
    // Drop lines written since the sink was opened and the last one (what the cells read).
    pcm_drop_lines_logged: u64,
    last_pcm_drop_line: Option<String>,
    // 101.1-03 (D-01, D-13): the lead model across stop()/start(), see `current_lead`.
    lead_known: bool,
    lead_carry_frames: u64,
    pacing_timeline_frames: u128,
    lead_at_stop: Option<u64>,
    // 101.1-07 (A1-WR-01): serial and granule of the last audio page, kept across stop()/start()
    // so the first page after a resume of the same stream is on the pacing timeline.
    ogg_last_audio: Option<(u32, i64)>,
    // 101.1-07 (A1-WR-04): when the open credit was a skip credit (the PCM Next boundary or a
    // skip-driven relay start); a plain arm shortly after it is the skip's own new GET.
    skip_credit_at: Option<Instant>,
    // 101.1-07 (A1-WR-03): `SkipMark::lead_epoch` at the stop() that read `lead_at_stop`.
    stop_epoch: u64,
    resume_pending: Option<u64>,
    // 101.1-08 (repair): the lag of the `/control/play` this start() answers (an LMS-side resume),
    // measured from its receipt to began_at (WR-01); NoStamp for every other start.
    resume_lag: ResumeLag,
    topup_held: Option<u64>,
    resume_line_due: bool,
    resume_none_reason: Option<&'static str>,
    stopped: bool,
    last_resume_line: Option<String>,
    // 101.1-03 (D-13): the part of the sink's lead a skip flushed (see `grant_skip_credit`), and
    // the last OGG serial change line (what the cells read).
    // 101.1-07 (A1-WR-02): signed, the sink may be behind wall time at the re-base point.
    lead_origin_frames: i128,
    last_serial_change_line: Option<String>,
    // 101.1-06 (D-02): a PCM generation boundary whose skip credit is not decided yet (the old
    // title's drop episode may still be open), the skip credit lines written since the sink
    // was opened and the last track generation line (what the cells read).
    pcm_next_pending: bool,
    skip_credit_lines: u64,
    last_generation_line: Option<String>,
    // 98-11 (A1-WR-1): the last skip credit line, kept so a test can read what the sink printed.
    last_skip_credit_line: Option<String>,
}

impl UnifiedHttpStreamSink {
    #[allow(clippy::too_many_arguments)]
    fn new(
        _device: Option<String>,
        format: AudioFormat,
        pcm_tx: mpsc::Sender<Bytes>,
        flush_tx: watch::Sender<u64>,
        track_gen: Arc<AtomicU64>,
        // Inert since quick 261109-ath: the CON-14 hold-back is gone (see write()).
        // The parameter stays so `--buffer-latency-ms` keeps parsing end to end.
        _buffer_latency_ms: u64,
        ogg_header_buf: Arc<std::sync::Mutex<Vec<Bytes>>>,
        ogg_header_serial: Arc<AtomicU32>,
        ogg_headers_complete: Arc<AtomicBool>,
        overflow: Arc<AtomicBool>,
        burst: Arc<BurstArm>,
        skip_mark: Arc<SkipMark>,
        passthrough: bool,
    ) -> Self {
        if format != AudioFormat::S16 {
            panic!(
                "UnifiedHttpStreamSink: only AudioFormat::S16 supported, got {:?}",
                format
            );
        }
        Self {
            pcm_tx,
            flush_tx,
            last_track_gen: track_gen.load(Ordering::Acquire),
            track_gen,
            began_at: Instant::now(),
            frames_consumed: 0,
            ogg_header_buf,
            ogg_header_serial,
            ogg_headers_complete,
            collecting_headers: passthrough,
            passthrough,
            granule_offset: -1,
            ogg_serial: 0,
            ogg_track_base_frames: 0,
            ogg_timeline_frames: 0,
            overflow,
            dropped: 0,
            dropped_since_log: 0,
            last_drop_log: None,
            drops_in_episode: 0,
            burst,
            credit_frames: 0,
            refund_frames: 0,
            refund_gen: 0,
            refund_gen_used: 0,
            burst_fresh_window: BURST_FRESH_WINDOW,
            skip_credit_gen: 0,
            reload_timing: ReloadTiming::new(Instant::now()),
            skip_mark,
            pcm_drop_gen: 0,
            pcm_drop_episode_bytes: 0,
            pcm_dropped_since_gen: 0,
            pcm_drop_lines_logged: 0,
            last_pcm_drop_line: None,
            lead_known: false,
            lead_carry_frames: 0,
            pacing_timeline_frames: 0,
            lead_at_stop: None,
            ogg_last_audio: None,
            skip_credit_at: None,
            stop_epoch: 0,
            resume_pending: None,
            resume_lag: ResumeLag::NoStamp,
            topup_held: None,
            resume_line_due: false,
            resume_none_reason: None,
            stopped: false,
            last_resume_line: None,
            lead_origin_frames: 0,
            last_serial_change_line: None,
            pcm_next_pending: false,
            skip_credit_lines: 0,
            last_generation_line: None,
            last_skip_credit_line: None,
        }
    }

    /// 101-07 D-12 (GH #236): whether this PCM chunk is held back (see `pcm_drop_old_title`).
    /// 101-08 A2-CR-02: the hold-back ends at the first title landing after the mark's dispatch
    /// (`SkipMark::hold_state`), not at a generation change the sink observes: a skip while
    /// paused, a Previous as a seek and a same-id Next keep the wanted title.
    fn pcm_drop_due(&mut self, now: Instant) -> bool {
        let mark = self.skip_mark.hold_state(now);
        let Some((gen, landed)) = mark else {
            self.finish_pcm_drop();
            return false;
        };
        if gen != self.pcm_drop_gen {
            self.finish_pcm_drop();
            self.pcm_drop_gen = gen;
        }
        // 101-08 RR1-IN-A2-5: a landing without a generation boundary (Previous as a seek,
        // same-id Next) ends the drop episode here, not at the first write after the TTL.
        if landed {
            self.finish_pcm_drop();
        }
        pcm_drop_old_title(true, landed, !self.passthrough)
    }

    /// Ends the current drop episode: the drop line once, if anything was held back.
    fn finish_pcm_drop(&mut self) {
        if self.pcm_drop_episode_bytes == 0 {
            return;
        }
        let line = pcm_drop_line(self.pcm_drop_episode_bytes, self.pcm_drop_gen);
        log::info!("{line}");
        self.pcm_drop_lines_logged += 1;
        self.last_pcm_drop_line = Some(line);
        self.pcm_drop_episode_bytes = 0;
    }

    /// Quick 261109-f4r (C): called right before the 1x pacing of an AUDIO write (an OGG chunk
    /// holding an audio page, or a PCM packet). Consumes the relay's arm (see the rules above
    /// `BURST_THRESHOLD_FRAMES`) at the first audio write after it, and grants the one-off lead
    /// iff the sink has none yet and its timeline is still fresh. `audio_serial` is the serial
    /// of the last audio page of an OGG write (None for PCM), `timeline_frames` the timeline
    /// the write is paced on; both serve the skip arm of 95-10 (L5) only.
    fn maybe_grant_credit(&mut self, audio_serial: Option<u32>, timeline_frames: u128) {
        // 101.1-03 (D-01): the timeline the active mode paces on (PCM frames_consumed, OGG
        // ogg_timeline_frames), so the lead model needs no mode branch.
        self.pacing_timeline_frames = timeline_frames;
        // 101-08 A2-CR-01 (D-13): a refund report of the relay first, whatever follows.
        if let Some((gen, frames)) = self.burst.take_skip_refund() {
            self.apply_skip_refund(gen, frames);
            // 101.1-03 (D-01): an open top-up gives way to the refund, the sum stays in the cap.
            if let Some(held) = self.topup_held {
                self.credit_frames = self
                    .credit_frames
                    .min(BURST_CREDIT_FRAMES.saturating_sub(held.saturating_add(self.refund_frames)));
            }
        }
        // 95-10 (L5) rule (d): audio of the pre-skip serial leaves a skip arm pending.
        if self.burst.held_for(audio_serial, SKIP_ARM_TTL) {
            // 101.1-03 (Pitfall 5): the decision is retried at every write until the first non-held
            // one; held past BURST_FRESH_WINDOW after start() it ends with reason=held.
            self.expire_held_resume();
            return;
        }
        // Consumed whatever the verdict, so a mid-track arm cannot linger for a later restart.
        let Some(skip) = self.burst.take(BURST_ARM_MAX_AGE) else {
            // 101.1-03 (D-01, D-02): no relay start came with this resume, so the top-up (or the
            // reason there is none) is decided here.
            self.decide_resume_topup();
            return;
        };
        // A consumed arm (fresh or skip) always wins over a top-up (rule g).
        // 101.1-07 (A1-CR-01): a top-up granted at an earlier write is remembered, a plain arm
        // after it (LMS re-opened /stream for the resume) replaces it.
        let was_topup = self.topup_held.is_some();
        // 101.1-07 (RR1-WR-01): the pages the relay start kept were already queued behind the
        // top-up; they are part of what the new connection holds.
        let kept = self.burst.take_kept_frames();
        self.resume_pending = None;
        self.topup_held = None;
        self.grant_arm_credit(skip, audio_serial, timeline_frames, was_topup, kept);
        if self.resume_line_due {
            self.resume_line_due = false;
            self.resume_none_reason = None;
            let lead = self.lead_known.then(|| self.planned_lead());
            self.write_resume_line(None, "arm", lead, ResumeLag::NoStamp);
        }
    }

    /// The credit of a consumed relay arm: the skip credit of 95-10 (L5), or the session start /
    /// resume credit of rules (b) and (c). Unchanged by 101.1-03 apart from the lead model.
    fn grant_arm_credit(
        &mut self,
        skip: Option<(u64, u32)>,
        audio_serial: Option<u32>,
        timeline_frames: u128,
        was_topup: bool,
        kept: u64,
    ) {
        if let Some((gen, _s0)) = skip {
            if let Some(serial) = audio_serial {
                self.grant_skip_credit(gen, serial, timeline_frames);
            }
            return;
        }
        if self.credit_frames != 0 {
            if was_topup && !self.resume_window_over() {
                // 101.1-07 (A1-CR-01): LMS answered the resume with a new /stream GET after the
                // first write took its top-up. The new GET flushed the player, so the arm gets
                // what it got before 101.1-03 (the full credit, never above the cap) and the
                // top-up gives way; the model starts again at this write.
                self.rebase_to_cap(timeline_frames, kept);
                self.burst.note_fresh_credit();
                let lead = Some(self.planned_lead());
                // 101.1-07 (RR2-IN-02): the line prints what the arm added (the cap minus the kept
                // frames) and the kept frames themselves, so a rig log shows whether they were counted.
                let kept = kept.min(BURST_CREDIT_FRAMES);
                let line = resume_line(Some(BURST_CREDIT_FRAMES - kept), "arm_after_topup", lead, self.lead_at_stop, ResumeLag::NoStamp);
                let line = format!("{line} kept={}ms", kept * 1000 / u64::from(SAMPLE_RATE));
                log::info!("{line}");
                self.last_resume_line = Some(line);
                return;
            }
            if self.skip_credit_at.take().is_some_and(|at| at.elapsed() <= self.burst_fresh_window) {
                // 101.1-07 (A1-WR-04): the plain relay start of the skip itself (PCM Next: no old
                // title write came between LMS's new GET and the landing). It re-bases the credit
                // of the same generation to this write, no second grant is counted, and the
                // model stays.
                self.rebase_to_cap(timeline_frames, kept);
                return;
            }
            // 101.1-03 (D-01): a relay start inside a start() that already holds its credit is a
            // new GET; what the model counted went with the old connection.
            self.lead_known = false;
            return;
        }
        let age = self.began_at.elapsed();
        if age > self.burst_fresh_window {
            log::debug!(
                "[spoton/unified] fresh-relay credit not granted: sink timeline is {}ms old (mid-track relay restart)",
                age.as_millis()
            );
            // 101.1-03 (D-01): the new GET flushed what the model counted; the lead is unknown
            // until the next credit.
            self.lead_known = false;
            return;
        }
        self.credit_frames = BURST_CREDIT_FRAMES;
        // 101.1-03 (D-01): a new GET flushed the player, the credit alone is its lead.
        self.lead_carry_frames = 0;
        self.lead_origin_frames = 0;
        self.lead_known = true;
        // GH #236 (late skip): this relay start is a session start or a resume, not held.
        self.burst.note_fresh_credit();
        log::info!(
            "[spoton/unified] fresh relay start on a fresh sink timeline ({}ms old): burst credit {} frames ({}ms)",
            age.as_millis(),
            BURST_CREDIT_FRAMES,
            BURST_CREDIT_FRAMES * 1000 / u64::from(SAMPLE_RATE)
        );
    }

    /// 101.1-07 (A1-CR-01): re-bases the open credit to THIS write: from here the sink may run
    /// exactly BURST_CREDIT_FRAMES ahead of wall time, whatever it was ahead before (a new GET
    /// flushed the player). The model starts again at this write, so it reads the cap.
    ///
    /// 101.1-07 (RR1-WR-01): `kept` are the frames the relay start kept and served from the queue
    /// (OGG; PCM drains everything and passes 0). They already sit in the new connection, so the
    /// arm's credit is the cap MINUS them and the model carries them: the connection holds the cap,
    /// not the cap plus the top-up pages.
    fn rebase_to_cap(&mut self, timeline_frames: u128, kept: u64) {
        let kept = kept.min(BURST_CREDIT_FRAMES);
        let elapsed_frames =
            self.began_at.elapsed().as_nanos() * u128::from(SAMPLE_RATE) / 1_000_000_000u128;
        let credit = timeline_frames
            .saturating_add(u128::from(BURST_CREDIT_FRAMES - kept))
            .saturating_sub(elapsed_frames);
        self.credit_frames = u64::try_from(credit).unwrap_or(u64::MAX);
        self.refund_frames = 0;
        self.lead_carry_frames = kept;
        self.lead_origin_frames = signed_origin(timeline_frames, elapsed_frames);
        self.lead_known = true;
    }

    /// 101.1-03 (D-01): the lead the player holds right now, frames, from the model of
    /// `model_lead`. None while no grant has established it (a session start, a mid-track relay
    /// restart): such a lead grants nothing.
    fn current_lead(&self) -> Option<u64> {
        if !self.lead_known {
            return None;
        }
        let elapsed_frames =
            self.began_at.elapsed().as_nanos() * u128::from(SAMPLE_RATE) / 1_000_000_000u128;
        Some(model_lead(
            self.lead_carry_frames,
            self.pacing_timeline_frames,
            elapsed_frames,
            self.lead_origin_frames,
        ))
    }

    /// 101.1-03 (D-13): the lead the open credits establish, held + credit + refund.
    fn planned_lead(&self) -> u64 {
        let planned = i128::from(self.lead_carry_frames)
            + i128::from(self.credit_frames)
            + i128::from(self.refund_frames)
            - self.lead_origin_frames;
        u64::try_from(planned.max(0)).unwrap_or(u64::MAX)
    }

    /// 101.1-03 (Pitfall 5): true once the sink timeline is older than BURST_FRESH_WINDOW.
    fn resume_window_over(&self) -> bool {
        self.began_at.elapsed() > self.burst_fresh_window
    }

    /// 101.1-03 (Pitfall 5): a resume whose writes stay held past the fresh window gets no top-up;
    /// the line says why, once.
    fn expire_held_resume(&mut self) {
        if !self.resume_line_due || !self.resume_window_over() {
            return;
        }
        self.resume_line_due = false;
        self.resume_pending = None;
        self.resume_none_reason = None;
        let lead = self.current_lead();
        self.write_resume_line(None, "held", lead, ResumeLag::NoStamp);
    }

    /// 101.1-03 (D-13): writes the resume line once and keeps it for the cells.
    fn write_resume_line(&mut self, credit: Option<u64>, reason: &str, lead: Option<u64>, lag: ResumeLag) {
        let line = resume_line(credit, reason, lead, self.lead_at_stop, lag);
        log::info!("{line}");
        self.last_resume_line = Some(line);
    }

    /// 101.1-03 (D-01, D-02): the first write after a start() that followed a stop() and brought
    /// no relay arm. With a pause flag and a known lead at stop it grants the one-off top-up of
    /// `resume_topup`; otherwise it writes the reason there is none. Never calls
    /// `note_fresh_credit`: a top-up is no relay start.
    fn decide_resume_topup(&mut self) {
        if !self.resume_line_due {
            return;
        }
        self.resume_line_due = false;
        let Some(b_stop) = self.resume_pending.take() else {
            let reason = self.resume_none_reason.take().unwrap_or("no_model");
            let lead = self.current_lead();
            self.write_resume_line(None, reason, lead, ResumeLag::NoStamp);
            return;
        };
        self.resume_none_reason = None;
        if self.credit_frames != 0 {
            let lead = Some(self.planned_lead());
            self.write_resume_line(None, "arm", lead, ResumeLag::NoStamp);
            return;
        }
        if self.resume_window_over() {
            let lead = self.current_lead();
            self.write_resume_line(None, "held", lead, ResumeLag::NoStamp);
            return;
        }
        // check 1, WARNING 5: a refund applied first in this function counts against the cap.
        // 101.1-08 (repair): what the player played unfed between the unpause and this write.
        let lag = std::mem::replace(&mut self.resume_lag, ResumeLag::NoStamp);
        let (held, topup) = resume_topup_lag(b_stop, RESUME_DRAIN_EST_FRAMES, lag.frames(), self.refund_frames);
        self.lead_carry_frames = held;
        self.lead_origin_frames = 0;
        self.lead_known = true;
        if topup == 0 {
            let lead = Some(held.saturating_add(self.refund_frames));
            self.write_resume_line(None, "cap", lead, lag);
            return;
        }
        self.credit_frames = topup;
        self.topup_held = Some(held);
        let lead = Some(held.saturating_add(topup).saturating_add(self.refund_frames));
        self.write_resume_line(Some(topup), "topup", lead, lag);
    }

    /// 101-08 A2-CR-01 (D-13): applies a relay refund report. A generation gets the skip credit
    /// or the refund, never both (a report of a generation that bought the skip credit is
    /// dropped; `grant_skip_credit` zeroes the refund); an older generation than the open budget
    /// is dropped; per generation at most SKIP_REFUND_CAP_FRAMES.
    fn apply_skip_refund(&mut self, gen: u64, frames: u64) {
        if gen <= self.skip_credit_gen || gen < self.refund_gen {
            log::debug!(
                "[spoton/unified] skip refund dropped: gen={} skip_credit_gen={} refund_gen={}",
                gen, self.skip_credit_gen, self.refund_gen
            );
            return;
        }
        if gen > self.refund_gen {
            self.refund_gen = gen;
            self.refund_gen_used = 0;
        }
        let add = frames.min(SKIP_REFUND_CAP_FRAMES.saturating_sub(self.refund_gen_used));
        if add == 0 {
            return;
        }
        self.refund_gen_used += add;
        self.refund_frames = self.refund_frames.saturating_add(add);
        log::info!("{}", skip_refund_line(gen, add, self.refund_frames));
    }

    /// 95-10 (L5) rules (e) and (f): the credit of a skip-driven relay start, at the first audio
    /// write of a serial other than the pre-skip one. After a skip LMS drops the old `/stream`
    /// and the player's buffer with it, so the lead the sink built before (start credit, pacing
    /// ahead of wall time) is gone and the new serial alone must fill the LMS start gate. The
    /// credit is therefore re-based to THIS write: from here the sink may run
    /// BURST_CREDIT_FRAMES ahead of wall time, the lead of a session start (slack from a slow
    /// load, the sink behind wall time, counts against it). 1x holds after it. The bound is
    /// "at most BURST" only while the sink is no more than BURST behind wall time: further
    /// behind, the credit is 0 and the sink first catches up to wall time at once, which
    /// releases more than BURST (less than before L5, but not "never more"; 98-10, 95-10 IN-04).
    /// Returns the frames due at this write (`skip_due_frames`), None when the mark generation
    /// already bought its credit.
    fn grant_skip_credit(&mut self, gen: u64, serial: u32, timeline_frames: u128) -> Option<u64> {
        if gen <= self.skip_credit_gen {
            log::debug!(
                "[spoton/unified] skip-driven relay start: no burst credit, mark generation {} already used",
                gen
            );
            // 101.1-03 (D-01): a skip-driven relay start is a new GET all the same.
            self.lead_known = false;
            return None;
        }
        self.skip_credit_gen = gen;
        self.skip_credit_at = Some(Instant::now());
        // 101.1-07 (RR1-IN-01): the skip credit replaces a held resume top-up (the skip flushed the
        // player); a stale one would send the skip's own plain arm into the late-arm branch.
        self.topup_held = None;
        let elapsed_frames =
            self.began_at.elapsed().as_nanos() * u128::from(SAMPLE_RATE) / 1_000_000_000u128;
        // expected(this write) = timeline - credit = elapsed - BURST_CREDIT_FRAMES.
        let credit = timeline_frames
            .saturating_add(u128::from(BURST_CREDIT_FRAMES))
            .saturating_sub(elapsed_frames);
        self.credit_frames = u64::try_from(credit).unwrap_or(u64::MAX);
        // 101-08 A2-CR-01 (D-13): the re-base above already holds the whole lead.
        self.refund_frames = 0;
        // 101.1-03 (D-01): a skip flushes the player; the re-based credit is its lead. The model
        // starts again at this write: what the sink was ahead of wall time here (timeline minus
        // elapsed) went with the old connection, so the model reads the cap after the skip burst
        // and not the pre-skip sink lead plus the cap.
        self.lead_carry_frames = 0;
        self.lead_origin_frames = signed_origin(timeline_frames, elapsed_frames);
        self.lead_known = true;
        self.skip_credit_lines += 1;
        let line = skip_credit_line(gen, serial, self.credit_frames, timeline_frames, elapsed_frames);
        log::info!("{line}");
        self.last_skip_credit_line = Some(line);
        Some(skip_due_frames(self.credit_frames, timeline_frames, elapsed_frames))
    }

    /// 101.1-06 (D-02, RESEARCH Pattern 3): the skip credit of a PCM Next, decided at the sink's
    /// track generation boundary (`write`), once per boundary. Returns the frames due at this
    /// write (`skip_due_frames`: the cap, or more when the sink was further behind wall time than
    /// the cap), or None.
    ///
    /// - Waits (the boundary stays pending) while the old title's PCM drop episode is open
    ///   (`pcm_drop_due`): no old-title byte is credited.
    /// - Closes without a grant when no skip mark is held (a natural advance, the mark's TTL
    ///   over), when the mark generation already bought a credit (`skip_credit_gen`: a second
    ///   boundary of the same generation, the OGG path included) or in OGG passthrough.
    /// - A Seeked landing never reaches here: it moves no track generation, so no boundary.
    ///   `hold_state` reports a landing for a Changed one (`advance_on_title_landing` counts both).
    fn take_pcm_next_credit(&mut self, now: Instant, timeline_frames: u128) -> Option<u64> {
        if !self.pcm_next_pending {
            return None;
        }
        if self.passthrough {
            self.pcm_next_pending = false;
            return None;
        }
        if self.pcm_drop_due(now) {
            return None;
        }
        self.pcm_next_pending = false;
        let (gen, landed) = self.skip_mark.hold_state(now)?;
        if !landed || gen <= self.skip_credit_gen {
            return None;
        }
        // PCM has no serial; 0 stands in for the line's `new serial` field.
        self.grant_skip_credit(gen, 0, timeline_frames)
    }

    /// Non-blocking hand-over of one chunk to the /stream relay (GH #202).
    ///
    /// Runs on the librespot player thread, so it must never wait for the reader:
    /// the old spin-on-Full loop froze Spirc (no pause, no Load, no Browse
    /// preemption) for as long as nobody read, 64 s of Send-Q fill plus the
    /// 256-slot channel after LMS stopped taking the stream. On `Full` the chunk
    /// is dropped, `overflow` tells the relay to discard the stale backlog when a
    /// reader returns (so it gets live audio, not a minute-old queue), and a
    /// rate-limited WARN carries the drop counter. 1x pacing is untouched, so the
    /// Spirc position stays honest. `Closed` (server gone) stays an error.
    fn push_live(&mut self, chunk: Bytes) -> SinkResult<()> {
        match self.pcm_tx.try_send(chunk) {
            Ok(()) => {
                if self.drops_in_episode > 0 {
                    log::info!(
                        "[spoton/unified] Connect sink: channel accepts chunks again after {} dropped (total {})",
                        self.drops_in_episode,
                        self.dropped
                    );
                    self.drops_in_episode = 0;
                }
                Ok(())
            }
            Err(tokio::sync::mpsc::error::TrySendError::Full(_)) => {
                self.dropped += 1;
                self.drops_in_episode += 1;
                self.dropped_since_log += 1;
                self.overflow.store(true, Ordering::Release);
                let now = Instant::now();
                let due = self
                    .last_drop_log
                    .map_or(true, |t| now.duration_since(t) >= Duration::from_secs(5));
                if due {
                    log::warn!(
                        "[spoton/unified] Connect sink: no reader on /stream, dropped {} chunks \
                         (total {})",
                        self.dropped_since_log,
                        self.dropped
                    );
                    self.dropped_since_log = 0;
                    self.last_drop_log = Some(now);
                }
                Ok(())
            }
            Err(tokio::sync::mpsc::error::TrySendError::Closed(_)) => Err(SinkError::OnWrite(
                "Unified HTTP stream server shut down".into(),
            )),
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn open(
        device: Option<String>,
        format: AudioFormat,
        pcm_tx: mpsc::Sender<Bytes>,
        flush_tx: watch::Sender<u64>,
        track_gen: Arc<AtomicU64>,
        buffer_latency_ms: u64,
        ogg_header_buf: Arc<std::sync::Mutex<Vec<Bytes>>>,
        ogg_header_serial: Arc<AtomicU32>,
        ogg_headers_complete: Arc<AtomicBool>,
        overflow: Arc<AtomicBool>,
        burst: Arc<BurstArm>,
        skip_mark: Arc<SkipMark>,
        passthrough: bool,
    ) -> Box<dyn Sink> {
        Box::new(Self::new(
            device,
            format,
            pcm_tx,
            flush_tx,
            track_gen,
            buffer_latency_ms,
            ogg_header_buf,
            ogg_header_serial,
            ogg_headers_complete,
            overflow,
            burst,
            skip_mark,
            passthrough,
        ))
    }
}

/// Bound of the relay's wait for the sink's OGG header pages at a new `/stream` GET
/// (quick 261109-f4r, D; was 3 s). See the call site.
const OGG_HEADER_WAIT_SECS: u64 = 10;

/// Quick 261110-r38 (W2): how much audio, measured on granules behind the youngest queued
/// page of the snapshot serial, a new `/stream` connection takes over from the backlog.
/// 98440 frames = 2.232 s, on purpose `BURST_CREDIT_FRAMES`:
/// - on a late reconnect the sink timeline is older than `BURST_FRESH_WINDOW`, so
///   `maybe_grant_credit` grants nothing and the kept backlog is the only lead the player
///   gets; 2.232 s is LMS's OGG output threshold plus one maximal page, so it still fills
///   the threshold at once;
/// - the #128 resync anchors the LMS clock on the LIVE position at relay start, so every
///   kept second older than live is a second of sound behind that clock; the cap bounds
///   that lag at 2.232 s plus at most one page (about 2.5 s).
/// Not `2 * BURST_CREDIT_FRAMES`: that is 4.46 s and would double the lag bound.
const RELAY_BACKLOG_MAX_FRAMES: u64 = BURST_CREDIT_FRAMES;

/// Discards everything queued on the Connect channel; returns the count.
fn drain_all(rx: &mut mpsc::Receiver<Bytes>) -> u64 {
    let mut n = 0u64;
    while rx.try_recv().is_ok() {
        n += 1;
    }
    n
}

/// GH #247 (rig sm247, 101-09 run 3): what the relay's seek flush does with the chunks queued
/// on the Connect channel. Returns how many it dropped.
///
/// The flush generation moves after the Seeked event's `seek` notify went out, so the relay
/// cannot tell chunks written before the seek from chunks written after it: for a seek to an
/// already downloaded position the queue by then holds the seek chunk and the first pages of
/// the new position.
/// - OGG passthrough: nothing is dropped. The seek travels in-band (the EOS page of the old
///   serial, then the identification and setup pages of the new one). Dropping the queue took
///   the new serial's headers away (the player decoded nothing from then on) or left a hole
///   right behind the seek. Nothing piles up here either: the sink paces at 1x and the relay
///   forwards within a poll, so the drain never saved more than a page of the old position.
/// - PCM: the queue is dropped, as before (there is no stream structure to break).
fn seek_flush_drain(rx: &mut mpsc::Receiver<Bytes>, passthrough: bool) -> u64 {
    if passthrough {
        return 0;
    }
    drain_all(rx)
}

/// 101-08 RR10-WR-A2-1: the `/stream` line of a seek flush (tools/uat/extract-run.pl prints it in
/// its own section). On a GET-first sm247 run `dropped_chunks=0` tells "fixed path exercised"
/// from "seek-first again".
fn seek_flush_line(relay_gen: u64, flush_gen: u64, dropped: u64) -> String {
    format!(
        "[spoton/unified] /stream: seek flush relay_gen={} flush_gen={} dropped_chunks={}",
        relay_gen, flush_gen, dropped
    )
}

/// The level of the seek flush line: INFO when chunks were dropped (a PCM relay lost audio, like
/// the other removers: overflow, skip filter, late hold, PCM drop), DEBUG when nothing was (OGG).
/// The rig runs with diagnosticMode 1 (`spoton=debug`), so both reach its helper log.
fn seek_flush_level(dropped: u64) -> log::Level {
    if dropped > 0 {
        log::Level::Info
    } else {
        log::Level::Debug
    }
}

/// One complete OGG page found inside a chunk (no CRC check, like the sink).
struct OggPageInfo {
    range: std::ops::Range<usize>,
    granule: i64,
    serial: u32,
    /// Header type bit 0x02: the first page of a logical stream.
    bos: bool,
    /// Header type bit 0x04: the last page of a logical stream.
    eos: bool,
}

/// 101-08 A2-CR-01 (D-13): true for the seek pseudo-page of librespot's passthrough decoder:
/// the page at `page` carries the end-of-stream bit and a later complete page of another serial
/// follows in the same chunk (the decoder writes one EOS packet with the next page's granule,
/// then the new serial's headers). Its audio is never charged nor refunded. A natural EOS page
/// (alone in its chunk) is not one.
fn ogg_is_seek_eos_page(chunk: &[u8], page: std::ops::Range<usize>, serial: u32) -> bool {
    chunk.get(page.start + 5).is_some_and(|f| f & 0x04 != 0)
        && chunk
            .get(page.end..)
            .is_some_and(|rest| ogg_pages(rest).iter().any(|p| p.serial != serial))
}

/// Walks the complete OGG pages of a chunk; stops at the first malformed or
/// truncated page. Same framing rules as `UnifiedHttpStreamSink::write`.
fn ogg_pages(chunk: &[u8]) -> Vec<OggPageInfo> {
    let mut pages = Vec::new();
    let mut pos = 0usize;
    while pos + 27 <= chunk.len() {
        if &chunk[pos..pos + 4] != b"OggS" {
            break;
        }
        let bos = chunk[pos + 5] & 0x02 != 0;
        let eos = chunk[pos + 5] & 0x04 != 0;
        let granule = i64::from_le_bytes(chunk[pos + 6..pos + 14].try_into().expect("8 bytes"));
        let serial = u32::from_le_bytes(chunk[pos + 14..pos + 18].try_into().expect("4 bytes"));
        let n_segments = chunk[pos + 26] as usize;
        if pos + 27 + n_segments > chunk.len() {
            break;
        }
        let body_size: usize = chunk[pos + 27..pos + 27 + n_segments]
            .iter()
            .map(|&b| b as usize)
            .sum();
        let end = pos + 27 + n_segments + body_size;
        if end > chunk.len() {
            break;
        }
        pages.push(OggPageInfo { range: pos..end, granule, serial, bos, eos });
        pos = end;
    }
    pages
}

/// Serial of the LAST complete OGG page in `chunk` (None for PCM / garbage).
fn last_ogg_serial(chunk: &[u8]) -> Option<u32> {
    ogg_pages(chunk).last().map(|p| p.serial)
}

// -------------------------------------------------------------------------
// Phase 95 D-04 (GH #236): serial evidence of the /stream relay opening
// -------------------------------------------------------------------------

/// Origin of the process-wide monotonic clock; set once at the start of `unified_http_server`.
static DIAG_ORIGIN: std::sync::OnceLock<Instant> = std::sync::OnceLock::new();

/// Process-wide monotonic millisecond clock shared by the three D-04 log lines. The unified
/// log stamps whole seconds only (FTC-10), so the order of a `/stream` GET and a `/control`
/// POST inside one second is read from this clock.
fn diag_mono_ms() -> u64 {
    DIAG_ORIGIN.get_or_init(Instant::now).elapsed().as_millis() as u64
}

/// Where the observed chunk came from.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum DiagSource {
    /// Audio kept from the relay-start backlog.
    Kept,
    /// Audio read live from the Connect channel.
    Live,
}

impl DiagSource {
    fn label(self) -> &'static str {
        match self {
            DiagSource::Kept => "kept",
            DiagSource::Live => "live",
        }
    }
}

/// One D-04 observation of the relay. The line texts carry serials, granules, counters and
/// clocks only (no account, device or session ids).
#[derive(Debug, PartialEq, Eq)]
enum RelayDiagEvent {
    /// The first audio page (granule != 0) the relay serves after its start.
    FirstAudio {
        relay_gen: u64,
        serial: u32,
        granule: i64,
        source: DiagSource,
        s0: u32,
        get_mono_ms: u64,
        start_mono_ms: u64,
        mono_ms: u64,
    },
    /// The served stream left the serial it started on (the old-track window ends here).
    LeftStartSerial {
        relay_gen: u64,
        from: u32,
        to: u32,
        s0_audio_pages: u64,
        s0_granule_span: i64,
        mono_ms: u64,
    },
}

impl RelayDiagEvent {
    fn line(&self) -> String {
        match self {
            RelayDiagEvent::FirstAudio {
                relay_gen,
                serial,
                granule,
                source,
                s0,
                get_mono_ms,
                start_mono_ms,
                mono_ms,
            } => format!(
                "[spoton/unified] /stream: first audio page after relay start relay_gen={} serial={} granule={} source={} s0={} get_mono_ms={} start_mono_ms={} mono_ms={}",
                relay_gen, serial, granule, source.label(), s0, get_mono_ms, start_mono_ms, mono_ms
            ),
            RelayDiagEvent::LeftStartSerial {
                relay_gen,
                from,
                to,
                s0_audio_pages,
                s0_granule_span,
                mono_ms,
            } => format!(
                "[spoton/unified] /stream: relay left start serial relay_gen={} from={} to={} s0_audio_pages={} s0_granule_span={} mono_ms={}",
                relay_gen, from, to, s0_audio_pages, s0_granule_span, mono_ms
            ),
        }
    }
}

/// The unified-log line for a received `/control/next` or `/control/prev` (None for every
/// other command). `mono_ms` is the receipt time on the `diag_mono_ms` clock, `sink_serial`
/// the sink's OGG serial read BEFORE the dispatch.
fn skip_received_line(
    cmd: &str,
    mono_ms: u64,
    sink_serial: u32,
    dispatched: bool,
    status: u16,
) -> Option<String> {
    match cmd {
        "next" | "prev" => Some(format!(
            "[spoton/unified] /control/{}: skip received mono_ms={} sink_serial={} dispatched={} status={}",
            cmd, mono_ms, sink_serial, u8::from(dispatched), status
        )),
        _ => None,
    }
}

/// Per-relay D-04 observer. Armed only for an OGG relay that started with a header
/// snapshot (`s0 != 0`); PCM and header-less relays never log. It watches and changes
/// nothing: no page is held, dropped or reordered.
struct RelayDiag {
    relay_gen: u64,
    s0: u32,
    get_mono_ms: u64,
    start_mono_ms: u64,
    first_done: bool,
    left_done: bool,
    s0_audio_pages: u64,
    s0_first_granule: Option<i64>,
    s0_last_granule: Option<i64>,
}

impl RelayDiag {
    fn new(relay_gen: u64, s0: u32, get_mono_ms: u64, start_mono_ms: u64) -> Self {
        RelayDiag {
            relay_gen,
            s0,
            get_mono_ms,
            start_mono_ms,
            first_done: false,
            left_done: false,
            s0_audio_pages: 0,
            s0_first_granule: None,
            s0_last_granule: None,
        }
    }

    fn armed(&self) -> bool {
        self.s0 != 0 && !(self.first_done && self.left_done)
    }

    /// Walks the complete pages of one forwarded chunk (the bounds-checked `ogg_pages`) and
    /// returns the events it triggers. Cheap once disarmed: one comparison, no allocation.
    fn observe(&mut self, chunk: &[u8], src: DiagSource, now_mono_ms: u64) -> Vec<RelayDiagEvent> {
        let mut events = Vec::new();
        if !self.armed() {
            return events;
        }
        for pg in ogg_pages(chunk) {
            if !self.first_done && pg.granule != 0 {
                self.first_done = true;
                events.push(RelayDiagEvent::FirstAudio {
                    relay_gen: self.relay_gen,
                    serial: pg.serial,
                    granule: pg.granule,
                    source: src,
                    s0: self.s0,
                    get_mono_ms: self.get_mono_ms,
                    start_mono_ms: self.start_mono_ms,
                    mono_ms: now_mono_ms,
                });
            }
            if !self.left_done {
                if pg.serial == self.s0 {
                    if pg.granule != 0 {
                        self.s0_audio_pages += 1;
                        if pg.granule > 0 {
                            self.s0_first_granule.get_or_insert(pg.granule);
                            self.s0_last_granule = Some(pg.granule);
                        }
                    }
                } else {
                    self.left_done = true;
                    let span = match (self.s0_first_granule, self.s0_last_granule) {
                        (Some(first), Some(last)) => last.saturating_sub(first),
                        _ => 0,
                    };
                    events.push(RelayDiagEvent::LeftStartSerial {
                        relay_gen: self.relay_gen,
                        from: self.s0,
                        to: pg.serial,
                        s0_audio_pages: self.s0_audio_pages,
                        s0_granule_span: span,
                        mono_ms: now_mono_ms,
                    });
                }
            }
            if !self.armed() {
                break;
            }
        }
        events
    }
}

/// What a NEW `/stream` connection takes over from the backlog the Connect channel
/// holds at relay start (review W-1).
///
/// With the 2 s hold-back gone, the sink has usually already queued the header chunk
/// AND the first audio page(s) by the time the GET is served (the GET lags `Playing`
/// by the LMS reaction time). A total drain would throw that audio away, so the
/// backlog is sorted instead of dropped:
///
/// - overflow flag set at relay start -> everything is stale (nobody was reading);
/// - PCM -> no way to tell stale from fresh: total drain, as before;
/// - OGG without a header snapshot -> keep every queued chunk in order. This is reached
///   (a) when the header wait timed out with fewer than two header pages of the current
///   serial (fresh daemon, slow session start: a header chunk can still sit in the queue and
///   must go out in order; quick 261109-f4r) and (b) at the early exit of the wait (the
///   current serial's headers are known absent: its queued audio is undecodable either way
///   until the next BOS, and keeping the queue never drops a following serial's header
///   chunk; quick 261110-r38);
/// - OGG with a header snapshot -> per PAGE: keep audio pages (granule != 0) of the
///   snapshot's serial; discard header pages (replayed from the snapshot, a second
///   BOS would only confuse the decoder), pages of any other serial (pre-seek audio
///   or the previous track) and trailing partial pages. Of those, only the pages from
///   the first one (granule > 0) that lies within `RELAY_BACKLOG_MAX_FRAMES` of the
///   youngest queued page OF THAT SERIAL onwards are kept (quick 261110-r38, W2): older
///   audio would play behind the LMS clock that the #128 resync sets to the live
///   position. Granule -1 continuation pages inside the window stay, earlier ones go;
///   pages of other serials never move the window.
///
/// Returns (pages kept, in order, to forward right after the header replay;
/// number of queued chunks that contributed nothing).
fn relay_start_backlog(
    rx: &mut mpsc::Receiver<Bytes>,
    overflow: &AtomicBool,
    passthrough: bool,
    header_snapshot: &[Bytes],
    drop_serial: Option<u32>,
) -> (Vec<Bytes>, u64) {
    // Clear the flag first: the drain below handles an earlier overflow, and a
    // `Full` during/after it just costs one extra relay pass (review I-1).
    let was_overflow = overflow.swap(false, Ordering::AcqRel);
    let mut pending: Vec<Bytes> = Vec::new();
    while let Ok(chunk) = rx.try_recv() {
        pending.push(chunk);
    }
    let snapshot_serial = header_snapshot
        .iter()
        .find_map(|p| ogg_pages(p).first().map(|pg| pg.serial));
    let serial = match (was_overflow, passthrough, snapshot_serial) {
        // Phase 95 D-95-03: a skip-driven start whose snapshot serial is the pre-skip serial
        // serves none of its queued pages; the snapshot is not replayed either (handler).
        // The pages of every other serial (the new track's header pair and the audio behind it
        // that the sink already queued) are kept in queue order, with no frame cap: the cap
        // below measures the old serial, which is gone.
        (false, true, Some(serial)) if drop_serial == Some(serial) => {
            // WR-01: what an armed start serves is what follows the LAST queued page of the
            // dropped serial. A page of any other serial BEFORE it is older than the dropped
            // serial (a tail no relay drained) and would reach the player without its BOS.
            // With no page of the dropped serial queued, serve from the first BOS page on.
            let pages: Vec<Vec<OggPageInfo>> = pending.iter().map(|c| ogg_pages(c)).collect();
            let last_drop = pages
                .iter()
                .enumerate()
                .flat_map(|(ci, ps)| {
                    ps.iter().enumerate().filter(|(_, p)| p.serial == serial).map(move |(pi, _)| (ci, pi))
                })
                .last();
            let first_keep = match last_drop {
                Some((ci, pi)) => Some((ci, pi + 1)),
                None => pages.iter().enumerate().find_map(|(ci, ps)| {
                    ps.iter().position(|p| p.bos).map(|pi| (ci, pi))
                }),
            };
            let mut kept: Vec<Bytes> = Vec::new();
            let mut discarded = 0u64;
            for (ci, chunk) in pending.iter().enumerate() {
                let ps = &pages[ci];
                let from = match first_keep {
                    Some((kc, _)) if ci > kc => Some(0),
                    Some((kc, kp)) if ci == kc => Some(kp),
                    _ => None,
                };
                match (from, ps.last()) {
                    (Some(f), Some(last)) if f < ps.len() => {
                        kept.push(chunk.slice(ps[f].range.start..last.range.end));
                    }
                    _ => discarded += 1,
                }
            }
            return (kept, discarded);
        }
        (false, true, Some(serial)) => serial,
        // Quick 261109-f4r (D), premise reworded in quick 261110-r38: OGG without a header
        // snapshot and without an overflow. Reached at a header-wait timeout with fewer than
        // two header pages of the current serial (the queue may still hold the header chunk,
        // which must go out in order) or at the early exit of the wait (headers known absent;
        // keeping the queue never drops a following serial's header chunk). Keep it all, in
        // order; there is no replay to duplicate and no serial to filter by.
        (false, true, None) => {
            return (pending, 0);
        }
        _ => return (Vec::new(), pending.len() as u64),
    };
    // W2: youngest granule > 0 of the snapshot serial over everything queued; pages of
    // other serials never take part. Without one there is no cap.
    let youngest = pending
        .iter()
        .flat_map(|c| ogg_pages(c))
        .filter(|pg| pg.serial == serial && pg.granule > 0)
        .map(|pg| pg.granule)
        .max();
    let cutoff: Option<i64> = youngest.map(|y| y.saturating_sub(RELAY_BACKLOG_MAX_FRAMES as i64));
    // Flips once, at the first page of `serial` with granule > 0 inside the window.
    let mut in_window = cutoff.is_none();
    let mut dropped_by_cap = 0u64;
    let mut kept: Vec<Bytes> = Vec::new();
    let mut discarded = 0u64;
    for chunk in pending {
        let mut chunk_kept = false;
        let mut run: Option<(usize, usize)> = None;
        for pg in ogg_pages(&chunk) {
            if !in_window && pg.serial == serial && pg.granule > 0 && Some(pg.granule) >= cutoff {
                in_window = true;
            }
            if !in_window && pg.serial == serial && pg.granule != 0 {
                dropped_by_cap += 1;
            }
            if in_window && pg.serial == serial && pg.granule != 0 {
                run = Some(match run {
                    Some((start, _)) => (start, pg.range.end),
                    None => (pg.range.start, pg.range.end),
                });
            } else if let Some((start, end)) = run.take() {
                kept.push(chunk.slice(start..end));
                chunk_kept = true;
            }
        }
        if let Some((start, end)) = run.take() {
            kept.push(chunk.slice(start..end));
            chunk_kept = true;
        }
        if !chunk_kept {
            discarded += 1;
        }
    }
    if dropped_by_cap > 0 {
        log::info!(
            "[spoton/unified] /stream: relay start dropped {} audio pages more than {} ms behind the newest queued page",
            dropped_by_cap,
            RELAY_BACKLOG_MAX_FRAMES * 1000 / u64::from(SAMPLE_RATE)
        );
    }
    (kept, discarded)
}

/// The relay's wait for the sink's OGG header pages at a new `/stream` GET. Returns the
/// header snapshot (empty if there is none). Extracted from the handler (quick 261110-r38)
/// so the wait can be tested without a socket.
async fn wait_for_ogg_headers(
    buf: &std::sync::Mutex<Vec<Bytes>>,
    complete: Option<&AtomicBool>,
    serial: Option<&AtomicU32>,
    wait: Duration,
) -> Vec<Bytes> {
    let mut header_snapshot: Vec<Bytes> = Vec::new();
    let deadline = tokio::time::Instant::now() + wait;
    loop {
        // Read order matters (quick 261110-r38): buffer, then the flag, then the serial.
        let read_buf = || {
            let guard = buf.lock().unwrap_or_else(|e| e.into_inner());
            let s = guard
                .first()
                .filter(|p| p.len() >= 18)
                .map(|p| u32::from_le_bytes(p[14..18].try_into().unwrap_or([0; 4])))
                .unwrap_or(0);
            (guard.len(), s, guard.clone())
        };
        let (n, buf_serial, snapshot) = read_buf();
        let headers_done = complete
            .map(|b| b.load(Ordering::Acquire))
            .unwrap_or(false);
        let expected_serial = serial
            .map(|s| s.load(Ordering::Acquire))
            .unwrap_or(0);
        let serial_ok = expected_serial == 0 || buf_serial == expected_serial;
        if headers_done && n >= 2 && serial_ok {
            header_snapshot = snapshot;
            break;
        }
        // Headers of the confirmed serial are known absent: the first buffer read was empty
        // and the flag is true, so read the buffer a second time under the lock.
        //
        // Proof that two empty reads around a true flag mean "no header page of the
        // confirmed serial is buffered": (1) every emptying of the buffer is preceded by a
        // store of `complete = false` (start() long before the first page after it; the
        // serial-change branch of write() at its `complete` store before it clears), and
        // (2) every header page of a serial is pushed under the mutex before the store of
        // `complete = true` that confirms that serial (pages are processed in order, and the
        // decoder delivers its headers and the first audio page in separate write() calls).
        // A flag load that sees true synchronizes with that store, so the second lock
        // acquisition sees every header push of the confirmed serial. The first read alone
        // would admit "buffer read old and empty, flag read new and true" (the headers were
        // pushed between the two loads); the second read closes that.
        if n == 0 && headers_done {
            let (n2, _, _) = read_buf();
            if n2 == 0 {
                log::warn!(
                    "[spoton/unified] /stream: OGG headers of serial {} are not buffered \
                     (first page after start() was audio) - starting without header replay",
                    expected_serial
                );
                break;
            }
        }
        if tokio::time::Instant::now() >= deadline {
            if n >= 2 && serial_ok {
                header_snapshot = snapshot;
            }
            log::warn!(
                "[spoton/unified] /stream: OGG header wait \
                 timeout after {}s (pages={}, done={}, serial match={}){}",
                wait.as_secs(), n, headers_done, serial_ok,
                if header_snapshot.is_empty() {
                    " - skipping replay, keeping queued chunks"
                } else { "" }
            );
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    header_snapshot
}

// -------------------------------------------------------------------------
// Phase 95 D-95-03 (CONN-03, GH #236): drop the pre-skip serial after a skip
// -------------------------------------------------------------------------

/// How long a skip mark stays active after a dispatched next/prev. A skip that changes
/// nothing eats at most this much good audio; the old serial then flows again.
const SKIP_ARM_TTL: Duration = Duration::from_millis(3000);

#[derive(Default)]
struct SkipMarkState {
    gen: u64,
    at: Option<Instant>,
    s0: u32,
    // 101-08 A2-CR-02: the landing counter as the /control handler read it before the dispatch.
    landing: u64,
}

/// The skip mark: (generation, instant, serial before the skip). Armed by the `/control`
/// handler, read (never consumed) by every relay start and relay loop.
#[derive(Default)]
struct SkipMark {
    state: std::sync::Mutex<SkipMarkState>,
    // 101-08 A2-CR-02: titles landed on the player (every TrackChanged, same id too, and every
    // Seeked); the PCM hold-back ends at the first landing after the mark's dispatch.
    landing: AtomicU64,
    // 101-08 RR8-WR-A2-1 (GH #236): the highest mark generation whose skip credit a relay
    // armed (a relay start that read it, or the late arm in `SkipFilter::poll`). A later
    // relay start that reads a generation at or below it is not the skip's own start.
    claimed: AtomicU64,
    // 101.1-03 (D-02): the player was paused (PlayerEvent::Paused) and the sink has not
    // restarted since. Set by the dispatchers, cleared by the sink at start().
    pause: AtomicBool,
    // 101.1-07 (A1-WR-03): bumped by every landing and every session end. The sink reads it at
    // stop() and at start(): a changed value means the lead it read at stop() belongs to other
    // audio (a skip while paused, a new session), so the resume gets no top-up.
    lead_epoch: AtomicU64,
    // 101.1-08 (repair, GH #251): receipt of the last `/control/play`, taken by the sink's start().
    play_stamp: std::sync::Mutex<Option<Instant>>,
}

impl SkipMark {
    /// 101.1-08 (repair): `/control/play` was received at `at` (the control handler).
    fn note_play_receipt(&self, at: Instant) {
        *self.play_stamp.lock().unwrap_or_else(|e| e.into_inner()) = Some(at);
    }

    /// 101.1-08 (repair): the sink's start() takes the stamp (reads and clears it).
    fn take_play_stamp(&self) -> Option<Instant> {
        self.play_stamp.lock().unwrap_or_else(|e| e.into_inner()).take()
    }

    /// 101.1-08 (repair): a Paused event (and the end of a pause for good) drops the stamp.
    fn clear_play_stamp(&self) {
        *self.play_stamp.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }

    /// 101.1-07 (A1-WR-03): the lead the sink read at its last stop() is no longer the player's.
    fn invalidate_lead(&self) {
        self.lead_epoch.fetch_add(1, Ordering::AcqRel);
    }

    /// 101.1-07 (A1-WR-03): the lead-validity counter.
    fn lead_epoch(&self) -> u64 {
        self.lead_epoch.load(Ordering::Acquire)
    }

    /// 101.1-03 (D-02): the player paused (PlayerEvent::Paused, an app pause and an LMS pause
    /// alike). Never cleared on Playing: Playing precedes the sink's start().
    fn note_pause(&self) {
        // 101.1-08 (repair, IN-01): the stamp goes first, so a start() between the two
        // statements never sees the flag with an older stamp: a /control/play stamped before
        // this pause answered nothing.
        self.clear_play_stamp();
        self.pause.store(true, Ordering::Release);
    }

    /// 101.1-03 (D-02): the pause is over for good (Stopped, SessionDisconnected, a TrackChanged to
    /// another id).
    fn clear_pause(&self) {
        self.clear_play_stamp();
        self.pause.store(false, Ordering::Release);
    }

    /// D-10 (98-09): is the player paused now? A read only; unlike `take_pause` it clears nothing,
    /// so the `/stream` handler can log "relay waiting, session paused" without costing the sink
    /// its resume credit.
    fn is_paused(&self) -> bool {
        self.pause.load(Ordering::Acquire)
    }

    /// 101.1-03 (D-02): the sink's start() takes the flag (reads and clears it). A flag the
    /// dispatcher missed reads as "no pause", which grants nothing.
    fn take_pause(&self) -> bool {
        self.pause.swap(false, Ordering::AcqRel)
    }

    /// (generation, serial before the skip) while the mark is younger than `SKIP_ARM_TTL`.
    /// Never clears anything: a reader (an M15 takeover relay included) does not consume it.
    fn active(&self, now: Instant) -> Option<(u64, u32)> {
        let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        match st.at {
            Some(at) if now.saturating_duration_since(at) < SKIP_ARM_TTL => Some((st.gen, st.s0)),
            _ => None,
        }
    }

    /// 101-08 RR8-WR-A2-1: a relay arms the skip credit of mark generation `gen` (0 claims
    /// nothing). Returns the highest generation claimed before; generations only grow, so a
    /// value at or above `gen` means an earlier relay already took this mark.
    fn claim(&self, gen: u64) -> u64 {
        self.claimed.fetch_max(gen, Ordering::AcqRel)
    }

    /// 101-08 A2-CR-02: a title landed (TrackChanged of any id, Seeked).
    fn note_landing(&self) {
        self.landing.fetch_add(1, Ordering::AcqRel);
        self.invalidate_lead();
    }

    /// 101-08 A2-CR-02: the landing counter.
    fn landing(&self) -> u64 {
        self.landing.load(Ordering::Acquire)
    }

    /// 101-08 A2-CR-02: `arm` with the landing counter the /control handler read before the
    /// dispatch, so a title that lands between the dispatch and the arm ends the hold-back.
    fn arm_from(&self, serial_before: u32, now: Instant, landing_before: u64) -> u64 {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.gen += 1;
        st.at = Some(now);
        st.s0 = serial_before;
        st.landing = landing_before;
        st.gen
    }

    /// 101-07 D-12 (GH #236), 101-08 A2-CR-02: (generation, whether a title landed since the
    /// dispatch) while the mark is younger than `SKIP_ARM_TTL`; the PCM sink's old-title
    /// hold-back reads it (never clears).
    fn hold_state(&self, now: Instant) -> Option<(u64, bool)> {
        let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        match st.at {
            Some(at) if now.saturating_duration_since(at) < SKIP_ARM_TTL => {
                Some((st.gen, self.landing.load(Ordering::Acquire) != st.landing))
            }
            _ => None,
        }
    }
}

/// True when a `/control` outcome must arm the skip mark: next or prev dispatched to a live
/// Spirc (204). Never seek, play, pause, volume, a 409 or a 503 (Pitfall 4, T-95-13).
fn skip_arm_due(cmd: &str, status: u16) -> bool {
    matches!(cmd, "next" | "prev") && status == StatusCode::NO_CONTENT.as_u16()
}

/// 101-08 RR1-WR-A2-2 (A2-CR-02): the skip-mark wiring of a `/control` command. The landing
/// counter is read BEFORE `dispatch` runs, and a next/prev the dispatch answers 204
/// (`skip_arm_due`) arms the mark with that counter (`SkipMark::arm_from`), so a title that
/// lands between the dispatch and the arm still ends the PCM hold-back. Returns the dispatch's
/// status and value and the new mark generation (None when nothing was armed).
fn dispatch_with_skip_mark<T>(
    mark: &SkipMark,
    cmd: &str,
    serial_before: u32,
    dispatch: impl FnOnce() -> (StatusCode, T),
) -> (StatusCode, T, Option<u64>) {
    let landing_before = mark.landing();
    let (status, value) = dispatch();
    let gen = if skip_arm_due(cmd, status.as_u16()) {
        Some(mark.arm_from(serial_before, Instant::now(), landing_before))
    } else {
        None
    };
    (status, value, gen)
}

/// What a new `/stream` relay start does about the skip mark.
#[derive(Debug, PartialEq, Eq)]
struct RelayStartSkip {
    /// Serial whose pages the relay must not serve (None = no filter).
    drop_serial: Option<u32>,
    /// Generation of the mark that was read (0 = none).
    gen: u64,
    /// Whether the GH #128 position resync is spawned for this start.
    resync: bool,
}

/// The relay-start decision (D-95-03). A mark that is active at the start suppresses the
/// GH #128 resync (its position is the old track's, a skip changes the track); the drop
/// is armed only when the mark's serial is the snapshot's (the sink was still on the old
/// serial, so the header snapshot, the backlog and the live channel all carry it).
fn relay_start_skip(mark: Option<(u64, u32)>, snapshot_serial: u32) -> RelayStartSkip {
    match mark {
        None => RelayStartSkip { drop_serial: None, gen: 0, resync: true },
        Some((gen, s0)) => RelayStartSkip {
            drop_serial: (s0 != 0 && s0 == snapshot_serial).then_some(s0),
            gen,
            resync: false,
        },
    }
}

/// The `/control` line for an armed skip mark.
fn skip_mark_armed_line(cmd: &str, gen: u64, s0: u32) -> String {
    format!(
        "[spoton/unified] /control/{}: skip mark armed gen={} s0={} ttl_ms={}",
        cmd, gen, s0, SKIP_ARM_TTL.as_millis()
    )
}

/// The `/stream` line for an armed filter (`at` = "start" or "loop").
fn skip_filter_armed_line(relay_gen: u64, gen: u64, s0: u32, at: &str) -> String {
    format!(
        "[spoton/unified] /stream: skip filter armed relay_gen={} gen={} s0={} at={}",
        relay_gen, gen, s0, at
    )
}

/// The `/stream` line for a disarmed filter (`reason` = "new_serial" or "expired").
fn skip_filter_disarmed_line(relay_gen: u64, gen: u64, reason: &str, dropped_pages: u64, after_ms: u128) -> String {
    format!(
        "[spoton/unified] /stream: skip filter disarmed relay_gen={} gen={} reason={} dropped_pages={} after_ms={}",
        relay_gen, gen, reason, dropped_pages, after_ms
    )
}

/// The `/stream` line for a relay start that spawns no GH #128 resync.
fn relay_start_no_resync_line(relay_gen: u64, gen: u64) -> String {
    format!(
        "[spoton/unified] /stream: relay start without position resync relay_gen={} reason=skip gen={}",
        relay_gen, gen
    )
}

/// Per-relay state of the old-serial filter.
#[derive(Default)]
struct SkipFilter {
    mark: Option<Arc<SkipMark>>,
    drop_serial: Option<u32>,
    seen_gen: u64,
    dropped: u64,
    armed_at: Option<Instant>,
    gen: u64,
    relay_gen: u64,
    /// D-11: when this relay started (None = no late-skip credit, e.g. test cursors).
    relay_started: Option<Instant>,
    /// D-11: the sink's burst arm, for the retroactive skip credit.
    burst: Option<Arc<BurstArm>>,
    /// 101-08 A2-CR-01 (D-13): (serial, granule) of the last audio page this relay forwarded
    /// or dropped; None when unknown (new relay, after a drain or a header replay).
    prev: Option<(u32, i64)>,
    /// 101-08 RR1-WR-A2-1 (D-13): frames of the charged old-serial pages dropped in this arm
    /// and not reported yet. Reported to the sink only when the new serial disarms the filter;
    /// a TTL disarm discards it (the old serial flows again, a refund would un-pace it; RR2-IN-A2-3:
    /// also when the new serial only arrives after the TTL, see `poll`). Both disarms leave it
    /// 0, so a later loop arm starts from 0.
    pending_refund: u64,
    /// GH #236 (late skip): until when a relay that started without a mark holds the start
    /// serial's live audio back (None = no hold, or it is over). See `next_live`.
    hold_until: Option<Instant>,
    /// The chunks held back, in order.
    held: std::collections::VecDeque<Bytes>,
}

impl SkipFilter {
    /// D-11: lets the loop arm hand the sink a skip credit (see `late_skip_arms`).
    fn with_burst(mut self, burst: Arc<BurstArm>) -> SkipFilter {
        self.burst = Some(burst);
        self
    }

    /// The filter of a new relay, from the relay-start decision.
    fn at_start(mark: Arc<SkipMark>, start: &RelayStartSkip, relay_gen: u64, now: Instant) -> SkipFilter {
        // 101-08 RR8-WR-A2-1: this start claims the mark it read; `claimed_before` tells the
        // skip's own start (first under the mark) from a later one inside the same TTL.
        let claimed_before = mark.claim(start.gen);
        SkipFilter {
            mark: Some(mark),
            drop_serial: start.drop_serial,
            // IN-05: only a start that armed has handled the generation; a start without a
            // snapshot (nothing to decide) leaves the loop arm open for it.
            seen_gen: if start.drop_serial.is_some() { start.gen } else { 0 },
            dropped: 0,
            armed_at: start.drop_serial.map(|_| now),
            gen: start.gen,
            relay_gen,
            relay_started: Some(now),
            burst: None,
            prev: None,
            pending_refund: 0,
            // A start without a mark holds (a skip may still arrive). A start that armed the
            // drop, or is the first under the mark it read (POST first, what follows is the
            // skip's burst), has decided already. RR8-WR-A2-1: a later start under a mark an
            // earlier relay claimed (skip, a second later a GET-first skip) holds too. A start
            // without a mark has gen 0, and `claimed_before >= 0` always holds.
            // 101-08 RR9-WR-A2-1 (accepted, pinned by
            // `gh236_late_hold_post_first_skip_after_a_young_relay_is_held_once`): the claim
            // cannot tell the skip's own relay from the previous one. A POST-first skip whose
            // previous relay started at most `LATE_SKIP_WINDOW` earlier (that relay late-arms
            // and claims the POST's mark in `poll`) and whose GET comes after the new title is
            // on the sink is therefore held once, for at most `LATE_SKIP_WINDOW` (250 ms): its
            // new serial's pages wait and are released in order at the window end, nothing is
            // dropped and no wrong audio is served. Its skip credit is not lost: the start
            // re-arms the credit the old relay left pending, the hold only delays the pages.
            hold_until: (start.drop_serial.is_none() && claimed_before >= start.gen)
                .then_some(now + LATE_SKIP_WINDOW),
            held: std::collections::VecDeque::new(),
        }
    }

    /// GH #236 (late skip): the next live chunk of an OGG relay. In the GET-first order the
    /// relay starts without the mark, and a page of the old serial that falls due before the
    /// POST arrives used to be forwarded at once: the player played it as the first sound of
    /// the new connection, and the late mark could not take it back. So a relay that started
    /// without a mark holds chunks that are wholly pages of the serial it started on
    /// (`start_serial`, the cursor's `last_serial`) back while a skip may still arrive, that
    /// is for `LATE_SKIP_WINDOW` from its start (inclusive, as `late_skip_arms`). The hold
    /// ends, for good, at the first of:
    /// - the late mark armed the filter (`poll`): the held chunks go through `filter_chunk`
    ///   like live ones and are dropped there (D-13 accounting unchanged);
    /// - the sink granted this start the fresh-start credit: a session start or a resume, no
    ///   skip to wait for and no latency to add;
    /// - the window passed: the held chunks are forwarded, in order;
    /// - a chunk that is not wholly of the start serial: forwarded behind the held ones.
    ///
    /// Mid-track the sink runs at 1x, so what is released at the window's end reaches the
    /// player long before its start threshold fills.
    fn next_live(&mut self, rx: &mut mpsc::Receiver<Bytes>, now: Instant, start_serial: u32) -> Option<Bytes> {
        if let Some(until) = self.hold_until {
            let mut tail = None;
            let reason = if self.drop_serial.is_some() {
                "skip"
            } else if self.burst.as_ref().is_some_and(|b| b.fresh_credit_granted()) {
                "fresh"
            } else if now > until {
                "window"
            } else {
                let chunk = rx.try_recv().ok()?;
                let pages = ogg_pages(&chunk);
                if !pages.is_empty() && pages.iter().all(|p| p.serial == start_serial) {
                    self.held.push_back(chunk);
                    return None;
                }
                tail = Some(chunk);
                "serial"
            };
            self.hold_until = None;
            if !self.held.is_empty() {
                let after_ms = self
                    .relay_started
                    .map(|t| now.saturating_duration_since(t).as_millis())
                    .unwrap_or(0);
                log::info!("{}", late_hold_line(self.relay_gen, reason, self.held.len(), after_ms));
            }
            self.held.extend(tail);
        }
        self.held.pop_front().or_else(|| rx.try_recv().ok())
    }

    /// Polls the shared mark before a relay pass. Not armed: a mark generation newer than
    /// `seen_gen` whose serial is the one this relay last served arms the drop (the GET came
    /// before the POST). Armed: a mark that is no longer active (TTL passed) disarms it, so a
    /// skip that changed nothing stops eating audio. A mark of another serial only updates
    /// `seen_gen`.
    ///
    /// Returns the serial that was being dropped when the TTL disarmed the filter (WR-02: the
    /// relay then repairs a connection that never served that serial's headers).
    fn poll(&mut self, now: Instant, last_serial: u32) -> Option<u32> {
        let active = match self.mark.as_ref() {
            Some(m) => m.active(now),
            None => return None,
        };
        match (self.drop_serial, active) {
            (Some(expired), None) => {
                self.drop_serial = None;
                // 101-08 RR1-WR-A2-1, RR2-IN-A2-3: nothing goes back to the sink. Mostly the skip
                // changed nothing (the old serial flows again, a refund would un-pace it). The
                // arm is also reached when the new serial's first chunk comes after the TTL (a
                // load that outlasts it); then the dropped span of a skip that did change the
                // title is discarded too. Accepted: after a gap of SKIP_ARM_TTL the sink's lead
                // (at most BURST_CREDIT_FRAMES, 2.232 s) has run out and the stall gives back more
                // than the dropped page; each such press needs its own gap, so nothing adds up.
                self.pending_refund = 0;
                log::info!(
                    "{}",
                    skip_filter_disarmed_line(
                        self.relay_gen,
                        self.gen,
                        "expired",
                        self.dropped,
                        self.armed_at
                            .map(|t| now.saturating_duration_since(t).as_millis())
                            .unwrap_or(0),
                    )
                );
                return Some(expired);
            }
            (None, Some((gen, s0))) if gen > self.seen_gen => {
                self.seen_gen = gen;
                // D-11: the relay has served audio of a serial other than the pre-skip one
                // (or none yet); then there is nothing to drop and no credit to arm.
                let new_serial_served = last_serial != s0;
                if s0 != 0 && !new_serial_served {
                    self.drop_serial = Some(s0);
                    self.gen = gen;
                    self.dropped = 0;
                    self.armed_at = Some(now);
                    log::info!("{}", skip_filter_armed_line(self.relay_gen, gen, s0, "loop"));
                    // D-11 (GH #236): the skip lost the race against the relay start by a few ms;
                    // the start armed plainly, so give the sink the skip credit now (replaces the
                    // plain arm, rules d to f above). Outside the window it stays at 1x.
                    if let (Some(started), Some(burst)) = (self.relay_started, self.burst.as_ref()) {
                        if late_skip_arms(started, now, new_serial_served) {
                            burst.arm_skip(gen, s0);
                            // 101-08 RR8-WR-A2-1: this relay took the mark's credit.
                            if let Some(m) = self.mark.as_ref() {
                                m.claim(gen);
                            }
                            log::info!(
                                "{}",
                                late_skip_armed_line(
                                    self.relay_gen,
                                    gen,
                                    s0,
                                    now.saturating_duration_since(started).as_millis(),
                                )
                            );
                        }
                    }
                }
            }
            _ => {}
        }
        None
    }

    /// Applies the filter to one live chunk of an OGG relay. Returns None when the whole chunk
    /// was dropped, else the bytes to forward. While armed, every complete page of the armed
    /// serial is dropped; the filter disarms at the first page of another serial and forwards
    /// the chunk from that page on. Only the bounds-checked `ogg_pages` ranges are used to
    /// cut, and bytes that belong to no complete page are never forwarded while armed
    /// (T-95-14). A filter that is not armed returns the chunk byte-identical.
    fn filter_chunk(&mut self, chunk: Bytes, now: Instant) -> Option<Bytes> {
        let pages = ogg_pages(&chunk);
        let s0 = match self.drop_serial {
            Some(s0) => s0,
            None => {
                self.note_forwarded(&pages);
                return Some(chunk);
            }
        };
        let cut = pages.iter().position(|p| p.serial != s0);
        let dropped = &pages[..cut.unwrap_or(pages.len())];
        // 101-08 A2-CR-01 (D-13): the dropped charged audio of s0 (the seek pseudo-page is
        // charged nowhere) goes back to the sink as an exact granule span. RR1-WR-A2-1: added
        // up here and reported at the disarm below, never while the filter still drops (the
        // sink would apply it to the next old-serial write, which is dropped again).
        for p in dropped {
            if p.granule <= 0 || (p.eos && ogg_is_seek_eos_page(&chunk, p.range.clone(), p.serial)) {
                continue;
            }
            if let Some((ps, pg)) = self.prev {
                if ps == p.serial && p.granule > pg {
                    self.pending_refund = self.pending_refund.saturating_add((p.granule - pg) as u64);
                }
            }
            self.prev = Some((p.serial, p.granule));
        }
        match cut {
            None => {
                self.dropped += pages.len() as u64;
                None
            }
            Some(idx) => {
                self.dropped += idx as u64;
                self.drop_serial = None;
                let refund = std::mem::take(&mut self.pending_refund);
                if refund > 0 {
                    if let Some(b) = self.burst.as_ref() {
                        b.add_skip_refund(self.gen, refund);
                    }
                }
                self.note_forwarded(&pages[idx..]);
                log::info!(
                    "{}",
                    skip_filter_disarmed_line(
                        self.relay_gen,
                        self.gen,
                        "new_serial",
                        self.dropped,
                        self.armed_at
                            .map(|t| now.saturating_duration_since(t).as_millis())
                            .unwrap_or(0),
                    )
                );
                Some(chunk.slice(pages[idx].range.start..))
            }
        }
    }

    /// 101-08 A2-CR-01 (D-13): the last forwarded audio page is the predecessor of a later drop.
    fn note_forwarded(&mut self, pages: &[OggPageInfo]) {
        if let Some(p) = pages.iter().rev().find(|p| p.granule > 0) {
            self.prev = Some((p.serial, p.granule));
        }
    }
}

/// Shared header state the relay needs to repair a stream after an overflow.
#[derive(Clone)]
struct RelayHeaders {
    buf: Arc<std::sync::Mutex<Vec<Bytes>>>,
    serial: Arc<AtomicU32>,
    complete: Arc<AtomicBool>,
}

/// Per-connection relay state: what was last forwarded to the client.
struct RelayCursor {
    passthrough: bool,
    /// Serial of the last OGG page forwarded to this client (0 = none yet / PCM).
    last_serial: u32,
    headers: Option<RelayHeaders>,
    /// Phase 95 D-95-03: the old-serial filter after a skip.
    skip: SkipFilter,
}

/// Outcome of one relay pass over the Connect channel.
enum RelayStep {
    /// Forward this chunk.
    Chunk(Bytes),
    /// Forward these header pages (a new logical stream starts after an overflow).
    Replay(Vec<Bytes>),
    /// Nothing to forward this pass.
    Idle,
}

/// One relay read step on the Connect channel (GH #202).
///
/// When the sink flagged an overflow (it dropped chunks because nobody read), the
/// queued backlog is stale: discard it in one go and report Idle for this pass, so
/// the first chunk forwarded after the stall is live. That is drop-oldest on a
/// bounded `mpsc` without replacing it. Otherwise a plain FIFO `try_recv`.
///
/// A `Full` that lands between the `swap` and the drain sets the flag again and
/// costs one extra pass (at most one page at 1x); accepted, no lock.
fn relay_step(
    rx: &mut mpsc::Receiver<Bytes>,
    overflow: &AtomicBool,
    cursor: &mut RelayCursor,
) -> RelayStep {
    relay_step_at(rx, overflow, cursor, Instant::now())
}

/// `relay_step` with an injected clock (the skip mark's TTL is read against `now`).
fn relay_step_at(
    rx: &mut mpsc::Receiver<Bytes>,
    overflow: &AtomicBool,
    cursor: &mut RelayCursor,
    now: Instant,
) -> RelayStep {
    if cursor.passthrough {
        // WR-02: a filter armed at the start that ran out of its TTL while the sink is still
        // on the dropped serial leaves a connection that never got that serial's headers.
        // Give it the header snapshot before any audio page of that serial.
        if let Some(expired) = cursor.skip.poll(now, cursor.last_serial) {
            if cursor.last_serial != expired {
                let snapshot = cursor.headers.as_ref().and_then(|h| {
                    if !h.complete.load(Ordering::Acquire) || h.serial.load(Ordering::Acquire) != expired {
                        return None;
                    }
                    let snapshot = h.buf.lock().unwrap_or_else(|e| e.into_inner()).clone();
                    let matches = snapshot
                        .first()
                        .and_then(|p| ogg_pages(p).first().map(|pg| pg.serial))
                        == Some(expired);
                    if matches { Some(snapshot) } else { None }
                });
                if let Some(snapshot) = snapshot {
                    cursor.last_serial = expired;
                    cursor.skip.prev = None;
                    return RelayStep::Replay(snapshot);
                }
            }
        }
    }
    if overflow.swap(false, Ordering::AcqRel) {
        let n = drain_all(rx);
        // 101-08 A2-CR-01 (D-13): the drained pages break the chain of known predecessors.
        cursor.skip.prev = None;
        // W-2: if the stream moved to a new logical stream (serial) while this
        // connection was not reading, its header pages were dropped or drained with
        // the backlog. Replay them before any live page of that serial; never when
        // the serial is unchanged (a second BOS of the same serial re-opens the link).
        let armed_drop = cursor.skip.drop_serial;
        let replay = cursor.headers.as_ref().filter(|_| cursor.passthrough).and_then(|h| {
            let current = h.serial.load(Ordering::Acquire);
            if !h.complete.load(Ordering::Acquire) || current == 0 || current == cursor.last_serial {
                return None;
            }
            // D-95-03, Pitfall 5: never replay the headers of the serial the filter is
            // dropping; the player must not see a pre-skip BOS.
            if armed_drop == Some(current) {
                return None;
            }
            let snapshot = h.buf.lock().unwrap_or_else(|e| e.into_inner()).clone();
            let matches = snapshot
                .first()
                .and_then(|p| ogg_pages(p).first().map(|pg| pg.serial))
                == Some(current);
            if matches { Some((current, snapshot)) } else { None }
        });
        log::info!(
            "[spoton/unified] /stream: sink overflowed while nobody read - discarded {} queued stale chunks{}",
            n,
            if replay.is_some() { ", replaying headers of the new stream" } else { "" }
        );
        if let Some((current, snapshot)) = replay {
            cursor.last_serial = current;
            return RelayStep::Replay(snapshot);
        }
        return RelayStep::Idle;
    }
    // GH #236 (late skip): an OGG relay takes its live chunks through the late-skip hold.
    let next = if cursor.passthrough {
        cursor.skip.next_live(rx, now, cursor.last_serial)
    } else {
        rx.try_recv().ok()
    };
    match next {
        Some(chunk) => {
            if cursor.passthrough {
                let chunk = match cursor.skip.filter_chunk(chunk, now) {
                    Some(c) => c,
                    None => return RelayStep::Idle,
                };
                if let Some(serial) = last_ogg_serial(&chunk) {
                    cursor.last_serial = serial;
                }
                return RelayStep::Chunk(chunk);
            }
            RelayStep::Chunk(chunk)
        }
        None => RelayStep::Idle,
    }
}

impl Sink for UnifiedHttpStreamSink {
    fn start(&mut self) -> SinkResult<()> {
        self.last_track_gen = self.track_gen.load(Ordering::Acquire);
        self.began_at = Instant::now();
        self.reload_timing.restart(self.began_at);
        self.frames_consumed = 0;
        self.granule_offset = -1; // Phase 44 fix: re-capture on first audio page
        self.ogg_serial = 0;
        self.ogg_track_base_frames = 0;
        self.ogg_timeline_frames = 0;
        self.credit_frames = 0; // quick 261109-f4r (C): the credit is once per start()
        self.refund_frames = 0; // 101-08 A2-CR-01: and a refund with it
        let _ = self.burst.take_skip_refund();
        // 101.1-03 (D-01, D-02): the lead model carries across the stop()/start() pair, because
        // this start() zeroes the counters it reads. After a pause the player keeps what the
        // pause fade left (`resume_topup`), after another stop everything it held.
        let after_stop = std::mem::take(&mut self.stopped);
        let paused = self.skip_mark.take_pause();
        let play_stamp = self.skip_mark.take_play_stamp();
        self.resume_lag = ResumeLag::NoStamp;
        // 101.1-07 (A1-WR-03): a landing or a session end since the stop() (a skip while paused,
        // a new session) leaves the lead of that stop() with other audio; it grants nothing.
        if after_stop && self.skip_mark.lead_epoch() != self.stop_epoch {
            self.lead_at_stop = None;
        }
        self.pacing_timeline_frames = 0;
        self.lead_carry_frames = 0;
        self.lead_origin_frames = 0;
        self.lead_known = false;
        self.topup_held = None;
        self.skip_credit_at = None;
        self.resume_pending = None;
        self.resume_none_reason = None;
        self.resume_line_due = after_stop;
        if after_stop {
            match (self.lead_at_stop, paused) {
                (Some(b_stop), true) => {
                    self.lead_carry_frames = resume_topup(b_stop, RESUME_DRAIN_EST_FRAMES, 0).0;
                    self.lead_known = true;
                    self.resume_pending = Some(b_stop);
                    // WR-01: to the sink's clock start; start() -> first write is repaid by the pacing.
                    let began = self.began_at;
                    self.resume_lag = resume_lag(play_stamp.map(|at| began.saturating_duration_since(at)));
                }
                (Some(b_stop), false) => {
                    self.lead_carry_frames = b_stop;
                    self.lead_known = true;
                    self.resume_none_reason = Some("no_pause");
                }
                (None, true) => self.resume_none_reason = Some("no_model"),
                (None, false) => self.resume_none_reason = Some("no_pause"),
            }
        }
        // Quick 261110-r38 (W1): a resume continues the same logical stream and the
        // decoder does not resend its headers, so a /stream connection opened after the
        // resume needs the pages already buffered: the buffer and its serial are kept.
        // The first page after start() confirms them (same serial, audio page) or
        // replaces them (new serial, or a header set), see write(). Until then
        // `complete` is false, so the relay waits instead of taking the buffer.
        if self.passthrough {
            self.ogg_headers_complete.store(false, Ordering::Release);
            self.collecting_headers = true;
        }
        Ok(())
    }

    fn stop(&mut self) -> SinkResult<()> {
        // CRITICAL: do NOT call exit() here (Pitfall 1).
        // Connect daemon must not exit on track boundary.
        // 101.1-03 (D-01): the lead the player holds, read before the counters are zeroed; a
        // second stop() without a start() keeps the first reading.
        if !self.stopped {
            self.lead_at_stop = self.current_lead();
            self.stop_epoch = self.skip_mark.lead_epoch();
        }
        self.stopped = true;
        self.pacing_timeline_frames = 0;
        self.lead_carry_frames = 0;
        self.lead_origin_frames = 0;
        self.resume_pending = None;
        self.topup_held = None;
        self.skip_credit_at = None;
        self.frames_consumed = 0;
        self.began_at = Instant::now();
        self.granule_offset = -1;
        self.ogg_serial = 0;
        self.ogg_track_base_frames = 0;
        self.ogg_timeline_frames = 0;
        self.credit_frames = 0;
        self.refund_frames = 0;
        let _ = self.burst.take_skip_refund();
        Ok(())
    }

    fn write(&mut self, packet: AudioPacket, converter: &mut Converter) -> SinkResult<()> {
        let current_track_gen = self.track_gen.load(Ordering::Acquire);
        // 101.1-06 (D-02): the timeline a PCM skip credit is re-based on, this packet included.
        let pcm_packet_frames = match &packet {
            AudioPacket::Samples(samples) => (samples.len() / NUM_CHANNELS as usize) as u64,
            AudioPacket::Raw(_) => 0,
        };
        let pcm_timeline = u128::from(self.frames_consumed.saturating_add(pcm_packet_frames));
        if current_track_gen != self.last_track_gen {
            // D-11 (GH #237): mono_ms and the PCM bytes the relay sent for the old track
            // (0 in OGG mode, where the relay does not count).
            // 101-07 D-12 (GH #236): the boundary ends a drop episode (its line comes first).
            self.finish_pcm_drop();
            let dropped = std::mem::take(&mut self.pcm_dropped_since_gen);
            let mono_ms = diag_mono_ms();
            let relay_bytes = self.burst.take_relay_bytes();
            let lead = self.current_lead();
            // 101.1-06 (D-02): a boundary in PCM mode may carry the skip credit of a Next. A
            // Seeked landing never moves the track generation (advance_on_title_landing), so a
            // boundary is a Changed landing; the helper still requires a held skip mark.
            if !self.passthrough {
                self.pcm_next_pending = true;
            }
            let credit = self.take_pcm_next_credit(Instant::now(), pcm_timeline);
            let line = track_generation_line(
                self.last_track_gen,
                current_track_gen,
                mono_ms,
                relay_bytes,
                dropped,
                lead,
                credit,
            );
            log::info!("{line}");
            self.last_generation_line = Some(line);
            self.last_track_gen = current_track_gen;
            if self.passthrough {
                log::debug!(
                    "[spoton/unified] Connect TrackChanged observed in OGG passthrough; \
                     waiting for OGG serial boundary before resetting stream headers"
                );
            }
            // PCM gapless: no reset needed — frames_consumed and began_at
            // continue naturally across track boundaries.
        } else if self.pcm_next_pending {
            // 101.1-06 (D-02): the boundary's drop episode was still open; decide at the first
            // write after it has ended.
            let _ = self.take_pcm_next_credit(Instant::now(), pcm_timeline);
        }

        match packet {
            AudioPacket::Samples(samples) => {
                let samples_s16 = converter.f64_to_s16(&samples);
                // SAFETY: i16 values are valid as two u8 bytes.
                let bytes: &[u8] = unsafe {
                    std::slice::from_raw_parts(
                        samples_s16.as_ptr().cast::<u8>(),
                        samples_s16.len() * std::mem::size_of::<i16>(),
                    )
                };

                // Wall-clock rate-limiter (CON-14), 1x since start(), shifted by the one-off
                // fresh-relay credit (`credit_frames`, 0 unless granted). There is NO
                // buffer-latency addend any more: it held the first packet of every
                // start() back by 2 s on the player thread, which opened a data gap at
                // squeezelite after every pause/resume (quick 261109-ath).
                let frames_in_packet = (samples.len() / NUM_CHANNELS as usize) as u64;
                self.frames_consumed = self.frames_consumed.saturating_add(frames_in_packet);
                self.maybe_grant_credit(None, u128::from(self.frames_consumed));
                let lead = self.credit_frames.saturating_add(self.refund_frames);
                let expected_ns: u128 = u128::from(self.frames_consumed.saturating_sub(lead))
                    * 1_000_000_000u128
                    / u128::from(SAMPLE_RATE);
                let elapsed_ns: u128 = self.began_at.elapsed().as_nanos();

                if expected_ns > elapsed_ns {
                    let park_ns = (expected_ns - elapsed_ns) as u64;
                    self.reload_timing.add_parked(Duration::from_nanos(park_ns));
                    std::thread::sleep(Duration::from_nanos(park_ns));
                }

                // 101-07 D-12 (GH #236): paced as before, but the old title's PCM after a
                // skip is not handed to the relay.
                if self.pcm_drop_due(Instant::now()) {
                    let n = bytes.len() as u64;
                    self.pcm_drop_episode_bytes = self.pcm_drop_episode_bytes.saturating_add(n);
                    self.pcm_dropped_since_gen = self.pcm_dropped_since_gen.saturating_add(n);
                } else {
                    let chunk = Bytes::copy_from_slice(bytes);
                    self.push_live(chunk)?;
                }
                if let Some(line) = self.reload_timing.finish(Instant::now()) {
                    log::debug!("{line}");
                }
            }
            AudioPacket::Raw(bytes) => {
                let chunk = Bytes::from(bytes);

                // Unified per-page OGG parsing: serial tracking, header
                // buffering, and granule-based rate-limiting in one pass.
                // Replaces three separate passes (header check on whole chunk,
                // serial check on first page only, granule scan on all pages).
                let mut last_timeline_frames: Option<u128> = None;
                // 95-10 (L5): serial of the page that set last_timeline_frames.
                let mut last_audio_serial: Option<u32> = None;
                let mut pos = 0usize;
                while pos + 27 <= chunk.len() {
                    if &chunk[pos..pos + 4] != b"OggS" {
                        break;
                    }
                    let granule = i64::from_le_bytes(
                        chunk[pos + 6..pos + 14]
                            .try_into()
                            .expect("OGG granule_position slice is exactly 8 bytes"),
                    );
                    let serial = u32::from_le_bytes(
                        chunk[pos + 14..pos + 18]
                            .try_into()
                            .expect("OGG serial is 4 bytes"),
                    );
                    let n_segments = chunk[pos + 26] as usize;
                    if pos + 27 + n_segments > chunk.len() {
                        break;
                    }
                    let body_size: usize = chunk[pos + 27..pos + 27 + n_segments]
                        .iter()
                        .map(|&b| b as usize)
                        .sum();
                    let page_size = 27 + n_segments + body_size;
                    if pos + page_size > chunk.len() {
                        break;
                    }

                    // Serial tracking — detect gapless track transitions.
                    // Accumulate timeline instead of resetting began_at so the
                    // rate-limiter does not re-apply buffer latency as a gap.
                    if self.ogg_serial == 0 {
                        if granule != 0
                            && serial == self.ogg_header_serial.load(Ordering::Acquire)
                        {
                            // Quick 261110-r38 (W1), keep branch: the first page after
                            // start() is an audio page of the retained serial (a resume;
                            // also the EOS page that opens a seek-shaped chunk). The
                            // retained headers are confirmed. Close the collection so no
                            // audio or granule -1 page is ever appended behind them.
                            self.ogg_serial = serial;
                            self.collecting_headers = false;
                            self.ogg_headers_complete.store(true, Ordering::Release);
                        } else {
                            // Replace branch: another serial, or a header set (granule 0,
                            // also a re-emission of the same serial: a second BOS behind
                            // the retained one would re-open the link at the decoder).
                            // `complete` is false here (start() stored it), and is stored
                            // again before the buffer is emptied.
                            self.ogg_serial = serial;
                            self.ogg_headers_complete.store(false, Ordering::Release);
                            let mut buf = self.ogg_header_buf.lock().unwrap_or_else(|e| e.into_inner());
                            buf.clear();
                            drop(buf);
                            self.ogg_header_serial.store(serial, Ordering::Release);
                        }
                    } else if serial != self.ogg_serial {
                        let line = ogg_serial_change_line(self.ogg_serial, serial, self.current_lead());
                        log::info!("{line}");
                        self.last_serial_change_line = Some(line);
                        self.ogg_serial = serial;
                        self.reload_timing.restart(Instant::now());
                        self.ogg_header_serial.store(serial, Ordering::Release);
                        self.ogg_headers_complete.store(false, Ordering::Release);
                        self.ogg_track_base_frames = last_timeline_frames
                            .unwrap_or(self.ogg_timeline_frames);
                        self.granule_offset = 0;
                        self.collecting_headers = true;
                        let mut buf = self.ogg_header_buf.lock().unwrap_or_else(|e| e.into_inner());
                        buf.clear();
                    }

                    // Per-page header buffering. A decoder packet may span old
                    // audio and the next track's headers during rapid skips;
                    // buffering individual pages (not whole chunks) ensures
                    // reconnecting clients get valid stream setup data.
                    if self.collecting_headers {
                        if granule <= 0 {
                            let header_page = chunk.slice(pos..pos + page_size);
                            self.reload_timing.note_headers(Instant::now());
                            let mut buf = self.ogg_header_buf.lock().unwrap_or_else(|e| e.into_inner());
                            buf.push(header_page);
                        } else {
                            self.collecting_headers = false;
                            self.ogg_headers_complete.store(true, Ordering::Release);
                        }
                    }

                    // Granule tracking — build continuous timeline across tracks.
                    // 101-08 A2-CR-01 (D-13): the seek pseudo-page is not charged; the new
                    // serial's base stays the timeline before it.
                    if granule > 0 && !ogg_is_seek_eos_page(&chunk, pos..pos + page_size, serial) {
                        if self.granule_offset < 0 {
                            // 101.1-07 (A1-WR-01): a resume of the same serial (the granule above
                            // the last one by at most one page) continues the stream, so its
                            // first page is on the timeline; after a seek or another stream the
                            // offset is captured at this page as before.
                            // 101.1-07 (RR1-WR-02): only for a start() that holds a pending top-up
                            // decision (its credit covers the page); a resume without a credit
                            // keeps the offset at the page, so its first page leaves at once.
                            self.granule_offset = match self.ogg_last_audio {
                                Some((last_serial, last_granule))
                                    if self.resume_pending.is_some()
                                        && last_serial == serial
                                        && granule > last_granule
                                        && granule - last_granule <= BURST_PAGE_FRAMES as i64 =>
                                {
                                    last_granule
                                }
                                _ => granule,
                            };
                        }
                        self.ogg_last_audio = Some((serial, granule));
                        let relative_granule = (granule - self.granule_offset).max(0) as u128;
                        last_timeline_frames = Some(
                            self.ogg_track_base_frames.saturating_add(relative_granule)
                        );
                        last_audio_serial = Some(serial);
                    }

                    pos += page_size;
                }

                // Rate limiting — continuous timeline across gapless tracks, 1x since
                // start(). No buffer-latency addend (see the PCM path above): in
                // passthrough librespot skips PositionCorrection, so the addend was
                // pure delay on the first page after every start().
                if let Some(timeline_frames) = last_timeline_frames {
                    self.ogg_timeline_frames = timeline_frames;
                    self.maybe_grant_credit(last_audio_serial, timeline_frames);
                    let lead = self.credit_frames.saturating_add(self.refund_frames);
                    let expected_ns: u128 = timeline_frames
                        .saturating_sub(u128::from(lead))
                        * 1_000_000_000u128
                        / u128::from(SAMPLE_RATE);
                    let elapsed_ns: u128 = self.began_at.elapsed().as_nanos();

                    if expected_ns > elapsed_ns {
                        let park_ns = (expected_ns - elapsed_ns) as u64;
                        self.reload_timing.add_parked(Duration::from_nanos(park_ns));
                        std::thread::sleep(Duration::from_nanos(park_ns));
                    }
                }

                // Header pages were captured into ogg_header_buf above, before this
                // send, so a dropped chunk never loses the replay data.
                self.push_live(chunk)?;
                if last_timeline_frames.is_some() {
                    if let Some(line) = self.reload_timing.finish(Instant::now()) {
                        log::debug!("{line}");
                    }
                }
            }
        }

        Ok(())
    }
}

// -------------------------------------------------------------------------
// unified_http_server — combined route dispatch for Browse + Connect
// -------------------------------------------------------------------------

/// Combined HTTP server for the unified daemon.
///
/// Routes:
///   GET  /stream         — Connect PCM relay (rate-limited, D-01 only when enable_connect)
///   GET  /track/{id}     — Browse track decode (unbuffered PCM, D-10 priority)
///   POST /control/*      — Spirc commands (D-01 only when enable_connect)
///   GET  /health         — 200 OK for watchdog keepalive (optional LMS use)
///   *                    — 404
///
/// Mode transitions (D-09, D-10):
///   Connect -> Browse:   GET /track/{id} arrives while Connect active.
///     => Lock mode_state, if Connect: call spirc.pause() (D-10), set mode to Browse(id).
///   Browse -> Connect:   Spirc TrackChanged fires while Browse active.
///     => browse_cancel.notify_waiters() -> Browse handler drops pcm_tx -> EOF to LMS (D-09).
///     => Set mode to Connect.
#[allow(clippy::too_many_arguments)]
async fn unified_http_server(
    listener: TcpListener,
    session: Arc<tokio::sync::Mutex<Session>>,
    spirc_active: Arc<AtomicBool>,
    spirc_handle: Arc<std::sync::Mutex<Option<Spirc>>>,
    mode_state: Arc<tokio::sync::Mutex<ActiveMode>>,
    browse_cancel: Arc<tokio::sync::Notify>,
    enable_connect: bool,
    // Connect-path PCM pipeline (None when enable_connect is false)
    pcm_rx: Option<Arc<std::sync::Mutex<mpsc::Receiver<Bytes>>>>,
    flush_rx: Option<Arc<std::sync::Mutex<watch::Receiver<u64>>>>,
    shutdown_rx: tokio::sync::oneshot::Receiver<()>,
    // browse_preempting: signals the /stream relay to exit cleanly on D-10 takeover
    browse_preempting: Arc<AtomicBool>,
    // browse_abort_gen: monotonic counter incremented on each /track/ request to detect
    // rapid-skip supersession (T-30-05). Pre-spawn check drops pcm_tx if a newer request
    // arrived while waiting for Player::load() to complete.
    browse_abort_gen: Arc<AtomicU64>,
    // Session reconnect infrastructure: Browse requests signal the main event loop
    // when consecutive track failures indicate a dead Spotify session.
    browse_reconnect_signal: Arc<tokio::sync::Notify>,
    browse_reconnect_pending: Arc<AtomicBool>,
    consecutive_browse_fails: Arc<AtomicU32>,
    // Session health monitoring (Phase 36): track session creation time and last audio activity for /health endpoint
    session_created_at: Arc<std::sync::Mutex<Instant>>,
    last_activity: Arc<std::sync::Mutex<Instant>>,
    // Phase 42: OGG/Vorbis passthrough — determines Content-Type and AudioPacket handling
    passthrough: bool,
    // Phase 43 (D-03): OGG header buffer for /stream replay after drain. Some when
    // enable_connect is true, None in Browse-only mode.
    ogg_header_buf: Option<Arc<std::sync::Mutex<Vec<Bytes>>>>,
    ogg_header_serial: Option<Arc<AtomicU32>>,
    ogg_headers_complete: Option<Arc<AtomicBool>>,
    // GH #202: overflow flag shared with the Connect sink (Some when enable_connect).
    connect_overflow: Option<Arc<AtomicBool>>,
    // Quick 261109-f4r (C): relay -> sink fresh-start signal (Some when enable_connect).
    connect_burst: Option<Arc<BurstArm>>,
    // Issue #97: bitrate for Browse Player creation
    bitrate: Bitrate,
    enable_normalisation: bool,
    // GH #128: LMS notifier clone for the relay-start position resync.
    // Some when enable_connect and --lms are configured; None otherwise.
    lms_notify: Option<LMS>,
    // D-03: /control/transfer bookkeeping (rate limit + play arm).
    transfer_state: Arc<TransferState>,
    // GH #207: AP-drop recovery state (/control answers 503, /health reports it).
    recovery_shared: Arc<RecoveryShared>,
) {
    // Phase 95 D-04: fix the origin of the diagnostic clock before the first request.
    let _ = diag_mono_ms();
    let graceful = GracefulShutdown::new();
    let mut shutdown_rx = std::pin::pin!(shutdown_rx);

    // CR-01: guard against concurrent relay tasks that would split the PCM stream.
    let relay_active = Arc::new(AtomicBool::new(false));
    // M15: relay takeover generation — each new /stream connection bumps this.
    // The old relay's loop exits on generation mismatch, and its RelayGuard
    // only clears relay_active if the generation still matches (so a stale
    // guard cannot clear the flag out from under the new relay).
    let relay_gen = Arc::new(AtomicU64::new(0));
    let last_data_time: Arc<std::sync::Mutex<Option<Instant>>> = Arc::new(std::sync::Mutex::new(None));

    loop {
        tokio::select! {
            accept_result = listener.accept() => {
                let (stream, _addr) = match accept_result {
                    Ok(pair) => pair,
                    Err(_) => continue,
                };

                let session = Arc::clone(&session);
                let spirc_active = Arc::clone(&spirc_active);
                let spirc_handle = Arc::clone(&spirc_handle);
                let mode_state = Arc::clone(&mode_state);
                let browse_cancel = Arc::clone(&browse_cancel);
                let relay_active = Arc::clone(&relay_active);
                let relay_gen = Arc::clone(&relay_gen);
                let last_data_time = Arc::clone(&last_data_time);
                let browse_preempting = Arc::clone(&browse_preempting);
                let browse_abort_gen = Arc::clone(&browse_abort_gen);
                let browse_reconnect_signal = Arc::clone(&browse_reconnect_signal);
                let browse_reconnect_pending = Arc::clone(&browse_reconnect_pending);
                let consecutive_browse_fails = Arc::clone(&consecutive_browse_fails);
                let session_created_at = Arc::clone(&session_created_at);
                let last_activity = Arc::clone(&last_activity);
                let pcm_rx = pcm_rx.as_ref().map(Arc::clone);
                let flush_rx = flush_rx.as_ref().map(Arc::clone);
                let ogg_header_buf = ogg_header_buf.as_ref().map(Arc::clone);
                let ogg_header_serial = ogg_header_serial.as_ref().map(Arc::clone);
                let ogg_headers_complete = ogg_headers_complete.as_ref().map(Arc::clone);
                let connect_overflow = connect_overflow.as_ref().map(Arc::clone);
                let connect_burst = connect_burst.as_ref().map(Arc::clone);
                let lms_notify = lms_notify.clone();
                let transfer_state = Arc::clone(&transfer_state);
                let recovery_shared = Arc::clone(&recovery_shared);

                let svc = hyper::service::service_fn(move |req: hyper::Request<hyper::body::Incoming>| {
                    let session = Arc::clone(&session);
                    let spirc_active = Arc::clone(&spirc_active);
                    let spirc_handle = Arc::clone(&spirc_handle);
                    let mode_state = Arc::clone(&mode_state);
                    let browse_cancel = Arc::clone(&browse_cancel);
                    let relay_active = Arc::clone(&relay_active);
                    let relay_gen = Arc::clone(&relay_gen);
                    let last_data_time = Arc::clone(&last_data_time);
                    let browse_preempting = Arc::clone(&browse_preempting);
                    let browse_abort_gen = Arc::clone(&browse_abort_gen);
                    let browse_reconnect_signal = Arc::clone(&browse_reconnect_signal);
                    let browse_reconnect_pending = Arc::clone(&browse_reconnect_pending);
                    let consecutive_browse_fails = Arc::clone(&consecutive_browse_fails);
                    let session_created_at = Arc::clone(&session_created_at);
                    let last_activity = Arc::clone(&last_activity);
                    let pcm_rx = pcm_rx.as_ref().map(Arc::clone);
                    let flush_rx = flush_rx.as_ref().map(Arc::clone);
                    let ogg_header_buf = ogg_header_buf.as_ref().map(Arc::clone);
                    let ogg_header_serial = ogg_header_serial.as_ref().map(Arc::clone);
                    let ogg_headers_complete = ogg_headers_complete.as_ref().map(Arc::clone);
                    let connect_overflow = connect_overflow.as_ref().map(Arc::clone);
                    let connect_burst = connect_burst.as_ref().map(Arc::clone);
                    let lms_notify = lms_notify.clone();
                    let transfer_state = Arc::clone(&transfer_state);
                    let recovery_shared = Arc::clone(&recovery_shared);

                    async move {
                        let path = req.uri().path().to_owned();
                        let method = req.method().clone();

                        // ---- GET /health ----
                        if method == Method::GET && path == "/health" {
                            // One session lock: validity, the user (masked inside
                            // health_json, never logged) and the refused-key count
                            // (Phase 89, CONTRACT-89).
                            let (session_valid, username, audio_key_denials) = {
                                let s = session.lock().await;
                                (!s.is_invalid(), s.username(), s.audio_key().consecutive_denials())
                            };
                            let age_secs = {
                                let t = session_created_at.lock().unwrap_or_else(|e| e.into_inner());
                                t.elapsed().as_secs()
                            };
                            let idle_secs = {
                                let t = last_activity.lock().unwrap_or_else(|e| e.into_inner());
                                t.elapsed().as_secs()
                            };
                            let json = health_json(
                                session_valid,
                                age_secs,
                                idle_secs,
                                recovery_shared.is_recovering(),
                                &username,
                                audio_key_denials,
                            );
                            let body = Full::new(Bytes::from(json))
                                .map_err(|e| match e {})
                                .boxed();
                            let resp = Response::builder()
                                .status(StatusCode::OK)
                                .header("Content-Type", "application/json")
                                .body(body)
                                .expect("health response builder");
                            return Ok::<Response<BoxBody<Bytes, hyper::Error>>, hyper::Error>(resp);
                        }


                        // ---- GET /stream — Connect PCM relay ----
                        if method == Method::GET && path == "/stream" {
                            if !enable_connect {
                                // Unified daemon started without --enable-connect.
                                // /stream is only available in Connect mode.
                                return Ok(empty_response(StatusCode::NOT_FOUND));
                            }

                            let pcm_rx = match pcm_rx {
                                Some(rx) => rx,
                                None => return Ok(empty_response(StatusCode::SERVICE_UNAVAILABLE)),
                            };
                            let flush_rx = match flush_rx {
                                Some(rx) => rx,
                                None => return Ok(empty_response(StatusCode::SERVICE_UNAVAILABLE)),
                            };

                            let overflow = connect_overflow.unwrap_or_default();
                            let burst = connect_burst;
                            // 96.4-09 IN-03: the arrival of the request, before the Spirc wait (GH #236 compares it with /control/next).
                            let diag_arrived_mono_ms = diag_mono_ms();

                            // 101-05 D-10 (GH #247): a device known deselected with no pull-back
                            // armed is not made active by waiting; answer at once so LMS goes to the
                            // transfer without the 5 s. The arm is read, never taken here; an arm
                            // older than TRANSFER_PLAY_WINDOW counts as none (101-08 A2-WR-01).
                            let max_wait = stream_spirc_wait(
                                transfer_state.device_deselected.load(Ordering::Acquire),
                                transfer_state.play_arm_fresh(Instant::now()),
                            );
                            if max_wait == 0 && !spirc_active.load(Ordering::Acquire) {
                                log::debug!("{}", deselected_refused_line(diag_arrived_mono_ms));
                                let body = Full::new(Bytes::new())
                                    .map_err(|e| match e {})
                                    .boxed();
                                let resp = Response::builder()
                                    .status(StatusCode::SERVICE_UNAVAILABLE)
                                    .header("Retry-After", "2")
                                    .header("Content-Length", "0")
                                    .body(body)
                                    .expect("static 503 device-deselected builder");
                                return Ok(resp);
                            }

                            // Wait up to 5s for Spirc to become active (Pitfall 2 / T-05-06).
                            let mut waited = 0u32;
                            while !spirc_active.load(Ordering::Acquire) && waited < max_wait {
                                tokio::time::sleep(Duration::from_millis(100)).await;
                                waited += 1;
                            }
                            if !spirc_active.load(Ordering::Acquire) {
                                // D-10 (98-09): INFO, with how long the wait was (100 ms steps).
                                log::info!("{}", get_refused_line(diag_arrived_mono_ms, u64::from(waited) * 100));
                                let body = Full::new(Bytes::new())
                                    .map_err(|e| match e {})
                                    .boxed();
                                let resp = Response::builder()
                                    .status(StatusCode::SERVICE_UNAVAILABLE)
                                    .header("Retry-After", "2")
                                    .header("Content-Length", "0")
                                    .body(body)
                                    .expect("static 503 spirc-inactive builder");
                                return Ok(resp);
                            }

                            // T-05.3-03: health-check for stuck relay_active (> 60s with no data).
                            if relay_active.load(Ordering::Acquire) {
                                let stuck = {
                                    let t = last_data_time.lock().unwrap_or_else(|e| e.into_inner());
                                    t.map(|ts| ts.elapsed() > Duration::from_secs(60)).unwrap_or(false)
                                };
                                if stuck {
                                    log::warn!("[spoton/unified] /stream: relay_active stuck for >60s — force-clearing");
                                    relay_active.store(false, Ordering::Release);
                                }
                            }

                            // Connection takeover: if relay_active is true, the old relay
                            // is likely stale. Force-clear and accept the new connection.
                            let relay_was_active = relay_active.swap(true, Ordering::AcqRel);

                            // M15: claim a new relay generation. The old relay (if any)
                            // observes the mismatch and exits within one loop iteration;
                            // its RelayGuard then leaves relay_active alone.
                            let my_relay_gen = relay_gen.fetch_add(1, Ordering::AcqRel) + 1;
                            // Phase 95 D-04 (GH #236): when this GET claimed the relay.
                            let diag_get_mono_ms = diag_mono_ms();
                            // D-11: the normal path of every skip, so INFO; written after the claim
                            // so it names old and new. The >60 s stuck branch above stays WARN.
                            if relay_was_active {
                                log::info!("{}", relay_takeover_line(my_relay_gen - 1, my_relay_gen));
                            }
                            // D-11 (GH #237): same level as before, now with mono_ms and relay_gen.
                            log::debug!("{}", get_received_line(diag_get_mono_ms, my_relay_gen, diag_arrived_mono_ms));

                            // Reset browse_preempting flag for this new relay session.
                            browse_preempting.store(false, Ordering::Release);

                            // D-10 (98-09): a GET that arrives while the session is paused waits for
                            // audio that only the resume brings; say so once per GET. The read does
                            // not take the flag, the sink's start() still owns the resume credit.
                            if transfer_state.skip_mark.is_paused() {
                                log::info!("{}", relay_waiting_paused_line());
                            }

                            // Wait for OGG headers before draining — on track
                            // transitions LMS reconnects before the sink has
                            // buffered the new track's header pages. Wait for
                            // the sink's completion signal rather than a fixed
                            // page count (Vorbis Comment+Setup may share a page).
                            let mut header_snapshot: Vec<Bytes> = Vec::new();
                            if passthrough {
                                if let Some(ref buf) = ogg_header_buf {
                                    // Quick 261109-f4r (D): Spotify delivers a transfer paused and the
                                    // `resume` follows 2.5 s (normal) to 4 s (slow) later, so the old 3 s
                                    // bound was load-bearing against the normal case and timed out on the
                                    // slow one. squeezelite waits on the socket indefinitely.
                                    header_snapshot = wait_for_ogg_headers(
                                        buf,
                                        ogg_headers_complete.as_deref(),
                                        ogg_header_serial.as_deref(),
                                        Duration::from_secs(OGG_HEADER_WAIT_SECS),
                                    )
                                    .await;
                                }
                            }

                            // Phase 95 D-95-03 (CONN-03): s0 is the serial of the header snapshot
                            // (0 for PCM or without a snapshot). Read the skip mark ONCE, here, after
                            // the header wait: an active mark whose serial is s0 arms the old-serial
                            // drop and suppresses the GH #128 resync below.
                            let diag_s0 = if passthrough {
                                header_snapshot
                                    .iter()
                                    .find_map(|p| ogg_pages(p).first().map(|pg| pg.serial))
                                    .unwrap_or(0)
                            } else {
                                0
                            };
                            let skip_mark_now = transfer_state.skip_mark.active(Instant::now());
                            let skip_start = relay_start_skip(skip_mark_now, diag_s0);

                            // Relay-start backlog: discard what is stale, keep the
                            // audio of the current stream that was pushed while the
                            // GET was on its way (see relay_start_backlog).
                            let (kept_audio, drained) = {
                                let mut rx = pcm_rx.lock().unwrap_or_else(|e| e.into_inner());
                                relay_start_backlog(
                                    &mut rx,
                                    &overflow,
                                    passthrough,
                                    &header_snapshot,
                                    skip_start.drop_serial,
                                )
                            };
                            log::debug!(
                                "[spoton/unified] /stream: relay starting, drained {} stale chunks, kept {} audio chunks",
                                drained, kept_audio.len()
                            );

                            // Quick 261109-f4r (C): tell the sink a fresh relay just started; it
                            // grants the one-off burst credit iff its own timeline is fresh too
                            // (rules at BURST_THRESHOLD_FRAMES). Armed after the backlog drain so
                            // the pages kept above stay at their original pace. 95-10 (L5): a start
                            // inside the skip mark arms with the mark, so the new serial gets the
                            // credit (rules d to f there).
                            if let Some(ref burst) = burst {
                                // 101.1-07 (RR1-WR-01, RR2-IN-01): the pages kept above are part of the new
                                // connection's lead; the sink counts them against the arm's credit, so
                                // they travel with the arm, never after it.
                                relay_start_arm_kept(burst, skip_mark_now, passthrough, kept_audio_frames(&kept_audio));
                                // D-11 (GH #237): the old-track byte count of the PCM generation
                                // line counts from this relay start.
                                let _ = burst.take_relay_bytes();
                            }

                            // GH #128: the relay is now actually about to serve audio.
                            // Push a fresh position notification anchored to THIS moment
                            // — the transfer-time position LMS received via the Playing
                            // event is stale by the whole buffer-fill gap on a mid-song
                            // handoff. Spawned so a slow/unreachable LMS (notify has a
                            // 5s timeout) can never delay the relay itself.
                            // D-95-03: not for a start inside a skip mark (the position LMS
                            // would get is the old track's); every other start keeps it.
                            // D-11 (GH #236): a skip that lands just after this start (the GET beat
                            // LMS's POST) changes the track too, so the resync waits LATE_SKIP_WINDOW
                            // and is dropped when a skip mark arrived meanwhile. The GET itself never
                            // waits: this is a spawned task.
                            let relay_started_at = Instant::now();
                            if !skip_start.resync {
                                log::info!("{}", relay_start_no_resync_line(my_relay_gen, skip_start.gen));
                            } else if let Some(ref lms) = lms_notify {
                                let lms = lms.clone();
                                let resync_mark = Arc::clone(&transfer_state.skip_mark);
                                tokio::spawn(async move {
                                    tokio::time::sleep(LATE_SKIP_WINDOW).await;
                                    let mark = resync_mark.active(Instant::now());
                                    if late_resync_proceeds(mark) {
                                        lms.resync_position_at_relay_start().await;
                                    } else if let Some((gen, _s0)) = mark {
                                        log::info!("{}", resync_cancelled_line(my_relay_gen, gen));
                                    }
                                });
                            }

                            // Phase 95 D-04 (GH #236): serial evidence, diagnostic only (s0 as
                            // computed above, 0 = disarmed).
                            let mut relay_diag =
                                RelayDiag::new(my_relay_gen, diag_s0, diag_get_mono_ms, diag_mono_ms());

                            // Per-connection relay channel: 64 live frames plus room for
                            // the header replay and the kept backlog, which are queued
                            // before the response (and so the reader) exists.
                            let (conn_tx, conn_rx) = mpsc::channel::<Bytes>(
                                64 + header_snapshot.len() + kept_audio.len(),
                            );

                            // Replay snapshotted OGG headers (BOS + Vorbis setup)
                            // before the relay begins. The drain above removed them
                            // from the main channel; the decoder needs them.
                            // D-95-03: not when the snapshot is the pre-skip serial's.
                            if passthrough && !header_snapshot.is_empty() && skip_start.drop_serial.is_none() {
                                let mut replayed = 0u64;
                                'replay: for header_chunk in &header_snapshot {
                                    loop {
                                        match conn_tx.try_send(header_chunk.clone()) {
                                            Ok(()) => { replayed += 1; break; }
                                            Err(tokio::sync::mpsc::error::TrySendError::Full(_)) => {
                                                tokio::time::sleep(Duration::from_millis(1)).await;
                                            }
                                            Err(tokio::sync::mpsc::error::TrySendError::Closed(_)) => {
                                                log::warn!("[spoton/unified] /stream: conn_tx closed during header replay");
                                                break 'replay;
                                            }
                                        }
                                    }
                                }
                                log::debug!("[spoton/unified] /stream: replayed {} OGG header pages", replayed);
                            }

                            // Audio of the current stream that was already queued: it
                            // follows the headers, in order. Capacity was reserved above.
                            for chunk in &kept_audio {
                                if conn_tx.try_send(chunk.clone()).is_err() {
                                    break;
                                }
                                if !passthrough {
                                    if let Some(ref b) = burst {
                                        b.add_relay_bytes(chunk.len() as u64);
                                    }
                                }
                                for ev in relay_diag.observe(chunk, DiagSource::Kept, diag_mono_ms()) {
                                    log::info!("{}", ev.line());
                                }
                            }

                            if let Some(s0) = skip_start.drop_serial {
                                log::info!(
                                    "{}",
                                    skip_filter_armed_line(my_relay_gen, skip_start.gen, s0, "start")
                                );
                            }
                            let mut relay_cursor = RelayCursor {
                                passthrough,
                                // Only pages actually replayed or kept count (D-95-03: the
                                // pre-skip snapshot is replayed by no one, so it never counts).
                                last_serial: kept_audio
                                    .iter()
                                    .rev()
                                    .find_map(|c| last_ogg_serial(c))
                                    .or_else(|| {
                                        if skip_start.drop_serial.is_some() {
                                            None
                                        } else {
                                            header_snapshot.iter().rev().find_map(|c| last_ogg_serial(c))
                                        }
                                    })
                                    .unwrap_or(0),
                                headers: match (&ogg_header_buf, &ogg_header_serial, &ogg_headers_complete) {
                                    (Some(b), Some(s), Some(c)) if passthrough => Some(RelayHeaders {
                                        buf: Arc::clone(b),
                                        serial: Arc::clone(s),
                                        complete: Arc::clone(c),
                                    }),
                                    _ => None,
                                },
                                skip: {
                                    let f = SkipFilter::at_start(
                                        Arc::clone(&transfer_state.skip_mark),
                                        &skip_start,
                                        my_relay_gen,
                                        relay_started_at,
                                    );
                                    // D-11: the loop arm may hand the sink a late skip credit.
                                    match burst {
                                        Some(ref b) => f.with_burst(Arc::clone(b)),
                                        None => f,
                                    }
                                },
                            };

                            let pcm_rx_clone = Arc::clone(&pcm_rx);
                            let overflow_clone = Arc::clone(&overflow);
                            let flush_rx_clone = Arc::clone(&flush_rx);
                            let relay_active_clone = Arc::clone(&relay_active);
                            let relay_gen_clone = Arc::clone(&relay_gen);
                            let last_data_time_clone = Arc::clone(&last_data_time);
                            let browse_preempting_clone = Arc::clone(&browse_preempting);
                            let last_activity_relay = Arc::clone(&last_activity);
                            // D-11 (GH #237): PCM bytes the relay sends feed the sink's old-track count.
                            let relay_bytes_burst = if passthrough { None } else { burst.as_ref().map(Arc::clone) };
                            tokio::spawn(async move {
                                // M15: the guard clears relay_active only if this relay is
                                // still the current generation — a superseded relay's guard
                                // must not clear the flag out from under the new relay.
                                struct RelayGuard {
                                    active: Arc<AtomicBool>,
                                    gen: Arc<AtomicU64>,
                                    my_gen: u64,
                                }
                                impl Drop for RelayGuard {
                                    fn drop(&mut self) {
                                        if self.gen.load(Ordering::Acquire) == self.my_gen {
                                            self.active.store(false, Ordering::Release);
                                        }
                                    }
                                }
                                let _guard = RelayGuard {
                                    active: Arc::clone(&relay_active_clone),
                                    gen: Arc::clone(&relay_gen_clone),
                                    my_gen: my_relay_gen,
                                };

                                let mut last_seen_gen: u64 = {
                                    let rx = flush_rx_clone.lock().unwrap_or_else(|e| e.into_inner());
                                    let val: u64 = *rx.borrow();
                                    drop(rx);
                                    val
                                };

                                loop {
                                    // Pitfall 2: Browse preemption — exit relay cleanly when Browse
                                    // takes over (D-10). browse_preempting is set before the Browse
                                    // handler pauses Spirc; relay exits so conn_tx is dropped,
                                    // sending EOF on /stream to LMS, freeing relay_active.
                                    if browse_preempting_clone.load(Ordering::Acquire) {
                                        log::debug!("[spoton/unified] /stream: browse_preempting — relay exiting");
                                        break;
                                    }

                                    // M15: a newer /stream connection has taken over — exit so
                                    // both relays do not poll the shared pcm_rx.
                                    if relay_gen_clone.load(Ordering::Acquire) != my_relay_gen {
                                        log::debug!("[spoton/unified] /stream: relay generation superseded — relay exiting");
                                        break;
                                    }

                                    // Seek flush: poll before each read (`seek_flush_drain`).
                                    let flush_pending = {
                                        let rx = flush_rx_clone.lock().unwrap_or_else(|e| e.into_inner());
                                        let changed = rx.has_changed().unwrap_or(false);
                                        drop(rx);
                                        changed
                                    };
                                    if flush_pending {
                                        let new_gen = {
                                            let mut rx = flush_rx_clone.lock().unwrap_or_else(|e| e.into_inner());
                                            let val: u64 = *rx.borrow_and_update();
                                            drop(rx);
                                            val
                                        };
                                        if new_gen > last_seen_gen {
                                            let dropped = {
                                                let mut rx = pcm_rx_clone.lock().unwrap_or_else(|e| e.into_inner());
                                                seek_flush_drain(&mut rx, relay_cursor.passthrough)
                                            };
                                            last_seen_gen = new_gen;
                                            // The old drain wrote no line (GH #247: nothing in the
                                            // log said why queued pages were gone).
                                            log::log!(seek_flush_level(dropped), "{}", seek_flush_line(my_relay_gen, new_gen, dropped));
                                        }
                                    }

                                    let step = {
                                        let mut rx = pcm_rx_clone.lock().unwrap_or_else(|e| e.into_inner());
                                        relay_step(&mut rx, &overflow_clone, &mut relay_cursor)
                                    };
                                    match step {
                                        RelayStep::Chunk(bytes) => {
                                            for ev in relay_diag.observe(&bytes, DiagSource::Live, diag_mono_ms()) {
                                                log::info!("{}", ev.line());
                                            }
                                            let sent_len = bytes.len() as u64;
                                            if conn_tx.send(bytes).await.is_err() {
                                                log::debug!("[spoton/unified] /stream: relay client disconnected");
                                                break;
                                            }
                                            if let Some(ref b) = relay_bytes_burst {
                                                b.add_relay_bytes(sent_len);
                                            }
                                            *last_data_time_clone.lock().unwrap_or_else(|e| e.into_inner()) = Some(Instant::now());
                                            *last_activity_relay.lock().unwrap_or_else(|e| e.into_inner()) = Instant::now();
                                        }
                                        RelayStep::Replay(pages) => {
                                            let mut gone = false;
                                            for page in pages {
                                                for ev in relay_diag.observe(&page, DiagSource::Live, diag_mono_ms()) {
                                                    log::info!("{}", ev.line());
                                                }
                                                if conn_tx.send(page).await.is_err() {
                                                    gone = true;
                                                    break;
                                                }
                                            }
                                            if gone {
                                                log::debug!("[spoton/unified] /stream: relay client disconnected");
                                                break;
                                            }
                                        }
                                        RelayStep::Idle => {
                                            tokio::time::sleep(Duration::from_millis(1)).await;
                                        }
                                    }
                                }
                            });

                            let stream = TokioStreamExt::map(ReceiverStream::new(conn_rx), |chunk| {
                                Ok::<Frame<Bytes>, hyper::Error>(Frame::data(chunk))
                            });
                            let body = BodyExt::boxed(StreamBody::new(stream));

                            let content_type = if passthrough {
                                "audio/ogg"
                            } else {
                                "audio/L16;rate=44100;channels=2"
                            };
                            let resp = Response::builder()
                                .status(StatusCode::OK)
                                .header("Content-Type", content_type)
                                .body(body)
                                .expect("stream response builder");
                            return Ok(resp);
                        }

                        // ---- GET /track/{id} or /episode/{id} — Browse decode ----
                        let (content_prefix, content_id_raw) =
                            if method == Method::GET && path.starts_with("/track/") {
                                ("track", &path["/track/".len()..])
                            } else if method == Method::GET && path.starts_with("/episode/") {
                                ("episode", &path["/episode/".len()..])
                            } else {
                                ("", "")
                            };
                        if !content_prefix.is_empty() {
                            let track_id_raw = content_id_raw;

                            // T-29-01 (mitigate): validate track ID as [A-Za-z0-9]+ before
                            // building SpotifyUri (same as browse.rs line 250).
                            if track_id_raw.is_empty() || !track_id_raw.chars().all(|c| c.is_ascii_alphanumeric()) {
                                log::warn!("[spoton/unified] rejected invalid track ID: {:?}", track_id_raw);
                                return Ok(empty_response(StatusCode::BAD_REQUEST));
                            }

                            // Parse optional ?start_position=N query parameter (seconds as f64).
                            let start_position_ms: u32 = req.uri().query()
                                .and_then(|q| {
                                    q.split('&')
                                        .find(|kv| kv.starts_with("start_position="))
                                        .and_then(|kv| kv.strip_prefix("start_position="))
                                        .and_then(|v| v.parse::<f64>().ok())
                                })
                                .map(|secs| {
                                    if secs < 0.0 { 0u32 } else { (secs * 1000.0).min(u32::MAX as f64) as u32 }
                                })
                                .unwrap_or(0);

                            let track_id = track_id_raw.to_owned();
                            let content_type = content_prefix.to_owned();
                            log::debug!("[spoton/unified] GET /{}/{} start_position_ms={}", content_type, track_id, start_position_ms);

                            // Wait for ongoing session reconnect before using the session.
                            if browse_reconnect_pending.load(Ordering::Acquire) {
                                log::debug!("[spoton/unified] /track: waiting for session reconnect...");
                                for _ in 0..50 {
                                    tokio::time::sleep(Duration::from_millis(100)).await;
                                    if !browse_reconnect_pending.load(Ordering::Acquire) { break; }
                                }
                                if browse_reconnect_pending.load(Ordering::Acquire) {
                                    log::warn!("[spoton/unified] /track: reconnect timed out after 5s — returning 503");
                                    return Ok(empty_response(StatusCode::SERVICE_UNAVAILABLE));
                                }
                            }

                            // T-30-05 (mitigate): increment browse_abort_gen to signal any
                            // in-flight /track/ task that it has been superseded by this request.
                            // fetch_add returns the OLD value; after our increment the counter is
                            // my_gen + 1. A subsequent request will push it to my_gen + 2 or higher.
                            let my_gen = browse_abort_gen.fetch_add(1, Ordering::SeqCst);

                            // D-10: Browse has priority. If Connect is active, pause Spirc first.
                            // Pitfall 3: Check ActiveMode mutex before proceeding.
                            // Pitfall 2: Set browse_preempting BEFORE pausing Spirc so the relay
                            //            exits cleanly before pcm_tx drains (race-free teardown).
                            {
                                let mut mode = mode_state.lock().await;
                                if *mode == ActiveMode::Connect {
                                    // Signal the /stream relay to exit (Pitfall 2).
                                    browse_preempting.store(true, Ordering::Release);

                                    // Shut down Spirc completely so no Connect events
                                    // leak into Browse mode (metadata, skip, control).
                                    // ZeroConf re-creates Spirc when the user re-selects
                                    // the device in the Spotify app.
                                    if let Ok(mut guard) = spirc_handle.lock() {
                                        if let Some(ref spirc) = *guard {
                                            let _ = spirc.shutdown();
                                        }
                                        *guard = None;
                                    }
                                    recovery_shared.clear_active(&spirc_active);
                                    log::info!("[spoton/unified] Browse preempting Connect -- Spirc shut down");
                                }
                                *mode = ActiveMode::Browse(track_id.clone());
                            }

                            // Per-request PCM channel.
                            let (pcm_tx, mut pcm_rx) = mpsc::channel::<Bytes>(256);

                            // Status channel: the verdict of serve_track_request (404 Unavailable,
                            // 409 superseded) when it ends.
                            let (status_tx, mut status_rx) = tokio::sync::oneshot::channel::<StatusCode>();

                            // 89-09: tells the serve task that the handler gave up at
                            // BROWSE_FIRST_SIGNAL_BOUND (notify_one keeps a permit, so the order of
                            // the two tasks does not matter).
                            let give_up = Arc::new(tokio::sync::Notify::new());
                            let give_up_for_task = Arc::clone(&give_up);

                            // H13: shared slot for the cancel-listener's abort handle. The serve
                            // task must be spawned FIRST (it consumes pcm_tx by move) so its
                            // AbortHandle exists when the cancel listener is spawned; the serve
                            // task in turn needs to abort the cancel listener from its tail —
                            // this Option slot resolves the ordering.
                            let cancel_listener_abort: Arc<std::sync::Mutex<Option<tokio::task::AbortHandle>>> =
                                Arc::new(std::sync::Mutex::new(None));

                            let session_snap = {
                                let s = session.lock().await;
                                s.clone()
                            };
                            // 89 review WR-04: the refused-key count of the session this load
                            // uses, before it asks for its key; read again at a 404 verdict.
                            let key_session = session_snap.clone();
                            let denials_before = key_session.audio_key().consecutive_denials();
                            let track_id_for_task = track_id.clone();
                            let content_type_for_task = content_type.clone();
                            let mode_state_for_task = Arc::clone(&mode_state);
                            let cancel_listener_abort_for_task = Arc::clone(&cancel_listener_abort);
                            let browse_abort_gen_task = Arc::clone(&browse_abort_gen);
                            let serve_task = tokio::spawn(async move {
                                // T-30-05 (mitigate): pre-spawn supersession check.
                                // If another /track/ request arrived while we were setting up
                                // (e.g. acquiring the session lock), abort before Player::load().
                                // Our increment set the counter to my_gen + 1; if it's already
                                // higher, a newer request has arrived and superseded us.
                                // H11: signal supersession as 409 CONFLICT — NOT 404 — so the
                                // outer handler does not count it as a browse failure (rapid
                                // skipping must not tear down a healthy session).
                                let current_gen = browse_abort_gen_task.load(Ordering::SeqCst);
                                if current_gen > my_gen + 1 {
                                    log::info!(
                                        "[spoton/unified] /track/{}: superseded by newer request (gen {} > {}+1) — aborting before Player::load",
                                        track_id_for_task, current_gen, my_gen
                                    );
                                    drop(pcm_tx);
                                    if let Some(h) = cancel_listener_abort_for_task
                                        .lock().unwrap_or_else(|e| e.into_inner()).take() {
                                        h.abort();
                                    }
                                    let _ = status_tx.send(StatusCode::CONFLICT);
                                    return;
                                }

                                // 89-09: the serve future owns the Player. It is boxed so that a
                                // give-up can hand it to the blocking pool: dropping a Player joins
                                // its threads, and its load thread runs until the load ends (up to
                                // about 58 s in a key back-off). Dropped on an async worker, that
                                // wait would stall the HTTP server (on a four-core host after four
                                // give-ups).
                                let content_type_for_serve = content_type_for_task.clone();
                                let track_id_for_serve = track_id_for_task.clone();
                                let mut serve: std::pin::Pin<Box<dyn std::future::Future<Output = StatusCode> + Send>> = Box::pin(async move {
                                    serve_track_request(&content_type_for_serve, &track_id_for_serve, session_snap, pcm_tx, start_position_ms, passthrough, bitrate, enable_normalisation).await
                                });
                                let status = tokio::select! {
                                    status = &mut serve => status,
                                    _ = give_up_for_task.notified() => {
                                        log::debug!("[spoton/unified] /track/{}: load abandoned at the bound, the Player is dropped off the async workers", track_id_for_task);
                                        tokio::task::spawn_blocking(move || drop(serve));
                                        StatusCode::GATEWAY_TIMEOUT
                                    }
                                };

                                // T-30-05 (informational): post-load gen check.
                                // serve_track_request drops pcm_tx when it returns, causing
                                // ReceiverStream EOF on the response side automatically.
                                // Log if we were superseded mid-stream for diagnostics.
                                let post_gen = browse_abort_gen_task.load(Ordering::SeqCst);
                                if post_gen > my_gen + 1 {
                                    log::debug!(
                                        "[spoton/unified] /track/{}: superseded during streaming (gen {} > {}+1)",
                                        track_id_for_task, post_gen, my_gen
                                    );
                                }
                                // Abort the cancel listener — serve is done, nothing to cancel.
                                if let Some(h) = cancel_listener_abort_for_task
                                    .lock().unwrap_or_else(|e| e.into_inner()).take() {
                                    h.abort();
                                }
                                // H12: only reset the mode if it still holds OUR track — a newer
                                // request may already have installed ITS track in the mode, and
                                // resetting it to Idle would corrupt Connect/Browse arbitration.
                                {
                                    let mut mode = mode_state_for_task.lock().await;
                                    if matches!(*mode, ActiveMode::Browse(ref t) if *t == track_id_for_task) {
                                        *mode = ActiveMode::Idle;
                                        log::debug!("[spoton/unified] Browse track completed — mode set to Idle");
                                    }
                                }
                                let _ = status_tx.send(status);
                            });
                            let serve_abort = serve_task.abort_handle();

                            // H13: the cancel listener aborts the SERVE TASK itself. Aborting
                            // drops the ORIGINAL pcm_tx held inside serve_track_request, which
                            // produces a real EOF on /track for LMS. (The old code dropped a
                            // CLONE of pcm_tx — a no-op, since serve kept the original sender
                            // and LMS held on to the dead stream.)
                            // Mode reset is intentionally NOT done on this path: browse_cancel
                            // is only notified from Spirc-takeover paths, and every one of them
                            // sets ActiveMode::Connect itself right after notify_waiters().
                            let cancel = Arc::clone(&browse_cancel);
                            let cancel_task = tokio::spawn(async move {
                                cancel.notified().await;
                                log::debug!("[spoton/unified] /track: browse_cancel notified — aborting serve task (EOF to LMS)");
                                serve_abort.abort();
                            });
                            let cancel_abort = cancel_task.abort_handle();
                            *cancel_listener_abort.lock().unwrap_or_else(|e| e.into_inner()) = Some(cancel_abort.clone());
                            // Close the registration race: if serve finished before the listener
                            // handle was stored, the tail's take() found None — abort it now so
                            // the listener does not linger waiting on browse_cancel.
                            if serve_task.is_finished() {
                                cancel_abort.abort();
                            }

                            // 89-09 (ACC-02): answer on the Player's first real signal, never on a
                            // timer. 200 only with the first audio chunk in hand; a verdict is
                            // answered as what it is however late it comes; without either the
                            // request gives up at BROWSE_FIRST_SIGNAL_BOUND.
                            let waited_from = Instant::now();
                            let first_signal = browse_first_signal(&mut pcm_rx, &mut status_rx, BROWSE_FIRST_SIGNAL_BOUND).await;

                            // H11: supersession is signalled as 409 CONFLICT and is NOT a
                            // browse failure — rapid skipping produces supersessions as a
                            // matter of course, and counting them tore down healthy sessions
                            // after only 2 skips. No failure-counter increment, no reconnect
                            // trigger, no mode touch (the newer request owns the mode; the
                            // superseded response goes to a connection LMS already abandoned).
                            if first_signal == BrowseFirstSignal::Verdict(StatusCode::CONFLICT) {
                                log::info!("[spoton/unified] /track/{}: superseded — 409, not counted as failure", track_id);
                                cancel_abort.abort();
                                return Ok(empty_response(StatusCode::CONFLICT));
                            }

                            if first_signal == BrowseFirstSignal::Verdict(StatusCode::NOT_FOUND) {
                                // Phase 88 Pitfall 4, redone for 89-09: a refused audio key during
                                // the fork's #1844 back-off cannot land here as code 2. The Player
                                // load path awaits `audio_key().request()` (playback/src/player.rs),
                                // which waits out every back-off (3, 5, 10 s ...) and asks again up
                                // to seven times; it hands the refusal back only after about 58 s,
                                // and this request gave up at BROWSE_FIRST_SIGNAL_BOUND (10 s) long
                                // before, in the NoAnswer arm below, which does not count.
                                // `try_request`, the call that answers at once during a back-off,
                                // has no caller in the Player. Pinned by
                                // browse_first_signal_bound_sits_between_the_three_clocks.
                                //
                                // Phase 89 (ACC-02): a code-1 (any non-2) refusal lands here,
                                // because the fork returns it at once and the load then fails on
                                // the undecrypted file, however long the load took. It is
                                // told apart through the core counter, per request (89 review
                                // WR-04, BrowseKeyRefusals): a 404 whose load saw a refusal, or
                                // that retries a refused title, says nothing about the session
                                // and is not counted toward the reconnect (a refused key is no
                                // dead session). A 404 with 0 denials, or one whose load saw
                                // none (a key timeout on a dead channel), counts as before.
                                let denials = key_session.audio_key().consecutive_denials();
                                let counts = BROWSE_KEY_REFUSALS
                                    .lock()
                                    .unwrap_or_else(|e| e.into_inner())
                                    .counts_toward_reconnect(&track_id, denials_before, denials);
                                let fails = if counts {
                                    let fails = consecutive_browse_fails.fetch_add(1, Ordering::SeqCst) + 1;
                                    log::info!("[spoton/unified] track unavailable — returning 404 (consecutive_fails={})", fails);
                                    fails
                                } else {
                                    log::info!(
                                        "[spoton/unified] track unavailable after a refused audio key - 404, not counted toward reconnect (audio_key_denials={})",
                                        denials
                                    );
                                    0
                                };
                                cancel_abort.abort();
                                // Reset mode to Idle since the track failed.
                                // H12: only when the mode still holds OUR track — a newer
                                // request may already have installed its own track.
                                {
                                    let mut mode = mode_state.lock().await;
                                    if matches!(*mode, ActiveMode::Browse(ref t) if *t == track_id) {
                                        *mode = ActiveMode::Idle;
                                    }
                                }
                                // Trigger session reconnect after 2+ consecutive failures.
                                // Single failure = likely genuinely unavailable track.
                                // Multiple failures = likely dead session (audio key channel closed).
                                if counts && fails >= 2 && !browse_reconnect_pending.swap(true, Ordering::AcqRel) {
                                    log::warn!("[spoton/unified] {} consecutive Browse failures — triggering session reconnect", fails);
                                    browse_reconnect_signal.notify_one();
                                }
                                return Ok(empty_response(StatusCode::NOT_FOUND));
                            }

                            // 89-09: the remaining signals. A 200 goes out only with audio in hand,
                            // with one exception that is kept as it was (the takeover abort).
                            let first_chunk = match first_signal {
                                BrowseFirstSignal::Verdict(status) => {
                                    // The Player ended the title without a single audio byte and
                                    // without calling it unavailable (EndOfTrack or Stopped before any
                                    // audio, a URI the core rejects, a closed event channel). No 2xx:
                                    // LMS would start the empty stream as a short track. Not a 404
                                    // either: nothing here gets better by asking again, LMS moves on.
                                    let answer = status_for_an_end_without_audio(status);
                                    log::info!(
                                        "[spoton/unified] track unavailable: the Player ended the title without audio (status {}) - answering {}",
                                        status.as_u16(), answer.as_u16()
                                    );
                                    cancel_abort.abort();
                                    {
                                        let mut mode = mode_state.lock().await;
                                        if matches!(*mode, ActiveMode::Browse(ref t) if *t == track_id) {
                                            *mode = ActiveMode::Idle;
                                        }
                                    }
                                    return Ok(empty_response(answer));
                                }
                                BrowseFirstSignal::NoAnswer => {
                                    // Neither audio nor a verdict within the bound: the request gives up
                                    // with the 404 the plugin retries (3 x 2 s, then skip). It says nothing
                                    // about the session, so the reconnect counter is neither raised nor
                                    // reset (Phase 88 Pitfall 4: a key back-off ends here, never in the
                                    // counted arm above). The load itself cannot be cancelled; the serve
                                    // task drops its Player off the async workers.
                                    log::warn!(
                                        "[spoton/unified] track unavailable: no audio and no verdict from the Player within {} s - 404, not counted toward reconnect, load abandoned",
                                        BROWSE_FIRST_SIGNAL_BOUND.as_secs()
                                    );
                                    give_up.notify_one();
                                    cancel_abort.abort();
                                    {
                                        let mut mode = mode_state.lock().await;
                                        if matches!(*mode, ActiveMode::Browse(ref t) if *t == track_id) {
                                            *mode = ActiveMode::Idle;
                                        }
                                    }
                                    return Ok(empty_response(StatusCode::NOT_FOUND));
                                }
                                BrowseFirstSignal::Aborted => {
                                    // The serve task was dropped before any audio and without a
                                    // verdict: the Connect takeover listener aborted it (H13). Answered
                                    // as before 89-09, 200 with a body that is already closed. An error
                                    // status here would make LMS ask for the next title, and that
                                    // request would preempt the Connect session that just took over
                                    // (D-10). The counter is not reset (WR-01).
                                    log::debug!("[spoton/unified] /track/{}: serve task dropped before any audio (takeover) - 200 with a closed body", track_id);
                                    None
                                }
                                BrowseFirstSignal::Audio(chunk) => {
                                    log::debug!(
                                        "[spoton/unified] /track/{}: first audio after {} ms - 200",
                                        track_id, waited_from.elapsed().as_millis()
                                    );
                                    // A title that sends audio is a live session.
                                    consecutive_browse_fails.store(0, Ordering::SeqCst);
                                    Some(chunk)
                                }
                            };
                            // Phase 36: update activity timestamp on successful Browse track
                            { *last_activity.lock().unwrap_or_else(|e| e.into_inner()) = Instant::now(); }

                            // Build streaming response: the first chunk, then the rest of the channel.
                            let body = browse_audio_body(first_chunk, pcm_rx);

                            let content_type = if passthrough {
                                "audio/ogg"
                            } else {
                                "audio/L16;rate=44100;channels=2"
                            };
                            let resp = Response::builder()
                                .status(StatusCode::OK)
                                .header("Content-Type", content_type)
                                .body(body)
                                .expect("browse stream response builder");

                            return Ok(resp);
                        }

                        // ---- POST /control/* — Spirc commands ----
                        if method == Method::POST && path.starts_with("/control/") {
                            if !enable_connect {
                                return Ok(empty_response(StatusCode::NOT_FOUND));
                            }

                            let cmd = &path["/control/".len()..];

                            // T-29-02 (mitigate): reuse connect.rs control dispatch with full
                            // validation (volume clamped, seek validated as u32).
                            let body_bytes = {
                                use http_body_util::{BodyExt as _, Limited};
                                match Limited::new(req.into_body(), 4096).collect().await {
                                    Ok(collected) => collected.to_bytes(),
                                    Err(_) => Bytes::new(),
                                }
                            };

                            // D-03: /control/transfer pulls a moved session back. It has
                            // its own status mapping (transfer_status) and never goes
                            // through control_status: inactive is its precondition, so the
                            // 409-when-inactive rule must not apply (Pitfall 5, GH #223).
                            if cmd == "transfer" {
                                let status = dispatch_transfer(&spirc_handle, &transfer_state, recovery_shared.is_recovering());
                                let mut builder = Response::builder()
                                    .status(status)
                                    .header("Content-Length", "0");
                                if status == StatusCode::SERVICE_UNAVAILABLE {
                                    builder = builder.header("Retry-After", "2");
                                }
                                let body = Full::new(Bytes::new())
                                    .map_err(|e| match e {})
                                    .boxed();
                                return Ok(builder
                                    .body(body)
                                    .expect("transfer response builder"));
                            }

                            // Phase 95 D-04 (GH #236): receipt time and the sink's OGG serial,
                            // both taken BEFORE the dispatch (diagnostic only).
                            let diag_skip_mono_ms = diag_mono_ms();
                            // 101.1-08 (repair, GH #251): receipt of /control/play, stamped in the
                            // "play" arm below, taken by the sink's start() for the resume lag.
                            let play_received = Instant::now();
                            let diag_sink_serial = ogg_header_serial
                                .as_ref()
                                .map(|s| s.load(Ordering::Acquire))
                                .unwrap_or(0);
                            // 101-08 A2-CR-02, RR1-WR-A2-2: the landing counter is read before the dispatch and a
                            // dispatched next/prev arms the mark with it (dispatch_with_skip_mark).
                            let (status, outcome, armed_gen) = dispatch_with_skip_mark(
                                &transfer_state.skip_mark,
                                cmd,
                                diag_sink_serial,
                                || {
                                    let spirc_guard = match spirc_handle.lock() {
                                        Ok(g) => g,
                                        Err(_) => return (StatusCode::SERVICE_UNAVAILABLE, None),
                                    };
                                    // GH #207: while recovering nothing is dispatched (the old Spirc is
                                    // being woken, the new one is not up): control_status answers 503.
                                    let recovering = recovery_shared.is_recovering();
                                    // 101-08 A2-WR-03: held back while a pull-back is pending.
                                    let held = hold_for_pull_back(
                                        cmd,
                                        spirc_active.load(Ordering::Acquire),
                                        transfer_state.play_arm_fresh(Instant::now()),
                                    );
                                    if held && !recovering {
                                        log::info!("[spoton/unified] /control/{cmd}: held back - pull-back pending, not dispatched");
                                    }
                                    let result = if recovering || held {
                                        None
                                    } else if let Some(spirc) = spirc_guard.as_ref() {
                                        match cmd {
                                            "pause" => spirc.pause().ok(),
                                            "play" => {
                                                transfer_state.skip_mark.note_play_receipt(play_received);
                                                spirc.play().ok()
                                            }
                                            "next" => spirc.next().ok(),
                                            "prev" => spirc.prev().ok(),
                                            "volume" => {
                                                // T-29-02 (mitigate): parse volume as u64, clamp 0..=100,
                                                // convert to 0..=65535 range.
                                                if let Ok(json_val) = serde_json::from_slice::<serde_json::Value>(&body_bytes) {
                                                    if let Some(vol) = json_val.get("volume").and_then(|v| v.as_u64().or_else(|| v.as_str().and_then(|s| s.parse().ok()))) {
                                                        let vol_clamped = vol.min(100) as u32;
                                                        let vol_u16 = (vol_clamped * 65535 / 100) as u16;
                                                        spirc.set_volume(vol_u16).ok()
                                                    } else {
                                                        None
                                                    }
                                                } else {
                                                    None
                                                }
                                            }
                                            "seek" => {
                                                // T-29-03 (mitigate): parse position_ms as u64, reject if >u32::MAX.
                                                if let Ok(json_val) = serde_json::from_slice::<serde_json::Value>(&body_bytes) {
                                                    if let Some(pos) = json_val.get("position_ms").and_then(|v| v.as_u64().or_else(|| v.as_str().and_then(|s| s.parse().ok()))) {
                                                        if let Ok(pos_u32) = u32::try_from(pos) {
                                                            spirc.set_position_ms(pos_u32).ok()
                                                        } else {
                                                            None
                                                        }
                                                    } else {
                                                        None
                                                    }
                                                } else {
                                                    None
                                                }
                                            }
                                            _ => None,
                                        }
                                    } else {
                                        None
                                    };
                                    drop(spirc_guard);

                                    // GH #159: a transport command that Spirc drops because the
                                    // device is not the active Connect target must NOT look like
                                    // success to the Perl side. Note the fork's Spirc handle only
                                    // returns Err when the command CHANNEL is closed — the
                                    // "SpircCommand::X will be ignored while Not Active" drop
                                    // happens asynchronously inside the Spirc task AFTER a
                                    // successful send, so `result.is_some()` alone cannot detect
                                    // it. The spirc_active flag (cleared on SessionDisconnected,
                                    // which the fork emits from handle_disconnect() whenever the
                                    // device stops being the active target) is the authoritative
                                    // signal. Outside a pending pull-back the command is still
                                    // dispatched above regardless: Spirc ignores it while Not
                                    // Active, and if the flag is momentarily stale the dispatch
                                    // keeps behavior identical to before. 101-08 A2-WR-03: since
                                    // #1885 Spirc does NOT ignore it while its transfer POST is
                                    // pending - it defers it to the pulled-back session - so in
                                    // that window (inactive, fresh pull-back arm) the transport
                                    // commands are held back above and answer the same status
                                    // without the dispatch (hold_for_pull_back).
                                    let active = !held && spirc_active.load(Ordering::Acquire);
                                    let status = control_status(recovering, active, result.is_some() || held, cmd);
                                    if let Some(line) = skip_received_line(
                                        cmd,
                                        diag_skip_mono_ms,
                                        diag_sink_serial,
                                        result.is_some(),
                                        status.as_u16(),
                                    ) {
                                        log::info!("{}", line);
                                    }
                                    (status, Some((active, result.is_some())))
                                },
                            );
                            let Some((active, dispatched)) = outcome else {
                                return Ok(Response::builder()
                                    .status(StatusCode::SERVICE_UNAVAILABLE)
                                    .body(BoxBody::new(Full::new(Bytes::from("Spirc mutex poisoned")).map_err(|e| match e {})))
                                    .unwrap());
                            };
                            // Phase 95 D-95-03 (CONN-03): a next/prev that reached a live Spirc
                            // (204) leaves the time-limited skip mark for the /stream relay. The
                            // serial is the one read BEFORE the dispatch, i.e. the pre-skip one.
                            if let Some(gen) = armed_gen {
                                log::info!("{}", skip_mark_armed_line(cmd, gen, diag_sink_serial));
                            }
                            if status == StatusCode::CONFLICT {
                                log::warn!(
                                    "[spoton/unified] /control/{cmd}: 409 — device is not \
                                     the active Connect target (GH #159, spirc_active={}, \
                                     dispatched={})",
                                    active, dispatched
                                );
                            }

                            let body = Full::new(Bytes::new())
                                .map_err(|e| match e {})
                                .boxed();
                            let mut builder = Response::builder()
                                .status(status)
                                .header("Content-Length", "0");
                            if status == StatusCode::SERVICE_UNAVAILABLE {
                                builder = builder.header("Retry-After", "2");
                            }
                            let resp = builder
                                .body(body)
                                .expect("control response builder");
                            return Ok(resp);
                        }

                        // ---- 404 for everything else ----
                        Ok(empty_response(StatusCode::NOT_FOUND))
                    }
                });

                let io = TokioIo::new(stream);
                let conn = HyperHttp1::Builder::new().serve_connection(io, svc);
                let fut = graceful.watch(conn);
                tokio::spawn(async move {
                    let _ = fut.await;
                });
            }
            _ = &mut shutdown_rx => {
                break;
            }
        }
    }

    // Give in-progress Browse requests up to 5s to complete (D-11 graceful shutdown).
    // M18: BOUNDED — graceful.shutdown() waits for ALL watched connections, and an
    // active /stream connection is long-lived, so an unbounded await hangs forever.
    if tokio::time::timeout(Duration::from_secs(5), graceful.shutdown()).await.is_err() {
        log::warn!("[spoton/unified] graceful shutdown timed out after 5s — long-lived connections abandoned");
    }
}

// -------------------------------------------------------------------------
// run_unified — main orchestrator
// -------------------------------------------------------------------------

/// Run the unified Browse+Connect daemon.
///
/// Startup sequence:
///   1. Cache + Credentials
///   2. FNV-1a device_id (cache_dir + player_mac)
///   3. Session::new + session.connect() — IMMEDIATE (D-03)
///   4. Port binding + stream_port=N announcement (D-04, Pitfall 4)
///   5. Shared state initialisation (mode_state, spirc_active, spirc_handle, browse_cancel)
///   6. [if enable_connect] PassthroughMixer + Connect Player (UnifiedHttpStreamSink) + LMS + Spirc
///   7. Spirc event watcher — D-09 takeover + spirc_active updates
///   8. Spawn unified_http_server (combined routes)
///   9. Main event loop (Spirc task + ZeroConf reconnect + ctrl_c)
///  10. Graceful shutdown
// unused_assignments: variables declared before the if/else branch are assigned None in the
// else branch for definite-assignment safety; those assignments are intentionally unused because
// the else branch doesn't use those values (it only runs the HTTP server + ctrl_c wait).
#[allow(unused_assignments)]
pub async fn run_unified(
    cache_dir: &str,
    device_name: &str,
    player_mac: Option<&str>,
    lms_host_port: Option<&str>,
    lms_auth: Option<&str>,
    enable_connect: bool,
    disable_discovery: bool,
    buffer_latency_ms: u64,
    autoplay: Option<bool>,
    initial_volume: Option<u16>,
    passthrough: bool,
    bitrate_kbps: u32,
    enable_normalisation: bool,
) -> Result<(), Box<dyn std::error::Error>> {
    // Issue #97: convert kbps to librespot Bitrate enum once, reuse everywhere.
    let bitrate_enum = match bitrate_kbps {
        96 => Bitrate::Bitrate96,
        160 => Bitrate::Bitrate160,
        _ => Bitrate::Bitrate320,
    };
    log::info!("[spoton/unified] Bitrate: {} kbps", bitrate_kbps);
    // D-11 (GH #237): what the daemon actually runs with.
    log::info!(
        "{}",
        start_settings_line(
            passthrough,
            bitrate_kbps,
            enable_normalisation,
            device_name,
            &version_field(std::env::var("SPOTON_PLUGIN_VERSION").ok().as_deref()),
            &version_field(Some(env!("CARGO_PKG_VERSION"))),
            &version_field(option_env!("SPOTON_FORK_REV")),
        )
    );
    log::info!(
        "[spoton/unified] --buffer-latency-ms {} accepted but inert: the Connect sink \
         paces at 1x and no longer holds the first page after start() back",
        buffer_latency_ms
    );

    // 1. Cache + Credentials
    //    Third arg (audio_path = Some(cache_dir)) enables audio key cache (D-02).
    let cache = Cache::new(Some(cache_dir), None::<&str>, Some(cache_dir), None)?;
    let credentials = match cache.credentials() {
        Some(c) => c,
        None => {
            return Err(format!(
                "No cached credentials in '{}'. Run --authenticate or --discover-once first.",
                cache_dir
            ).into());
        }
    };

    // Phase 14 (Credential Isolation): reconnect cache WITHOUT credentials_location.
    // Spirc::new() always calls session.connect(creds, store_credentials=true), so
    // the only way to prevent credential overwrite on reconnect (ZeroConf from a
    // different user, Spirc death, Browse failure) is to strip credentials_location
    // from the cache. Audio key caching is preserved via audio_path.
    let reconnect_cache = Cache::new(None::<&str>, None::<&str>, Some(cache_dir), None)?;

    // 2. Device ID — FNV-1a hash of cache_dir + player_mac (same as connect.rs lines 878-885).
    //    Ensures per-player uniqueness even when sharing the same Spotify account.
    let device_id_shared = {
        let mut h: u64 = 14695981039346656037;
        for b in cache_dir.as_bytes() { h ^= *b as u64; h = h.wrapping_mul(1099511628211); }
        if let Some(mac) = player_mac {
            for b in mac.as_bytes() { h ^= *b as u64; h = h.wrapping_mul(1099511628211); }
        }
        format!("{:016x}", h)
    };
    log::info!("[spoton/unified] Device ID: {device_id_shared}");

    // 3. Session — connect when Browse-only; Spirc::new() connects when Connect enabled.
    //    Spirc::new() calls session.connect() internally; calling it here too causes
    //    "Session is not connected" because the second connect invalidates the first.
    let mut session_config = SessionConfig::default();
    session_config.device_id = device_id_shared.clone();
    if let Some(ap) = autoplay {
        session_config.autoplay = Some(ap);
    }
    let session = Session::new(session_config.clone(), Some(cache.clone()));
    if !enable_connect {
        session.connect(credentials.clone(), false).await?;
    }

    // Wrap session in Arc<Mutex> so Browse requests and the reconnect loop can swap it.
    let session_shared = Arc::new(tokio::sync::Mutex::new(session));

    // 4. Bind port, announce stream_port=N (D-04, Pitfall 4).
    //    "stream_port" — NOT "unified_port" — Perl Daemon code matches `stream_port=(\d+)`.
    let listener = TcpListener::bind("0.0.0.0:0").await?;
    let port = listener.local_addr()?.port();
    let port_announcement = format!("stream_port={}", port);
    println!("{}", port_announcement);
    // Explicit flush — stdout is pipe-buffered; without this Perl IO::Select times out.
    std::io::stdout().flush()?;
    // SPOTON_PORT_FILE: Windows services have broken stdout piping in Proc::Background.
    // When this env var is set, write the port to a file directly.
    if let Ok(port_file) = std::env::var("SPOTON_PORT_FILE") {
        if let Ok(mut f) = std::fs::File::create(&port_file) {
            let _ = writeln!(f, "{}", port_announcement);
        }
    }

    // 5. Shared state.
    let mode_state = Arc::new(tokio::sync::Mutex::new(ActiveMode::Idle));
    let spirc_active = Arc::new(AtomicBool::new(false));
    let spirc_handle: Arc<std::sync::Mutex<Option<Spirc>>> =
        Arc::new(std::sync::Mutex::new(None));
    // D-03: /control/transfer rate limit + one-shot play-after-takeover arm.
    let transfer_state = Arc::new(TransferState::default());
    // browse_cancel: fired by Spirc event watcher when Connect takes over Browse (D-09).
    let browse_cancel = Arc::new(tokio::sync::Notify::new());
    // browse_preempting: signals /stream relay to exit cleanly on D-10 Browse takeover (Pitfall 2).
    let browse_preempting = Arc::new(AtomicBool::new(false));
    // browse_abort_gen: monotonic counter for rapid-skip debounce (T-30-05).
    // Incremented on each /track/ request; in-flight tasks check if gen advanced.
    let browse_abort_gen = Arc::new(AtomicU64::new(0));
    // Session reconnect: Browse handler signals main loop when consecutive failures
    // indicate a dead Spotify session (audio key channel closed).
    let browse_reconnect_signal = Arc::new(tokio::sync::Notify::new());
    let browse_reconnect_pending = Arc::new(AtomicBool::new(false));
    let consecutive_browse_fails = Arc::new(AtomicU32::new(0));
    // Session health monitoring (Phase 36): track session creation time and last audio activity for /health endpoint
    let session_created_at: Arc<std::sync::Mutex<Instant>> = Arc::new(std::sync::Mutex::new(Instant::now()));
    let last_activity: Arc<std::sync::Mutex<Instant>> = Arc::new(std::sync::Mutex::new(Instant::now()));

    // 6. Conditional Connect infrastructure (D-01).

    // PCM + flush channels — only created when enable_connect (None in else branch).
    // The if/else branches below handle both cases.
    let pcm_rx_arc: Option<Arc<std::sync::Mutex<mpsc::Receiver<Bytes>>>>;
    let flush_rx_arc: Option<Arc<std::sync::Mutex<watch::Receiver<u64>>>>;
    // Phase 43 (D-03): OGG header buffer for /stream replay after drain (None when
    // enable_connect is false).
    let ogg_header_buf_arc: Option<Arc<std::sync::Mutex<Vec<Bytes>>>>;
    let ogg_header_serial_arc: Option<Arc<AtomicU32>>;
    let ogg_headers_complete_arc: Option<Arc<AtomicBool>>;
    let connect_overflow_arc: Option<Arc<AtomicBool>>;
    let connect_burst_arc: Option<Arc<BurstArm>>;

    // Reconnect infrastructure.
    let mixer_fn_opt: Option<librespot_playback::mixer::MixerFn>;
    let lms_for_reconnect: Option<LMS>;
    // Player::new returns Arc<Player>; Player does not implement Clone, but Arc<Player> does.
    let connect_player_opt: Option<Arc<Player>>;

    if enable_connect {
        // PCM channel (256 slots = ~1.5s of audio at 44100Hz S16LE stereo).
        let (pcm_tx, pcm_rx) = mpsc::channel::<Bytes>(256);
        let (flush_tx, flush_rx) = watch::channel::<u64>(0);
        let flush_tx_for_lms = flush_tx.clone();
        let connect_track_gen = Arc::new(AtomicU64::new(0));

        pcm_rx_arc = Some(Arc::new(std::sync::Mutex::new(pcm_rx)));
        flush_rx_arc = Some(Arc::new(std::sync::Mutex::new(flush_rx)));

        // Phase 43 (D-03): OGG header buffer — shared between the Connect sink (which
        // fills it during header collection) and the /stream handler (which replays
        // it after draining stale chunks on new connections).
        let ogg_header_buf: Arc<std::sync::Mutex<Vec<Bytes>>> =
            Arc::new(std::sync::Mutex::new(Vec::new()));
        let ogg_header_serial: Arc<AtomicU32> = Arc::new(AtomicU32::new(0));
        let ogg_headers_complete: Arc<AtomicBool> = Arc::new(AtomicBool::new(false));
        // GH #202: sink -> relay overflow signal (see UnifiedHttpStreamSink::overflow).
        let connect_overflow: Arc<AtomicBool> = Arc::new(AtomicBool::new(false));
        connect_overflow_arc = Some(Arc::clone(&connect_overflow));
        // Quick 261109-f4r (C): relay -> sink fresh-start signal for the burst credit.
        let connect_burst: Arc<BurstArm> = Arc::new(BurstArm::new());
        connect_burst_arc = Some(Arc::clone(&connect_burst));
        ogg_header_buf_arc = Some(Arc::clone(&ogg_header_buf));
        ogg_header_serial_arc = Some(Arc::clone(&ogg_header_serial));
        ogg_headers_complete_arc = Some(Arc::clone(&ogg_headers_complete));

        // PassthroughMixer (GH #144) — tracks Spirc volume state without
        // attenuating audio; LMS/squeezelite is the single attenuator.
        let mixer_fn: librespot_playback::mixer::MixerFn = passthrough_mixer;
        let mixer: Arc<dyn Mixer> = mixer_fn(MixerConfig::default())?;
        let soft_volume = mixer.get_soft_volume();

        // Connect Player with rate-limited UnifiedHttpStreamSink.
        let pcm_tx_clone = pcm_tx.clone();
        let flush_tx_for_sink = flush_tx.clone();
        let track_gen_for_sink = Arc::clone(&connect_track_gen);
        let buffer_latency_ms_copy = buffer_latency_ms;
        let ogg_buf_for_sink = Arc::clone(&ogg_header_buf);
        let ogg_serial_for_sink = Arc::clone(&ogg_header_serial);
        let ogg_complete_for_sink = Arc::clone(&ogg_headers_complete);
        let overflow_for_sink = Arc::clone(&connect_overflow);
        let burst_for_sink = Arc::clone(&connect_burst);
        // 101-07 D-12 (GH #236): the sink reads the /control skip mark for the PCM hold-back.
        let skip_mark_for_sink = Arc::clone(&transfer_state.skip_mark);
        let session_for_player = {
            let s = session_shared.lock().await;
            s.clone()
        };
        let connect_player = Player::new(
            PlayerConfig { passthrough, bitrate: bitrate_enum, normalisation: enable_normalisation, ..PlayerConfig::default() },
            session_for_player,
            soft_volume,
            move || {
                UnifiedHttpStreamSink::open(
                    None,
                    AudioFormat::S16,
                    pcm_tx_clone,
                    flush_tx_for_sink,
                    Arc::clone(&track_gen_for_sink),
                    buffer_latency_ms_copy,
                    ogg_buf_for_sink,
                    ogg_serial_for_sink,
                    ogg_complete_for_sink,
                    overflow_for_sink,
                    burst_for_sink,
                    Arc::clone(&skip_mark_for_sink),
                    passthrough,
                )
            },
        );

        // LMS event notifier — T-29-04: auth header sanitized in LMS::new().
        let lms = LMS::new(
            lms_host_port.map(String::from),
            player_mac.map(String::from),
            lms_auth.map(String::from),
            Some(flush_tx_for_lms),
        );
        let lms_reconnect = lms.clone();
        lms_for_reconnect = Some(lms_reconnect);

        // Clone LMS for event dispatcher respawn on reconnect (R-WR-07).
        // lms.clone() drops flush_tx (watch::Sender is not Clone): a dispatcher respawned
        // after a session reconnect sends no seek flush at all (101-08 RR10-IN-A2-2: only the
        // first dispatcher's LMS carries flush_tx; the sink holds a clone but never sends).
        // The Seeked event still sends "seek" via notify() (unaffected by flush_tx).
        let lms_for_dispatcher = lms.clone();

        // GH #128: clone for the /stream relay-start position resync. Shares
        // the position_anchor Arc with the dispatcher's LMS instance.
        let lms_for_relay = lms.clone();

        // GH #207 / D-07: recovery state shared by the dispatchers and the main loop.
        let recovery_shared = Arc::new(RecoveryShared::new(lms.is_configured()));

        // LMS event dispatcher + mode transition (combined to avoid race condition).
        // Previously two separate tasks raced on the mode mutex: the LMS dispatcher
        // could see Browse mode and drop a TrackChanged event before the mode-watcher
        // transitioned to Connect, losing the "start" notification to LMS.
        // R-WR-07: Track event dispatcher JoinHandle so we can abort+respawn on reconnect.
        let mut event_dispatcher_handle: Option<tokio::task::JoinHandle<()>>;

        if lms.is_configured() {
            let mut event_chan = connect_player.get_player_event_channel();
            let mode_state_lms = Arc::clone(&mode_state);
            let sa = Arc::clone(&spirc_active);
            let browse_cancel_lms = Arc::clone(&browse_cancel);
            let track_gen_lms = Arc::clone(&connect_track_gen);
            let transfer_lms = Arc::clone(&transfer_state);
            let spirc_handle_lms = Arc::clone(&spirc_handle);
            let rs_lms = Arc::clone(&recovery_shared);
            let session_lms = Arc::clone(&session_shared);
            event_dispatcher_handle = Some(tokio::spawn(async move {
                let mut current_track: Option<String> = None;
                let mut current_sink_track: Option<String> = None;
                let mut loaded_id = LoadedId::default();
                loop {
                    // GH #230: the armed paused-start deadline, re-read every pass.
                    let ps_due = lms.paused_start_deadline();
                    // GH #207: the next player event, a recovery outcome, or (GH #230)
                    // the paused-start deadline. A failed recovery hands the held (or
                    // rebuilt) SessionDisconnected back as `event` with `replayed` set;
                    // it takes the same `lms.handle_dispatched_event` call below as
                    // every other event, which marks that session end `lost`
                    // (GH #151 T6). The deadline arm runs in this task, sequentially
                    // with every PlayerEvent.
                    let (event, replayed, _ack) = tokio::select! {
                        ev = event_chan.recv() => match ev {
                            Some(e) => (e, false, None::<AckOnDrop>),
                            None => break,
                        },
                        (outcome, ack) = rs_lms.next_outcome() => {
                            let ack = AckOnDrop(Some(ack));
                            match held_event_after_recovery(outcome, rs_lms.take_held(), &rs_lms.old_connection()) {
                                Some(e) => (e, true, Some(ack)),
                                None => continue,
                            }
                        }
                        _ = paused_start_sleep(ps_due) => {
                            // GH #230: the suppressed Paused of a session start got no
                            // Playing within the bound. It passes the gates a Paused
                            // event passes today (recovery, invalid session, Browse,
                            // settle window) before LMS hears `stop paused-start`.
                            if let Some((gen, _)) = ps_due {
                                let session_invalid = !rs_lms.deliberate.load(Ordering::Acquire)
                                    && session_lms.lock().await.is_invalid();
                                let browse_active = matches!(*mode_state_lms.lock().await, ActiveMode::Browse(_));
                                if paused_start_expiry_allowed(
                                    rs_lms.is_recovering(),
                                    session_invalid,
                                    browse_active,
                                    rs_lms.settle_until(),
                                    Instant::now(),
                                ) {
                                    lms.handle_paused_start_expiry(gen, &mut current_track).await;
                                    rs_lms.set_cursor(&current_track);
                                } else {
                                    lms.cancel_paused_start();
                                    log::info!("[spoton/unified] paused start expiry dropped (recovering, invalid session, Browse or settle window)");
                                }
                            }
                            continue;
                        }
                    };
                    advance_connect_track_generation(&event, &mut current_sink_track, &track_gen_lms, &transfer_lms.skip_mark);
                    // 101.1-04 (D-05, Pitfall 6): the loaded id is observed before any gate, so a held back
                    // takeover TrackChanged still counts; every Playing below carries the loaded id.
                    if let Some(line) = loaded_id.observe(&event) {
                        log::info!("{line}");
                    }
                    // 101.1-07 (RR2-WR-01): the takeover's Paused inside a recovery or its settle window.
                    if rs_lms.is_recovering() || rs_lms.settle_until().map(|u| Instant::now() < u).unwrap_or(false) {
                        loaded_id.adopt_takeover(&event);
                    }
                    let event = loaded_id.canonical_event(event);

                    // 101.1-05 (D-14c): a Loading while a recovery or its settle window is open says why it reloads.
                    {
                        let anchor = *lms.position_anchor.lock().unwrap_or_else(|e| e.into_inner());
                        if let Some(line) = reload_line_for(
                            &event,
                            loaded_id.loaded_id().as_deref(),
                            reload_last_delivered_ms(&anchor, Instant::now()),
                            rs_lms.is_recovering(),
                            rs_lms.settle_until().map(|u| Instant::now() < u).unwrap_or(false),
                        ) {
                            log::info!("{line}");
                        }
                    }

                    // GH #207: is this event part of an AP-drop recovery?
                    let kind = event_kind(&event);
                    let session_invalid = !replayed
                        && matches!(kind, EventKind::SessionDisconnected | EventKind::Paused | EventKind::Stopped)
                        && !rs_lms.deliberate.load(Ordering::Acquire)
                        && session_lms.lock().await.is_invalid();
                    let suppressed = !replayed
                        && suppress_for_recovery(kind, rs_lms.is_recovering(), session_invalid);

                    // Track spirc_active for SessionConnected/Playing/TrackChanged
                    if matches!(event,
                        PlayerEvent::SessionConnected { .. } |
                        PlayerEvent::Playing { .. } |
                        PlayerEvent::TrackChanged { .. }
                    ) {
                        sa.store(true, Ordering::SeqCst);
                        rs_lms.active_snapshot.store(true, Ordering::SeqCst);
                    }

                    // GH #159: the Spirc fork emits SessionDisconnected from
                    // handle_disconnect() whenever the device stops being the
                    // active Connect target (cluster update picked another
                    // device, explicit Disconnect, Spirc shutdown). Clear the
                    // flag so /control rejects transport commands with 409
                    // instead of reporting success while Spirc drops them.
                    if matches!(event, PlayerEvent::SessionDisconnected { .. }) {
                        sa.store(false, Ordering::SeqCst);
                        // A suppressed end (invalid session) keeps the snapshot: the
                        // recovery still has to know the device was active.
                        if !suppressed {
                            rs_lms.active_snapshot.store(false, Ordering::SeqCst);
                        }
                    }

                    // 101-05 D-10 (GH #247): a forwarded honest end marks the device known
                    // deselected; an activation clears it. A held (suppressed) end does not count.
                    transfer_lms.note_deselect(deselect_event(&event, suppressed));

                    // GH #207 / D-08: the session end and the pause it causes stay away
                    // from LMS while the helper rebuilds the session.
                    if suppressed {
                        rs_lms.hold(&event);
                        continue;
                    }

                    // D-03 / GH #223: a takeover this helper itself requested via
                    // /control/transfer loads paused when the restored remote state
                    // was paused. One-shot arm: play once; an app selection, a
                    // recovery takeover or an expired arm never plays (D-09).
                    if matches!(event, PlayerEvent::SessionConnected { .. }) {
                        let armed = transfer_lms.take_play_arm();
                        if play_after_takeover(armed, Instant::now()) {
                            let guard = spirc_handle_lms.lock().unwrap_or_else(|e| e.into_inner());
                            if let Some(spirc) = guard.as_ref() {
                                let _ = spirc.play();
                                log::info!("[spoton/unified] /control/transfer: play after takeover");
                            }
                        }
                    }

                    let mut mode = mode_state_lms.lock().await;

                    // D-09: Connect takes over from Browse — transition mode first,
                    // then forward the event to LMS in a single atomic step.
                    if matches!(*mode, ActiveMode::Browse(_))
                        && matches!(event, PlayerEvent::TrackChanged { .. } | PlayerEvent::Playing { .. })
                    {
                        browse_cancel_lms.notify_waiters();
                        log::info!("[spoton/unified] Connect taking over -- Browse cancelled");
                        *mode = ActiveMode::Connect;
                    } else if *mode == ActiveMode::Idle
                        && matches!(event, PlayerEvent::TrackChanged { .. } | PlayerEvent::Playing { .. })
                    {
                        *mode = ActiveMode::Connect;
                    }

                    // Suppress non-Connect events while Browse is active (e.g. Spirc
                    // shutdown/paused events that would confuse LMS during Browse playback).
                    if matches!(*mode, ActiveMode::Browse(_)) {
                        continue;
                    }
                    drop(mode);

                    // GH #207 / D-09: the takeover's own paused load after a Recovered
                    // outcome is not the user's pause; the first Playing ends the window.
                    if !replayed && suppress_after_recovery(kind, rs_lms.settle_until(), Instant::now()) {
                        continue;
                    }
                    // GH #207 / 88-08 V4: the takeover's re-announce of the title the
                    // session was on is not a track change (relinked id vs Spirc id).
                    if !replayed
                        && suppress_takeover_announce(
                            kind,
                            rs_lms.is_recovering(),
                            rs_lms.settle_until(),
                            Instant::now(),
                            current_track.is_some(),
                        )
                    {
                        log::info!(
                            "[spoton/unified] takeover TrackChanged held back from LMS (same session, cursor {:?})",
                            current_track.as_deref()
                        );
                        continue;
                    }
                    // 101.1-07 (A1-WR-07): decided BEFORE the first Playing ends the settle window.
                    let restart = same_file_restart_allowed(
                        loaded_id.same_file_restart().is_some(),
                        replayed,
                        rs_lms.is_recovering(),
                        rs_lms.settle_until().map(|u| Instant::now() < u).unwrap_or(false),
                        current_track.is_some(),
                    )
                    .then(|| loaded_id.same_file_restart().cloned())
                    .flatten();
                    if kind == EventKind::Playing {
                        rs_lms.end_settle();
                    }

                    // 101.1-04 (D-14a): why this Playing became a change.
                    if let Some(line) = playing_change_line_for(
                        &event,
                        current_track.as_deref(),
                        loaded_id.loaded_id().as_deref(),
                        rs_lms.is_recovering(),
                        rs_lms.settle_until().map(|u| Instant::now() < u).unwrap_or(false),
                    ) {
                        log::info!("{line}");
                    }
                    if let Some((own, prev_own)) = restart {
                        // 101.1-07 (A1-WR-07): LMS must hear the restart of the title.
                        if let PlayerEvent::Playing { track_id, .. } = &event {
                            log::info!("{}", same_file_restart_line(&track_id.to_id(), loaded_id.loaded_id().as_deref(), &own, &prev_own));
                        }
                        lms.handle_same_file_restart(&event, &mut current_track).await;
                    } else {
                        lms.handle_dispatched_event(&event, replayed, &mut current_track).await;
                    }
                    rs_lms.set_cursor(&current_track);
                }
            }));
        } else {
            // No LMS configured — still need spirc_active tracking for mode transitions.
            let mut event_chan = connect_player.get_player_event_channel();
            let sa = Arc::clone(&spirc_active);
            let mode_state_w = Arc::clone(&mode_state);
            let browse_cancel_w = Arc::clone(&browse_cancel);
            let track_gen_w = Arc::clone(&connect_track_gen);
            let skip_mark_w = Arc::clone(&transfer_state.skip_mark);
            event_dispatcher_handle = Some(tokio::spawn(async move {
                let mut current_sink_track: Option<String> = None;
                let mut loaded_id = LoadedId::default();
                while let Some(event) = event_chan.recv().await {
                    advance_connect_track_generation(&event, &mut current_sink_track, &track_gen_w, &skip_mark_w);
                    // 101.1-04 (D-05, Pitfall 6): the loaded id is observed before any gate, so a held back
                    // takeover TrackChanged still counts; every Playing below carries the loaded id.
                    if let Some(line) = loaded_id.observe(&event) {
                        log::info!("{line}");
                    }
                    let event = loaded_id.canonical_event(event);

                    // GH #159: mirror the LMS-configured dispatcher — clear
                    // spirc_active when the device stops being the active
                    // Connect target so /control can answer 409.
                    if matches!(event, PlayerEvent::SessionDisconnected { .. }) {
                        sa.store(false, Ordering::SeqCst);
                    }

                    if matches!(event,
                        PlayerEvent::SessionConnected { .. } |
                        PlayerEvent::Playing { .. } |
                        PlayerEvent::TrackChanged { .. }
                    ) {
                        sa.store(true, Ordering::SeqCst);

                        if matches!(event, PlayerEvent::TrackChanged { .. } | PlayerEvent::Playing { .. }) {
                            let mut mode = mode_state_w.lock().await;
                            if matches!(*mode, ActiveMode::Browse(_)) {
                                browse_cancel_w.notify_waiters();
                                log::info!("[spoton/unified] Connect taking over -- Browse cancelled");
                                *mode = ActiveMode::Connect;
                            } else if *mode == ActiveMode::Idle {
                                *mode = ActiveMode::Connect;
                            }
                        }
                    }
                }
            }));
        }

        // ConnectConfig + Spirc::new().
        let connect_config = ConnectConfig {
            name: device_name.to_string(),
            device_type: DeviceType::Speaker,
            initial_volume: initial_volume.unwrap_or(u16::MAX / 2),
            disable_volume: false,
            ..ConnectConfig::default()
        };

        let session_for_spirc = {
            let s = session_shared.lock().await;
            s.clone()
        };
        let (spirc, spirc_task) = Spirc::new(
            connect_config,
            session_for_spirc,
            credentials.clone(),
            connect_player.clone(),
            mixer,
        )
        .await?;

        {
            let mut guard = spirc_handle.lock().unwrap_or_else(|e| e.into_inner());
            *guard = Some(spirc);
        }

        mixer_fn_opt = Some(mixer_fn);
        connect_player_opt = Some(connect_player);

        // ZeroConf Discovery for reconnect (conditional on --disable-discovery).
        let discovery = if disable_discovery {
            None
        } else {
            // DISCOVERY_CLIENT_ID — standard librespot client ID used for mDNS
            // Discovery identity (not a Web API OAuth client — this is librespot-core's
            // built-in ZeroConf/Spotify-Connect discovery identity).
            const DISCOVERY_CLIENT_ID: &str = "65b708073fc0480ea92a077233ca87bd";
            let route_addr = match lms_host_port {
                Some(hp) => {
                    let host = hp.rsplit_once(':').map(|(h, _)| h).unwrap_or(hp);
                    if host == "127.0.0.1" || host == "::1" || host == "0.0.0.0" || host == "localhost" {
                        "1.1.1.1:80".to_string()
                    } else if hp.contains(':') {
                        hp.to_string()
                    } else {
                        format!("{}:80", hp)
                    }
                }
                None => "1.1.1.1:80".to_string(),
            };
            let zeroconf_ip = match std::net::UdpSocket::bind("0.0.0.0:0")
                .and_then(|s| { s.connect(&route_addr)?; s.local_addr() })
            {
                Ok(addr) => vec![addr.ip()],
                Err(_) => vec![],
            };
            match librespot_discovery::Discovery::builder(device_id_shared.clone(), DISCOVERY_CLIENT_ID.to_string())
                .name(device_name.to_string())
                .device_type(DeviceType::Speaker)
                .zeroconf_ip(zeroconf_ip)
                .launch()
            {
                Ok(d) => Some(d),
                Err(_) => None,
            }
        };

        // Spawn unified HTTP server.
        let (http_shutdown_tx, http_shutdown_rx) = tokio::sync::oneshot::channel::<()>();
        let http_handle = tokio::spawn(unified_http_server(
            listener,
            Arc::clone(&session_shared),
            Arc::clone(&spirc_active),
            Arc::clone(&spirc_handle),
            Arc::clone(&mode_state),
            Arc::clone(&browse_cancel),
            enable_connect,
            pcm_rx_arc,
            flush_rx_arc,
            http_shutdown_rx,
            Arc::clone(&browse_preempting),
            Arc::clone(&browse_abort_gen),
            Arc::clone(&browse_reconnect_signal),
            Arc::clone(&browse_reconnect_pending),
            Arc::clone(&consecutive_browse_fails),
            Arc::clone(&session_created_at),
            Arc::clone(&last_activity),
            passthrough,
            ogg_header_buf_arc,
            ogg_header_serial_arc,
            ogg_headers_complete_arc,
            connect_overflow_arc,
            connect_burst_arc,
            bitrate_enum,
            enable_normalisation,
            Some(lms_for_relay), // GH #128: relay-start position resync
            Arc::clone(&transfer_state),
            Arc::clone(&recovery_shared),
        ));

        // Main event loop — Spirc reconnect, ZeroConf, ctrl_c.
        let mut reconnect_times: Vec<std::time::Instant> = Vec::new();
        let mut last_credentials: Option<Credentials> = Some(credentials);
        let mut connecting = false;
        let mut current_spirc_task: Option<tokio::task::JoinHandle<()>> =
            Some(tokio::spawn(spirc_task));
        let mut current_discovery = discovery;

        // GH #207 / D-07: AP-drop recovery inside the helper.
        // The intent of the running recovery (None outside one).
        let mut recovery_intent: Option<RecoveryIntent> = None;
        // Ack receiver of the last recovery outcome; the graceful shutdown waits for
        // it so a replayed `stop inactive` is delivered before the dispatcher is aborted.
        let mut pending_outcome_ack: Option<tokio::sync::oneshot::Receiver<()>> = None;
        // Fable decision 1 item 1: 1 s poll of the shared session's `is_invalid()`.
        let mut loss_tick = tokio::time::interval(Duration::from_secs(1));
        loss_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

        loop {
            tokio::select! {
                // GH #207: a lost AP session is noticed within about 1 s. The Spirc task
                // itself only tests `is_invalid()` at the top of its loop and would sleep
                // until the next preload event (30 s before the track end).
                _ = loss_tick.tick() => {
                    let session_cur = {
                        let s = session_shared.lock().await;
                        s.clone()
                    };
                    let recovering_now = recovery_shared.is_recovering();
                    if loss_poll_fires(connecting, recovering_now, session_cur.is_invalid()) {
                        let intent = begin_recovery(
                            &recovery_shared,
                            &session_cur,
                            &spirc_active,
                            &mode_state,
                            &lms_for_dispatcher,
                            &transfer_state,
                        ).await;
                        let was_playing = intent.was_playing;
                        recovery_intent = Some(intent);
                        // Wake the Spirc with ONE command: pause() when it was playing (exact
                        // position, a silent gap instead of a replay), else shutdown(). After
                        // it the Spirc loop sees is_invalid() and leaves via handle_disconnect.
                        let woke = {
                            let guard = spirc_handle.lock().unwrap_or_else(|e| e.into_inner());
                            match guard.as_ref() {
                                Some(sp) => (if was_playing { sp.pause() } else { sp.shutdown() }).is_ok(),
                                None => false,
                            }
                        };
                        if !woke {
                            // No Spirc to wake: rebuild directly. The intent above has
                            // read the activity flag; the re-acquire must not (WR-02).
                            mark_inactive_for_rebuild(&spirc_active);
                            reconnect_times.push(std::time::Instant::now());
                            connecting = true;
                        }
                    } else if let Some(ref i) = recovery_intent {
                        if recovery_wake_stuck(recovering_now, connecting, i.at.elapsed()) {
                            log::warn!("[spoton/unified] recovery: Spirc did not leave after the wake-up, forcing the rebuild");
                            if let Some(ref task) = current_spirc_task {
                                task.abort();
                            }
                            current_spirc_task = None;
                            {
                                let mut guard = spirc_handle.lock().unwrap_or_else(|e| e.into_inner());
                                *guard = None;
                            }
                            // The aborted Spirc never emitted its SessionDisconnected (WR-02).
                            mark_inactive_for_rebuild(&spirc_active);
                            reconnect_times.push(std::time::Instant::now());
                            connecting = true;
                        }
                    }
                },

                // ZeroConf new credentials (Pitfall 6: reconnect path).
                new_creds = async {
                    match current_discovery.as_mut() {
                        Some(d) => futures_util::StreamExt::next(d).await,
                        None => None,
                    }
                }, if current_discovery.is_some() => {
                    if let Some(creds) = new_creds {
                        last_credentials = Some(creds);
                        {
                            let mut guard = spirc_handle.lock().unwrap_or_else(|e| e.into_inner());
                            if let Some(ref s) = *guard {
                                let _ = s.shutdown();
                            }
                            *guard = None;
                        }
                        recovery_shared.clear_active(&spirc_active);
                        let session_cur = {
                            let s = session_shared.lock().await;
                            s.clone()
                        };
                        recovery_shared.deliberate.store(true, Ordering::Release);
                        if !session_cur.is_invalid() {
                            session_cur.shutdown_with_reason("new ZeroConf credentials");
                        }
                        connecting = true;
                    }
                },

                // Reconnect with new credentials (Pitfall 6: session update for Browse too).
                // GH #207: also the rebuild of an AP-drop recovery (`recovery_intent`).
                _ = async {}, if connecting && last_credentials.is_some() => {
                    let recovery = recovery_intent.clone();
                    let session_cur = {
                        let s = session_shared.lock().await;
                        s.clone()
                    };
                    let new_session = if session_cur.is_invalid() {
                        let ns = Session::new(session_config.clone(), Some(reconnect_cache.clone()));
                        // GH #207 / D-08 (Fable decision 1 item 3): the rebuilt session carries
                        // the old session id, so Spotify's transfer data matches and Spirc
                        // takes over by itself. ONLY when the device was active: otherwise it
                        // could adopt a foreign playing state (D-09, T-88-09).
                        if let Some(ref i) = recovery {
                            if i.was_active {
                                ns.set_session_id(&i.session_id);
                                log::debug!("[spoton/unified] recovery: session id carried over");
                            }
                        }
                        // Update the shared Session reference so Browse requests use new session.
                        {
                            let mut s = session_shared.lock().await;
                            *s = ns.clone();
                        }
                        if let Some(ref cp) = connect_player_opt {
                            cp.set_session(ns.clone());
                        }
                        ns
                    } else {
                        session_cur
                    };

                    if let Some(ref mf) = mixer_fn_opt {
                        // GH #207 / Fable decision 1 item 6: on the recovery path a failed
                        // Spirc::new is retried after 1/2/4 s with a NEW Session each time
                        // (the 1 s / 2 s / 4 s pattern of the Browse-only reconnect) instead
                        // of the immediate break; when the schedule is exhausted the helper
                        // exits as before and the Perl backoff (GH #147) takes over. Every
                        // retry is bounded by the shared RECONNECT_RATE_LIMIT, which counted
                        // this recovery once when its Spirc task ended.
                        let mut session_try = new_session;
                        let mut attempt = 0usize;
                        let spirc_result = loop {
                            let try_config = ConnectConfig {
                                name: device_name.to_string(),
                                device_type: DeviceType::Speaker,
                                initial_volume: initial_volume.unwrap_or(u16::MAX / 2),
                                disable_volume: false,
                                ..ConnectConfig::default()
                            };
                            // 88 review WR-03: bounded on the recovery path, so a rebuild
                            // that never returns cannot hold `recovering` (and this arm).
                            let limit = rebuild_limit(recovery.is_some());
                            let attempt_started = Instant::now();
                            match bounded_rebuild(
                                Spirc::new(
                                    try_config,
                                    session_try.clone(),
                                    last_credentials.clone().unwrap(),
                                    connect_player_opt.clone().unwrap(),
                                    mf(MixerConfig::default()).unwrap_or_else(|_| panic!("mixer")),
                                ),
                                limit,
                            ).await {
                                Ok(pair) => break Ok(pair),
                                Err(e) => match (recovery.as_ref(), recovery_retry_delay(attempt)) {
                                    (Some(i), Some(delay)) => {
                                        log::warn!(
                                            "[spoton/unified] recovery: Spirc::new failed ({e}), retry {}/3 in {} s",
                                            attempt + 1,
                                            delay.as_secs()
                                        );
                                        // An attempt dropped at the limit may have left its
                                        // Session connected: invalidate it before the next one.
                                        if limit.map(|l| attempt_started.elapsed() >= l).unwrap_or(false)
                                            && !session_try.is_invalid()
                                        {
                                            session_try.shutdown_with_reason("recovery attempt over its limit");
                                        }
                                        tokio::time::sleep(delay).await;
                                        attempt += 1;
                                        let retry = Session::new(session_config.clone(), Some(reconnect_cache.clone()));
                                        if i.was_active {
                                            retry.set_session_id(&i.session_id);
                                        }
                                        {
                                            let mut s = session_shared.lock().await;
                                            *s = retry.clone();
                                        }
                                        if let Some(ref cp) = connect_player_opt {
                                            cp.set_session(retry.clone());
                                        }
                                        session_try = retry;
                                    }
                                    _ => break Err(e),
                                },
                            }
                        };
                        match spirc_result {
                            Ok((new_spirc, new_task)) => {
                                {
                                    let mut guard = spirc_handle.lock().unwrap_or_else(|e| e.into_inner());
                                    *guard = Some(new_spirc);
                                }
                                current_spirc_task = Some(tokio::spawn(new_task));
                                connecting = false;

                                // R-WR-07: respawn the event dispatcher with a fresh player event
                                // channel; the old one may have exited when the Player's internal
                                // sender closed during Spirc shutdown. GH #207 / Fable decision 1
                                // item 5: on the recovery path the RUNNING dispatcher is kept (it
                                // holds `current_track`; aborting it would turn the takeover's
                                // TrackChanged into a `start`) and respawned, seeded with the
                                // cursor, only when it has finished.
                                let dispatcher_finished = event_dispatcher_handle
                                    .as_ref()
                                    .map(|h| h.is_finished())
                                    .unwrap_or(true);
                                let respawn = recovery.is_none() || dispatcher_finished;
                                let dispatcher_seed = recovery
                                    .as_ref()
                                    .and_then(|i| recovery_shared.cursor().or_else(|| i.track_id.clone()));
                                if respawn {
                                    if let Some(ref h) = event_dispatcher_handle {
                                        h.abort();
                                    }
                                    // R-WR-07: Abort old event dispatcher and respawn with fresh
                                    // player event channel. The old dispatcher's recv loop may have
                                    // exited when the Player's internal sender closed during Spirc
                                    // shutdown, so we must create a new one.
                                    let mut event_chan = connect_player_opt.as_ref().unwrap().get_player_event_channel();
                                    if lms_for_dispatcher.is_configured() {
                                        let lms_d = lms_for_dispatcher.clone();
                                        let mode_state_d = Arc::clone(&mode_state);
                                        let sa_d = Arc::clone(&spirc_active);
                                        let browse_cancel_d = Arc::clone(&browse_cancel);
                                        let track_gen_d = Arc::clone(&connect_track_gen);
                                        let transfer_d = Arc::clone(&transfer_state);
                                        let spirc_handle_d = Arc::clone(&spirc_handle);
                                        let rs_d = Arc::clone(&recovery_shared);
                                        let session_d = Arc::clone(&session_shared);
                                        let seed_track = dispatcher_seed.clone();
                                        event_dispatcher_handle = Some(tokio::spawn(async move {
                                            // GH #207: a dispatcher respawned on the recovery path
                                            // starts from the cursor of the one it replaces.
                                            let mut current_track: Option<String> = seed_track;
                                            let mut current_sink_track: Option<String> = None;
                                            let mut loaded_id = LoadedId::default();
                                            loop {
                                                // Same outcome/replay handling as the initial dispatcher
                                                // (replayed -> lost marker), and the same third arm on the
                                                // paused-start deadline (GH #230).
                                                let ps_due = lms_d.paused_start_deadline();
                                                let (event, replayed, _ack) = tokio::select! {
                                                    ev = event_chan.recv() => match ev {
                                                        Some(e) => (e, false, None::<AckOnDrop>),
                                                        None => break,
                                                    },
                                                    (outcome, ack) = rs_d.next_outcome() => {
                                                        let ack = AckOnDrop(Some(ack));
                                                        match held_event_after_recovery(outcome, rs_d.take_held(), &rs_d.old_connection()) {
                                                            Some(e) => (e, true, Some(ack)),
                                                            None => continue,
                                                        }
                                                    }
                                                    _ = paused_start_sleep(ps_due) => {
                                                        // GH #230: same expiry handling as the initial dispatcher.
                                                        if let Some((gen, _)) = ps_due {
                                                            let session_invalid = !rs_d.deliberate.load(Ordering::Acquire)
                                                                && session_d.lock().await.is_invalid();
                                                            let browse_active = matches!(*mode_state_d.lock().await, ActiveMode::Browse(_));
                                                            if paused_start_expiry_allowed(
                                                                rs_d.is_recovering(),
                                                                session_invalid,
                                                                browse_active,
                                                                rs_d.settle_until(),
                                                                Instant::now(),
                                                            ) {
                                                                lms_d.handle_paused_start_expiry(gen, &mut current_track).await;
                                                                rs_d.set_cursor(&current_track);
                                                            } else {
                                                                lms_d.cancel_paused_start();
                                                                log::info!("[spoton/unified] paused start expiry dropped (recovering, invalid session, Browse or settle window)");
                                                            }
                                                        }
                                                        continue;
                                                    }
                                                };
                                                advance_connect_track_generation(&event, &mut current_sink_track, &track_gen_d, &transfer_d.skip_mark);
                                                // 101.1-04 (D-05, Pitfall 6): the loaded id is observed before any gate, so a held back
                                                // takeover TrackChanged still counts; every Playing below carries the loaded id.
                                                if let Some(line) = loaded_id.observe(&event) {
                                                    log::info!("{line}");
                                                }
                                                // 101.1-07 (RR2-WR-01): the takeover's Paused inside a recovery or its settle window.
                                                if rs_d.is_recovering() || rs_d.settle_until().map(|u| Instant::now() < u).unwrap_or(false) {
                                                    loaded_id.adopt_takeover(&event);
                                                }
                                                let event = loaded_id.canonical_event(event);

                                                // 101.1-05 (D-14c): a Loading while a recovery or its settle window is open says why it reloads.
                                                {
                                                    let anchor = *lms_d.position_anchor.lock().unwrap_or_else(|e| e.into_inner());
                                                    if let Some(line) = reload_line_for(
                                                        &event,
                                                        loaded_id.loaded_id().as_deref(),
                                                        reload_last_delivered_ms(&anchor, Instant::now()),
                                                        rs_d.is_recovering(),
                                                        rs_d.settle_until().map(|u| Instant::now() < u).unwrap_or(false),
                                                    ) {
                                                        log::info!("{line}");
                                                    }
                                                }

                                                let kind = event_kind(&event);
                                                let session_invalid = !replayed
                                                    && matches!(kind, EventKind::SessionDisconnected | EventKind::Paused | EventKind::Stopped)
                                                    && !rs_d.deliberate.load(Ordering::Acquire)
                                                && session_d.lock().await.is_invalid();
                                                let suppressed = !replayed
                                                    && suppress_for_recovery(kind, rs_d.is_recovering(), session_invalid);

                                                if matches!(event,
                                                    PlayerEvent::SessionConnected { .. } |
                                                    PlayerEvent::Playing { .. } |
                                                    PlayerEvent::TrackChanged { .. }
                                                ) {
                                                    sa_d.store(true, Ordering::SeqCst);
                                                    rs_d.active_snapshot.store(true, Ordering::SeqCst);
                                                }
                                                // GH #159: device no longer the active Connect target.
                                                if matches!(event, PlayerEvent::SessionDisconnected { .. }) {
                                                    sa_d.store(false, Ordering::SeqCst);
                                                    if !suppressed {
                                                        rs_d.active_snapshot.store(false, Ordering::SeqCst);
                                                    }
                                                }
                                                // 101-05 D-10: same deselected flag as the initial dispatcher.
                                                transfer_d.note_deselect(deselect_event(&event, suppressed));
                                                // GH #207 / D-08: hold the session end during a recovery.
                                                if suppressed {
                                                    rs_d.hold(&event);
                                                    continue;
                                                }
                                                // D-03 / GH #223: same one-shot play arm as the
                                                // initial dispatcher (respawn copy).
                                                if matches!(event, PlayerEvent::SessionConnected { .. }) {
                                                    let armed = transfer_d.take_play_arm();
                                                    if play_after_takeover(armed, Instant::now()) {
                                                        let guard = spirc_handle_d.lock().unwrap_or_else(|e| e.into_inner());
                                                        if let Some(spirc) = guard.as_ref() {
                                                            let _ = spirc.play();
                                                            log::info!("[spoton/unified] /control/transfer: play after takeover");
                                                        }
                                                    }
                                                }
                                                let mut mode = mode_state_d.lock().await;
                                                if matches!(*mode, ActiveMode::Browse(_))
                                                    && matches!(event, PlayerEvent::TrackChanged { .. } | PlayerEvent::Playing { .. })
                                                {
                                                    browse_cancel_d.notify_waiters();
                                                    log::info!("[spoton/unified] Connect taking over -- Browse cancelled");
                                                    *mode = ActiveMode::Connect;
                                                } else if *mode == ActiveMode::Idle
                                                    && matches!(event, PlayerEvent::TrackChanged { .. } | PlayerEvent::Playing { .. })
                                                {
                                                    *mode = ActiveMode::Connect;
                                                }
                                                if matches!(*mode, ActiveMode::Browse(_)) {
                                                    continue;
                                                }
                                                drop(mode);
                                                // GH #207 / D-09: settle window after a Recovered outcome.
                                                if !replayed && suppress_after_recovery(kind, rs_d.settle_until(), Instant::now()) {
                                                    continue;
                                                }
                                                // GH #207 / 88-08 V4: same hold as the initial dispatcher.
                                                if !replayed
                                                    && suppress_takeover_announce(
                                                        kind,
                                                        rs_d.is_recovering(),
                                                        rs_d.settle_until(),
                                                        Instant::now(),
                                                        current_track.is_some(),
                                                    )
                                                {
                                                    log::info!(
                                                        "[spoton/unified] takeover TrackChanged held back from LMS (same session, cursor {:?})",
                                                        current_track.as_deref()
                                                    );
                                                    continue;
                                                }
                                                // 101.1-07 (A1-WR-07): decided BEFORE the first Playing ends the settle window.
                                                let restart = same_file_restart_allowed(
                                                    loaded_id.same_file_restart().is_some(),
                                                    replayed,
                                                    rs_d.is_recovering(),
                                                    rs_d.settle_until().map(|u| Instant::now() < u).unwrap_or(false),
                                                    current_track.is_some(),
                                                )
                                                .then(|| loaded_id.same_file_restart().cloned())
                                                .flatten();
                                                if kind == EventKind::Playing {
                                                    rs_d.end_settle();
                                                }
                                                // 101.1-04 (D-14a): why this Playing became a change.
                                                if let Some(line) = playing_change_line_for(
                                                    &event,
                                                    current_track.as_deref(),
                                                    loaded_id.loaded_id().as_deref(),
                                                    rs_d.is_recovering(),
                                                    rs_d.settle_until().map(|u| Instant::now() < u).unwrap_or(false),
                                                ) {
                                                    log::info!("{line}");
                                                }
                                                if let Some((own, prev_own)) = restart {
                                                    // 101.1-07 (A1-WR-07): LMS must hear the restart of the title.
                                                    if let PlayerEvent::Playing { track_id, .. } = &event {
                                                        log::info!("{}", same_file_restart_line(&track_id.to_id(), loaded_id.loaded_id().as_deref(), &own, &prev_own));
                                                    }
                                                    lms_d.handle_same_file_restart(&event, &mut current_track).await;
                                                } else {
                                                    lms_d.handle_dispatched_event(&event, replayed, &mut current_track).await;
                                                }
                                                rs_d.set_cursor(&current_track);
                                            }
                                        }));
                                    } else {
                                        let sa_d = Arc::clone(&spirc_active);
                                        let mode_state_d = Arc::clone(&mode_state);
                                        let browse_cancel_d = Arc::clone(&browse_cancel);
                                        let track_gen_d = Arc::clone(&connect_track_gen);
                                        let skip_mark_d = Arc::clone(&transfer_state.skip_mark);
                                        event_dispatcher_handle = Some(tokio::spawn(async move {
                                            let mut current_sink_track: Option<String> = None;
                                            let mut loaded_id = LoadedId::default();
                                            while let Some(event) = event_chan.recv().await {
                                                advance_connect_track_generation(&event, &mut current_sink_track, &track_gen_d, &skip_mark_d);
                                                // 101.1-04 (D-05, Pitfall 6): the loaded id is observed before any gate, so a held back
                                                // takeover TrackChanged still counts; every Playing below carries the loaded id.
                                                if let Some(line) = loaded_id.observe(&event) {
                                                    log::info!("{line}");
                                                }
                                                let event = loaded_id.canonical_event(event);

                                                // GH #159: device no longer the active Connect target.
                                                if matches!(event, PlayerEvent::SessionDisconnected { .. }) {
                                                    sa_d.store(false, Ordering::SeqCst);
                                                }

                                                if matches!(event,
                                                    PlayerEvent::SessionConnected { .. } |
                                                    PlayerEvent::Playing { .. } |
                                                    PlayerEvent::TrackChanged { .. }
                                                ) {
                                                    sa_d.store(true, Ordering::SeqCst);
                                                    if matches!(event, PlayerEvent::TrackChanged { .. } | PlayerEvent::Playing { .. }) {
                                                        let mut mode = mode_state_d.lock().await;
                                                        if matches!(*mode, ActiveMode::Browse(_)) {
                                                            browse_cancel_d.notify_waiters();
                                                            log::info!("[spoton/unified] Connect taking over -- Browse cancelled");
                                                            *mode = ActiveMode::Connect;
                                                        } else if *mode == ActiveMode::Idle {
                                                            *mode = ActiveMode::Connect;
                                                        }
                                                    }
                                                }
                                            }
                                        }));
                                    }
                                    log::info!("[spoton/unified] Event dispatcher respawned after reconnect");
                                }

                                // Send "ready" to LMS so Connect.pm re-issues playlist play
                                // after a ZeroConf credential rotation + Spirc reconnect.
                                // Skip while Browse is active — the reconnect is just restoring
                                // Spirc visibility in the Spotify app, not taking over playback.
                                // GH #207 / Fable decision 1 item 5: never on the recovery path
                                // (it would make Connect.pm re-issue `playlist play`).
                                let is_browsing = matches!(*mode_state.lock().await, ActiveMode::Browse(_));
                                if recovery.is_none() && !is_browsing {
                                    if let Some(ref lms) = lms_for_reconnect {
                                        lms.notify("ready", "", "", "").await;
                                    }
                                }
                                log::debug!("[spoton/unified] Spirc reconnected");
                                { *session_created_at.lock().unwrap_or_else(|e| e.into_inner()) = Instant::now(); }
                                browse_reconnect_pending.store(false, Ordering::Release);

                                // A deliberate reconnect is over: its SessionDisconnected was
                                // forwarded long ago; whatever is still held is stale.
                                recovery_shared.deliberate.store(false, Ordering::Release);
                                if recovery.is_none() {
                                    let _ = recovery_shared.take_held();
                                }

                                // GH #207 / D-08: re-acquire the device and end the recovery.
                                if let Some(intent) = recovery {
                                    let r = reacquire_after_rebuild(&intent, &spirc_handle, &spirc_active).await;
                                    match r.outcome {
                                        RecoveryOutcome::Recovered => log::info!(
                                            "[spoton/unified] recovered in {} ms (playing={})",
                                            intent.at.elapsed().as_millis(),
                                            r.playing as u8
                                        ),
                                        _ => log::info!("[spoton/unified] recovery failed: {}", r.reason),
                                    }
                                    pending_outcome_ack = Some(recovery_shared.finish(r.outcome));
                                    recovery_intent = None;
                                }
                            }
                            Err(e) => {
                                browse_reconnect_pending.store(false, Ordering::Release);
                                log::error!("[spoton/unified] Spirc reconnect failed: {e}");
                                if recovery.is_some() {
                                    log::info!("[spoton/unified] recovery failed: Spirc::new: {e}");
                                    pending_outcome_ack = Some(recovery_shared.finish(RecoveryOutcome::Failed));
                                    recovery_intent = None;
                                }
                                break;
                            }
                        }
                    }
                },

                // Browse-triggered session reconnect: consecutive Browse failures
                // indicate the Spotify TCP connection is dead. Tear down Spirc + session,
                // then let the existing reconnect logic (connecting=true) rebuild everything.
                _ = browse_reconnect_signal.notified(), if !connecting => {
                    log::warn!("[spoton/unified] Browse-triggered session reconnect");
                    consecutive_browse_fails.store(0, Ordering::SeqCst);

                    // Shut down Spirc (if alive).
                    {
                        let mut guard = spirc_handle.lock().unwrap_or_else(|e| e.into_inner());
                        if let Some(ref s) = *guard {
                            let _ = s.shutdown();
                        }
                        *guard = None;
                    }
                    recovery_shared.clear_active(&spirc_active);

                    // Abort the old Spirc task so "Spirc task died" doesn't also fire.
                    if let Some(ref task) = current_spirc_task {
                        task.abort();
                    }
                    current_spirc_task = None;

                    // Shut down session to force is_invalid() → true for reconnect path.
                    let session_cur = {
                        let s = session_shared.lock().await;
                        s.clone()
                    };
                    recovery_shared.deliberate.store(true, Ordering::Release);
                    if !session_cur.is_invalid() {
                        session_cur.shutdown_with_reason("Browse-triggered session reconnect");
                    }

                    connecting = true;
                },

                // Spirc task died — attempt reconnect with backoff.
                result = async {
                    if let Some(task) = current_spirc_task.as_mut() {
                        task.await
                    } else {
                        std::future::pending().await
                    }
                }, if current_spirc_task.is_some() && !connecting => {
                    current_spirc_task = None;
                    // GH #207: the Spirc task noticed the loss before the poll did. Build the
                    // intent BEFORE spirc_active is cleared below (was_active reads it).
                    {
                        let session_now = {
                            let s = session_shared.lock().await;
                            s.clone()
                        };
                        if loss_poll_fires(false, recovery_shared.is_recovering(), session_now.is_invalid()) {
                            recovery_intent = Some(begin_recovery(
                                &recovery_shared,
                                &session_now,
                                &spirc_active,
                                &mode_state,
                                &lms_for_dispatcher,
                                &transfer_state,
                            ).await);
                        }
                    }
                    // 88 review WR-06: flag and snapshot (the intent above has read both).
                    recovery_shared.clear_active(&spirc_active);
                    let _ = result;

                    const RECONNECT_RATE_LIMIT: usize = 5;
                    let rate_window = Duration::from_secs(60);
                    reconnect_times.retain(|&t: &std::time::Instant| t.elapsed() < rate_window);
                    if last_credentials.is_some() && reconnect_times.len() < RECONNECT_RATE_LIMIT {
                        reconnect_times.push(std::time::Instant::now());
                        let session_cur = {
                            let s = session_shared.lock().await;
                            s.clone()
                        };
                        // 88 review WR-06: the third deliberate session shutdown.
                        end_valid_session_on_purpose(&recovery_shared, &session_cur);
                        connecting = true;
                    } else {
                        eprintln!("Spirc shut down too often. Not reconnecting.");
                        // GH #207: a recovery that hits the shared 5-per-60 s limit ends like an
                        // ordinary session end; the exit below hands over to the Perl backoff.
                        if recovery_intent.take().is_some() {
                            log::info!("[spoton/unified] recovery failed: reconnect rate limit");
                            pending_outcome_ack = Some(recovery_shared.finish(RecoveryOutcome::Failed));
                        }
                        break;
                    }
                },

                // Player died unexpectedly.
                _ = async {}, if connect_player_opt.as_ref().map(|p| p.is_invalid()).unwrap_or(false) => {
                    eprintln!("Connect player shut down unexpectedly");
                    break;
                },

                // Ctrl+C / SIGINT.
                _ = tokio::signal::ctrl_c() => {
                    break;
                },

                else => break,
            }
        }

        // Graceful shutdown.
        // GH #207: a failed recovery handed the replayed SessionDisconnected to the
        // dispatcher; the replay is a TCP round trip (notify bound 5 s). Wait for its
        // ack, bounded, BEFORE the dispatcher is aborted below, so `stop inactive` is
        // delivered (or the bound elapsed) before the process ends. Every exit path of
        // the main loop reaches this block. No pending outcome: no wait.
        if let Some(ack_rx) = pending_outcome_ack.take() {
            let waited_from = Instant::now();
            if await_outcome_ack(ack_rx, OUTCOME_ACK_TIMEOUT).await == AckResult::TimedOut {
                log::warn!(
                    "[spoton/unified] recovery outcome not acknowledged within {} ms",
                    waited_from.elapsed().as_millis()
                );
            }
        }
        // R-WR-07: abort event dispatcher on shutdown to prevent orphaned tasks.
        if let Some(ref h) = event_dispatcher_handle {
            h.abort();
        }
        event_dispatcher_handle = None;
        {
            let mut guard = spirc_handle.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(ref s) = *guard {
                let _ = s.shutdown();
            }
            *guard = None;
        }
        spirc_active.store(false, Ordering::SeqCst);
        let _ = http_shutdown_tx.send(());
        let _ = http_handle.await;

    } else {
        // Pure Browse mode — no Connect infrastructure, no Spirc.
        // Session is live for Browse requests. Daemon runs until killed.
        pcm_rx_arc = None;
        flush_rx_arc = None;
        ogg_header_buf_arc = None;
        ogg_header_serial_arc = None;
        ogg_headers_complete_arc = None;
        connect_overflow_arc = None;
        connect_burst_arc = None;
        mixer_fn_opt = None;
        lms_for_reconnect = None;
        connect_player_opt = None;

        let (http_shutdown_tx, http_shutdown_rx) = tokio::sync::oneshot::channel::<()>();
        let http_handle = tokio::spawn(unified_http_server(
            listener,
            Arc::clone(&session_shared),
            Arc::clone(&spirc_active),
            Arc::clone(&spirc_handle),
            Arc::clone(&mode_state),
            Arc::clone(&browse_cancel),
            false, // enable_connect
            None,  // pcm_rx
            None,  // flush_rx
            http_shutdown_rx,
            Arc::clone(&browse_preempting),
            Arc::clone(&browse_abort_gen),
            Arc::clone(&browse_reconnect_signal),
            Arc::clone(&browse_reconnect_pending),
            Arc::clone(&consecutive_browse_fails),
            Arc::clone(&session_created_at),
            Arc::clone(&last_activity),
            passthrough,
            None,  // ogg_header_buf
            None,  // ogg_header_serial
            None,  // ogg_headers_complete
            None,  // connect_overflow
            None,  // connect_burst
            bitrate_enum,
            enable_normalisation,
            None,  // lms_notify (GH #128) — no Connect, no relay
            Arc::clone(&transfer_state),
            Arc::new(RecoveryShared::new(false)),
        ));

        // Pure Browse: wait for Ctrl+C or session reconnect.
        loop {
            tokio::select! {
                _ = browse_reconnect_signal.notified() => {
                    log::warn!("[spoton/unified] Browse-only session reconnect");
                    consecutive_browse_fails.store(0, Ordering::SeqCst);
                    let session_cur = {
                        let s = session_shared.lock().await;
                        s.clone()
                    };
                    if !session_cur.is_invalid() {
                        session_cur.shutdown_with_reason("Browse-only session reconnect");
                    }
                    let ns = Session::new(session_config.clone(), Some(reconnect_cache.clone()));
                    match ns.connect(credentials.clone(), false).await {
                        Ok(()) => {
                            *session_shared.lock().await = ns;
                            log::info!("[spoton/unified] Browse-only session reconnected");
                            { *session_created_at.lock().unwrap_or_else(|e| e.into_inner()) = Instant::now(); }
                        }
                        Err(e) => {
                            log::error!("[spoton/unified] Browse-only session reconnect failed: {e}");

                            // M19: retry with exponential backoff (1s/2s/4s) before
                            // installing a fallback. The old behavior installed a brand-new
                            // UNCONNECTED session immediately and cleared the pending flag,
                            // so the next browse failure instantly re-triggered reconnect —
                            // a tight fail loop hammering Spotify APs.
                            let mut reconnected = false;
                            for (attempt, delay_secs) in [1u64, 2, 4].iter().enumerate() {
                                tokio::time::sleep(Duration::from_secs(*delay_secs)).await;
                                log::warn!("[spoton/unified] Browse-only reconnect retry {}/3", attempt + 1);
                                let retry = Session::new(session_config.clone(), Some(reconnect_cache.clone()));
                                match retry.connect(credentials.clone(), false).await {
                                    Ok(()) => {
                                        *session_shared.lock().await = retry;
                                        log::info!("[spoton/unified] Browse-only session reconnected (retry {})", attempt + 1);
                                        { *session_created_at.lock().unwrap_or_else(|e| e.into_inner()) = Instant::now(); }
                                        reconnected = true;
                                        break;
                                    }
                                    Err(retry_err) => {
                                        log::error!("[spoton/unified] Browse-only reconnect retry {} failed: {retry_err}", attempt + 1);
                                    }
                                }
                            }
                            if !reconnected {
                                // All attempts exhausted — install a fallback so callers
                                // hold a Session object, but it is UNHEALTHY (unconnected).
                                // browse_reconnect_pending is still cleared below so a
                                // future failure can retry (the backoff has already
                                // spaced things out).
                                log::error!("[spoton/unified] Browse-only reconnect exhausted (1s/2s/4s backoff) — installing unconnected fallback session (unhealthy)");
                                let fallback = Session::new(session_config.clone(), Some(reconnect_cache.clone()));
                                *session_shared.lock().await = fallback;
                            }
                        }
                    }
                    browse_reconnect_pending.store(false, Ordering::Release);
                }
                _ = tokio::signal::ctrl_c() => break,
            }
        }

        let _ = http_shutdown_tx.send(());
        let _ = http_handle.await;
    }

    Ok(())
}

// -------------------------------------------------------------------------
// /health body (Phase 89, ACC-03; CONTRACT-89)
// -------------------------------------------------------------------------

/// Mask of the session username for the LAN-visible /health body: the first
/// min(4, L - 2) code points followed by `****`, plus L (the code-point count).
/// At least two code points always stay hidden, so prefix plus length never
/// spell out a short name (89 review WR-02); a name of one or two code points
/// gives `****`. An empty name gives ("", 0). Code points, never bytes, so a
/// multibyte name is never cut inside a character.
fn mask_session_user(name: &str) -> (String, usize) {
    let len = name.chars().count();
    if len == 0 {
        return (String::new(), 0);
    }
    let keep = len.saturating_sub(2).min(4);
    let mut masked: String = name.chars().take(keep).collect();
    masked.push_str("****");
    (masked, len)
}

/// The GET /health JSON body. The full username never enters it; serde_json
/// escapes whatever the mask holds.
fn health_json(
    session_valid: bool,
    age_secs: u64,
    idle_secs: u64,
    recovering: bool,
    username: &str,
    audio_key_denials: u32,
) -> String {
    let (session_user, session_user_len) = mask_session_user(username);
    serde_json::json!({
        "status": "ok",
        "session_valid": session_valid,
        "session_age_secs": age_secs,
        "idle_secs": idle_secs,
        "recovering": recovering,
        "session_user": session_user,
        "session_user_len": session_user_len,
        "audio_key_denials": audio_key_denials,
    })
    .to_string()
}

// 101-08 RR1-IN-A2-6: `SkipMark::arm` is used by tests only (the /control handler arms through
// `arm_from` in dispatch_with_skip_mark), so it lives here, after the production part that the
// source-text wiring tests read (everything before the first cfg(test) attribute).
#[cfg(test)]
impl SkipMark {
    /// Arms the mark (generation + 1, `now`, the serial before the skip) and returns the new
    /// generation. A second arm inside the TTL replaces the first and raises the generation.
    fn arm(&self, serial_before: u32, now: Instant) -> u64 {
        self.arm_from(serial_before, now, self.landing())
    }
}

#[cfg(test)]
mod health_json_tests {
    use super::*;

    #[test]
    fn mask_keeps_the_first_four_code_points() {
        assert_eq!(mask_session_user("31abcdefgh"), ("31ab****".to_string(), 10));
    }

    #[test]
    fn mask_of_a_short_name_hides_at_least_two_code_points() {
        // 89 review WR-02: prefix plus length must never spell out a short name
        assert_eq!(mask_session_user("a"), ("****".to_string(), 1));
        assert_eq!(mask_session_user("ab"), ("****".to_string(), 2));
        assert_eq!(mask_session_user("abc"), ("a****".to_string(), 3));
        assert_eq!(mask_session_user("abcd"), ("ab****".to_string(), 4));
        assert_eq!(mask_session_user("abcde"), ("abc****".to_string(), 5));
        assert_eq!(mask_session_user("abcdef"), ("abcd****".to_string(), 6));
    }

    #[test]
    fn mask_of_an_empty_name_is_empty() {
        assert_eq!(mask_session_user(""), (String::new(), 0));
    }

    #[test]
    fn mask_counts_code_points_not_bytes() {
        // four 2-byte letters + "user": 8 code points, 12 bytes
        assert_eq!(
            mask_session_user("\u{e4}\u{f6}\u{fc}\u{df}user"),
            ("\u{e4}\u{f6}\u{fc}\u{df}****".to_string(), 8)
        );
        // eight 3-byte CJK characters: 8 code points, 24 bytes
        assert_eq!(
            mask_session_user("\u{65e5}\u{672c}\u{8a9e}\u{6f22}\u{5b57}\u{6587}\u{5b57}\u{5217}"),
            ("\u{65e5}\u{672c}\u{8a9e}\u{6f22}****".to_string(), 8)
        );
    }

    #[test]
    fn health_json_carries_the_session_fields() {
        let v: serde_json::Value =
            serde_json::from_str(&health_json(true, 12, 3, false, "31abcdefgh", 5))
                .expect("health_json must be valid JSON");
        assert_eq!(v["status"], "ok");
        assert_eq!(v["session_valid"], true);
        assert_eq!(v["session_age_secs"], 12);
        assert_eq!(v["idle_secs"], 3);
        assert_eq!(v["recovering"], false);
        assert_eq!(v["session_user"], "31ab****");
        assert_eq!(v["session_user_len"], 10);
        assert_eq!(v["audio_key_denials"], 5);
    }

    #[test]
    fn health_json_escapes_the_mask() {
        let body = health_json(true, 0, 0, false, "\"\\abcdef", 0);
        let v: serde_json::Value =
            serde_json::from_str(&body).expect("a quote and a backslash must not break the JSON");
        assert_eq!(v["session_user"], "\"\\ab****");
    }

    #[test]
    fn health_json_never_carries_the_full_name() {
        let body = health_json(true, 0, 0, false, "31abcdefgh", 0);
        assert!(!body.contains("31abcdefgh"), "full name leaked: {body}");
        // not vacuous: the masked form must be there
        let v: serde_json::Value = serde_json::from_str(&body).expect("valid JSON");
        assert_eq!(v["session_user"], "31ab****");
        // 89 review WR-02: short names too (upper case: no key or value of the
        // body holds these letters, so a hit can only be the name itself)
        for name in ["Q", "QZ", "QZX", "QZXW", "QZXWV"] {
            let body = health_json(true, 0, 0, false, name, 0);
            assert!(!body.contains(name), "full short name leaked: {body}");
            let v: serde_json::Value = serde_json::from_str(&body).expect("valid JSON");
            assert_eq!(v["session_user_len"], name.chars().count());
        }
    }
}

/// Whether a Browse 404 verdict counts toward the dead-session reconnect,
/// decided per request (89 review WR-04). The fork's refused-key count
/// (`consecutive_denials`) is sticky: only a key that arrives resets it, so
/// "above 0" alone would switch the reconnect off after one refusal, also for
/// a dead key channel (key timeout), which never delivers a key. Instead the
/// count is read before the load and at the verdict:
/// - 0 at the verdict: no refusal is standing, the 404 counts as before (and
///   the remembered titles are dropped, a key has arrived);
/// - changed during the load: a refusal landed (this title's, or one beside
///   it), the 404 does not count, and the title is remembered;
/// - unchanged and above 0: the fork does not count the same title twice in a
///   row, so a title remembered here is a retry or replay of a refused title
///   and does not count either (else a refused account would reconnect on
///   every title); any other title saw no refusal and counts.
struct BrowseKeyRefusals {
    tracks: Vec<String>,
}

/// More titles than the halt limit (5) lets a session refuse in a row.
const BROWSE_KEY_REFUSALS_CAP: usize = 16;

static BROWSE_KEY_REFUSALS: std::sync::Mutex<BrowseKeyRefusals> =
    std::sync::Mutex::new(BrowseKeyRefusals::new());

impl BrowseKeyRefusals {
    const fn new() -> Self {
        BrowseKeyRefusals { tracks: Vec::new() }
    }

    fn counts_toward_reconnect(&mut self, track: &str, before: u32, after: u32) -> bool {
        if after == 0 {
            self.tracks.clear();
            return true;
        }
        let known = self.tracks.iter().any(|t| t == track);
        if after != before {
            if !known {
                if self.tracks.len() >= BROWSE_KEY_REFUSALS_CAP {
                    self.tracks.remove(0);
                }
                self.tracks.push(track.to_owned());
            }
            return false;
        }
        !known
    }
}

#[cfg(test)]
mod browse_denial_tests {
    use super::*;

    #[test]
    fn a_refused_key_404_is_not_a_dead_session() {
        let mut r = BrowseKeyRefusals::new();
        assert!(!r.counts_toward_reconnect("T1", 0, 1));
        assert!(!r.counts_toward_reconnect("T2", 4, 5));
    }

    #[test]
    fn a_plain_404_still_counts_toward_reconnect() {
        let mut r = BrowseKeyRefusals::new();
        assert!(r.counts_toward_reconnect("T1", 0, 0));
    }

    /// 89 review WR-04: the count stays above 0 until a key arrives, and a dead
    /// key channel never delivers one. A 404 whose own load saw no refusal
    /// (count unchanged, a title not refused before) counts again.
    #[test]
    fn a_key_timeout_after_an_earlier_refusal_counts() {
        let mut r = BrowseKeyRefusals::new();
        assert!(!r.counts_toward_reconnect("T1", 0, 1));
        assert!(r.counts_toward_reconnect("T2", 1, 1));
        assert!(r.counts_toward_reconnect("T3", 1, 1));
    }

    /// The loop guard: the fork does not count the same title twice in a row,
    /// so the LMS retries of a refused title (3 x 2 s) and a replay of it after
    /// the halt (D-14) leave the count unchanged. None of them may count, or a
    /// refused account would reconnect on every title.
    #[test]
    fn the_retries_and_replays_of_a_refused_title_never_count() {
        let mut r = BrowseKeyRefusals::new();
        for (n, t) in ["T1", "T2", "T3", "T4", "T5"].iter().enumerate() {
            let n = n as u32;
            assert!(!r.counts_toward_reconnect(t, n, n + 1), "{t}: first refusal");
            for _ in 0..3 {
                assert!(!r.counts_toward_reconnect(t, n + 1, n + 1), "{t}: LMS retry");
            }
        }
        assert!(!r.counts_toward_reconnect("T5", 5, 5), "replay of the halted title");
    }

    #[test]
    fn a_key_that_arrives_clears_the_memory() {
        let mut r = BrowseKeyRefusals::new();
        assert!(!r.counts_toward_reconnect("T1", 0, 1));
        // a key arrived (count back at 0); the 404 counts as before
        assert!(r.counts_toward_reconnect("X", 0, 0));
        // T2 refused, then T1 times out: T1 is no refused title any more
        assert!(!r.counts_toward_reconnect("T2", 0, 1));
        assert!(r.counts_toward_reconnect("T1", 1, 1));
    }

    #[test]
    fn the_memory_is_bounded() {
        let mut r = BrowseKeyRefusals::new();
        for i in 0..(BROWSE_KEY_REFUSALS_CAP as u32 + 8) {
            assert!(!r.counts_toward_reconnect(&format!("T{i}"), i, i + 1));
        }
        assert_eq!(r.tracks.len(), BROWSE_KEY_REFUSALS_CAP);
    }
}

#[cfg(test)]
mod log_filter_tests {
    use log::Log;

    /// The WARN marker of the fork core (CONTRACT-89) must pass the filter the
    /// plugin sets in RUST_LOG (Plugins/SpotOn/Unified/Daemon.pm), or it never
    /// reaches the stderr the plugin tails.
    fn marker_enabled(filter: &str, level: log::Level) -> bool {
        let logger = env_logger::Builder::new().parse_filters(filter).build();
        logger.enabled(
            &log::Metadata::builder()
                .level(level)
                .target("librespot_core::audio_key")
                .build(),
        )
    }

    #[test]
    fn the_shipped_log_filter_passes_the_core_marker() {
        let f = "spoton=info,librespot=warn";
        assert!(marker_enabled(f, log::Level::Warn));
        assert!(!marker_enabled(f, log::Level::Info));
    }

    #[test]
    fn the_diagnostic_log_filter_passes_the_core_marker() {
        let f = "spoton=debug,librespot_connect=debug,librespot_core=debug,librespot=info";
        assert!(marker_enabled(f, log::Level::Warn));
    }
}

// -------------------------------------------------------------------------
// PassthroughMixer unit tests (GH #144)
// -------------------------------------------------------------------------

#[cfg(test)]
mod passthrough_mixer_tests {
    use super::*;

    /// SpircTask::set_volume's change-guard compares self.mixer.volume()
    /// (connect/src/spirc.rs:1917) — unfaithful state breaks VolumeChanged
    /// emission, so the mixer must round-trip volume exactly.
    #[test]
    fn volume_state_round_trip() {
        for v in [0u16, 12345, u16::MAX] {
            let mixer = PassthroughMixer::open(MixerConfig::default())
                .expect("PassthroughMixer::open never fails");
            mixer.set_volume(v);
            assert_eq!(
                mixer.volume(),
                v,
                "volume() must faithfully return the last set_volume value"
            );
        }
    }

    /// Regression test for the GH #144 double-attenuation fix: the audio
    /// pipeline's VolumeGetter must be volume-independent at every setting.
    #[test]
    fn unity_attenuation_invariant() {
        for v in [0u16, 1, 32767, u16::MAX] {
            let mixer = PassthroughMixer::open(MixerConfig::default())
                .expect("PassthroughMixer::open never fails");
            mixer.set_volume(v);
            let soft_volume = mixer.get_soft_volume();
            assert_eq!(
                soft_volume.attenuation_factor(),
                1.0,
                "attenuation_factor must be 1.0 at volume={v} — GH #144 regression test"
            );
        }
    }
}

// -------------------------------------------------------------------------
// /control status mapping unit tests (GH #159)
// -------------------------------------------------------------------------

#[cfg(test)]
mod control_status_tests {
    use super::*;

    const TRANSPORT_CMDS: [&str; 4] = ["play", "pause", "next", "prev"];

    /// Active device + dispatched command — unchanged success contract.
    #[test]
    fn active_dispatched_transport_is_204() {
        for cmd in TRANSPORT_CMDS {
            assert_eq!(
                control_status(false, true, true, cmd),
                StatusCode::NO_CONTENT,
                "active + dispatched {cmd} must stay 204 (no behavior change, GH #159)"
            );
        }
    }

    /// GH #159 core: transport commands while the device is not the active
    /// Connect target must be 409, NOT 204 — regardless of whether the
    /// channel send succeeded (Spirc drops them asynchronously).
    #[test]
    fn inactive_transport_is_409() {
        for cmd in TRANSPORT_CMDS {
            assert_eq!(
                control_status(false, false, true, cmd),
                StatusCode::CONFLICT,
                "inactive {cmd} (send ok, Spirc drops it) must be 409 — GH #159"
            );
            assert_eq!(
                control_status(false, false, false, cmd),
                StatusCode::CONFLICT,
                "inactive {cmd} (handle gone / channel closed) must be 409 — GH #159"
            );
        }
    }

    /// Second None-producing path: Spirc handle gone or command channel
    /// closed while the flag still reads active — also "not an active
    /// Connect target", also 409.
    #[test]
    fn result_absent_transport_is_409() {
        for cmd in TRANSPORT_CMDS {
            assert_eq!(
                control_status(false, true, false, cmd),
                StatusCode::CONFLICT,
                "{cmd} with no Spirc handle must be 409 — GH #159"
            );
        }
    }

    /// volume/seek keep their existing mappings (204 dispatched / 422 body
    /// parse failure) — GH #159 changes only transport commands.
    #[test]
    fn volume_seek_unchanged() {
        for cmd in ["volume", "seek"] {
            assert_eq!(control_status(false, true, true, cmd), StatusCode::NO_CONTENT);
            assert_eq!(control_status(false, false, true, cmd), StatusCode::NO_CONTENT);
            assert_eq!(
                control_status(false, true, false, cmd),
                StatusCode::UNPROCESSABLE_ENTITY,
                "{cmd} body-parse failure must stay 422"
            );
            assert_eq!(
                control_status(false, false, false, cmd),
                StatusCode::UNPROCESSABLE_ENTITY,
                "{cmd} body-parse failure must stay 422 even while inactive"
            );
        }
    }

    /// Unknown commands stay 404.
    #[test]
    fn unknown_command_is_404() {
        assert_eq!(control_status(false, true, false, "bogus"), StatusCode::NOT_FOUND);
        assert_eq!(control_status(false, false, false, "bogus"), StatusCode::NOT_FOUND);
    }

    /// 89-09 (Phase 88 Pitfall 4 redone, PITFALL4=unreachable): the bound of a Browse
    /// title request is 10 s. Above the fork's key timeout chain (4.5 s: three attempts of
    /// `KEY_RESPONSE_TIMEOUT` 1.5 s in core/src/audio_key.rs), so a dead key channel still
    /// ends as a counted 404. Below the 15 s LMS waits for a status line when it opens the
    /// stream itself (`remotestreamtimeout`, a blocking read). Below the 58 s after which
    /// the fork's `request` hands back a code-2 refusal (it asks again at 3, 8, 18, 28, 38,
    /// 48 and 58 s), so that refusal cannot reach the counted 404 arm of one request. If
    /// the bound is ever moved past one of the three, the analysis in the handler must be
    /// redone.
    #[test]
    fn browse_first_signal_bound_sits_between_the_three_clocks() {
        assert_eq!(BROWSE_FIRST_SIGNAL_BOUND, Duration::from_secs(10));
        assert!(BROWSE_FIRST_SIGNAL_BOUND > Duration::from_millis(4500));
        assert!(BROWSE_FIRST_SIGNAL_BOUND < Duration::from_secs(15));
        assert!(BROWSE_FIRST_SIGNAL_BOUND < Duration::from_secs(58));
    }

    /// D-10: the reload timing line is produced once per restart, carries the three
    /// measurements and says `n/a` when no header page was seen (PCM).
    #[test]
    fn reload_timing_line_is_emitted_once_per_restart() {
        let t0 = Instant::now();
        let mut rt = ReloadTiming::new(t0);
        rt.note_headers(t0 + Duration::from_millis(40));
        rt.note_headers(t0 + Duration::from_millis(90)); // ignored: first header page only
        rt.add_parked(Duration::from_millis(120));
        let line = rt.finish(t0 + Duration::from_millis(300)).expect("first audio page");
        assert_eq!(
            line,
            "[spoton/unified] reload timing: headers at +40 ms, first audio page at +300 ms, parked 120 ms"
        );
        assert_eq!(rt.finish(t0 + Duration::from_millis(400)), None, "once per restart");
        rt.restart(t0 + Duration::from_secs(1));
        let line = rt.finish(t0 + Duration::from_millis(1250)).expect("after a restart");
        assert_eq!(
            line,
            "[spoton/unified] reload timing: headers at +n/a ms, first audio page at +250 ms, parked 0 ms"
        );
    }

    /// D-03: a Spirc handle is present and the last dispatch is older than
    /// TRANSFER_MIN_INTERVAL (or there was none) - the transfer goes out, 204.
    #[test]
    fn transfer_is_204_when_dispatched() {
        assert_eq!(transfer_status(false, true, None), StatusCode::NO_CONTENT);
        assert_eq!(
            transfer_status(false, true, Some(Duration::from_secs(10))),
            StatusCode::NO_CONTENT
        );
    }

    /// GH #223 / Pitfall 5: the transfer-back is requested precisely while
    /// the device is NOT the active Connect target, so `transfer_status` takes
    /// no activity flag at all and can never produce the 409 that
    /// `control_status` gives inactive transport commands. A present handle is
    /// the only precondition; the two calls below differ in nothing the
    /// function can see, which is the point.
    #[test]
    fn transfer_is_not_409_when_inactive() {
        let st = transfer_status(false, true, None);
        assert_ne!(st, StatusCode::CONFLICT, "inactive is the precondition of a transfer (GH #223)");
        assert_eq!(st, StatusCode::NO_CONTENT);
        // control_status keeps refusing the same inactive device for transport.
        assert_eq!(control_status(false, false, true, "play"), StatusCode::CONFLICT);
    }

    /// No Spirc handle (Browse preemption / reconnect window): 503, and the
    /// dispatch arm adds `Retry-After: 2`. The Perl side does NOT retry a
    /// refused transfer: `Backend/Librespot.pm::transferBack` takes the refusal
    /// as final for that Play gesture and falls back to Browse at once (one
    /// gesture, at most one /control/transfer, T-88-12). Only a refused
    /// /control/play or /control/pause is retried after the Retry-After
    /// (`_sendControlCommand`, 88 review WR-01).
    #[test]
    fn transfer_without_spirc_is_503() {
        assert_eq!(transfer_status(false, false, None), StatusCode::SERVICE_UNAVAILABLE);
        assert_eq!(
            transfer_status(false, false, Some(Duration::from_secs(60))),
            StatusCode::SERVICE_UNAVAILABLE
        );
    }

    /// T-88-12: a second dispatch inside TRANSFER_MIN_INTERVAL (3 s) is
    /// refused with 503 - proactive burst prevention.
    #[test]
    fn transfer_within_min_interval_is_503() {
        assert_eq!(
            transfer_status(false, true, Some(Duration::from_secs(1))),
            StatusCode::SERVICE_UNAVAILABLE
        );
        assert_eq!(
            transfer_status(false, true, Some(TRANSFER_MIN_INTERVAL)),
            StatusCode::NO_CONTENT,
            "exactly the interval is old enough"
        );
    }

    /// D-03 / GH #223: the pull-back this helper was asked for loads PAUSED
    /// when the restored remote state was paused; the helper starts audio
    /// itself on the SessionConnected that follows (armed 2 s ago).
    #[test]
    fn takeover_after_requested_transfer_plays() {
        let t0 = Instant::now();
        assert!(play_after_takeover(Some(t0), t0 + Duration::from_secs(2)));
    }

    /// D-09: a takeover nobody asked for (app selection of a paused session,
    /// 88-04's recovery takeover) never auto-plays.
    #[test]
    fn takeover_without_requested_transfer_does_not_play() {
        assert!(!play_after_takeover(None, Instant::now()));
    }

    /// T-88-30: the arm expires after TRANSFER_PLAY_WINDOW (15 s); a takeover
    /// later than that was not requested by any waiting LMS gesture. Instants
    /// are built by adding to t0 (subtracting from now can underflow).
    #[test]
    fn takeover_after_play_window_does_not_play() {
        let t0 = Instant::now();
        assert!(!play_after_takeover(Some(t0), t0 + Duration::from_secs(16)));
    }
}

// -------------------------------------------------------------------------
// Connect sink pacing tests (post-resume stall, quick 261109-ath)
// -------------------------------------------------------------------------
//
// The Connect sink must pace at 1x since start() but must NOT hold the first
// audio page back by the buffer latency: in OGG passthrough the hold-back is
// pure delay (no PositionCorrection) and every pause/resume restart then opens
// a data gap at squeezelite that is longer than the audio it still holds.
//
// Real-time tests with generous margins: no clock seam exists, and the
// thresholds (500 ms vs the 2000 ms hold-back, against operations that take microseconds) leave wide margins both ways.

#[cfg(test)]
mod sink_test_support {
    use super::*;

    /// A synthetic single-segment OGG page: "OggS", version 0, granule LE i64
    /// at 6..14, serial at 14..18, one lacing value. The sink parser checks no CRC.
    pub fn ogg_page(granule: i64, serial: u32, body_len: usize) -> Vec<u8> {
        let mut p = Vec::with_capacity(28 + body_len);
        p.extend_from_slice(b"OggS");
        p.push(0); // version
        p.push(0); // header type
        p.extend_from_slice(&granule.to_le_bytes());
        p.extend_from_slice(&serial.to_le_bytes());
        p.extend_from_slice(&0u32.to_le_bytes()); // page sequence
        p.extend_from_slice(&0u32.to_le_bytes()); // crc (unchecked)
        p.push(1); // one segment
        p.push(body_len as u8);
        p.extend(std::iter::repeat(0u8).take(body_len));
        p
    }

    /// `ogg_page` with the header type byte set to `flags` (0x04 = end of stream).
    pub fn ogg_page_flagged(granule: i64, serial: u32, body_len: usize, flags: u8) -> Vec<u8> {
        let mut p = ogg_page(granule, serial, body_len);
        p[5] = flags;
        p
    }

    pub struct Rig {
        pub sink: UnifiedHttpStreamSink,
        pub rx: mpsc::Receiver<Bytes>,
        pub overflow: Arc<AtomicBool>,
        pub header_buf: Arc<std::sync::Mutex<Vec<Bytes>>>,
        pub header_serial: Arc<AtomicU32>,
        pub headers_complete: Arc<AtomicBool>,
        pub burst: Arc<BurstArm>,
        pub track_gen: Arc<AtomicU64>,
        pub skip_mark: Arc<SkipMark>,
    }

    pub fn rig(capacity: usize, latency_ms: u64, passthrough: bool) -> Rig {
        let (pcm_tx, rx) = mpsc::channel::<Bytes>(capacity);
        let (flush_tx, _flush_rx) = watch::channel::<u64>(0);
        let header_buf = Arc::new(std::sync::Mutex::new(Vec::new()));
        let overflow = Arc::new(AtomicBool::new(false));
        let header_serial = Arc::new(AtomicU32::new(0));
        let headers_complete = Arc::new(AtomicBool::new(false));
        let burst = Arc::new(BurstArm::new());
        let track_gen = Arc::new(AtomicU64::new(0));
        let skip_mark = Arc::new(SkipMark::default());
        let sink = UnifiedHttpStreamSink::new(
            None,
            AudioFormat::S16,
            pcm_tx,
            flush_tx,
            Arc::clone(&track_gen),
            latency_ms,
            Arc::clone(&header_buf),
            Arc::clone(&header_serial),
            Arc::clone(&headers_complete),
            Arc::clone(&overflow),
            Arc::clone(&burst),
            Arc::clone(&skip_mark),
            passthrough,
        );
        Rig { sink, rx, overflow, header_buf, header_serial, headers_complete, burst, track_gen, skip_mark }
    }

    pub fn write_raw(sink: &mut UnifiedHttpStreamSink, page: Vec<u8>) {
        let mut conv = Converter::new(None);
        sink.write(AudioPacket::Raw(page), &mut conv).expect("write");
    }
}

#[cfg(test)]
mod sink_pacing_tests {
    use super::sink_test_support::*;
    use super::*;

    const SERIAL: u32 = 0x1111;

    /// RED before the fix: the first audio page after start() waits the 2000 ms
    /// buffer latency on the player thread.
    #[test]
    fn first_audio_page_after_start_is_sent_at_once() {
        let mut r = rig(256, 2000, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30)); // header (granule 0)
        let t = Instant::now();
        write_raw(&mut r.sink, ogg_page(4410, SERIAL, 30)); // first audio page
        let took = t.elapsed();
        assert!(
            took < Duration::from_millis(500),
            "first audio page after start() was held back {took:?} (hold-back must be 0, bound 500 ms)"
        );
    }

    /// RED before the fix: pause then play restarts the sink; the restart must not
    /// re-apply any hold-back to the first page.
    #[test]
    fn restart_after_stop_does_not_reapply_hold_back() {
        let mut r = rig(256, 2000, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30));
        write_raw(&mut r.sink, ogg_page(4410, SERIAL, 30));
        write_raw(&mut r.sink, ogg_page(8820, SERIAL, 30));
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
        let t = Instant::now();
        write_raw(&mut r.sink, ogg_page(13230, SERIAL, 30)); // mid-track resume page
        let took = t.elapsed();
        assert!(
            took < Duration::from_millis(500),
            "first page after stop()+start() was held back {took:?}"
        );
    }

    /// RED before the fix (PCM twin): the first Samples packet is released after
    /// its own duration (50 ms), not after 50 ms + the 2000 ms buffer latency.
    #[test]
    fn pcm_first_packet_after_start_is_not_held_back() {
        let mut r = rig(256, 2000, false);
        r.sink.start().unwrap();
        let mut conv = Converter::new(None);
        // 2205 frames * 2 channels = 50 ms of stereo silence.
        let samples = vec![0.0f64; 2205 * NUM_CHANNELS as usize];
        let t = Instant::now();
        r.sink.write(AudioPacket::Samples(samples), &mut conv).unwrap();
        let took = t.elapsed();
        assert!(
            took < Duration::from_millis(500),
            "first PCM packet after start() was held back {took:?}"
        );
    }

    /// Guard (green before and after): pacing stays 1x. The page whose granule is
    /// 100 ms past the first audio page is not released before ~100 ms since start().
    #[test]
    fn pacing_stays_one_x() {
        let mut r = rig(256, 0, true);
        r.sink.start().unwrap();
        let t0 = Instant::now();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30));
        write_raw(&mut r.sink, ogg_page(4410, SERIAL, 30)); // offset capture, relative 0
        write_raw(&mut r.sink, ogg_page(8820, SERIAL, 30)); // relative 4410 = 100 ms
        let took = t0.elapsed();
        assert!(
            took >= Duration::from_millis(90),
            "second audio page released after {took:?}, expected >= ~100 ms (1x pacing lost)"
        );
    }

    /// Guard (green before and after): a serial change keeps the continuous
    /// timeline (existing branch), it must not reset to zero.
    #[test]
    fn serial_change_continues_timeline() {
        let mut r = rig(256, 0, true);
        r.sink.start().unwrap();
        let t0 = Instant::now();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30));
        write_raw(&mut r.sink, ogg_page(4410, SERIAL, 30));
        write_raw(&mut r.sink, ogg_page(8820, SERIAL, 30)); // timeline 100 ms
        write_raw(&mut r.sink, ogg_page(0, SERIAL + 1, 30)); // next track headers
        write_raw(&mut r.sink, ogg_page(4410, SERIAL + 1, 30)); // base 100 ms + 100 ms
        let took = t0.elapsed();
        assert!(
            took >= Duration::from_millis(190),
            "timeline reset on serial change: finished after {took:?}, expected >= ~200 ms"
        );
    }
}

// -------------------------------------------------------------------------
// Fresh-stream burst credit tests (quick 261109-f4r, C)
// -------------------------------------------------------------------------
//
// Real-time tests with wide margins, like the pacing tests above. The credit is
// BURST_CREDIT_FRAMES = 98440 frames (2.232 s). With the first audio page captured as
// granule offset (relative 0), page k at granule 8820*k has relative 8820*(k-1) frames:
// k = 12 is still inside the credit (97020), k = 13 is the first one that waits
// (105840 - 98440 = 7400 frames = 168 ms).

#[cfg(test)]
mod sink_burst_credit_tests {
    use super::sink_test_support::*;
    use super::*;

    const SERIAL: u32 = 0x5555;
    const STEP: i64 = 8820; // 200 ms

    fn drive(r: &mut Rig, ks: std::ops::RangeInclusive<i64>) {
        for k in ks {
            write_raw(&mut r.sink, ogg_page(STEP * k, SERIAL, 30));
        }
    }

    /// RED before the fix: today the 12 pages take ~2.2 s.
    #[test]
    fn fresh_relay_start_releases_first_two_seconds_unpaced() {
        let mut r = rig(256, 0, true);
        r.burst.arm();
        r.sink.start().unwrap();
        let t = Instant::now();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30)); // header
        drive(&mut r, 1..=12);
        let took = t.elapsed();
        assert!(
            took < Duration::from_millis(300),
            "first 2.2 s of a fresh relay start took {took:?} (credit missing, bound 300 ms)"
        );
        let mut n = 0;
        while r.rx.try_recv().is_ok() {
            n += 1;
        }
        assert_eq!(n, 13, "header + 12 audio pages all delivered");
    }

    /// Guard (green before, and after): the first page past the credit waits, and 1x holds
    /// from there on: no burst beyond the credit.
    #[test]
    fn page_after_credit_is_paced_and_one_x_holds() {
        let mut r = rig(256, 0, true);
        r.burst.arm();
        r.sink.start().unwrap();
        let t0 = Instant::now();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30));
        drive(&mut r, 1..=12);
        let t = Instant::now();
        drive(&mut r, 13..=13);
        let took = t.elapsed();
        assert!(
            took >= Duration::from_millis(150),
            "page 13 (7400 frames past the credit) was released after {took:?}, expected >= ~168 ms"
        );
        drive(&mut r, 14..=15);
        let total = t0.elapsed();
        // page 15: relative 123480 - 98440 = 25040 frames = 568 ms
        assert!(
            total >= Duration::from_millis(520),
            "page 15 released after {total:?} since start, expected >= ~568 ms (1x lost after the credit)"
        );
    }

    /// Guard (green before and after): without an arm there is no credit, 1x from start().
    #[test]
    fn no_credit_without_relay_start() {
        let mut r = rig(256, 0, true);
        r.sink.start().unwrap();
        let t = Instant::now();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30));
        drive(&mut r, 1..=6); // relative 44100 = 1.0 s
        let took = t.elapsed();
        assert!(took >= Duration::from_millis(900), "no arm, yet 6 pages took only {took:?}");
    }

    // 101.1-03 (D-01, D-02): `no_credit_on_resume` is replaced by
    // `sink_pause_topup_tests::pause_topup_no_credit_without_pause_flag` (the 380 ms rule kept
    // for a resume without a pause flag) and `pause_topup_resume_after_known_lead` (a pause
    // resume tops the lead up; the contract changed on purpose, not by accident).

    /// A reconnect in the middle of a track (timeline older than the fresh window) gets no
    /// credit, and its arm is consumed by that write, so a pause/resume right afterwards
    /// does not pick it up either. (The window is shrunk to 100 ms; production: 5 s.)
    #[test]
    fn no_credit_on_relay_restart_mid_track() {
        let mut r = rig(256, 0, true);
        r.sink.burst_fresh_window = Duration::from_millis(100);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30));
        write_raw(&mut r.sink, ogg_page(STEP, SERIAL, 30)); // relative 0
        write_raw(&mut r.sink, ogg_page(STEP + 4410, SERIAL, 30)); // 100 ms, paced
        std::thread::sleep(Duration::from_millis(150)); // timeline now ~250 ms old > window
        r.burst.arm(); // mid-track relay restart
        let t = Instant::now();
        write_raw(&mut r.sink, ogg_page(STEP + 22050, SERIAL, 30)); // 500 ms since start
        let took = t.elapsed();
        assert!(
            took >= Duration::from_millis(200),
            "mid-track relay restart: page released after {took:?}, expected ~250 ms (credit leaked)"
        );
        // The arm was consumed above: pause/resume right after gets nothing.
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
        r.sink.burst_fresh_window = BURST_FRESH_WINDOW;
        let t = Instant::now();
        write_raw(&mut r.sink, ogg_page(STEP * 50, SERIAL, 30));
        write_raw(&mut r.sink, ogg_page(STEP * 52, SERIAL, 30)); // 400 ms later
        let took = t.elapsed();
        assert!(
            took >= Duration::from_millis(380),
            "resume after a mid-track restart took {took:?} for 400 ms, the consumed arm came back"
        );
    }

    /// An arm older than BURST_ARM_MAX_AGE (relay started long before the sink did) is stale.
    #[test]
    fn stale_arm_gives_no_credit() {
        let mut r = rig(256, 0, true);
        r.burst.arm_at(Instant::now().checked_sub(Duration::from_secs(20)).expect("clock"));
        r.sink.start().unwrap();
        let t = Instant::now();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30));
        drive(&mut r, 1..=3); // relative 17640 = 400 ms
        let took = t.elapsed();
        assert!(took >= Duration::from_millis(380), "stale arm bought a credit: {took:?}");
    }

    /// PCM twin. 44 packets of 2205 frames = 97020 frames, inside the credit.
    #[test]
    fn pcm_fresh_relay_start_releases_first_two_seconds_unpaced() {
        let mut r = rig(256, 0, false);
        r.burst.arm(); // PCM: the relay may start before the sink does
        r.sink.start().unwrap();
        let mut conv = Converter::new(None);
        let t = Instant::now();
        for _ in 0..44 {
            let samples = vec![0.0f64; 2205 * NUM_CHANNELS as usize];
            r.sink.write(AudioPacket::Samples(samples), &mut conv).unwrap();
        }
        let took = t.elapsed();
        assert!(took < Duration::from_millis(300), "PCM: 2.2 s of a fresh relay start took {took:?}");
    }

    /// PCM guard: no arm, 1x.
    #[test]
    fn pcm_no_credit_without_relay_start() {
        let mut r = rig(256, 0, false);
        r.sink.start().unwrap();
        let mut conv = Converter::new(None);
        let t = Instant::now();
        for _ in 0..10 {
            let samples = vec![0.0f64; 2205 * NUM_CHANNELS as usize];
            r.sink.write(AudioPacket::Samples(samples), &mut conv).unwrap();
        }
        let took = t.elapsed();
        assert!(took >= Duration::from_millis(450), "PCM, no arm: 10 packets (500 ms) took only {took:?}");
    }

    // ---- Phase 95-10, lever L5: the burst credit of a skip-driven relay start ----
    //
    // A skip-driven start (a relay that starts inside the skip mark) meets a mid-track sink:
    // its start credit is long used, its timeline older than the fresh window, so the new
    // serial filled the LMS start gate at 1x (95-09: LEVER95 id=L5). The fresh window is
    // shrunk to 100 ms here so 250 ms of timeline stand for "mid-track" (production: 5 s).

    const S1: u32 = 0x5556;
    const S2: u32 = 0x5557;
    const S3: u32 = 0x5558;

    fn drive_serial(r: &mut Rig, serial: u32, ks: std::ops::RangeInclusive<i64>) {
        for k in ks {
            write_raw(&mut r.sink, ogg_page(STEP * k, serial, 30));
        }
    }

    /// A passthrough sink mid-track on SERIAL: start credit granted and used up (pages 1..=12),
    /// then 150 ms of wall time so the timeline is older than the (shrunk) fresh window.
    fn mid_track_rig() -> Rig {
        let mut r = rig(256, 0, true);
        r.sink.burst_fresh_window = Duration::from_millis(100);
        r.burst.arm();
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30));
        drive(&mut r, 1..=12);
        std::thread::sleep(Duration::from_millis(150));
        r
    }

    fn count_serial(rx: &mut mpsc::Receiver<Bytes>, serial: u32) -> usize {
        let mut n = 0;
        while let Ok(b) = rx.try_recv() {
            n += ogg_pages(&b).iter().filter(|p| p.serial == serial).count();
        }
        n
    }

    /// RED before the fix: after a dispatched skip the relay starts inside the mark; the
    /// in-flight page of the pre-skip serial is still written, then the new serial. Its first
    /// BURST_CREDIT_FRAMES (pages 1..=12, 97020 frames past page 1) must pass unpaced, like a
    /// session start. Today they take ~2.4 s at 1x.
    #[test]
    fn skip95_onset_l5_skip_start_releases_the_new_serial_unpaced() {
        let mut r = mid_track_rig();
        let mark = SkipMark::default();
        let now = Instant::now();
        let _gen = mark.arm(SERIAL, now);
        relay_start_arm(&r.burst, mark.active(now), true);
        drive(&mut r, 13..=13); // in-flight page of the pre-skip serial
        let t = Instant::now();
        write_raw(&mut r.sink, ogg_page(0, S1, 30)); // new serial headers
        drive_serial(&mut r, S1, 1..=12);
        let took = t.elapsed();
        assert!(
            took < Duration::from_millis(300),
            "skip-driven start: the first 2.2 s of the new serial took {took:?} (no credit, bound 300 ms)"
        );
        assert_eq!(count_serial(&mut r.rx, S1), 13, "S1 header + 12 audio pages all delivered");
    }

    /// RED before the fix: the skip arm is not consumed by audio of the pre-skip serial (the
    /// in-flight page and any page before the new serial arrives); the first audio of the new
    /// serial consumes it.
    #[test]
    fn skip95_onset_l5_old_serial_page_does_not_consume_the_arm() {
        let mut r = mid_track_rig();
        let mark = SkipMark::default();
        let now = Instant::now();
        let _gen = mark.arm(SERIAL, now);
        relay_start_arm(&r.burst, mark.active(now), true);
        drive(&mut r, 13..=14); // two pages of the pre-skip serial
        assert!(
            r.burst.armed.load(Ordering::Acquire),
            "a page of the pre-skip serial consumed the skip arm"
        );
        write_raw(&mut r.sink, ogg_page(0, S1, 30)); // headers only: no audio, arm stays
        assert!(r.burst.armed.load(Ordering::Acquire), "a header page consumed the skip arm");
        let t = Instant::now();
        drive_serial(&mut r, S1, 1..=6);
        let took = t.elapsed();
        assert!(!r.burst.armed.load(Ordering::Acquire), "the first new-serial audio consumes the arm");
        assert!(took < Duration::from_millis(300), "new serial after the held arm took {took:?}");
    }

    /// Guard (green before and after): a gapless serial change without a mark, after a
    /// mid-track relay reconnect (a relay start outside any mark), stays at 1x.
    #[test]
    fn skip95_onset_l5_gapless_serial_change_stays_one_x() {
        let mut r = mid_track_rig();
        relay_start_arm(&r.burst, None, true); // mid-track reconnect, no mark
        drive(&mut r, 13..=13);
        let t = Instant::now();
        write_raw(&mut r.sink, ogg_page(0, S1, 30));
        // S1 page 3: timeline 114660 + 26460 - credit 98440 = 42680 frames = 968 ms since start
        drive_serial(&mut r, S1, 1..=3);
        let took = t.elapsed();
        assert!(
            took >= Duration::from_millis(450),
            "gapless serial change without a mark took {took:?}, expected ~600 ms (credit leaked)"
        );
    }

    /// RED before the fix: one credit per mark generation. A second relay start inside the
    /// SAME generation (a reconnect inside the TTL) gets no second credit; the next skip (a new
    /// generation) gets its own.
    #[test]
    fn skip95_onset_l5_one_credit_per_mark_generation() {
        let mut r = mid_track_rig();
        let mark = SkipMark::default();
        let now = Instant::now();
        let _gen1 = mark.arm(SERIAL, now);
        relay_start_arm(&r.burst, mark.active(now), true);
        drive(&mut r, 13..=13);
        let t = Instant::now();
        write_raw(&mut r.sink, ogg_page(0, S1, 30));
        drive_serial(&mut r, S1, 1..=12);
        let took = t.elapsed();
        assert!(took < Duration::from_millis(300), "generation 1: new serial took {took:?}");

        // Same generation again (mark still active, s0 still SERIAL): no second credit.
        relay_start_arm(&r.burst, mark.active(Instant::now()), true);
        let t = Instant::now();
        write_raw(&mut r.sink, ogg_page(0, S2, 30));
        // S2 page 3 lies 8820 * 14 frames past S1 page 1, 568 ms beyond the credit
        drive_serial(&mut r, S2, 1..=3);
        let took = t.elapsed();
        assert!(
            took >= Duration::from_millis(400),
            "same mark generation: S2 took {took:?}, a second credit leaked"
        );

        // Next skip: a new generation earns its own credit.
        let now = Instant::now();
        let _gen2 = mark.arm(S2, now);
        relay_start_arm(&r.burst, mark.active(now), true);
        let t = Instant::now();
        write_raw(&mut r.sink, ogg_page(0, S3, 30));
        drive_serial(&mut r, S3, 1..=12);
        let took = t.elapsed();
        assert!(took < Duration::from_millis(300), "generation 2: new serial took {took:?}");
    }

    /// The INFO line of a granted skip credit is pinned (diagnostic, read by no acceptance).
    #[test]
    fn skip95_onset_l5_credit_line_is_pinned() {
        // 98-11 (A1-WR-1): the sentence names what leaves at this write
        // (elapsed + credit_frames - timeline); `credit_frames=` keeps the raw pacing offset.
        assert_eq!(
            skip_credit_line(2, 1234, 196880, 105840, 7400),
            "[spoton/unified] skip-driven relay start: burst credit 98440 frames (2232ms) for the new serial 1234 gen=2 credit_frames=196880 timeline=105840 elapsed=7400"
        );
        // Offset 0 (the sink was further behind wall time than the cap): the whole gap leaves.
        assert_eq!(
            skip_credit_line(3, 77, 0, 90000, 190000),
            "[spoton/unified] skip-driven relay start: burst credit 100000 frames (2267ms) for the new serial 77 gen=3 credit_frames=0 timeline=90000 elapsed=190000"
        );
    }

    /// 98-10 D-12 IN-03: the production part keeps the skip start wired: `relay_start_skip` is called
    /// exactly once with the mark read after the header wait and the header serial, and nothing in
    /// production arms the burst directly (`burst.arm();` is a test helper form). The `_kept` call
    /// (`relay_start_arm_kept`) has its own pin, `rr3_wr_01_relay_start_hands_the_kept_frames_over_...`.
    #[test]
    fn skip95_relay_start_skip_is_wired_once() {
        let src = include_str!("unified.rs");
        let production = src.split("\n#[cfg(test)]\nmod ").next().expect("production part");
        let code: String = production.lines().filter(|l| !l.trim_start().starts_with("//")).collect::<Vec<_>>().join("\n");
        assert_eq!(
            code.matches("relay_start_skip(skip_mark_now, diag_s0)").count(),
            1,
            "the relay start reads the skip mark once and hands it to relay_start_skip"
        );
        assert_eq!(code.matches("burst.arm();").count(), 0, "production never arms the burst directly");
    }

    /// 95-10 review WR-01, RED before the fix: a skip that changed nothing (the pre-skip serial
    /// keeps flowing past the mark's TTL) must not leave its arm to pay the next serial change.
    /// The pre-skip serial plays on at 1x for ~3.4 s after the arm, then a gapless change to S1
    /// follows inside BURST_ARM_MAX_AGE: S1 stays at 1x.
    #[test]
    fn skip95_onset_l5_noop_skip_then_serial_change_stays_one_x() {
        let mut r = mid_track_rig();
        let mark = SkipMark::default();
        let now = Instant::now();
        let _gen = mark.arm(SERIAL, now);
        relay_start_arm(&r.burst, mark.active(now), true);
        // pre-skip serial at 1x: page 30 is due 157340 frames = 3.57 s after start, the arm was
        // made ~0.17 s after start, so the last pages come later than SKIP_ARM_TTL after it
        drive(&mut r, 13..=30);
        assert!(now.elapsed() > SKIP_ARM_TTL, "the old serial did not outlast the TTL: {:?}", now.elapsed());
        let t = Instant::now();
        write_raw(&mut r.sink, ogg_page(0, S1, 30));
        // S1 page 3: 255780 + 26460 - 98440 = 183800 frames = 4.17 s after start, ~0.6 s from here
        drive_serial(&mut r, S1, 1..=3);
        let took = t.elapsed();
        assert!(
            took >= Duration::from_millis(450),
            "a no-op skip's arm paid the next serial change: S1 took {took:?}, expected ~600 ms at 1x"
        );
    }

    /// Guard (green before and after): a skip arm older than BURST_ARM_MAX_AGE buys nothing.
    #[test]
    fn skip95_onset_l5_stale_skip_arm_gives_no_credit() {
        let mut r = mid_track_rig();
        let old = Instant::now().checked_sub(Duration::from_secs(20)).expect("clock");
        r.burst.arm_skip_at(1, SERIAL, old);
        drive(&mut r, 13..=13);
        let t = Instant::now();
        write_raw(&mut r.sink, ogg_page(0, S1, 30));
        drive_serial(&mut r, S1, 1..=3);
        let took = t.elapsed();
        assert!(took >= Duration::from_millis(450), "a stale skip arm bought a credit: S1 took {took:?}");
    }

    /// Guard (green before and after): stop()/start() on the pre-skip serial (a pause/resume
    /// while the skip arm is held) gets no credit; the resumed serial stays at 1x.
    #[test]
    fn skip95_onset_l5_resume_while_held_stays_one_x() {
        let mut r = mid_track_rig();
        let mark = SkipMark::default();
        let now = Instant::now();
        let _gen = mark.arm(SERIAL, now);
        relay_start_arm(&r.burst, mark.active(now), true);
        drive(&mut r, 13..=13);
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
        let t = Instant::now();
        write_raw(&mut r.sink, ogg_page(STEP * 20, SERIAL, 30)); // resume page, offset capture
        write_raw(&mut r.sink, ogg_page(STEP * 22, SERIAL, 30)); // 400 ms later
        let took = t.elapsed();
        assert!(took >= Duration::from_millis(380), "resume while the skip arm is held took {took:?}");
        assert!(r.burst.armed.load(Ordering::Acquire), "audio of the pre-skip serial consumed the arm");
    }

    /// Guard (green before and after): PCM relays are untouched by L5. A relay start inside a
    /// mark on a mid-track PCM sink arms plainly and gets no credit.
    #[test]
    fn skip95_onset_l5_pcm_skip_start_stays_one_x() {
        let mut r = rig(256, 0, false);
        r.sink.burst_fresh_window = Duration::from_millis(100);
        r.burst.arm();
        r.sink.start().unwrap();
        let mut conv = Converter::new(None);
        for _ in 0..44 {
            let samples = vec![0.0f64; 2205 * NUM_CHANNELS as usize];
            r.sink.write(AudioPacket::Samples(samples), &mut conv).unwrap();
        }
        std::thread::sleep(Duration::from_millis(150));
        let mark = SkipMark::default();
        let now = Instant::now();
        let _gen = mark.arm(SERIAL, now);
        relay_start_arm(&r.burst, mark.active(now), false);
        let t = Instant::now();
        // 64 packets = 141120 frames - credit 98440 = 42680 frames = 968 ms since start
        for _ in 0..20 {
            let samples = vec![0.0f64; 2205 * NUM_CHANNELS as usize];
            r.sink.write(AudioPacket::Samples(samples), &mut conv).unwrap();
        }
        let took = t.elapsed();
        assert!(took >= Duration::from_millis(700), "PCM skip start took {took:?}, a credit leaked");
    }

    // ---- Phase 96.4 D-11 (GH #236): a skip just after the relay start ----
    //
    // The player's GET can beat LMS's /control/next by a few ms: the relay then starts without
    // the mark (plain arm, resync to the old position). A skip inside LATE_SKIP_WINDOW arms the
    // skip credit retroactively from the relay loop (SkipFilter::poll, at=loop).

    /// A relay cursor filter of a GET-first start (no mark at the start) with the sink's arm.
    fn late_skip_filter(r: &Rig, mark: &Arc<SkipMark>, t0: Instant) -> SkipFilter {
        let start = relay_start_skip(None, SERIAL);
        SkipFilter::at_start(Arc::clone(mark), &start, 1, t0).with_burst(Arc::clone(&r.burst))
    }

    /// Pure decision, pinned at window-1 ms, window and window+1 ms (SC5 boundary).
    #[test]
    fn gh236_late_skip_inside_window_arms() {
        let t0 = Instant::now();
        let w = LATE_SKIP_WINDOW.as_millis() as u64;
        for ms in [1, w - 1, w] {
            assert!(
                late_skip_arms(t0, t0 + Duration::from_millis(ms), false),
                "a skip {ms} ms after the relay start must arm (window {w} ms, inclusive)"
            );
        }
    }

    #[test]
    fn gh236_late_skip_boundary_plus_one_ms_does_not_arm() {
        let t0 = Instant::now();
        let w = LATE_SKIP_WINDOW.as_millis() as u64;
        assert!(
            !late_skip_arms(t0, t0 + Duration::from_millis(w + 1), false),
            "a skip {} ms after the relay start is outside the window",
            w + 1
        );
    }

    #[test]
    fn gh236_late_skip_after_new_serial_audio_does_not_arm() {
        let t0 = Instant::now();
        assert!(
            !late_skip_arms(t0, t0 + Duration::from_millis(10), true),
            "new-serial audio was already served: the skip must not arm"
        );
    }

    /// RED before the fix: the relay started without the mark (plain arm on a mid-track sink),
    /// the skip arrives 10 ms later. The new serial must get the credit like a skip-driven start.
    #[test]
    fn gh236_late_skip_gives_burst_credit() {
        let mut r = mid_track_rig();
        let mark = Arc::new(SkipMark::default());
        let t0 = Instant::now();
        relay_start_arm(&r.burst, None, true); // GET first: plain arm
        let mut f = late_skip_filter(&r, &mark, t0);
        let at = t0 + Duration::from_millis(10);
        let _gen = mark.arm(SERIAL, at);
        assert_eq!(f.poll(at, SERIAL), None);
        drive(&mut r, 13..=13); // in-flight page of the pre-skip serial
        let t = Instant::now();
        write_raw(&mut r.sink, ogg_page(0, S1, 30)); // new serial headers
        drive_serial(&mut r, S1, 1..=12);
        let took = t.elapsed();
        assert!(
            took < Duration::from_millis(300),
            "late skip: the first 2.2 s of the new serial took {took:?} (no credit, bound 300 ms)"
        );
        assert_eq!(count_serial(&mut r.rx, S1), 13, "S1 header + 12 audio pages all delivered");
    }

    /// Guard (green before and after): a skip after the window gets no credit, 1x as today.
    #[test]
    fn gh236_skip_after_window_gets_no_credit() {
        let mut r = mid_track_rig();
        let mark = Arc::new(SkipMark::default());
        let t0 = Instant::now();
        relay_start_arm(&r.burst, None, true);
        let mut f = late_skip_filter(&r, &mark, t0);
        let at = t0 + LATE_SKIP_WINDOW + Duration::from_millis(1);
        let _gen = mark.arm(SERIAL, at);
        assert_eq!(f.poll(at, SERIAL), None);
        drive(&mut r, 13..=13);
        let t = Instant::now();
        write_raw(&mut r.sink, ogg_page(0, S1, 30));
        // S1 page 3: timeline 105840 + 26460 - credit 98440 = 33860 frames = 768 ms since start
        drive_serial(&mut r, S1, 1..=3);
        let took = t.elapsed();
        assert!(
            took >= Duration::from_millis(450),
            "a skip {} ms after the relay start took {took:?}, expected ~600 ms (credit leaked)",
            LATE_SKIP_WINDOW.as_millis() + 1
        );
    }

    /// RED before the fix: a mark inside the window cancels the old-position resync.
    #[test]
    fn gh236_resync_cancelled_when_mark_arrives_in_window() {
        assert!(!late_resync_proceeds(Some((2, SERIAL))));
    }

    #[test]
    fn gh236_resync_proceeds_without_mark() {
        assert!(late_resync_proceeds(None));
    }

    #[test]
    fn gh236_late_skip_line_form() {
        assert_eq!(
            late_skip_armed_line(7, 3, 21845, 12),
            "[spoton/unified] /stream: late skip armed relay_gen=7 gen=3 s0=21845 after_ms=12"
        );
    }

    #[test]
    fn gh236_resync_cancelled_line_form() {
        assert_eq!(
            resync_cancelled_line(7, 3),
            "[spoton/unified] /stream: relay start resync cancelled (late skip) relay_gen=7 gen=3"
        );
    }

    // ---- GH #236, rig 101-09 run 2 (late 160 ms): the old page that falls due before the mark ----
    //
    // In the GET-first order the relay has no mark yet. An old-serial page the sink pushes
    // between the GET and the POST was forwarded at once (k=2 of the run: the page 83 ms after
    // the GET, the skip 138 ms after it) and the player played it as the first sound of the new
    // connection (OLD_AFTER_STOP). A relay that starts without a mark holds the start serial's
    // live audio back for LATE_SKIP_WINDOW, unless the sink granted the start its fresh credit.

    /// The cursor of a GET-first relay start as the /stream handler builds it: the start
    /// serial's headers were replayed (`last_serial`), no mark, the sink's arm.
    fn late_cursor(mark: &Arc<SkipMark>, burst: &Arc<BurstArm>, t0: Instant) -> RelayCursor {
        RelayCursor { last_serial: SERIAL, ..d13_cursor(mark, burst, t0) }
    }

    fn first_granule(step: &RelayStep) -> Option<(u32, i64)> {
        match step {
            RelayStep::Chunk(b) => ogg_pages(b).first().map(|p| (p.serial, p.granule)),
            _ => None,
        }
    }

    /// RED before the fix: the real order of the failing skip through the real sink and relay.
    /// The old page that falls due before the mark must not be served; the late mark drops it,
    /// the new serial keeps its credit and the D-13 report is the one of the live path.
    #[test]
    fn gh236_late_skip_old_page_before_the_mark_is_not_served() {
        let mut r = mid_track_rig();
        while r.rx.try_recv().is_ok() {} // served by the relay before this one
        let mark = Arc::new(SkipMark::default());
        let overflow = AtomicBool::new(false);
        let t0 = Instant::now();
        relay_start_arm(&r.burst, None, true); // GET first: plain arm
        let mut cur = late_cursor(&mark, &r.burst, t0);
        drive(&mut r, 13..=13); // the old serial's next page falls due inside the window
        let at_page = t0 + Duration::from_millis(83);
        assert!(
            matches!(relay_step_at(&mut r.rx, &overflow, &mut cur, at_page), RelayStep::Idle),
            "an old-serial page 83 ms after a GET-first relay start was served before the skip could arrive"
        );
        let at = t0 + Duration::from_millis(138);
        let gen = mark.arm(SERIAL, at); // the POST
        assert!(matches!(relay_step_at(&mut r.rx, &overflow, &mut cur, at), RelayStep::Idle));
        assert_eq!(cur.skip.drop_serial, Some(SERIAL), "the late mark arms the filter");
        assert_eq!(cur.skip.dropped, 1, "the held page goes through the filter's drop");
        drive(&mut r, 14..=14); // the in-flight page
        assert!(matches!(relay_step_at(&mut r.rx, &overflow, &mut cur, at), RelayStep::Idle));
        let t = Instant::now();
        write_raw(&mut r.sink, ogg_page(0, S1, 30));
        drive_serial(&mut r, S1, 1..=12);
        let took = t.elapsed();
        assert!(took < Duration::from_millis(300), "the late skip lost its credit: {took:?}");
        let (mut old, mut new) = (0, 0);
        while let RelayStep::Chunk(b) = relay_step_at(&mut r.rx, &overflow, &mut cur, at) {
            for p in ogg_pages(&b) {
                if p.serial == SERIAL { old += 1 } else { new += 1 }
            }
        }
        assert_eq!((old, new), (0, 13), "only the new serial reaches the player");
        assert_eq!(
            r.burst.take_skip_refund(),
            Some((gen, STEP as u64)),
            "the held page is the predecessor of the in-flight page, as on the live path"
        );
    }

    /// RED before the fix: without a skip nothing is lost. The pages are still held at the
    /// window (inclusive, as `late_skip_arms`) and forwarded in order one millisecond after it.
    #[test]
    fn gh236_late_hold_releases_in_order_after_the_window() {
        let mark = Arc::new(SkipMark::default());
        let burst = Arc::new(BurstArm::new());
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        let t0 = Instant::now();
        relay_start_arm(&burst, None, true);
        let mut cur = late_cursor(&mark, &burst, t0);
        tx.try_send(Bytes::from(ogg_page(13 * STEP, SERIAL, 30))).unwrap();
        assert!(matches!(
            relay_step_at(&mut rx, &overflow, &mut cur, t0 + Duration::from_millis(83)),
            RelayStep::Idle
        ));
        tx.try_send(Bytes::from(ogg_page(14 * STEP, SERIAL, 30))).unwrap();
        assert!(
            matches!(relay_step_at(&mut rx, &overflow, &mut cur, t0 + LATE_SKIP_WINDOW), RelayStep::Idle),
            "still held at the window itself"
        );
        let after = t0 + LATE_SKIP_WINDOW + Duration::from_millis(1);
        let a = relay_step_at(&mut rx, &overflow, &mut cur, after);
        let b = relay_step_at(&mut rx, &overflow, &mut cur, after);
        assert_eq!(first_granule(&a), Some((SERIAL, 13 * STEP)), "first held page first");
        assert_eq!(first_granule(&b), Some((SERIAL, 14 * STEP)), "then the second");
        assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, after), RelayStep::Idle));
        assert_eq!(cur.skip.dropped, 0, "nothing was dropped");
        // the hold is over for this relay: a later page of the same serial passes at once
        tx.try_send(Bytes::from(ogg_page(15 * STEP, SERIAL, 30))).unwrap();
        let c = relay_step_at(&mut rx, &overflow, &mut cur, after);
        assert_eq!(first_granule(&c), Some((SERIAL, 15 * STEP)));
    }

    /// Guard (green before and after): a session start or a resume is not held. The first
    /// write after the arm gets the fresh credit, and that page goes out at once.
    #[test]
    fn gh236_late_hold_not_on_a_fresh_start() {
        let mut r = rig(256, 0, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30)); // headers
        drive(&mut r, 1..=1);
        while r.rx.try_recv().is_ok() {} // header replay and kept backlog of the start
        let mark = Arc::new(SkipMark::default());
        let overflow = AtomicBool::new(false);
        let t0 = Instant::now();
        relay_start_arm(&r.burst, None, true);
        let mut cur = late_cursor(&mark, &r.burst, t0);
        drive(&mut r, 2..=2);
        let s = relay_step_at(&mut r.rx, &overflow, &mut cur, t0 + Duration::from_millis(10));
        assert_eq!(
            first_granule(&s),
            Some((SERIAL, 2 * STEP)),
            "the first page of a fresh start was held back (start latency)"
        );
    }

    /// RED before the fix: a page that was in flight when the relay started (pushed before
    /// the sink saw the arm) waits only until the sink answers the arm with the fresh credit,
    /// not for the window; the order is kept.
    #[test]
    fn gh236_late_hold_ends_when_the_fresh_credit_is_granted() {
        let mut r = rig(256, 0, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30));
        drive(&mut r, 1..=1);
        while r.rx.try_recv().is_ok() {}
        drive(&mut r, 2..=2); // in flight: in the channel, the arm below not seen by the sink
        let mark = Arc::new(SkipMark::default());
        let overflow = AtomicBool::new(false);
        let t0 = Instant::now();
        relay_start_arm(&r.burst, None, true);
        let mut cur = late_cursor(&mark, &r.burst, t0);
        let at = t0 + Duration::from_millis(5);
        assert!(
            matches!(relay_step_at(&mut r.rx, &overflow, &mut cur, at), RelayStep::Idle),
            "the sink has not answered the arm yet: a skip may still arrive"
        );
        drive(&mut r, 3..=3); // takes the arm: fresh credit
        let a = relay_step_at(&mut r.rx, &overflow, &mut cur, at);
        let b = relay_step_at(&mut r.rx, &overflow, &mut cur, at);
        assert_eq!(first_granule(&a), Some((SERIAL, 2 * STEP)), "released at the grant, inside the window");
        assert_eq!(first_granule(&b), Some((SERIAL, 3 * STEP)));
    }

    /// RED before the fix: the first chunk of another serial ends the hold; what was held goes
    /// out before it, in order, and the hold does not come back.
    #[test]
    fn gh236_late_hold_ends_at_another_serial_in_order() {
        let mark = Arc::new(SkipMark::default());
        let burst = Arc::new(BurstArm::new());
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        let t0 = Instant::now();
        relay_start_arm(&burst, None, true);
        let mut cur = late_cursor(&mark, &burst, t0);
        tx.try_send(Bytes::from(ogg_page(13 * STEP, SERIAL, 30))).unwrap();
        assert!(matches!(
            relay_step_at(&mut rx, &overflow, &mut cur, t0 + Duration::from_millis(20)),
            RelayStep::Idle
        ));
        tx.try_send(Bytes::from(ogg_page(0, S1, 30))).unwrap();
        let at = t0 + Duration::from_millis(40);
        let a = relay_step_at(&mut rx, &overflow, &mut cur, at);
        let b = relay_step_at(&mut rx, &overflow, &mut cur, at);
        assert_eq!(first_granule(&a), Some((SERIAL, 13 * STEP)));
        assert_eq!(first_granule(&b), Some((S1, 0)));
        assert_eq!(cur.last_serial, S1);
        tx.try_send(Bytes::from(ogg_page(STEP, S1, 30))).unwrap();
        let c = relay_step_at(&mut rx, &overflow, &mut cur, at);
        assert_eq!(first_granule(&c), Some((S1, STEP)), "no hold for the serial that ended it");
    }

    /// Guard (green before and after): only chunks that are wholly pages of the start serial
    /// are held. A chunk that spans the old serial and the next one, and bytes without a
    /// complete page, pass byte-identical at once.
    #[test]
    fn gh236_late_hold_only_for_chunks_wholly_of_the_start_serial() {
        let mut mixed = ogg_page(13 * STEP, SERIAL, 30);
        mixed.extend(ogg_page(0, S1, 30));
        for chunk in [mixed, b"no complete ogg page".to_vec()] {
            let mark = Arc::new(SkipMark::default());
            let burst = Arc::new(BurstArm::new());
            let (tx, mut rx) = mpsc::channel::<Bytes>(16);
            let overflow = AtomicBool::new(false);
            let t0 = Instant::now();
            relay_start_arm(&burst, None, true);
            let mut cur = late_cursor(&mark, &burst, t0);
            tx.try_send(Bytes::from(chunk.clone())).unwrap();
            match relay_step_at(&mut rx, &overflow, &mut cur, t0 + Duration::from_millis(20)) {
                RelayStep::Chunk(b) => assert_eq!(&b[..], &chunk[..]),
                _ => panic!("a chunk that is not wholly of the start serial was held"),
            }
        }
    }

    /// Guard (green before and after): a start that read the mark (POST first, the sink
    /// already on the new serial) holds nothing: that audio is the skip's burst.
    /// 101-08 RR8-WR-A2-1: also when the mark of an earlier skip inside the TTL was claimed
    /// already (skip 1 POST first, skip 2 POST first 1.5 s later): the start is the first one
    /// under skip 2's mark, its new serial is not held and keeps the skip credit.
    #[test]
    fn gh236_late_hold_not_for_a_start_inside_the_mark() {
        let mark = Arc::new(SkipMark::default());
        let burst = Arc::new(BurstArm::new());
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        let t0 = Instant::now();
        let gen = mark.arm(SERIAL, t0);
        let start = relay_start_skip(mark.active(t0), S1);
        assert_eq!(start, RelayStartSkip { drop_serial: None, gen, resync: false });
        relay_start_arm(&burst, mark.active(t0), true);
        let mut cur = RelayCursor {
            passthrough: true,
            last_serial: S1,
            headers: None,
            skip: SkipFilter::at_start(Arc::clone(&mark), &start, 1, t0).with_burst(Arc::clone(&burst)),
        };
        tx.try_send(Bytes::from(ogg_page(STEP, S1, 30))).unwrap();
        let s = relay_step_at(&mut rx, &overflow, &mut cur, t0 + Duration::from_millis(10));
        assert_eq!(first_granule(&s), Some((S1, STEP)), "the new serial of a skip-driven start was held back");

        // RR8-WR-A2-1: the second of two POST-first skips inside one TTL.
        let mut r = mid_track_rig();
        while r.rx.try_recv().is_ok() {}
        let mark = Arc::new(SkipMark::default());
        let t1 = Instant::now();
        let g1 = skip1_post_first(&mut r, &mark, &overflow, t1);
        let t2 = t1 + Duration::from_millis(1500);
        let g2 = mark.arm(S1, t2); // POST 2 first
        assert!(g2 > g1);
        write_raw(&mut r.sink, ogg_page(0, S2, 30)); // the sink is on S2 before the GET
        while r.rx.try_recv().is_ok() {} // the header snapshot of the start
        let start = relay_start_skip(mark.active(t2), S2);
        assert_eq!(start, RelayStartSkip { drop_serial: None, gen: g2, resync: false });
        relay_start_arm(&r.burst, mark.active(t2), true);
        let mut cur = RelayCursor {
            passthrough: true,
            last_serial: S2,
            headers: None,
            skip: SkipFilter::at_start(Arc::clone(&mark), &start, 3, t2).with_burst(Arc::clone(&r.burst)),
        };
        let t = Instant::now();
        drive_serial(&mut r, S2, 1..=12);
        let took = t.elapsed();
        assert!(took < Duration::from_millis(300), "skip 2 (POST first) lost its credit: {took:?}");
        let s = relay_step_at(&mut r.rx, &overflow, &mut cur, t2 + Duration::from_millis(10));
        assert_eq!(
            first_granule(&s),
            Some((S2, STEP)),
            "the new serial of the second POST-first skip inside the TTL was held back"
        );
    }

    /// Skip 1 of the two-skip cells, POST first (SERIAL -> S1): the mark is armed before the
    /// GET, the relay start reads it while the sink is still on SERIAL and arms the drop; the
    /// sink writes the in-flight page, then S1 with the skip credit. Leaves the sink on S1.
    fn skip1_post_first(r: &mut Rig, mark: &Arc<SkipMark>, overflow: &AtomicBool, t1: Instant) -> u64 {
        let g1 = mark.arm(SERIAL, t1);
        let start = relay_start_skip(mark.active(t1), SERIAL);
        assert_eq!(start, RelayStartSkip { drop_serial: Some(SERIAL), gen: g1, resync: false });
        relay_start_arm(&r.burst, mark.active(t1), true);
        let mut r1 = RelayCursor {
            passthrough: true,
            last_serial: 0,
            headers: None,
            skip: SkipFilter::at_start(Arc::clone(mark), &start, 1, t1).with_burst(Arc::clone(&r.burst)),
        };
        drive(r, 13..=13); // the in-flight page
        write_raw(&mut r.sink, ogg_page(0, S1, 30));
        drive_serial(r, S1, 1..=12);
        let at = t1 + Duration::from_millis(10);
        let mut s1_pages = 0;
        for _ in 0..32 {
            if let RelayStep::Chunk(b) = relay_step_at(&mut r.rx, overflow, &mut r1, at) {
                s1_pages += ogg_pages(&b).iter().filter(|p| p.serial == S1).count();
            }
        }
        assert_eq!(s1_pages, 13, "skip 1: the relay serves S1 (headers + 12 pages)");
        g1
    }

    /// Skip 1 of the two-skip cells, GET first (SERIAL -> S1): the relay starts without a mark
    /// and holds the old page, the late mark arms the filter and the skip credit (`poll`).
    fn skip1_get_first(r: &mut Rig, mark: &Arc<SkipMark>, overflow: &AtomicBool, t1: Instant) -> u64 {
        relay_start_arm(&r.burst, None, true);
        let mut r1 = late_cursor(mark, &r.burst, t1);
        drive(r, 13..=13);
        assert!(matches!(
            relay_step_at(&mut r.rx, overflow, &mut r1, t1 + Duration::from_millis(83)),
            RelayStep::Idle
        ));
        let at = t1 + Duration::from_millis(138);
        let g1 = mark.arm(SERIAL, at);
        assert!(matches!(relay_step_at(&mut r.rx, overflow, &mut r1, at), RelayStep::Idle));
        assert_eq!(r1.skip.drop_serial, Some(SERIAL), "skip 1: the late mark arms the filter");
        drive(r, 14..=14);
        write_raw(&mut r.sink, ogg_page(0, S1, 30));
        drive_serial(r, S1, 1..=12);
        let mut s1_pages = 0;
        for _ in 0..32 {
            if let RelayStep::Chunk(b) = relay_step_at(&mut r.rx, overflow, &mut r1, at) {
                s1_pages += ogg_pages(&b).iter().filter(|p| p.serial == S1).count();
            }
        }
        assert_eq!(s1_pages, 13, "skip 1: the relay serves S1 (headers + 12 pages)");
        g1
    }

    /// Skip 2 of the two-skip cells, GET first, 1.5 s after skip 1 (inside its mark's TTL):
    /// the relay start reads skip 1's mark (g1, SERIAL) against the S1 snapshot, so no drop.
    /// The S1 page that falls due before POST 2 must not be served; POST 2 (S1 -> S2) drops it,
    /// and S2 keeps skip 2's credit.
    fn skip2_get_first_inside_the_ttl(r: &mut Rig, mark: &Arc<SkipMark>, overflow: &AtomicBool, g1: u64, t2: Instant) {
        let start = relay_start_skip(mark.active(t2), S1);
        assert_eq!(start, RelayStartSkip { drop_serial: None, gen: g1, resync: false });
        relay_start_arm(&r.burst, mark.active(t2), true);
        let mut cur = RelayCursor {
            passthrough: true,
            last_serial: S1,
            headers: None,
            skip: SkipFilter::at_start(Arc::clone(mark), &start, 2, t2).with_burst(Arc::clone(&r.burst)),
        };
        drive_serial(r, S1, 13..=13); // S1's next page falls due inside the window
        assert!(
            matches!(relay_step_at(&mut r.rx, overflow, &mut cur, t2 + Duration::from_millis(83)), RelayStep::Idle),
            "an S1 page 83 ms after a GET-first start inside skip 1's mark was served before skip 2 could arrive"
        );
        let at = t2 + Duration::from_millis(138);
        let g2 = mark.arm(S1, at); // POST 2
        assert!(matches!(relay_step_at(&mut r.rx, overflow, &mut cur, at), RelayStep::Idle));
        assert_eq!(cur.skip.drop_serial, Some(S1), "skip 2's late mark arms the filter");
        assert_eq!(cur.skip.dropped, 1, "the held S1 page goes through the filter's drop");
        drive_serial(r, S1, 14..=14); // the in-flight page
        assert!(matches!(relay_step_at(&mut r.rx, overflow, &mut cur, at), RelayStep::Idle));
        let t = Instant::now();
        write_raw(&mut r.sink, ogg_page(0, S2, 30));
        drive_serial(r, S2, 1..=12);
        let took = t.elapsed();
        assert!(took < Duration::from_millis(300), "skip 2 lost its credit: {took:?}");
        let (mut old, mut new) = (0, 0);
        while let RelayStep::Chunk(b) = relay_step_at(&mut r.rx, overflow, &mut cur, at) {
            for p in ogg_pages(&b) {
                if p.serial == S2 { new += 1 } else { old += 1 }
            }
        }
        assert_eq!((old, new), (0, 13), "only S2 reaches the player after skip 2");
        assert!(g2 > g1);
    }

    /// 101-08 RR8-WR-A2-1, RED before the fix: skip 1 POST first, skip 2 GET first 1.5 s later.
    /// Skip 2's start reads skip 1's mark, which skip 1's own start had already claimed; it
    /// is a later start under a handled mark and must hold like a start without a mark.
    #[test]
    fn gh236_late_hold_second_skip_after_a_post_first_skip() {
        let mut r = mid_track_rig();
        while r.rx.try_recv().is_ok() {}
        let mark = Arc::new(SkipMark::default());
        let overflow = AtomicBool::new(false);
        let t1 = Instant::now();
        let g1 = skip1_post_first(&mut r, &mark, &overflow, t1);
        skip2_get_first_inside_the_ttl(&mut r, &mark, &overflow, g1, t1 + Duration::from_millis(1500));
    }

    /// 101-08 RR8-WR-A2-1, RED before the fix: skip 1 GET first (its late mark claimed by the
    /// relay's `poll`), skip 2 GET first 1.5 s later: held as well.
    #[test]
    fn gh236_late_hold_second_skip_after_a_get_first_skip() {
        let mut r = mid_track_rig();
        while r.rx.try_recv().is_ok() {}
        let mark = Arc::new(SkipMark::default());
        let overflow = AtomicBool::new(false);
        let t1 = Instant::now();
        let g1 = skip1_get_first(&mut r, &mark, &overflow, t1);
        skip2_get_first_inside_the_ttl(&mut r, &mark, &overflow, g1, t1 + Duration::from_millis(1500));
    }

    /// The POST-first cells of 101-08 RR9 (SERIAL -> S1): an old relay R1 started on SERIAL
    /// `age` before the POST (a restart, or the GET of an earlier skip) and polls the POST's
    /// mark before the skip's own GET; the new title is on the sink before that GET, so the
    /// skip's start reads (g, SERIAL) against the S1 snapshot. Returns the skip's cursor, its
    /// start time, and the sink with S1's 12 credit pages written.
    fn post_first_skip_after_a_relay_of_age(age: Duration) -> (Rig, AtomicBool, RelayCursor, Instant) {
        let mut r = mid_track_rig();
        while r.rx.try_recv().is_ok() {}
        let mark = Arc::new(SkipMark::default());
        let overflow = AtomicBool::new(false);
        let t_r1 = Instant::now();
        relay_start_arm(&r.burst, None, true); // R1's GET: plain arm
        let mut r1 = late_cursor(&mark, &r.burst, t_r1);
        let t_post = t_r1 + age;
        let g = mark.arm(SERIAL, t_post); // the POST
        assert!(matches!(relay_step_at(&mut r.rx, &overflow, &mut r1, t_post), RelayStep::Idle));
        assert_eq!(r1.skip.drop_serial, Some(SERIAL), "R1 arms the drop for the POST's mark");
        write_raw(&mut r.sink, ogg_page(0, S1, 30)); // the new title is on the sink before the GET
        while r.rx.try_recv().is_ok() {} // the header snapshot of the start
        let t2 = t_post + Duration::from_millis(40);
        let start = relay_start_skip(mark.active(t2), S1);
        assert_eq!(start, RelayStartSkip { drop_serial: None, gen: g, resync: false });
        relay_start_arm(&r.burst, mark.active(t2), true);
        let cur = RelayCursor {
            passthrough: true,
            last_serial: S1,
            headers: None,
            skip: SkipFilter::at_start(Arc::clone(&mark), &start, 2, t2).with_burst(Arc::clone(&r.burst)),
        };
        let t = Instant::now();
        drive_serial(&mut r, S1, 1..=12);
        let took = t.elapsed();
        assert!(took < Duration::from_millis(300), "the POST-first skip lost its credit: {took:?}");
        (r, overflow, cur, t2)
    }

    /// 101-08 RR9-WR-A2-1, accepted behaviour (pinned, not a defect fix): the previous relay
    /// started 150 ms before the POST, so its `poll` late-arms and claims the POST's mark, and
    /// the skip's own start reads a claimed mark: it is held once, for at most
    /// `LATE_SKIP_WINDOW`. Nothing of S1 is served up to the window, all 12 pages are released
    /// in order one millisecond after it, nothing is dropped (no wrong audio).
    #[test]
    fn gh236_late_hold_post_first_skip_after_a_young_relay_is_held_once() {
        let (mut r, overflow, mut cur, t2) = post_first_skip_after_a_relay_of_age(Duration::from_millis(150));
        assert!(cur.skip.hold_until.is_some(), "the start under the mark R1 claimed holds");
        for at in [t2 + Duration::from_millis(10), t2 + LATE_SKIP_WINDOW] {
            for _ in 0..32 {
                assert!(
                    matches!(relay_step_at(&mut r.rx, &overflow, &mut cur, at), RelayStep::Idle),
                    "an S1 page was served inside the hold"
                );
            }
        }
        let after = t2 + LATE_SKIP_WINDOW + Duration::from_millis(1);
        let mut served = Vec::new();
        while let RelayStep::Chunk(b) = relay_step_at(&mut r.rx, &overflow, &mut cur, after) {
            served.extend(ogg_pages(&b).iter().map(|p| (p.serial, p.granule)));
        }
        let want: Vec<(u32, i64)> = (1..=12).map(|k| (S1, STEP * k)).collect();
        assert_eq!(served, want, "the held S1 pages are released in order at the window end");
        assert_eq!(cur.skip.dropped, 0, "nothing was dropped");
    }

    /// 101-08 RR9-IN-A2-2: the loop arm outside the window does not claim. The previous relay
    /// started 1 s before the POST, so its `poll` loop-arms without the credit and without a
    /// claim; the skip's own start is the first under the mark and its new serial is served at
    /// once (+10 ms), not held. RED under LH-CLAIMLOOP (claim at every loop arm).
    #[test]
    fn gh236_late_hold_post_first_skip_after_an_old_relay_not_held() {
        let (mut r, overflow, mut cur, t2) = post_first_skip_after_a_relay_of_age(Duration::from_millis(1000));
        let s = relay_step_at(&mut r.rx, &overflow, &mut cur, t2 + Duration::from_millis(10));
        assert_eq!(
            first_granule(&s),
            Some((S1, STEP)),
            "the new serial of a POST-first skip after a relay older than the window was held back"
        );
        assert!(cur.skip.hold_until.is_none(), "no hold for the first start under the mark");
    }

    #[test]
    fn gh236_late_hold_line_form() {
        assert_eq!(
            late_hold_line(7, "skip", 1, 138),
            "[spoton/unified] /stream: late skip hold ended relay_gen=7 reason=skip held_chunks=1 after_ms=138"
        );
    }

    // ---- 101-08 A2-CR-01 (D-13): Previous while PLAYING on OGG passthrough ----
    //
    // A Previous at 3 s or later is a seek to 0 on the same decoder: no sink stop/start, no
    // new GET. The in-flight page of the old serial is charged on the timeline and dropped by
    // the relay's old-serial filter; the decoder's seek writes one EOS-flagged pseudo-page
    // carrying the next page's granule, followed in the same chunk by the new serial's headers.
    // Both used to be charged and never delivered (about two page times of lead per press).

    const D13_S: u32 = 0x6000;

    fn d13_cursor(mark: &Arc<SkipMark>, burst: &Arc<BurstArm>, t0: Instant) -> RelayCursor {
        let start = relay_start_skip(None, SERIAL);
        RelayCursor {
            passthrough: true,
            last_serial: 0,
            headers: None,
            skip: SkipFilter::at_start(Arc::clone(mark), &start, 1, t0).with_burst(Arc::clone(burst)),
        }
    }

    fn seek_chunk(eos_granule: i64, old: u32, new: u32) -> Vec<u8> {
        let mut c = ogg_page_flagged(eos_granule, old, 30, 0x04);
        c.extend(ogg_page(0, new, 30));
        c
    }

    /// RED before the fix: the seek pseudo-page must not move the timeline (no base jump, no park).
    #[test]
    fn d13_seek_eos_page_is_not_charged() {
        let mut r = mid_track_rig();
        let before = r.sink.ogg_timeline_frames;
        let t = Instant::now();
        write_raw(&mut r.sink, seek_chunk(12 * STEP + 44100, SERIAL, S1));
        let took = t.elapsed();
        assert_eq!(
            r.sink.ogg_track_base_frames, before,
            "the new serial's base must be the timeline before the seek chunk"
        );
        assert!(took < Duration::from_millis(300), "the seek chunk parked {took:?}");
    }

    /// RED before the fix: the relay reports the granule span of the dropped in-flight page.
    #[test]
    fn d13_filter_reports_the_dropped_page_span() {
        let mark = Arc::new(SkipMark::default());
        let burst = Arc::new(BurstArm::new());
        let t0 = Instant::now();
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        let mut cur = d13_cursor(&mark, &burst, t0);
        let at = t0 + Duration::from_secs(1);
        tx.try_send(Bytes::from(ogg_page(12 * STEP, SERIAL, 30))).unwrap();
        assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, at), RelayStep::Chunk(_)));
        let gen = mark.arm(SERIAL, at);
        tx.try_send(Bytes::from(ogg_page(13 * STEP, SERIAL, 30))).unwrap();
        assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, at), RelayStep::Idle));
        // 101-08 RR1-WR-A2-1: reported only when the new serial disarms the filter.
        assert_eq!(burst.take_skip_refund(), None, "no report while the filter still drops");
        tx.try_send(Bytes::from(ogg_page(0, S1, 30))).unwrap();
        assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, at), RelayStep::Chunk(_)));
        assert_eq!(burst.take_skip_refund(), Some((gen, STEP as u64)));
    }

    /// 101-08 RR1-WR-A2-1, RED before the fix: while the filter still drops the old serial the
    /// sink gets no refund, so N old-serial pages through the real sink and relay still take
    /// about N page times (a skip that changes nothing burns no extra old-title audio). The
    /// span goes back to the sink once the new serial disarms the filter.
    #[test]
    fn d13_old_serial_stays_paced_until_the_new_serial() {
        const N: i64 = 5;
        let mut r = mid_track_rig();
        let mark = Arc::new(SkipMark::default());
        let burst = Arc::clone(&r.burst);
        let t0 = Instant::now();
        let overflow = AtomicBool::new(false);
        let mut cur = d13_cursor(&mark, &burst, t0);
        let at = t0 + Duration::from_secs(1);
        while let RelayStep::Chunk(_) = relay_step_at(&mut r.rx, &overflow, &mut cur, at) {}
        let _gen = mark.arm(SERIAL, at);
        let t = Instant::now();
        for k in 13..13 + N {
            write_raw(&mut r.sink, ogg_page(k * STEP, SERIAL, 30));
            assert!(matches!(relay_step_at(&mut r.rx, &overflow, &mut cur, at), RelayStep::Idle));
        }
        let took = t.elapsed();
        assert_eq!(r.sink.refund_frames, 0, "no refund while the old serial is still dropped");
        let page_ms = STEP as u128 * 1000 / u128::from(SAMPLE_RATE);
        assert!(
            took.as_millis() >= (N as u128 - 2) * page_ms,
            "{N} dropped old-serial pages took {} ms, about {} expected",
            took.as_millis(),
            N as u128 * page_ms
        );
        write_raw(&mut r.sink, ogg_page(0, S1, 30));
        assert!(matches!(relay_step_at(&mut r.rx, &overflow, &mut cur, at), RelayStep::Chunk(_)));
        write_raw(&mut r.sink, ogg_page(STEP, S1, 30));
        assert_eq!(r.sink.refund_frames, N as u64 * STEP as u64, "the whole span at the new serial");
    }

    /// 101-08 RR1-WR-A2-1: a filter that runs out of its TTL (the skip changed nothing) reports
    /// nothing; the dropped span is discarded.
    #[test]
    fn d13_expired_filter_reports_no_refund() {
        let mark = Arc::new(SkipMark::default());
        let burst = Arc::new(BurstArm::new());
        let t0 = Instant::now();
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        let mut cur = d13_cursor(&mark, &burst, t0);
        let at = t0 + Duration::from_secs(1);
        tx.try_send(Bytes::from(ogg_page(12 * STEP, SERIAL, 30))).unwrap();
        assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, at), RelayStep::Chunk(_)));
        let _gen = mark.arm(SERIAL, at);
        tx.try_send(Bytes::from(ogg_page(13 * STEP, SERIAL, 30))).unwrap();
        assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, at), RelayStep::Idle));
        let late = at + SKIP_ARM_TTL;
        tx.try_send(Bytes::from(ogg_page(14 * STEP, SERIAL, 30))).unwrap();
        assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, late), RelayStep::Chunk(_)));
        assert_eq!(cur.skip.drop_serial, None, "disarmed at the TTL");
        assert_eq!(burst.take_skip_refund(), None, "an expired filter reports nothing");
        // and the discarded span does not ride along with the next skip's report
        let gen2 = mark.arm(SERIAL, late);
        tx.try_send(Bytes::from(ogg_page(15 * STEP, SERIAL, 30))).unwrap();
        assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, late), RelayStep::Idle));
        tx.try_send(Bytes::from(ogg_page(0, S1, 30))).unwrap();
        assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, late), RelayStep::Chunk(_)));
        assert_eq!(burst.take_skip_refund(), Some((gen2, STEP as u64)), "page 15 after 14 only");
    }

    /// RED before the fix: a refund report is applied at the next audio write.
    #[test]
    fn d13_refund_is_applied_at_the_next_audio_write() {
        let mut r = mid_track_rig();
        r.burst.add_skip_refund(1, STEP as u64);
        drive(&mut r, 13..=13);
        assert_eq!(r.sink.refund_frames, STEP as u64);
    }

    /// RED before the fix: the refunds of one generation stop at the cap.
    #[test]
    fn d13_refund_capped_per_generation() {
        let mut r = mid_track_rig();
        r.burst.add_skip_refund(1, BURST_CREDIT_FRAMES);
        drive(&mut r, 13..=13);
        r.burst.add_skip_refund(1, BURST_CREDIT_FRAMES);
        drive(&mut r, 14..=14);
        assert_eq!(r.sink.refund_frames, BURST_CREDIT_FRAMES);
    }

    /// Frames of audio the player got: per serial the granule span of the forwarded audio pages.
    fn d13_delivered(chunk: &Bytes, last: &mut std::collections::HashMap<u32, i64>) -> i128 {
        let mut n = 0i128;
        for p in ogg_pages(chunk) {
            if p.granule > 0 {
                let g0 = last.insert(p.serial, p.granule).unwrap_or(0);
                n += i128::from(p.granule - g0);
            }
        }
        n
    }

    fn d13_lead(r: &Rig, delivered: i128) -> i128 {
        let paced = r.sink.ogg_timeline_frames as i128
            - i128::from(r.sink.credit_frames)
            - i128::from(r.sink.refund_frames);
        delivered - paced
    }

    /// RED before the fix: five Previous presses while PLAYING leave the player's lead where it
    /// was (delivered - (timeline - credit - refund) unchanged); today it drops by 10 pages.
    #[test]
    fn d13_five_previous_presses_keep_the_lead() {
        let mut r = mid_track_rig();
        let mark = Arc::new(SkipMark::default());
        let burst = Arc::clone(&r.burst);
        let t0 = Instant::now();
        let overflow = AtomicBool::new(false);
        let mut cur = d13_cursor(&mark, &burst, t0);
        let mut last = std::collections::HashMap::new();
        let mut delivered = 0i128;
        let mut at = t0 + Duration::from_secs(1);
        while let RelayStep::Chunk(c) = relay_step_at(&mut r.rx, &overflow, &mut cur, at) {
            delivered += d13_delivered(&c, &mut last);
        }
        let lead0 = d13_lead(&r, delivered);
        let mut serial = SERIAL;
        let mut g = 12 * STEP;
        for press in 0..5u32 {
            at += Duration::from_millis(500);
            let _gen = mark.arm(serial, at);
            write_raw(&mut r.sink, ogg_page(g + STEP, serial, 30)); // in-flight page
            assert!(matches!(relay_step_at(&mut r.rx, &overflow, &mut cur, at), RelayStep::Idle));
            let next = D13_S + press;
            write_raw(&mut r.sink, seek_chunk(g + 2 * STEP, serial, next));
            write_raw(&mut r.sink, ogg_page(STEP, next, 30));
            write_raw(&mut r.sink, ogg_page(2 * STEP, next, 30));
            while let RelayStep::Chunk(c) = relay_step_at(&mut r.rx, &overflow, &mut cur, at) {
                delivered += d13_delivered(&c, &mut last);
            }
            serial = next;
            g = 2 * STEP;
        }
        // 101-08 RR1-WR-A2-1: a press's refund is reported at its disarm, after the sink wrote
        // the new serial's pages; the sink applies it at its next audio write.
        write_raw(&mut r.sink, ogg_page(g + STEP, serial, 30));
        while let RelayStep::Chunk(c) = relay_step_at(&mut r.rx, &overflow, &mut cur, at) {
            delivered += d13_delivered(&c, &mut last);
        }
        let lead5 = d13_lead(&r, delivered);
        assert_eq!(
            lead5 - lead0,
            0,
            "lead after five presses moved by {} frames ({} pages)",
            lead5 - lead0,
            (lead5 - lead0) / i128::from(STEP)
        );
    }

    /// Guard: a natural EOS page alone in its chunk stays charged.
    #[test]
    fn d13_natural_eos_page_is_charged() {
        let mut r = mid_track_rig();
        write_raw(&mut r.sink, ogg_page_flagged(13 * STEP, SERIAL, 30, 0x04));
        assert_eq!(r.sink.ogg_timeline_frames, 12 * STEP as u128);
    }

    /// Guard: the seek pseudo-page is never refunded.
    #[test]
    fn d13_seek_pseudo_page_is_not_refunded() {
        let mark = Arc::new(SkipMark::default());
        let burst = Arc::new(BurstArm::new());
        let t0 = Instant::now();
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        let mut cur = d13_cursor(&mark, &burst, t0);
        let at = t0 + Duration::from_secs(1);
        tx.try_send(Bytes::from(ogg_page(12 * STEP, SERIAL, 30))).unwrap();
        assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, at), RelayStep::Chunk(_)));
        let _gen = mark.arm(SERIAL, at);
        tx.try_send(Bytes::from(seek_chunk(13 * STEP, SERIAL, S1))).unwrap();
        assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, at), RelayStep::Chunk(_)));
        assert_eq!(burst.take_skip_refund(), None);
    }

    /// Guard: a generation that got the skip credit gets no refund, in either order.
    #[test]
    fn d13_skip_credit_generation_gets_no_refund() {
        let mut r = mid_track_rig();
        let tl = r.sink.ogg_timeline_frames;
        r.sink.grant_skip_credit(1, S1, tl);
        r.burst.add_skip_refund(1, STEP as u64);
        drive(&mut r, 13..=13);
        assert_eq!(r.sink.refund_frames, 0, "credit first, refund second");
        let mut r = mid_track_rig();
        r.burst.add_skip_refund(1, STEP as u64);
        drive(&mut r, 13..=13);
        let tl = r.sink.ogg_timeline_frames;
        r.sink.grant_skip_credit(1, S1, tl);
        assert_eq!(r.sink.refund_frames, 0, "refund first, credit second");
    }

    /// Guard: start() and stop() void an applied and a pending refund.
    #[test]
    fn d13_start_stop_void_the_refund() {
        let mut r = mid_track_rig();
        r.burst.add_skip_refund(1, STEP as u64);
        drive(&mut r, 13..=13);
        r.sink.stop().unwrap();
        assert_eq!(r.sink.refund_frames, 0, "stop() keeps an applied refund");
        r.burst.add_skip_refund(2, STEP as u64);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(14 * STEP, SERIAL, 30));
        assert_eq!(r.sink.refund_frames, 0, "start() keeps a pending refund");
        assert_eq!(r.burst.take_skip_refund(), None);
    }

    /// 101-08 RR1-IN-A2-3 (spec b): a late report of an older generation than the open
    /// refund budget is dropped at the sink.
    #[test]
    fn d13_sink_drops_a_late_older_generation_report() {
        let mut r = mid_track_rig();
        r.burst.add_skip_refund(2, STEP as u64);
        drive(&mut r, 13..=13);
        r.burst.add_skip_refund(1, STEP as u64);
        drive(&mut r, 14..=14);
        assert_eq!(r.sink.refund_frames, STEP as u64, "generation 1 after generation 2 adds nothing");
    }

    /// 101-08 RR1-IN-A2-3 (spec b): at the relay side a late report of an older generation does
    /// not replace a newer untaken one.
    #[test]
    fn d13_older_generation_report_does_not_replace_a_newer_one() {
        let burst = BurstArm::new();
        burst.add_skip_refund(2, STEP as u64);
        burst.add_skip_refund(1, 3 * STEP as u64);
        assert_eq!(burst.take_skip_refund(), Some((2, STEP as u64)));
    }

    /// 101-08 RR1-IN-A2-3 (spec d): an overflow drain between the forwarded and the dropped page
    /// breaks the predecessor chain; the drained pages are never refunded, the chain restarts.
    #[test]
    fn d13_overflow_drain_breaks_the_predecessor_chain() {
        let mark = Arc::new(SkipMark::default());
        let burst = Arc::new(BurstArm::new());
        let t0 = Instant::now();
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        let mut cur = d13_cursor(&mark, &burst, t0);
        let at = t0 + Duration::from_secs(1);
        tx.try_send(Bytes::from(ogg_page(12 * STEP, SERIAL, 30))).unwrap();
        assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, at), RelayStep::Chunk(_)));
        for k in 13..=15 {
            tx.try_send(Bytes::from(ogg_page(k * STEP, SERIAL, 30))).unwrap();
        }
        overflow.store(true, Ordering::Release);
        assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, at), RelayStep::Idle), "drained");
        let gen = mark.arm(SERIAL, at);
        for k in 16..=17 {
            tx.try_send(Bytes::from(ogg_page(k * STEP, SERIAL, 30))).unwrap();
            assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, at), RelayStep::Idle));
        }
        tx.try_send(Bytes::from(ogg_page(0, S1, 30))).unwrap();
        assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, at), RelayStep::Chunk(_)));
        assert_eq!(burst.take_skip_refund(), Some((gen, STEP as u64)), "page 17 only, after page 16");
    }

    /// Guard: a relay with no forwarded page of the dropped serial reports no refund.
    /// 101-08 RR2-WR-A2-1: the new-serial page disarms the filter before the check (nothing is
    /// reported while it is armed), so a start-armed filter that treated its first dropped page
    /// as having a predecessor would report that page's span here.
    #[test]
    fn d13_no_predecessor_no_refund() {
        let mark = Arc::new(SkipMark::default());
        let burst = Arc::new(BurstArm::new());
        let t0 = Instant::now();
        let gen = mark.arm(SERIAL, t0);
        let start = relay_start_skip(mark.active(t0), SERIAL);
        let mut cur = RelayCursor {
            passthrough: true,
            last_serial: 0,
            headers: None,
            skip: SkipFilter::at_start(Arc::clone(&mark), &start, 1, t0).with_burst(Arc::clone(&burst)),
        };
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        tx.try_send(Bytes::from(ogg_page(13 * STEP, SERIAL, 30))).unwrap();
        assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, t0), RelayStep::Idle));
        tx.try_send(Bytes::from(ogg_page(0, S1, 30))).unwrap();
        assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, t0), RelayStep::Chunk(_)));
        assert!(cur.skip.drop_serial.is_none(), "the new serial disarmed the filter");
        assert_eq!(gen, 1);
        assert_eq!(burst.take_skip_refund(), None, "no predecessor of the first dropped page, no refund");
    }

}

// -------------------------------------------------------------------------
// Connect sink back-pressure tests (GH #202, quick 261109-ath)
// -------------------------------------------------------------------------
//
// Nobody reading pcm_rx (LMS paused/cut the stream, Browse took over, relay
// gone) must never freeze the librespot player thread: the sink drops what it
// cannot deliver, flags the overflow, and the relay discards the stale backlog
// when a reader returns.

#[cfg(test)]
mod sink_backpressure_tests {
    use super::sink_test_support::*;
    use super::*;

    const SERIAL: u32 = 0x2222;

    /// A PCM-style cursor (no header state): the plain GH #202 relay step.
    fn pcm_cursor() -> RelayCursor {
        RelayCursor { passthrough: false, last_serial: 0, headers: None, skip: SkipFilter::default() }
    }

    /// The Chunk of one relay pass, None for Idle (Replay is not expected here).
    fn take(rx: &mut mpsc::Receiver<Bytes>, overflow: &AtomicBool, cur: &mut RelayCursor) -> Option<Bytes> {
        match relay_step(rx, overflow, cur) {
            RelayStep::Chunk(b) => Some(b),
            RelayStep::Idle => None,
            RelayStep::Replay(_) => panic!("unexpected header replay"),
        }
    }

    /// Runs `f` on a worker thread; None when it does not finish in time. A red run
    /// (the old spin loop) must fail the test, not hang the suite.
    fn within<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> Option<T> {
        let (done_tx, done_rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let _ = done_tx.send(f());
        });
        done_rx.recv_timeout(Duration::from_secs(3)).ok()
    }

    /// RED before the fix: write into a full, unread channel never returns.
    #[test]
    fn write_returns_when_nobody_reads() {
        let out = within(|| {
            let mut r = rig(4, 0, true);
            r.sink.start().unwrap();
            let mut results = Vec::new();
            let mut conv = Converter::new(None);
            for _ in 0..6 {
                // header pages: no pacing, but captured into ogg_header_buf
                results.push(
                    r.sink
                        .write(AudioPacket::Raw(ogg_page(0, SERIAL, 30)), &mut conv)
                        .is_ok(),
                );
            }
            let queued = {
                let mut n = 0;
                while r.rx.try_recv().is_ok() {
                    n += 1;
                }
                n
            };
            let captured = r.header_buf.lock().unwrap().len();
            (results, r.sink.dropped, r.overflow.load(Ordering::Acquire), queued, captured)
        });
        let (results, dropped, overflow, queued, captured) = out
            .expect("write() into an unread full channel did not return within 3 s (player thread frozen, GH #202)");
        assert!(results.iter().all(|ok| *ok), "every write must return Ok on a full channel");
        assert_eq!(queued, 4, "the channel holds its 4 slots");
        assert_eq!(dropped, 2, "the 2 chunks that did not fit are dropped");
        assert!(overflow, "overflow flag must be set for the relay");
        assert_eq!(captured, 6, "header capture happens before the send, so replay survives a drop");
    }

    /// RED before the fix: the relay step discards the stale backlog once after an
    /// overflow instead of replaying it.
    #[test]
    fn relay_drains_backlog_after_overflow() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(8);
        let overflow = AtomicBool::new(false);
        for i in 0..3u8 {
            tx.try_send(Bytes::from(vec![i])).unwrap();
        }
        // no overflow: plain FIFO
        let mut cur = pcm_cursor();
        assert_eq!(take(&mut rx, &overflow, &mut cur).as_deref(), Some(&[0u8][..]));
        overflow.store(true, Ordering::Release);
        assert!(take(&mut rx, &overflow, &mut cur).is_none(), "overflow pass returns None once");
        assert!(!overflow.load(Ordering::Acquire), "flag is consumed");
        assert!(rx.try_recv().is_err(), "stale backlog is gone");
        tx.try_send(Bytes::from(vec![9u8])).unwrap();
        assert_eq!(take(&mut rx, &overflow, &mut cur).as_deref(), Some(&[9u8][..]), "live audio flows again");
    }

    /// RED before the fix: after the reader returns the player is not stuck and the
    /// first chunk the reader sees is live audio, not the stale backlog.
    #[test]
    fn reader_returning_gets_live_audio_not_backlog() {
        let out = within(|| {
            let mut r = rig(2, 0, true);
            r.sink.start().unwrap();
            let mut conv = Converter::new(None);
            // 4 pages into 2 slots: 2 stale queued, 2 dropped
            for g in [0i64, 0, 0, 0] {
                r.sink.write(AudioPacket::Raw(ogg_page(g, SERIAL, 30)), &mut conv).unwrap();
            }
            let mut cur = pcm_cursor();
            let stale_pass = take(&mut r.rx, &r.overflow, &mut cur); // reader returns
            // the player kept going while nobody read: a distinguishable live page
            r.sink.write(AudioPacket::Raw(ogg_page(0, SERIAL, 77)), &mut conv).unwrap();
            let live = take(&mut r.rx, &r.overflow, &mut cur);
            (stale_pass.is_none(), live.map(|b| b.len()))
        });
        let (stale_none, live_len) = out.expect("sink froze with nobody reading (GH #202)");
        assert!(stale_none, "first relay pass after the overflow discards the backlog");
        assert_eq!(live_len, Some(28 + 77), "reader then receives the live page");
    }

    /// Guard (green before and after): a closed receiver (Browse/relay gone for
    /// good) still surfaces as a sink error, distinct from a merely full channel.
    #[test]
    fn closed_receiver_returns_error() {
        let mut r = rig(4, 0, true);
        r.sink.start().unwrap();
        drop(r.rx);
        let mut conv = Converter::new(None);
        let res = r.sink.write(AudioPacket::Raw(ogg_page(0, SERIAL, 30)), &mut conv);
        assert!(res.is_err(), "Closed must stay an error");
    }
}

// -------------------------------------------------------------------------
// Sink edge cases that the review (sink-fix-review.md section 4) asked for
// -------------------------------------------------------------------------

#[cfg(test)]
mod sink_edge_tests {
    use super::sink_test_support::*;
    use super::*;

    const S: u32 = 0x3333;

    /// The exact shape of the `same` row and of every tap (double `endpoint: play`):
    /// ONE chunk holding [EOS page of the old serial][BOS][setup of the new serial]
    /// [first audio page of the new serial], written right after start(). Must not be
    /// held back, must leave exactly the two new-serial header pages in the buffer.
    #[test]
    fn same_track_reload_chunk_is_not_held_back() {
        let mut r = rig(256, 2000, true);
        r.sink.start().unwrap();
        let mut chunk = ogg_page(1_300_000, S, 30); // old serial, EOS-ish page
        chunk.extend(ogg_page(0, S + 1, 40)); // BOS new serial
        chunk.extend(ogg_page(0, S + 1, 50)); // setup new serial
        chunk.extend(ogg_page(5000, S + 1, 30)); // first audio new serial
        let t = Instant::now();
        write_raw(&mut r.sink, chunk);
        let took = t.elapsed();
        assert!(took < Duration::from_millis(500), "reload chunk held back {took:?}");
        let buf = r.header_buf.lock().unwrap();
        assert_eq!(buf.len(), 2, "exactly the two new-serial header pages are buffered");
        assert!(buf.iter().all(|p| u32::from_le_bytes(p[14..18].try_into().unwrap()) == S + 1));
        assert_eq!(r.header_serial.load(Ordering::Acquire), S + 1);
        assert!(r.headers_complete.load(Ordering::Acquire));
    }

    /// Upper bound for the serial-change branch (the pacing test only had a lower
    /// bound): no hidden hold-back at a track boundary.
    #[test]
    fn serial_change_first_page_released_promptly() {
        let mut r = rig(256, 2000, true);
        r.sink.start().unwrap();
        let t0 = Instant::now();
        write_raw(&mut r.sink, ogg_page(0, S, 30));
        write_raw(&mut r.sink, ogg_page(4410, S, 30));
        write_raw(&mut r.sink, ogg_page(8820, S, 30)); // timeline 100 ms
        write_raw(&mut r.sink, ogg_page(0, S + 1, 30));
        write_raw(&mut r.sink, ogg_page(4410, S + 1, 30)); // timeline 200 ms
        let took = t0.elapsed();
        assert!(took < Duration::from_millis(600), "boundary page held back: {took:?}");
    }

    /// PCM twin of write_returns_when_nobody_reads.
    #[test]
    fn pcm_write_returns_when_nobody_reads() {
        let (done_tx, done_rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let mut r = rig(2, 0, false);
            r.sink.start().unwrap();
            let mut conv = Converter::new(None);
            let mut oks = 0;
            for _ in 0..3 {
                let samples = vec![0.0f64; 2205 * NUM_CHANNELS as usize]; // 50 ms
                if r.sink.write(AudioPacket::Samples(samples), &mut conv).is_ok() {
                    oks += 1;
                }
            }
            let _ = done_tx.send((oks, r.sink.dropped, r.overflow.load(Ordering::Acquire)));
        });
        let (oks, dropped, overflow) = done_rx
            .recv_timeout(Duration::from_secs(3))
            .expect("PCM write() into an unread full channel did not return within 3 s");
        assert_eq!(oks, 3, "every PCM write returns Ok");
        assert_eq!(dropped, 1, "third 50 ms packet does not fit the 2 slots");
        assert!(overflow);
    }
}

// -------------------------------------------------------------------------
// Relay start and overflow recovery (review W-1 / W-2, quick 261109-ath)
// -------------------------------------------------------------------------

#[cfg(test)]
mod relay_recovery_tests {
    use super::sink_test_support::*;
    use super::*;

    const S: u32 = 0x4444;

    fn serial_of(b: &[u8]) -> u32 {
        u32::from_le_bytes(b[14..18].try_into().unwrap())
    }

    fn granule_of(b: &[u8]) -> i64 {
        i64::from_le_bytes(b[6..14].try_into().unwrap())
    }

    fn queue(tx: &mpsc::Sender<Bytes>, pages: Vec<Vec<u8>>) {
        for p in pages {
            tx.try_send(Bytes::from(p)).unwrap();
        }
    }

    /// W-1, RED before the fix: at relay start the sink has already pushed the header
    /// chunk and the first audio page (no hold-back any more). The audio page of the
    /// current stream must survive the drain; only the header chunk (replayed from
    /// the snapshot) is discarded.
    #[test]
    fn relay_start_keeps_first_audio_page_of_current_serial() {
        let mut r = rig(256, 0, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(0, S, 30)); // chunk 1: headers
        write_raw(&mut r.sink, ogg_page(4410, S, 30)); // chunk 2: first audio page
        let snapshot: Vec<Bytes> = r.header_buf.lock().unwrap().clone();
        let (kept, discarded) = relay_start_backlog(&mut r.rx, &r.overflow, true, &snapshot, None);
        assert_eq!(kept.len(), 1, "the first audio page must be kept (discarded {discarded})");
        assert_eq!(granule_of(&kept[0]), 4410);
        assert_eq!(serial_of(&kept[0]), S);
        assert_eq!(discarded, 1, "only the header chunk is discarded");
        assert!(r.rx.try_recv().is_err(), "channel is empty afterwards");
    }

    /// W-1, RED before the fix: a queued chunk of a foreign serial (pre-seek /
    /// previous track) is dropped, the rest survives.
    #[test]
    fn relay_start_drops_only_foreign_serial_chunks() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        queue(&tx, vec![ogg_page(9000, S - 1, 30), ogg_page(0, S, 30), ogg_page(4410, S, 30)]);
        let snapshot = vec![Bytes::from(ogg_page(0, S, 30))];
        let overflow = AtomicBool::new(false);
        let (kept, discarded) = relay_start_backlog(&mut rx, &overflow, true, &snapshot, None);
        assert_eq!(kept.len(), 1);
        assert_eq!(serial_of(&kept[0]), S);
        assert_eq!(granule_of(&kept[0]), 4410);
        assert_eq!(discarded, 2, "foreign-serial chunk + header chunk");
    }

    /// W-1, RED before the fix: filtering is per page, so a chunk spanning the old
    /// stream's tail and the new stream (the same-track reload shape) keeps only the
    /// new stream's audio page.
    #[test]
    fn relay_start_splits_mixed_chunk_by_page() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let mut chunk = ogg_page(9000, S - 1, 30);
        chunk.extend(ogg_page(0, S, 30));
        chunk.extend(ogg_page(4410, S, 31));
        queue(&tx, vec![chunk]);
        let snapshot = vec![Bytes::from(ogg_page(0, S, 30))];
        let overflow = AtomicBool::new(false);
        let (kept, _) = relay_start_backlog(&mut rx, &overflow, true, &snapshot, None);
        let all: Vec<u8> = kept.iter().flat_map(|b| b.to_vec()).collect();
        let pages = ogg_pages(&all);
        assert_eq!(pages.len(), 1, "exactly one page kept");
        assert_eq!(pages[0].serial, S);
        assert_eq!(pages[0].granule, 4410);
    }

    /// Guard (green before and after): an overflow means the whole backlog is stale.
    #[test]
    fn relay_start_after_overflow_discards_everything() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        queue(&tx, vec![ogg_page(4410, S, 30), ogg_page(8820, S, 30)]);
        let snapshot = vec![Bytes::from(ogg_page(0, S, 30))];
        let overflow = AtomicBool::new(true);
        let (kept, discarded) = relay_start_backlog(&mut rx, &overflow, true, &snapshot, None);
        assert!(kept.is_empty());
        assert_eq!(discarded, 2);
        assert!(!overflow.load(Ordering::Acquire), "flag cleared by the relay start");
        assert!(rx.try_recv().is_err());
    }

    /// Guard: PCM cannot tell stale from fresh, so it keeps the total drain. (The OGG
    /// without-snapshot half of review I-7 moved to
    /// `relay_start_without_snapshot_keeps_pending_chunks`, quick 261109-f4r.)
    #[test]
    fn relay_start_without_serial_knowledge_drains_everything() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        queue(&tx, vec![vec![1, 2, 3], vec![4, 5, 6]]);
        let (kept, discarded) = relay_start_backlog(&mut rx, &overflow, false, &[], None);
        assert!(kept.is_empty());
        assert_eq!(discarded, 2, "PCM: total drain");
    }

    /// Quick 261109-f4r (D), RED before the fix: an OGG stream without a header snapshot
    /// must NOT discard what is queued. The state is reached at a header-wait timeout with
    /// fewer than two header pages of the current serial (fresh daemon, slow session start:
    /// a header chunk can still sit in the queue, or land between the wait's timeout and this
    /// drain, and would otherwise be thrown away and leave the connection headerless until
    /// the next serial) and, since quick 261110-r38, at the early exit of the wait (headers
    /// of the current serial known absent: the queued audio is undecodable either way until
    /// the next BOS, and keeping the queue never drops a following serial's header chunk).
    /// Nothing is forwarded out of order: the chunks go out as queued, right after the
    /// (non-existent) replay. Replaces the review I-7 half of the guard above, which asserted
    /// the opposite for this one case; PCM and the overflow case keep the total drain.
    #[test]
    fn relay_start_without_snapshot_keeps_pending_chunks() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        queue(&tx, vec![ogg_page(0, S, 30), ogg_page(4410, S, 30)]);
        let (kept, discarded) = relay_start_backlog(&mut rx, &overflow, true, &[], None);
        assert_eq!(kept.len(), 2, "both queued chunks are kept (discarded {discarded})");
        assert_eq!(granule_of(&kept[0]), 0, "header chunk first, in queue order");
        assert_eq!(granule_of(&kept[1]), 4410);
        assert_eq!(discarded, 0);
        assert!(rx.try_recv().is_err(), "channel is empty afterwards");
    }

    /// Guard (green before and after): the overflow flag still means everything is stale,
    /// snapshot or not.
    #[test]
    fn relay_start_without_snapshot_after_overflow_still_discards() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(true);
        queue(&tx, vec![ogg_page(0, S, 30), ogg_page(4410, S, 30)]);
        let (kept, discarded) = relay_start_backlog(&mut rx, &overflow, true, &[], None);
        assert!(kept.is_empty());
        assert_eq!(discarded, 2);
    }

    /// Review test 6: the relay-start step clears the flag before it drains; a flag
    /// set afterwards (sink Full during/after the drain) costs exactly one more
    /// Idle pass and then live data flows (documents I-1).
    #[test]
    fn relay_start_clears_overflow_before_drain() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(true);
        queue(&tx, vec![ogg_page(4410, S, 30)]);
        let _ = relay_start_backlog(&mut rx, &overflow, true, &[], None);
        assert!(!overflow.load(Ordering::Acquire));
        overflow.store(true, Ordering::Release); // Full right after the drain
        queue(&tx, vec![ogg_page(8820, S, 30)]);
        let mut cur = RelayCursor { passthrough: true, last_serial: S, headers: None, skip: SkipFilter::default() };
        assert!(matches!(relay_step(&mut rx, &overflow, &mut cur), RelayStep::Idle), "one extra drain pass");
        queue(&tx, vec![ogg_page(13230, S, 30)]);
        assert!(matches!(relay_step(&mut rx, &overflow, &mut cur), RelayStep::Chunk(_)), "then live");
    }

    fn headers_of(r: &Rig) -> RelayHeaders {
        RelayHeaders {
            buf: Arc::clone(&r.header_buf),
            serial: Arc::clone(&r.header_serial),
            complete: Arc::clone(&r.headers_complete),
        }
    }

    /// W-2, RED before the fix: an overflow that spans a track boundary on a
    /// surviving connection. The new serial's header pages were dropped (channel
    /// full); the relay must replay them before any live page of that serial.
    #[test]
    fn overflow_across_serial_change_replays_headers_to_same_reader() {
        let mut r = rig(2, 0, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(0, S, 30)); // fills slot 1
        write_raw(&mut r.sink, ogg_page(4410, S, 30)); // fills slot 2
        write_raw(&mut r.sink, ogg_page(0, S + 1, 30)); // dropped: new track headers
        write_raw(&mut r.sink, ogg_page(4410, S + 1, 30)); // dropped
        assert!(r.overflow.load(Ordering::Acquire));
        // the connection had forwarded serial S before the reader stalled
        let mut cur = RelayCursor { passthrough: true, last_serial: S, headers: Some(headers_of(&r)), skip: SkipFilter::default() };
        let mut delivered: Vec<Vec<u8>> = Vec::new();
        let mut collect = |step: RelayStep| match step {
            RelayStep::Chunk(b) => delivered.push(b.to_vec()),
            RelayStep::Replay(pages) => delivered.extend(pages.into_iter().map(|p| p.to_vec())),
            RelayStep::Idle => {}
        };
        collect(relay_step(&mut r.rx, &r.overflow, &mut cur)); // overflow pass
        write_raw(&mut r.sink, ogg_page(8820, S + 1, 30)); // live audio of the new serial
        collect(relay_step(&mut r.rx, &r.overflow, &mut cur));
        assert!(!delivered.is_empty(), "something must reach the reader");
        assert_eq!(serial_of(&delivered[0]), S + 1);
        assert_eq!(granule_of(&delivered[0]), 0, "headers of the new serial come first, got granule {}", granule_of(&delivered[0]));
        assert_eq!(cur.last_serial, S + 1);
    }

    /// W-2 guard: the serial did not change across the overflow, so the headers must
    /// NOT be replayed (a second BOS of the same serial would re-open the link).
    #[test]
    fn overflow_same_serial_does_not_replay_headers() {
        let mut r = rig(2, 0, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(0, S, 30));
        write_raw(&mut r.sink, ogg_page(4410, S, 30));
        write_raw(&mut r.sink, ogg_page(8820, S, 30)); // dropped
        assert!(r.overflow.load(Ordering::Acquire));
        let mut cur = RelayCursor { passthrough: true, last_serial: S, headers: Some(headers_of(&r)), skip: SkipFilter::default() };
        assert!(matches!(relay_step(&mut r.rx, &r.overflow, &mut cur), RelayStep::Idle));
        assert!(matches!(relay_step(&mut r.rx, &r.overflow, &mut cur), RelayStep::Idle));
    }

    // ---- quick 261110-r38 (W1): header buffer across sink stop()/start() ----

    /// The decoder's real header shape: ONE chunk holding the BOS and the setup page.
    fn header_chunk(serial: u32, body_a: usize, body_b: usize) -> Vec<u8> {
        let mut c = ogg_page(0, serial, body_a);
        c.extend(ogg_page(0, serial, body_b));
        c
    }

    async fn wait_headers(r: &Rig, secs: u64) -> (Vec<Bytes>, Duration) {
        let t = Instant::now();
        let got = wait_for_ogg_headers(
            &*r.header_buf,
            Some(&*r.headers_complete),
            Some(&*r.header_serial),
            Duration::from_secs(secs),
        )
        .await;
        (got, t.elapsed())
    }

    /// Sink state of a track that was paused and resumed: headers + audio, stop(), start(),
    /// then the first page after the resume (an audio page: the decoder keeps its serial and
    /// does not resend the headers).
    fn paused_and_resumed(r: &mut Rig) {
        r.sink.start().unwrap();
        write_raw(&mut r.sink, header_chunk(S, 30, 31));
        write_raw(&mut r.sink, ogg_page(4410, S, 30));
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(8820, S, 30));
    }

    /// W1, RED before the fix: a pause/resume must not lose the header pages.
    #[test]
    fn resume_keeps_header_buffer_for_reconnect() {
        let mut r = rig(256, 0, true);
        paused_and_resumed(&mut r);
        let buf = r.header_buf.lock().unwrap();
        assert_eq!(buf.len(), 2, "both header pages survive stop()/start()");
        assert!(buf.iter().all(|p| serial_of(p) == S && granule_of(p) == 0));
        assert_eq!(r.header_serial.load(Ordering::Acquire), S);
        assert!(r.headers_complete.load(Ordering::Acquire));
    }

    /// W1, RED before the fix: a /stream GET after the resume gets the headers at once,
    /// not after the full wait bound.
    #[tokio::test]
    async fn reconnect_after_resume_gets_buffered_headers_at_once() {
        let mut r = rig(256, 0, true);
        paused_and_resumed(&mut r);
        let (got, took) = wait_headers(&r, 2).await;
        assert!(took < Duration::from_millis(500), "header wait took {took:?}");
        assert_eq!(got.len(), 2, "the two header pages of S");
        assert!(got.iter().all(|p| serial_of(p) == S && granule_of(p) == 0));
    }

    /// W1, RED before the fix: the headers of the current serial are known absent (first
    /// page after start() was audio, nothing buffered): the wait ends at once and the
    /// queued audio page is kept (None arm unchanged).
    #[tokio::test]
    async fn header_wait_ends_at_once_when_headers_are_known_absent() {
        let mut r = rig(256, 0, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(4410, S, 30));
        assert!(r.headers_complete.load(Ordering::Acquire));
        assert!(r.header_buf.lock().unwrap().is_empty());
        let (got, took) = wait_headers(&r, 2).await;
        assert!(took < Duration::from_millis(500), "header wait took {took:?}");
        assert!(got.is_empty());
        let (kept, discarded) = relay_start_backlog(&mut r.rx, &r.overflow, true, &got, None);
        assert_eq!(kept.len(), 1, "the queued audio page is kept (discarded {discarded})");
        assert_eq!(granule_of(&kept[0]), 4410);
    }

    /// W1 guard (mutation a): a new track after a pause replaces the retained headers.
    #[test]
    fn track_change_after_pause_replaces_buffered_headers() {
        let mut r = rig(256, 0, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, header_chunk(S, 30, 31));
        write_raw(&mut r.sink, ogg_page(4410, S, 30));
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
        assert!(
            !r.headers_complete.load(Ordering::Acquire),
            "start() must reopen the wait until the first page decides"
        );
        write_raw(&mut r.sink, header_chunk(S + 1, 30, 31));
        write_raw(&mut r.sink, ogg_page(4410, S + 1, 30));
        let buf = r.header_buf.lock().unwrap();
        assert_eq!(buf.len(), 2, "only the headers of the new serial");
        assert!(buf.iter().all(|p| serial_of(p) == S + 1));
        assert_eq!(r.header_serial.load(Ordering::Acquire), S + 1);
        assert!(r.headers_complete.load(Ordering::Acquire));
    }

    /// W1 guard (mutation b): the same serial re-emitting its header set after start()
    /// (granule 0) replaces the retained set; it is neither stacked behind it nor ignored.
    /// The re-emitted pages carry other body sizes (40/41) so a kept stale set is visible.
    #[test]
    fn same_serial_header_reemission_after_start_is_not_duplicated() {
        let mut r = rig(256, 0, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, header_chunk(S, 30, 31));
        write_raw(&mut r.sink, ogg_page(4410, S, 30));
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
        write_raw(&mut r.sink, header_chunk(S, 40, 41));
        assert!(
            !r.headers_complete.load(Ordering::Acquire),
            "a header page does not close the collection"
        );
        write_raw(&mut r.sink, ogg_page(13230, S, 30));
        let buf = r.header_buf.lock().unwrap();
        assert_eq!(buf.len(), 2, "exactly one header set");
        assert_eq!(buf[0].len(), 28 + 40, "the re-emitted BOS replaced the retained one");
        assert_eq!(buf[1].len(), 28 + 41);
        assert!(r.headers_complete.load(Ordering::Acquire));
    }

    /// W1 guard (mutation c): a seek-shaped chunk right after start() (seek while paused, the
    /// `same` row, every tap): [EOS of the old serial][BOS][setup][first audio page of S + 1].
    /// The reader must end with exactly the two S + 1 pages, never the old serial's headers.
    #[tokio::test]
    async fn seek_shaped_chunk_after_resume_replaces_buffered_headers() {
        let mut r = rig(256, 0, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, header_chunk(S, 30, 31));
        write_raw(&mut r.sink, ogg_page(4410, S, 30));
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
        let mut chunk = ogg_page(1_300_000, S, 30); // EOS page of the old serial
        chunk.extend(ogg_page(0, S + 1, 40)); // BOS new serial
        chunk.extend(ogg_page(0, S + 1, 50)); // setup new serial
        chunk.extend(ogg_page(5000, S + 1, 30)); // first audio page new serial
        write_raw(&mut r.sink, chunk);
        {
            let buf = r.header_buf.lock().unwrap();
            assert_eq!(buf.len(), 2, "exactly the two new-serial header pages");
            assert!(buf.iter().all(|p| serial_of(p) == S + 1));
        }
        assert_eq!(r.header_serial.load(Ordering::Acquire), S + 1);
        assert!(r.headers_complete.load(Ordering::Acquire));
        let (got, took) = wait_headers(&r, 2).await;
        assert!(took < Duration::from_millis(500), "header wait took {took:?}");
        assert_eq!(got.len(), 2);
        assert!(got.iter().all(|p| serial_of(p) == S + 1 && granule_of(p) == 0));
    }

    // ---- quick 261110-r38 (W2): age cap of the relay-start backlog ----

    /// Pages of serial `serial` at granules `8820 * k`, chunked `per_chunk` pages each.
    fn audio_chunks(serial: u32, ks: std::ops::RangeInclusive<i64>, per_chunk: usize) -> Vec<Vec<u8>> {
        let pages: Vec<Vec<u8>> = ks.map(|k| ogg_page(8820 * k, serial, 30)).collect();
        pages.chunks(per_chunk).map(|c| c.concat()).collect()
    }

    fn kept_pages(kept: &[Bytes]) -> Vec<(u32, i64)> {
        let all: Vec<u8> = kept.iter().flat_map(|b| b.to_vec()).collect();
        ogg_pages(&all).iter().map(|p| (p.serial, p.granule)).collect()
    }

    /// W2, RED before the fix: only the last BURST_CREDIT_FRAMES of audio behind the newest
    /// queued page survive, cut by page inside a chunk.
    #[test]
    fn relay_start_backlog_keeps_only_the_last_credit_of_audio() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(64);
        queue(&tx, audio_chunks(S, 1..=30, 4));
        let snapshot = vec![Bytes::from(ogg_page(0, S, 30))];
        let overflow = AtomicBool::new(false);
        let (kept, discarded) = relay_start_backlog(&mut rx, &overflow, true, &snapshot, None);
        let pages = kept_pages(&kept);
        let granules: Vec<i64> = pages.iter().map(|p| p.1).collect();
        let want: Vec<i64> = (19..=30).map(|k| 8820 * k).collect();
        assert_eq!(granules, want, "exactly k = 19..30 survive");
        assert_eq!(granules[0], 167_580);
        assert_eq!(*granules.last().unwrap(), 264_600);
        assert!(granules.iter().all(|g| *g >= 264_600 - BURST_CREDIT_FRAMES as i64));
        assert_eq!(discarded, 4, "the four chunks before the window contribute nothing");
    }

    /// W2, RED before the fix: the cut is by position. The window starts at the first page
    /// of the serial with granule > 0 inside it; a granule -1 continuation page before that
    /// goes, one inside stays.
    #[test]
    fn relay_start_backlog_cap_starts_at_the_first_page_inside_the_window() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(64);
        let mut pages: Vec<Vec<u8>> = Vec::new();
        pages.extend(audio_chunks(S, 1..=3, 1));
        pages.push(ogg_page(-1, S, 30));
        pages.extend(audio_chunks(S, 4..=15, 1));
        pages.push(ogg_page(-1, S, 30));
        pages.extend(audio_chunks(S, 16..=20, 1));
        assert_eq!(pages.len(), 22);
        queue(&tx, pages);
        let snapshot = vec![Bytes::from(ogg_page(0, S, 30))];
        let overflow = AtomicBool::new(false);
        let (kept, discarded) = relay_start_backlog(&mut rx, &overflow, true, &snapshot, None);
        let got = kept_pages(&kept);
        assert_eq!(got.len(), 13, "k = 9..15, the second -1 page, k = 16..20");
        assert_eq!(got[0].1, 79_380, "first kept granule (k = 9)");
        let neg: Vec<usize> = got.iter().enumerate().filter(|(_, p)| p.1 == -1).map(|(i, _)| i).collect();
        assert_eq!(neg.len(), 1, "exactly one granule -1 page");
        assert_eq!(got[neg[0] - 1].1, 132_300);
        assert_eq!(got[neg[0] + 1].1, 141_120);
        assert_eq!(discarded, 9);
    }

    /// Guard (mutation d): a backlog younger than the cap is kept whole.
    #[test]
    fn relay_start_backlog_keeps_a_young_backlog_whole() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(64);
        queue(&tx, audio_chunks(S, 1..=10, 1));
        let snapshot = vec![Bytes::from(ogg_page(0, S, 30))];
        let overflow = AtomicBool::new(false);
        let (kept, discarded) = relay_start_backlog(&mut rx, &overflow, true, &snapshot, None);
        assert_eq!(kept_pages(&kept).len(), 10, "span 79380 < cap, nothing dropped");
        assert_eq!(discarded, 0);
    }

    /// Guard (mutation e): the window is anchored on the snapshot serial only. A foreign
    /// serial deep into its length (the previous track) must not discard the new track.
    #[test]
    fn relay_start_backlog_window_ignores_foreign_serials() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(64);
        queue(&tx, vec![ogg_page(8_000_000, S - 1, 30), ogg_page(8_008_820, S - 1, 30)]);
        queue(&tx, audio_chunks(S, 1..=10, 1));
        let snapshot = vec![Bytes::from(ogg_page(0, S, 30))];
        let overflow = AtomicBool::new(false);
        let (kept, discarded) = relay_start_backlog(&mut rx, &overflow, true, &snapshot, None);
        let got = kept_pages(&kept);
        assert_eq!(got.len(), 10, "all audio of the new serial survives");
        assert!(got.iter().all(|p| p.0 == S));
        assert_eq!(discarded, 2, "the two foreign-serial chunks");
    }

    // ---- Phase 95 D-04 (GH #236): serial evidence of the relay opening ----

    fn cat(pages: Vec<Vec<u8>>) -> Vec<u8> {
        pages.into_iter().flatten().collect()
    }

    fn left_events(evs: &[RelayDiagEvent]) -> Vec<&RelayDiagEvent> {
        evs.iter()
            .filter(|e| matches!(e, RelayDiagEvent::LeftStartSerial { .. }))
            .collect()
    }

    fn first_events(evs: &[RelayDiagEvent]) -> Vec<&RelayDiagEvent> {
        evs.iter()
            .filter(|e| matches!(e, RelayDiagEvent::FirstAudio { .. }))
            .collect()
    }

    /// The first page of `chunk` that carries audio (granule != 0): (serial, granule).
    /// IN-01: test-only; the production path walks the pages in `RelayDiag::observe`.
    fn first_audio_page_in(chunk: &[u8]) -> Option<(u32, i64)> {
        ogg_pages(chunk)
            .into_iter()
            .find(|p| p.granule != 0)
            .map(|p| (p.serial, p.granule))
    }

    #[test]
    fn relay_diag_first_audio_page_in_skips_headers() {
        let c = cat(vec![ogg_page(0, S, 30), ogg_page(4410, S, 30)]);
        assert_eq!(first_audio_page_in(&c), Some((S, 4410)));
        let headers_only = cat(vec![ogg_page(0, S, 30), ogg_page(0, S, 12)]);
        assert_eq!(first_audio_page_in(&headers_only), None);
    }

    #[test]
    fn relay_diag_first_audio_logged_once() {
        let mut d = RelayDiag::new(7, S, 100, 120);
        let evs = d.observe(&ogg_page(4410, S, 30), DiagSource::Kept, 130);
        assert_eq!(
            evs,
            vec![RelayDiagEvent::FirstAudio {
                relay_gen: 7,
                serial: S,
                granule: 4410,
                source: DiagSource::Kept,
                s0: S,
                get_mono_ms: 100,
                start_mono_ms: 120,
                mono_ms: 130,
            }]
        );
        let again = d.observe(&ogg_page(8820, S, 30), DiagSource::Live, 140);
        assert!(first_events(&again).is_empty(), "second audio page logs nothing new: {again:?}");
    }

    /// The #236 window: how many pages of the start serial the client was served before
    /// the stream moved on.
    #[test]
    fn relay_diag_counts_old_serial_pages_until_change() {
        let mut d = RelayDiag::new(1, S, 0, 0);
        let mut all = Vec::new();
        all.extend(d.observe(&ogg_page(4410, S, 30), DiagSource::Live, 10));
        all.extend(d.observe(&ogg_page(8820, S, 30), DiagSource::Live, 20));
        all.extend(d.observe(&cat(vec![ogg_page(0, S + 1, 30), ogg_page(4410, S + 1, 30)]), DiagSource::Live, 30));
        let left = left_events(&all);
        assert_eq!(left.len(), 1, "exactly one change event: {all:?}");
        assert_eq!(
            *left[0],
            RelayDiagEvent::LeftStartSerial {
                relay_gen: 1,
                from: S,
                to: S + 1,
                s0_audio_pages: 2,
                s0_granule_span: 4410,
                mono_ms: 30,
            }
        );
    }

    #[test]
    fn relay_diag_mixed_chunk_old_tail_and_new_bos() {
        let mut d = RelayDiag::new(1, S, 0, 0);
        let evs = d.observe(&cat(vec![ogg_page(4410, S, 30), ogg_page(0, S + 1, 30)]), DiagSource::Live, 5);
        let left = left_events(&evs);
        assert_eq!(left.len(), 1, "{evs:?}");
        assert!(matches!(
            left[0],
            RelayDiagEvent::LeftStartSerial { from, to, s0_audio_pages: 1, .. } if *from == S && *to == S + 1
        ), "{evs:?}");
        assert_eq!(first_events(&evs).len(), 1, "the old audio page is the first one served: {evs:?}");
    }

    #[test]
    fn relay_diag_same_serial_only_no_change_event() {
        let mut d = RelayDiag::new(1, S, 0, 0);
        let mut all = Vec::new();
        all.extend(d.observe(&ogg_page(4410, S, 30), DiagSource::Kept, 1));
        all.extend(d.observe(&ogg_page(8820, S, 30), DiagSource::Live, 2));
        all.extend(d.observe(&ogg_page(13230, S, 30), DiagSource::Live, 3));
        assert_eq!(first_events(&all).len(), 1, "{all:?}");
        assert!(left_events(&all).is_empty(), "{all:?}");
    }

    #[test]
    fn relay_diag_clean_skip_zero_old_pages() {
        let mut d = RelayDiag::new(1, S, 0, 0);
        let mut all = Vec::new();
        all.extend(d.observe(&cat(vec![ogg_page(0, S + 1, 30), ogg_page(4410, S + 1, 30)]), DiagSource::Live, 9));
        let first = first_events(&all);
        assert_eq!(first.len(), 1, "{all:?}");
        assert!(matches!(
            first[0],
            RelayDiagEvent::FirstAudio { serial, granule: 4410, source: DiagSource::Live, s0, .. } if *serial == S + 1 && *s0 == S
        ), "{all:?}");
        let left = left_events(&all);
        assert_eq!(left.len(), 1, "{all:?}");
        assert!(matches!(
            left[0],
            RelayDiagEvent::LeftStartSerial { from, to, s0_audio_pages: 0, s0_granule_span: 0, .. } if *from == S && *to == S + 1
        ), "{all:?}");
    }

    #[test]
    fn relay_diag_disarms_after_change() {
        let mut d = RelayDiag::new(1, S, 0, 0);
        let mut all = Vec::new();
        all.extend(d.observe(&ogg_page(4410, S, 30), DiagSource::Live, 1));
        all.extend(d.observe(&cat(vec![ogg_page(0, S + 1, 30), ogg_page(4410, S + 1, 30)]), DiagSource::Live, 2));
        assert_eq!(all.len(), 2, "first audio + change: {all:?}");
        let later = d.observe(&cat(vec![ogg_page(8820, S + 1, 30), ogg_page(0, S + 2, 30), ogg_page(100, S, 30)]), DiagSource::Live, 3);
        assert!(later.is_empty(), "no further events: {later:?}");
    }

    /// s0 == 0 (PCM, or OGG without a header snapshot): disarmed from the start.
    #[test]
    fn relay_diag_s0_zero_never_logs() {
        let mut d = RelayDiag::new(1, 0, 0, 0);
        let evs = d.observe(&cat(vec![ogg_page(4410, S, 30), ogg_page(0, S + 1, 30)]), DiagSource::Live, 1);
        assert!(evs.is_empty(), "{evs:?}");
    }

    #[test]
    fn relay_diag_truncated_page_no_panic() {
        let mut d = RelayDiag::new(1, S, 0, 0);
        let mut c = cat(vec![ogg_page(4410, S, 30), ogg_page(8820, S, 30)]);
        c.truncate(c.len() - 7); // the trailing page is cut in its body
        let evs = d.observe(&c, DiagSource::Live, 1);
        assert_eq!(first_events(&evs).len(), 1, "{evs:?}");
        // only the complete page counted: a later change reports one old page
        let evs2 = d.observe(&ogg_page(0, S + 1, 30), DiagSource::Live, 2);
        assert!(matches!(
            left_events(&evs2)[0],
            RelayDiagEvent::LeftStartSerial { s0_audio_pages: 1, .. }
        ), "{evs2:?}");
        // header-length garbage never panics either
        let mut d2 = RelayDiag::new(1, S, 0, 0);
        assert!(d2.observe(&[b'O', b'g', b'g', b'S', 0, 0], DiagSource::Live, 1).is_empty());
        assert_eq!(first_audio_page_in(&[b'O', b'g', b'g', b'S']), None);
    }

    #[test]
    fn relay_diag_line_format_is_pinned() {
        let first = RelayDiagEvent::FirstAudio {
            relay_gen: 3,
            serial: 1234,
            granule: 4410,
            source: DiagSource::Kept,
            s0: 1233,
            get_mono_ms: 100,
            start_mono_ms: 112,
            mono_ms: 115,
        };
        assert_eq!(
            first.line(),
            "[spoton/unified] /stream: first audio page after relay start relay_gen=3 serial=1234 granule=4410 source=kept s0=1233 get_mono_ms=100 start_mono_ms=112 mono_ms=115"
        );
        let live = RelayDiagEvent::FirstAudio {
            relay_gen: 4,
            serial: 9,
            granule: 88200,
            source: DiagSource::Live,
            s0: 9,
            get_mono_ms: 1,
            start_mono_ms: 2,
            mono_ms: 3,
        };
        assert!(live.line().contains(" source=live "), "{}", live.line());
        let left = RelayDiagEvent::LeftStartSerial {
            relay_gen: 3,
            from: 1233,
            to: 1234,
            s0_audio_pages: 5,
            s0_granule_span: 17640,
            mono_ms: 240,
        };
        assert_eq!(
            left.line(),
            "[spoton/unified] /stream: relay left start serial relay_gen=3 from=1233 to=1234 s0_audio_pages=5 s0_granule_span=17640 mono_ms=240"
        );
        assert_eq!(
            skip_received_line("next", 98, 1233, true, 204).as_deref(),
            Some("[spoton/unified] /control/next: skip received mono_ms=98 sink_serial=1233 dispatched=1 status=204")
        );
        assert_eq!(
            skip_received_line("prev", 99, 0, false, 409).as_deref(),
            Some("[spoton/unified] /control/prev: skip received mono_ms=99 sink_serial=0 dispatched=0 status=409")
        );
    }

    #[test]
    fn relay_diag_skip_line_only_for_next_and_prev() {
        assert!(skip_received_line("next", 1, 2, true, 204).is_some());
        assert!(skip_received_line("prev", 1, 2, true, 204).is_some());
        for cmd in ["seek", "play", "pause", "volume", "transfer", ""] {
            assert!(skip_received_line(cmd, 1, 2, true, 204).is_none(), "cmd {cmd}");
        }
    }

    #[test]
    fn relay_diag_mono_ms_non_decreasing() {
        let a = diag_mono_ms();
        std::thread::sleep(std::time::Duration::from_millis(5));
        let b = diag_mono_ms();
        assert!(b >= a, "{b} < {a}");
        assert!(b > a, "the clock must advance over a 5 ms sleep ({a} -> {b})");
    }
}

// -------------------------------------------------------------------------
// AP-drop recovery decision tests (GH #207, D-07/D-08/D-09)
// -------------------------------------------------------------------------

#[cfg(test)]
mod recovery_tests {
    use super::*;

    fn intent(was_active: bool, was_playing: bool) -> RecoveryIntent {
        RecoveryIntent {
            was_active,
            was_playing,
            track_id: Some("4uLU6hMCjMI75M1A2tKUQC".to_owned()),
            session_id: "old-session".to_owned(),
            at: Instant::now(),
        }
    }

    fn conn() -> (String, String) {
        ("old-conn".to_owned(), "old-user".to_owned())
    }

    fn disconnected(id: &str) -> PlayerEvent {
        PlayerEvent::SessionDisconnected {
            connection_id: id.to_owned(),
            user_name: "user".to_owned(),
        }
    }

    fn connection_id_of(e: &PlayerEvent) -> Option<String> {
        match e {
            PlayerEvent::SessionDisconnected { connection_id, .. } => Some(connection_id.clone()),
            _ => None,
        }
    }

    // --- event_kind (101-08 RR4-WR-A2-1) --------------------------------

    /// The gate tests below pass `EventKind` literals; this cell feeds real player events
    /// through the mapper the dispatcher loops call, so a lost arm (TrackChanged falling into
    /// `Other` would end `suppress_takeover_announce`, every arm lost all three recovery gates)
    /// fails here.
    #[test]
    fn event_kind_maps_real_events_to_the_five_kinds_and_other() {
        use crate::connect::test_events::track_changed_event;
        let id = || librespot_core::SpotifyUri::from_uri("spotify:track:4uLU6hMCjMI75M1A2tKUQC").expect("valid track uri");
        let cases = [
            (disconnected("c"), EventKind::SessionDisconnected),
            (PlayerEvent::Paused { play_request_id: 1, track_id: id(), position_ms: 5_000 }, EventKind::Paused),
            (PlayerEvent::Stopped { play_request_id: 1, track_id: id() }, EventKind::Stopped),
            (PlayerEvent::Playing { play_request_id: 1, track_id: id(), position_ms: 5_000 }, EventKind::Playing),
            (track_changed_event("4uLU6hMCjMI75M1A2tKUQC"), EventKind::TrackChanged),
            (PlayerEvent::VolumeChanged { volume: 32768 }, EventKind::Other),
            (PlayerEvent::SessionConnected { connection_id: "c".into(), user_name: "u".into() }, EventKind::Other),
        ];
        for (event, want) in &cases {
            assert_eq!(event_kind(event), *want, "{event:?}");
        }
    }

    // --- paused_start_expiry_allowed (GH #230) --------------------------

    /// PSG-1: while the helper recovers, the expiry is dropped.
    #[test]
    fn paused_start_expiry_allowed_not_while_recovering() {
        assert!(!paused_start_expiry_allowed(true, false, false, None, Instant::now()));
    }

    /// PSG-2: an invalid session (the loss is not yet recovered) drops it.
    #[test]
    fn paused_start_expiry_allowed_not_on_invalid_session() {
        assert!(!paused_start_expiry_allowed(false, true, false, None, Instant::now()));
    }

    /// PSG-3: Browse playback owns LMS, the expiry is dropped.
    #[test]
    fn paused_start_expiry_allowed_not_during_browse() {
        assert!(!paused_start_expiry_allowed(false, false, true, None, Instant::now()));
    }

    /// PSG-4: inside the settle window after a recovered takeover it is dropped.
    #[test]
    fn paused_start_expiry_allowed_not_inside_settle_window() {
        let now = Instant::now();
        assert!(!paused_start_expiry_allowed(false, false, false, Some(now + Duration::from_secs(5)), now));
    }

    /// PSG-5: none of the gates holds (an elapsed settle window is no gate).
    #[test]
    fn paused_start_expiry_allowed_when_nothing_stands_against_it() {
        let now = Instant::now();
        assert!(paused_start_expiry_allowed(false, false, false, None, now));
        assert!(paused_start_expiry_allowed(false, false, false, Some(now - Duration::from_secs(1)), now));
    }

    // --- suppress_for_recovery ------------------------------------------

    /// D-08: while a recovery runs, the session end is not forwarded.
    #[test]
    fn suppress_for_recovery_hides_disconnect_while_recovering() {
        assert!(suppress_for_recovery(EventKind::SessionDisconnected, true, false));
    }

    /// The Spirc task noticed the loss before the poll did: the session is
    /// invalid at event time, which covers it without a recovering flag.
    #[test]
    fn suppress_for_recovery_hides_disconnect_on_invalid_session() {
        assert!(suppress_for_recovery(EventKind::SessionDisconnected, false, true));
    }

    /// A valid session and no recovery: the honest end, forwarded as
    /// `stop inactive` (deselected in the app).
    #[test]
    fn suppress_for_recovery_forwards_disconnect_on_valid_session() {
        assert!(!suppress_for_recovery(EventKind::SessionDisconnected, false, false));
    }

    /// The pause the wake-up command causes (and the Stopped of the old
    /// Spirc) never reach LMS as `stop` while recovering.
    #[test]
    fn suppress_for_recovery_hides_paused_and_stopped_while_recovering() {
        for invalid in [false, true] {
            assert!(suppress_for_recovery(EventKind::Paused, true, invalid));
            assert!(suppress_for_recovery(EventKind::Stopped, true, invalid));
        }
    }

    /// TrackChanged and Playing are the takeover's own progress and must pass.
    #[test]
    fn suppress_for_recovery_forwards_track_and_playing() {
        for invalid in [false, true] {
            assert!(!suppress_for_recovery(EventKind::TrackChanged, true, invalid));
            assert!(!suppress_for_recovery(EventKind::Playing, true, invalid));
        }
    }

    /// Outside a recovery a plain pause is the user's pause.
    #[test]
    fn suppress_for_recovery_forwards_paused_when_not_recovering() {
        assert!(!suppress_for_recovery(EventKind::Paused, false, false));
        assert!(!suppress_for_recovery(EventKind::Stopped, false, false));
    }

    // --- recovery_plan ---------------------------------------------------

    /// D-09: a device that was not active never gets a transfer or a play,
    /// whatever else holds (it could adopt a foreign playing state).
    #[test]
    fn recovery_plan_inactive_at_loss_is_always_quiet() {
        for playing in [false, true] {
            for active_after in [false, true] {
                for age in [0u64, 5, 29, 30, 45] {
                    assert_eq!(
                        recovery_plan(&intent(false, playing), active_after, Duration::from_secs(age)),
                        RecoveryStep::Quiet,
                        "was_active=false playing={playing} active_after={active_after} age={age}"
                    );
                }
            }
        }
    }

    /// Takeover already happened and it was playing: play, at any age.
    #[test]
    fn recovery_plan_active_after_rebuild_and_playing_plays_at_any_age() {
        assert_eq!(
            recovery_plan(&intent(true, true), true, Duration::from_secs(2)),
            RecoveryStep::Play
        );
        assert_eq!(
            recovery_plan(&intent(true, true), true, Duration::from_secs(45)),
            RecoveryStep::Play,
            "a takeover that succeeded is never a give-up because of elapsed time"
        );
    }

    /// Takeover happened, it was paused: quiet, never GiveUp (age 45 s).
    #[test]
    fn recovery_plan_active_after_rebuild_and_paused_is_quiet_at_any_age() {
        assert_eq!(
            recovery_plan(&intent(true, false), true, Duration::from_secs(2)),
            RecoveryStep::Quiet
        );
        assert_eq!(
            recovery_plan(&intent(true, false), true, Duration::from_secs(45)),
            RecoveryStep::Quiet
        );
    }

    /// Not active after the rebuild and the age limit reached: give up.
    #[test]
    fn recovery_plan_not_active_at_age_limit_gives_up() {
        assert_eq!(
            recovery_plan(&intent(true, true), false, Duration::from_secs(30)),
            RecoveryStep::GiveUp
        );
        assert_eq!(
            recovery_plan(&intent(true, false), false, Duration::from_secs(60)),
            RecoveryStep::GiveUp
        );
    }

    /// Not active, young enough: one transfer, then play only if it was playing.
    #[test]
    fn recovery_plan_not_active_young_transfers() {
        assert_eq!(
            recovery_plan(&intent(true, true), false, Duration::from_secs(29)),
            RecoveryStep::TransferThenPlay
        );
        assert_eq!(
            recovery_plan(&intent(true, false), false, Duration::from_secs(4)),
            RecoveryStep::TransferOnly
        );
    }

    /// D-09: a session that was paused at the loss never yields Play or
    /// TransferThenPlay, in any cell.
    #[test]
    fn recovery_plan_paused_at_loss_never_plays() {
        for was_active in [false, true] {
            for active_after in [false, true] {
                for age in [0u64, 3, 29, 30, 45] {
                    let step = recovery_plan(&intent(was_active, false), active_after, Duration::from_secs(age));
                    assert!(
                        step != RecoveryStep::Play && step != RecoveryStep::TransferThenPlay,
                        "paused at loss must not play: was_active={was_active} active_after={active_after} age={age} -> {step:?}"
                    );
                }
            }
        }
    }

    // --- held_event_after_recovery ----------------------------------------

    /// Recovered: the session continues, the held end is dropped.
    #[test]
    fn held_event_after_recovery_drops_held_disconnect_when_recovered() {
        assert!(held_event_after_recovery(RecoveryOutcome::Recovered, Some(disconnected("held")), &conn()).is_none());
        assert!(held_event_after_recovery(RecoveryOutcome::Recovered, None, &conn()).is_none());
    }

    /// Failed / GaveUp with the end held: that very event is replayed.
    #[test]
    fn held_event_after_recovery_replays_held_disconnect_on_failure() {
        for outcome in [RecoveryOutcome::Failed, RecoveryOutcome::GaveUp] {
            let got = held_event_after_recovery(outcome, Some(disconnected("held")), &conn());
            assert_eq!(got.as_ref().and_then(connection_id_of).as_deref(), Some("held"), "{outcome:?}");
        }
    }

    /// Failed / GaveUp with nothing held: a SessionDisconnected built from the
    /// old session's connection id, so the ordinary arm still ends the session.
    #[test]
    fn held_event_after_recovery_builds_disconnect_when_nothing_held() {
        for outcome in [RecoveryOutcome::Failed, RecoveryOutcome::GaveUp] {
            let got = held_event_after_recovery(outcome, None, &conn());
            assert_eq!(got.as_ref().and_then(connection_id_of).as_deref(), Some("old-conn"), "{outcome:?}");
        }
    }

    /// A held event that is not a SessionDisconnected is never replayed; the
    /// replayed disconnect's `stop inactive` pauses LMS anyway.
    #[test]
    fn held_event_after_recovery_never_replays_a_held_pause() {
        let stopped = || PlayerEvent::Stopped {
            play_request_id: 1,
            track_id: librespot_core::spotify_uri::SpotifyUri::from_uri("spotify:track:4uLU6hMCjMI75M1A2tKUQC")
                .expect("valid track uri"),
        };
        let held = stopped();
        let got = held_event_after_recovery(RecoveryOutcome::Failed, Some(held), &conn());
        assert_eq!(got.as_ref().and_then(connection_id_of).as_deref(), Some("old-conn"));
        let held = stopped();
        assert!(held_event_after_recovery(RecoveryOutcome::Recovered, Some(held), &conn()).is_none());
    }

    // --- loss_poll_fires ---------------------------------------------------

    /// Round-3 finding: the poll must fire ONCE per loss. A running recovery
    /// (or the reconnect arm) is never restarted, its intent and `at` stay.
    #[test]
    fn loss_poll_fires_only_for_an_idle_invalid_session() {
        assert!(loss_poll_fires(false, false, true));
        assert!(!loss_poll_fires(false, true, true), "a running recovery is not restarted");
        assert!(!loss_poll_fires(true, false, true), "the reconnect arm already runs");
        assert!(!loss_poll_fires(true, true, true));
        assert!(!loss_poll_fires(false, false, false), "a valid session is no loss");
        assert!(!loss_poll_fires(false, true, false));
    }

    // --- RecoveryShared / recovery_wake_stuck ------------------------------

    /// finish(Recovered) opens the settle window and clears `recovering`; the
    /// outcome reaches the dispatcher side with its ack handle.
    #[tokio::test]
    async fn shared_finish_recovered_opens_window_and_clears_flag() {
        let rs = RecoveryShared::new(true);
        rs.recovering.store(true, Ordering::Release);
        let mut ack = rs.finish(RecoveryOutcome::Recovered);
        assert!(!rs.is_recovering());
        let until = rs.settle_until().expect("settle window opened");
        assert!(until > Instant::now() + Duration::from_secs(10), "RECOVERY_SETTLE is 15 s");
        let (outcome, tx) = rs.next_outcome().await;
        assert_eq!(outcome, RecoveryOutcome::Recovered);
        assert!(ack.try_recv().is_err(), "not acknowledged before the dispatcher acted");
        drop(AckOnDrop(Some(tx)));
        assert!(ack.await.is_ok(), "the ack fires when the dispatcher side drops its guard");
    }

    /// 88 review WR-09: `RecoveryShared` owns BOTH halves of the outcome channel
    /// and nothing closes the receiver, so the channel cannot close while the
    /// shared state exists. With nothing queued `next_outcome` waits (it never
    /// reports a closed channel), and every outcome `finish` hands over arrives.
    #[tokio::test]
    async fn outcome_channel_stays_open_for_the_life_of_the_shared_state() {
        let rs = RecoveryShared::new(true);
        assert!(
            tokio::time::timeout(Duration::from_millis(50), rs.next_outcome()).await.is_err(),
            "an empty channel is a wait, not an end"
        );
        for outcome in [RecoveryOutcome::Failed, RecoveryOutcome::GaveUp, RecoveryOutcome::Recovered] {
            rs.recovering.store(true, Ordering::Release);
            let _ack = rs.finish(outcome);
            let (got, _tx) = rs.next_outcome().await;
            assert_eq!(got, outcome);
        }
    }

    /// finish(Failed) opens no window; without LMS nothing consumes outcomes, so
    /// the ack is already fired (the shutdown wait must not run into its bound).
    #[tokio::test]
    async fn shared_finish_failed_without_lms_is_acked_at_once() {
        let rs = RecoveryShared::new(false);
        rs.recovering.store(true, Ordering::Release);
        let ack = rs.finish(RecoveryOutcome::Failed);
        assert!(rs.settle_until().is_none());
        assert!(!rs.is_recovering());
        assert!(ack.await.is_ok());
    }

    /// Only a held SessionDisconnected is kept; a held pause is dropped.
    #[test]
    fn shared_hold_keeps_only_the_disconnect() {
        let rs = RecoveryShared::new(true);
        rs.hold(&PlayerEvent::Stopped {
            play_request_id: 1,
            track_id: librespot_core::spotify_uri::SpotifyUri::from_uri("spotify:track:4uLU6hMCjMI75M1A2tKUQC")
                .expect("valid track uri"),
        });
        assert!(rs.take_held().is_none());
        rs.hold(&disconnected("held"));
        assert_eq!(rs.take_held().as_ref().and_then(connection_id_of).as_deref(), Some("held"));
        assert!(rs.take_held().is_none(), "taking consumes the hold");
    }

    /// Round-4 safety net: a Spirc that never leaves after the wake-up is
    /// forced after RECOVERY_WAKE_TIMEOUT, never earlier, never when idle.
    #[test]
    fn recovery_wake_stuck_only_after_timeout_while_waiting() {
        assert!(!recovery_wake_stuck(true, false, Duration::from_secs(9)));
        assert!(recovery_wake_stuck(true, false, RECOVERY_WAKE_TIMEOUT));
        assert!(!recovery_wake_stuck(true, true, Duration::from_secs(60)), "the rebuild already runs");
        assert!(!recovery_wake_stuck(false, false, Duration::from_secs(60)), "no recovery, nothing to force");
    }

    // --- deliberate session end / active snapshot (88 review WR-06) --------

    /// The Spirc-task-ended arm shuts a still VALID session down on purpose
    /// (Spirc ended after a Browse preemption or an internal error). That end
    /// must be marked deliberate like the other two (ZeroConf rotation,
    /// Browse-triggered reconnect): otherwise the dispatcher reads the old
    /// Spirc's SessionDisconnected as an AP drop (invalid session, not
    /// deliberate), holds it and discards it - LMS never gets `stop inactive`
    /// and keeps the claim.
    #[tokio::test]
    async fn ending_a_valid_session_is_marked_deliberate() {
        let rs = RecoveryShared::new(true);
        let session = Session::new(SessionConfig::default(), None);
        assert!(!session.is_invalid());
        assert!(end_valid_session_on_purpose(&rs, &session));
        assert!(session.is_invalid(), "the session is shut down");
        assert!(rs.deliberate.load(Ordering::Acquire), "... and the end is deliberate");
        // what the dispatcher derives from it: not part of an AP drop, so forwarded
        let ap_drop = !rs.deliberate.load(Ordering::Acquire) && session.is_invalid();
        assert!(!suppress_for_recovery(EventKind::SessionDisconnected, rs.is_recovering(), ap_drop));
    }

    /// A session that is ALREADY invalid when the Spirc task ends is the AP drop
    /// itself: nothing is shut down and nothing is marked, the recovery keeps
    /// holding the session end back.
    #[tokio::test]
    async fn an_already_lost_session_is_not_marked_deliberate() {
        let rs = RecoveryShared::new(true);
        let session = Session::new(SessionConfig::default(), None);
        session.shutdown();
        assert!(!end_valid_session_on_purpose(&rs, &session));
        assert!(!rs.deliberate.load(Ordering::Acquire));
        let ap_drop = !rs.deliberate.load(Ordering::Acquire) && session.is_invalid();
        assert!(suppress_for_recovery(EventKind::SessionDisconnected, false, ap_drop));
    }

    /// The main loop and the HTTP handler take the device off the session on
    /// purpose in four places. Each cleared only `spirc_active`; the snapshot
    /// (kept on purpose by a SUPPRESSED SessionDisconnected) stayed set when the
    /// disconnect event was suppressed or never emitted (the Browse-triggered arm
    /// aborts the Spirc task). The next loss then read `was_active`, carried the
    /// old session id over and could `transfer(None)` for a device that was not
    /// active (D-09, T-88-09).
    #[test]
    fn deliberate_inactive_clears_the_snapshot_too() {
        let rs = RecoveryShared::new(true);
        let flag = AtomicBool::new(true);
        rs.active_snapshot.store(true, Ordering::SeqCst);
        assert!(was_active_at_loss(&flag, &rs));

        // the old code: only the flag - the stale snapshot still reads "was active"
        flag.store(false, Ordering::SeqCst);
        assert!(was_active_at_loss(&flag, &rs), "the stale snapshot alone reads as active");

        // the fix: both
        flag.store(true, Ordering::SeqCst);
        rs.clear_active(&flag);
        assert!(!flag.load(Ordering::Acquire));
        assert!(!was_active_at_loss(&flag, &rs), "a device taken off on purpose was not active at a later loss");
    }

    /// A suppressed SessionDisconnected (the Spirc task noticed the loss before
    /// the poll) still keeps the snapshot: that is what it exists for.
    #[test]
    fn snapshot_alone_still_counts_as_active_at_the_loss() {
        let rs = RecoveryShared::new(true);
        let flag = AtomicBool::new(false);
        rs.active_snapshot.store(true, Ordering::SeqCst);
        assert!(was_active_at_loss(&flag, &rs));
        rs.active_snapshot.store(false, Ordering::SeqCst);
        assert!(!was_active_at_loss(&flag, &rs));
    }

    /// Wiring guard: the four deliberate sites (HTTP Browse preemption, ZeroConf
    /// rotation, Browse-triggered reconnect, Spirc-task-ended arm) clear flag AND
    /// snapshot, and the Spirc-task-ended arm ends its session through the
    /// deliberate marker.
    #[test]
    fn deliberate_sites_are_wired() {
        let src = include_str!("unified.rs");
        let production = src.split("\n#[cfg(test)]\nmod ").next().expect("production part");
        assert_eq!(production.matches("recovery_shared.clear_active(&spirc_active)").count(), 4);
        assert_eq!(production.matches("end_valid_session_on_purpose(&recovery_shared, &session_cur)").count(), 1);
        assert_eq!(production.matches("was_active_at_loss(spirc_active, rs)").count(), 1);
    }

    // --- mark_inactive_for_rebuild (88 review WR-02) ------------------------

    /// The two shortcuts into the rebuild bypass the Spirc-task-ended arm, so the
    /// activity flag of the session that was lost is still set (a Spirc stuck in
    /// `handle_disconnect` never emitted its SessionDisconnected). Left set, the
    /// re-acquire reads "took over" at its first poll and plans `Play` for a
    /// rebuilt Spirc that is not active yet; the fork drops that command. Cleared,
    /// the re-acquire waits for the takeover and, without one, takes the transfer
    /// path.
    #[tokio::test]
    async fn forced_rebuild_does_not_report_a_takeover_that_has_not_happened() {
        let i = intent(true, true);
        let age = RECOVERY_WAKE_TIMEOUT + Duration::from_secs(1);

        // what the stale flag did: Play at once, before any takeover
        let stale = AtomicBool::new(true);
        assert!(wait_active(&stale, Duration::from_millis(60)).await);
        assert_eq!(recovery_plan(&i, true, age), RecoveryStep::Play);

        // the shortcut clears it: no takeover is seen until the rebuilt Spirc reports one
        let flag = AtomicBool::new(true);
        mark_inactive_for_rebuild(&flag);
        assert!(!flag.load(Ordering::Acquire));
        let seen = wait_active(&flag, Duration::from_millis(60)).await;
        assert!(!seen, "no takeover before the rebuilt Spirc is active");
        assert_eq!(recovery_plan(&i, seen, age), RecoveryStep::TransferThenPlay);

        // a takeover that arrives during the wait is still seen
        let flag = Arc::new(AtomicBool::new(true));
        mark_inactive_for_rebuild(&flag);
        let setter = Arc::clone(&flag);
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(80)).await;
            setter.store(true, Ordering::SeqCst);
        });
        assert!(wait_active(&flag, Duration::from_secs(2)).await);
    }

    /// Wiring guard: both shortcuts into the rebuild (no Spirc to wake, the
    /// forced rebuild of a stuck Spirc) must clear the flag: the definition and
    /// the two call sites in the production part of this file.
    #[test]
    fn both_rebuild_shortcuts_clear_the_activity_flag() {
        let src = include_str!("unified.rs");
        let production = src.split("\n#[cfg(test)]\nmod ").next().expect("production part");
        assert_eq!(production.matches("mark_inactive_for_rebuild(").count(), 3);
    }

    // --- suppress_after_recovery -------------------------------------------

    /// The takeover loads paused (D-09): inside the window Paused and Stopped
    /// stay away from LMS - for the play case and the idle case alike.
    #[test]
    fn suppress_after_recovery_hides_pause_inside_window() {
        let now = Instant::now();
        let until = Some(now + Duration::from_secs(10));
        assert!(suppress_after_recovery(EventKind::Paused, until, now));
        assert!(suppress_after_recovery(EventKind::Stopped, until, now));
    }

    /// Playing is never suppressed (the caller ends the window on it).
    #[test]
    fn suppress_after_recovery_never_hides_playing() {
        let now = Instant::now();
        let until = Some(now + Duration::from_secs(10));
        assert!(!suppress_after_recovery(EventKind::Playing, until, now));
        assert!(!suppress_after_recovery(EventKind::TrackChanged, until, now));
    }

    /// A pause after the window is the user's.
    #[test]
    fn suppress_after_recovery_forwards_pause_after_window() {
        let now = Instant::now();
        let until = Some(now);
        assert!(!suppress_after_recovery(EventKind::Paused, until, now), "now >= settle_until");
        assert!(!suppress_after_recovery(EventKind::Paused, until, now + Duration::from_secs(1)));
    }

    /// No window open: nothing is suppressed.
    #[test]
    fn suppress_after_recovery_without_window_hides_nothing() {
        let now = Instant::now();
        assert!(!suppress_after_recovery(EventKind::Paused, None, now));
        assert!(!suppress_after_recovery(EventKind::Stopped, None, now));
    }

    /// A new drop inside the window is an honest end or a new recovery, never
    /// hidden by the window.
    #[test]
    fn suppress_after_recovery_never_hides_a_new_disconnect() {
        let now = Instant::now();
        let until = Some(now + Duration::from_secs(10));
        assert!(!suppress_after_recovery(EventKind::SessionDisconnected, until, now));
    }

    // --- suppress_takeover_announce (GH #207, 88-08 finding 1, V4) ---------

    /// The live shape of run 88-gh207-play-exploratory-flac-261117-0033: the
    /// takeover's `TrackChanged` (relinked id) arrives while the recovery still
    /// runs - the daemon log has it BEFORE `recovered in 810 ms`.
    #[test]
    fn takeover_announce_is_held_while_recovering() {
        let now = Instant::now();
        assert!(suppress_takeover_announce(EventKind::TrackChanged, true, None, now, true));
    }

    /// Same event landing just after `finish(Recovered)` opened the settle window.
    #[test]
    fn takeover_announce_is_held_inside_the_settle_window() {
        let now = Instant::now();
        let until = Some(now + Duration::from_secs(10));
        assert!(suppress_takeover_announce(EventKind::TrackChanged, false, until, now, true));
    }

    /// Outside a recovery and its window a `TrackChanged` is an ordinary title
    /// change (or a re-announce after a user action) and reaches LMS.
    #[test]
    fn takeover_announce_is_forwarded_outside_recovery_and_window() {
        let now = Instant::now();
        assert!(!suppress_takeover_announce(EventKind::TrackChanged, false, None, now, true));
        // an expired window is no window (now >= settle_until)
        assert!(!suppress_takeover_announce(EventKind::TrackChanged, false, Some(now), now, true));
        assert!(!suppress_takeover_announce(
            EventKind::TrackChanged,
            false,
            Some(now),
            now + Duration::from_secs(1),
            true
        ));
    }

    /// No cursor = no session the takeover could re-announce: the `TrackChanged`
    /// is a session start (None -> Some, `start` to LMS) and must reach it, also
    /// inside the window of a Quiet recovery of a device that was not active.
    #[test]
    fn takeover_announce_without_cursor_is_a_session_start_and_forwarded() {
        let now = Instant::now();
        let until = Some(now + Duration::from_secs(10));
        assert!(!suppress_takeover_announce(EventKind::TrackChanged, true, None, now, false));
        assert!(!suppress_takeover_announce(EventKind::TrackChanged, false, until, now, false));
    }

    /// Only `TrackChanged` is held. Playing carries the restored position and
    /// ends the window (caller); Paused/Stopped have their own gates; a new
    /// SessionDisconnected is never hidden.
    #[test]
    fn takeover_announce_never_holds_other_events() {
        let now = Instant::now();
        let until = Some(now + Duration::from_secs(10));
        for kind in [
            EventKind::Playing,
            EventKind::Paused,
            EventKind::Stopped,
            EventKind::SessionDisconnected,
            EventKind::Other,
        ] {
            assert!(!suppress_takeover_announce(kind, true, until, now, true), "{kind:?} while recovering");
            assert!(!suppress_takeover_announce(kind, false, until, now, true), "{kind:?} in window");
        }
    }

    /// Wiring guard: the decision function is only worth anything if BOTH
    /// dispatcher copies (the initial one and the respawn copy) call it. The
    /// production part of this file must name it exactly three times: the
    /// definition and the two call sites. (A unit test cannot reach the dispatcher
    /// closures; the live rig row gh207 play, V4, is the end-to-end check.)
    #[test]
    fn takeover_announce_gate_is_wired_into_both_dispatchers() {
        let src = include_str!("unified.rs");
        let production = src.split("\n#[cfg(test)]\nmod ").next().expect("production part");
        let calls = production.matches("suppress_takeover_announce(").count();
        assert_eq!(calls, 3, "definition + initial dispatcher + respawn dispatcher");
    }
}

// -------------------------------------------------------------------------
// Damping, 503 while recovering, ack before abort (GH #207, D-07/D-08)
// -------------------------------------------------------------------------

#[cfg(test)]
mod recovery_damping_tests {
    use super::*;

    /// D-08 "Play from LMS works again (no 409)": a recovering helper answers
    /// 503 for every transport/volume/seek command, never 409, whatever the
    /// activity flag says (the old Spirc is being woken, the new one is not up).
    #[test]
    fn control_status_is_503_while_recovering() {
        for cmd in ["pause", "play", "next", "prev", "volume", "seek"] {
            for active in [false, true] {
                for present in [false, true] {
                    let st = control_status(true, active, present, cmd);
                    assert_eq!(st, StatusCode::SERVICE_UNAVAILABLE, "{cmd} active={active} present={present}");
                    assert_ne!(st, StatusCode::CONFLICT);
                }
            }
        }
        // An unknown command stays a 404 even while recovering.
        assert_eq!(control_status(true, true, false, "bogus"), StatusCode::NOT_FOUND);
    }

    /// The transfer-back is refused with 503 (Retry-After 2 added by the
    /// caller) while recovering, whatever the handle and the rate limit say.
    #[test]
    fn transfer_is_503_while_recovering() {
        assert_eq!(transfer_status(true, true, None), StatusCode::SERVICE_UNAVAILABLE);
        assert_eq!(
            transfer_status(true, true, Some(Duration::from_secs(60))),
            StatusCode::SERVICE_UNAVAILABLE
        );
        assert_eq!(transfer_status(true, false, None), StatusCode::SERVICE_UNAVAILABLE);
        // Outside a recovery the old mapping is unchanged.
        assert_eq!(transfer_status(false, true, None), StatusCode::NO_CONTENT);
    }

    /// Fable item 6: a failed Spirc::new on the recovery path is retried after
    /// 1, 2, 4 s, then the schedule ends (the Perl backoff takes over).
    #[test]
    fn recovery_retry_delay_is_1_2_4_then_ends() {
        assert_eq!(recovery_retry_delay(0), Some(Duration::from_secs(1)));
        assert_eq!(recovery_retry_delay(1), Some(Duration::from_secs(2)));
        assert_eq!(recovery_retry_delay(2), Some(Duration::from_secs(4)));
        assert_eq!(recovery_retry_delay(3), None);
        assert_eq!(recovery_retry_delay(100), None);
    }

    // --- bounded_rebuild (88 review WR-03) ---------------------------------

    /// A rebuild that never returns (an AP that completes the handshake and then
    /// goes quiet: `connection::authenticate` has no timeout) ends as an ordinary
    /// failed attempt after the limit. The outer 2 s timeout turns an unbounded
    /// wait into a failure, not a hang.
    #[tokio::test]
    async fn bounded_rebuild_turns_a_hang_into_a_failed_attempt() {
        let t0 = Instant::now();
        let hang = std::future::pending::<Result<u8, librespot_core::Error>>();
        let r = tokio::time::timeout(
            Duration::from_secs(2),
            bounded_rebuild(hang, Some(Duration::from_millis(200))),
        )
        .await
        .expect("the rebuild attempt must be bounded");
        let waited = t0.elapsed();
        let err = r.expect_err("an elapsed limit is a failed attempt");
        assert!(err.to_string().contains("timed out"), "reason names the timeout: {err}");
        assert!(
            waited >= Duration::from_millis(150) && waited < Duration::from_secs(1),
            "failed after {waited:?}, expected about 200 ms"
        );
    }

    /// Inside the limit the attempt's own result passes through unchanged.
    #[tokio::test]
    async fn bounded_rebuild_passes_the_attempts_own_result_through() {
        let ok = async { Ok::<u8, librespot_core::Error>(7) };
        assert_eq!(bounded_rebuild(ok, Some(Duration::from_secs(5))).await.expect("ok"), 7);
        let failed = async { Err::<u8, _>(librespot_core::Error::unavailable("ap refused")) };
        let err = bounded_rebuild(failed, Some(Duration::from_secs(5))).await.expect_err("err");
        assert!(err.to_string().contains("ap refused"), "the attempt's own error: {err}");
    }

    /// No limit (the ZeroConf / Browse-triggered reconnect, where `recovering`
    /// is not set and the Perl health restart stays armed): today's unbounded
    /// await, unchanged.
    #[tokio::test]
    async fn bounded_rebuild_without_a_limit_is_todays_await() {
        let slow = async {
            tokio::time::sleep(Duration::from_millis(120)).await;
            Ok::<u8, librespot_core::Error>(3)
        };
        assert_eq!(bounded_rebuild(slow, None).await.expect("ok"), 3);
    }

    /// The limit must not cut the fork's own access-point rotation short
    /// (Session::connect: 6 access points, 5 s connect timeout each): a new
    /// Session starts that rotation over, so a shorter limit could never get past
    /// the same dead access points. And only the recovery path is bounded.
    #[test]
    fn rebuild_limit_covers_the_ap_rotation_and_only_the_recovery_path() {
        assert!(RECOVERY_SPIRC_NEW_TIMEOUT >= Duration::from_secs(6 * 5));
        assert_eq!(rebuild_limit(true), Some(RECOVERY_SPIRC_NEW_TIMEOUT));
        assert_eq!(rebuild_limit(false), None);
    }

    /// Wiring guard: the recovery rebuild (`Spirc::new` in the reconnect arm of
    /// the Connect main loop) goes through `bounded_rebuild` with the limit of
    /// `rebuild_limit`: one call site each in the production part of this file
    /// (the generic definition reads `bounded_rebuild<T, F>(` and is not counted).
    #[test]
    fn recovery_rebuild_is_wired_through_the_bound() {
        let src = include_str!("unified.rs");
        let production = src.split("\n#[cfg(test)]\nmod ").next().expect("production part");
        assert_eq!(production.matches("match bounded_rebuild(").count(), 1);
        assert_eq!(production.matches("= rebuild_limit(recovery.is_some())").count(), 1);
    }

    /// The wait returns when the dispatcher acks (after about 100 ms), so the
    /// caller may abort the dispatcher only after the replay was delivered.
    #[tokio::test]
    async fn outcome_ack_awaited_before_abort() {
        let (tx, rx) = tokio::sync::oneshot::channel::<()>();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(100)).await;
            let _ = tx.send(());
        });
        let t0 = Instant::now();
        let r = await_outcome_ack(rx, OUTCOME_ACK_TIMEOUT).await;
        let waited = t0.elapsed();
        assert_eq!(r, AckResult::Acked);
        assert!(
            waited >= Duration::from_millis(80) && waited < Duration::from_secs(2),
            "returned after {waited:?}, expected about 100 ms"
        );
    }

    /// The wait is bounded: a sender that never acks (kept alive) times out
    /// after about the given bound; a dropped sender returns at once. The
    /// outer 2 s timeout turns an unbounded wait into a failure, not a hang.
    #[tokio::test]
    async fn outcome_ack_wait_is_bounded() {
        let (tx, rx) = tokio::sync::oneshot::channel::<()>();
        let t0 = Instant::now();
        let r = tokio::time::timeout(Duration::from_secs(2), await_outcome_ack(rx, Duration::from_millis(200)))
            .await
            .expect("the wait must be bounded");
        let waited = t0.elapsed();
        assert_eq!(r, AckResult::TimedOut);
        assert!(
            waited >= Duration::from_millis(150) && waited < Duration::from_secs(1),
            "timed out after {waited:?}, expected about 200 ms"
        );
        drop(tx);

        let (tx2, rx2) = tokio::sync::oneshot::channel::<()>();
        drop(tx2);
        let t1 = Instant::now();
        let r2 = tokio::time::timeout(Duration::from_secs(2), await_outcome_ack(rx2, Duration::from_secs(6)))
            .await
            .expect("a dropped sender must not hang");
        assert_eq!(r2, AckResult::Dropped);
        assert!(t1.elapsed() < Duration::from_millis(500), "a dropped sender returns at once");
    }
}

// ---------------------------------------------------------------------------
// 89-09 (ACC-02): what a Browse title request is answered.
//
// Moved here from the debug session 89-refused-track-plays-silent (2026-11-19, module
// dbg89_refused_track_plays_silent of a scratch copy). The cells drive the REAL
// unified_http_server, the REAL serve_track_request and the REAL fork Player. The only
// stand-in is the upstream: the session's HTTP proxy points at a local listener that
// holds every connection `stall` long and then drops it, so the Player's load fails
// (PlayerEvent::Unavailable -> StatusCode::NOT_FOUND on the status channel) after about
// `stall`. That stands for the network-bound load in front of the verdict
// (extended-metadata, storage-resolve, file head, key round trip). The verdict comes from
// a failed metadata load, not from a refused key; the handler sees the same NOT_FOUND on
// the same channel in both cases (the session has 0 refused keys, so these 404s count
// toward the reconnect).
//
// On the code before 89-09 the handler answered `200 OK` 500 ms after the request
// whenever the verdict was not in yet, and the body then ended with 0 bytes: LMS started
// that empty stream as a short track (run 89-05 of 2026-11-19 12:22, a player silent for
// 275 s).
// ---------------------------------------------------------------------------
#[cfg(test)]
mod browse_title_answer_tests {
    use super::*;
    use std::net::SocketAddr;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    /// The time a request waits for the Player's first signal before it gives up. Written
    /// out here on purpose: the cell below measures the real wait against it.
    const EXPECTED_BOUND: Duration = Duration::from_secs(10);

    /// Local stand-in for everything upstream of the helper. It runs on plain threads, not
    /// on the cell's runtime: a load that is still held when a cell ends has to be let go by
    /// the clock, not by a runtime that is already shutting down (dropping a Player waits
    /// for its load).
    fn stalled_upstream(stall: Duration) -> SocketAddr {
        let l = std::net::TcpListener::bind("127.0.0.1:0").expect("bind upstream");
        let addr = l.local_addr().expect("upstream addr");
        std::thread::spawn(move || {
            for sock in l.incoming() {
                let Ok(sock) = sock else { break };
                std::thread::spawn(move || {
                    std::thread::sleep(stall);
                    drop(sock);
                });
            }
        });
        addr
    }

    struct Helper {
        addr: SocketAddr,
        /// The handler's count of consecutive Browse failures (2 trigger a session reconnect).
        fails: Arc<AtomicU32>,
        /// The Connect takeover signal (D-09): notifying it aborts a running serve task.
        cancel: Arc<tokio::sync::Notify>,
        _shutdown: tokio::sync::oneshot::Sender<()>,
    }

    /// The helper's HTTP server exactly as the Browse-only arm of run_unified starts it
    /// (enable_connect = false), passthrough on (the rig's vm-flac player is served audio/ogg).
    async fn start_helper(upstream: SocketAddr) -> Helper {
        let config = SessionConfig {
            proxy: Some(format!("http://{upstream}").parse().expect("proxy url")),
            ..SessionConfig::default()
        };
        let session = Session::new(config, None);
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind helper");
        let addr = listener.local_addr().expect("helper addr");
        let (shutdown_tx, shutdown_rx) = tokio::sync::oneshot::channel::<()>();
        let fails = Arc::new(AtomicU32::new(0));
        let cancel = Arc::new(tokio::sync::Notify::new());
        tokio::spawn(unified_http_server(
            listener,
            Arc::new(tokio::sync::Mutex::new(session)),
            Arc::new(AtomicBool::new(false)),
            Arc::new(std::sync::Mutex::new(None)),
            Arc::new(tokio::sync::Mutex::new(ActiveMode::Idle)),
            Arc::clone(&cancel),
            false,
            None,
            None,
            shutdown_rx,
            Arc::new(AtomicBool::new(false)),
            Arc::new(AtomicU64::new(0)),
            Arc::new(tokio::sync::Notify::new()),
            Arc::new(AtomicBool::new(false)),
            Arc::clone(&fails),
            Arc::new(std::sync::Mutex::new(Instant::now())),
            Arc::new(std::sync::Mutex::new(Instant::now())),
            true,
            None,
            None,
            None,
            None,
            None,
            Bitrate::Bitrate320,
            false,
            None,
            Arc::new(TransferState::default()),
            Arc::new(RecoveryShared::new(false)),
        ));
        Helper { addr, fails, cancel, _shutdown: shutdown_tx }
    }

    struct Answer {
        status_line: String,
        headers_after: Duration,
        body_len: usize,
        /// None when the body was still open after `body_wait`.
        eof_after: Option<Duration>,
    }

    /// One GET as squeezelite sends it (run 1222, squeezelite-flac.log). Reads the header
    /// block, then the body until EOF or until `body_wait` has passed since the headers.
    async fn get(helper: SocketAddr, path: &str, body_wait: Duration) -> Answer {
        let mut s = tokio::net::TcpStream::connect(helper).await.expect("connect helper");
        let t0 = Instant::now();
        let req = format!(
            "GET {path} HTTP/1.0\r\nAccept: */*\r\nCache-Control: no-cache\r\nConnection: close\r\nHost: {helper}\r\n\r\n"
        );
        s.write_all(req.as_bytes()).await.expect("send request");
        let mut buf = Vec::new();
        let mut chunk = [0u8; 4096];
        let mut headers_after = None;
        let mut head_len = 0usize;
        let mut eof_after = None;
        loop {
            let limit = match headers_after {
                None => Duration::from_secs(30),
                Some(_) => body_wait,
            };
            let n = match tokio::time::timeout(limit, s.read(&mut chunk)).await {
                Ok(n) => n.expect("read answer"),
                Err(_) => {
                    assert!(headers_after.is_some(), "no header block from the helper within 30 s");
                    break;
                }
            };
            if n == 0 {
                eof_after = Some(t0.elapsed());
                break;
            }
            buf.extend_from_slice(&chunk[..n]);
            if headers_after.is_none() {
                if let Some(p) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                    headers_after = Some(t0.elapsed());
                    head_len = p + 4;
                }
            }
        }
        let text = String::from_utf8_lossy(&buf).to_string();
        Answer {
            status_line: text.lines().next().unwrap_or("").to_string(),
            headers_after: headers_after.expect("no complete header block"),
            body_len: buf.len() - head_len,
            eof_after,
        }
    }

    /// One title request against a helper whose upstream lets the load fail after `stall_ms`.
    async fn cell(stall_ms: u64, body_wait: Duration) -> (Answer, Helper) {
        let upstream = stalled_upstream(Duration::from_millis(stall_ms));
        let helper = start_helper(upstream).await;
        let a = get(helper.addr, "/track/1111111111111111111111", body_wait).await;
        eprintln!(
            "BROWSE-ANSWER cell stall_ms={stall_ms} status_line={:?} headers_after_ms={} body_len={} eof_after_ms={} consecutive_fails={}",
            a.status_line,
            a.headers_after.as_millis(),
            a.body_len,
            a.eof_after.map(|d| d.as_millis().to_string()).unwrap_or_else(|| "open".into()),
            helper.fails.load(Ordering::SeqCst)
        );
        (a, helper)
    }

    fn assert_404_for_a_judged_title(a: &Answer, helper: &Helper, stall_ms: u64) {
        assert!(
            a.status_line.contains(" 404 "),
            "a title the Player judged unavailable {stall_ms} ms after the request was answered {:?} after {} ms, with a body of {} bytes",
            a.status_line, a.headers_after.as_millis(), a.body_len
        );
        assert_eq!(a.body_len, 0, "a 404 carries no body");
        assert_eq!(
            helper.fails.load(Ordering::SeqCst), 1,
            "a 404 without a refused key counts once toward the reconnect, however late the verdict came"
        );
    }

    /// Control: the load fails at once. Passes before 89-09 too: it shows that this harness
    /// CAN read a 404 for a title the Player judges unavailable.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn control_a_title_judged_unavailable_at_once_is_answered_404() {
        let (a, helper) = cell(0, Duration::from_secs(20)).await;
        assert_404_for_a_judged_title(&a, &helper, 0);
    }

    /// Control: a load time as in 47 of the 48 field requests of 2026-11-19 (230 to 556 ms
    /// on the player's clock). Passes before 89-09 too (300 ms was inside the old window).
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn control_a_title_judged_unavailable_after_300_ms_is_answered_404() {
        let (a, helper) = cell(300, Duration::from_secs(20)).await;
        assert_404_for_a_judged_title(&a, &helper, 300);
    }

    /// The edge: 700 ms was 200 ms past the old 500 ms window.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_title_judged_unavailable_after_700_ms_is_answered_404_not_an_empty_200() {
        let (a, helper) = cell(700, Duration::from_secs(20)).await;
        assert_404_for_a_judged_title(&a, &helper, 700);
    }

    /// The field case: run 1222, second request for title 0, verdict 1860 ms after the GET.
    /// The title is judged unavailable all the same, so the answer has to be the 404 the
    /// plugin's retry and skip handling is built on (ProtocolHandler handleDirectError).
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_title_judged_unavailable_after_1860_ms_is_answered_404_not_an_empty_200() {
        let (a, helper) = cell(1860, Duration::from_secs(20)).await;
        assert_404_for_a_judged_title(&a, &helper, 1860);
    }

    /// No verdict and no audio: the upstream holds the load for 12 s. The request gives up
    /// at the bound with a 404 (never a 200 without audio), leaves the reconnect counter
    /// alone, and the helper keeps answering while the abandoned load is still running. One
    /// async worker on purpose: a give-up that waited for the load on a worker would stall
    /// the /health answer until the upstream lets go.
    #[tokio::test(flavor = "multi_thread", worker_threads = 1)]
    async fn a_title_without_a_verdict_is_answered_404_at_the_bound_not_200() {
        let upstream = stalled_upstream(Duration::from_secs(12));
        let helper = start_helper(upstream).await;
        helper.fails.store(1, Ordering::SeqCst);
        let a = get(helper.addr, "/track/1111111111111111111111", Duration::from_secs(1)).await;
        eprintln!(
            "BROWSE-ANSWER cell stall_ms=12000 status_line={:?} headers_after_ms={} body_len={} eof_after_ms={} consecutive_fails={}",
            a.status_line,
            a.headers_after.as_millis(),
            a.body_len,
            a.eof_after.map(|d| d.as_millis().to_string()).unwrap_or_else(|| "open".into()),
            helper.fails.load(Ordering::SeqCst)
        );
        assert!(
            a.status_line.contains(" 404 "),
            "a title without a verdict was answered {:?} after {} ms (a 200 without audio is an empty stream LMS starts as a short track)",
            a.status_line, a.headers_after.as_millis()
        );
        assert!(
            a.headers_after >= EXPECTED_BOUND - Duration::from_millis(500)
                && a.headers_after <= EXPECTED_BOUND + Duration::from_millis(1500),
            "the request gave up after {} ms, expected about {} ms",
            a.headers_after.as_millis(), EXPECTED_BOUND.as_millis()
        );
        assert_eq!(a.body_len, 0, "the give-up answer carries no body");
        assert_eq!(
            helper.fails.load(Ordering::SeqCst), 1,
            "a give-up says nothing about the session: the reconnect counter is neither raised nor reset"
        );
        let t = Instant::now();
        let h = get(helper.addr, "/health", Duration::from_secs(1)).await;
        let health_after = t.elapsed();
        eprintln!("BROWSE-ANSWER health status_line={:?} after_ms={}", h.status_line, health_after.as_millis());
        assert!(h.status_line.contains(" 200 "), "health status line: {:?}", h.status_line);
        assert!(
            health_after < Duration::from_secs(1),
            "the helper answered /health only after {} ms: the abandoned load was waited for on an async worker",
            health_after.as_millis()
        );
    }

    /// The one 200 without audio that stays (89-09 orchestrator decision W2): the serve task
    /// aborted by the Connect takeover listener (D-09, H13) before any audio and without a
    /// verdict. The request is answered `200` with a body that is already closed, never an
    /// error status: an error would make LMS ask for the next title, and that request would
    /// preempt the Connect session that just took over (D-10). Two workers: the abort drops
    /// the Player on a worker, which waits for the held load.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_takeover_abort_during_the_wait_is_answered_200_with_a_closed_body() {
        let upstream = stalled_upstream(Duration::from_secs(4));
        let helper = start_helper(upstream).await;
        let cancel = Arc::clone(&helper.cancel);
        // The listener of the cancel signal is spawned by the handler: give it time to
        // register before notifying (notify_waiters keeps no permit).
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(700)).await;
            cancel.notify_waiters();
        });
        let a = get(helper.addr, "/track/1111111111111111111111", Duration::from_secs(20)).await;
        eprintln!(
            "BROWSE-ANSWER cell takeover_abort status_line={:?} headers_after_ms={} body_len={} eof_after_ms={} consecutive_fails={}",
            a.status_line,
            a.headers_after.as_millis(),
            a.body_len,
            a.eof_after.map(|d| d.as_millis().to_string()).unwrap_or_else(|| "open".into()),
            helper.fails.load(Ordering::SeqCst)
        );
        assert!(
            a.status_line.contains(" 200 "),
            "a takeover abort was answered {:?} after {} ms: an error status makes LMS ask for the next title and preempt the Connect session (D-10)",
            a.status_line, a.headers_after.as_millis()
        );
        assert_eq!(a.body_len, 0, "the aborted serve task sent no audio");
        assert!(a.eof_after.is_some(), "the body of a takeover abort is closed, not left open");
        assert_eq!(helper.fails.load(Ordering::SeqCst), 0, "a takeover abort says nothing about the session: not counted");
    }
}

// ---------------------------------------------------------------------------
// 89-09 (ACC-02): the first signal of a Browse title request, without a Player. The
// cells of browse_title_answer_tests above cover the verdict and the give-up through the
// real handler; a real Player cannot deliver audio without Spotify, so the audio side is
// pinned here on the function the handler waits in.
// ---------------------------------------------------------------------------
#[cfg(test)]
mod browse_first_signal_tests {
    use super::*;

    fn channels() -> (
        mpsc::Sender<Bytes>,
        mpsc::Receiver<Bytes>,
        tokio::sync::oneshot::Sender<StatusCode>,
        tokio::sync::oneshot::Receiver<StatusCode>,
    ) {
        let (pcm_tx, pcm_rx) = mpsc::channel::<Bytes>(4);
        let (status_tx, status_rx) = tokio::sync::oneshot::channel::<StatusCode>();
        (pcm_tx, pcm_rx, status_tx, status_rx)
    }

    /// Audio that comes after the old 500 ms window (here after 700 ms) is the first signal.
    #[tokio::test]
    async fn the_first_audio_chunk_is_the_first_signal_however_late_before_the_bound() {
        let (pcm_tx, mut pcm_rx, _status_tx, mut status_rx) = channels();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(700)).await;
            let _ = pcm_tx.send(Bytes::from_static(b"OggS first page")).await;
            tokio::time::sleep(Duration::from_secs(30)).await;
        });
        let t0 = Instant::now();
        let signal = browse_first_signal(&mut pcm_rx, &mut status_rx, Duration::from_secs(5)).await;
        let waited = t0.elapsed();
        assert_eq!(signal, BrowseFirstSignal::Audio(Bytes::from_static(b"OggS first page")));
        assert!(
            waited >= Duration::from_millis(650) && waited < Duration::from_secs(3),
            "returned after {waited:?}, expected about 700 ms"
        );
    }

    /// serve_track_request drops its audio sender when it ends and the verdict follows a
    /// moment later: the closed channel is not the answer, the verdict is.
    #[tokio::test]
    async fn a_verdict_that_follows_the_closed_audio_channel_is_the_first_signal() {
        let (pcm_tx, mut pcm_rx, status_tx, mut status_rx) = channels();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(100)).await;
            drop(pcm_tx);
            tokio::time::sleep(Duration::from_millis(100)).await;
            let _ = status_tx.send(StatusCode::NOT_FOUND);
        });
        let signal = browse_first_signal(&mut pcm_rx, &mut status_rx, Duration::from_secs(5)).await;
        assert_eq!(signal, BrowseFirstSignal::Verdict(StatusCode::NOT_FOUND));
    }

    /// Neither audio nor a verdict: the wait ends at the bound, not before and not much later.
    #[tokio::test]
    async fn no_audio_and_no_verdict_within_the_bound_is_no_answer() {
        let (_pcm_tx, mut pcm_rx, _status_tx, mut status_rx) = channels();
        let t0 = Instant::now();
        let signal = browse_first_signal(&mut pcm_rx, &mut status_rx, Duration::from_millis(400)).await;
        let waited = t0.elapsed();
        assert_eq!(signal, BrowseFirstSignal::NoAnswer);
        assert!(
            waited >= Duration::from_millis(380) && waited < Duration::from_secs(2),
            "returned after {waited:?}, expected about 400 ms"
        );
    }

    /// The serve task dropped (the Connect takeover listener aborted it): both senders go
    /// without audio and without a verdict.
    #[tokio::test]
    async fn a_dropped_serve_task_without_audio_is_an_abort_not_a_verdict() {
        let (pcm_tx, mut pcm_rx, status_tx, mut status_rx) = channels();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(100)).await;
            drop(pcm_tx);
            drop(status_tx);
        });
        let signal = browse_first_signal(&mut pcm_rx, &mut status_rx, Duration::from_secs(5)).await;
        assert_eq!(signal, BrowseFirstSignal::Aborted);
    }

    /// A title short enough to fit the channel whole has audio AND its end verdict ready
    /// at the same time: it still plays.
    #[tokio::test]
    async fn audio_wins_over_a_verdict_that_is_ready_at_the_same_time() {
        let (pcm_tx, mut pcm_rx, status_tx, mut status_rx) = channels();
        pcm_tx.send(Bytes::from_static(b"OggS whole title")).await.expect("channel has room");
        drop(pcm_tx);
        status_tx.send(StatusCode::OK).expect("receiver alive");
        let signal = browse_first_signal(&mut pcm_rx, &mut status_rx, Duration::from_secs(5)).await;
        assert_eq!(signal, BrowseFirstSignal::Audio(Bytes::from_static(b"OggS whole title")));
    }

    /// An end without audio is never answered 2xx; an error status stays what it is.
    #[test]
    fn an_end_without_audio_is_never_answered_2xx() {
        assert_eq!(status_for_an_end_without_audio(StatusCode::OK), StatusCode::BAD_GATEWAY);
        assert_eq!(status_for_an_end_without_audio(StatusCode::INTERNAL_SERVER_ERROR), StatusCode::INTERNAL_SERVER_ERROR);
        assert_eq!(status_for_an_end_without_audio(StatusCode::BAD_REQUEST), StatusCode::BAD_REQUEST);
    }

    /// The chunk the handler took out of the channel to decide the status is the first
    /// thing the body sends (in passthrough mode it is the Ogg header page).
    #[tokio::test]
    async fn the_answer_body_starts_with_the_chunk_that_was_the_first_signal() {
        let (pcm_tx, mut pcm_rx, _status_tx, mut status_rx) = channels();
        pcm_tx.send(Bytes::from_static(b"one,")).await.expect("room");
        pcm_tx.send(Bytes::from_static(b"two,")).await.expect("room");
        pcm_tx.send(Bytes::from_static(b"three")).await.expect("room");
        drop(pcm_tx);
        let first = match browse_first_signal(&mut pcm_rx, &mut status_rx, Duration::from_secs(5)).await {
            BrowseFirstSignal::Audio(chunk) => chunk,
            other => panic!("expected audio, got {other:?}"),
        };
        let body = browse_audio_body(Some(first), pcm_rx);
        let all = BodyExt::collect(body).await.expect("body").to_bytes();
        assert_eq!(&all[..], b"one,two,three");
    }
}

// -------------------------------------------------------------------------
// Phase 95 D-95-03 (CONN-03): old-serial drop after a skip-driven relay start
// -------------------------------------------------------------------------

#[cfg(test)]
mod skip95_tests {
    use super::sink_test_support::*;
    use super::*;

    const S0: u32 = 0x5050;
    const S1: u32 = 0x5051;

    fn serial_of(b: &[u8]) -> u32 {
        u32::from_le_bytes(b[14..18].try_into().unwrap())
    }

    fn granule_of(b: &[u8]) -> i64 {
        i64::from_le_bytes(b[6..14].try_into().unwrap())
    }

    /// The decoder's real header shape: ONE chunk holding the BOS and the setup page.
    fn header_chunk(serial: u32) -> Vec<u8> {
        let mut c = ogg_page(0, serial, 30);
        c.extend(ogg_page(0, serial, 31));
        c
    }

    /// Every chunk the relay forwards over a fixed number of passes, concatenated. A chunk
    /// that was dropped whole reports Idle like an empty channel, so the loop does not stop
    /// at the first Idle (the production loop sleeps 1 ms and polls again).
    fn drain(
        rx: &mut mpsc::Receiver<Bytes>,
        overflow: &AtomicBool,
        cur: &mut RelayCursor,
        now: Instant,
    ) -> Vec<u8> {
        let mut out = Vec::new();
        for _ in 0..32 {
            match relay_step_at(rx, overflow, cur, now) {
                RelayStep::Chunk(b) => out.extend_from_slice(&b),
                RelayStep::Replay(pages) => {
                    for p in pages {
                        out.extend_from_slice(&p);
                    }
                }
                RelayStep::Idle => {}
            }
        }
        out
    }

    /// A passthrough cursor with the filter armed on `drop` by mark generation `gen`.
    fn armed_cursor(mark: &Arc<SkipMark>, drop: u32, gen: u64, armed_at: Instant) -> RelayCursor {
        RelayCursor {
            passthrough: true,
            last_serial: 0,
            headers: None,
            skip: SkipFilter {
                mark: Some(Arc::clone(mark)),
                drop_serial: Some(drop),
                seen_gen: gen,
                dropped: 0,
                armed_at: Some(armed_at),
                gen,
                relay_gen: 1,
                relay_started: None,
                burst: None,
                prev: None,
                pending_refund: 0,
                hold_until: None,
                held: std::collections::VecDeque::new(),
            },
        }
    }

    /// Tracer, RED before the fix: LMS Next with the POST ahead of the GET. The relay
    /// start reads the mark, keeps and replays nothing of S0, and the live S0 page that
    /// is still in the channel never reaches the player: its first page is the S1 BOS.
    #[test]
    fn skip95_tracer_post_first_window_dropped() {
        let mut r = rig(256, 0, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, header_chunk(S0));
        write_raw(&mut r.sink, ogg_page(4410, S0, 30));
        let snapshot: Vec<Bytes> = r.header_buf.lock().unwrap().clone();

        let t0 = Instant::now();
        let mark = Arc::new(SkipMark::default());
        let gen = mark.arm(S0, t0);
        let decision = relay_start_skip(mark.active(t0 + Duration::from_millis(10)), S0);
        assert_eq!(decision.drop_serial, Some(S0), "an active mark for the snapshot serial arms the drop");
        assert!(!decision.resync, "a skip-driven start spawns no GH #128 resync");

        let (kept, _) = relay_start_backlog(&mut r.rx, &r.overflow, true, &snapshot, decision.drop_serial);
        assert!(kept.is_empty(), "nothing of S0 survives the armed start, kept {}", kept.len());

        let mut cur = armed_cursor(&mark, S0, gen, t0);
        write_raw(&mut r.sink, ogg_page(8820, S0, 30)); // live page of the old serial
        write_raw(&mut r.sink, header_chunk(S1));
        write_raw(&mut r.sink, ogg_page(4410, S1, 30));

        let out = drain(&mut r.rx, &r.overflow, &mut cur, t0 + Duration::from_millis(20));
        let pages = ogg_pages(&out);
        assert!(!pages.is_empty(), "the S1 pages must reach the reader");
        assert!(pages.iter().all(|p| p.serial != S0), "no S0 page may be forwarded");
        assert_eq!(pages[0].serial, S1);
        assert_eq!(pages[0].granule, 0, "the first served page is the S1 BOS");
        assert_eq!(cur.last_serial, S1);
        assert_eq!(serial_of(&out), S1);
        assert_eq!(granule_of(&out), 0);
    }

    /// Tracer, RED before the fix: the resync is suppressed for skip starts only.
    #[test]
    fn skip95_tracer_decision_suppresses_resync_only_for_skip_starts() {
        let none = relay_start_skip(None, S0);
        assert_eq!(none.drop_serial, None);
        assert!(none.resync, "no mark: the GH #128 resync stays");
        let some = relay_start_skip(Some((1, S0)), S0);
        assert_eq!(some.drop_serial, Some(S0));
        assert!(!some.resync);
        assert_eq!(some.gen, 1);
    }

    /// Tracer, RED before the fix: only next/prev dispatched (204) arm the mark.
    #[test]
    fn skip95_tracer_arm_due_for_dispatched_next() {
        assert!(skip_arm_due("next", 204));
        assert!(skip_arm_due("prev", 204));
        assert!(!skip_arm_due("seek", 204));
    }

    // ---- Task 2: edges of direction B ----

    fn queue(tx: &mpsc::Sender<Bytes>, pages: Vec<Vec<u8>>) {
        for p in pages {
            tx.try_send(Bytes::from(p)).unwrap();
        }
    }

    fn headers_of(r: &Rig) -> RelayHeaders {
        RelayHeaders {
            buf: Arc::clone(&r.header_buf),
            serial: Arc::clone(&r.header_serial),
            complete: Arc::clone(&r.headers_complete),
        }
    }

    /// A cursor that serves `last_serial` with the mark handle but no armed drop (a relay that
    /// started without a mark, e.g. the GET came first).
    fn serving_cursor(mark: &Arc<SkipMark>, last_serial: u32) -> RelayCursor {
        RelayCursor {
            passthrough: true,
            last_serial,
            headers: None,
            skip: SkipFilter { mark: Some(Arc::clone(mark)), relay_gen: 1, ..SkipFilter::default() },
        }
    }

    /// RED before the fix: GET before POST. The relay already serves S0 when the mark appears;
    /// its loop arms the same filter and the next S0 page never reaches the reader.
    #[test]
    fn skip95_get_first_arms_from_the_loop() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        let mark = Arc::new(SkipMark::default());
        let mut cur = serving_cursor(&mark, S0);
        let t0 = Instant::now();
        let _ = mark.arm(S0, t0);
        queue(&tx, vec![ogg_page(8820, S0, 30), header_chunk(S1), ogg_page(4410, S1, 30)]);
        let out = drain(&mut rx, &overflow, &mut cur, t0 + Duration::from_millis(10));
        let pages = ogg_pages(&out);
        assert!(pages.iter().all(|p| p.serial != S0), "no S0 page after the loop arm");
        assert_eq!(pages[0].serial, S1);
        assert_eq!(pages[0].granule, 0, "the S1 BOS is the first page after the dropped S0 page");
        assert_eq!(cur.skip.drop_serial, None, "disarmed at the new serial");
        assert_eq!(cur.last_serial, S1);
    }

    /// RED before the fix: a skip that changes nothing eats at most SKIP_ARM_TTL of audio.
    #[test]
    fn skip95_ttl_disarms_in_the_loop() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        let mark = Arc::new(SkipMark::default());
        let t0 = Instant::now();
        let gen = mark.arm(S0, t0);
        let mut cur = armed_cursor(&mark, S0, gen, t0);
        queue(&tx, vec![ogg_page(4410, S0, 30), ogg_page(8820, S0, 30)]);
        let early = drain(&mut rx, &overflow, &mut cur, t0 + Duration::from_millis(100));
        // drain polled 32 passes: both pages were seen inside the TTL and dropped
        assert!(early.is_empty(), "inside the TTL the old serial is dropped");
        assert_eq!(cur.skip.drop_serial, Some(S0));
        queue(&tx, vec![ogg_page(13230, S0, 30)]);
        let late = drain(&mut rx, &overflow, &mut cur, t0 + Duration::from_millis(3001));
        let pages = ogg_pages(&late);
        assert_eq!(pages.len(), 1, "after the TTL the old serial flows again");
        assert_eq!(pages[0].serial, S0);
        assert_eq!(cur.skip.drop_serial, None, "disarmed with reason expired");
    }

    /// RED before the fix (Pitfall 5): an overflow while armed, with the sink header serial
    /// still S0, must not replay the S0 headers.
    #[test]
    fn skip95_overflow_while_armed_never_replays_s0_headers() {
        let mut r = rig(2, 0, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, header_chunk(S0)); // slot 1
        write_raw(&mut r.sink, ogg_page(4410, S0, 30)); // slot 2
        write_raw(&mut r.sink, ogg_page(8820, S0, 30)); // dropped
        assert!(r.overflow.load(Ordering::Acquire));
        let t0 = Instant::now();
        let mark = Arc::new(SkipMark::default());
        let gen = mark.arm(S0, t0);
        let mut cur = armed_cursor(&mark, S0, gen, t0);
        cur.headers = Some(headers_of(&r));
        let step = relay_step_at(&mut r.rx, &r.overflow, &mut cur, t0 + Duration::from_millis(5));
        assert!(matches!(step, RelayStep::Idle), "no Replay of S0 pages while the S0 filter is armed");
        assert_eq!(cur.last_serial, 0, "last_serial untouched");
    }

    /// RED before the fix: at an armed start, S1 pages that are already queued are kept, in
    /// order with their header chunk first; nothing of S0 is.
    #[test]
    fn skip95_armed_start_keeps_queued_s1_pages() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        queue(&tx, vec![ogg_page(4410, S0, 30), header_chunk(S1), ogg_page(4410, S1, 30)]);
        let snapshot = vec![Bytes::from(header_chunk(S0))];
        let (kept, _) = relay_start_backlog(&mut rx, &overflow, true, &snapshot, Some(S0));
        let all: Vec<u8> = kept.iter().flat_map(|b| b.to_vec()).collect();
        let pages = ogg_pages(&all);
        assert_eq!(pages.len(), 3, "the S1 header pair and the S1 audio page");
        assert!(pages.iter().all(|p| p.serial == S1));
        assert_eq!((pages[0].granule, pages[1].granule, pages[2].granule), (0, 0, 4410));
    }

    const S_OLD: u32 = 0x5049;

    /// The decoder's header shape with the real BOS flag (header type bit 0x02 on the first page).
    fn bos_header_chunk(serial: u32) -> Vec<u8> {
        let mut c = header_chunk(serial);
        c[5] |= 0x02;
        c
    }

    /// Serials and granules of the pages in `kept`, in order.
    fn kept_pages(kept: &[Bytes]) -> Vec<(u32, i64)> {
        let all: Vec<u8> = kept.iter().flat_map(|b| b.to_vec()).collect();
        ogg_pages(&all).iter().map(|p| (p.serial, p.granule)).collect()
    }

    /// WR-01, RED before the fix: [older tail][S0 pages][S1 pages]. The queue holds a page of a
    /// serial OLDER than the dropped S0 (no relay drained it). An armed start keeps only what
    /// follows the last S0 page; the older page would reach the player without a BOS.
    #[test]
    fn skip95_wr01_armed_start_drops_older_serial_before_s0() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        queue(
            &tx,
            vec![
                ogg_page(2000, S_OLD, 30),
                header_chunk(S0),
                ogg_page(4410, S0, 30),
                bos_header_chunk(S1),
                ogg_page(4410, S1, 30),
            ],
        );
        let snapshot = vec![Bytes::from(header_chunk(S0))];
        let (kept, _) = relay_start_backlog(&mut rx, &overflow, true, &snapshot, Some(S0));
        assert_eq!(
            kept_pages(&kept),
            vec![(S1, 0), (S1, 0), (S1, 4410)],
            "only the pages behind the last S0 page survive: no older-serial page, no S0 page"
        );
    }

    /// WR-01, RED before the fix: the same queue packed into ONE chunk (the cut is per page).
    #[test]
    fn skip95_wr01_armed_start_cuts_inside_one_chunk() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        let mut one = ogg_page(2000, S_OLD, 30);
        one.extend(ogg_page(4410, S0, 30));
        one.extend(bos_header_chunk(S1));
        one.extend(ogg_page(4410, S1, 30));
        queue(&tx, vec![one]);
        let snapshot = vec![Bytes::from(header_chunk(S0))];
        let (kept, _) = relay_start_backlog(&mut rx, &overflow, true, &snapshot, Some(S0));
        assert_eq!(kept_pages(&kept), vec![(S1, 0), (S1, 0), (S1, 4410)]);
    }

    /// WR-01, RED before the fix: no S0 page is queued, so an older tail is all that precedes
    /// the new title. Keep from the first BOS page on, nothing before it.
    #[test]
    fn skip95_wr01_without_s0_in_queue_keeps_from_first_bos() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        queue(
            &tx,
            vec![ogg_page(2000, S_OLD, 30), bos_header_chunk(S1), ogg_page(4410, S1, 30)],
        );
        let snapshot = vec![Bytes::from(header_chunk(S0))];
        let (kept, _) = relay_start_backlog(&mut rx, &overflow, true, &snapshot, Some(S0));
        assert_eq!(kept_pages(&kept), vec![(S1, 0), (S1, 0), (S1, 4410)]);

        // and an older tail alone serves nothing
        let (tx2, mut rx2) = mpsc::channel::<Bytes>(16);
        queue(&tx2, vec![ogg_page(2000, S_OLD, 30), ogg_page(3000, S_OLD, 30)]);
        let (kept2, discarded2) = relay_start_backlog(&mut rx2, &overflow, true, &snapshot, Some(S0));
        assert!(kept2.is_empty(), "an older tail alone is dropped, kept {:?}", kept_pages(&kept2));
        assert_eq!(discarded2, 2);
    }

    /// WR-02, RED before the fix: a filter armed at the start never served S0 headers. When its
    /// TTL runs out and the sink is still on S0 (the skip changed nothing), the connection
    /// gets the S0 header snapshot before any S0 audio page.
    #[test]
    fn skip95_wr02_expired_start_filter_replays_s0_headers_first() {
        let mut r = rig(256, 0, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, header_chunk(S0));
        while r.rx.try_recv().is_ok() {}
        let t0 = Instant::now();
        let mark = Arc::new(SkipMark::default());
        let gen = mark.arm(S0, t0);
        let mut cur = armed_cursor(&mark, S0, gen, t0);
        cur.headers = Some(headers_of(&r));
        write_raw(&mut r.sink, ogg_page(13230, S0, 30));
        let out = drain(&mut r.rx, &r.overflow, &mut cur, t0 + Duration::from_millis(3001));
        let pages = ogg_pages(&out);
        assert_eq!(pages.len(), 3, "two header pages, then the one audio page");
        assert_eq!((pages[0].serial, pages[0].granule), (S0, 0), "S0 BOS first");
        assert_eq!((pages[1].serial, pages[1].granule), (S0, 0), "S0 setup page second");
        assert_eq!((pages[2].serial, pages[2].granule), (S0, 13230));
        assert_eq!(cur.last_serial, S0);
        assert_eq!(cur.skip.drop_serial, None);
    }

    /// 101-08 RR1-IN-A2-3 (spec d): the WR-02 header replay breaks the predecessor chain. A page
    /// dropped before the TTL is no predecessor of a page dropped by the next skip.
    #[test]
    fn skip95_d13_header_replay_breaks_the_predecessor_chain() {
        const STEP: i64 = 8820;
        let mut r = rig(256, 0, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, header_chunk(S0));
        write_raw(&mut r.sink, ogg_page(STEP, S0, 30)); // the first audio page completes the headers
        while r.rx.try_recv().is_ok() {}
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        let burst = Arc::new(BurstArm::new());
        let t0 = Instant::now();
        let mark = Arc::new(SkipMark::default());
        let gen1 = mark.arm(S0, t0);
        let mut cur = armed_cursor(&mark, S0, gen1, t0);
        cur.headers = Some(headers_of(&r));
        cur.skip.burst = Some(Arc::clone(&burst));
        tx.try_send(Bytes::from(ogg_page(5 * STEP, S0, 30))).unwrap();
        assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, t0), RelayStep::Idle));
        let late = t0 + SKIP_ARM_TTL;
        assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, late), RelayStep::Replay(_)));
        let gen2 = mark.arm(S0, late);
        for k in 9..=10 {
            tx.try_send(Bytes::from(ogg_page(k * STEP, S0, 30))).unwrap();
            assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, late), RelayStep::Idle));
        }
        tx.try_send(Bytes::from(ogg_page(0, S1, 30))).unwrap();
        assert!(matches!(relay_step_at(&mut rx, &overflow, &mut cur, late), RelayStep::Chunk(_)));
        assert_eq!(burst.take_skip_refund(), Some((gen2, STEP as u64)), "page 10 only, after page 9");
    }

    /// WR-02 guard: a filter armed at the loop (this connection already served S0, so it has
    /// the headers) replays nothing at expiry.
    #[test]
    fn skip95_wr02_expired_loop_filter_replays_nothing() {
        let mut r = rig(256, 0, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, header_chunk(S0));
        while r.rx.try_recv().is_ok() {}
        let t0 = Instant::now();
        let mark = Arc::new(SkipMark::default());
        let gen = mark.arm(S0, t0);
        let mut cur = armed_cursor(&mark, S0, gen, t0);
        cur.last_serial = S0; // served S0 before the mark: armed at=loop
        cur.headers = Some(headers_of(&r));
        write_raw(&mut r.sink, ogg_page(13230, S0, 30));
        let out = drain(&mut r.rx, &r.overflow, &mut cur, t0 + Duration::from_millis(3001));
        let pages = ogg_pages(&out);
        assert_eq!(pages.len(), 1, "no header replay for a connection that served S0");
        assert_eq!(pages[0].granule, 13230);
    }

    /// IN-05, RED before the fix: a start that read an active mark but could not arm (no header
    /// snapshot, serial 0) must not mark the generation as handled: the loop arms as soon as
    /// the relay serves the mark's serial, and the next S0 page is dropped.
    #[test]
    fn skip95_in05_start_without_snapshot_leaves_the_loop_arm_open() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        let t0 = Instant::now();
        let mark = Arc::new(SkipMark::default());
        let gen = mark.arm(S0, t0);
        let start = relay_start_skip(mark.active(t0), 0);
        assert_eq!((start.drop_serial, start.gen), (None, gen));
        let mut cur = serving_cursor(&mark, S0);
        cur.skip = SkipFilter::at_start(Arc::clone(&mark), &start, 1, t0);
        queue(&tx, vec![ogg_page(8820, S0, 30), bos_header_chunk(S1)]);
        let out = drain(&mut rx, &overflow, &mut cur, t0 + Duration::from_millis(10));
        let pages = ogg_pages(&out);
        assert!(pages.iter().all(|p| p.serial != S0), "the S0 page is dropped by the loop arm");
        assert_eq!(pages[0].serial, S1);
    }

    /// Guard: a start that DID arm keeps its generation as handled (no second arm line from the loop).
    #[test]
    fn skip95_in05_armed_start_marks_the_generation_handled() {
        let t0 = Instant::now();
        let mark = Arc::new(SkipMark::default());
        let gen = mark.arm(S0, t0);
        let start = relay_start_skip(mark.active(t0), S0);
        let f = SkipFilter::at_start(Arc::clone(&mark), &start, 1, t0);
        assert_eq!((f.drop_serial, f.seen_gen, f.gen), (Some(S0), gen, gen));
    }

    /// Guard: [S0 audio][S1 BOS][S1 audio] in one chunk forwards the two S1 pages only.
    #[test]
    fn skip95_mixed_chunk_forwards_only_new_serial_pages() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        let t0 = Instant::now();
        let mark = Arc::new(SkipMark::default());
        let gen = mark.arm(S0, t0);
        let mut cur = armed_cursor(&mark, S0, gen, t0);
        let mut chunk = ogg_page(9000, S0, 30);
        chunk.extend(ogg_page(0, S1, 30));
        chunk.extend(ogg_page(4410, S1, 31));
        queue(&tx, vec![chunk]);
        match relay_step_at(&mut rx, &overflow, &mut cur, t0) {
            RelayStep::Chunk(b) => {
                let pages = ogg_pages(&b);
                assert_eq!(pages.len(), 2);
                assert_eq!((pages[0].serial, pages[0].granule), (S1, 0));
                assert_eq!((pages[1].serial, pages[1].granule), (S1, 4410));
                assert_eq!(pages[1].range.end, b.len(), "no byte past the last page");
            }
            _ => panic!("one forwarded chunk expected"),
        }
        assert_eq!(cur.last_serial, S1);
        assert_eq!(cur.skip.dropped, 1);
    }

    /// Guard: a resume (no mark) forwards the chunk byte-identical.
    #[test]
    fn skip95_no_mark_same_serial_untouched() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        let mut cur = RelayCursor {
            passthrough: true,
            last_serial: S0,
            headers: None,
            skip: SkipFilter::default(),
        };
        let mut chunk = ogg_page(4410, S0, 30);
        chunk.extend(ogg_page(8820, S0, 30));
        chunk.extend_from_slice(&[1, 2, 3]); // malformed tail passes through as today
        queue(&tx, vec![chunk.clone()]);
        match relay_step(&mut rx, &overflow, &mut cur) {
            RelayStep::Chunk(b) => assert_eq!(b.to_vec(), chunk),
            _ => panic!("chunk expected"),
        }
        assert_eq!(cur.last_serial, S0);
    }

    /// Guard: a mark whose serial is not the one served drops nothing, neither at the start
    /// nor in the loop.
    #[test]
    fn skip95_mark_for_other_serial_drops_nothing() {
        let other = 0x9999u32;
        let decision = relay_start_skip(Some((3, other)), S0);
        assert_eq!(decision.drop_serial, None);
        assert!(!decision.resync, "an active mark still suppresses the resync");
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        let t0 = Instant::now();
        let mark = Arc::new(SkipMark::default());
        let _ = mark.arm(other, t0);
        let mut cur = serving_cursor(&mark, S1);
        queue(&tx, vec![ogg_page(4410, S1, 30)]);
        let out = drain(&mut rx, &overflow, &mut cur, t0 + Duration::from_millis(5));
        assert_eq!(ogg_pages(&out).len(), 1, "the S1 page is forwarded");
        assert_eq!(cur.skip.drop_serial, None);
    }

    /// Guard: an expired mark at the start keeps the resync and drops nothing.
    #[test]
    fn skip95_expired_mark_at_start_keeps_resync() {
        let mark = SkipMark::default();
        let t0 = Instant::now();
        let _ = mark.arm(S0, t0);
        assert!(mark.active(t0 + Duration::from_millis(2999)).is_some());
        assert!(mark.active(t0 + SKIP_ARM_TTL).is_none(), "exactly the TTL is expired");
        let decision = relay_start_skip(mark.active(t0 + Duration::from_millis(3001)), S0);
        assert_eq!(decision.drop_serial, None);
        assert!(decision.resync);
    }

    /// Guard (Pitfall 4, T-95-13): only a 204 next/prev arms.
    #[test]
    fn skip95_arm_due_matrix() {
        for cmd in ["next", "prev"] {
            assert!(skip_arm_due(cmd, 204));
            assert!(!skip_arm_due(cmd, 409), "{cmd} 409");
            assert!(!skip_arm_due(cmd, 503), "{cmd} 503");
        }
        for cmd in ["seek", "play", "pause", "volume"] {
            assert!(!skip_arm_due(cmd, 204), "{cmd} 204");
        }
        // tied to the real status mapping
        let ok = control_status(false, true, true, "next").as_u16();
        let recovering = control_status(true, true, true, "next").as_u16();
        let inactive = control_status(false, false, true, "prev").as_u16();
        assert!(skip_arm_due("next", ok));
        assert!(!skip_arm_due("next", recovering));
        assert!(!skip_arm_due("prev", inactive));
    }

    /// Guard: the mark is never consumed; an M15 takeover relay sees it as well; a second arm
    /// raises the generation.
    #[test]
    fn skip95_mark_is_never_consumed() {
        let mark = Arc::new(SkipMark::default());
        let t0 = Instant::now();
        let g1 = mark.arm(S0, t0);
        let a = serving_cursor(&mark, S0);
        let b = serving_cursor(&mark, S0);
        let now = t0 + Duration::from_millis(50);
        assert_eq!(a.skip.mark.as_ref().unwrap().active(now), Some((g1, S0)));
        assert_eq!(b.skip.mark.as_ref().unwrap().active(now), Some((g1, S0)));
        assert_eq!(mark.active(now), Some((g1, S0)), "still there after both reads");
        let g2 = mark.arm(S1, now);
        assert!(g2 > g1);
        assert_eq!(mark.active(now), Some((g2, S1)));
    }

    /// Guard (Pitfall 5): dropped pages never move last_serial.
    #[test]
    fn skip95_dropped_pages_never_move_last_serial() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        let t0 = Instant::now();
        let mark = Arc::new(SkipMark::default());
        let gen = mark.arm(S0, t0);
        let mut cur = armed_cursor(&mark, S0, gen, t0);
        cur.last_serial = 7;
        queue(&tx, vec![ogg_page(4410, S0, 30), ogg_page(8820, S0, 30)]);
        let out = drain(&mut rx, &overflow, &mut cur, t0);
        assert!(out.is_empty());
        assert_eq!(cur.last_serial, 7);
        assert_eq!(cur.skip.dropped, 2);
    }

    /// Guard (T-95-14): a chunk whose page walk stops early never panics and never forwards
    /// a byte that belongs to no complete page while armed.
    #[test]
    fn skip95_truncated_page_while_armed_no_panic() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        let t0 = Instant::now();
        let mark = Arc::new(SkipMark::default());
        let gen = mark.arm(S0, t0);
        let mut cur = armed_cursor(&mark, S0, gen, t0);
        let mut chunk = ogg_page(4410, S0, 30);
        chunk.extend_from_slice(&ogg_page(0, S1, 30)[..40]); // half an S1 page
        let mut garbage = vec![0u8; 10];
        garbage[0] = b'O';
        queue(&tx, vec![chunk, garbage, vec![]]);
        let out = drain(&mut rx, &overflow, &mut cur, t0);
        assert!(out.is_empty(), "no partial page and no garbage while armed, got {} bytes", out.len());
        assert_eq!(cur.skip.drop_serial, Some(S0));
    }

    /// Guard: PCM has no serial; an armed mark never touches a PCM relay.
    #[test]
    fn skip95_pcm_cursor_untouched() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        let t0 = Instant::now();
        let mark = Arc::new(SkipMark::default());
        let gen = mark.arm(S0, t0);
        let mut cur = armed_cursor(&mark, S0, gen, t0);
        cur.passthrough = false;
        let chunk = ogg_page(4410, S0, 30); // looks like an S0 page, is just PCM bytes here
        queue(&tx, vec![chunk.clone()]);
        match relay_step_at(&mut rx, &overflow, &mut cur, t0) {
            RelayStep::Chunk(b) => assert_eq!(b.to_vec(), chunk),
            _ => panic!("PCM chunk forwarded as is"),
        }
    }

    /// Guard (D-04 kept): the diagnostic observes the served stream, so after an armed
    /// start the first audio page it reports is the new serial.
    #[test]
    fn skip95_d04_reports_the_served_serial() {
        let (tx, mut rx) = mpsc::channel::<Bytes>(16);
        let overflow = AtomicBool::new(false);
        let t0 = Instant::now();
        let mark = Arc::new(SkipMark::default());
        let gen = mark.arm(S0, t0);
        let mut cur = armed_cursor(&mark, S0, gen, t0);
        queue(&tx, vec![ogg_page(4410, S0, 30), header_chunk(S1), ogg_page(4410, S1, 30)]);
        let served = drain(&mut rx, &overflow, &mut cur, t0);
        let mut diag = RelayDiag::new(1, S0, 0, 0);
        let events = diag.observe(&served, DiagSource::Live, 5);
        let first = events
            .iter()
            .find_map(|e| match e {
                RelayDiagEvent::FirstAudio { serial, s0, .. } => Some((*serial, *s0)),
                _ => None,
            })
            .expect("a first-audio event");
        assert_eq!(first, (S1, S0), "first served audio page is the new serial, window=no");
    }

    /// The four helper lines are the contract of the extract-run category
    /// `phase-95 CONN-03 old-serial drop` (tools/uat/extract-run.pl): their texts are pinned.
    #[test]
    fn skip95_log_lines_are_pinned() {
        assert_eq!(
            skip_mark_armed_line("next", 2, 1234),
            "[spoton/unified] /control/next: skip mark armed gen=2 s0=1234 ttl_ms=3000"
        );
        assert_eq!(
            skip_mark_armed_line("prev", 2, 1234),
            "[spoton/unified] /control/prev: skip mark armed gen=2 s0=1234 ttl_ms=3000"
        );
        assert_eq!(
            skip_filter_armed_line(3, 2, 1234, "start"),
            "[spoton/unified] /stream: skip filter armed relay_gen=3 gen=2 s0=1234 at=start"
        );
        assert_eq!(
            skip_filter_armed_line(3, 2, 1234, "loop"),
            "[spoton/unified] /stream: skip filter armed relay_gen=3 gen=2 s0=1234 at=loop"
        );
        assert_eq!(
            skip_filter_disarmed_line(3, 2, "new_serial", 1, 15),
            "[spoton/unified] /stream: skip filter disarmed relay_gen=3 gen=2 reason=new_serial dropped_pages=1 after_ms=15"
        );
        assert_eq!(
            skip_filter_disarmed_line(3, 2, "expired", 1, 15),
            "[spoton/unified] /stream: skip filter disarmed relay_gen=3 gen=2 reason=expired dropped_pages=1 after_ms=15"
        );
        assert_eq!(
            relay_start_no_resync_line(3, 2),
            "[spoton/unified] /stream: relay start without position resync relay_gen=3 reason=skip gen=2"
        );
    }
}

// -------------------------------------------------------------------------
// Phase 96.4 D-11 (GH #236/#237): diagnostic line forms
// -------------------------------------------------------------------------

#[cfg(test)]
mod gh237_diag_tests {
    use super::*;

    #[test]
    fn gh237_takeover_line_form() {
        let line = relay_takeover_line(3, 4);
        assert_eq!(
            line,
            "[spoton/unified] /stream: relay_active was true - taking over relay_gen 3 -> 4 (old relay likely stale)"
        );
        assert!(!line.contains('\u{2014}') && !line.contains('\u{2013}'), "only the plain hyphen");
    }

    #[test]
    fn gh237_get_line_form() {
        let line = get_received_line(12345, 7, 12000);
        assert!(line.starts_with("[spoton/unified] /stream: GET request received"));
        // 96.4-09 IN-03: the arrival of the request (before the Spirc wait) rides on the line; the prefix is unchanged
        assert!(line.ends_with("mono_ms=12345 relay_gen=7 arrived_mono_ms=12000"), "got {line}");
    }

    #[test]
    fn in03_refused_line_form() {
        let line = get_refused_line(12000, 5000);
        assert_eq!(
            line,
            "[spoton/unified] /stream: GET refused 503 (Spirc not active) arrived_mono_ms=12000 waited_ms=5000"
        );
        // not a stream-opening line: extract-run, skip95_eval and the resume-reopen rule match `GET request received`
        assert!(!line.contains("GET request received"));
        assert!(!line.contains('\u{2014}') && !line.contains('\u{2013}'), "only the plain hyphen");
    }

    #[test]
    fn in03_arrival_is_taken_before_the_spirc_wait() {
        let src = include_str!("unified.rs");
        let handler = src
            .split("// ---- GET /stream")
            .nth(1)
            .expect("the /stream handler");
        let arrived = handler.find("let diag_arrived_mono_ms = diag_mono_ms();").expect("arrival stamp");
        let wait = handler.find("Wait up to 5s for Spirc").expect("the Spirc wait");
        assert!(arrived < wait, "the arrival is stamped before the Spirc wait");
        let refused = handler.find("get_refused_line(diag_arrived_mono_ms, ").expect("the 503 branch writes its line");
        assert!(refused > wait, "the refused line belongs to the 503 branch after the wait");
        assert!(
            handler.contains("get_received_line(diag_get_mono_ms, my_relay_gen, diag_arrived_mono_ms)"),
            "the received line carries the arrival"
        );
    }

    #[test]
    fn gh237_generation_line_form() {
        let line = track_generation_line(1, 2, 500, 65536, 0, None, None);
        assert!(line.starts_with("[spoton/unified] Connect track generation 1 -> 2"));
        assert!(
            line.ends_with("mono_ms=500 old_track_bytes=65536 dropped_bytes=0 lead=unknown credit=none"),
            "got {line}"
        );
        // u64, not u32: a count above u32::MAX is printed unchanged.
        let big = u64::from(u32::MAX) + 7;
        assert!(track_generation_line(1, 2, 500, big, 0, None, None).contains(&format!("old_track_bytes={big} ")));
    }

    #[test]
    fn gh237_start_settings_line_form() {
        // D-08 (98-09): the line ends with the version triple ` plugin=<v> helper=<v> fork=<sha7>`.
        assert_eq!(
            start_settings_line(true, 320, false, "vm-flac", "4.2.1", "4.2.1", "6861a4d"),
            "[spoton/unified] effective settings: passthrough=true bitrate=320 normalisation=off device_name=\"vm-flac\" plugin=4.2.1 helper=4.2.1 fork=6861a4d"
        );
        assert_eq!(
            start_settings_line(false, 160, true, "kitchen", "unknown", "4.3.0-beta.1", "unknown"),
            "[spoton/unified] effective settings: passthrough=false bitrate=160 normalisation=on device_name=\"kitchen\" plugin=unknown helper=4.3.0-beta.1 fork=unknown"
        );
    }

    #[test]
    fn d08_version_field_is_restricted_and_cut() {
        assert_eq!(version_field(Some("4.2.1")), "4.2.1");
        assert_eq!(version_field(Some("4.3.0-beta.1+build")), "4.3.0-beta.1+build");
        assert_eq!(version_field(None), "unknown", "an absent env gives unknown");
        assert_eq!(version_field(Some("")), "unknown");
        assert_eq!(version_field(Some("4.2 1\n x=y\"")), "4.21xy", "spaces, newlines, quotes and = are dropped");
        assert_eq!(version_field(Some("!!! ===")), "unknown", "nothing allowed left reads unknown");
        let forty = "a".repeat(40);
        assert_eq!(version_field(Some(&forty)).len(), 32, "at most 32 characters");
        assert_eq!(version_field(Some("\u{00e4}\u{00f6}1.0")), "1.0", "non-ASCII letters are dropped");
    }

    #[test]
    fn d08_start_line_cannot_be_forged_through_the_plugin_value() {
        let line = start_settings_line(true, 320, false, "d", &version_field(Some("1.0\n[spoton/unified] fake line")), "h", "f");
        assert!(!line.contains('\n'), "one line, whatever the env carried");
        assert!(line.ends_with(" plugin=1.0spotonunifiedfakeline helper=h fork=f"), "got {line}");
    }

    /// 98-11 (A1-IN-4): the player name stands right before the version triple; it cannot close
    /// its own quotes or break the line, so a name cannot forge a second triple.
    #[test]
    fn a1_in_4_device_name_cannot_forge_the_version_triple() {
        let line = start_settings_line(true, 320, false, "x\" plugin=9.9.9 fork=abcdef0\nnext", "1.0", "h", "f");
        assert!(!line.contains('\n'), "one line: {line}");
        assert_eq!(line.matches('"').count(), 2, "only the two quotes around the name: {line}");
        assert!(line.ends_with(" device_name=\"x' plugin=9.9.9 fork=abcdef0 next\" plugin=1.0 helper=h fork=f"), "got {line}");
    }

    #[test]
    fn d08_start_line_caller_reads_the_three_sources() {
        let src = include_str!("unified.rs");
        let production = src.split("\n#[cfg(test)]\nmod ").next().expect("production part");
        assert!(production.contains("std::env::var(\"SPOTON_PLUGIN_VERSION\")"), "plugin from the env Daemon.pm sets");
        assert!(production.contains("env!(\"CARGO_PKG_VERSION\")"), "helper from the crate version");
        assert!(production.contains("option_env!(\"SPOTON_FORK_REV\")"), "fork from build.rs");
    }

    // D-08 point 5 / D-20 (98-09): every helper call that invalidates a Session names its reason (the
    // fork logs it at info on `librespot_core::session::shutdown`); the five production sites and
    // nothing else, so a new site cannot go back to the reasonless `shutdown()`.
    #[test]
    fn d20_every_production_session_shutdown_names_a_reason() {
        let src = include_str!("unified.rs");
        let production = src.split("\n#[cfg(test)]\nmod ").next().expect("production part");
        // (`s.shutdown()` elsewhere is the Spirc handle, not a Session)
        for plain in ["session.shutdown()", "session_cur.shutdown()", "session_try.shutdown()"] {
            assert_eq!(production.matches(plain).count(), 0, "{plain} without a reason in production code");
        }
        assert_eq!(production.matches(".shutdown_with_reason(\"").count(), 5, "the five Session callers name their reason");
    }

    // D-10 (98-09): the 503 Spirc-wait line is INFO and says how long the wait was.
    #[test]
    fn d10_refused_line_is_info_and_carries_waited_ms() {
        let src = include_str!("unified.rs");
        let production = src.split("\n#[cfg(test)]\nmod ").next().expect("production part");
        assert!(
            production.contains("log::info!(\"{}\", get_refused_line(diag_arrived_mono_ms, u64::from(waited) * 100));"),
            "the 503 branch logs at info with the waited ms (100 ms steps)"
        );
        assert!(
            !production.contains("log::debug!(\"{}\", get_refused_line("),
            "no debug-level copy of the refused line"
        );
    }

    // D-10 (98-09): a /stream GET that waits while the session is paused says so once.
    #[test]
    fn d10_relay_waiting_paused_line_form() {
        let line = relay_waiting_paused_line();
        assert_eq!(line, "[spoton/unified] /stream: relay waiting, session paused");
        assert!(!line.contains("GET request received"), "not a stream-opening line");
        assert!(!line.contains('\u{2014}') && !line.contains('\u{2013}'), "only the plain hyphen");
    }

    #[test]
    fn d10_is_paused_reads_without_taking() {
        let mark = SkipMark::default();
        assert!(!mark.is_paused());
        mark.note_pause();
        assert!(mark.is_paused());
        assert!(mark.is_paused(), "a read clears nothing");
        assert!(mark.take_pause(), "the sink's start() still takes the flag");
        assert!(!mark.is_paused());
        mark.note_pause();
        mark.clear_pause();
        assert!(!mark.is_paused());
    }

    #[test]
    fn d10_paused_wait_line_sits_between_the_claim_and_the_header_wait() {
        let src = include_str!("unified.rs");
        let handler = src.split("// ---- GET /stream").nth(1).expect("the /stream handler");
        let handler = handler.split("\n#[cfg(test)]\nmod ").next().expect("production part of the handler");
        let claim = handler.find("let my_relay_gen = relay_gen.fetch_add(1").expect("relay claim");
        let line = handler.find("relay_waiting_paused_line()").expect("the handler writes the paused-wait line");
        let wait = handler.find("wait_for_ogg_headers(").expect("the header wait");
        assert!(claim < line && line < wait, "claim, then the line, then the wait");
        assert_eq!(handler.matches("relay_waiting_paused_line()").count(), 1, "once per GET");
        assert!(
            handler[..wait].contains("transfer_state.skip_mark.is_paused()"),
            "gated by the non-consuming read of the pause flag"
        );
    }

    // 101-05 D-10 (GH #247): no Spirc wait for a device known deselected.

    #[test]
    fn gh247_stream_spirc_wait_deselected_unarmed() {
        assert_eq!(stream_spirc_wait(true, false), 0, "deselected and no pull-back armed: answer at once");
    }

    #[test]
    fn gh247_stream_spirc_wait_deselected_armed() {
        assert_eq!(stream_spirc_wait(true, true), 50, "an armed pull-back keeps the 5 s wait");
    }

    #[test]
    fn gh247_stream_spirc_wait_selected() {
        // never deselected (startup, rebuild): the wait is unchanged
        assert_eq!(stream_spirc_wait(false, false), 50);
        assert_eq!(stream_spirc_wait(false, true), 50);
    }

    #[test]
    fn gh247_deselected_refused_line_form() {
        let line = deselected_refused_line(1234);
        assert_eq!(
            line,
            "[spoton/unified] /stream: device deselected - refused without Spirc wait arrived_mono_ms=1234"
        );
        assert!(!line.starts_with("GET request received"));
        assert!(!line.contains("GET request received"), "not a stream-opening line");
        assert!(!line.contains('\u{2014}') && !line.contains('\u{2013}'), "only the plain hyphen");
    }

    #[test]
    fn gh247_deselected_flag_transitions() {
        // set by the forwarded honest end
        assert!(deselected_after(DeselectEvent::HonestEnd, false));
        assert!(deselected_after(DeselectEvent::HonestEnd, true));
        // cleared by SessionConnected (and the other activation events)
        assert!(!deselected_after(DeselectEvent::Activated, true));
        assert!(!deselected_after(DeselectEvent::Activated, false));
        // 101-08 A2-WR-01: the arm keeps the flag; only a fresh arm waives the refusal
        assert!(deselected_after(DeselectEvent::TransferArmed, true), "a pull-back arm keeps the device known deselected");
        assert!(!deselected_after(DeselectEvent::TransferArmed, false));
        // anything else keeps the current value
        assert!(deselected_after(DeselectEvent::Other, true));
        assert!(!deselected_after(DeselectEvent::Other, false));
    }

    #[test]
    fn gh247_deselected_event_mapping() {
        let end = PlayerEvent::SessionDisconnected { connection_id: "c".into(), user_name: "u".into() };
        let conn = PlayerEvent::SessionConnected { connection_id: "c".into(), user_name: "u".into() };
        // the honest end only when it is forwarded (not held for a recovery)
        assert_eq!(deselect_event(&end, false), DeselectEvent::HonestEnd);
        assert_eq!(deselect_event(&end, true), DeselectEvent::Other);
        assert_eq!(deselect_event(&conn, false), DeselectEvent::Activated);
        // 101-08 RR4-IN-A2-2: the Playing and TrackChanged arms are the backstop if a
        // SessionConnected is ever missed; any other event keeps the flag
        let id = librespot_core::SpotifyUri::from_uri("spotify:track:4uLU6hMCjMI75M1A2tKUQC").expect("valid track uri");
        let playing = PlayerEvent::Playing { play_request_id: 1, track_id: id.clone(), position_ms: 0 };
        let paused = PlayerEvent::Paused { play_request_id: 1, track_id: id, position_ms: 0 };
        let changed = crate::connect::test_events::track_changed_event("4uLU6hMCjMI75M1A2tKUQC");
        assert_eq!(deselect_event(&playing, false), DeselectEvent::Activated);
        assert_eq!(deselect_event(&changed, false), DeselectEvent::Activated);
        assert_eq!(deselect_event(&paused, false), DeselectEvent::Other);
    }

    // 101-08 A2-WR-02: the source-text pin of the early 503 is replaced by gh247_stream_wait_tests,
    // which drive the real /stream handler.

    /// The relay adds, the sink takes and zeroes: the next boundary counts from there.
    #[test]
    fn gh237_relay_bytes_counter_is_taken_at_the_boundary() {
        let b = BurstArm::new();
        assert_eq!(b.take_relay_bytes(), 0);
        b.add_relay_bytes(100);
        b.add_relay_bytes(50);
        assert_eq!(b.take_relay_bytes(), 150);
        assert_eq!(b.take_relay_bytes(), 0, "taken once");
    }
}

// ---- 101-07 D-12 (GH #236): PCM Next carries no old-title bytes ----
//
// A PCM skip leaves no serial to filter on (the relay's OGG skip filter keys on the pre-skip
// serial). The sink therefore holds back its own PCM chunks while the skip mark is active and
// the track generation has not changed since the mark: those chunks are the old title. Pacing
// stays as it is; only the hand-over to the relay is skipped. The generation line counts the
// forwarded bytes only and carries the held-back count in `dropped_bytes=` at its end.
#[cfg(test)]
mod pcm_old_title_drop_tests {
    use super::sink_test_support::*;
    use super::*;

    fn pcm_packet(r: &mut Rig) {
        let mut conv = Converter::new(None);
        let samples = vec![0.0f64; 2205 * NUM_CHANNELS as usize];
        r.sink.write(AudioPacket::Samples(samples), &mut conv).unwrap();
    }

    fn forwarded(r: &mut Rig) -> usize {
        let mut n = 0;
        while let Ok(c) = r.rx.try_recv() {
            n += c.len();
        }
        n
    }

    #[test]
    fn gh236_pcm_drop_old_title_only_pcm_with_mark_before_change() {
        assert!(pcm_drop_old_title(true, false, true), "PCM, mark active, old generation: drop");
        assert!(!pcm_drop_old_title(true, false, false), "OGG never");
        assert!(!pcm_drop_old_title(false, false, true), "no mark never");
        assert!(!pcm_drop_old_title(true, true, true), "after the generation change never");
        assert!(!pcm_drop_old_title(false, true, false));
    }

    #[test]
    fn gh236_pcm_drop_line_form() {
        assert_eq!(
            pcm_drop_line(17640, 3),
            "[spoton/unified] /stream: pcm old-title bytes dropped bytes=17640 gen=3"
        );
    }

    #[test]
    fn gh236_pcm_generation_line_counts_forwarded() {
        let line = track_generation_line(1, 2, 500, 0, 4096, None, None);
        assert!(line.starts_with("[spoton/unified] Connect track generation 1 -> 2 "), "prefix unchanged: {line}");
        assert!(
            line.ends_with("mono_ms=500 old_track_bytes=0 dropped_bytes=4096 lead=unknown credit=none"),
            "got {line}"
        );
    }

    /// What a TrackChanged to a new id does in production (`advance_on_title_landing`): the
    /// track generation moves and a title lands.
    fn track_changed(r: &Rig) {
        r.track_gen.fetch_add(1, Ordering::AcqRel);
        r.skip_mark.note_landing();
    }

    /// 101-08 A2-CR-02, RED before the fix: Next while paused, Play 0.3 to 3 s later. The paused
    /// load stops the sink, TrackChanged moves the generation, Play's start() copies it, and the
    /// first write must still forward the new title.
    #[test]
    fn gh236_pcm_skip_while_paused_then_play_keeps_the_new_title() {
        let mut r = rig(256, 0, false);
        r.sink.start().unwrap();
        pcm_packet(&mut r);
        let _ = forwarded(&mut r);
        r.sink.stop().unwrap();
        r.skip_mark.arm(0, Instant::now());
        track_changed(&r);
        r.sink.start().unwrap();
        pcm_packet(&mut r);
        assert!(forwarded(&mut r) > 0, "the new title after Play is never held back");
    }

    /// 101-08 A2-CR-02, RED before the fix: Previous after 3 s is a seek to 0 on the same track
    /// (Seeked only, no TrackChanged); the restarted title must not be held back for the TTL.
    #[test]
    fn gh236_pcm_prev_seek_keeps_the_restarted_title() {
        let mut r = rig(256, 0, false);
        r.sink.start().unwrap();
        pcm_packet(&mut r);
        let _ = forwarded(&mut r);
        r.skip_mark.arm(0, Instant::now());
        let seeked = PlayerEvent::Seeked {
            play_request_id: 1,
            track_id: librespot_core::SpotifyUri::from_uri("spotify:track:4uLU6hMCjMI75M1A2tKUQC").unwrap(),
            position_ms: 0,
        };
        advance_connect_track_generation(&seeked, &mut Some("4uLU6hMCjMI75M1A2tKUQC".to_string()), &r.track_gen, &r.skip_mark);
        pcm_packet(&mut r);
        assert!(forwarded(&mut r) > 0, "the restarted title is never held back");
    }

    /// 101-08 A2-CR-02, RED before the fix: Next onto the same track id is a TrackChanged that
    /// does not move the track generation; the new title must not be held back.
    #[test]
    fn gh236_pcm_same_id_next_keeps_the_new_title() {
        let mut r = rig(256, 0, false);
        r.sink.start().unwrap();
        pcm_packet(&mut r);
        let _ = forwarded(&mut r);
        r.skip_mark.arm(0, Instant::now());
        r.skip_mark.note_landing(); // a TrackChanged of the same id: no generation move
        pcm_packet(&mut r);
        assert!(forwarded(&mut r) > 0, "the same-id title is never held back");
    }

    /// 101-08 A2-CR-02, RED before the fix: the /control handler reads the landing counter
    /// before the dispatch; a title that lands between the dispatch and the arm counts.
    #[test]
    fn gh236_pcm_landing_before_the_arm_counts() {
        let mut r = rig(256, 0, false);
        r.sink.start().unwrap();
        pcm_packet(&mut r);
        let _ = forwarded(&mut r);
        let before = r.skip_mark.landing();
        r.skip_mark.note_landing(); // the dispatched skip landed before the arm
        r.skip_mark.arm_from(0, Instant::now(), before);
        pcm_packet(&mut r);
        assert!(forwarded(&mut r) > 0, "a landing between dispatch and arm keeps the new title");
    }

    fn uri(id: &str) -> librespot_core::SpotifyUri {
        librespot_core::SpotifyUri::from_uri(&format!("spotify:track:{id}")).unwrap()
    }

    // 101-08 RR3-WR-A2-1: the real TrackChanged of RR2-WR-A2-2 is shared with connect.rs.
    use crate::connect::test_events::track_changed_event;

    /// 101-08 RR1-WR-A2-2, RR2-WR-A2-2: the production wiring of the landing counter. A real
    /// Seeked and two real TrackChanged of the same id, all through
    /// `advance_connect_track_generation` (the TrackChanged arm of `title_landing` included):
    /// three landings, one generation move.
    #[test]
    fn gh236_pcm_landings_through_the_track_generation_wiring() {
        let mark = SkipMark::default();
        let track_gen = AtomicU64::new(0);
        let mut current = Some("4uLU6hMCjMI75M1A2tKUQC".to_string());
        let seeked = PlayerEvent::Seeked {
            play_request_id: 1,
            track_id: uri("4uLU6hMCjMI75M1A2tKUQC"),
            position_ms: 0,
        };
        advance_connect_track_generation(&seeked, &mut current, &track_gen, &mark);
        for _ in 0..2 {
            let next = track_changed_event("7ouMYWpwJ422jRcDASZB7P");
            advance_connect_track_generation(&next, &mut current, &track_gen, &mark);
        }
        assert_eq!(mark.landing(), 3, "a Seeked and two TrackChanged each land a title");
        assert_eq!(track_gen.load(Ordering::Acquire), 1, "only the id change moves the generation");
        assert_eq!(current.as_deref(), Some("7ouMYWpwJ422jRcDASZB7P"));
    }

    /// 101-08 RR1-WR-A2-2, RR2-WR-A2-2: which real events land a title (TrackChanged with its id
    /// and Seeked yes, Playing and Paused no).
    #[test]
    fn gh236_pcm_title_landing_of_real_events() {
        assert_eq!(
            title_landing(&track_changed_event("7ouMYWpwJ422jRcDASZB7P")),
            Some(TitleLanding::Changed("7ouMYWpwJ422jRcDASZB7P".to_string()))
        );
        let id = uri("4uLU6hMCjMI75M1A2tKUQC");
        let seeked = PlayerEvent::Seeked { play_request_id: 1, track_id: id.clone(), position_ms: 0 };
        let playing = PlayerEvent::Playing { play_request_id: 1, track_id: id.clone(), position_ms: 0 };
        let paused = PlayerEvent::Paused { play_request_id: 1, track_id: id, position_ms: 0 };
        assert_eq!(title_landing(&seeked), Some(TitleLanding::Seeked));
        assert_eq!(title_landing(&playing), None);
        assert_eq!(title_landing(&paused), None);
        let mark = SkipMark::default();
        let track_gen = AtomicU64::new(0);
        advance_connect_track_generation(&playing, &mut None, &track_gen, &mark);
        assert_eq!(mark.landing(), 0, "a Playing lands nothing");
    }

    /// 101-08 RR1-WR-A2-2: the /control wiring (`dispatch_with_skip_mark`, which the handler
    /// calls). The counter is read before the dispatch, so the TrackChanged of the dispatched
    /// Next that lands before the arm ends the hold-back at once.
    #[test]
    fn gh236_pcm_control_dispatch_reads_the_landing_first() {
        let mut r = rig(256, 0, false);
        r.sink.start().unwrap();
        pcm_packet(&mut r);
        let _ = forwarded(&mut r);
        let mark = Arc::clone(&r.skip_mark);
        let (status, (), gen) = dispatch_with_skip_mark(&mark, "next", 0, || {
            mark.note_landing(); // the dispatched Next lands before the arm
            (StatusCode::NO_CONTENT, ())
        });
        assert_eq!(status, StatusCode::NO_CONTENT);
        assert_eq!(gen, Some(1), "a dispatched next arms the mark");
        assert_eq!(mark.hold_state(Instant::now()), Some((1, true)), "the landing counts");
        pcm_packet(&mut r);
        assert!(forwarded(&mut r) > 0, "a landing during the dispatch keeps the new title");
    }

    /// 101-08 RR1-WR-A2-2 guard: a 409 arms nothing.
    #[test]
    fn gh236_pcm_control_dispatch_409_arms_nothing() {
        let mark = SkipMark::default();
        let (status, (), gen) = dispatch_with_skip_mark(&mark, "next", 0x5555, || (StatusCode::CONFLICT, ()));
        assert_eq!(status, StatusCode::CONFLICT);
        assert_eq!(gen, None);
        assert_eq!(mark.hold_state(Instant::now()), None);
    }

    /// Guard: with no landing since the arm the old title stays held back.
    #[test]
    fn gh236_pcm_no_landing_holds_back() {
        let mut r = rig(256, 0, false);
        r.sink.start().unwrap();
        let before = r.skip_mark.landing();
        r.skip_mark.arm_from(0, Instant::now(), before);
        pcm_packet(&mut r);
        assert_eq!(forwarded(&mut r), 0, "no landing yet: held back");
    }

    #[test]
    fn gh236_pcm_sink_holds_back_old_title_until_generation_changes() {
        let mut r = rig(256, 0, false);
        r.sink.start().unwrap();
        pcm_packet(&mut r);
        assert!(forwarded(&mut r) > 0, "no mark: forwarded");
        r.skip_mark.arm(0, Instant::now());
        pcm_packet(&mut r);
        pcm_packet(&mut r);
        assert_eq!(forwarded(&mut r), 0, "mark active, old generation: held back");
        track_changed(&r);
        pcm_packet(&mut r);
        assert!(forwarded(&mut r) > 0, "new generation: forwarded");
    }

    #[test]
    fn gh236_pcm_drop_line_once_per_skip_with_the_held_back_bytes() {
        let mut r = rig(256, 0, false);
        r.sink.start().unwrap();
        let gen = r.skip_mark.arm(0, Instant::now());
        pcm_packet(&mut r);
        pcm_packet(&mut r);
        track_changed(&r);
        pcm_packet(&mut r);
        let bytes = 2 * 2205 * NUM_CHANNELS as u64 * 2;
        assert_eq!(r.sink.last_pcm_drop_line, Some(pcm_drop_line(bytes, gen)), "the line of this skip");
        assert_eq!(r.sink.pcm_drop_lines_logged, 1, "one line per skip");
        pcm_packet(&mut r);
        assert_eq!(r.sink.pcm_drop_lines_logged, 1, "no second line for the same skip");
    }

    /// 101-08 RR1-IN-A2-5, RED before the fix: a landing with no generation boundary (Previous
    /// as a seek, same-id Next) closes the drop episode at once: its line comes at the landing,
    /// not at the first write after the TTL.
    #[test]
    fn gh236_pcm_landing_closes_the_drop_episode() {
        let mut r = rig(256, 0, false);
        r.sink.start().unwrap();
        pcm_packet(&mut r);
        let _ = forwarded(&mut r);
        let gen = r.skip_mark.arm(0, Instant::now());
        pcm_packet(&mut r);
        r.skip_mark.note_landing();
        pcm_packet(&mut r);
        assert!(forwarded(&mut r) > 0, "the landed title is forwarded");
        let bytes = 2205 * NUM_CHANNELS as u64 * 2;
        assert_eq!(r.sink.pcm_drop_lines_logged, 1, "the drop line at the landing");
        assert_eq!(r.sink.last_pcm_drop_line, Some(pcm_drop_line(bytes, gen)));
        assert_eq!(r.sink.pcm_drop_episode_bytes, 0, "the episode is closed");
        pcm_packet(&mut r);
        assert_eq!(r.sink.pcm_drop_lines_logged, 1, "one line per skip");
    }

    #[test]
    fn gh236_pcm_skip_while_paused_keeps_the_new_title() {
        // Next while paused: the generation moves before the sink writes again, so the first
        // write after the mark is already the new title.
        let mut r = rig(256, 0, false);
        r.sink.start().unwrap();
        pcm_packet(&mut r);
        let _ = forwarded(&mut r);
        r.skip_mark.arm(0, Instant::now());
        track_changed(&r);
        pcm_packet(&mut r);
        assert!(forwarded(&mut r) > 0, "the new title is never held back");
    }

    #[test]
    fn gh236_pcm_ogg_sink_never_drops() {
        let mut r = rig(256, 0, true);
        r.sink.start().unwrap();
        r.skip_mark.arm(0x5555, Instant::now());
        write_raw(&mut r.sink, ogg_page(8820, 0x5555, 30));
        assert!(forwarded(&mut r) > 0, "OGG is the relay filter's job, the sink forwards");
    }
}

// ---------------------------------------------------------------------------
// 101-08 A2-WR-02 (GH #247, D-10): the /stream Spirc wait, driven on the real server.
//
// The helper's HTTP server as run_unified starts it with --enable-connect, Spirc never
// active, no Spirc handle. The cells read the answer and its time: a device known
// deselected with no pull-back armed is refused at once (503 + Retry-After), an armed
// pull-back or a device that was never deselected waits the 5 s for Spirc first.
// ---------------------------------------------------------------------------
#[cfg(test)]
mod gh247_stream_wait_tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    /// The early answer must come well inside this; the 5 s wait well outside it.
    const AT_ONCE: Duration = Duration::from_millis(500);
    /// Lower bound of the 50 x 100 ms Spirc wait as observed from the client.
    const FULL_WAIT_MIN: Duration = Duration::from_millis(4500);

    struct Helper {
        addr: std::net::SocketAddr,
        _pcm_tx: mpsc::Sender<Bytes>,
        _flush_tx: watch::Sender<u64>,
        _shutdown: tokio::sync::oneshot::Sender<()>,
    }

    /// The Connect arm of run_unified: enable_connect, PCM and flush channels present,
    /// spirc_active false and no Spirc handle (the device is not the active target).
    async fn start_connect_helper(transfer_state: Arc<TransferState>) -> Helper {
        let session = Session::new(SessionConfig::default(), None);
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind helper");
        let addr = listener.local_addr().expect("helper addr");
        let (shutdown_tx, shutdown_rx) = tokio::sync::oneshot::channel::<()>();
        let (pcm_tx, pcm_rx) = mpsc::channel::<Bytes>(4);
        let (flush_tx, flush_rx) = watch::channel(0u64);
        tokio::spawn(unified_http_server(
            listener,
            Arc::new(tokio::sync::Mutex::new(session)),
            Arc::new(AtomicBool::new(false)),
            Arc::new(std::sync::Mutex::new(None)),
            Arc::new(tokio::sync::Mutex::new(ActiveMode::Idle)),
            Arc::new(tokio::sync::Notify::new()),
            true,
            Some(Arc::new(std::sync::Mutex::new(pcm_rx))),
            Some(Arc::new(std::sync::Mutex::new(flush_rx))),
            shutdown_rx,
            Arc::new(AtomicBool::new(false)),
            Arc::new(AtomicU64::new(0)),
            Arc::new(tokio::sync::Notify::new()),
            Arc::new(AtomicBool::new(false)),
            Arc::new(AtomicU32::new(0)),
            Arc::new(std::sync::Mutex::new(Instant::now())),
            Arc::new(std::sync::Mutex::new(Instant::now())),
            false,
            None,
            None,
            None,
            None,
            None,
            Bitrate::Bitrate320,
            false,
            None,
            transfer_state,
            Arc::new(RecoveryShared::new(false)),
        ));
        Helper { addr, _pcm_tx: pcm_tx, _flush_tx: flush_tx, _shutdown: shutdown_tx }
    }

    /// One GET /stream; returns the header block and the time it took to arrive.
    async fn get_stream(addr: std::net::SocketAddr) -> (String, Duration) {
        let mut s = tokio::net::TcpStream::connect(addr).await.expect("connect helper");
        let t0 = Instant::now();
        let req = format!("GET /stream HTTP/1.0\r\nAccept: */*\r\nConnection: close\r\nHost: {addr}\r\n\r\n");
        s.write_all(req.as_bytes()).await.expect("send request");
        let mut buf = Vec::new();
        let mut chunk = [0u8; 1024];
        loop {
            let n = tokio::time::timeout(Duration::from_secs(15), s.read(&mut chunk))
                .await
                .expect("an answer within 15 s")
                .expect("read answer");
            if n == 0 {
                break;
            }
            buf.extend_from_slice(&chunk[..n]);
            if buf.windows(4).any(|w| w == b"\r\n\r\n") {
                break;
            }
        }
        let head = String::from_utf8_lossy(&buf).to_string();
        let took = t0.elapsed();
        eprintln!("GH247-WAIT status={:?} took_ms={}", head.lines().next().unwrap_or(""), took.as_millis());
        (head, took)
    }

    fn deselected_state() -> Arc<TransferState> {
        let st = TransferState::default();
        st.note_deselect(DeselectEvent::HonestEnd);
        Arc::new(st)
    }

    fn assert_503_retry(head: &str) {
        assert!(head.lines().next().unwrap_or("").contains(" 503 "), "answer is 503: {head:?}");
        assert!(head.to_ascii_lowercase().contains("retry-after: 2"), "503 carries Retry-After: 2: {head:?}");
    }

    #[tokio::test]
    async fn gh247_deselected_unarmed_is_refused_at_once() {
        let h = start_connect_helper(deselected_state()).await;
        let (head, took) = get_stream(h.addr).await;
        assert_503_retry(&head);
        assert!(took < AT_ONCE, "deselected, no pull-back armed: refused at once, took {} ms", took.as_millis());
    }

    #[tokio::test]
    async fn gh247_deselected_with_fresh_arm_waits_for_spirc() {
        let st = deselected_state();
        st.arm_play_at(Instant::now());
        let h = start_connect_helper(st).await;
        let (head, took) = get_stream(h.addr).await;
        assert_503_retry(&head);
        assert!(took >= FULL_WAIT_MIN, "an armed pull-back waits the 5 s for the takeover, took {} ms", took.as_millis());
    }

    /// 101-08 A2-WR-01: `/control/transfer` answered 204 but Spotify handed nothing over. Once the
    /// arm is older than TRANSFER_PLAY_WINDOW it no longer waives the refusal: the device is still
    /// known deselected, so the GET is refused at once again.
    #[tokio::test]
    async fn gh247_expired_arm_after_failed_pull_back_is_refused_at_once() {
        let st = deselected_state();
        let armed_at = Instant::now()
            .checked_sub(TRANSFER_PLAY_WINDOW + Duration::from_secs(1))
            .expect("monotonic clock older than the window");
        st.arm_play_at(armed_at);
        let h = start_connect_helper(st).await;
        let (head, took) = get_stream(h.addr).await;
        assert_503_retry(&head);
        assert!(took < AT_ONCE, "an expired arm after a failed pull-back: refused at once, took {} ms", took.as_millis());
    }

    /// 101-08 A2-WR-03: after #1885 Spirc keeps local commands queued while its transfer POST is
    /// pending and runs them on the pulled-back session. While this device is not active and a
    /// pull-back arm is fresh, the transport commands are held back (not dispatched).
    #[test]
    fn gh247_transport_held_while_pull_back_pending() {
        for cmd in ["pause", "play", "next", "prev"] {
            assert!(hold_for_pull_back(cmd, false, true), "{cmd}: inactive with a fresh arm is held back");
        }
    }

    /// 101-08 RR1-IN-A2-4, RED before the fix: a seek in the pull-back window keeps its pre-fix
    /// path (dispatched, 204 or 422 for a malformed body). Held, it answered 204 for a seek
    /// that never ran; a 409 instead would take Backend::Librespot's eject path.
    #[test]
    fn gh247_seek_not_held_while_pull_back_pending() {
        assert!(!hold_for_pull_back("seek", false, true), "seek is dispatched as before");
        assert_eq!(control_status(false, false, false, "seek"), StatusCode::UNPROCESSABLE_ENTITY);
    }

    /// 101-08 A2-WR-03: everything outside that window is dispatched as before.
    #[test]
    fn gh247_dispatch_unchanged_outside_the_pull_back() {
        for cmd in ["pause", "play", "next", "prev", "seek", "volume"] {
            assert!(!hold_for_pull_back(cmd, true, true), "{cmd}: an active device dispatches");
            assert!(!hold_for_pull_back(cmd, true, false), "{cmd}: an active device dispatches");
            assert!(!hold_for_pull_back(cmd, false, false), "{cmd}: no fresh arm, dispatched as before");
        }
        assert!(!hold_for_pull_back("volume", false, true), "volume is not a transport command");
    }

    #[tokio::test]
    async fn gh247_never_deselected_waits_for_spirc() {
        let h = start_connect_helper(Arc::new(TransferState::default())).await;
        let (head, took) = get_stream(h.addr).await;
        assert_503_retry(&head);
        assert!(took >= FULL_WAIT_MIN, "a device never deselected keeps the 5 s wait, took {} ms", took.as_millis());
    }
}

// ---------------------------------------------------------------------------
// 101-08 RR8-IN-A2-5 (GH #236): the late-skip hold driven through the real /stream handler.
//
// The helper's HTTP server as run_unified starts it with --enable-connect and OGG
// passthrough, Spirc active, the sink's header buffer and burst arm wired in. The cells pin
// what the hand-built cursors of sink_burst_credit_tests cannot: the handler's
// `relay_start_arm` before the first pass, `SkipFilter::at_start(.., relay_started_at)` with
// `.with_burst(..)`, and the relay loop's 1 ms re-poll that releases a held page by the timer.
// ---------------------------------------------------------------------------
#[cfg(test)]
mod gh236_late_hold_server_tests {
    use super::sink_test_support::*;
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    const SERIAL: u32 = 0x7100;
    const STEP: i64 = 8820; // 200 ms

    pub(super) struct Server {
        pub(super) addr: std::net::SocketAddr,
        /// The sender of the seek-flush generation (the Seeked arm of the LMS notifier holds it
        /// in the daemon).
        pub(super) flush_tx: watch::Sender<u64>,
        _shutdown: tokio::sync::oneshot::Sender<()>,
    }

    async fn start_ogg_server(
        pcm_rx: mpsc::Receiver<Bytes>,
        header_buf: Arc<std::sync::Mutex<Vec<Bytes>>>,
        header_serial: Arc<AtomicU32>,
        headers_complete: Arc<AtomicBool>,
        overflow: Arc<AtomicBool>,
        burst: Arc<BurstArm>,
    ) -> Server {
        start_stream_server(true, pcm_rx, header_buf, header_serial, headers_complete, overflow, burst).await
    }

    /// `start_ogg_server` with the transport as a parameter (`passthrough` false = PCM).
    pub(super) async fn start_stream_server(
        passthrough: bool,
        pcm_rx: mpsc::Receiver<Bytes>,
        header_buf: Arc<std::sync::Mutex<Vec<Bytes>>>,
        header_serial: Arc<AtomicU32>,
        headers_complete: Arc<AtomicBool>,
        overflow: Arc<AtomicBool>,
        burst: Arc<BurstArm>,
    ) -> Server {
        let session = Session::new(SessionConfig::default(), None);
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind helper");
        let addr = listener.local_addr().expect("helper addr");
        let (shutdown_tx, shutdown_rx) = tokio::sync::oneshot::channel::<()>();
        let (flush_tx, flush_rx) = watch::channel(0u64);
        tokio::spawn(unified_http_server(
            listener,
            Arc::new(tokio::sync::Mutex::new(session)),
            Arc::new(AtomicBool::new(true)), // Spirc active: no wait
            Arc::new(std::sync::Mutex::new(None)),
            Arc::new(tokio::sync::Mutex::new(ActiveMode::Connect)),
            Arc::new(tokio::sync::Notify::new()),
            true,
            Some(Arc::new(std::sync::Mutex::new(pcm_rx))),
            Some(Arc::new(std::sync::Mutex::new(flush_rx))),
            shutdown_rx,
            Arc::new(AtomicBool::new(false)),
            Arc::new(AtomicU64::new(0)),
            Arc::new(tokio::sync::Notify::new()),
            Arc::new(AtomicBool::new(false)),
            Arc::new(AtomicU32::new(0)),
            Arc::new(std::sync::Mutex::new(Instant::now())),
            Arc::new(std::sync::Mutex::new(Instant::now())),
            passthrough,
            Some(header_buf),
            Some(header_serial),
            Some(headers_complete),
            Some(overflow),
            Some(burst),
            Bitrate::Bitrate320,
            false,
            None,
            Arc::new(TransferState::default()),
            Arc::new(RecoveryShared::new(false)),
        ));
        Server { addr, flush_tx, _shutdown: shutdown_tx }
    }

    /// One GET /stream as squeezelite sends it. Returns the socket, the body bytes read with the
    /// header block, and the instant the request was sent (the relay starts after it).
    pub(super) async fn open_stream(addr: std::net::SocketAddr) -> (tokio::net::TcpStream, Vec<u8>, Instant) {
        let mut s = tokio::net::TcpStream::connect(addr).await.expect("connect helper");
        let t_get = Instant::now();
        let req = format!("GET /stream HTTP/1.0\r\nAccept: */*\r\nConnection: close\r\nHost: {addr}\r\n\r\n");
        s.write_all(req.as_bytes()).await.expect("send request");
        let mut buf = Vec::new();
        let mut chunk = [0u8; 4096];
        loop {
            let n = tokio::time::timeout(Duration::from_secs(10), s.read(&mut chunk))
                .await
                .expect("a header block within 10 s")
                .expect("read answer");
            assert!(n > 0, "the helper closed before its header block");
            buf.extend_from_slice(&chunk[..n]);
            if let Some(p) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                let head = String::from_utf8_lossy(&buf[..p]).to_string();
                assert!(head.lines().next().unwrap_or("").contains(" 200 "), "the relay answers 200: {head:?}");
                return (s, buf[p + 4..].to_vec(), t_get);
            }
        }
    }

    /// Reads the body until it holds a page of `serial` with `granule`; the instant it arrived,
    /// or None when it did not within `limit`.
    pub(super) async fn wait_for_page(
        s: &mut tokio::net::TcpStream,
        body: &mut Vec<u8>,
        serial: u32,
        granule: i64,
        limit: Duration,
    ) -> Option<Instant> {
        let deadline = Instant::now() + limit;
        let mut chunk = [0u8; 4096];
        loop {
            if ogg_pages(body).iter().any(|p| p.serial == serial && p.granule == granule) {
                return Some(Instant::now());
            }
            let left = deadline.checked_duration_since(Instant::now())?;
            match tokio::time::timeout(left, s.read(&mut chunk)).await {
                Ok(Ok(n)) if n > 0 => body.extend_from_slice(&chunk[..n]),
                _ => return None,
            }
        }
    }

    /// A GET-first relay start mid-track (no mark, no fresh credit: nothing answers the arm):
    /// one page of the start serial pushed right after the answer is held for LATE_SKIP_WINDOW
    /// from the relay start and then released by the timer, with no further chunk behind it.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn gh236_late_hold_through_the_stream_handler_releases_after_the_window() {
        let (pcm_tx, pcm_rx) = mpsc::channel::<Bytes>(16);
        // two header pages (identification, comment + setup): the handler's header wait needs both
        let header_buf = Arc::new(std::sync::Mutex::new(vec![
            Bytes::from(ogg_page(0, SERIAL, 30)),
            Bytes::from(ogg_page(0, SERIAL, 31)),
        ]));
        let burst = Arc::new(BurstArm::new());
        let srv = start_ogg_server(
            pcm_rx,
            header_buf,
            Arc::new(AtomicU32::new(SERIAL)),
            Arc::new(AtomicBool::new(true)),
            Arc::new(AtomicBool::new(false)),
            Arc::clone(&burst),
        )
        .await;
        let (mut s, mut body, t_get) = open_stream(srv.addr).await;
        assert!(burst.armed.load(Ordering::Acquire), "the relay start armed the sink before its first pass");
        pcm_tx.try_send(Bytes::from(ogg_page(13 * STEP, SERIAL, 30))).expect("push the page");
        let t_push = Instant::now();
        let got = wait_for_page(&mut s, &mut body, SERIAL, 13 * STEP, Duration::from_secs(3))
            .await
            .expect("the held page never left the relay (nothing was pushed behind it)");
        assert!(
            got.duration_since(t_get) >= LATE_SKIP_WINDOW,
            "a start-serial page left a GET-first relay start {:?} after the GET, inside the window",
            got.duration_since(t_get)
        );
        assert!(
            got.duration_since(t_push) < Duration::from_millis(1500),
            "the held page waited {:?} after its push (released by the timer?)",
            got.duration_since(t_push)
        );
        let pages = ogg_pages(&body);
        assert_eq!(pages.first().map(|p| (p.serial, p.granule)), Some((SERIAL, 0)), "the header replay comes first");
        assert_eq!(pages.len(), 3, "the two replayed header pages and the held page, nothing else");
        drop(pcm_tx);
    }

    /// A session start through the handler: the real sink answers the relay start's arm with
    /// the fresh credit at its next audio write, so that page is not held.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn gh236_late_hold_through_the_stream_handler_not_on_a_session_start() {
        let mut r = rig(256, 0, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30)); // headers
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 31));
        write_raw(&mut r.sink, ogg_page(STEP, SERIAL, 30));
        while r.rx.try_recv().is_ok() {} // served before this GET
        let Rig { mut sink, rx, overflow, header_buf, header_serial, headers_complete, burst, .. } = r;
        let srv = start_ogg_server(rx, header_buf, header_serial, headers_complete, overflow, Arc::clone(&burst)).await;
        let (mut s, mut body, _t_get) = open_stream(srv.addr).await;
        let t_write = Instant::now();
        write_raw(&mut sink, ogg_page(2 * STEP, SERIAL, 30));
        assert!(burst.fresh_credit_granted(), "the sink answered the relay start's arm with the fresh credit");
        let got = wait_for_page(&mut s, &mut body, SERIAL, 2 * STEP, Duration::from_secs(3))
            .await
            .expect("the first page of a session start never arrived");
        assert!(
            got.duration_since(t_write) < Duration::from_millis(150),
            "a session start was held: its first page came {:?} after the write",
            got.duration_since(t_write)
        );
        drop(sink);
    }
}

// ---------------------------------------------------------------------------
// GH #247 (rig sm247, 101-09 run 3; debug sm247-stall-after-seek-r3): the seek flush of a
// running relay, through the real /stream handler with the real flush sender.
//
// The Seeked arm of the LMS notifier bumps the flush generation after its `seek` notify went
// out. When the seek target is already downloaded, the player thread has by then written the
// seek chunk (the EOS page of the old serial, the identification and setup pages of the new
// one) and the first pages of the new serial. A relay that polled after the signal dropped
// all of it: the player then got audio pages of the new serial without their headers and
// decoded nothing (squeezelite: `no frame decoded` until the stream was closed).
//
// Current-thread runtime on purpose: the relay runs only while the test awaits, so "written
// and flushed before the relay's next poll" is exact, not a matter of timing.
// ---------------------------------------------------------------------------
#[cfg(test)]
mod gh247_seek_flush_tests {
    use super::gh236_late_hold_server_tests::{open_stream, start_stream_server, wait_for_page};
    use super::sink_test_support::*;
    use super::*;
    use tokio::io::AsyncReadExt;

    const A: u32 = 0x7200;
    const B: u32 = A + 1;
    const STEP: i64 = 8820; // 200 ms
    const LIMIT: Duration = Duration::from_secs(3);

    /// The seek chunk of librespot's passthrough decoder: one EOS page of the old serial, then
    /// the identification page and the comment + setup page of the new one, in ONE chunk.
    fn seek_chunk(eos_granule: i64, old: u32, new: u32) -> Vec<u8> {
        let mut c = ogg_page_flagged(eos_granule, old, 30, 0x04);
        c.extend(ogg_page_flagged(0, new, 30, 0x02));
        c.extend(ogg_page(0, new, 31));
        c
    }

    fn page_list(body: &[u8]) -> Vec<(u32, i64)> {
        ogg_pages(body).iter().map(|p| (p.serial, p.granule)).collect()
    }

    /// A playing sink on serial A (headers and one audio page written) behind the real
    /// handler, and a GET that found it so: the client has the header replay and the kept page.
    async fn relay_on_a_playing_sink() -> (
        UnifiedHttpStreamSink,
        super::gh236_late_hold_server_tests::Server,
        tokio::net::TcpStream,
        Vec<u8>,
    ) {
        let mut r = rig(256, 0, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page_flagged(0, A, 30, 0x02)); // identification
        write_raw(&mut r.sink, ogg_page(0, A, 31)); // comment + setup
        write_raw(&mut r.sink, ogg_page(STEP, A, 30)); // queued when the GET arrives
        let Rig { mut sink, rx, overflow, header_buf, header_serial, headers_complete, burst, .. } = r;
        let srv = start_stream_server(true, rx, header_buf, header_serial, headers_complete, overflow, burst).await;
        let (mut s, mut body, _t_get) = open_stream(srv.addr).await;
        // a live page comes through: the relay loop runs and has read the flush generation
        write_raw(&mut sink, ogg_page(2 * STEP, A, 30));
        wait_for_page(&mut s, &mut body, A, 2 * STEP, LIMIT)
            .await
            .expect("the relay loop forwards a live page");
        (sink, srv, s, body)
    }

    /// RED before the fix, the order of the rig's sm247 failure: the GET came first, then the
    /// remembered seek. The player thread writes, in one go, the page whose pacing sleep the
    /// seek waited for, the seek chunk and the first pages of the new serial; the flush signal
    /// follows before the relay polls again. The client must still get the new serial's
    /// headers before its audio, and every page.
    #[tokio::test]
    async fn gh247_seek_flush_keeps_the_seek_chunk_of_a_running_ogg_relay() {
        let (mut sink, srv, mut s, mut body) = relay_on_a_playing_sink().await;
        write_raw(&mut sink, ogg_page(3 * STEP, A, 30));
        write_raw(&mut sink, seek_chunk(4 * STEP, A, B));
        write_raw(&mut sink, ogg_page(STEP, B, 30));
        write_raw(&mut sink, ogg_page(2 * STEP, B, 30));
        srv.flush_tx.send(1).expect("the relay holds the flush receiver");
        tokio::time::sleep(Duration::from_millis(50)).await; // the relay's passes over the queue
        write_raw(&mut sink, ogg_page(3 * STEP, B, 30)); // the sink's next paced page
        wait_for_page(&mut s, &mut body, B, 3 * STEP, LIMIT)
            .await
            .expect("the relay kept forwarding after the seek");
        assert_eq!(
            page_list(&body),
            vec![
                (A, 0),
                (A, 0),
                (A, STEP),
                (A, 2 * STEP),
                (A, 3 * STEP),
                (A, 4 * STEP), // the seek chunk: EOS of A,
                (B, 0),        // identification of B,
                (B, 0),        // comment + setup of B
                (B, STEP),
                (B, 2 * STEP),
                (B, 3 * STEP),
            ],
            "the client must get the seek chunk (the new serial's headers) and every page behind it, in order"
        );
        let pages = ogg_pages(&body);
        let first_b_audio = pages.iter().position(|p| p.serial == B && p.granule > 0).expect("audio of B");
        assert!(
            pages[..first_b_audio].iter().any(|p| p.serial == B && p.bos),
            "audio of the new serial reached the client before its identification page"
        );
        drop(sink);
    }

    /// RED before the fix, the other side of the same race: the relay forwarded the seek chunk
    /// first, the flush signal then found pages of the NEW position queued and dropped them
    /// (a hole right after the seek, up to the fresh-start burst).
    #[tokio::test]
    async fn gh247_seek_flush_drops_no_page_of_the_new_position() {
        let (mut sink, srv, mut s, mut body) = relay_on_a_playing_sink().await;
        write_raw(&mut sink, seek_chunk(3 * STEP, A, B));
        write_raw(&mut sink, ogg_page(STEP, B, 30));
        wait_for_page(&mut s, &mut body, B, STEP, LIMIT)
            .await
            .expect("the seek chunk and the first page of the new serial came through");
        write_raw(&mut sink, ogg_page(2 * STEP, B, 30));
        write_raw(&mut sink, ogg_page(3 * STEP, B, 30));
        srv.flush_tx.send(1).expect("the relay holds the flush receiver");
        tokio::time::sleep(Duration::from_millis(50)).await;
        write_raw(&mut sink, ogg_page(4 * STEP, B, 30));
        wait_for_page(&mut s, &mut body, B, 4 * STEP, LIMIT)
            .await
            .expect("the relay kept forwarding after the seek");
        assert_eq!(
            page_list(&body),
            vec![
                (A, 0),
                (A, 0),
                (A, STEP),
                (A, 2 * STEP),
                (A, 3 * STEP),
                (B, 0),
                (B, 0),
                (B, STEP),
                (B, 2 * STEP),
                (B, 3 * STEP),
                (B, 4 * STEP),
            ],
            "pages of the new position were dropped behind the seek chunk"
        );
        drop(sink);
    }

    /// Reads the body until it holds `n` bytes; false when it did not within `limit`.
    async fn read_body_to(s: &mut tokio::net::TcpStream, body: &mut Vec<u8>, n: usize, limit: Duration) -> bool {
        let deadline = Instant::now() + limit;
        let mut chunk = [0u8; 4096];
        while body.len() < n {
            let Some(left) = deadline.checked_duration_since(Instant::now()) else {
                return false;
            };
            match tokio::time::timeout(left, s.read(&mut chunk)).await {
                Ok(Ok(k)) if k > 0 => body.extend_from_slice(&chunk[..k]),
                _ => return false,
            }
        }
        true
    }

    /// The fix is for OGG relays only. A PCM relay keeps its seek flush through the handler:
    /// what is queued when the signal arrives is dropped, what comes after it is served.
    #[tokio::test]
    async fn gh247_seek_flush_still_drains_a_pcm_relay() {
        let (pcm_tx, pcm_rx) = mpsc::channel::<Bytes>(16);
        let srv = start_stream_server(
            false,
            pcm_rx,
            Arc::new(std::sync::Mutex::new(Vec::new())),
            Arc::new(AtomicU32::new(0)),
            Arc::new(AtomicBool::new(false)),
            Arc::new(AtomicBool::new(false)),
            Arc::new(BurstArm::new()),
        )
        .await;
        let (mut s, mut body, _t_get) = open_stream(srv.addr).await;
        pcm_tx.try_send(Bytes::from(vec![1u8; 64])).expect("push");
        assert!(read_body_to(&mut s, &mut body, 64, LIMIT).await, "the relay loop forwards live PCM");
        pcm_tx.try_send(Bytes::from(vec![2u8; 64])).expect("push"); // queued when the flush arrives
        pcm_tx.try_send(Bytes::from(vec![3u8; 64])).expect("push");
        srv.flush_tx.send(1).expect("the relay holds the flush receiver");
        tokio::time::sleep(Duration::from_millis(50)).await;
        pcm_tx.try_send(Bytes::from(vec![4u8; 64])).expect("push");
        assert!(read_body_to(&mut s, &mut body, 128, LIMIT).await, "the relay kept forwarding after the flush");
        let mut want = vec![1u8; 64];
        want.extend(vec![4u8; 64]);
        assert_eq!(body, want, "a PCM relay drops what was queued when the seek flush arrived");
    }

    fn queue_of(chunks: &[&[u8]]) -> (mpsc::Sender<Bytes>, mpsc::Receiver<Bytes>) {
        let (tx, rx) = mpsc::channel::<Bytes>(16);
        for c in chunks {
            tx.try_send(Bytes::copy_from_slice(c)).expect("push");
        }
        (tx, rx)
    }

    /// The decision itself: an OGG queue is left alone, in order.
    #[test]
    fn gh247_seek_flush_drain_leaves_an_ogg_queue_alone() {
        let old = ogg_page(3 * STEP, A, 30);
        let seek = seek_chunk(4 * STEP, A, B);
        let new = ogg_page(STEP, B, 30);
        let (_tx, mut rx) = queue_of(&[&old, &seek, &new]);
        assert_eq!(seek_flush_drain(&mut rx, true), 0, "an OGG relay drops nothing at a seek flush");
        for want in [&old, &seek, &new] {
            assert_eq!(rx.try_recv().ok().as_deref(), Some(&want[..]), "the queue is untouched and in order");
        }
        assert!(rx.try_recv().is_err());
    }

    /// The decision itself: a PCM queue is dropped whole, and counted.
    #[test]
    fn gh247_seek_flush_drain_empties_a_pcm_queue() {
        let (_tx, mut rx) = queue_of(&[&[1u8; 8], &[2u8; 8], &[3u8; 8]]);
        assert_eq!(seek_flush_drain(&mut rx, false), 3, "a PCM relay drops the queue");
        assert!(rx.try_recv().is_err(), "nothing is left");
    }

    // ---- 101-08 RR10-WR-A2-1: the line of the seek flush ----
    //
    // The flush line is the only rig-observable of the GH #247 fix (a GET-first sm247 run writes
    // `dropped_chunks=0` and plays on); tools/uat/extract-run.pl prints it in its own section by
    // `/stream: seek flush `. A flush that dropped chunks (PCM) removes audio and is an INFO line
    // like the other removers (overflow, skip filter, late hold, PCM drop); one that dropped
    // nothing (OGG) stays DEBUG: the rig runs with diagnosticMode 1 (`spoton=debug`,
    // Plugins/SpotOn/Unified/Daemon.pm), so the line reaches the rig's helper log either way.

    /// The flush line, byte for byte.
    #[test]
    fn gh247_seek_flush_line_form() {
        assert_eq!(
            seek_flush_line(2, 3, 0),
            "[spoton/unified] /stream: seek flush relay_gen=2 flush_gen=3 dropped_chunks=0"
        );
        assert_eq!(
            seek_flush_line(7, 12, 41),
            "[spoton/unified] /stream: seek flush relay_gen=7 flush_gen=12 dropped_chunks=41"
        );
    }

    /// INFO only for a flush that dropped something.
    #[test]
    fn gh247_seek_flush_level_info_only_for_a_drop() {
        assert_eq!(seek_flush_level(0), log::Level::Debug, "a flush that dropped nothing (OGG)");
        assert_eq!(seek_flush_level(1), log::Level::Info, "a flush that dropped one chunk (PCM)");
        assert_eq!(seek_flush_level(256), log::Level::Info, "a flush that dropped a full queue (PCM)");
    }

    /// Wiring guard: the relay loop writes the flush through both fns, once, and no inline copy
    /// of the format is left in the production part.
    #[test]
    fn gh247_seek_flush_line_is_wired() {
        let src = include_str!("unified.rs");
        let production = src.split("\n#[cfg(test)]\nmod ").next().expect("production part");
        assert_eq!(
            production
                .matches("log::log!(seek_flush_level(dropped), \"{}\", seek_flush_line(my_relay_gen, new_gen, dropped));")
                .count(),
            1,
            "the relay loop logs the flush through seek_flush_level and seek_flush_line"
        );
        assert_eq!(
            production.matches("/stream: seek flush relay_gen=").count(),
            1,
            "the format lives in seek_flush_line only"
        );
    }
}

// -------------------------------------------------------------------------
// 101.1-03 (D-01, D-02, D-13): the pause top-up at the resume
// -------------------------------------------------------------------------
//
// Real-time tests with wide margins, like the burst credit tests above. The credit of a session
// start puts the sink up to 2.2 s ahead of wall time at once, so a few pages / packets written
// back to back stand for "the sink is about 1 s ahead"; a pause flag, stop() and start() then
// stand for an app or LMS pause and the resume that follows it.

#[cfg(test)]
mod sink_pause_topup_tests {
    use super::sink_test_support::*;
    use super::*;
    use crate::connect::test_events::track_changed_event;

    const SERIAL: u32 = 0x6601;
    const STEP: i64 = 8820; // 200 ms
    const TRACK: &str = "4uLU6hMCjMI75M1A2tKUQC";
    const OTHER: &str = "7ouMYWpwJ422jRcDASZB7P";
    const CAP: u64 = BURST_CREDIT_FRAMES;

    fn uri(id: &str) -> librespot_core::SpotifyUri {
        librespot_core::SpotifyUri::from_uri(&format!("spotify:track:{id}")).unwrap()
    }

    fn paused() -> PlayerEvent {
        PlayerEvent::Paused { play_request_id: 1, track_id: uri(TRACK), position_ms: 0 }
    }

    /// What the dispatcher does on PlayerEvent::Paused.
    fn pause(r: &Rig) {
        let mut cur = Some(TRACK.to_string());
        advance_connect_track_generation(&paused(), &mut cur, &r.track_gen, &r.skip_mark);
    }

    /// An app or LMS pause and the resume right after it: the flag, stop(), start().
    fn pause_and_resume(r: &mut Rig) {
        pause(r);
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
    }

    /// OGG sink, session-start credit granted (arm), header + `pages` audio pages written back to
    /// back: with 6 pages the timeline is 5 * STEP = 44100 frames (1 s ahead of wall time).
    fn ogg_ahead(pages: i64) -> Rig {
        let mut r = rig(256, 0, true);
        r.burst.arm();
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30));
        for k in 1..=pages {
            write_raw(&mut r.sink, ogg_page(STEP * k, SERIAL, 30));
        }
        r
    }

    fn pcm_packet(r: &mut Rig) {
        let mut conv = Converter::new(None);
        let samples = vec![0.0f64; 2205 * NUM_CHANNELS as usize];
        r.sink.write(AudioPacket::Samples(samples), &mut conv).unwrap();
    }

    /// PCM sink, session-start credit granted (arm), `packets` packets of 2205 frames written back
    /// to back: with 20 packets the timeline is 44100 frames (1 s ahead of wall time).
    fn pcm_ahead(packets: usize) -> Rig {
        let mut r = rig(256, 0, false);
        r.burst.arm();
        r.sink.start().unwrap();
        for _ in 0..packets {
            pcm_packet(&mut r);
        }
        r
    }

    fn resume_page(r: &mut Rig, k: i64) {
        write_raw(&mut r.sink, ogg_page(STEP * k, SERIAL, 30));
    }

    fn line(r: &Rig) -> String {
        r.sink.last_resume_line.clone().expect("a resume line was written")
    }

    fn held_plus_credit(r: &Rig) -> u64 {
        r.sink.lead_carry_frames + r.sink.credit_frames + r.sink.refund_frames
    }

    #[test]
    fn pause_topup_resume_topup_table() {
        assert_eq!(resume_topup(0, 0, 0), (0, CAP));
        assert_eq!(resume_topup(CAP, 13_230, 0), (CAP - 13_230, 13_230));
        assert_eq!(resume_topup(2 * CAP, 0, 0), (2 * CAP, 0));
        assert_eq!(resume_topup(CAP, 13_230, 4_410), (CAP - 13_230, 8_820));
        assert_eq!(resume_topup(0, 0, CAP), (0, 0));
        // the drain floors the held lead at zero
        assert_eq!(resume_topup(1_000, 13_230, 0), (0, CAP));
    }

    #[test]
    fn pause_topup_resume_topup_never_exceeds_the_cap() {
        let grid = [0u64, 1, 4_410, 13_230, 44_100, CAP - 1, CAP, CAP + 1, 2 * CAP];
        for &b in &grid {
            for &d in &grid {
                for &f in &grid {
                    let (held, topup) = resume_topup(b, d, f);
                    assert_eq!(held, b.saturating_sub(d), "held for b={b} d={d} f={f}");
                    if topup > 0 {
                        assert_eq!(held + topup + f, CAP, "a granted top-up fills to the cap: b={b} d={d} f={f}");
                    }
                    if held + f >= CAP {
                        assert_eq!(topup, 0, "no top-up on a full lead: b={b} d={d} f={f}");
                    }
                }
            }
        }
    }

    #[test]
    fn pause_topup_resume_line_texts() {
        let granted = resume_line(Some(67_240), "topup", Some(CAP), Some(80_000), ResumeLag::Charged(0));
        assert_eq!(
            granted,
            "[spoton/unified] resume: credit=67240 frames (1524ms) reason=topup lead=2232ms lead_at_stop=1814ms drain_est=290ms lag=0ms"
        );
        let unknown = resume_line(None, "no_model", None, None, ResumeLag::NoStamp);
        assert_eq!(
            unknown,
            "[spoton/unified] resume: credit=none reason=no_model lead=unknown lead_at_stop=unknown drain_est=290ms lag=none"
        );
        let cap = resume_line(None, "cap", Some(CAP), Some(100_000), ResumeLag::NoStamp);
        assert_eq!(
            cap,
            "[spoton/unified] resume: credit=none reason=cap lead=2232ms lead_at_stop=2267ms drain_est=290ms lag=none"
        );
        for l in [&granted, &unknown, &cap] {
            assert!(!l.contains('\u{2014}') && !l.contains('\u{2013}'), "no em or en dash: {l}");
        }
    }

    /// OGG-driven: `frames_consumed` never advances on the passthrough path, the lead has to be
    /// read from the OGG pacing timeline. A sink 1 s ahead keeps at least 1 s minus the drain
    /// minus 4410 frames of slack as the held lead.
    #[test]
    fn pause_topup_ogg_lead_from_ogg_timeline() {
        let mut r = ogg_ahead(6);
        assert_eq!(r.sink.frames_consumed, 0, "the OGG path never advances frames_consumed");
        pause_and_resume(&mut r);
        resume_page(&mut r, 20);
        let floor = 44_100 - RESUME_DRAIN_EST_FRAMES - 4_410;
        assert!(
            r.sink.lead_carry_frames >= floor && r.sink.lead_carry_frames > 0,
            "held lead {} below {floor}: the OGG timeline was not read",
            r.sink.lead_carry_frames
        );
        assert!(r.sink.credit_frames > 0, "a top-up was granted");
        assert!(held_plus_credit(&r) <= CAP, "held + credit + refund {} above the cap", held_plus_credit(&r));
    }

    /// PCM-driven twin through the Samples path.
    #[test]
    fn pause_topup_pcm_lead_from_frames_consumed() {
        let mut r = pcm_ahead(20);
        pause_and_resume(&mut r);
        pcm_packet(&mut r);
        let floor = 44_100 - RESUME_DRAIN_EST_FRAMES - 4_410;
        assert!(
            r.sink.lead_carry_frames >= floor && r.sink.lead_carry_frames > 0,
            "held lead {} below {floor}",
            r.sink.lead_carry_frames
        );
        assert!(r.sink.credit_frames > 0, "a top-up was granted");
        assert!(held_plus_credit(&r) <= CAP, "held + credit + refund {} above the cap", held_plus_credit(&r));
    }

    /// A refund reported after start() and before the first write is applied first inside the
    /// grant: it counts against the cap, so the top-up shrinks by it.
    #[test]
    fn pause_topup_pending_refund_shrinks_topup() {
        let mut r = ogg_ahead(6);
        pause_and_resume(&mut r);
        r.burst.add_skip_refund(1, STEP as u64);
        resume_page(&mut r, 20);
        let held = r.sink.lead_carry_frames;
        assert!(held > 0);
        assert_eq!(r.sink.refund_frames, STEP as u64, "the refund itself is unchanged");
        assert_eq!(r.sink.credit_frames, CAP - held - STEP as u64, "the top-up gives way to the refund");
        assert!(held_plus_credit(&r) <= CAP);
    }

    /// A refund applied on a later write while the top-up is active trims the top-up; the refund
    /// stays as it is.
    #[test]
    fn pause_topup_later_refund_trims_topup() {
        let mut r = ogg_ahead(6);
        pause_and_resume(&mut r);
        resume_page(&mut r, 20);
        let held = r.sink.lead_carry_frames;
        assert_eq!(r.sink.credit_frames, CAP - held, "the top-up fills to the cap");
        r.burst.add_skip_refund(1, STEP as u64);
        resume_page(&mut r, 21);
        assert_eq!(r.sink.refund_frames, STEP as u64, "the refund itself is unchanged");
        assert_eq!(r.sink.credit_frames, CAP - held - STEP as u64, "the top-up was trimmed");
        assert_eq!(held_plus_credit(&r), CAP);
    }

    /// RESEARCH Finding 1: after a pause the resume tops the lead up, so 400 ms of audio go out in
    /// well under 400 ms, and the D-13 line names the top-up.
    #[test]
    fn pause_topup_resume_after_known_lead() {
        let mut r = ogg_ahead(6);
        pause_and_resume(&mut r);
        let t = Instant::now();
        resume_page(&mut r, 20);
        resume_page(&mut r, 21);
        resume_page(&mut r, 22);
        let took = t.elapsed();
        assert!(took < Duration::from_millis(150), "the resume took {took:?} for 400 ms of audio, no top-up");
        let l = line(&r);
        assert!(l.starts_with("[spoton/unified] resume: credit="), "got {l}");
        assert!(l.contains(" reason=topup "), "got {l}");
        assert!(l.contains(" lead=2232ms "), "a granted top-up fills to the cap: {l}");
        assert!(l.ends_with(" drain_est=290ms lag=none"), "got {l}");
    }

    /// Guard (replaces no_credit_on_resume): a resume without a pause flag stays at 1x.
    #[test]
    fn pause_topup_no_credit_without_pause_flag() {
        let mut r = ogg_ahead(3);
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
        let t = Instant::now();
        resume_page(&mut r, 20); // offset capture
        resume_page(&mut r, 21); // 200 ms later
        resume_page(&mut r, 22); // 400 ms later
        let took = t.elapsed();
        assert!(took >= Duration::from_millis(380), "the resume took {took:?} for 400 ms of audio, a credit leaked");
        assert_eq!(r.sink.credit_frames, 0);
        let l = line(&r);
        assert!(l.contains("credit=none reason=no_pause "), "got {l}");
    }

    /// The flag but no grant since the session start: the lead is unknown, nothing is granted.
    #[test]
    fn pause_topup_no_model_stays_one_x() {
        let mut r = rig(256, 0, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30));
        for k in 1..=3 {
            resume_page(&mut r, k);
        }
        pause_and_resume(&mut r);
        let t = Instant::now();
        resume_page(&mut r, 20);
        resume_page(&mut r, 21);
        resume_page(&mut r, 22);
        let took = t.elapsed();
        assert!(took >= Duration::from_millis(380), "an unknown lead got a credit: {took:?}");
        assert_eq!(r.sink.credit_frames, 0);
        let l = line(&r);
        assert!(l.contains("credit=none reason=no_model lead=unknown lead_at_stop=unknown "), "got {l}");
    }

    /// A relay start that comes with the resume (the arm) wins over the top-up: the fresh credit
    /// stands alone, so the total lead is never above a session start's.
    #[test]
    fn pause_topup_consumed_arm_wins() {
        let mut r = ogg_ahead(6);
        pause_and_resume(&mut r);
        r.burst.arm();
        resume_page(&mut r, 20);
        assert_eq!(r.sink.credit_frames, CAP, "the arm's fresh credit");
        assert!(r.sink.topup_held.is_none(), "no top-up beside the arm's credit");
        assert_eq!(r.sink.lead_carry_frames, 0, "a new /stream flushed the player: nothing is held");
        assert!(held_plus_credit(&r) <= CAP);
        assert!(r.burst.fresh_credit_granted(), "the arm's own credit still tells the relay");
        let l = line(&r);
        assert!(l.contains("credit=none reason=arm "), "got {l}");
    }

    /// A top-up is no relay start: it never tells the relay "fresh credit granted".
    #[test]
    fn pause_topup_never_notes_a_fresh_credit() {
        let mut r = ogg_ahead(6);
        r.burst.arm();
        let _ = r.burst.take(BURST_ARM_MAX_AGE); // clears fresh_granted, leaves no arm
        assert!(!r.burst.fresh_credit_granted());
        pause_and_resume(&mut r);
        resume_page(&mut r, 20);
        assert!(r.sink.credit_frames > 0, "a top-up was granted");
        assert!(!r.burst.fresh_credit_granted(), "a top-up called note_fresh_credit");
    }

    /// check 2 INFO 1: a stop() before the first write reads the lead the player still holds, so
    /// the next resume does not grant the full cap on top of it.
    #[test]
    fn pause_topup_stop_before_first_write_keeps_lead() {
        let mut r = ogg_ahead(12); // 11 * STEP = 97020 frames ahead (2.2 s)
        pause_and_resume(&mut r); // the first resume gets no write
        std::thread::sleep(Duration::from_millis(50));
        pause_and_resume(&mut r);
        resume_page(&mut r, 20);
        let held = r.sink.lead_carry_frames;
        let floor = 88_200 - 2 * RESUME_DRAIN_EST_FRAMES - 4_410;
        assert!(held >= floor && held > 0, "second resume held {held}, below {floor}: the lead was lost at start()");
        assert!(r.sink.credit_frames < CAP, "credit {} is the full cap on top of a held lead", r.sink.credit_frames);
        assert!(held_plus_credit(&r) <= CAP);
    }

    /// A mid-track relay restart (the new GET flushes what the model counted) leaves the lead
    /// unknown: the next pause resume grants nothing.
    #[test]
    fn pause_topup_mid_track_restart_leaves_the_lead_unknown() {
        let mut r = rig(256, 0, true);
        r.sink.burst_fresh_window = Duration::from_millis(100);
        r.burst.arm();
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30));
        for k in 1..=3 {
            resume_page(&mut r, k);
        }
        std::thread::sleep(Duration::from_millis(150)); // the timeline is older than the window
        r.burst.arm(); // mid-track relay restart
        resume_page(&mut r, 4);
        r.sink.burst_fresh_window = BURST_FRESH_WINDOW;
        pause_and_resume(&mut r);
        resume_page(&mut r, 20);
        assert_eq!(r.sink.credit_frames, 0, "an unknown lead got a credit");
        let l = line(&r);
        assert!(l.contains("credit=none reason=no_model "), "got {l}");
    }

    #[test]
    fn pause_topup_flag_set_by_paused_and_taken_by_start() {
        let mut r = ogg_ahead(3);
        assert!(!r.skip_mark.pause.load(Ordering::Acquire));
        pause(&r);
        assert!(r.skip_mark.pause.load(Ordering::Acquire), "Paused sets the flag");
        r.sink.stop().unwrap();
        assert!(r.skip_mark.pause.load(Ordering::Acquire), "stop() leaves it for start()");
        r.sink.start().unwrap();
        assert!(!r.skip_mark.pause.load(Ordering::Acquire), "start() takes it");
    }

    #[test]
    fn pause_topup_flag_cleared_by_stopped_and_session_disconnect() {
        let mark = SkipMark::default();
        let track_gen = AtomicU64::new(0);
        let mut cur = Some(TRACK.to_string());
        advance_connect_track_generation(&paused(), &mut cur, &track_gen, &mark);
        assert!(mark.pause.load(Ordering::Acquire));
        let stopped = PlayerEvent::Stopped { play_request_id: 1, track_id: uri(TRACK) };
        advance_connect_track_generation(&stopped, &mut cur, &track_gen, &mark);
        assert!(!mark.pause.load(Ordering::Acquire), "Stopped clears the flag");
        advance_connect_track_generation(&paused(), &mut cur, &track_gen, &mark);
        assert!(mark.pause.load(Ordering::Acquire));
        let gone = PlayerEvent::SessionDisconnected { connection_id: "c".into(), user_name: "u".into() };
        advance_connect_track_generation(&gone, &mut cur, &track_gen, &mark);
        assert!(!mark.pause.load(Ordering::Acquire), "SessionDisconnected clears the flag");
    }

    /// Playing precedes start(), so it must not clear the flag; a Seeked and a TrackChanged to the
    /// same id keep it; a TrackChanged to another id clears it.
    #[test]
    fn pause_topup_flag_survives_playing_seeked_and_same_track_only() {
        let mark = SkipMark::default();
        let track_gen = AtomicU64::new(0);
        let mut cur = Some(TRACK.to_string());
        advance_connect_track_generation(&paused(), &mut cur, &track_gen, &mark);
        let playing = PlayerEvent::Playing { play_request_id: 1, track_id: uri(TRACK), position_ms: 0 };
        advance_connect_track_generation(&playing, &mut cur, &track_gen, &mark);
        assert!(mark.pause.load(Ordering::Acquire), "Playing must not clear the flag");
        let seeked = PlayerEvent::Seeked { play_request_id: 1, track_id: uri(TRACK), position_ms: 0 };
        advance_connect_track_generation(&seeked, &mut cur, &track_gen, &mark);
        assert!(mark.pause.load(Ordering::Acquire), "a Seeked must not clear the flag");
        advance_connect_track_generation(&track_changed_event(TRACK), &mut cur, &track_gen, &mark);
        assert!(mark.pause.load(Ordering::Acquire), "a TrackChanged to the same id must not clear the flag");
        advance_connect_track_generation(&track_changed_event(OTHER), &mut cur, &track_gen, &mark);
        assert!(!mark.pause.load(Ordering::Acquire), "a TrackChanged to another id clears the flag");
    }

    // ---- Task 2: D-13 lead fields, held-arm retry, the lead after a skip credit ----

    const S1: u32 = 0x6602;

    fn lead_ms_of(line: &str) -> u64 {
        let tail = line.split(" lead=").nth(1).expect("a lead field");
        tail.split("ms").next().unwrap().parse().expect("lead in ms")
    }

    /// The track generation line ends with the lead and `credit=none`; the text before is unchanged.
    #[test]
    fn d13_lead_track_generation_line_suffix() {
        let known = track_generation_line(1, 2, 500, 65_536, 4_096, Some(CAP), None);
        assert_eq!(
            known,
            "[spoton/unified] Connect track generation 1 -> 2 mono_ms=500 old_track_bytes=65536 dropped_bytes=4096 lead=2232ms credit=none"
        );
        let unknown = track_generation_line(1, 2, 500, 0, 0, None, None);
        assert!(unknown.ends_with(" dropped_bytes=0 lead=unknown credit=none"), "got {unknown}");
        assert!(!known.contains('\u{2014}') && !known.contains('\u{2013}'));
    }

    /// The OGG serial change line reads the OGG pacing timeline: a sink about 1 s ahead of wall
    /// time with a known model reports about 1000 ms, not 0.
    #[test]
    fn d13_lead_ogg_serial_change_reads_ogg_timeline() {
        let mut r = ogg_ahead(6);
        write_raw(&mut r.sink, ogg_page(0, S1, 30)); // the next track's headers: a serial change
        let l = r.sink.last_serial_change_line.clone().expect("the serial change line");
        assert!(l.contains("continuing rate-limiter timeline lead="), "got {l}");
        assert!(l.ends_with("ms credit=none"), "got {l}");
        let ms = lead_ms_of(&l);
        assert!((900..=1000).contains(&ms), "lead {ms} ms, expected about 1000 ms (read from frames_consumed?): {l}");
    }

    /// No grant since the session start: the lead is unknown and says so.
    #[test]
    fn d13_lead_ogg_serial_change_unknown_model() {
        let mut r = rig(256, 0, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30));
        for k in 1..=3 {
            resume_page(&mut r, k);
        }
        write_raw(&mut r.sink, ogg_page(0, S1, 30));
        let l = r.sink.last_serial_change_line.clone().expect("the serial change line");
        assert!(l.ends_with("continuing rate-limiter timeline lead=unknown credit=none"), "got {l}");
    }

    /// A skip credit re-bases the sink: the lead the flushed player holds is the cap after the
    /// skip burst, not the pre-skip sink lead plus the cap; a second pause then tops up by the
    /// drain only.
    #[test]
    fn d13_lead_after_skip_credit_reads_cap() {
        let mut r = ogg_ahead(12); // the sink is 2.2 s ahead of wall time on SERIAL
        let mark = SkipMark::default();
        let now = Instant::now();
        let _gen = mark.arm(SERIAL, now);
        relay_start_arm(&r.burst, mark.active(now), true);
        resume_page(&mut r, 13); // the in-flight page of the pre-skip serial (held)
        write_raw(&mut r.sink, ogg_page(0, S1, 30)); // the new serial's headers
        for k in 1..=12 {
            write_raw(&mut r.sink, ogg_page(STEP * k, S1, 30)); // the skip burst
        }
        let lead = r.sink.current_lead().expect("a known lead after a skip credit");
        assert!(
            lead.abs_diff(CAP) <= 4_410,
            "the lead after the skip burst reads {lead}, expected the cap {CAP} within 4410"
        );
        pause(&r);
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(STEP * 20, S1, 30));
        let topup = r.sink.credit_frames;
        assert!(
            topup.abs_diff(RESUME_DRAIN_EST_FRAMES) <= 4_410,
            "the second resume topped up {topup}, expected the drain {RESUME_DRAIN_EST_FRAMES} within 4410"
        );
        assert!(held_plus_credit(&r) <= CAP, "held + credit + refund {} above the cap", held_plus_credit(&r));
    }

    /// Pitfall 5: a resume whose first write is held by a pre-skip serial gets its top-up at the
    /// first non-held write inside BURST_FRESH_WINDOW of start().
    #[test]
    fn pause_topup_held_arm_then_topup_within_window() {
        let mut r = ogg_ahead(6);
        pause_and_resume(&mut r);
        let old = Instant::now().checked_sub(Duration::from_secs(4)).expect("clock");
        r.burst.arm_skip_at(1, SERIAL, old); // past the hold: the first write drops it
        resume_page(&mut r, 20); // held (the arm is dropped by this write)
        assert_eq!(r.sink.credit_frames, 0, "no top-up while the write is held");
        assert!(r.sink.last_resume_line.is_none(), "no line while the decision is open");
        resume_page(&mut r, 21); // the first non-held write
        assert!(r.sink.credit_frames > 0, "the top-up came at the first non-held write");
        assert!(held_plus_credit(&r) <= CAP);
        let l = line(&r);
        assert!(l.contains(" reason=topup "), "got {l}");
    }

    /// Pitfall 5: held past BURST_FRESH_WINDOW after start() there is no top-up, and the line
    /// says why (reason=held) once.
    #[test]
    fn pause_topup_held_arm_past_window_gets_none() {
        let mut r = ogg_ahead(6);
        r.sink.burst_fresh_window = Duration::from_millis(50);
        pause_and_resume(&mut r);
        r.burst.arm_skip_at(1, SERIAL, Instant::now()); // a young arm: every write stays held
        std::thread::sleep(Duration::from_millis(80));
        resume_page(&mut r, 20);
        assert_eq!(r.sink.credit_frames, 0, "no top-up after the window");
        let l = line(&r);
        assert!(l.contains("credit=none reason=held "), "got {l}");
        resume_page(&mut r, 21);
        assert_eq!(r.sink.credit_frames, 0);
        assert_eq!(line(&r), l, "the line is written once");
    }
}

// -------------------------------------------------------------------------
// 101.1-04: canonical Playing id (GH #252, D-05, D-14b)
// -------------------------------------------------------------------------

#[cfg(test)]
mod canonical_id_tests {
    use super::*;
    use crate::connect::test_events::track_changed_event;
    use librespot_core::SpotifyUri;
    use std::sync::Mutex;
    use tokio::io::AsyncReadExt;

    /// #252 trace: the loaded file and the Spirc queue id of the takeover.
    const LOADED: &str = "080uMDrVcsaKZSyOGIWOdd";
    const SPIRC: &str = "71DxDMbFXRvGAmHE0IbCvx";
    /// 88-03 shape (rig track A): requested `4uLU6`, loaded `0yNtt`.
    const A_REQ: &str = "4uLU6hMCjMI75M1A2tKUQC";
    const A_LOADED: &str = "0yNttAVwMr39qyODHNIkrY";
    /// Control title with one id.
    const B: &str = "3n3Ppam7vgaVa1iaRUc9Lp";

    fn uri(id: &str) -> SpotifyUri {
        SpotifyUri::from_uri(&format!("spotify:track:{id}")).expect("valid track uri")
    }
    fn loading(id: &str) -> PlayerEvent {
        PlayerEvent::Loading { play_request_id: 1, track_id: uri(id), position_ms: 0 }
    }
    fn playing(id: &str) -> PlayerEvent {
        PlayerEvent::Playing { play_request_id: 1, track_id: uri(id), position_ms: 1000 }
    }
    fn paused(id: &str) -> PlayerEvent {
        PlayerEvent::Paused { play_request_id: 1, track_id: uri(id), position_ms: 1000 }
    }
    fn playing_id(e: &PlayerEvent) -> String {
        match e {
            PlayerEvent::Playing { track_id, .. } => track_id.to_id(),
            other => panic!("not a Playing: {other:?}"),
        }
    }

    /// A loopback "LMS" (as in connect.rs, whose copy is private to its test module): records
    /// `<cmd> <p1> <p2>` per notify in arrival order.
    struct FakeLms {
        seen: Arc<Mutex<Vec<String>>>,
    }

    impl FakeLms {
        async fn start() -> (Self, String) {
            let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
            let addr = listener.local_addr().expect("addr").to_string();
            let seen = Arc::new(Mutex::new(Vec::new()));
            let seen_task = Arc::clone(&seen);
            tokio::spawn(async move {
                loop {
                    let (mut sock, _) = match listener.accept().await {
                        Ok(c) => c,
                        Err(_) => return,
                    };
                    let mut raw = Vec::new();
                    if sock.read_to_end(&mut raw).await.is_err() {
                        continue;
                    }
                    let text = String::from_utf8_lossy(&raw).into_owned();
                    let body = text.split("\r\n\r\n").nth(1).unwrap_or("");
                    let v: serde_json::Value = serde_json::from_str(body).expect("notify body is JSON");
                    let params = v["params"][1].as_array().expect("params array");
                    let line = params[1..]
                        .iter()
                        .map(|p| p.as_str().unwrap_or("?").to_owned())
                        .collect::<Vec<_>>()
                        .join(" ");
                    seen_task.lock().unwrap().push(line);
                }
            });
            (Self { seen }, addr)
        }

        async fn drain(&self, lms: &LMS) -> Vec<String> {
            lms.notify("sentinel", "", "", "").await;
            for _ in 0..200 {
                {
                    let seen = self.seen.lock().unwrap();
                    if seen.last().map(String::as_str) == Some("sentinel") {
                        let mut out = seen.clone();
                        out.pop();
                        return out;
                    }
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            panic!("fake LMS never saw the sentinel: {:?}", self.seen.lock().unwrap());
        }
    }

    /// One pass of the dispatcher core in the order of the loops: the canonicaliser right after
    /// the generation call, then the takeover gate, then the LMS side.
    async fn dispatch(
        canon: &mut LoadedId,
        lms: &LMS,
        cursor: &mut Option<String>,
        event: PlayerEvent,
        recovering: bool,
    ) -> Vec<String> {
        let mut logs = Vec::new();
        if let Some(line) = canon.observe(&event) {
            logs.push(line);
        }
        if recovering {
            canon.adopt_takeover(&event);
        }
        let event = canon.canonical_event(event);
        if suppress_takeover_announce(event_kind(&event), recovering, None, Instant::now(), cursor.is_some()) {
            return logs;
        }
        let restart = same_file_restart_allowed(canon.same_file_restart().is_some(), false, recovering, false, cursor.is_some());
        if restart {
            lms.handle_same_file_restart(&event, cursor).await;
        } else {
            lms.handle_dispatched_event(&event, false, cursor).await;
        }
        logs
    }

    /// D-05: the Playing of the Spirc id carries the loaded id.
    #[test]
    fn canonical_playing_id_takes_the_loaded_id() {
        let loaded = uri(LOADED);
        assert_eq!(canonical_playing_id(Some(&loaded), &uri(SPIRC)).to_id(), LOADED);
        assert_eq!(canonical_playing_id(Some(&loaded), &uri(LOADED)).to_id(), LOADED);
    }

    /// With no TrackChanged seen the Playing keeps its own id.
    #[test]
    fn canonical_playing_id_keeps_its_own_without_a_loaded_id() {
        assert_eq!(canonical_playing_id(None, &uri(SPIRC)).to_id(), SPIRC);
        let canon = LoadedId::default();
        assert_eq!(playing_id(&canon.canonical_event(playing(SPIRC))), SPIRC);
    }

    /// TrackChanged(080uMD) then Playing(71DxDM): the forwarded Playing carries 080uMD; a control
    /// title (TrackChanged(B), Playing(B)) is unchanged and writes no link line.
    #[test]
    fn canonical_event_rewrites_a_playing_and_leaves_a_control_title_alone() {
        let mut canon = LoadedId::default();
        assert_eq!(canon.observe(&loading(SPIRC)), None);
        canon.observe(&track_changed_event(LOADED));
        assert_eq!(canon.loaded_id().as_deref(), Some(LOADED));
        assert_eq!(playing_id(&canon.canonical_event(playing(SPIRC))), LOADED);
        let mut ctl = LoadedId::default();
        assert_eq!(ctl.observe(&loading(B)), None);
        assert_eq!(ctl.observe(&track_changed_event(B)), None, "one id: no link line");
        assert_eq!(playing_id(&ctl.canonical_event(playing(B))), B);
    }

    /// Every event but a Playing is forwarded unchanged (a Paused of the Spirc id included).
    #[test]
    fn canonical_event_leaves_every_other_event_unchanged() {
        let mut canon = LoadedId::default();
        canon.observe(&track_changed_event(LOADED));
        for event in [paused(SPIRC), loading(SPIRC), track_changed_event(B)] {
            let want = format!("{event:?}");
            assert_eq!(format!("{:?}", canon.canonical_event(event)), want);
        }
    }

    /// D-14(b): the line text, written once for Loading(4uLU6) + TrackChanged(0yNtt), not for one
    /// id, not for a TrackChanged with no Loading before it (a preloaded Next).
    #[test]
    fn canonical_relink_line_once_per_load() {
        assert_eq!(
            relink_line(A_REQ, A_LOADED),
            format!("[spoton/unified] relink: requested={A_REQ} loaded={A_LOADED} (linked)")
        );
        let mut canon = LoadedId::default();
        assert_eq!(canon.observe(&loading(A_REQ)), None, "a Loading alone writes nothing");
        assert_eq!(canon.observe(&track_changed_event(A_LOADED)), Some(relink_line(A_REQ, A_LOADED)));
        assert_eq!(canon.observe(&track_changed_event(A_LOADED)), None, "once per load");
        assert_eq!(canon.observe(&track_changed_event(B)), None, "no Loading before it (preloaded Next)");
        assert_eq!(canon.observe(&loading(B)), None);
        assert_eq!(canon.observe(&track_changed_event(B)), None, "one id");
    }

    /// 88-03 shape (RS18): Loading(4uLU6) TrackChanged(0yNtt) Playing(4uLU6): the LMS side gets
    /// `start 0yNtt` and no `change`; the link line is written.
    #[tokio::test]
    async fn canonical_relinked_start_sends_start_on_the_loaded_id_and_no_change() {
        let (fake, addr) = FakeLms::start().await;
        let lms = LMS::new(Some(addr), Some("aa:bb:cc:dd:ee:ff".into()), None, None);
        let (mut canon, mut cursor) = (LoadedId::default(), None);
        let mut logs = Vec::new();
        for e in [loading(A_REQ), track_changed_event(A_LOADED), playing(A_REQ)] {
            logs.extend(dispatch(&mut canon, &lms, &mut cursor, e, false).await);
        }
        let sent = fake.drain(&lms).await;
        assert!(sent.iter().any(|l| l == &format!("start {A_LOADED} 0 1")), "{sent:?}");
        assert!(!sent.iter().any(|l| l.starts_with("change ")), "{sent:?}");
        assert!(!sent.iter().any(|l| l.contains(A_REQ)), "the Spirc id never reaches LMS: {sent:?}");
        assert_eq!(logs, vec![relink_line(A_REQ, A_LOADED)]);
        assert_eq!(cursor.as_deref(), Some(A_LOADED));
    }

    /// #252 unit-forced takeover (D-11 route): transfer Loading(080uMD) TrackChanged(080uMD)
    /// Playing(080uMD); cut; recovery; takeover Loading(71DxDM) TrackChanged(080uMD, held back by
    /// `suppress_takeover_announce`) Playing(71DxDM): zero `change`, the cursor stays 080uMD.
    #[tokio::test]
    async fn canonical_takeover_after_a_cut_sends_no_change() {
        let (fake, addr) = FakeLms::start().await;
        let lms = LMS::new(Some(addr), Some("aa:bb:cc:dd:ee:ff".into()), None, None);
        let (mut canon, mut cursor) = (LoadedId::default(), None);
        for e in [loading(LOADED), track_changed_event(LOADED), playing(LOADED)] {
            dispatch(&mut canon, &lms, &mut cursor, e, false).await;
        }
        assert_eq!(cursor.as_deref(), Some(LOADED));
        // the takeover: recovering, so the TrackChanged is held back, and it must still count
        for e in [loading(SPIRC), track_changed_event(LOADED), playing(SPIRC)] {
            dispatch(&mut canon, &lms, &mut cursor, e, true).await;
        }
        let sent = fake.drain(&lms).await;
        assert!(!sent.iter().any(|l| l.starts_with("change ")), "{sent:?}");
        assert!(!sent.iter().any(|l| l.contains(SPIRC)), "the Spirc id never reaches LMS: {sent:?}");
        assert_eq!(cursor.as_deref(), Some(LOADED));
    }

    /// A1-WR-07 (101.1-07, user decision fix now): two adjacent queue entries Q1, Q2 that resolve to the SAME
    /// file F. The advance to Q2 is TrackChanged(F) (equal to the cursor) and Playing(Q2), which the
    /// canonicaliser rewrites to F; LMS got neither `change` nor `seek`, its clock ran on past the duration.
    /// The change to another ENTRY of the same file is a restart of the title: LMS gets `change F F`.
    #[tokio::test]
    async fn a1_wr_07_a_queue_advance_to_an_entry_of_the_same_file_is_a_change() {
        let (fake, addr) = FakeLms::start().await;
        let lms = LMS::new(Some(addr), Some("aa:bb:cc:dd:ee:ff".into()), None, None);
        let (mut canon, mut cursor) = (LoadedId::default(), None);
        for e in [loading(A_REQ), track_changed_event(LOADED), playing(A_REQ),
                  loading(SPIRC), track_changed_event(LOADED), playing(SPIRC)] {
            dispatch(&mut canon, &lms, &mut cursor, e, false).await;
        }
        let sent = fake.drain(&lms).await;
        assert!(sent.iter().any(|l| l == &format!("change {LOADED} {LOADED}")), "LMS must hear a change: {sent:?}");
        assert!(!sent.iter().any(|l| l.contains(SPIRC) || l.contains(A_REQ)), "no queue id reaches LMS: {sent:?}");
        assert_eq!(cursor.as_deref(), Some(LOADED));
    }

    /// The D-05 canonicaliser stays: a Playing of the SAME entry (resume after a pause, a seek, a buffer
    /// re-emit) is not a restart, however often it comes.
    #[tokio::test]
    async fn a1_wr_07_a_playing_of_the_same_entry_stays_a_no_op() {
        let (fake, addr) = FakeLms::start().await;
        let lms = LMS::new(Some(addr), Some("aa:bb:cc:dd:ee:ff".into()), None, None);
        let (mut canon, mut cursor) = (LoadedId::default(), None);
        for e in [loading(A_REQ), track_changed_event(LOADED), playing(A_REQ), playing(A_REQ), paused(A_REQ), playing(A_REQ)] {
            dispatch(&mut canon, &lms, &mut cursor, e, false).await;
        }
        let sent = fake.drain(&lms).await;
        assert!(!sent.iter().any(|l| l.starts_with("change ")), "the same entry is no change: {sent:?}");
    }


    /// RR2-WR-01 (101.1-07 round 3, the reviewer's probe) P1: #252 shape, the session is PAUSED when the connection is lost. The takeover loads the
    /// entry paused under its Spirc id (no Playing inside the recovery or its settle window). The user
    /// resumes after the window.
    #[tokio::test]
    async fn rr2_wr_01_p1_paused_takeover_then_resume_after_the_settle_window() {
        let (fake, addr) = FakeLms::start().await;
        let lms = LMS::new(Some(addr), Some("aa:bb:cc:dd:ee:ff".into()), None, None);
        let (mut canon, mut cursor) = (LoadedId::default(), None);
        for e in [loading(LOADED), track_changed_event(LOADED), playing(LOADED), paused(LOADED)] {
            dispatch(&mut canon, &lms, &mut cursor, e, false).await;
        }
        // recovery: TrackChanged is held back, the takeover's Paused never reaches LMS
        // (suppress_for_recovery / suppress_after_recovery); both are observed before the gates.
        dispatch(&mut canon, &lms, &mut cursor, loading(SPIRC), true).await;
        dispatch(&mut canon, &lms, &mut cursor, track_changed_event(LOADED), true).await;
        dispatch(&mut canon, &lms, &mut cursor, paused(SPIRC), true).await;
        // recovery over, settle window over: the user presses play
        dispatch(&mut canon, &lms, &mut cursor, playing(SPIRC), false).await;
        let sent = fake.drain(&lms).await;
        assert!(!sent.iter().any(|l| l.starts_with("change ")), "a resume of the same entry is no change: {sent:?}");
    }

    /// RR2-WR-01 (101.1-07 round 3, the reviewer's probe) P1b: the same with the fork's same-file path (no Loading at the takeover).
    #[tokio::test]
    async fn rr2_wr_01_p1b_paused_takeover_same_file_path_then_resume() {
        let (fake, addr) = FakeLms::start().await;
        let lms = LMS::new(Some(addr), Some("aa:bb:cc:dd:ee:ff".into()), None, None);
        let (mut canon, mut cursor) = (LoadedId::default(), None);
        for e in [loading(LOADED), track_changed_event(LOADED), playing(LOADED), paused(LOADED)] {
            dispatch(&mut canon, &lms, &mut cursor, e, false).await;
        }
        dispatch(&mut canon, &lms, &mut cursor, track_changed_event(LOADED), true).await;
        dispatch(&mut canon, &lms, &mut cursor, paused(SPIRC), true).await;
        dispatch(&mut canon, &lms, &mut cursor, playing(SPIRC), false).await;
        let sent = fake.drain(&lms).await;
        assert!(!sent.iter().any(|l| l.starts_with("change ")), "a resume of the same entry is no change: {sent:?}");
    }

    /// RR2-WR-01 (101.1-07 round 3, the reviewer's probe) P1c (control): the session PLAYS at the loss; the takeover's Playing lies inside the recovery.
    #[tokio::test]
    async fn rr2_wr_01_p1c_control_playing_takeover_then_pause_resume() {
        let (fake, addr) = FakeLms::start().await;
        let lms = LMS::new(Some(addr), Some("aa:bb:cc:dd:ee:ff".into()), None, None);
        let (mut canon, mut cursor) = (LoadedId::default(), None);
        for e in [loading(LOADED), track_changed_event(LOADED), playing(LOADED)] {
            dispatch(&mut canon, &lms, &mut cursor, e, false).await;
        }
        for e in [loading(SPIRC), track_changed_event(LOADED), playing(SPIRC)] {
            dispatch(&mut canon, &lms, &mut cursor, e, true).await;
        }
        for e in [paused(SPIRC), playing(SPIRC)] {
            dispatch(&mut canon, &lms, &mut cursor, e, false).await;
        }
        let sent = fake.drain(&lms).await;
        assert!(!sent.iter().any(|l| l.starts_with("change ")), "{sent:?}");
    }

    /// RR2-WR-01 (101.1-07 round 3, the reviewer's probe) P2: the session ends (device switched away), a new session starts on the SAME file under
    /// another own id (first the playlist entry id, then a transfer with the loaded id).
    #[tokio::test]
    async fn rr2_wr_01_p2_new_session_on_the_same_file_under_another_id() {
        let (fake, addr) = FakeLms::start().await;
        let lms = LMS::new(Some(addr), Some("aa:bb:cc:dd:ee:ff".into()), None, None);
        let (mut canon, mut cursor) = (LoadedId::default(), None);
        for e in [loading(SPIRC), track_changed_event(LOADED), playing(SPIRC)] {
            dispatch(&mut canon, &lms, &mut cursor, e, false).await;
        }
        let gone = PlayerEvent::SessionDisconnected { connection_id: "c".into(), user_name: "u".into() };
        dispatch(&mut canon, &lms, &mut cursor, gone, false).await;
        assert_eq!(cursor, None, "the session end resets the cursor");
        for e in [loading(LOADED), track_changed_event(LOADED), playing(LOADED)] {
            dispatch(&mut canon, &lms, &mut cursor, e, false).await;
        }
        let sent = fake.drain(&lms).await;
        assert!(!sent.iter().any(|l| l.starts_with("change ")), "a session start is a start, no change: {sent:?}");
    }

    /// RR2-WR-01 (101.1-07 round 3, the reviewer's probe) P4: paused, skip to another title (file B), skip on to an entry of the first file, play.
    /// LMS already heard both changes through TrackChanged.
    #[tokio::test]
    async fn rr2_wr_01_p4_paused_skip_away_and_back_to_an_entry_of_the_first_file() {
        let (fake, addr) = FakeLms::start().await;
        let lms = LMS::new(Some(addr), Some("aa:bb:cc:dd:ee:ff".into()), None, None);
        let (mut canon, mut cursor) = (LoadedId::default(), None);
        for e in [loading(A_REQ), track_changed_event(LOADED), playing(A_REQ), paused(A_REQ),
                  loading(B), track_changed_event(B), paused(B),
                  loading(SPIRC), track_changed_event(LOADED), paused(SPIRC), playing(SPIRC)] {
            dispatch(&mut canon, &lms, &mut cursor, e, false).await;
        }
        let sent = fake.drain(&lms).await;
        let changes = sent.iter().filter(|l| l.starts_with("change ")).count();
        assert_eq!(changes, 2, "two changes (to B, back to the file), not a third: {sent:?}");
    }

    /// T-101.1-11: a real change of title is not hidden: TrackChanged(B) then Playing(B) after a
    /// title on 080uMD still reaches LMS as `change`.
    #[tokio::test]
    async fn canonical_a_real_title_change_still_reaches_lms() {
        let (fake, addr) = FakeLms::start().await;
        let lms = LMS::new(Some(addr), Some("aa:bb:cc:dd:ee:ff".into()), None, None);
        let (mut canon, mut cursor) = (LoadedId::default(), None);
        for e in [
            loading(LOADED), track_changed_event(LOADED), playing(LOADED),
            loading(B), track_changed_event(B), playing(B),
        ] {
            dispatch(&mut canon, &lms, &mut cursor, e, false).await;
        }
        let sent = fake.drain(&lms).await;
        assert!(sent.iter().any(|l| l == &format!("change {B} {LOADED}")), "{sent:?}");
        assert_eq!(cursor.as_deref(), Some(B));
    }

    /// Wiring guard (D-05, Pitfall 6): the definition and one call in each of the four dispatcher
    /// copies, each right after an `advance_connect_track_generation` call and before the next
    /// gate or LMS call. A unit test cannot reach the dispatcher closures, so the production text
    /// is read; the rig row (gh207 on track A) is the end-to-end check.
    #[test]
    fn canonicaliser_is_wired_into_every_dispatcher() {
        let src = include_str!("unified.rs");
        let production = src.split("\n#[cfg(test)]\nmod ").next().expect("production part");
        let code: String = production
            .lines()
            .filter(|l| !l.trim_start().starts_with("//"))
            .collect::<Vec<_>>()
            .join("\n");
        assert_eq!(code.matches("fn canonical_playing_id(").count(), 1, "one definition");
        assert_eq!(code.matches("fn canonical_event(").count(), 1, "one method");
        assert_eq!(code.matches(".canonical_event(").count(), 4, "four dispatcher copies");
        assert_eq!(code.matches(".observe(&event)").count(), 4, "four observe calls");
        // each advance call site is followed by the canonicaliser before anything else gates
        let advances: Vec<usize> = code.match_indices("advance_connect_track_generation(&event").map(|(i, _)| i).collect();
        assert_eq!(advances.len(), 4, "four advance call sites");
        for at in advances {
            let tail = &code[at..];
            let observe = tail.find(".observe(&event)").expect("observe after advance");
            let canon = tail.find(".canonical_event(").expect("canonical_event after advance");
            let gate = ["suppress_after_recovery(", "suppress_takeover_announce(", "handle_dispatched_event(", "suppress_for_recovery("]
                .iter()
                .filter_map(|g| tail.find(g))
                .min()
                .unwrap_or(usize::MAX);
            let next_advance = tail[1..].find("advance_connect_track_generation(&event").map(|i| i + 1).unwrap_or(usize::MAX);
            assert!(observe < canon, "observe before canonical_event");
            assert!(canon < gate, "the canonicaliser runs before any gate");
            assert!(canon < next_advance, "each advance has its own call");
        }
    }
    // --- D-14c: the Loading after a recovery ----------------------------------------

    fn loading_at(id: &str, position_ms: u32) -> PlayerEvent {
        PlayerEvent::Loading { play_request_id: 1, track_id: uri(id), position_ms }
    }

    /// The #252 shape: the takeover loads the Spirc id while another file is loaded.
    #[test]
    fn reload_line_id_mismatch_in_recovery() {
        assert_eq!(
            reload_line_for(&loading_at(SPIRC, 53183), Some(LOADED), Some(53118), true, false),
            Some(format!(
                "[spoton/unified] reload after recovery: requested={SPIRC} loaded_now={LOADED} reason=id_mismatch start_ms=53183 last_delivered_ms=53118"
            ))
        );
    }

    /// The same id again: the reason says so (the case the fork fix does not need).
    #[test]
    fn reload_line_same_id() {
        assert_eq!(
            reload_line_for(&loading_at(LOADED, 53183), Some(LOADED), Some(53118), true, false),
            Some(format!(
                "[spoton/unified] reload after recovery: requested={LOADED} loaded_now={LOADED} reason=same_id start_ms=53183 last_delivered_ms=53118"
            ))
        );
    }

    /// An ordinary Loading (no recovery, no settle window) writes nothing.
    #[test]
    fn reload_line_none_outside_recovery() {
        assert_eq!(reload_line_for(&loading_at(SPIRC, 0), Some(LOADED), Some(1000), false, false), None);
    }

    /// The settle window after a recovery counts like the recovery itself.
    #[test]
    fn reload_line_in_the_settle_window() {
        let line = reload_line_for(&loading_at(SPIRC, 900), Some(LOADED), Some(850), false, true).expect("line in the settle window");
        assert!(line.contains("reason=id_mismatch start_ms=900 last_delivered_ms=850"), "{line}");
    }

    /// No TrackChanged yet and no anchor: `none` and `unknown`, the id counts as a mismatch.
    #[test]
    fn reload_line_without_loaded_id_or_anchor() {
        assert_eq!(
            reload_line_for(&loading_at(SPIRC, 5), None, None, true, false),
            Some(format!(
                "[spoton/unified] reload after recovery: requested={SPIRC} loaded_now=none reason=id_mismatch start_ms=5 last_delivered_ms=unknown"
            ))
        );
    }

    /// Only a Loading writes the line.
    #[test]
    fn reload_line_only_for_a_loading() {
        assert_eq!(reload_line_for(&playing(SPIRC), Some(LOADED), Some(1), true, true), None);
        assert_eq!(reload_line_for(&track_changed_event(LOADED), Some(LOADED), Some(1), true, true), None);
        assert_eq!(reload_line_for(&paused(SPIRC), Some(LOADED), Some(1), true, true), None);
    }

    /// The last delivered position is the connect.rs anchor, extrapolated while it plays, `unknown` without one.
    #[test]
    fn reload_line_last_delivered_reads_the_anchor() {
        let t0 = Instant::now();
        let now = t0 + Duration::from_millis(400);
        let playing_anchor = Some(crate::connect::PositionAnchor { position_ms: 52_000, at: t0, playing: true });
        let paused_anchor = Some(crate::connect::PositionAnchor { position_ms: 52_000, at: t0, playing: false });
        assert_eq!(reload_last_delivered_ms(&playing_anchor, now), Some(52_400));
        assert_eq!(reload_last_delivered_ms(&paused_anchor, now), Some(52_000));
        assert_eq!(reload_last_delivered_ms(&None, now), None);
    }

    /// The line is decided in both LMS dispatchers (the two with a recovery state), before any gate.
    #[test]
    fn reload_line_is_wired_into_both_lms_dispatchers() {
        let src = include_str!("unified.rs");
        let production = src.split("\n#[cfg(test)]\nmod ").next().expect("production part");
        let code: String = production
            .lines()
            .filter(|l| !l.trim_start().starts_with("//"))
            .collect::<Vec<_>>()
            .join("\n");
        assert_eq!(code.matches("fn reload_line_for(").count(), 1, "one definition");
        assert_eq!(code.matches("reload_line_for(").count(), 3, "definition + two LMS dispatchers");
        let advances: Vec<usize> = code.match_indices("advance_connect_track_generation(&event").map(|(i, _)| i).collect();
        let mut wired = 0;
        for at in advances {
            let tail = &code[at..];
            let next_advance = tail[1..].find("advance_connect_track_generation(&event").map(|i| i + 1).unwrap_or(usize::MAX);
            if let Some(call) = tail.find("reload_line_for(") {
                if call < next_advance {
                    let gate = ["suppress_after_recovery(", "suppress_takeover_announce(", "handle_dispatched_event(", "suppress_for_recovery("]
                        .iter()
                        .filter_map(|g| tail.find(g))
                        .min()
                        .unwrap_or(usize::MAX);
                    assert!(call < gate, "the reload line is decided before any gate");
                    wired += 1;
                }
            }
        }
        assert_eq!(wired, 2, "the two LMS dispatchers");
    }

    // --- D-14a: the Playing forwarded as change ----------------------------------

    /// D-14(a): the text, with `loaded=none` when no TrackChanged was seen.
    #[test]
    fn d14a_line_text() {
        assert_eq!(
            playing_change_line(A_REQ, B, Some(B), false, true),
            format!("[spoton/unified] playing forwarded as change: cursor={A_REQ} id={B} loaded={B} recovering=false settle=true")
        );
        assert_eq!(
            playing_change_line(A_REQ, B, None, true, false),
            format!("[spoton/unified] playing forwarded as change: cursor={A_REQ} id={B} loaded=none recovering=true settle=false")
        );
    }

    /// Written only for a Playing whose id differs from a SET cursor: not for the first Playing of
    /// a session (no cursor), not for the same id, not for any other event kind.
    #[test]
    fn d14a_written_only_for_a_playing_with_another_id_than_the_cursor() {
        let want = Some(playing_change_line(A_REQ, B, Some(B), false, true));
        assert_eq!(playing_change_line_for(&playing(B), Some(A_REQ), Some(B), false, true), want);
        assert_eq!(playing_change_line_for(&playing(B), None, Some(B), false, true), None, "first Playing of a session");
        assert_eq!(playing_change_line_for(&playing(B), Some(B), Some(B), false, true), None, "same id");
        assert_eq!(playing_change_line_for(&paused(B), Some(A_REQ), Some(B), false, true), None, "not a Playing");
        assert_eq!(playing_change_line_for(&track_changed_event(B), Some(A_REQ), Some(B), false, true), None, "not a Playing");
    }

    /// Wiring guard: the line is written in the two LMS dispatchers (the no-LMS copies forward
    /// nothing), right before `handle_dispatched_event`.
    #[test]
    fn d14a_line_is_wired_into_both_lms_dispatchers() {
        let src = include_str!("unified.rs");
        let production = src.split("\n#[cfg(test)]\nmod ").next().expect("production part");
        let code: String = production.lines().filter(|l| !l.trim_start().starts_with("//")).collect::<Vec<_>>().join("\n");
        assert_eq!(code.matches("playing_change_line_for(").count(), 3, "definition + two LMS dispatchers");
        let calls: Vec<usize> = code.match_indices(".handle_dispatched_event(&event, replayed").map(|(i, _)| i).collect();
        assert_eq!(calls.len(), 2);
        for at in calls {
            // 101.1-07 (A1-WR-07): the same-file restart branch sits between the line and the LMS call
            let before = &code[at.saturating_sub(2200)..at];
            assert!(before.contains("playing_change_line_for("), "the line is decided right before the LMS call");
        }
    }

    /// 101.1-07 (A1-WR-07): the restart is wired into both LMS dispatchers, decided before the first Playing ends
    /// the settle window, and the no-LMS copies do not carry it.
    #[test]
    fn a1_wr_07_restart_is_wired_into_both_lms_dispatchers_before_end_settle() {
        let src = include_str!("unified.rs");
        let production = src.split("\n#[cfg(test)]\nmod ").next().expect("production part");
        let code: String = production.lines().filter(|l| !l.trim_start().starts_with("//")).collect::<Vec<_>>().join("\n");
        assert_eq!(code.matches("same_file_restart_allowed(").count(), 3, "definition + two LMS dispatchers");
        assert_eq!(code.matches(".handle_same_file_restart(&event").count(), 2, "two LMS dispatchers");
        for (decide, settle) in code.match_indices("same_file_restart_allowed(").skip(1).zip(code.match_indices(".end_settle()")) {
            assert!(decide.0 < settle.0, "the restart is decided before end_settle");
        }
    }

    /// RR3-WR-01: the takeover adoption is wired into both LMS dispatchers, between the observe and the
    /// canonical rewrite, each time under "recovering or inside the settle window".
    #[test]
    fn rr3_wr_01_adopt_is_wired_into_both_lms_dispatchers_under_recovery_or_settle() {
        let src = include_str!("unified.rs");
        let production = src.split("\n#[cfg(test)]\nmod ").next().expect("production part");
        let code: String = production.lines().filter(|l| !l.trim_start().starts_with("//")).collect::<Vec<_>>().join("\n");
        let adopts: Vec<usize> = code.match_indices(".adopt_takeover(&event)").map(|(i, _)| i).collect();
        assert_eq!(adopts.len(), 2, "the initial and the respawned LMS dispatcher, no other copy");
        for at in adopts {
            let observe = code[..at].rfind("loaded_id.observe(&event)").expect("an observe before the adoption");
            let canonical = at + code[at..].find("loaded_id.canonical_event(event)").expect("the canonical rewrite after it");
            assert!(observe < at && at < canonical, "observe, then adopt, then canonical_event");
            assert!(!code[observe..canonical].contains("}\n\n"), "the three stand together");
            let cond = &code[observe..at];
            assert!(cond.contains("is_recovering()"), "under a recovery: {cond}");
            assert!(cond.contains("settle_until()"), "or inside the settle window: {cond}");
            assert!(cond.contains("Instant::now() < u"), "the settle window is still open: {cond}");
        }
    }

    /// RR3-WR-01: the relay start hands the kept frames over WITH the arm, and both arm variants store them before
    /// `armed` is set.
    #[test]
    fn rr3_wr_01_relay_start_hands_the_kept_frames_over_and_stores_them_before_armed() {
        let src = include_str!("unified.rs");
        let production = src.split("\n#[cfg(test)]\nmod ").next().expect("production part");
        let code: String = production.lines().filter(|l| !l.trim_start().starts_with("//")).collect::<Vec<_>>().join("\n");
        assert_eq!(
            code.matches("relay_start_arm_kept(burst, skip_mark_now, passthrough, kept_audio_frames(&kept_audio))").count(),
            1,
            "the relay start passes the frames of the pages it kept"
        );
        for name in ["fn arm_with(", "fn arm_skip_with("] {
            let from = code.find(name).unwrap_or_else(|| panic!("{name}"));
            let body = &code[from..from + code[from..].find("\n    }\n").expect("end of the fn")];
            let store = body.find("kept_frames.store(kept").unwrap_or_else(|| panic!("{name} stores kept"));
            let armed = body.find("armed.store(true").unwrap_or_else(|| panic!("{name} arms"));
            assert!(store < armed, "{name}: kept_frames.store before armed.store(true");
        }
    }

    /// RR3-WR-01: scenario b of RR2-WR-01 after a `Stopped` (not only a SessionDisconnected): a new session on the
    /// same file under another own id is a start, no change.
    #[tokio::test]
    async fn rr3_wr_01_new_session_after_a_stopped_is_a_start_no_change() {
        let (fake, addr) = FakeLms::start().await;
        let lms = LMS::new(Some(addr), Some("aa:bb:cc:dd:ee:ff".into()), None, None);
        let (mut canon, mut cursor) = (LoadedId::default(), None);
        for e in [loading(SPIRC), track_changed_event(LOADED), playing(SPIRC)] {
            dispatch(&mut canon, &lms, &mut cursor, e, false).await;
        }
        let stopped = PlayerEvent::Stopped { play_request_id: 1, track_id: uri(SPIRC) };
        dispatch(&mut canon, &lms, &mut cursor, stopped, false).await;
        for e in [loading(LOADED), track_changed_event(LOADED), playing(LOADED)] {
            dispatch(&mut canon, &lms, &mut cursor, e, false).await;
        }
        let sent = fake.drain(&lms).await;
        assert!(!sent.iter().any(|l| l.starts_with("change ")), "a session start after a Stopped is no change: {sent:?}");
    }

    /// 101.1-07 (A1-WR-07): the pure gate. A restart passes only outside a recovery and its settle window, with a cursor,
    /// never replayed.
    #[test]
    fn a1_wr_07_restart_gate() {
        assert!(same_file_restart_allowed(true, false, false, false, true));
        assert!(!same_file_restart_allowed(false, false, false, false, true), "no restart");
        assert!(!same_file_restart_allowed(true, true, false, false, true), "replayed");
        assert!(!same_file_restart_allowed(true, false, true, false, true), "recovering");
        assert!(!same_file_restart_allowed(true, false, false, true, true), "settle window");
        assert!(!same_file_restart_allowed(true, false, false, false, false), "no cursor: a start");
    }

    /// 101.1-07 (A1-WR-07): the log line is the D-14a line plus the two queue ids.
    #[test]
    fn a1_wr_07_restart_line() {
        assert_eq!(
            same_file_restart_line(LOADED, Some(LOADED), SPIRC, A_REQ),
            format!("[spoton/unified] playing forwarded as change: cursor={LOADED} id={LOADED} loaded={LOADED} recovering=false settle=false restart=same_file own={SPIRC} prev_own={A_REQ}")
        );
    }

    /// 101.1-07 (A1-WR-07): the takeover of the SAME entry under its Spirc id inside a recovery is not a restart;
    /// the same Playing outside one is (an advance to an entry of the same file).
    #[tokio::test]
    async fn a1_wr_07_takeover_inside_a_recovery_is_not_a_restart() {
        let (fake, addr) = FakeLms::start().await;
        let lms = LMS::new(Some(addr), Some("aa:bb:cc:dd:ee:ff".into()), None, None);
        let (mut canon, mut cursor) = (LoadedId::default(), None);
        for e in [loading(A_REQ), track_changed_event(LOADED), playing(A_REQ)] {
            dispatch(&mut canon, &lms, &mut cursor, e, false).await;
        }
        for e in [loading(SPIRC), track_changed_event(LOADED), playing(SPIRC)] {
            dispatch(&mut canon, &lms, &mut cursor, e, true).await;
        }
        let sent = fake.drain(&lms).await;
        assert!(!sent.iter().any(|l| l.starts_with("change ")), "a takeover is no change: {sent:?}");
    }

    /// 101.1-07 (A1-WR-07): a different file still goes the old way (`change <new> <old>`), no restart is flagged.
    #[test]
    fn a1_wr_07_a_different_file_is_no_restart() {
        let mut canon = LoadedId::default();
        for e in [loading(A_REQ), track_changed_event(LOADED), playing(A_REQ), loading(B), track_changed_event(B), playing(B)] {
            canon.observe(&e);
            assert!(canon.same_file_restart().is_none(), "{e:?}");
        }
        canon.observe(&loading(SPIRC));
        canon.observe(&track_changed_event(B));
        canon.observe(&playing(SPIRC));
        assert_eq!(canon.same_file_restart(), Some(&(SPIRC.to_string(), B.to_string())), "another entry on the loaded file");
    }
}

// -------------------------------------------------------------------------
// 101.1-06: the skip credit of a PCM Next at the generation boundary (D-02, GH #251)
// -------------------------------------------------------------------------
//
// After a PCM Next LMS flushes the player buffer, but the sink keeps the pacing it had: the
// buffer restarts low. The sink grants the existing skip credit (re-based to exactly the cap)
// at the first write of the new title, once per skip mark generation, for a Changed landing
// only, after the old title's drop episode has ended and never in OGG passthrough.

#[cfg(test)]
mod pcm_skip_credit_tests {
    use super::sink_test_support::*;
    use super::*;

    const CAP: u64 = BURST_CREDIT_FRAMES;
    const PACKET_FRAMES: u64 = 2205;

    fn pcm_packet(r: &mut Rig) {
        let mut conv = Converter::new(None);
        let samples = vec![0.0f64; PACKET_FRAMES as usize * NUM_CHANNELS as usize];
        r.sink.write(AudioPacket::Samples(samples), &mut conv).unwrap();
    }

    fn packets(r: &mut Rig, n: usize) {
        for _ in 0..n {
            pcm_packet(r);
        }
    }

    fn forwarded(r: &mut Rig) -> usize {
        let mut n = 0;
        while let Ok(c) = r.rx.try_recv() {
            n += c.len();
        }
        n
    }

    /// What a TrackChanged to a new id does in production: the generation moves, a title lands.
    fn track_changed(r: &Rig) {
        r.skip_mark.note_landing();
        r.track_gen.fetch_add(1, Ordering::AcqRel);
    }

    /// A PCM sink 1x paced since start() (no session credit), two packets of the old title, then
    /// a Next: the mark is armed, the old title's packets are held back, the new title lands.
    /// Returns the mark generation; the new title's first packet has NOT been written yet.
    fn next_pending(r: &mut Rig) -> u64 {
        r.sink.start().unwrap();
        packets(r, 2);
        let gen = r.skip_mark.arm(0, Instant::now());
        packets(r, 2);
        track_changed(r);
        gen
    }

    /// A Next at once followed by the new title's burst: the first packet of the new title and
    /// enough packets to fill the cap (45 packets are 99225 frames), then the sink is at 1x.
    fn next_and_burst(r: &mut Rig) -> u64 {
        let gen = next_pending(r);
        packets(r, 46);
        gen
    }

    /// The first new-title write after the drop episode grants the skip credit: re-based to the
    /// cap, one line, the generation line says what was granted.
    #[test]
    fn pcm_skip_credit_granted_at_the_boundary_after_the_drop_episode() {
        let mut r = rig(256, 0, false);
        let gen = next_pending(&mut r);
        assert_eq!(r.sink.skip_credit_gen, 0, "nothing granted while the old title drops");
        pcm_packet(&mut r);
        assert_eq!(r.sink.skip_credit_gen, gen, "the mark generation bought the credit");
        assert_eq!(r.sink.skip_credit_lines, 1, "the skip credit line is written once per grant");
        assert_eq!(r.sink.planned_lead(), CAP, "re-based to exactly the cap");
        assert_eq!(r.sink.refund_frames, 0, "the re-base holds the whole lead");
        let l = r.sink.last_generation_line.clone().expect("the generation line");
        assert!(l.ends_with(&format!(" credit={CAP}")), "got {l}");
        assert!(forwarded(&mut r) > 0, "the new title is forwarded");
    }

    /// The burst leaves faster than 1x: 400 ms of audio (9 packets) take far less than 400 ms.
    #[test]
    fn pcm_skip_credit_burst_leaves_faster_than_1x() {
        let mut r = rig(256, 0, false);
        let _ = next_pending(&mut r);
        pcm_packet(&mut r); // the grant
        let t = Instant::now();
        packets(&mut r, 9);
        let took = t.elapsed();
        assert!(took < Duration::from_millis(150), "400 ms of audio took {took:?}, still at 1x");
    }

    /// 98-11 (A1-WR-1): the figure of the skip credit sentence (`burst credit <n> frames`).
    fn sentence_frames(line: &str) -> u64 {
        let rest = line.split("burst credit ").nth(1).expect("the sentence");
        rest.split(' ').next().unwrap().parse().expect("a number")
    }

    /// 98-11 (A1-WR-1): what leaves unpaced at the grant write is `elapsed + credit_frames -
    /// timeline`, not the pacing offset `credit_frames`: the sentence names that figure.
    /// Sink behind wall time by more than the cap: the offset is 0, the burst is the whole gap.
    #[test]
    fn a1_wr_1_grant_zero_line_names_what_leaves_at_once() {
        let mut r = rig(256, 0, false);
        let _ = next_pending(&mut r);
        r.sink.began_at = Instant::now() - Duration::from_secs(10);
        pcm_packet(&mut r);
        assert_eq!(r.sink.credit_frames, 0, "the sink was more than the cap behind wall time");
        let line = r.sink.last_skip_credit_line.clone().expect("the skip credit line");
        let n = sentence_frames(&line);
        assert!(n > CAP, "more than the cap leaves at once, the line says {n}: {line}");
        // 98-11 (A1-IN-1): the generation line of the same write names the same figure.
        let g = r.sink.last_generation_line.clone().expect("the generation line");
        assert!(g.ends_with(&format!(" credit={n}")), "generation line {g} vs sentence {line}");
    }

    /// 98-11 (A1-WR-1): the sink ahead of wall time (start credit in force): the offset field is
    /// more than the cap and grows with every skip, the burst is exactly the cap.
    #[test]
    fn a1_wr_1_start_credit_in_force_line_names_the_cap() {
        let mut r = rig(256, 0, false);
        let _ = next_pending(&mut r);
        r.sink.began_at = Instant::now();
        pcm_packet(&mut r);
        assert!(r.sink.credit_frames > CAP, "the offset field is above the cap: {}", r.sink.credit_frames);
        let line = r.sink.last_skip_credit_line.clone().expect("the skip credit line");
        assert_eq!(sentence_frames(&line), CAP, "{line}");
    }

    /// 98-11 (A1-WR-1): a 1 s load (sink 1 s behind wall time, offset below the cap): the burst
    /// is still exactly the cap.
    #[test]
    fn a1_wr_1_load_gap_line_names_the_cap() {
        let mut r = rig(256, 0, false);
        let _ = next_pending(&mut r);
        r.sink.began_at = Instant::now() - Duration::from_secs(1);
        pcm_packet(&mut r);
        assert!(r.sink.credit_frames > 0 && r.sink.credit_frames < CAP, "{}", r.sink.credit_frames);
        let line = r.sink.last_skip_credit_line.clone().expect("the skip credit line");
        assert_eq!(sentence_frames(&line), CAP, "{line}");
    }

    /// A second generation boundary under the same mark generation grants nothing (the line says
    /// none); a new mark generation grants again.
    #[test]
    fn pcm_skip_credit_second_boundary_of_the_same_generation_grants_nothing() {
        let mut r = rig(256, 0, false);
        let gen = next_and_burst(&mut r);
        assert_eq!(r.sink.skip_credit_lines, 1);
        let credit_before = r.sink.credit_frames;
        track_changed(&r);
        pcm_packet(&mut r);
        assert_eq!(r.sink.skip_credit_gen, gen);
        assert_eq!(r.sink.skip_credit_lines, 1, "no second skip credit line");
        assert_eq!(r.sink.credit_frames, credit_before, "no new re-base");
        let l = r.sink.last_generation_line.clone().expect("the generation line");
        assert!(l.ends_with(" credit=none"), "got {l}");
    }

    #[test]
    fn pcm_skip_credit_new_mark_generation_grants_again() {
        let mut r = rig(256, 0, false);
        let gen = next_and_burst(&mut r);
        let gen2 = r.skip_mark.arm(0, Instant::now());
        assert!(gen2 > gen);
        packets(&mut r, 2);
        track_changed(&r);
        pcm_packet(&mut r);
        assert_eq!(r.sink.skip_credit_gen, gen2, "the new mark buys its own credit");
        assert_eq!(r.sink.skip_credit_lines, 2);
        assert_eq!(r.sink.planned_lead(), CAP);
    }

    /// A Previous as a seek lands as Seeked: no generation boundary, no credit.
    #[test]
    fn pcm_skip_credit_seeked_landing_grants_nothing() {
        let mut r = rig(256, 0, false);
        r.sink.start().unwrap();
        packets(&mut r, 2);
        r.skip_mark.arm(0, Instant::now());
        let seeked = PlayerEvent::Seeked {
            play_request_id: 1,
            track_id: librespot_core::SpotifyUri::from_uri("spotify:track:4uLU6hMCjMI75M1A2tKUQC").unwrap(),
            position_ms: 0,
        };
        advance_connect_track_generation(&seeked, &mut Some("4uLU6hMCjMI75M1A2tKUQC".to_string()), &r.track_gen, &r.skip_mark);
        packets(&mut r, 3);
        assert_eq!(r.sink.skip_credit_gen, 0, "a Seeked landing buys no credit");
        assert_eq!(r.sink.skip_credit_lines, 0);
        assert_eq!(r.sink.credit_frames, 0);
    }

    /// While the old title's drop episode is open nothing is credited: a generation move without
    /// a landing holds the decision; the first write after the landing grants.
    #[test]
    fn pcm_skip_credit_waits_for_the_drop_episode_to_end() {
        let mut r = rig(256, 0, false);
        r.sink.start().unwrap();
        packets(&mut r, 2);
        let gen = r.skip_mark.arm(0, Instant::now());
        r.track_gen.fetch_add(1, Ordering::AcqRel); // the generation moved, no landing yet
        packets(&mut r, 2);
        assert_eq!(r.sink.skip_credit_gen, 0, "drop episode open: no old-title byte is credited");
        assert_eq!(r.sink.skip_credit_lines, 0);
        assert_eq!(forwarded(&mut r), 2 * 2205 * NUM_CHANNELS as usize * 2, "only the two packets before the mark");
        r.skip_mark.note_landing();
        pcm_packet(&mut r);
        assert_eq!(r.sink.skip_credit_gen, gen, "the first write after the episode grants");
        assert_eq!(r.sink.skip_credit_lines, 1);
    }

    /// A generation move with no skip mark (a natural advance) never grants.
    #[test]
    fn pcm_skip_credit_natural_advance_grants_nothing() {
        let mut r = rig(256, 0, false);
        r.sink.start().unwrap();
        packets(&mut r, 2);
        track_changed(&r);
        packets(&mut r, 2);
        assert_eq!(r.sink.skip_credit_gen, 0);
        assert_eq!(r.sink.skip_credit_lines, 0);
        assert_eq!(r.sink.credit_frames, 0);
        assert!(!r.sink.pcm_next_pending, "the decision is closed, not held for later");
    }

    /// OGG passthrough never calls the PCM path: a mark and a generation move leave the
    /// credit state alone.
    #[test]
    fn pcm_skip_credit_ogg_passthrough_never_grants() {
        let mut r = rig(256, 0, true);
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(0, 0x5555, 30));
        r.skip_mark.arm(0x5555, Instant::now());
        track_changed(&r);
        write_raw(&mut r.sink, ogg_page(8820, 0x5555, 30));
        assert_eq!(r.sink.skip_credit_gen, 0);
        assert_eq!(r.sink.skip_credit_lines, 0);
        assert!(!r.sink.pcm_next_pending);
    }

    /// After the grant and its burst the lead model reads the cap (origin = the re-base point).
    #[test]
    fn pcm_skip_credit_model_reads_cap() {
        let mut r = rig(256, 0, false);
        let _ = next_and_burst(&mut r);
        let lead = r.sink.current_lead().expect("a known lead after the PCM Next credit");
        assert!(lead.abs_diff(CAP) <= 4_410, "the lead after the burst reads {lead}, expected the cap {CAP} within 4410");
    }

    /// A pause after the Next tops up by the drain only: held + topup stays inside the cap.
    #[test]
    fn pcm_skip_credit_pause_after_next_tops_up_by_the_drain() {
        let mut r = rig(256, 0, false);
        let _ = next_and_burst(&mut r);
        r.skip_mark.note_pause();
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
        pcm_packet(&mut r);
        let topup = r.sink.credit_frames;
        assert!(
            topup.abs_diff(RESUME_DRAIN_EST_FRAMES) <= 4_410,
            "the resume after the Next topped up {topup}, expected the drain {RESUME_DRAIN_EST_FRAMES} within 4410"
        );
        assert!(
            r.sink.lead_carry_frames + r.sink.credit_frames + r.sink.refund_frames <= CAP,
            "held + credit + refund above the cap"
        );
    }

    /// The generation line ends with `credit=<frames>` after a grant and `credit=none` otherwise;
    /// the text before is unchanged and carries no dash.
    #[test]
    fn pcm_skip_credit_generation_line_credit_field() {
        let granted = track_generation_line(1, 2, 500, 0, 4096, Some(CAP), Some(CAP));
        assert_eq!(
            granted,
            "[spoton/unified] Connect track generation 1 -> 2 mono_ms=500 old_track_bytes=0 dropped_bytes=4096 lead=2232ms credit=98440"
        );
        let none = track_generation_line(1, 2, 500, 0, 4096, None, None);
        assert!(none.ends_with(" dropped_bytes=4096 lead=unknown credit=none"), "got {none}");
        assert!(!granted.contains('\u{2014}') && !granted.contains('\u{2013}'));
    }
}

/// 101.1-07 (D-17): cells of the Fable review findings of area A1, each from a probe of the
/// review (`FINDING_1011` lines in 101.1-07-EVIDENCE.md).
#[cfg(test)]
mod review_1011_07 {
    use super::sink_test_support::*;
    use super::*;
    use crate::connect::test_events::track_changed_event;

    const SERIAL: u32 = 0x6601;
    const STEP: i64 = 8820;
    const TRACK: &str = "4uLU6hMCjMI75M1A2tKUQC";
    const OTHER: &str = "7ouMYWpwJ422jRcDASZB7P";
    const CAP: u64 = BURST_CREDIT_FRAMES;

    fn uri(id: &str) -> librespot_core::SpotifyUri {
        librespot_core::SpotifyUri::from_uri(&format!("spotify:track:{id}")).unwrap()
    }
    fn paused_of(id: &str) -> PlayerEvent {
        PlayerEvent::Paused { play_request_id: 1, track_id: uri(id), position_ms: 0 }
    }
    fn pause(r: &Rig) {
        let mut cur = Some(TRACK.to_string());
        advance_connect_track_generation(&paused_of(TRACK), &mut cur, &r.track_gen, &r.skip_mark);
    }
    fn pcm_packet(r: &mut Rig) {
        let mut conv = Converter::new(None);
        let samples = vec![0.0f64; 2205 * NUM_CHANNELS as usize];
        r.sink.write(AudioPacket::Samples(samples), &mut conv).unwrap();
    }
    fn frames(d: Duration) -> i64 {
        (d.as_nanos() * 44_100 / 1_000_000_000) as i64
    }

    /// A1-CR-01: PCM, a resume that LMS answers with a new /stream GET after the first write.
    /// The top-up of the first write must give way to the arm: the arm gets the full credit.
    #[test]
    fn a1_cr_01_late_arm_after_topup_gets_full_credit_pcm() {
        let mut r = rig(4096, 0, false);
        r.burst.arm();
        r.sink.start().unwrap();
        for _ in 0..50 {
            pcm_packet(&mut r);
        }
        pause(&r);
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
        pcm_packet(&mut r);
        assert!(
            r.sink.last_resume_line.as_deref().unwrap_or("").contains("reason=topup"),
            "the first write of the resume decides the top-up, got {:?}",
            r.sink.last_resume_line
        );
        r.burst.arm(); // LMS re-opened /stream after the resume notification
        pcm_packet(&mut r);
        assert!(r.burst.fresh_credit_granted(), "the late arm is a fresh credit");
        assert!(
            r.sink.credit_frames >= CAP,
            "the arm replaces the top-up with the full credit, got {} frames",
            r.sink.credit_frames
        );
        assert_eq!(r.sink.planned_lead(), CAP, "the model reads exactly the cap, never above");
        assert!(r.sink.lead_known, "the model survives, a later pause can top up");
        assert!(
            r.sink.last_resume_line.as_deref().unwrap_or("").contains("reason=arm_after_topup"),
            "the late arm writes a line, got {:?}",
            r.sink.last_resume_line
        );
    }

    /// A1-CR-01 in OGG passthrough.
    #[test]
    fn a1_cr_01_late_arm_after_topup_gets_full_credit_ogg() {
        let mut r = rig(4096, 0, true);
        r.burst.arm();
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30));
        for k in 1..=14 {
            write_raw(&mut r.sink, ogg_page(STEP * k, SERIAL, 30));
        }
        pause(&r);
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(STEP * 15, SERIAL, 30));
        assert!(r.sink.last_resume_line.as_deref().unwrap_or("").contains("reason=topup"));
        r.burst.arm();
        write_raw(&mut r.sink, ogg_page(STEP * 16, SERIAL, 30));
        assert!(r.burst.fresh_credit_granted(), "the late arm is a fresh credit");
        assert!(r.sink.credit_frames >= CAP, "got {} frames", r.sink.credit_frames);
        assert_eq!(r.sink.planned_lead(), CAP);
        assert!(r.sink.lead_known);
    }

    /// A1-WR-02: a PCM skip credit granted while the sink is behind wall time (a load gap before
    /// the boundary) must leave the model reading the real lead, not the lead minus the deficit.
    #[test]
    fn a1_wr_02_skip_credit_behind_wall_time_keeps_the_model() {
        let mut r = rig(8192, 0, false);
        r.burst.arm();
        r.sink.start().unwrap();
        for _ in 0..50 {
            pcm_packet(&mut r);
        }
        pause(&r);
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
        for _ in 0..8 {
            pcm_packet(&mut r);
        }
        let _gen = r.skip_mark.arm(0, Instant::now());
        std::thread::sleep(Duration::from_millis(700)); // the load of the next title, no writes
        r.skip_mark.note_landing();
        r.track_gen.fetch_add(1, Ordering::AcqRel);
        let b0 = Instant::now();
        let mut delivered: i64 = 0;
        for _ in 0..50 {
            pcm_packet(&mut r);
            delivered += 2205;
        }
        let real = delivered - frames(b0.elapsed());
        let model = r.sink.current_lead().expect("the skip credit established the model") as i64;
        assert!(
            (real - model).abs() <= 4410,
            "model {model} frames against a real lead of {real} frames after the skip burst"
        );
    }

    fn playing_session(r: &mut Rig) {
        r.burst.arm();
        r.sink.start().unwrap();
        for _ in 0..50 {
            pcm_packet(r);
        }
    }

    /// A1-WR-03 a: a skip while paused. TrackChanged(other) clears the pause flag, the paused load's
    /// own Paused sets it again; the lead at stop belongs to the old title and must not top up.
    #[test]
    fn a1_wr_03_skip_while_paused_gets_no_topup() {
        let mut r = rig(4096, 0, false);
        playing_session(&mut r);
        let mut cur = Some(TRACK.to_string());
        advance_connect_track_generation(&paused_of(TRACK), &mut cur, &r.track_gen, &r.skip_mark);
        r.sink.stop().unwrap();
        advance_connect_track_generation(&track_changed_event(OTHER), &mut cur, &r.track_gen, &r.skip_mark);
        advance_connect_track_generation(&paused_of(OTHER), &mut cur, &r.track_gen, &r.skip_mark);
        r.sink.start().unwrap();
        pcm_packet(&mut r);
        let line = r.sink.last_resume_line.clone().unwrap_or_default();
        assert!(line.contains("credit=none") && line.contains("reason=no_model"), "got {line}");
        assert_eq!(r.sink.credit_frames, 0, "no top-up from the old title's buffer");
    }

    /// A1-WR-03 c: a new session. Stopped / SessionDisconnected clear the flag but the sink kept
    /// `lead_at_stop`; a session that starts with a paused load sets the flag again.
    #[test]
    fn a1_wr_03_new_session_gets_no_topup_from_the_old_lead() {
        let mut r = rig(4096, 0, false);
        playing_session(&mut r);
        let mut cur = Some(TRACK.to_string());
        advance_connect_track_generation(&paused_of(TRACK), &mut cur, &r.track_gen, &r.skip_mark);
        r.sink.stop().unwrap();
        let ended = PlayerEvent::SessionDisconnected { connection_id: "c".into(), user_name: "u".into() };
        advance_connect_track_generation(&ended, &mut cur, &r.track_gen, &r.skip_mark);
        advance_connect_track_generation(&paused_of(OTHER), &mut cur, &r.track_gen, &r.skip_mark);
        r.sink.start().unwrap();
        pcm_packet(&mut r);
        let line = r.sink.last_resume_line.clone().unwrap_or_default();
        assert!(line.contains("credit=none") && line.contains("reason=no_model"), "got {line}");
        assert_eq!(r.sink.credit_frames, 0);
    }

    /// Control: an undisturbed pause/resume keeps its top-up.
    #[test]
    fn a1_wr_03_plain_pause_resume_still_tops_up() {
        let mut r = rig(4096, 0, false);
        playing_session(&mut r);
        pause(&r);
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
        pcm_packet(&mut r);
        let line = r.sink.last_resume_line.clone().unwrap_or_default();
        assert!(line.contains("reason=topup"), "got {line}");
    }

    /// A1-WR-04: PCM Next. The relay start of the skip is consumed in the boundary write, after the
    /// boundary granted the credit: the model must survive (a later pause still tops up).
    #[test]
    fn a1_wr_04_arm_in_the_boundary_write_keeps_the_model() {
        let mut r = rig(8192, 0, false);
        playing_session(&mut r);
        let _gen = r.skip_mark.arm(0, Instant::now()); // /control/next
        r.burst.arm(); // LMS's new GET /stream, PCM arms plainly
        r.skip_mark.note_landing();
        r.track_gen.fetch_add(1, Ordering::AcqRel); // the new title lands
        pcm_packet(&mut r); // first write of the new title: boundary credit and plain arm
        assert!(
            r.sink.last_generation_line.as_deref().unwrap_or("").contains("credit=98440"),
            "the boundary granted the credit, got {:?}",
            r.sink.last_generation_line
        );
        assert!(r.sink.lead_known, "the arm in the boundary write must not wipe the model");
        for _ in 0..50 {
            pcm_packet(&mut r);
        }
        pause(&r);
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
        pcm_packet(&mut r);
        let line = r.sink.last_resume_line.clone().unwrap_or_default();
        assert!(line.contains("reason=topup"), "the pause after the Next tops up, got {line}");
    }

    /// A1-WR-01: OGG passthrough. The first audio page after every start() was off the pacing
    /// timeline, so the real lead grew by one page per pause/resume while the model read the cap.
    #[test]
    fn a1_wr_01_ogg_lead_does_not_grow_per_pause_resume() {
        let mut r = rig(8192, 0, true);
        r.burst.arm();
        let t0 = Instant::now();
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30));
        let mut k = 0i64;
        let mut delivered: i64 = 0;
        for _ in 0..16 {
            k += 1;
            write_raw(&mut r.sink, ogg_page(STEP * k, SERIAL, 30));
            delivered += STEP;
        }
        let mut drained: i64 = 0;
        let mut real_ms = 0i64;
        for _ in 1..=6 {
            pause(&r);
            r.sink.stop().unwrap();
            r.sink.start().unwrap();
            drained += RESUME_DRAIN_EST_FRAMES as i64;
            for _ in 0..4 {
                k += 1;
                write_raw(&mut r.sink, ogg_page(STEP * k, SERIAL, 30));
                delivered += STEP;
            }
            let real = delivered - frames(t0.elapsed()) - drained;
            real_ms = real * 1000 / 44100;
        }
        // 2232 ms is the cap; the probe read 3631 ms after six cycles. One page (200 ms) of slack.
        assert!(real_ms <= 2232 + 200, "real lead {real_ms} ms after six pause/resume cycles");
    }

    /// RR1-WR-01 helper: OGG, a pause/resume whose paused stream is gone at LMS. The resume's own
    /// writes burst out (the top-up) while nobody reads /stream, then the GET of the re-entry keeps
    /// those pages (`relay_start_backlog`) and arms. -> (frames the new connection holds above wall
    /// time one second after the GET, the sink).
    fn ogg_late_arm_lead(first_pages: i64) -> (i64, Rig) {
        let mut r = rig(8192, 0, true);
        r.burst.arm();
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30));
        let mut k = 0i64;
        for _ in 0..first_pages {
            k += 1;
            write_raw(&mut r.sink, ogg_page(STEP * k, SERIAL, 30));
        }
        while r.rx.try_recv().is_ok() {} // the old relay forwarded everything and went away
        pause(&r);
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
        let t_start = Instant::now();
        while t_start.elapsed() < Duration::from_millis(300) {
            k += 1;
            write_raw(&mut r.sink, ogg_page(STEP * k, SERIAL, 30));
        }
        assert!(
            r.sink.last_resume_line.as_deref().unwrap_or("").contains("reason=topup"),
            "the unread resume took a top-up, got {:?}",
            r.sink.last_resume_line
        );
        let snapshot: Vec<Bytes> = r.header_buf.lock().unwrap().clone();
        let t_relay = Instant::now();
        let (kept, _) = relay_start_backlog(&mut r.rx, &r.overflow, true, &snapshot, None);
        let kept_pages: usize = kept.iter().map(|c| ogg_pages(c).iter().filter(|p| p.granule > 0).count()).sum();
        relay_start_arm_kept(&r.burst, None, true, kept_audio_frames(&kept));
        let mut live_pages = 0usize;
        while t_relay.elapsed() < Duration::from_millis(1000) {
            k += 1;
            write_raw(&mut r.sink, ogg_page(STEP * k, SERIAL, 30));
        }
        while let Ok(c) = r.rx.try_recv() {
            live_pages += ogg_pages(&c).iter().filter(|p| p.granule > 0).count();
        }
        let got = (kept_pages + live_pages) as i64 * STEP;
        (got - frames(t_relay.elapsed()), r)
    }

    /// RR1-WR-01: the pages the relay start keeps are part of the new connection's lead; the late
    /// arm's credit is the cap MINUS them. A typical resume keeps three pages.
    #[test]
    fn rr1_wr_01_ogg_late_arm_counts_the_kept_pages_typical() {
        let (real, r) = ogg_late_arm_lead(14);
        assert!(real <= CAP as i64 + STEP, "the new connection holds {real} frames, cap {CAP}");
        assert_eq!(r.sink.planned_lead(), CAP, "the model reads the cap");
    }

    /// RR1-WR-01 with a small lead at the stop: twelve pages are kept, the burst must not reach a second cap.
    #[test]
    fn rr1_wr_01_ogg_late_arm_counts_the_kept_pages_small_lead_at_stop() {
        let (real, _r) = ogg_late_arm_lead(3);
        // twelve pages are kept: the backlog window itself allows the cap plus one page, and the arm's own page comes on top
        assert!(real <= CAP as i64 + 2 * STEP, "the new connection holds {real} frames, cap {CAP}");
    }

    /// RR2-IN-01: the kept frames travel with the arm: whoever consumes the arm reads them, there is no
    /// moment between "armed" and "kept stored". Plain arm, skip arm, and a later plain arm clears them.
    #[test]
    fn rr2_in_01_the_kept_frames_come_with_the_arm() {
        let b = BurstArm::new();
        relay_start_arm_kept(&b, None, true, 26_460);
        assert!(b.take(Duration::from_secs(1)).is_some(), "the arm is there");
        assert_eq!(b.take_kept_frames(), 26_460);
        relay_start_arm_kept(&b, Some((7, 3)), true, 13_230);
        assert!(b.take(Duration::from_secs(1)).is_some());
        assert_eq!(b.take_kept_frames(), 13_230, "the skip arm carries them too");
        relay_start_arm_kept(&b, None, true, 5);
        relay_start_arm(&b, None, true);
        assert_eq!(b.take_kept_frames(), 0, "a later plain arm forgets the old value");
    }

    /// RR2-IN-02: the arm_after_topup line prints what the arm added and the frames it found kept.
    #[test]
    fn rr2_in_02_the_late_arm_line_prints_the_credit_after_the_kept_frames() {
        let (_real, r) = ogg_late_arm_lead(14);
        let l = r.sink.last_resume_line.clone().unwrap_or_default();
        assert!(l.contains("reason=arm_after_topup"), "{l}");
        let num = |key: &str, unit: &str| -> i64 {
            let at = l.find(key).unwrap_or_else(|| panic!("{key} in {l}")) + key.len();
            l[at..].split(unit).next().unwrap().trim().parse().unwrap()
        };
        let credit = num("credit=", " frames");
        let kept_ms = num(" kept=", "ms");
        assert!(kept_ms > 0, "a typical resume keeps pages: {l}");
        let kept_frames = kept_ms * 44_100 / 1000;
        assert!((credit + kept_frames - CAP as i64).abs() <= 45, "credit {credit} + kept {kept_frames} is the cap {CAP}: {l}");
    }

    /// RR2-IN-02, PCM: nothing kept, the line prints the full cap and kept=0ms.
    #[test]
    fn rr2_in_02_pcm_line_prints_kept_zero() {
        let mut r = rig(4096, 0, false);
        r.burst.arm();
        r.sink.start().unwrap();
        for _ in 0..50 {
            pcm_packet(&mut r);
        }
        pause(&r);
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
        pcm_packet(&mut r);
        r.burst.arm();
        pcm_packet(&mut r);
        let l = r.sink.last_resume_line.clone().unwrap_or_default();
        assert!(l.contains(&format!("credit={CAP} frames")) && l.ends_with(" kept=0ms"), "{l}");
    }

    /// RR1-WR-02: OGG, a resume with no model (lead unknown after a mid-track relay restart). The first
    /// page after start() leaves at once (it is captured as the offset), and nothing is held back.
    #[test]
    fn rr1_wr_02_ogg_no_model_resume_does_not_hold_the_first_page() {
        let mut r = rig(8192, 0, true);
        r.burst.arm();
        let t0 = Instant::now();
        r.sink.start().unwrap();
        write_raw(&mut r.sink, ogg_page(0, SERIAL, 30));
        let mut k = 0i64;
        let mut delivered: i64 = 0;
        for _ in 0..14 {
            k += 1;
            write_raw(&mut r.sink, ogg_page(STEP * k, SERIAL, 30));
            delivered += STEP;
        }
        r.burst.arm(); // a mid-track relay restart: the model is unknown from here
        k += 1;
        write_raw(&mut r.sink, ogg_page(STEP * k, SERIAL, 30));
        delivered += STEP;
        let mut drained: i64 = 0;
        let mut worst_first_ms = 0u128;
        let mut real_ms = 0i64;
        for _ in 1..=5 {
            pause(&r);
            r.sink.stop().unwrap();
            r.sink.start().unwrap();
            drained += RESUME_DRAIN_EST_FRAMES as i64;
            let t = Instant::now();
            k += 1;
            write_raw(&mut r.sink, ogg_page(STEP * k, SERIAL, 30));
            delivered += STEP;
            worst_first_ms = worst_first_ms.max(t.elapsed().as_millis());
            for _ in 0..3 {
                k += 1;
                write_raw(&mut r.sink, ogg_page(STEP * k, SERIAL, 30));
                delivered += STEP;
            }
            real_ms = (delivered - frames(t0.elapsed()) - drained) * 1000 / 44100;
        }
        let line = r.sink.last_resume_line.clone().unwrap_or_default();
        assert!(line.contains("reason=no_model"), "the resumes read no_model, got {line}");
        assert!(worst_first_ms < 100, "the first page after start() waited {worst_first_ms} ms");
        assert!(real_ms >= 1800, "the real lead fell to {real_ms} ms after five no-model resumes");
    }

    /// RR1-IN-01: Pause, play (top-up), Next within the window: the boundary grants the skip credit and
    /// the skip's own plain arm takes the A1-WR-04 branch, not the late-arm-after-top-up branch: no second
    /// resume line for a skip.
    #[test]
    fn rr1_in_01_skip_credit_clears_the_held_topup() {
        let mut r = rig(8192, 0, false);
        playing_session(&mut r);
        pause(&r);
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
        for _ in 0..10 {
            pcm_packet(&mut r);
        }
        let line_before = r.sink.last_resume_line.clone().unwrap_or_default();
        assert!(line_before.contains("reason=topup"), "got {line_before}");
        let _gen = r.skip_mark.arm(0, Instant::now()); // /control/next
        r.skip_mark.note_landing();
        r.track_gen.fetch_add(1, Ordering::AcqRel);
        pcm_packet(&mut r); // the boundary write: skip credit
        assert!(r.sink.topup_held.is_none(), "the skip credit replaced the top-up");
        for _ in 0..5 {
            pcm_packet(&mut r);
        }
        r.burst.arm(); // the skip's own GET, after the boundary
        pcm_packet(&mut r);
        let line_after = r.sink.last_resume_line.clone().unwrap_or_default();
        assert_eq!(line_after, line_before, "no second resume line for a skip");
        assert!(r.sink.skip_credit_at.is_none(), "the arm consumed the skip's own credit mark");
    }

    #[allow(dead_code)]
    fn unused_for_later_cells() {
        let _ = (OTHER, frames(Duration::ZERO), track_changed_event as fn(&str) -> PlayerEvent);
    }
}

/// 101.1-08 (repair, GH #251): the resume lag stamp. An LMS-side resume unpauses the player (strm-u)
/// first and posts `/control/play` after it; the helper starts later and the player plays unfed
/// meanwhile (316 ms in run 2 pause 9 of the mixed10 runs, 2..7 ms normally). The stamp of the
/// `/control/play` receipt lets the top-up charge that time against held, so it grows by it.
#[cfg(test)]
mod resume_lag_1011_08 {
    use super::sink_test_support::*;
    use super::*;

    const TRACK: &str = "4uLU6hMCjMI75M1A2tKUQC";
    const CAP: u64 = BURST_CREDIT_FRAMES;

    fn ms(n: u64) -> u64 {
        n * 44_100 / 1000
    }

    fn uri(id: &str) -> librespot_core::SpotifyUri {
        librespot_core::SpotifyUri::from_uri(&format!("spotify:track:{id}")).unwrap()
    }

    /// What the dispatcher does on PlayerEvent::Paused.
    fn pause(r: &Rig) {
        let ev = PlayerEvent::Paused { play_request_id: 1, track_id: uri(TRACK), position_ms: 0 };
        let mut cur = Some(TRACK.to_string());
        advance_connect_track_generation(&ev, &mut cur, &r.track_gen, &r.skip_mark);
    }

    fn pcm_packet(r: &mut Rig) {
        let mut conv = Converter::new(None);
        let samples = vec![0.0f64; 2205 * NUM_CHANNELS as usize];
        r.sink.write(AudioPacket::Samples(samples), &mut conv).unwrap();
    }

    /// PCM sink, session start credit granted, `packets` packets of 2205 frames written back to
    /// back: with 20 packets the sink is 1 s ahead of wall time.
    fn pcm_ahead(packets: usize) -> Rig {
        let mut r = rig(256, 0, false);
        r.burst.arm();
        r.sink.start().unwrap();
        for _ in 0..packets {
            pcm_packet(&mut r);
        }
        r
    }

    /// `age` ago, the receipt of a `/control/play`.
    fn stamp_ago(age: Duration) -> Instant {
        Instant::now().checked_sub(age).expect("monotonic clock far enough from its origin")
    }

    /// A pause, then (when `play_age` is set) the receipt of /control/play that old, then the
    /// stop()/start() of the resume, `gap` of nothing (the first write comes late) and the first
    /// write. Returns the rig and its resume line.
    fn resumed_gap(packets: usize, play_age: Option<Duration>, gap: Duration) -> (Rig, String) {
        let mut r = pcm_ahead(packets);
        pause(&r);
        r.sink.stop().unwrap();
        if let Some(age) = play_age {
            r.skip_mark.note_play_receipt(stamp_ago(age));
        }
        r.sink.start().unwrap();
        if !gap.is_zero() {
            std::thread::sleep(gap);
        }
        pcm_packet(&mut r);
        let line = r.sink.last_resume_line.clone().expect("a resume line was written");
        (r, line)
    }

    fn resumed(packets: usize, play_age: Option<Duration>) -> (Rig, String) {
        resumed_gap(packets, play_age, Duration::ZERO)
    }

    /// The `lag=` field of a resume line: "none", "<ms>ms" or "0ms capped=<ms>ms".
    fn lag_field(line: &str) -> String {
        line.rsplit(" lag=").next().expect("a lag field").to_string()
    }

    /// The charged lag of the line in ms (0 for none and capped).
    fn lag_ms(line: &str) -> u64 {
        let f = lag_field(line);
        if f == "none" || f.contains("capped") {
            return 0;
        }
        f.trim_end_matches("ms").parse().unwrap_or_else(|_| panic!("lag field of {line}"))
    }

    #[test]
    fn lag_table() {
        assert_eq!(resume_lag(None), ResumeLag::NoStamp, "an app resume has no stamp");
        assert_eq!(resume_lag(Some(Duration::ZERO)), ResumeLag::Charged(0));
        let f = resume_lag(Some(Duration::from_millis(316))).frames();
        assert!(f.abs_diff(ms(316)) <= 1, "316 ms read {f} frames");
        assert_eq!(resume_lag(Some(RESUME_LAG_MAX)), ResumeLag::Charged(ms(1000)), "the bound itself still counts");
        assert_eq!(
            resume_lag(Some(RESUME_LAG_MAX + Duration::from_millis(1))),
            ResumeLag::Capped(1001),
            "a stale stamp grants nothing and is named"
        );
        assert_eq!(resume_lag(Some(Duration::from_secs(60))), ResumeLag::Capped(60_000));
        assert_eq!(ResumeLag::Capped(60_000).frames(), 0);
        assert_eq!(ResumeLag::NoStamp.frames(), 0);
    }

    #[test]
    fn topup_lag_zero_is_the_old_topup() {
        let grid = [0u64, 1, 4_410, 13_230, 44_100, CAP - 1, CAP, CAP + 1, 2 * CAP];
        for &b in &grid {
            for &d in &grid {
                for &f in &grid {
                    assert_eq!(resume_topup_lag(b, d, 0, f), resume_topup(b, d, f), "b={b} d={d} f={f}");
                }
            }
        }
    }

    /// Run 2 pause 9: lead_at_stop 2232 ms, drain 290 ms, lag 316 ms. The top-up grows by the lag.
    #[test]
    fn topup_lag_316ms_grows_the_credit_by_the_lag() {
        let b_stop = CAP;
        let (held0, top0) = resume_topup_lag(b_stop, RESUME_DRAIN_EST_FRAMES, 0, 0);
        let lag = ms(316);
        let (held, top) = resume_topup_lag(b_stop, RESUME_DRAIN_EST_FRAMES, lag, 0);
        assert_eq!(held, held0 - lag);
        assert_eq!(top, top0 + lag, "the credit grows by 316 ms of frames");
        assert_eq!(held + top, CAP, "held + credit stays at the cap");
    }

    #[test]
    fn topup_lag_never_exceeds_the_cap() {
        let grid = [0u64, 1, 4_410, 13_230, 44_100, CAP - 1, CAP, CAP + 1, 2 * CAP];
        for &b in &grid {
            for &d in &grid {
                for &l in &grid {
                    for &f in &grid {
                        let (held, topup) = resume_topup_lag(b, d, l, f);
                        assert_eq!(held, b.saturating_sub(d).saturating_sub(l), "b={b} d={d} l={l} f={f}");
                        assert!(topup <= CAP, "topup {topup} above the cap: b={b} d={d} l={l} f={f}");
                        if topup > 0 {
                            assert_eq!(held + topup + f, CAP, "b={b} d={d} l={l} f={f}");
                        }
                    }
                }
            }
        }
        // a lag larger than the lead leaves held at 0 and the credit at the cap
        assert_eq!(resume_topup_lag(ms(500), RESUME_DRAIN_EST_FRAMES, ms(900), 0), (0, CAP));
    }

    #[test]
    fn resume_line_carries_the_lag_last() {
        let l = resume_line(Some(80_000), "topup", Some(CAP), Some(CAP), ResumeLag::Charged(14_000));
        assert_eq!(
            l,
            "[spoton/unified] resume: credit=80000 frames (1814ms) reason=topup lead=2232ms lead_at_stop=2232ms drain_est=290ms lag=317ms"
        );
        let none = resume_line(Some(80_000), "topup", Some(CAP), Some(CAP), ResumeLag::NoStamp);
        assert!(none.ends_with(" drain_est=290ms lag=none"), "got {none}");
        let capped = resume_line(Some(80_000), "topup", Some(CAP), Some(CAP), ResumeLag::Capped(1234));
        assert!(capped.ends_with(" drain_est=290ms lag=0ms capped=1234ms"), "got {capped}");
        for l in [&l, &none, &capped] {
            assert!(!l.contains('\u{2014}') && !l.contains('\u{2013}'));
        }
    }

    /// Lag none (an app resume, no stamp): the line and the credit are the old ones.
    #[test]
    fn no_stamp_no_lag() {
        let (r, line) = resumed(20, None);
        assert!(line.contains(" reason=topup "), "got {line}");
        assert_eq!(lag_field(&line), "none", "got {line}");
        let b_stop = r.sink.lead_at_stop.expect("lead at stop");
        let (held, topup) = resume_topup(b_stop, RESUME_DRAIN_EST_FRAMES, 0);
        assert_eq!(r.sink.lead_carry_frames, held);
        assert_eq!(r.sink.credit_frames, topup);
    }

    /// The 316 ms case through the sink: held loses the lag, the credit gains it. The credit is
    /// compared with the plain top-up (a lag ignored in the credit fails here).
    #[test]
    fn stamp_of_316ms_is_charged_against_held() {
        let (r, line) = resumed(20, Some(Duration::from_millis(316)));
        assert!(line.contains(" reason=topup "), "got {line}");
        let b_stop = r.sink.lead_at_stop.expect("lead at stop");
        let no_lag_held = b_stop - RESUME_DRAIN_EST_FRAMES;
        let charged = no_lag_held - r.sink.lead_carry_frames;
        assert!(
            (ms(316)..=ms(450)).contains(&charged),
            "held lost {charged} frames, expected 316..450 ms of frames"
        );
        assert!((315..=450).contains(&lag_ms(&line)), "the line names {}: {line}", lag_field(&line));
        let (_, plain_topup) = resume_topup(b_stop, RESUME_DRAIN_EST_FRAMES, 0);
        assert_eq!(r.sink.credit_frames, plain_topup + charged, "the credit grew by what held lost");
        assert!(r.sink.credit_frames >= plain_topup + ms(316), "the credit grew by at least 316 ms");
        assert_eq!(r.sink.credit_frames, CAP - r.sink.lead_carry_frames, "the credit fills to the cap");
    }

    /// WR-01: the time between start() and the first write is not lag, the pacing clock repays it.
    /// A 300 ms stamp and a 400 ms gap charge 300 ms (the first version charged 700).
    #[test]
    fn a_gap_between_start_and_the_first_write_is_not_lag() {
        let (r, line) = resumed_gap(20, Some(Duration::from_millis(300)), Duration::from_millis(400));
        assert!(line.contains(" reason=topup "), "got {line}");
        let l = lag_ms(&line);
        assert!((299..=380).contains(&l), "the line names {l} ms for a 300 ms stamp and a 400 ms gap: {line}");
        let b_stop = r.sink.lead_at_stop.expect("lead at stop");
        let (_, plain) = resume_topup(b_stop, RESUME_DRAIN_EST_FRAMES, 0);
        let extra = r.sink.credit_frames - plain;
        assert!(extra < ms(380), "the credit grew by {extra} frames, the gap was charged too");
        assert!(extra >= ms(299), "the credit grew by {extra} frames, less than the stamp");
    }

    /// A stamp above the bound grants nothing: credit as without a stamp, the line names it.
    #[test]
    fn stamp_above_the_bound_grants_nothing() {
        let (r, line) = resumed(20, Some(Duration::from_millis(1500)));
        let f = lag_field(&line);
        assert!(f.starts_with("0ms capped=15"), "the dropped stamp is named: {line}");
        let b_stop = r.sink.lead_at_stop.expect("lead at stop");
        let (held, topup) = resume_topup(b_stop, RESUME_DRAIN_EST_FRAMES, 0);
        assert_eq!(r.sink.lead_carry_frames, held);
        assert_eq!(r.sink.credit_frames, topup);
    }

    /// A Paused event clears the stamp: a /control/play that no resume answered (the player was
    /// already playing) cannot leak into the next pause.
    #[test]
    fn a_paused_event_clears_the_stamp() {
        let mut r = pcm_ahead(20);
        r.skip_mark.note_play_receipt(stamp_ago(Duration::from_millis(300)));
        pause(&r);
        assert!(r.skip_mark.take_play_stamp().is_none(), "the Paused event dropped the stamp");
        r.skip_mark.note_play_receipt(stamp_ago(Duration::from_millis(300)));
        pause(&r);
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
        pcm_packet(&mut r);
        let line = r.sink.last_resume_line.clone().expect("a resume line");
        assert_eq!(lag_field(&line), "none", "got {line}");
    }

    /// IN-01: the flag is set last, so a stamp is never found next to a flag that is newer.
    #[test]
    fn note_pause_clears_the_stamp_before_it_sets_the_flag() {
        let src = include_str!("unified.rs");
        let production = src.split("\n#[cfg(test)]\nmod ").next().expect("production part");
        let i = production.find("fn note_pause(&self) {").expect("note_pause");
        let body = &production[i..];
        let body = &body[..body.find("\n    }\n").expect("end of note_pause")];
        let clear = body.find("self.clear_play_stamp();").expect("clears the stamp");
        let flag = body.find("self.pause.store(true").expect("sets the flag");
        assert!(clear < flag, "the stamp goes first");
    }

    /// The end of a pause for good (Stopped) drops the stamp too.
    #[test]
    fn the_end_of_a_pause_clears_the_stamp() {
        let r = pcm_ahead(1);
        r.skip_mark.note_play_receipt(stamp_ago(Duration::from_millis(300)));
        r.skip_mark.clear_pause();
        assert!(r.skip_mark.take_play_stamp().is_none());
    }

    /// The stamp is taken by start(): the next resume without a /control/play has no lag.
    #[test]
    fn the_stamp_is_used_once() {
        let mut r = pcm_ahead(20);
        pause(&r);
        r.sink.stop().unwrap();
        r.skip_mark.note_play_receipt(stamp_ago(Duration::from_millis(300)));
        r.sink.start().unwrap();
        pcm_packet(&mut r);
        assert!(lag_ms(&r.sink.last_resume_line.clone().unwrap()) >= 299);
        assert!(r.skip_mark.take_play_stamp().is_none(), "start() took the stamp");
        for _ in 0..4 {
            pcm_packet(&mut r);
        }
        pause(&r);
        r.sink.stop().unwrap();
        r.sink.start().unwrap();
        pcm_packet(&mut r);
        assert_eq!(lag_field(&r.sink.last_resume_line.clone().unwrap()), "none", "second resume: no stamp, no lag");
    }

    /// A resume without a pause flag grants nothing and takes the stamp away: it cannot reach
    /// a later resume.
    #[test]
    fn stamp_without_pause_flag_is_taken_and_charges_nothing() {
        let mut r = pcm_ahead(20);
        r.sink.stop().unwrap();
        r.skip_mark.note_play_receipt(stamp_ago(Duration::from_millis(300)));
        r.sink.start().unwrap();
        assert_eq!(r.sink.resume_lag, ResumeLag::NoStamp, "no pause flag, the stamp is not used");
        assert!(r.skip_mark.take_play_stamp().is_none(), "start() took the stamp all the same");
        pcm_packet(&mut r);
        let line = r.sink.last_resume_line.clone().expect("a resume line");
        assert!(line.contains("reason=no_pause"), "got {line}");
        assert_eq!(lag_field(&line), "none", "got {line}");
        assert_eq!(r.sink.credit_frames, 0);
    }

    /// A landing while paused (a skip, a new session) leaves the lead of the stop() with other
    /// audio: no model, no top-up, the stamp charges nothing.
    #[test]
    fn stamp_with_a_landing_while_paused_charges_nothing() {
        let mut r = pcm_ahead(20);
        pause(&r);
        r.sink.stop().unwrap();
        r.skip_mark.invalidate_lead();
        r.skip_mark.note_play_receipt(stamp_ago(Duration::from_millis(300)));
        r.sink.start().unwrap();
        pcm_packet(&mut r);
        let line = r.sink.last_resume_line.clone().expect("a resume line");
        assert!(line.contains("reason=no_model"), "got {line}");
        assert_eq!(lag_field(&line), "none", "got {line}");
        assert_eq!(r.sink.credit_frames, 0);
    }

    /// A relay arm at the first write wins over the top-up; the stamp is not charged.
    #[test]
    fn stamp_with_a_relay_arm_charges_nothing() {
        let mut r = pcm_ahead(20);
        pause(&r);
        r.sink.stop().unwrap();
        r.skip_mark.note_play_receipt(stamp_ago(Duration::from_millis(300)));
        r.sink.start().unwrap();
        r.burst.arm(); // LMS re-opened /stream for the resume
        pcm_packet(&mut r);
        let line = r.sink.last_resume_line.clone().expect("a resume line");
        assert!(line.contains("reason=arm"), "got {line}");
        assert_eq!(lag_field(&line), "none", "got {line}");
    }

    /// The cap bounds the credit: a lead at stop above the drain but below drain + lag leaves held
    /// at 0 and the credit at the cap, never above it. Without the lag held would be above 0.
    #[test]
    fn cap_bounds_the_credit_with_a_large_lag() {
        let (r, line) = resumed(10, Some(Duration::from_millis(900)));
        assert!(line.contains(" reason=topup "), "got {line}");
        let b_stop = r.sink.lead_at_stop.expect("lead at stop");
        assert!(b_stop > RESUME_DRAIN_EST_FRAMES, "without the lag held would be {}", b_stop.saturating_sub(RESUME_DRAIN_EST_FRAMES));
        assert!(b_stop < RESUME_DRAIN_EST_FRAMES + ms(900), "the lag is larger than what is left of the lead");
        assert_eq!(r.sink.lead_carry_frames, 0, "held is floored at 0");
        assert_eq!(r.sink.credit_frames, CAP, "the credit is the cap, not above it");
    }

    /// Wiring guard: the control handler stamps the receipt of /control/play inside the play arm,
    /// before it dispatches, with the instant taken before the dispatch call.
    #[test]
    fn the_control_handler_stamps_the_play_receipt() {
        let src = include_str!("unified.rs");
        let production = src.split("\n#[cfg(test)]\nmod ").next().expect("production part");
        assert_eq!(production.matches("skip_mark.note_play_receipt(").count(), 1, "one stamp site in the control handler");
        let i = production.find("\"play\" => {\n").expect("play arm");
        let arm = &production[i..];
        let arm = &arm[..arm.find("\"next\" =>").expect("next arm")];
        let stamp = arm.find("skip_mark.note_play_receipt(play_received)").expect("the play arm stamps the receipt instant");
        let send = arm.find("spirc.play()").expect("the play arm dispatches");
        assert!(stamp < send, "stamp before the dispatch");
        let recv = production.find("let play_received = Instant::now();").expect("receipt instant");
        assert!(recv < production.find("dispatch_with_skip_mark(\n").expect("dispatch call"), "taken before the dispatch");
    }
}
