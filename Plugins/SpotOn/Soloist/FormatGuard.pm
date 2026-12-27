package Plugins::SpotOn::Soloist::FormatGuard;

# Plugins::SpotOn::Soloist::FormatGuard -- 98-06 (HARD-04, D-05, D-06): the
# delivered-format safety net.
#
# DeliveredFormat knows what Spotify really delivered for a title (codec and
# bitrate from the daemon log). This module compares that with the tier of the
# player's quality setting, one title at a time, in the order the titles ended
# (observe is called with the PREVIOUS uri when the next title starts). When
# FORMAT_STREAK_N titles in a row come in below the expected tier it logs one
# WARN (once per daemon start per player) and hands over to
# Quality->onDeliveredMismatch, which decides from a read-back whether our level
# is re-pushed. Nothing here shows on the player (D-05): the net is log-only
# plus at most one re-push.
#
# Tiers (spike findings, Soloist audio quality). Expected by level: 1 and 2 -> 1
# (96k), 3 -> 2 (160k), 4 -> 3 (320k), 5 and 6 -> 4 (FLAC); level 0 (Automatic)
# has no expectation. Delivered: codec flac -> 4, otherwise by bitrate (bits/s)
# >= 256000 -> 3, >= 128000 -> 2, else 1. Only a LOWER delivered tier counts.
#
# Neutral titles change nothing (neither count nor reset): episodes, setting 0, a
# reconcile still pending for the player (soloistQualityPending), and a title
# with no delivered record (cached title, no `codec:` line).
#
# SCOPE_98_06 (deliberate, recorded limit): the guard sees BROWSE titles only.
# Backend::Soloist::_trackFromOnStream opens the delivered-format window
# (noteSongStart) only for spoton://(track|episode): urls, so Connect titles
# never reach this module and a Connect-only listener gets no WARN. No Connect
# hook in this phase.
#
# State is bounded: one streak counter, one last-judged uri and one warned flag
# per player (no growing per-uri set); reset($mac) at every daemon start deletes
# all three.
#
# Log lines carry the player mac, the setting label key and codec/bitrate only,
# never an account id, device id or token (T-98-15).

use strict;
use warnings;

use Slim::Utils::Log;

use constant FORMAT_STREAK_N => 3;

my $log = logger('plugin.spoton');

my %streak;        # mac -> below-tier titles in a row
my %lastJudged;    # mac -> uri judged last (a re-delivered previous uri is not counted twice)
my %warned;        # mac -> 1 once the WARN was logged in this daemon start

# _expectedTier($level) -> 1..4, or undef when the setting has no expectation
sub _expectedTier {
    my ($class, $level) = @_;
    return undef unless defined $level && $level =~ /\A[0-6]\z/;
    return undef if $level == 0;
    return 1 if $level == 1 || $level == 2;
    return 2 if $level == 3;
    return 3 if $level == 4;
    return 4;    # 5 and 6
}

# _deliveredTier($rec) -> 1..4 for a { codec, bitrate } record, undef without one
sub _deliveredTier {
    my ($class, $rec) = @_;
    return undef unless ref $rec eq 'HASH';
    return 4 if defined $rec->{codec} && $rec->{codec} eq 'flac';
    my $br = $rec->{bitrate};
    return undef unless defined $br && $br =~ /\A\d+\z/;
    return 3 if $br >= 256000;
    return 2 if $br >= 128000;
    return 1;
}

# observe($class, $mac, $prevUri) -- the title $prevUri just ended on this player.
sub observe {
    my ($class, $mac, $prevUri) = @_;
    return unless defined $mac && length $mac;
    return unless defined $prevUri && length $prevUri;

    # one judgement per title: a re-delivered previous uri is skipped
    return if defined $lastJudged{$mac} && $lastJudged{$mac} eq $prevUri;
    $lastJudged{$mac} = $prevUri;

    return if $prevUri =~ /\Aspotify:episode:/;    # neutral

    require Slim::Player::Client;
    require Plugins::SpotOn::Soloist::Quality;
    require Plugins::SpotOn::Soloist::DeliveredFormat;

    my $client = Slim::Player::Client::getClient($mac);
    return unless $client;                         # no setting to compare with: neutral
    return if $class->_reconcilePending($client);  # neutral

    my $level    = Plugins::SpotOn::Soloist::Quality->effectiveLevelForClient($client);
    my $expected = $class->_expectedTier($level);
    return unless defined $expected;               # setting 0: neutral

    my $rec       = Plugins::SpotOn::Soloist::DeliveredFormat->deliveredFor($mac, $prevUri);
    my $delivered = $class->_deliveredTier($rec);
    return unless defined $delivered;              # no delivered record: neutral

    if ($delivered >= $expected) {
        $streak{$mac} = 0;                         # a match resets
        return;
    }

    my $n = $streak{$mac} = ($streak{$mac} // 0) + 1;
    return if $n < FORMAT_STREAK_N;
    return if $warned{$mac}++;                     # once per daemon start

    $log->warn(sprintf(
        'SpotOn Soloist delivered format below setting: mac=%s level=%s streak=%d last=%s/%s',
        $mac, (Plugins::SpotOn::Soloist::Quality->labelFor($level) || $level), $n,
        $rec->{codec} // '?', $rec->{bitrate} // '?',
    ));
    Plugins::SpotOn::Soloist::Quality->onDeliveredMismatch($mac);
    return;
}

# reset($class, $mac) -- a new daemon start: forget the streak, the last judged title and the WARN guard.
sub reset {
    my ($class, $mac) = @_;
    return unless defined $mac;
    delete $streak{$mac};
    delete $lastJudged{$mac};
    delete $warned{$mac};
    return;
}

# _reconcilePending($client) -- the quality reconcile for this player is not closed yet:
# what the daemon delivers may still be the old setting.
sub _reconcilePending {
    my ($class, $client) = @_;
    require Slim::Utils::Prefs;
    my $prefs = Slim::Utils::Prefs::preferences('plugin.spoton');
    return $prefs->client($client)->get('soloistQualityPending') ? 1 : 0;
}

# tests only: the per-player entry counts
sub _stateCount { return { streak => scalar(keys %streak), lastJudged => scalar(keys %lastJudged), warned => scalar(keys %warned) }; }

1;
