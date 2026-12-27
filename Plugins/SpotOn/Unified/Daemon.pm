package Plugins::SpotOn::Unified::Daemon;

use strict;
use warnings;

use base qw(Slim::Utils::Accessor);

use Fcntl qw(:mode);
use File::Glob qw(bsd_glob);
use File::Spec::Functions qw(catdir catfile);
use File::Temp qw(tempfile);
use MIME::Base64 qw(encode_base64);

use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Timers;
use Time::HiRes;

# Disable discovery mode if we have to restart more than x times in y minutes.
# Uses the Connect::Daemon crash-loop pattern (per-player discoveryDisabledByCrashLoop flag).
use constant MAX_FAILURES_BEFORE_DISABLE_DISCOVERY => 3;
use constant MAX_INTERVAL_BEFORE_DISABLE_DISCOVERY => 5 * 60;

# Cooldown duration before re-enabling discovery after crash-loop (D-02: 30 minutes)
use constant DISCOVERY_COOLDOWN_SECONDS => 1800;

# 74b-04 (D-17, T-74b-15): upper bound of the librespot audio cache per account
# directory. The binary ignores --disable-audio-cache and passes no size limit
# to its cache, so SpotOn bounds the cache from Perl at daemon start. Not
# configurable: librespot is the fallback backend and the cache is only a
# performance aid.
use constant AUDIO_CACHE_LIMIT_BYTES => 1024 * 1024 * 1024;

# M12: async port-announcement poll — 0.1s interval, 100 attempts (10s cap).
# Replaces the old synchronous usleep loop that blocked the LMS event loop.
use constant PORT_POLL_INTERVAL     => 0.1;
use constant PORT_POLL_MAX_ATTEMPTS => 100;
# 79-61 (FULL-2 WR-07): a foreign spoton-port-* file is swept only when it is
# older than any announcement window can be (10 s poll, 3 s stagger).
use constant PORT_FILE_STALE_SECONDS => 60;

__PACKAGE__->mk_accessor( rw => qw(
	id
	mac
	name
	cache
	_accountId
	_connectEnabled
	_passthrough
	_bitrate
	_lastSeen
	_proc
	_startTimes
	_streamPort
	_stderrFh
	_stderrStartOffset
	_healthCheckCount
	_lastHealthSession
	_portTmpfile
	_portPollAttempts
	_portWaitStart
	_stoppedDeliberately
	_stderrFile
) );
# NOTE: _lastHealthRestart accessor removed (H9) — health-restart rate-limit
# timestamps now live in DaemonManager's package-level %lastHealthRestart
# (keyed by MAC) so they survive stopHelper's object deletion.

# NOTE: No _streamMode accessor (unified daemon is always streaming when alive)
# NOTE: No _streamStartTimes (single crash-loop check, no separate stream check)
# NOTE: No _spotifyId (not needed for unified mode)

my $prefs       = preferences('plugin.spoton');
my $serverPrefs = preferences('server');
my $log         = logger('plugin.spoton');


# 84-07 (SEAM-6.2): which backend this daemon belongs to. DaemonManager's
# `isa('...SoloistDaemon')` sites become `backendName eq 'soloist'` (84-08).
sub backendName { return 'librespot'; }

sub new {
	my ($class, $id) = @_;

	my $self = $class->SUPER::new();

	$self->mac($id);
	$id =~ s/://g;
	$self->id($id);
	$self->_startTimes([]);
	$self->_healthCheckCount(0);
	$self->start();

	return $self;
}

# _pruneAudioCache($invocant, $dir, $limit) -- 74b-04 (D-17, T-74b-14):
# delete the oldest audio cache files (by mtime) until the total is at or
# below $limit; returns (deleted count, freed bytes). Layout (librespot-core
# core/src/cache.rs file_path): <dir>/<first two hex chars>/<remaining 38 hex
# chars>. ONLY such files count and may be deleted: a directory entry must be
# a real directory (lstat, symlinks are never followed) named by exactly two
# lowercase hex characters, a file in it a regular file (lstat) named by
# exactly 38 lowercase hex characters. credentials.json, volume and every
# other file stay. Never dies: any error ends in (0, 0) or the partial result.
sub _pruneAudioCache {
	my ($invocant, $dir, $limit) = @_;
	$limit = AUDIO_CACHE_LIMIT_BYTES unless defined $limit;

	my ($deleted, $freed) = (0, 0);
	eval {
		return unless defined $dir && length $dir && -d $dir;

		opendir(my $dh, $dir) or die "opendir $dir: $!";
		my @subdirs = grep { /\A[0-9a-f]{2}\z/ } readdir($dh);
		closedir($dh);

		my @files;
		my $total = 0;
		for my $sub (@subdirs) {
			my $subPath = catdir($dir, $sub);
			my @st = lstat($subPath) or next;
			next unless S_ISDIR($st[2]);

			opendir(my $sdh, $subPath) or next;
			my @names = grep { /\A[0-9a-f]{38}\z/ } readdir($sdh);
			closedir($sdh);

			for my $name (@names) {
				my $path = catfile($subPath, $name);
				my @fst = lstat($path) or next;
				next unless S_ISREG($fst[2]);
				push @files, [ $fst[9], $path, $fst[7] ];
				$total += $fst[7];
			}
		}

		return if $total <= $limit;

		for my $f (sort { $a->[0] <=> $b->[0] || $a->[1] cmp $b->[1] } @files) {
			last if $total <= $limit;
			if (unlink $f->[1]) {
				$total   -= $f->[2];
				$freed   += $f->[2];
				$deleted++;
			}
			else {
				$log->warn("SpotOn Unified daemon: cannot prune cache file $f->[1]: $!");
			}
		}
		1;
	};
	$log->warn("SpotOn Unified daemon: audio cache prune error: $@") if $@;

	main::INFOLOG && $log->is_info && $log->info(
		"SpotOn Unified daemon: audio cache prune of " . ($dir // '?') . ": $deleted file(s), $freed bytes freed"
	) if $deleted;

	return ($deleted, $freed);
}

# _openStderrLog($file, $diagMode)
# Opens the daemon stderr log in append mode, always (GH #220): a truncation
# by path (Clear logs) then leaves the child's fd writing at EOF instead of
# at its old offset, so no NUL-filled hole appears. Non-diagnostic mode
# empties the file at open, which bounds growth structurally. Returns the
# handle, or undef when the file cannot be opened.
sub _openStderrLog {
	my ($file, $diagMode) = @_;

	my $fh;
	unless (open($fh, '>>', $file)) {
		$log->warn("Cannot open stderr log $file: $!");
		return undef;
	}
	if (!$diagMode && !truncate($fh, 0)) {
		$log->warn("Cannot truncate stderr log $file: $!");
	}
	return $fh;
}

sub start {
	my $self = shift;

	require Proc::Background;

	my $helperPath = Plugins::SpotOn::Helper->get();
	my $client     = Slim::Player::Client::getClient($self->mac);

	unless ($helperPath) {
		$log->warn("SpotOn Unified daemon: no helper binary found, cannot start");
		return;
	}

	unless ($client) {
		$log->warn("SpotOn Unified daemon: no client found for MAC " . $self->mac);
		return;
	}

	# GH #143: static group suffix instead of composed syncname; single
	# source of truth lives in DaemonManager::deviceNameForClient (CON-06).
	require Plugins::SpotOn::Unified::DaemonManager;
	$self->name(Plugins::SpotOn::Unified::DaemonManager->deviceNameForClient($client));

	# CON-01: Use account-level cache dir for Unified daemon credentials.
	my $activeAccountId = $prefs->get('activeAccount') || '';
	my $cacheDir = $activeAccountId
		? catdir($serverPrefs->get('cachedir'), 'spoton', $activeAccountId)
		: catdir($serverPrefs->get('cachedir'), 'spoton');
	$self->cache($cacheDir);
	$self->_accountId($activeAccountId);

	# 74b-04 (D-17): bound the audio cache of the account dir. Only with an
	# active account (without one the dir is the shared spoton dir); a prune
	# problem never blocks the daemon start.
	if ($activeAccountId) {
		eval { $self->_pruneAudioCache($cacheDir, AUDIO_CACHE_LIMIT_BYTES); 1 }
			or $log->warn("SpotOn Unified daemon: audio cache prune failed: " . ($@ || 'unknown error'));
	}

	# Clear stream port before attempt (WR-04: stale _streamPort after failed restart)
	$self->_streamPort(undef);

	# Crash-loop check — return early if too many crashes in a short window
	$self->_checkStartTimes();

	my @helperArgs = (
		'-c', $self->cache,
		'--unified',
		'--disable-audio-cache',
		'--player-mac', $self->mac,
	);

	# D-01: Passthrough applies to the whole daemon (Browse AND Connect),
	# independent of whether Connect is enabled. Resolve via shared capability
	# function (D-04/D-05/D-08).
	require Plugins::SpotOn::Unified::DaemonManager;
	my $wantPassthrough = Plugins::SpotOn::Unified::DaemonManager->resolvePassthroughForClient($client) ? 1 : 0;
	$self->_passthrough($wantPassthrough);
	push @helperArgs, '--passthrough' if $wantPassthrough;

	# Issue #97: pass effective bitrate to daemon
	require Plugins::SpotOn::Plugin;
	my $bitrate = Plugins::SpotOn::Plugin->_bitrateConfigForClient($client);
	$self->_bitrate($bitrate);
	push @helperArgs, '--bitrate', $bitrate;

	push @helperArgs, '--enable-volume-normalisation' if $prefs->get('normalization');

	# D-07 / D-01: Connect is conditional on per-player toggle.
	# The unified daemon always starts (credential-gated), but --enable-connect
	# is only passed when Spotify Connect is enabled for this player.
	my $connectEnabled = $prefs->client($client)->get('enableSpotifyConnect')
		// $prefs->get('enableSpotifyConnect');
	$self->_connectEnabled($connectEnabled ? 1 : 0);

	if ($connectEnabled) {
		# Spirc device name (required for Connect registration)
		push @helperArgs, '-n', $self->name;
		push @helperArgs, '--enable-connect';
		push @helperArgs, '--lms',
			Slim::Utils::Network::serverAddr() . ':' . $serverPrefs->get('httpport');

		# Per-player discovery flag evaluation (D-05: crash-loop flag overrides user checkbox):
		# 1. discoveryDisabledByCrashLoop per-player (highest priority — crash protection)
		# 2. disableDiscovery per-player          (user checkbox)
		# 3. disableDiscovery global              (fallback for players without per-player pref)
		my $disableDiscovery = ($client && $prefs->client($client)->get('discoveryDisabledByCrashLoop'))
		    || ($client && $prefs->client($client)->get('disableDiscovery'))
		    || $prefs->get('disableDiscovery');
		push @helperArgs, '--disable-discovery' if $disableDiscovery;

		# GH #131: sync groups need excess delivery bandwidth. LMS drift
		# correction (_CheckSync skipAhead) discards audio, and _Rebuffer's
		# hardcoded 5s threshold (Slim::Player::Player::rebuffer) cannot fill
		# faster than 1x real-time from the CON-14 rate-limited /stream with
		# the default 2000 ms headroom — result: 1s-play/10-20s-pause stutter
		# cycles on mixed sync groups. 5000 ms (low end of the issue's
		# 5000-10000 range) satisfies the rebuffer threshold while keeping
		# Spotify-app transport latency acceptable. Trade-off: pause/skip from
		# the Spotify app takes up to ~5s longer to be audible on the group.
		# Spawn-time limitation: a player that joins a sync group AFTER the
		# daemon spawned keeps the 2000 ms default until the next daemon
		# restart — deliberately NOT restart-on-sync-change, per the Phase 63
		# GH #143 decision (sync-membership changes must not bounce daemons).
		if ($client->isSynced() && $client->model ne 'group') {
			push @helperArgs, '--buffer-latency-ms', 5000;
		}

		# GH #144: the binary now uses a PassthroughMixer that tracks
		# volume for the Spotify slider / VolumeChanged events but never
		# attenuates decoded samples -- LMS/squeezelite is the single
		# attenuator in every mode. No --volume-ctrl flag is needed or
		# sent; --initial-volume is purely cosmetic slider seeding on the
		# 0-100 scale (GH #144, GH #137). This also resolves GH #144
		# sub-issue 3 (sync-group master digitalVolumeControl read
		# without group aggregation) by construction: the pref below now
		# only ever influences the cosmetic initial slider value, never
		# audio attenuation semantics for the group.
		if ( Plugins::SpotOn::Helper->getCapability('passthrough-mixer') ) {
			my $digitalVolume = $serverPrefs->client($client)->get('digitalVolumeControl');
			if (defined $digitalVolume && !$digitalVolume) {
				push @helperArgs, '--initial-volume', 100;
			} else {
				push @helperArgs, '--initial-volume', int($client->volume // 50);
			}
		} else {
			# Legacy path for pre-passthrough-mixer binaries (mixed-version
			# installs). Kept verbatim from the pre-GH #144 implementation.
			#
			# CON-02 / P-50 / GH #137: Volume mode depends on the player's
			# Digital Volume Control server pref.
			#
			# digitalVolumeControl=0 (disabled -- external amp / fixed-output):
			#   --volume-ctrl fixed -- librespot outputs full-scale PCM; the
			#   Spotify-app volume slider still sends /control/volume to
			#   Connect.pm which forwards to LMS, but under VolumeCtrl::Fixed
			#   the mixer applies no attenuation -- audio stays bit-perfect.
			#   --initial-volume 100 seeds the Spotify app slider to 100%
			#   (attenuation is a no-op under VolumeCtrl::Fixed; cosmetic only).
			#   NOTE: flag is 0-100 scale (u8), NOT 0-65535 -- daemon scales internally.
			#
			# digitalVolumeControl=1 or undefined (enabled, or player never
			# stored the pref -- ClientV5 migration defaults to 1):
			#   --volume-ctrl linear -- matches squeezelite's SoftMixer linear
			#   curve so LMS volume maps 1:1 to librespot volume.
			#   --initial-volume seeds librespot with the current LMS player
			#   volume so the Spotify app shows the correct value immediately.
			my $digitalVolume = $serverPrefs->client($client)->get('digitalVolumeControl');
			if (defined $digitalVolume && !$digitalVolume) {
				push @helperArgs, '--volume-ctrl', 'fixed';
				push @helperArgs, '--initial-volume', 100;
			} else {
				push @helperArgs, '--volume-ctrl', 'linear';
				push @helperArgs, '--initial-volume', int($client->volume // 50);
			}
		}

		# D-09: Pass --autoplay on/off based on per-player pref, gated on binary capability
		if ( Plugins::SpotOn::Helper->getCapability('autoplay') ) {
			my $enableAutoplay = $prefs->client($client)->get('enableAutoplay');
			$enableAutoplay = 1 unless defined $enableAutoplay;  # D-08: default on
			push @helperArgs, '--autoplay', ($enableAutoplay ? 'on' : 'off');
		}
	}

	# T-29-07: no credentials in logs — argv no longer carries any.
	if (main::INFOLOG && $log->is_info) {
		$log->info("Starting SpotOn Unified daemon:\n$helperPath " . join(' ', @helperArgs));
	}

	# H10/T-46-01: LMS credentials are passed via the SPOTON_LMS_AUTH env var
	# (set in the env block below, deleted immediately after spawn) — argv is
	# world-readable via /proc/<pid>/cmdline and `ps`. The env var must never
	# be logged (T-29-07 discipline).

	# Tempfile for synchronous port capture (cross-platform: IO::Select on pipes
	# fails on Windows where select() only works on sockets).
	my ($port_fh, $port_tmpfile);
	eval {
		($port_fh, $port_tmpfile) = tempfile('spoton-port-XXXX',
			DIR => catdir($serverPrefs->get('cachedir'), 'spoton'),
			UNLINK => 0,
		);
	};
	if ($@ || !$port_tmpfile) {
		$log->error("tempfile() failed for port capture: $@");
		if ($INC{'Plugins/SpotOn/Status.pm'}) {
			Plugins::SpotOn::Status->recordError('error', 'Daemon', "tempfile failed: $@");
		}
		return;
	}

	# Pitfall 1 (Phase 51): stderr is ALWAYS captured to the same per-daemon
	# file, independent of diagnosticMode - D-03's credential-error detection
	# (isCredentialError) must be able to read stderr text in the DEFAULT
	# (non-diagnostic) configuration, not just when diagnosticMode is on.
	# The file is always opened in append mode so a later truncation by Clear
	# logs (GH #220) leaves no sparse hole: the child's fd writes at EOF.
	# Non-diagnostic mode truncates at start to bound growth (the non-diagnostic
	# RUST_LOG level emits only a handful of lines per run); diagnostic mode
	# keeps earlier runs (T-29-09).
	my $diagMode = $prefs->get('diagnosticMode');
	my $stderrFile = catfile($serverPrefs->get('cachedir'), 'spoton', $self->id . '-unified.log');
	my $stderr_fh = _openStderrLog($stderrFile, $diagMode);
	undef $stderrFile unless $stderr_fh;

	# WR-01: Windows open() doesn't share FILE_SHARE_DELETE, so a
	# parent-held handle blocks unlink() of the daemon log file (Clear
	# Logs in Settings would fail for every running daemon). Close the
	# handle immediately after truncation/append — stderrTail() reads
	# the file by path, not via this handle, so functionality is
	# unaffected. Non-Windows keeps the handle open for Proc::Background
	# stderr redirection.
	if (main::ISWINDOWS && $stderr_fh) {
		close($stderr_fh);
		$stderr_fh = undef;
	}

	# T-29-09 / Pitfall 7 (MANDATORY): Temporarily untie STDERR before fork so
	# Proc::Background can dup2 it in the child. LMS ties STDERR to
	# Slim::Utils::Log::Trapper (no OPEN method) — the child would die on
	# 'open STDERR, ">>&N"' dispatch if STDERR remains tied during fork.
	# Untie here (parent only, for the fork window) and re-tie immediately after spawn.
	my $had_stderr_tie = defined tied(*STDERR);
	untie *STDERR if $had_stderr_tie;

	# 98-09 (D-08 point 5, D-20): the normal filter opens ONE extra target, the fork's session-shutdown line
	# (`Shutdown: Invalidating session reason=..`). env_filter matches by longest prefix, so every other
	# librespot_core info line (`Authenticated as <user>`) stays filtered.
	$ENV{RUST_LOG} = $diagMode ? 'spoton=debug,librespot_connect=debug,librespot_core=debug,librespot=info' : 'spoton=info,librespot=warn,librespot_core::session::shutdown=info';
	# 98-09 (D-08 point 2): the plugin $VERSION for the helper's `effective settings:` start line. Exists only
	# around the spawn (deleted below); the helper restricts it to [0-9A-Za-z.+-], 32 characters.
	$ENV{SPOTON_PLUGIN_VERSION} = $Plugins::SpotOn::Plugin::VERSION // 'unknown';

	close($port_fh);

	# SPOTON_PORT_FILE: tell the daemon to write its port to a file directly.
	# Always set as primary mechanism — Proc::Background stdout redirect
	# fails in Docker/s6 and Windows service environments.
	$ENV{SPOTON_PORT_FILE} = $port_tmpfile;
	# SPOTON_LOG_FILE only when Proc::Background can't redirect stderr
	$ENV{SPOTON_LOG_FILE} = $stderrFile if $stderrFile && main::ISWINDOWS;
	# H10: credentials via env (see comment above) — same gate as the old argv path
	if ($connectEnabled && $serverPrefs->get('authorize')) {
		$ENV{SPOTON_LMS_AUTH} = encode_base64(sprintf("%s:%s",
			$serverPrefs->get('username'),
			$serverPrefs->get('password')), '');
	}

	eval {
		$self->_proc( Proc::Background->new(
			{ 'die_upon_destroy' => 1,
			  (main::ISWINDOWS ? () : (stdout => $port_tmpfile)),
			  ($stderr_fh && !main::ISWINDOWS ? (stderr => $stderr_fh) : ()) },
			$helperPath,
			@helperArgs,
		) );
	};

	delete $ENV{SPOTON_PORT_FILE};
	delete $ENV{SPOTON_LOG_FILE};
	delete $ENV{SPOTON_LMS_AUTH};   # H10: never leave credentials in LMS's environment

	delete $ENV{RUST_LOG};
	delete $ENV{SPOTON_PLUGIN_VERSION};

	# Re-tie STDERR to LMS log trapper immediately after spawn
	tie *STDERR, 'Slim::Utils::Log::Trapper' if $had_stderr_tie;

	if ($@ || !$self->_proc) {
		$log->warn("Failed to launch SpotOn Unified daemon: $@");
		unlink $port_tmpfile;
		$self->_streamPort(undef);
		return;
	}

	# Store stderr file handle as accessor to prevent premature GC (Pitfall 3)
	$self->_stderrFh($stderr_fh) if $stderr_fh;
	$self->_stderrFile($stderrFile);

	# WR-03: record file size at spawn time so stderrTail() only reads bytes
	# from the current run. In append mode (diagnosticMode ON), the file
	# accumulates across daemon runs; without this offset, stderrTail would
	# misclassify unrelated crashes by reading error text from earlier runs.
	$self->_stderrStartOffset($stderrFile && -f $stderrFile ? (-s $stderrFile || 0) : 0);

	main::INFOLOG && $log->is_info && $stderrFile && $log->info(
		"SpotOn Unified daemon stderr logged to $stderrFile"
	);

	# M12: Poll the tempfile for the port announcement ASYNCHRONOUSLY via
	# timer (0.1s interval, 50 attempts = 5s cap). The old synchronous usleep
	# loop blocked the LMS event loop for up to 5s per daemon start (multiple
	# players = serialized multi-second freezes). Contract check: every port
	# consumer already guards with `alive && _streamPort` and tolerates a
	# not-yet-known port; the async failure path kills the daemon so the
	# 5s _streamAlivePoll restarts it, feeding the same crash-loop accounting
	# (_checkStartTimes) as the old synchronous failure path.
	# The daemon writes stream_port=N to stdout, which Proc::Background
	# redirects to the tempfile (or SPOTON_PORT_FILE writes it directly).
	$self->_portTmpfile($port_tmpfile);
	$self->_portPollAttempts(0);
	$self->_portWaitStart(Time::HiRes::time());
	Slim::Utils::Timers::killTimers($self, \&_pollPortFile);
	Slim::Utils::Timers::setTimer($self, Time::HiRes::time() + PORT_POLL_INTERVAL, \&_pollPortFile);
}

# M12: timer callback — completion continuation for the port announcement.
# Handles success (parse + set _streamPort), daemon death, and timeout.
sub _pollPortFile {
	my $self = shift;

	my $port_tmpfile = $self->_portTmpfile;
	return unless $port_tmpfile;   # stop() cleared state — nothing to do

	my $attempts = ($self->_portPollAttempts || 0) + 1;
	$self->_portPollAttempts($attempts);

	my $port_line;
	if (-s $port_tmpfile) {
		if (open(my $pfh, '<', $port_tmpfile)) {
			$port_line = readline($pfh);
			close($pfh);
			undef $port_line
				unless defined $port_line && $port_line =~ /stream_port=\d+\s*$/;
		}
	}

	my $procAlive = $self->_proc && $self->_proc->alive;

	# Not there yet, daemon still starting, attempts remain — poll again.
	if (!defined $port_line && $procAlive && $attempts < PORT_POLL_MAX_ATTEMPTS) {
		Slim::Utils::Timers::setTimer($self,
			Time::HiRes::time() + PORT_POLL_INTERVAL, \&_pollPortFile);
		return;
	}

	# Completion (success, daemon death, or timeout).
	$self->_portTmpfile(undef);

	# Clean up tempfile. On Windows the daemon may still hold the FD open
	# (no POSIX unlink semantics), so unlink can fail — stale files are
	# cleaned up by a later poll's completion via the glob below.
	# W1: bsd_glob — plain glob() splits its argument on whitespace and
	# silently fails for cache paths with spaces (e.g. C:\Program Files\...).
	# 79-61 (FULL-2 WR-07): the glob removes only files older than
	# PORT_FILE_STALE_SECONDS. A younger spoton-port-* file may belong to
	# another daemon still inside its announcement window (staggered 3 s,
	# polled up to 10 s); deleting it made that daemon time out and get
	# killed as a crash. Same 60 s rule as DaemonManager's Soloist sweep.
	unlink $port_tmpfile;
	for my $stale (bsd_glob(catfile(catdir($serverPrefs->get('cachedir'), 'spoton'), 'spoton-port-*'))) {
		my $mtime = (stat($stale))[9];
		next unless defined $mtime && time() - $mtime > PORT_FILE_STALE_SECONDS;
		unlink $stale;
	}

	if (!defined $port_line || $port_line !~ /^stream_port=(\d+)/) {
		my $reason = defined $port_line ? "unexpected output: $port_line"
		           : ($procAlive ? "timeout" : "daemon exited");
		$log->warn("SpotOn Unified daemon did not announce HTTP stream port ($reason) - aborting");
		$self->_terminateProc if $self->_proc && $self->_proc->alive;    # 79-61 (FULL-2 WR-01)
		$self->_streamPort(undef);
		return;
	}

	$self->_streamPort($1 + 0);
	$log->warn(sprintf("[DIAG] unified_port_announce: mac=%s port=%d wait_ms=%.0f",
		$self->mac, $self->_streamPort,
		(Time::HiRes::time() - ($self->_portWaitStart || Time::HiRes::time())) * 1000))
		if $prefs->get('diagnosticMode');

	main::INFOLOG && $log->is_info && $log->info(
		"SpotOn Unified daemon started, stream port=" . $self->_streamPort
	);
	$log->warn("[DIAG] daemon_start: mac=" . $self->mac . " pid=" . ($self->pid || 'unknown')
		. " stream_port=" . $self->_streamPort . " name=" . $self->name
		. " connect_enabled=" . ($self->_connectEnabled ? 1 : 0))
		if $prefs->get('diagnosticMode');
}

sub _checkStartTimes {
	my $self = shift;

	# Crash-backoff: if more than MAX_FAILURES starts recorded within
	# MAX_INTERVAL seconds, disable discovery to prevent infinite crash loops.
	# Per-player scope: sets discoveryDisabledByCrashLoop on the player's prefs,
	# NOT the global disableDiscovery flag (D-05: crash-loop separate from user checkbox).
	if ( scalar @{$self->_startTimes} >= MAX_FAILURES_BEFORE_DISABLE_DISCOVERY ) {
		splice @{$self->_startTimes}, 0,
		       @{$self->_startTimes} - MAX_FAILURES_BEFORE_DISABLE_DISCOVERY;

		if ( time() - $self->_startTimes->[0] < MAX_INTERVAL_BEFORE_DISABLE_DISCOVERY ) {
			my $client  = Slim::Player::Client::getClient($self->mac);
			my $already = $client
				? ($prefs->client($client)->get('discoveryDisabledByCrashLoop') || 0)
				: ($prefs->get('disableDiscovery') || 0);

			unless ($already) {
				$log->warn(sprintf(
					'SpotOn Unified daemon crashed %s times within less than %s minutes - disabling discovery for %s min.',
					MAX_FAILURES_BEFORE_DISABLE_DISCOVERY,
					MAX_INTERVAL_BEFORE_DISABLE_DISCOVERY / 60,
					DISCOVERY_COOLDOWN_SECONDS / 60
				));
				$log->warn(sprintf("[DIAG] crash_loop_disable: mac=%s crash_count=%d interval=%ds cooldown=%ds",
					$self->mac, MAX_FAILURES_BEFORE_DISABLE_DISCOVERY,
					time() - $self->_startTimes->[0], DISCOVERY_COOLDOWN_SECONDS))
					if $prefs->get('diagnosticMode');

				if ($client) {
					# Per-player crash-loop flag (D-05: separate from user disableDiscovery checkbox)
					$prefs->client($client)->set('discoveryDisabledByCrashLoop', 1);
				}
				else {
					# Fallback: no client object — use global flag
					$prefs->set('disableDiscovery', 1);
				}

				# D-03: Schedule cooldown timer for auto-reset after 30 minutes
				Slim::Utils::Timers::killTimers($self->mac, \&_resetDiscoveryCooldown);
				Slim::Utils::Timers::setTimer(
					$self->mac,
					Time::HiRes::time() + DISCOVERY_COOLDOWN_SECONDS,
					\&_resetDiscoveryCooldown,
					$self->mac
				);
			}
		}
	}

	push @{$self->_startTimes}, time();
}

# D-03: Timer callback — resets crash-loop flag and restarts daemon after cooldown expires.
# Timer fires as: _resetDiscoveryCooldown($unused_timer_arg, $mac)
sub _resetDiscoveryCooldown {
	my (undef, $mac) = @_;

	my $client = Slim::Player::Client::getClient($mac);
	unless ($client) {
		$log->warn("Discovery cooldown expired for $mac but no client found - skipping reset");
		return;
	}

	main::INFOLOG && $log->is_info && $log->info(
		"Discovery cooldown expired for $mac -- re-enabling and restarting Unified daemon"
	);

	$prefs->client($client)->set('discoveryDisabledByCrashLoop', 0);
	$log->warn("[DIAG] crash_loop_reset: mac=$mac discovery_re_enabled=1")
		if $prefs->get('diagnosticMode');

	require Plugins::SpotOn::Unified::DaemonManager;
	Plugins::SpotOn::Unified::DaemonManager->stopHelper($client);
	Plugins::SpotOn::Unified::DaemonManager->startHelper($client);
}

# M12: cancel a pending port poll and remove its tempfile (daemon is going away)
sub _cancelPortPoll {
	my $self = shift;
	Slim::Utils::Timers::killTimers($self, \&_pollPortFile);
	if (my $tmp = $self->_portTmpfile) {
		unlink $tmp;
		$self->_portTmpfile(undef);
	}
}

sub stop {
	my $self = shift;

	$self->_cancelPortPoll;

	if ($self->alive) {
		main::INFOLOG && $log->is_info && $log->info(
			"Quitting SpotOn Unified daemon for " . $self->mac
		);
		$log->warn("[DIAG] daemon_stop: mac=" . $self->mac . " pid=" . ($self->pid || 'unknown')
			. " uptime=" . sprintf('%.1f', $self->uptime) . "s")
			if $prefs->get('diagnosticMode');
		# 79-61 (FULL-2 WR-01): non-blocking TERM-then-KILL, see ProcStop.
		$self->_terminateProc;
		$self->_streamPort(undef);
	}
	elsif (main::INFOLOG && $log->is_info) {
		$log->info("This Unified daemon is dead already... no need to stop it!");
	}
}

# 79-61 (FULL-2 WR-01): stop this daemon's process without blocking the
# event loop (Unified/ProcStop.pm); registered under the MAC so DaemonManager
# spawns no new daemon for the player while the old one still exits.
sub _terminateProc {
	my ($self, %o) = @_;
	require Plugins::SpotOn::Unified::ProcStop;
	return Plugins::SpotOn::Unified::ProcStop->terminate($self->_proc,
		key => $self->mac, label => 'Unified daemon ' . ($self->mac // '?'), onGone => $o{onGone});
}

sub _initHelpersSoon {
	eval { require Plugins::SpotOn::Unified::DaemonManager; 1 } or return;
	Slim::Utils::Timers::killTimers('Plugins::SpotOn::Unified::DaemonManager', \&Plugins::SpotOn::Unified::DaemonManager::initHelpers);
	Slim::Utils::Timers::setTimer('Plugins::SpotOn::Unified::DaemonManager', Time::HiRes::time() + 0.1,
		\&Plugins::SpotOn::Unified::DaemonManager::initHelpers);
}

sub stopForSync {
	my $self = shift;

	$self->_cancelPortPoll;   # M12

	# HTTP mode: plain process kill — no FIFO to preserve.
	# Cache-dir (Spotify credentials) is intentionally NOT removed here.
	# Reset _startTimes so crash-loop backoff is cleared for the clean sync restart.
	if ($self->alive) {
		main::INFOLOG && $log->is_info && $log->info(
			"Stopping SpotOn Unified daemon for sync: " . $self->mac
		);
		# 79-61 (FULL-2 WR-01): non-blocking; the sync subscription's 0.1 s
		# initHelpers can come before a slow exit, so re-run it once gone.
		$self->_terminateProc(onGone => \&_initHelpersSoon);
		$self->_streamPort(undef);    # clear stale port; start() will set the new one
		$self->_startTimes([]);
		# Phase 83.3 plan 17 (CR-01): a deliberate stop is never a crash --
		# flag it so DaemonManager's dead-helper gate and the 5s poll do
		# not misattribute this SIGTERM to the GH #147 backoff/D-07 counters.
		$self->_stoppedDeliberately(1);
	}
	elsif (main::INFOLOG && $log->is_info) {
		$log->info("This Unified daemon is dead already (stopForSync called on dead daemon for "
			. $self->mac . ")");
	}
}

sub pid {
	my $self = shift;
	return $self->_proc && $self->_proc->pid;
}

sub alive {
	my $self = shift;
	return 1 if $self->_proc && $self->_proc->alive;
}

sub uptime {
	my $self = shift;
	return Time::HiRes::time() - ($self->_startTimes->[-1] || time());
}

# stderrTail($self, $maxBytes)
# D-03: returns the last $maxBytes (default 8192) bytes of the daemon's
# always-on stderr capture file (see Pitfall 1 above). Returns '' when
# _stderrFile is unset, missing, or unreadable. Pure read — no state
# mutation, safe to call on a dead daemon (the crash handler calls this
# BEFORE the next start() truncates the file).
# 98-11 (A2-WR-2): a window that starts in the middle of a line drops that
# partial first line. The poll keys the refused-key marker on the whole line, so
# a cut one would read as a new marker and act a second time.
sub stderrTail {
	my ($self, $maxBytes) = @_;
	$maxBytes ||= 8192;

	my $file = $self->_stderrFile;
	return '' unless $file && -f $file;

	my $text = eval {
		open(my $fh, '<', $file) or die "open failed: $!";
		my $size = -s $fh;
		# WR-03: only read bytes from the current run — the start offset
		# recorded at spawn time is the lower bound. In append mode
		# (diagnosticMode ON) without this, stderr text from earlier runs
		# could misclassify an unrelated crash as a credential error.
		my $start = $self->_stderrStartOffset || 0;
		# The log can be truncated under the running daemon (Clear logs, GH #220):
		# an offset beyond the current size reads from 0, as in SoloistDaemon.pm.
		$start = 0 if $start > $size;
		my $from  = ($size - $maxBytes > $start) ? $size - $maxBytes : $start;
		# one byte before the window shows whether it starts at a line start
		my $cut = $from > $start ? 1 : 0;
		seek($fh, $from - $cut, 0);
		local $/;
		my $data = <$fh>;
		close($fh);
		$data =~ s/\A[^\n]*\n?// if $cut && defined $data;
		$data;
	};
	return '' if $@ || !defined $text;
	return $text;
}

1;
