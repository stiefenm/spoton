package Plugins::SpotOn::Unified::WsPortFile;

# GH #244 (debug session soloist-wsport-timeout): the one place that reads
# Soloist's <data-dir>/ws.port.
#
# Soloist (-w 127.0.0.1:0) writes the port its WebSocket API listens on to
# <data-dir>/ws.port; that file is the only announcement there is. Two readers
# need it: SoloistDaemon::_pollWsPort (first sight, 100 polls) and
# SoloistWS::_readPort (re-read before every connect).
#
# Both used to accept the file only when `mtime >= _spawnTime`, comparing a
# timestamp that the FILESYSTEM assigned with a sample of the LMS host's clock.
# On a filesystem whose clock lags the host (network- or FUSE-backed /config)
# every fresh ws.port then looked old: all 100 polls failed, SpotOn stop()ped a
# healthy daemon after 10 s and looped with the crash backoff forever, for every
# build. The guard also protected nothing in the normal case: start() unlinks
# ws.addr/ws.port/soloist.pid before every spawn, so a ws.port that exists
# afterwards was written by the new process.
#
# The one stale file that can still exist is one start() could not unlink.
# start() records its identity (readPort's second value, taken on the same
# filesystem: device, inode, size, mtime, content); only exactly that file is
# refused, so the check is valid whatever the filesystem's clock says.
#
# describe() is the one-line state of ws.port that SoloistDaemon logs when the
# poll gives up, so a report from an environment nobody can reproduce names the
# cause (absent / present-but-refused, mtime offset, content shape, filesystem
# type) instead of leaving it to be guessed.
#
# No Slim module is loaded here (t/core/05 compiles every module LMS-free).

use strict;
use warnings;

use Cwd ();
use File::Basename qw(dirname);
use Time::HiRes ();

use constant MAX_ENTRIES => 40;

# readPort($file) -> ($port, $identity) | ()
# The empty list means "no usable port file": missing, not a regular file,
# unreadable, or content that is not a bare decimal (a trailing newline or
# whitespace is fine). $identity names this exact file (device, inode, size,
# sub-second mtime, port) and is only ever compared with another identity from
# the same filesystem.
sub readPort {
	my ($file) = @_;

	open(my $fh, '<', $file) or return;
	my @st = Time::HiRes::stat($fh);
	# 98-07 (release IN-02): Time::HiRes::stat answers the empty list on a platform or filesystem without the
	# sub-second variant; the core stat (whole-second mtime) still names the file, so it is not "no port file"
	@st = stat($fh) unless @st;
	unless (@st && -f $fh) {
		close($fh);
		return;
	}
	my $line = readline($fh);
	close($fh);

	return unless defined $line && $line =~ /^(\d+)\s*$/;
	my $port = $1 + 0;

	return ($port, join(':', $st[0], $st[1], $st[7], $st[9], $port));
}

# describe($file, $spawnTime) -> one line, never dies. No port number, no key
# material, no mount source: file state, entry names of the data dir, fs type.
sub describe {
	my ($file, $spawnTime) = @_;

	my $text = eval { _describe($file, $spawnTime) };
	return $text if defined $text;

	(my $err = defined $@ ? $@ : 'unknown error') =~ s/\s+\z//;
	return "ws.port state unavailable ($err)";
}

sub _describe {
	my ($file, $spawnTime) = @_;

	my $dir = dirname($file);
	my @parts;

	if (-e $file) {
		my @st = stat($file);
		my $content = 'unreadable';
		if (open(my $fh, '<', $file)) {
			my $line = readline($fh);
			close($fh);
			$content = !defined $line || $line eq ''         ? 'empty'
			         : $line =~ /^\d+\s*\z/                  ? 'decimal'
			         :                                         'other';
		}
		my $offset = defined $spawnTime && @st ? sprintf('%ds', ($st[9] || 0) - int($spawnTime)) : 'n/a';
		push @parts, sprintf('ws.port present size=%d mtime_minus_spawn=%s content=%s',
			(@st ? $st[7] : -1), $offset, $content);
	}
	else {
		push @parts, 'ws.port absent';
	}

	my @entries;
	if (opendir(my $dh, $dir)) {
		@entries = sort grep { $_ ne '.' && $_ ne '..' } readdir($dh);
		closedir($dh);
	}
	if (@entries > MAX_ENTRIES) {
		splice(@entries, MAX_ENTRIES);
		push @entries, '...';
	}
	push @parts, 'entries=' . (@entries ? join(',', @entries) : '-');

	push @parts, 'fs=' . (_fsType($dir) // 'unknown');

	return join(' ', @parts);
}

# _fsType($dir) -> filesystem type of the mount that holds $dir (longest
# mount-point prefix in /proc/self/mountinfo), undef where that is not
# available (not Linux, no /proc). Type only: the mount source names hosts.
sub _fsType {
	my ($dir) = @_;

	return undef unless -r '/proc/self/mountinfo';

	# a path that does not exist yet: judge by its nearest existing ancestor
	my $probe = $dir;
	while (!-d $probe) {
		my $up = dirname($probe);
		last if $up eq $probe;
		$probe = $up;
	}
	my $real = Cwd::abs_path($probe);
	return undef unless defined $real;

	open(my $fh, '<', '/proc/self/mountinfo') or return undef;
	my ($bestLen, $bestType) = (-1, undef);
	while (my $line = <$fh>) {
		# id parent major:minor root mountpoint options [optional...] - fstype source superoptions
		my ($pre, $post) = split(/ - /, $line, 2);
		next unless defined $post;
		my @pre = split(' ', $pre);
		my $mp  = $pre[4];
		next unless defined $mp;
		$mp =~ s/\\([0-7]{3})/chr(oct($1))/ge;
		my ($type) = split(' ', $post);
		next unless defined $type;

		my $covers = $mp eq '/' ? 1 : ($real eq $mp || index($real, "$mp/") == 0);
		next unless $covers;
		if (length($mp) >= $bestLen) {
			($bestLen, $bestType) = (length($mp), $type);
		}
	}
	close($fh);

	return $bestType;
}

1;
