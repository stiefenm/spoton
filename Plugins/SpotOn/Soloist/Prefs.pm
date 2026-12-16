package Plugins::SpotOn::Soloist::Prefs;

# Phase 97.1 plan 11 (D-20, D-21, GH #241): the ONE module that writes the
# Soloist prefs file (<dataDir>/settings/Users/<user>/prefs). D-20 abolished
# "SpotOn never writes the Soloist prefs file" and replaced it with this write
# contract, built clause by clause here:
#
# - allow-list: ALLOWED_KEYS names every key SpotOn may write and its values.
#   A key is admitted only after a rig run proved its effect (D-20); in 97.1
#   that is audio.normalize_v2 alone (D-21, plan 17: false brings Soloist to
#   librespot's level, true is neutral). Further keys (audio.crossfade.time_v2,
#   audio.gapless_v2, audio.allow_downgrade, connect.debug_level) are Phase
#   97.3. Anything else is refused before the file is read (not_allowed).
# - rest byte-identical: the file also holds the Soloist login. It is read as
#   bytes; a present key line gets only its value replaced (its line ending
#   stays), an absent key is appended, so the old bytes stay an exact prefix.
#   The key twice is refused (duplicate_key). A result equal to the old bytes
#   touches nothing (same).
# - copy then rename: the new bytes go to prefs.spoton-new in the same dir
#   with the old mode, then are renamed over prefs and read back. The backup
#   and the temp file are fsync'd before the rename, the dir after it
#   (97.1-14 WR-4: durable across a power cut, not only atomic).
# - backup and restore: prefs.spoton-backup holds the old bytes before the
#   rename (the last good copy); any failure after it restores the old bytes
#   by copy then rename (write_failed_restored, or restore_failed when that
#   fails too; then prefs.spoton-failed holds the dir, restore_pending, until
#   prefs equals the backup again: 97.1-14 IN-1). 97.1-14 IN-8: the marker
#   carries the MD5 of the bytes the failure left; while prefs still holds
#   them, every start retries the restore; bytes changed since were written
#   by Soloist itself (the only other writer), are newer than the backup and
#   end the hold.
# - only while the daemon is stopped: Soloist reads the file at start, so the
#   only caller is SoloistDaemon start before the spawn. apply itself refuses
#   (daemon_alive) while a process under $PROC_ROOT carries `-D <this dataDir>`
#   in its argv: stop is a non-blocking TERM then KILL and the crash respawn
#   calls start without stop, so start alone does not prove the old process
#   is gone.
# - never a value in the log: one line per apply with key=, changed= and a
#   reason (one per file with file=<i>/<n> when several user dirs exist,
#   97.1-14 WR-5); never the value, the user dir's name, a path or a line of
#   the file.
#
# Plan 17 measured that Soloist does not rewrite the file on exit; the check
# at every start is the fallback anyway (a lost key is written again).

use strict;
use warnings;

use Digest::MD5 qw(md5_hex);
use Fcntl qw(O_RDONLY O_WRONLY O_CREAT O_TRUNC);
use File::Spec::Functions qw(catdir catfile);

use Slim::Utils::Log;
use Slim::Utils::Prefs;

use constant ALLOWED_KEYS => { 'audio.normalize_v2' => [qw(true false)] };
use constant TEMP_NAME    => 'prefs.spoton-new';
use constant BACKUP_NAME  => 'prefs.spoton-backup';
use constant FAILED_NAME  => 'prefs.spoton-failed';

# The process table read by the daemon_alive check (Soloist binaries are Linux
# only). A package variable so tests can point it at a fixture.
our $PROC_ROOT = '/proc';

my $log   = logger('plugin.spoton');
my $prefs = preferences('plugin.spoton');

# reasons logged at WARN; written, same, no_user_dir (unpaired) and no_prefs
# are normal states and go to INFO
my %WARN_REASON = map { $_ => 1 } qw(
	not_allowed daemon_alive no_proc duplicate_key
	read_failed backup_failed write_failed_restored restore_failed restore_pending
);

# wantedFor($class, $client) -> { key => value } SpotOn wants in the file for
# this player's next spawn. SpotOn's global 'normalization' (default 0)
# drives audio.normalize_v2: 1 -> true, 0 -> false. Start rule
# (NORMALISE_DECISION_97_1 start=follow_setting, the user 2026-12-14): Soloist
# follows the setting from the first start after the update, also when it was
# never touched (Soloist then plays 2.7 to 7 dB louder than before, as loud as
# librespot; the CHANGELOG says so).
sub wantedFor {
	my ($class, $client) = @_;
	return { 'audio.normalize_v2' => ($prefs->get('normalization') ? 'true' : 'false') };
}

# registerHook($class) -- once per LMS run, from the Soloist role's bootstrap
# (plugin init and a backend switch). A change of 'normalization' (settings
# page, CLI, JSON-RPC) schedules the daemon init: startHelper then finds the
# key pending (SoloistDaemon pendingSpawnChanges) and restarts the daemon
# through the 92-03 rule, which waits while the player pulls audio. The
# restart's start writes the file; nothing is written here.
my $_hookDone;
sub registerHook {
	my ($class) = @_;
	return if $_hookDone;
	$prefs->setChange(sub {
		require Plugins::SpotOn::Unified::DaemonManager;
		Plugins::SpotOn::Unified::DaemonManager->scheduleInit();
	}, 'normalization');
	$_hookDone = 1;
	return;
}

# apply($class, $dataDir, $wanted, $mac) -> { key, changed => yes|no, reason }
sub apply {
	my ($class, $dataDir, $wanted, $mac) = @_;

	$wanted = {} unless ref $wanted eq 'HASH';
	my @keys = sort keys %$wanted;
	my $res  = { key => join(',', @keys), changed => 'no' };

	# one reason per user dir's prefs file, or one refusal for the whole data dir
	my @reasons = _apply($dataDir, $wanted, \@keys);
	$res->{files}   = [@reasons];
	$res->{reason}  = _overall(@reasons);
	$res->{changed} = 'yes' if grep { $_ eq 'written' } @reasons;

	if (@reasons > 1) {
		for my $i (0 .. $#reasons) {
			_logResult({ key => $res->{key}, changed => ($reasons[$i] eq 'written' ? 'yes' : 'no'),
				reason => $reasons[$i], file => ($i + 1) . '/' . scalar(@reasons) }, $mac);
		}
	}
	else {
		_logResult($res, $mac);
	}
	_ringResult($res, $mac);
	return $res;
}

# _ringResult($res, $mac) -- 97.1-14 IN-5 (Fable review): a refused or failed write is recorded as
# applied (no restart loop, WR-1), so the player keeps the old value until its daemon restarts for
# another reason. The status page's error ring shows that state (key and reason only, never a value)
# until a later apply of the same player ends without a WARN reason. Never dies.
# 97.1-14 IN-8: the second half of the entry names a way out that works for its reason
my %RING_TAIL = (
	''              => 'the player keeps its previous value; the next start of its Soloist daemon tries again',
	daemon_alive    => 'another Soloist process still uses the player\'s folder; the next start of its Soloist daemon tries again',
	no_proc         => 'SpotOn cannot read the process list (/proc) and never writes Soloist\'s settings without it',
	restore_failed  => 'a failed write could not be undone; SpotOn retries the restore at each start of the player\'s Soloist daemon, unpairing and pairing the player again ends it',
	restore_pending => 'a failed write could not be undone; SpotOn retries the restore at each start of the player\'s Soloist daemon, unpairing and pairing the player again ends it',
);

sub _ringResult {
	my ($res, $mac) = @_;
	return unless defined $mac;
	my $key = "soloist-prefs:$mac";
	eval {
		require Plugins::SpotOn::Status;
		Plugins::SpotOn::Status->clearError('soloist-prefs', $key);
		Plugins::SpotOn::Status->recordError('error', 'soloist-prefs',
			"Soloist prefs: key=$res->{key} not applied, reason=$res->{reason} ($mac); "
			. ($RING_TAIL{ $res->{reason} } // $RING_TAIL{''}), $key)
			if $WARN_REASON{ $res->{reason} };
		1;
	};
	return;
}

# _overall(@reasons) -- the one reason of several files: the first WARN reason, else written when
# any file was written, else same when any was, else the first reason
sub _overall {
	my @r = @_;
	my ($warn) = grep { $WARN_REASON{$_} } @r;
	return $warn if defined $warn;
	return 'written' if grep { $_ eq 'written' } @r;
	return 'same'    if grep { $_ eq 'same' } @r;
	return $r[0];
}

sub _apply {
	my ($dataDir, $wanted, $keys) = @_;

	return 'nothing_wanted' unless @$keys;
	return 'not_allowed' unless _allowed($wanted, $keys);

	my $alive = _daemonAlive($dataDir);
	return $alive if $alive;

	my ($paths, $why) = _prefsPaths($dataDir);
	return $why unless $paths;

	return map { _applyOne($_, $wanted, $keys) } @$paths;
}

# _applyOne($path, $wanted, $keys) -> the reason for one user dir's prefs file
sub _applyOne {
	my ($path, $wanted, $keys) = @_;

	return 'no_prefs' unless -f $path && !-l $path;

	# 97.1-14 IN-1: after restore_failed the backup is the last good copy; nothing is written (and the
	# backup never overwritten) until prefs equals it again
	(my $dir = $path) =~ s{[/\\][^/\\]+\z}{};
	my $marker = catfile($dir, FAILED_NAME);
	if (-e $marker) {
		my $cur = _readBytes($path);
		my $bak = _readBytes(catfile($dir, BACKUP_NAME));
		unless (defined $cur && defined $bak && $cur eq $bak) {
			# 97.1-14 IN-8: the marker holds the MD5 of what the failure left; prefs changed since is Soloist's
			# own newer write and ends the hold without a restore
			my $m = _readMarker($marker);
			my $rewritten = defined $cur && defined $m->{left} && $m->{left} ne md5_hex($cur);
			unless ($rewritten) {
				# 97.1-14 WR-9 (Fable delta review 2): the retry keeps the first attempt's comparison - only a
				# backup holding the old bytes of the failed write (their MD5 in the marker) is restored, and only
				# over the bytes the failure left or, when those are unknown, over an empty or unreadable prefs
				my $known = defined $m->{left} || !defined $cur || !length($cur);
				my $mode = (stat($path))[2];
				return 'restore_pending' unless $known && defined $bak && defined $m->{old}
					&& md5_hex($bak) eq $m->{old} && defined $mode
					&& _restoreFrom(catfile($dir, BACKUP_NAME), $path, $bak, $mode & 07777);
			}
		}
		unlink $marker;
	}

	my $old = _readBytes($path);
	return 'read_failed' unless defined $old;

	my ($new, $editWhy) = _edit($old, $wanted, $keys);
	return $editWhy unless defined $new;
	return 'same' if $new eq $old;

	return _replace($path, $old, $new);
}

sub _allowed {
	my ($wanted, $keys) = @_;
	for my $k (@$keys) {
		my $values = ALLOWED_KEYS->{$k} or return 0;
		my $v = $wanted->{$k};
		return 0 unless defined $v && grep { $_ eq $v } @$values;
	}
	return 1;
}

# '' when no process carries `-D $dataDir`, else daemon_alive; no_proc when
# the process table cannot be read (nothing is written then).
sub _daemonAlive {
	my ($dataDir) = @_;

	my $dh;
	opendir($dh, $PROC_ROOT) or return 'no_proc';
	my @pids = grep { /^\d+\z/ } readdir($dh);
	closedir($dh);

	for my $pid (@pids) {
		my $fh;
		open($fh, '<:raw', catfile($PROC_ROOT, $pid, 'cmdline')) or next;
		my $cmd = do { local $/; <$fh> };
		close($fh);
		next unless defined $cmd && length $cmd;
		my @argv = split /\0/, $cmd;
		for my $i (0 .. $#argv - 1) {
			return 'daemon_alive' if $argv[$i] eq '-D' && $argv[$i + 1] eq $dataDir;
		}
	}
	return '';
}

# ([paths]) of every user dir's prefs file (sorted by entry, so the file
# numbers of the log are stable), or (undef, reason). Never creates anything:
# the files are Soloist's, written at pairing and at a login. 97.1-14 WR-5
# (Fable review): a second entry (a second account that logged in over
# ZeroConf on this daemon) is written on its own under the same contract; it
# used to switch the write off (several_user_dirs) until an unpair.
sub _prefsPaths {
	my ($dataDir) = @_;

	my $users = catdir($dataDir, 'settings', 'Users');
	return (undef, 'no_user_dir') unless -d $users;

	my $dh;
	opendir($dh, $users) or return (undef, 'read_failed');
	my @entries = sort grep { !/^\./ } readdir($dh);
	closedir($dh);

	return (undef, 'no_user_dir') unless @entries;
	return ([ map { catfile($users, $_, 'prefs') } @entries ]);
}

# (new bytes) or (undef, reason). Only the value of a present key line
# changes; an absent key is appended after a "\n" when the file lacks a final
# one, so the old bytes stay an exact prefix.
sub _edit {
	my ($old, $wanted, $keys) = @_;

	my $new = $old;
	for my $k (@$keys) {
		my $v = $wanted->{$k};
		my $count = () = $new =~ /^\Q$k\E=/mg;
		return (undef, 'duplicate_key') if $count > 1;
		if ($count == 1) {
			$new =~ s/^(\Q$k\E=)[^\r\n]*/$1$v/m;
		}
		else {
			$new .= "\n" if length($new) && $new !~ /\n\z/;
			$new .= "$k=$v\n";
		}
	}
	return ($new);
}

sub _replace {
	my ($path, $old, $new) = @_;

	(my $dir = $path) =~ s{[/\\][^/\\]+\z}{};
	my $tmp    = catfile($dir, TEMP_NAME);
	my $backup = catfile($dir, BACKUP_NAME);

	my $mode = (stat($path))[2];
	return 'read_failed' unless defined $mode;
	$mode &= 07777;

	return 'backup_failed' unless _writeFile($backup, $old, $mode);

	my $ok = _writeFile($tmp, $new, $mode) && _rename($tmp, $path);
	unlink $tmp unless $ok;
	# 97.1-14 WR-4: the rename itself on disk (best effort; the data of both files is synced already)
	_syncDir($dir) if $ok;

	if ($ok) {
		my $back = _readBack($path);
		$ok = defined $back && $back eq $new;
	}
	return 'written' if $ok;

	my $why = _restoreFrom($backup, $path, $old, $mode) ? 'write_failed_restored' : 'restore_failed';
	_markFailed($dir, _readBytes($path), $old) if $why eq 'restore_failed';
	return $why;
}

# _markFailed($dir, $left, $old) -- 97.1-14 IN-1: the marker beside the backup after restore_failed;
# IN-8: `left=<MD5>` of the bytes prefs was left with (empty when prefs could not be read);
# WR-9: `old=<MD5>` of the old bytes, the only bytes a later restore may put back
sub _markFailed {
	my ($dir, $left, $old) = @_;
	my $fh;
	sysopen($fh, catfile($dir, FAILED_NAME), O_WRONLY | O_CREAT | O_TRUNC, 0600) or return 0;
	print {$fh} 'left=' . (defined $left ? md5_hex($left) : '') . "\nold=" . md5_hex($old) . "\n";
	close($fh);
	return 1;
}

# _readMarker($marker) -> { left => MD5|undef, old => MD5|undef }; an empty or unknown marker gives neither
sub _readMarker {
	my ($marker) = @_;
	my $m = _readBytes($marker) // '';
	my %f;
	$f{left} = $1 if $m =~ /^left=([0-9a-f]{32})$/m;
	$f{old}  = $1 if $m =~ /^old=([0-9a-f]{32})$/m;
	return \%f;
}

# created 0600 (never wider while the bytes go in), set to the old mode after
# the bytes are synced (97.1-14 IN-1: the chmod used to come before the print)
sub _writeFile {
	my ($path, $bytes, $mode) = @_;

	my $fh;
	sysopen($fh, $path, O_WRONLY | O_CREAT | O_TRUNC, 0600) or return 0;
	binmode($fh);
	my $ok = (print {$fh} $bytes) ? 1 : 0;
	# 97.1-14 WR-4 (Fable review): durable before it counts - the data reaches the disk before the
	# caller renames (temp) or relies on it (backup); a failed sync is a failed write
	$ok = _sync($fh, $path) && $ok;
	$ok = chmod($mode, $path) && $ok;
	$ok = close($fh) && $ok;
	return $ok ? 1 : 0;
}

# _sync($fh, $path) -> 1 when the handle's buffer is flushed and fsync'd ($path for the tests' seam only)
sub _sync {
	my ($fh, $path) = @_;
	require IO::Handle;
	return ($fh->flush && $fh->sync) ? 1 : 0;
}

# _syncDir($dir) -> 1 when the directory entry (the rename) is fsync'd; 0 where a directory cannot be
# opened or synced (the caller does not depend on it)
sub _syncDir {
	my ($dir) = @_;
	require IO::Handle;
	my $dh;
	sysopen($dh, $dir, O_RDONLY) or return 0;
	my $ok = $dh->sync ? 1 : 0;
	close($dh);
	return $ok;
}

sub _rename {
	my ($from, $to) = @_;
	return rename($from, $to) ? 1 : 0;
}

sub _readBytes {
	my ($path) = @_;
	my $fh;
	open($fh, '<:raw', $path) or return undef;
	my $bytes = do { local $/; <$fh> };
	close($fh) or return undef;
	return defined $bytes ? $bytes : '';
}

sub _readBack {
	my ($path) = @_;
	return _readBytes($path);
}

# puts the old bytes back from the backup; true when prefs holds them again.
# 97.1-14 IN-1 (Fable review): by copy then rename like the write itself, so a
# failing restore never leaves a truncated login file behind.
sub _restoreFrom {
	my ($backup, $path, $old, $mode) = @_;

	my $saved = _readBytes($backup);
	return 0 unless defined $saved && $saved eq $old;

	my $cur = _readBytes($path);
	return 1 if defined $cur && $cur eq $old;

	(my $dir = $path) =~ s{[/\\][^/\\]+\z}{};
	my $tmp = catfile($dir, TEMP_NAME);
	my $ok  = _writeFile($tmp, $saved, $mode) && _rename($tmp, $path);
	unlink $tmp unless $ok;
	return 0 unless $ok;
	_syncDir($dir);
	my $back = _readBytes($path);
	return (defined $back && $back eq $old) ? 1 : 0;
}

sub _logResult {
	my ($res, $mac) = @_;

	my $line = sprintf('Soloist prefs: key=%s changed=%s reason=%s%s (%s)',
		$res->{key}, $res->{changed}, $res->{reason},
		(defined $res->{file} ? " file=$res->{file}" : ''), defined $mac ? $mac : '?');

	if ($WARN_REASON{ $res->{reason} }) {
		$log->warn($line);
	}
	else {
		main::INFOLOG && $log->is_info && $log->info($line);
	}
	return;
}

1;
