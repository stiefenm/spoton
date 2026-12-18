package Plugins::SpotOn::ChristmasGreeting;

# Plugins::SpotOn::ChristmasGreeting -- the Christmas greeting of 4.2 (97.1.1).
#
# From 20 to 26 December (server local date) a SpotOn title start shows a short
# player message, "Merry Christmas from SpotOn!" in the player's language:
# Christmas titles always, any other title about every fifth time (D-03). The
# message goes out through PlayerMessage::show on every active member of the
# sync group (D-02). The greeting writes no title, artwork or metadata of its own
# (its title read is ProtocolHandler::getMetadataFor, the call LMS' status queries
# make too): scrobbling, favorites, history and Spotify's metadata rule stay
# untouched. The pref
# christmasGreeting (SpotOn Settings, default on) switches it off (D-05).
#
# Two triggers, one decision: `playlist newsong` (Browse and Connect) and
# `newmetadata` for a spoton://connect- song (librespot keeps one LMS entry per
# Connect session and changes the title of that same song). Both arm the same
# per-master timer; the decision, the dedupe and the log line live in _fire.
#
# One decision per title start per group master: key = the song object (weak
# ref) plus its title. A seek or a repeated newsong reuses the song and the
# title and is a repeat: no second greeting, no second draw.
#
# A title that got the greeting shows it again every 60 s while it keeps playing
# on that master (D-10, _repeat): one repeat timer per master, nothing while
# paused, over on a title or track change, stop, switch off, the end of the
# window or the title's own length. Decision and repeat follow the Song when LMS
# re-elects the master inside the group.
#
# The emoji goes to Material only (a browser). Squeezebox graphic displays
# without a Unicode font transliterate, text displays fall back to Latin-1,
# SqueezePlay fonts have no emoji glyph (D-04).
#
# Never dies: every entry point runs in eval and logs a `failed stage=` line on
# failure (WARN for the first per stage and LMS run, debug after that). Switched
# off or outside the window a title start costs one timer (and one title read
# when the INFO line is written).
# Nothing from Slim is loaded at compile time except Slim::Utils::Log; every
# other LMS call sits behind a package seam that tests replace, and the seams
# require the SpotOn modules they call (t/core/86 runs the defaults).

use strict;
use warnings;
use utf8;

use Scalar::Util qw(refaddr weaken);

use Slim::Utils::Log;

use constant RATE     => 0.2;     # D-03: about every fifth ordinary title
use constant MONTH    => 11;      # localtime month index of December
use constant DAY_FROM => 20;      # D-05: active 20 ...
use constant DAY_TO   => 26;      # ... to 26 December
use constant DELAY_S  => 2;       # decide this long after the title start (metadata settles)
use constant RETRY_S  => 3;       # an unknown title is looked at again after this long
use constant RETRIES  => 2;       # this many times
use constant LATE_S   => 30;      # a title known within this long after an unknown decision is the same start
use constant SHOW_S   => 5;       # the message stays this long
use constant REPEAT_S => 60;      # D-10: a title that got the greeting shows it again this often while it plays
use constant PREF     => 'christmasGreeting';
use constant TOKEN    => 'PLUGIN_SPOTON_XMAS_GREETING';
use constant TREE     => "\x{1F384}";    # Christmas tree, only for Material (a browser)
use constant LOADING  => 'Loading...';   # the interim title of a metadata cache miss (ProtocolHandler)

my $log = logger('plugin.spoton');

# --- seams (production defaults call LMS at run time only) --------------------

our $NOW         = sub { return time() };
our $RAND        = sub { return rand() };
our $SET_TIMER   = sub { return Slim::Utils::Timers::setTimer(@_) };
our $KILL_TIMERS = sub { return Slim::Utils::Timers::killTimers(@_) };
our $PREF_ON     = sub {
    my $v = Slim::Utils::Prefs::preferences('plugin.spoton')->get(PREF);
    return (!defined $v || $v) ? 1 : 0;
};
our $STRING      = sub { my ($client, $token) = @_; return Slim::Utils::Strings::cstring($client, $token) };
# 97.1.1-02 (review CR-01, WR-02): the SpotOn modules these seams call are required here, at run time. Nothing
# else loads PlayerMessage on a healthy LMS (only error paths of Control.pm and DaemonManager.pm do), and a by-name
# call into an unloaded package dies or, behind a can/defined guard, quietly does something else. t/core/86 runs
# these defaults against the real PlayerMessage and a ProtocolHandler stub and checks the requires statically.
our $TITLE_OF    = sub {
    my ($client, $song, $url) = @_;
    require Plugins::SpotOn::ProtocolHandler;
    my $title;
    my $meta = Plugins::SpotOn::ProtocolHandler->getMetadataFor($client, $url, undef, $song);
    $title = $meta->{title} if ref $meta eq 'HASH';
    if (!defined $title || !length $title) {
        my $track = $song->track;
        $title = $track->title if $track && $track->can('title');
    }
    return '' unless defined $title;
    # re-review R2-IN-03: a URL in the title slot is no title (it would be decided by draw, and the real title
    # seconds later would be a second decision)
    return '' if $title eq $url || $title =~ m{^spoton:};
    return $title;
};
our $SHOW        = sub { require Plugins::SpotOn::PlayerMessage; return Plugins::SpotOn::PlayerMessage::show(@_) };
our $MATERIAL    = sub { require Plugins::SpotOn::PlayerMessage; return Plugins::SpotOn::PlayerMessage::materialEnabled() ? 1 : 0 };

# --- state ---------------------------------------------------------------------

my %armed;      # master id => weak ref to the master with an armed timer
my %decided;    # master id => { song => weak ref, title => '', at => epoch, shown => 0|1 }
my %warned;     # failure stage => count in this LMS run (IN-04: the first one warns, the rest go to debug)
my %repeating;  # master id => weak ref to the master with an armed repeat timer (D-10)

# --- keywords (D-03; no genre in the Web API, so the title decides) ------------

my $SEP = '\W+';    # between the words of a phrase: spaces, commas, "!", hyphens

my @PHRASES = (
    'jingle bells?', 'santa (?:claus|baby|tell\W+me)', 'silent night', 'holy night', 'stille nacht',
    'stilla natt', 'douce nuit', 'noche de paz', 'cicha noc', 'tich[aá] noc', 'astro del ciel',
    'deck the halls?', 'frosty the snowman', 'little drummer boy', 'hark the herald', 'adeste fideles',
    'away in a manger', 'bo[zż]e(?:go)? narodzeni', '[sś]wi[eę]ty miko[lł]aj', 'weso[lł]ych [sś]wi[aą]t',
    # well-known titles without a keyword
    'carol of the bells', 'god rest ye', 'fairytale of new york', 'o come all ye faithful',
    'good king wenceslas', 'the holly and the ivy',
    'o du fr[oö]hliche', 'alle jahre wieder', 'leise rieselt', 'kling gl[oö]ckchen', 'ihr kinderlein',
    'es ist ein ros', 's[uü](?:ss|ß)er die glocken',
    'il est n[eé] le divin', 'mon beau sapin', 'vive le vent',
    'los peces en el r[ií]o', 'campana sobre campana',
    'tu scendi dalle stelle',
    'midden in de winternacht',
    'b[oó]g si[eę] rodzi',
    'nesem v[aá]m noviny',
    'mitt hjerte alltid vanker',
    'staffan var en',
    'hej tomtegubbar',
);

my $PHRASE_RE = join('|', map { join($SEP, split / /, $_) } @PHRASES);

my $KEYWORD_RE = qr{
      christmas | weihnacht | navidad | navideñ | christkind | tannenbaum | nussknacker
    | \bkerst(?!in|i\b|en\b) | \bv[aá]no[cč]
    | \b(?: x-?mas | no[eë]ls?(?!['’]s\b) | natale | yule\w* | nativity | bet(?:h)?lehem | sleigh | rudolph | reindeer
          | mistletoe | nutcracker | casse-noisette | nochebuena | villancicos? | je[zž][ií][sš]ek
          | wigili\w* | kol[eę]d\w* | advent | advents\w* )\b
    | \bsanta['’]s\b
    | \b(?:$PHRASE_RE)\b
    | \bh[oø]jt${SEP}fra${SEP}tr[aæ]
    # a bare "jul" is the month when a day number stands before it ("8 Jul") or a year follows directly
    # ("Jul 1976", "Jul 12, 1970"); a remaster suffix, a version or a year after " - " or "(" is no date
    # (re-review R2-WR-01). "Jul 2020" alone stays out: it cannot be told from a date.
    | (?<!\d\W)\bjul(?:en|ens)?\b(?![ ,]+(?:\d{1,2}[ ,]+)?(?:19|20)\d\d\b)
    | \b(?:god|gl[aæ]delig)${SEP}jul\b
    | \bjule(?!s\b|ps?\b|e\b|z\b|ka\b)\w+
    | \bjul(?:afton|aften|dag|s[aå]ng|tid|gran|tomte|klapp|kv[aä]ll|stj[aä]rn|bord|natt)\w*
}x;

# --- entry points ----------------------------------------------------------------

# onNewSong($request): `playlist newsong`, Browse and Connect.
sub onNewSong {
    my $request = shift;
    my $mac = '?';
    eval {
        my $client = $request->client() or return 1;
        my $master = $client->master || $client;
        $mac = $master->id;
        my $song = $master->playingSong;
        return 1 if $song && _urlOf($song) !~ m{^spoton://};    # local music and radio cost nothing
        _arm($master);
        1;
    } or _warn('onNewSong', 'Christmas greeting: failed stage=onNewSong error=' . _first($@) . " ($mac)");
    return;
}

# onNewMetadata($request): `newmetadata`, only for a spoton://connect- song. It
# fires for radio streams and Browse refetches too: one URL check is its whole
# cost there. It never decides itself, it arms the same timer as onNewSong.
sub onNewMetadata {
    my $request = shift;
    my $mac = '?';
    eval {
        my $client = $request->client() or return 1;
        my $master = $client->master || $client;
        $mac = $master->id;
        return 1 unless _urlOf($master->playingSong) =~ m{^spoton://connect-};
        _arm($master);
        1;
    } or _warn('onNewMetadata', 'Christmas greeting: failed stage=onNewMetadata error=' . _first($@) . " ($mac)");
    return;
}

sub shutdown {
    eval {
        for my $id (keys %armed) {
            my $master = $armed{$id};
            eval { $KILL_TIMERS->($master, \&_fire); 1 } if $master;
        }
        for my $id (keys %repeating) {
            my $master = $repeating{$id};
            eval { $KILL_TIMERS->($master, \&_repeat); 1 } if $master;
        }
        %armed     = ();
        %repeating = ();
        %decided = ();
        %warned  = ();
        1;
    } or $log->warn('Christmas greeting: failed stage=shutdown error=' . _first($@));
    return;
}

# --- the decision ----------------------------------------------------------------

# decide($pref, $inWindow, $keyword, $drawSeam) -> ($outcome, $reason, $draw)
# Pure. The draw is taken only for an ordinary title in the window with the pref on.
sub decide {
    my ($pref, $in, $keyword, $draw) = @_;
    return ('skipped', 'pref_off', '-') unless $pref;
    return ('skipped', 'window', '-') unless $in;
    return ('shown', 'keyword', '-') if $keyword;
    my $d = $draw->();
    return $d < RATE ? ('shown', 'random', $d) : ('skipped', 'draw', $d);
}

sub _arm {
    my ($master, $attempt, $delay) = @_;
    $KILL_TIMERS->($master, \&_fire);
    $SET_TIMER->($master, $NOW->() + (defined $delay ? $delay : DELAY_S), \&_fire, $attempt || 0);
    weaken($armed{ $master->id } = $master);
    return;
}

sub _fire {
    my ($master, $attempt) = @_;
    $attempt ||= 0;
    my $mac = '?';
    eval {
        $mac = $master->id;
        delete $armed{$mac};
        # 97.1.1-02 (review IN-03): the player may have joined another group or stopped inside the delay
        $master = $master->master || $master;
        $mac    = $master->id;
        return 1 if $master->can('isStopped') && $master->isStopped;
        my $song = $master->playingSong or return 1;
        my $url  = _urlOf($song);
        return 1 unless $url =~ m{^spoton://};

        # 97.1.1-02 (review WR-04, re-review R2-IN-01): the switch and the window come first. Switched off or
        # outside 20-26 December a title start costs this one timer: no retry, no dedupe state, no draw, no
        # message. The title is read only when the line is written (INFO), for keyword= in it.
        my $pref = $PREF_ON->() ? 1 : 0;
        my $in   = inWindow($NOW->());
        if (!$pref || !$in) {
            _stopRepeat($master);
            if ($log->is_info) {
                my $t = $TITLE_OF->($master, $song, $url);
                $t = '' if !defined $t || $t eq LOADING;
                my ($outcome, $reason, $draw) = decide($pref, $in, 0, $RAND);
                _line($outcome, $reason, $NOW->(), $t, $draw, scalar(_members($master)), '-', $mac, $pref,
                    isChristmasTitle($t) ? 1 : 0);
            }
            return 1;
        }

        my $title = $TITLE_OF->($master, $song, $url);
        $title = '' unless defined $title;
        my $unknown = (!length $title || $title eq LOADING) ? 1 : 0;
        if ($unknown && $attempt < RETRIES) {
            _arm($master, $attempt + 1, RETRY_S);
            return 1;
        }
        $title = '' if $unknown;

        my $now     = $NOW->();
        my @members = _members($master);
        my $prev    = $decided{$mac};
        $prev = _adopt($master, $song) unless $prev && $prev->{song} && refaddr($prev->{song}) == refaddr($song);

        if ($prev && $prev->{song} && refaddr($prev->{song}) == refaddr($song)) {
            if ($prev->{title} eq $title || !length $title) {
                # the same start again (a seek, a repeated newsong or newmetadata); an unknown title on a song
                # that was already decided is no new start either
                _line('skipped', 'repeat', $now, $title, '-', scalar @members, '-', $mac);
                return 1;
            }
            elsif (!length $prev->{title}) {
                # the title was unknown at the decision and is known now (a newmetadata after the retries):
                # (a) later than LATE_S it is a new title start (a title that never resolved does not swallow the next one),
                # (b) within LATE_S a Christmas title the unknown decision did not show is shown now (D-03: always),
                # (c) otherwise it is the same start: the entry takes the known title, no second greeting, no second draw
                if ($now - $prev->{at} > LATE_S) {
                    # (a) falls through to the decision below
                }
                elsif (!$prev->{shown} && isChristmasTitle($title)) {
                    # (b) falls through to the decision below
                }
                else {
                    $prev->{title} = $title;
                    _line('skipped', 'repeat', $now, $title, '-', scalar @members, '-', $mac);
                    return 1;
                }
            }
        }

        my $keyword = isChristmasTitle($title) ? 1 : 0;
        my ($outcome, $reason, $draw) = decide($pref, $in, $keyword, $RAND);

        my $entry = { title => $title, at => $now, shown => ($outcome eq 'shown' ? 1 : 0), n => 0, played => 0,
            dur => _duration($song), ev => ($url =~ m{^spoton://connect-} ? _eventUri($master) : '') };
        weaken($entry->{song} = $song);
        $decided{$mac} = $entry;
        _stopRepeat($master);    # D-10: a new decision ends the repeats of the previous title

        my $material = '-';
        my $reached  = '-';
        if ($outcome eq 'shown') {
            $material = (eval { $MATERIAL->() } ? 1 : 0);
            # 97.1.1-02 (review WR-01): PlayerMessage::show returns the error of the display call instead of dying;
            # a show that reached no member is logged as failed reason=show and the entry is not "shown"
            my $ok = 0;
            for my $member (@members) {
                eval {
                    my $text = $STRING->($member, TOKEN);
                    my $err = $SHOW->($member, [$text], {
                        type             => 'info',
                        line             => 1,
                        duration         => SHOW_S,
                        material_text    => "$text " . TREE,
                        material_seconds => SHOW_S,
                    });
                    die $err if defined $err;
                    $ok++;
                    1;
                } or _warn('show', 'Christmas greeting: failed stage=show error=' . _first($@) . ' (' . (eval { $member->id } || '?') . ')');
            }
            $reached = $ok;    # re-review R2-IN-02: members is the group size, reached the members the show reached
            if (!$ok) {
                ($outcome, $reason) = ('failed', 'show');
                $entry->{shown} = 0;
            }
        }

        _line($outcome, $reason, $now, $title, $draw eq '-' ? '-' : sprintf('%.3f', $draw), scalar @members, $material, $mac,
            $pref, $keyword, $reached);
        _armRepeat($master, 0) if $entry->{shown};    # D-10
        1;
    } or _warn('fire', 'Christmas greeting: failed stage=fire error=' . _first($@) . " ($mac)");
    return;
}

# --- D-10: the repeat --------------------------------------------------------------
# A title that got the greeting (keyword or draw) shows it again every REPEAT_S while the same title keeps playing
# on that master. One repeat timer per master; a new decision, a stop, the switch, the window, a title change and a
# group change end it; while paused a tick shows nothing and the cadence goes on. Seek, pause and resume reach _fire
# as a repeat of the same start and leave this timer alone. The lines are `repeat shown|held|ended`, never
# `shown|skipped|failed reason=`: the decision counts of the rig gates and extract-run stay the start decisions.

sub _armRepeat {
    my ($master, $n) = @_;
    $KILL_TIMERS->($master, \&_repeat);
    $SET_TIMER->($master, $NOW->() + REPEAT_S, \&_repeat, $n || 0);
    weaken($repeating{ $master->id } = $master);
    return;
}

sub _stopRepeat {
    my ($master) = @_;
    return unless delete $repeating{ $master->id };
    $KILL_TIMERS->($master, \&_repeat);
    return;
}

sub _repeat {
    my ($master, $n) = @_;
    $n ||= 0;
    my $mac = '?';
    eval {
        $mac = $master->id;
        delete $repeating{$mac};
        my $entry = $decided{$mac};
        my $song  = $entry ? $entry->{song} : undef;
        my $title = $entry ? $entry->{title} : '';
        my $now   = $NOW->();
        my $ended = sub { _rline('ended', $_[0], $n, $now, $title, $mac); return 1 };

        my $cur = $master->master || $master;
        if ($cur->id ne $mac) {
            # re-review R3-WR-01: LMS re-elects the master inside the same group (the old one went inactive) and the
            # same Song plays on: the decision and the repeat move to the new master. A join into another group
            # plays another Song and ends the repeat.
            my $p = ($entry && $song) ? $cur->playingSong : undef;
            return $ended->('group') unless $p && refaddr($p) == refaddr($song);
            delete $decided{$mac};
            $master = $cur;
            $mac    = $cur->id;
            $decided{$mac} = $entry;
        }
        return $ended->('state') unless $entry && $entry->{shown};
        return $ended->('stopped') if $master->can('isStopped') && $master->isStopped;
        my $playing = $master->playingSong;
        return $ended->('title') unless $song && $playing && refaddr($playing) == refaddr($song);
        return $ended->('pref_off') unless $PREF_ON->();
        return $ended->('window') unless inWindow($now);
        if ($master->can('isPaused') && $master->isPaused) {
            # re-review R3-IN-02: the held line once per pause, the cadence goes on
            _rline('held', 'paused', $n, $now, $title, $mac) unless $entry->{held};
            $entry->{held} = 1;
            _armRepeat($master, $n);
            return 1;
        }
        $entry->{held} = 0;
        my $url = _urlOf($song);
        if ($url =~ m{^spoton://connect-}) {
            # re-review R3-IN-01, R3-IN-03: only a Connect song changes its track inside the same Song. The track
            # identity Connect.pm records at the change event decides first, the title (late after a failed fetch)
            # second; Browse and per-track songs need neither read.
            my $ev = _eventUri($master);
            return $ended->('track') if length $entry->{ev} && length $ev && $ev ne $entry->{ev};
            my $t = $TITLE_OF->($master, $song, $url);
            $t = '' if !defined $t || $t eq LOADING;
            return $ended->('title') if length $t && length $title && $t ne $title;
        }
        # re-review R3-IN-01: no repeat after the title's own length (playing ticks only, from the decision)
        $entry->{played} += REPEAT_S;
        return $ended->('duration') if $entry->{dur} > 0 && DELAY_S + $entry->{played} > $entry->{dur};

        my @members  = _members($master);
        my $material = (eval { $MATERIAL->() } ? 1 : 0);    # re-review R3-IN-03: a log field only, as in _fire
        my $ok = 0;
        for my $member (@members) {
            eval {
                my $text = $STRING->($member, TOKEN);
                my $err = $SHOW->($member, [$text], {
                    type             => 'info',
                    line             => 1,
                    duration         => SHOW_S,
                    material_text    => "$text " . TREE,
                    material_seconds => SHOW_S,
                });
                die $err if defined $err;
                $ok++;
                1;
            } or _warn('repeat', 'Christmas greeting: failed stage=repeat error=' . _first($@) . ' (' . (eval { $member->id } || '?') . ')');
        }
        return $ended->('show') unless $ok;
        $n++;
        $entry->{n} = $n;
        if ($log->is_info) {
            (my $shown = $title) =~ s/"/'/g;
            $log->info(sprintf('Christmas greeting: repeat shown n=%d date=%s members=%d material=%s reached=%d title="%s" (%s)',
                $n, _date($now), scalar @members, $material, $ok, $shown, $mac));
        }
        _armRepeat($master, $n);
        1;
    } or _warn('repeat', 'Christmas greeting: failed stage=repeat error=' . _first($@) . " ($mac)");
    return;
}

# _adopt($master, $song) -> entry | undef. Re-review R3-WR-01: the decision of the playing Song may sit under the id
# of a former master of this group (re-elected by LMS); it moves to $master, its repeat timer with it. The same
# Song object means the same controller, so this never crosses groups.
sub _adopt {
    my ($master, $song) = @_;
    my $mac = $master->id;
    for my $id (keys %decided) {
        next if $id eq $mac;
        my $e = $decided{$id};
        next unless $e && $e->{song} && refaddr($e->{song}) == refaddr($song);
        $decided{$mac} = delete $decided{$id};
        if (exists $repeating{$id}) {
            my $old = delete $repeating{$id};
            $KILL_TIMERS->($old, \&_repeat) if $old;
            _armRepeat($master, $e->{n} || 0) if $e->{shown};
        }
        return $e;
    }
    return;
}

# _eventUri($client) -> the Spotify URI Connect.pm records at a track change event ('' when unknown)
sub _eventUri {
    my ($client) = @_;
    return '' unless $client->can('pluginData');
    my $u = $client->pluginData('eventTrackUri');
    return defined $u ? "$u" : '';
}

# _duration($song) -> seconds (0 when unknown)
sub _duration {
    my ($song) = @_;
    my $d = eval { $song->can('duration') ? $song->duration : 0 };
    return ($d && $d =~ /^\d+(?:\.\d+)?$/) ? $d : 0;
}

# _rline($kind, $reason, $n, $now, $title, $mac): `repeat held|ended reason=...`
sub _rline {
    my ($kind, $reason, $n, $now, $title, $mac) = @_;
    return unless $log->is_info;
    (my $shown = defined $title ? $title : '') =~ s/"/'/g;
    $log->info(sprintf('Christmas greeting: repeat %s reason=%s n=%d date=%s title="%s" (%s)',
        $kind, $reason, $n, _date($now), $shown, $mac));
    return;
}

# _line($outcome, $reason, $now, $title, $draw, $members, $material, $mac[, $pref, $keyword, $reached])
sub _line {
    my ($outcome, $reason, $now, $title, $draw, $members, $material, $mac, $pref, $keyword, $reached) = @_;
    return unless $log->is_info;    # review WR-04: no sprintf and no seam call at the default level WARN
    $pref    = (eval { $PREF_ON->() } ? 1 : 0) unless defined $pref;
    $keyword = isChristmasTitle($title) ? 1 : 0 unless defined $keyword;
    (my $shown = $title) =~ s/"/'/g;
    $reached = '-' unless defined $reached;
    $log->info(sprintf('Christmas greeting: %s reason=%s date=%s pref=%d keyword=%d draw=%s members=%d material=%s reached=%s title="%s" (%s)',
        $outcome, $reason, _date($now), $pref, $keyword, $draw, $members, $material, $reached, $shown, $mac));
    return;
}

# inWindow($epoch) -> 1 | 0: 20 to 26 December, server local date (D-05).
sub inWindow {
    my ($epoch) = @_;
    my @t = localtime($epoch);
    return ($t[4] == MONTH && $t[3] >= DAY_FROM && $t[3] <= DAY_TO) ? 1 : 0;
}

# logoWanted() -> 1 | 0 (scalar), (wanted, pref, date) (list). 100-01 (D-03): the Christmas logo follows the
# greeting's switch and window - the pref and the clock are read once, here, through the same seams, so there is no
# second setting and no second copy of the window constants. Logo::init takes the decision at LMS start (D-04).
sub logoWanted {
    my $pref = $PREF_ON->() ? 1 : 0;
    my $now  = $NOW->();
    my $want = ($pref && inWindow($now)) ? 1 : 0;
    return wantarray ? ($want, $pref, _date($now)) : $want;
}

# isChristmasTitle($title) -> 1 | 0
# Case-insensitive on the decoded, upgraded string (Perl 5.10 has no
# unicode_strings feature: the upgrade gives \b, \w and lc Unicode semantics).
# Featuring segments are cut first: artist names such as JuL or Noel must not decide.
sub isChristmasTitle {
    my ($title) = @_;
    return 0 unless defined $title && length $title;
    my $t = "$title";
    utf8::decode($t) unless utf8::is_utf8($t);    # bytes, as titles from the LMS database can arrive
    utf8::upgrade($t);
    $t = lc $t;
    $t = _cutFeaturing($t);
    return $t =~ $KEYWORD_RE ? 1 : 0;
}

sub _cutFeaturing {
    my ($t) = @_;
    $t =~ s/[\(\[]\s*(?:feat\.?|ft\.|featuring|with)\s[^\)\]]*[\)\]]?//g;
    $t =~ s/\s(?:feat\.|ft\.|featuring)\s.*?(?=\s-\s|\z)//s;    # review IN-02: up to the next " - "
    return $t;
}

# --- helpers ---------------------------------------------------------------------

sub _members {
    my ($master) = @_;
    my @m;
    @m = grep { $_ } $master->syncGroupActiveMembers if $master->can('syncGroupActiveMembers');
    return @m ? @m : ($master);
}

sub _urlOf {
    my ($song) = @_;
    return '' unless $song;
    my $track = $song->track or return '';
    my $url = $track->url;
    return defined $url ? "$url" : '';
}

sub _date {
    my @t = localtime($_[0]);
    return sprintf('%04d-%02d-%02d', $t[5] + 1900, $t[4] + 1, $t[3]);
}

# _warn($stage, $message): IN-04 - a systematic failure would write one WARN per title start (or per member) at
# the default level; the first per stage and LMS run warns, the rest go to debug. shutdown() starts over.
sub _warn {
    my ($stage, $message) = @_;
    if ($warned{$stage}++) { $log->debug($message) }
    else                   { $log->warn($message) }
    return;
}

sub _first {
    my ($err) = @_;
    $err = 'unknown error' unless defined $err && length $err;
    ($err) = split /\n/, $err;
    return $err;
}

1;
