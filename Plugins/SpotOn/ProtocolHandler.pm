package Plugins::SpotOn::ProtocolHandler;

use strict;
use warnings;

use base qw(Slim::Formats::RemoteStream);

use Scalar::Util qw(blessed);
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(cstring);
use Slim::Utils::Versions;
use Slim::Utils::Cache;
use Slim::Utils::Network;
use Digest::MD5 qw(md5_hex);
use Time::HiRes;
use Plugins::SpotOn::Logo ();   # 100-01: start-time logo decision (fallback cover)

my $log   = logger('plugin.spoton');
my $prefs = preferences('plugin.spoton');
my $serverPrefs = preferences('server');
# M5: cache version lives in Plugin.pm (single source of truth). Plugin.pm is
# always compiled first in production (this module is runtime-require'd).
my $cache = Slim::Utils::Cache->new('spoton', Plugins::SpotOn::Plugin::SPOTON_CACHE_VERSION());
my $CRLF  = "\x0d\x0a";

# D-05: debounce — one in-flight re-fetch per URL
our %_pendingRefetch;
our %_episodeBackfillAt;   # 99-03: episode id -> time of the last backfill getEpisode
use constant EPISODE_BACKFILL_DEBOUNCE_S => 60;
use constant EPISODE_BACKFILL_RETRIES    => 2;   # 99-04: tries after a failed one, one per debounce
use constant SHOW_HEAL_HOLD_S            => 300; # 99-04: how long a record the info menu completed keeps its old rows
our %_unplayableCheckAccountAt;   # 99-03: last lock refresh check per account
use constant UNPLAYABLE_RECHECK_S => 60;
use constant REFRESH_PAGE_CAP     => 10;   # 99-04: pages of one show the lock refresh reads at most
use constant EXTERNAL_LOOKUP_DEADLINE_S => 8;    # 99.1-04: then scanUrl answers with the daemon path
use constant EXTERNAL_SCAN_MARGIN_S     => 10;   # 99.1-04: on top of LMS's remotestreamtimeout
use constant EXTERNAL_RESOLVE_DEADLINE_S => 8;   # 99.1-06: the whole publisher redirect chain
use constant EXTERNAL_RESOLVE_MAX_HOPS   => 7;   # 99.1-06: LMS's own maxRedirects default

# Guard against recursive setCurrentTitle -> getCurrentTitle -> getMetadataFor
our $_applyingCurrentTitle = 0;

sub _displayTitleFromMeta {
    my ($meta) = @_;
    return '' unless $meta && ref $meta eq 'HASH';
    return '' unless $meta->{title};
    return $meta->{artist}
        ? "$meta->{artist} - $meta->{title}"
        : $meta->{title};
}

sub _applyRuntimeMetadata {
    my ($client, $song, $logicalUrl, $meta) = @_;
    return unless $meta && ref $meta eq 'HASH';
    return unless $logicalUrl;

    $meta->{url} ||= $logicalUrl;

    if ($song) {
        if ($meta->{duration} && !($song->duration && $song->duration > 0)) {
            $song->duration($meta->{duration});
        }
    }

    # Phase 82 (Befund 2, D-04): a length that arrives asynchronously (the
    # API refetch, or a later getMetadataFor cache hit) releases a
    # T_meta-held successCb and promotes seekable back to 1. Delivered to
    # the backend role (84-08: notify('noteDuration'); a backend without a
    # player engine answers 'unsupported'). Best-effort -- eval-guarded:
    # $client here can be a lightweight test/UI double without a real
    # id(); metadata display must never crash on it.
    if ($client && $logicalUrl =~ m{^spoton://(?:track|episode):} && $meta->{duration}) {
        eval {
            require Plugins::SpotOn::Unified::DaemonManager;
            my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
            $be->notify('noteDuration', url => $logicalUrl, secs => $meta->{duration}) if $be;
            1;
        };
    }

    # Only set title for the actively playing song — getMetadataFor is called
    # for every queue entry, not just the current track
    return unless $song && $client && $meta->{title};
    my $playing = $client->playingSong || $client->streamingSong;
    return unless $playing && $playing == $song;
    return if $_applyingCurrentTitle;

    local $_applyingCurrentTitle = 1;
    require Slim::Music::Info;
    Slim::Music::Info::setCurrentTitle($logicalUrl, _displayTitleFromMeta($meta), $client);
}

# Track Connect URLs translated to Browse by getNextTrack
my %_translatedConnectUrls;

# Per-client retry state for transient Browse daemon 404s (audio-key throttle)
use constant MAX_BROWSE_404_RETRIES => 3;
use constant BROWSE_404_RETRY_DELAY => 2;   # seconds between retries
my %_browse404Retries;  # "$clientId|$trackUrl" => attempt_count

# Fable-5 review of quick-260910-upw (CR-01): every _asyncRefetch metadata-fetch
# failure -- not just the definitive ones -- must keep a per-url bound on the
# refetch cadence, or a fast-failing 5xx/no_token storms every status poll,
# throttled only by a reactive 429. Transient failures get this short TTL
# instead of the definitive case's 60s so a later success still lands promptly.
use constant META_REFETCH_TRANSIENT_TTL => 15;

# 88 review WR-04: how long a pull-back that fell back to Browse keeps the
# player's entry from pulling again. LMS retries a failed stream start by
# itself (StreamingController::_StopNextIfMore) and that retry has the shape of
# an explicit Play (see getNextTrack); it arrives while the fallback stream is
# still being opened, seconds after the fallback. 30 s covers that and is short
# enough that a later Play of the user is a new gesture with its own pull-back
# (D-03). The helper refuses a second transfer inside 3 s anyway (T-88-12).
use constant PULLBACK_FALLBACK_HOLD_S => 30;

# 84-08 (SEAM-6.2): the former runtime backend-pref check of Phase 72 D-01
# is gone. spoton:// URLs are unchanged across backends; every entry point
# below asks the backend role (DaemonManager->backendFor / backendClass)
# for what differs: content type, sample hints, URLs, the track request.

# _streamingModeIsProxy($client) -- WR-05: per-player streamingMode=proxy (or
# per-player 'global' resolving to a global streamingMode=proxy default,
# GH #96) forces LMS-relayed streaming. canDirectStream's COMPAT-02 gate,
# which runs before every backend's direct-URL answer (84-08: the former
# per-backend Browse branch that ran ahead of it is gone).
sub _streamingModeIsProxy {
    my ($client) = @_;
    return 0 unless $client;

    my $gateClient = $client->can('master') ? $client->master : $client;
    my $mode = $prefs->client($gateClient)->get('streamingMode') || 'global';
    if ($mode eq 'global') {
        $mode = $prefs->get('streamingMode') || 'direct';
    }
    return $mode eq 'proxy' ? 1 : 0;
}

# Phase 76 D-06 note: this class-level default is NOT the transcode-profile
# input -- Slim::Player::Song::open() (Song.pm:375-378) starts from
# Slim::Music::Info::contentType($track) but then unconditionally replaces
# it with our formatOverride($song) result, which is where the per-player
# resolver ('soc' vs 'smp' vs 'son') lives. Kept client-agnostic here on
# purpose: there is no client context at this call site -- hence the role
# CLASS default (84-08, capabilitiesDefault), never a per-player read.
sub contentType { Plugins::SpotOn::Unified::DaemonManager->backendClass->capabilitiesDefault->{contentType} }

sub isRemote    { 1 }

# End-gap early EOF (Soloist): the stream LMS opens for the queued next title DURING the end gap
# of the old one (fake-libpulse ended the old stream early, Control::_earlyEndPlan answered the
# request) is a gapless continuation: the players are still playing the old title's tail from their
# buffers. LMS's remote-stream start threshold (255 KB for FLAC, ~2.3 s of audio) would hold the
# decoder until real-time data had accumulated past the daemon's ~1.5 s prebuffer burst, and the old
# tail runs out first (measured: STMo with 262144 bytes waiting in the decoder). That one stream
# gets EARLY_END_BUFFER_KB. Every other stream gets exactly what Squeezebox.pm play() computes when
# a handler has no bufferThreshold: bitrate/8 * bufferSecs / 1000 KB, at most 255, 20 without a
# known bitrate.
use constant EARLY_END_BUFFER_KB => 20;

sub bufferThreshold {
    my ($class, $client, $url) = @_;

    # Asked through the backend role (the librespot role has no opinion: undef).
    my $continues = eval {
        require Plugins::SpotOn::Unified::DaemonManager;
        my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
        $be ? $be->query('earlyEndContinues', url => $url) : undef;
    };
    return EARLY_END_BUFFER_KB if $continues;

    # The song LMS is about to stream (Squeezebox.pm play() reads it from its SongStreamController;
    # here only the client's StreamingController is at hand: streamingSong). Never dies: this runs
    # inside LMS's stream start.
    my $bitrate = eval {
        my $controller = ($client && blessed($client) && $client->can('controller')) ? $client->controller : undef;
        my $song = ($controller && $controller->can('streamingSong')) ? $controller->streamingSong : undef;
        $song ? $song->streambitrate : undef;
    };
    return 20 unless $bitrate;

    my $bufferSecs = $serverPrefs->get('bufferSecs') || 3;
    my $threshold  = (int($bitrate / 8) * $bufferSecs) / 1000;
    return $threshold > 255 ? 255 : $threshold;
}

sub trackGain {
    my ($class, $client, $url) = @_;

    return unless $client && blessed $client;

    # librespot handles normalization — suppress LMS "Default Adjustment for
    # Remote Streams" so the two do not stack (GH #108).
    return if $prefs->get('normalization');

    my $cprefs = $serverPrefs->client($client);
    return $cprefs->get('replayGainMode') && $cprefs->get('remoteReplayGain');
}

# getFormatForURL($class, $url)
# Returns content type for a given URL:
# - 'soc' for Connect URLs (spoton://connect-*)
# - 'son' for single-track Browse URLs (default)
sub getFormatForURL {
    my ($class, $url) = @_;
    # Phase 73 D-03: every backend's Browse URL plays through the daemon's
    # HTTP endpoint -- the 'soc' PCM-direct/proxy family, the fall-through
    # default below (84-08 deleted the redundant per-backend branch; the
    # result is identical).
    return 'soc' if $url && $url =~ m{spoton://connect-};
    return 'pcm' if $url && $url =~ m{:\d+/stream\b};
    return 'soc' if $url && $url =~ m{:\d+/(?:track|episode)/};  # Phase 28: Browse daemon HTTP URLs
    return 'soc';
}

# scanUrl($class, $url, $args) -- 99.1-03 (D-30, D-31, D-35, GH #239): a podcast episode hosted
# outside Spotify is handed to LMS as the publisher's stream URL, its redirect chain resolved first
# (99.1-06): LMS's remote scanner reads it, the song streams the scanned final URL, and getNextTrack
# switches the song to ProtocolHandler::External.
# The playlist entry stays spoton://episode:<id> with Spotify's title and duration. Every other title
# (tracks, connect- urls, Soloist, Spotify-hosted or locked episodes, a failed lookup, any LMS before 8.2)
# answers with the unchanged current track, so getNextTrack runs as before. $args->{cb} is called exactly once, also
# when something dies in the lookup answer or in the scanner callback (both run from the event loop).
# Needs LMS 8.2: 8.0 and 8.1 set streamUrl back to the track url after this callback (Player/Song.pm), which
# is the playlist url by then, so there the episode stays on the daemon path (99.1-04 A1-WR-1).
sub scanUrl {
    my ($class, $url, $args) = @_;
    my $song = $args->{song};
    # LMS's playlist scanner can call this without a song
    return $args->{cb}->(Slim::Schema->objectForUrl({ url => $url, create => 1 })) unless $song;

    my $done = 0;
    my @deadlines;
    my $answer = sub {
        return if $done++;
        Slim::Utils::Timers::killTimers($song, $_) for splice @deadlines;
        $args->{cb}->(@_);
    };
    my $pass = sub { $answer->($song->currentTrack) };
    # LMS waits for this callback without a limit of its own (99.1-04 A1-WR-3)
    my $deadline = sub {
        my ($seconds, $expired) = @_;
        my $timer = sub {
            return if $done;
            eval { $expired->(); 1 } or $log->error('scanUrl: deadline answer died: ' . _logSafe($@));
        };
        push @deadlines, $timer;
        Slim::Utils::Timers::setTimer($song, Time::HiRes::time() + $seconds, $timer);
    };

    my ($id, $accountId);
    eval {
        if (($url // '') =~ m{\Aspoton://episode:([A-Za-z0-9]{1,40})\z}
            && Slim::Utils::Versions->compareVersions($::VERSION, '8.2.0') >= 0)
        {
            my $episodeId = $1;
            # fails closed (99.1-04 A1-IN-4): a backend that cannot be named keeps the daemon path
            require Plugins::SpotOn::Unified::DaemonManager;
            if ((Plugins::SpotOn::Unified::DaemonManager->backendName // 'soloist') ne 'soloist') {
                require Plugins::SpotOn::Plugin;
                $accountId = Plugins::SpotOn::Plugin::_getAccountId($song->master);
                # a locked title passes through: getNextTrack refuses it as before, without a request
                $id = $episodeId if $accountId && !$cache->get("spoton_unplayable_${accountId}_$episodeId");
            }
        }
        1;
    } or undef $id;
    return $pass->() unless $id;

    # $code is what LMS gets, $why what the log says
    my $fail = sub {
        my ($why, $code) = @_;
        if ($done) {
            $log->error("scanUrl: external episode $id: error after the answer: " . _logSafe($why));
            return;
        }
        $log->warn("scanUrl: external episode $id not playable from the publisher (" . _logSafe($why) . ") ("
            . _songMac($song) . ")");
        $answer->(undef, $code || 'PROBLEM_OPENING_REMOTE_URL');
    };

    my $handled;
    eval {
        require Plugins::SpotOn::API::SpClient;
        Plugins::SpotOn::API::SpClient->getEpisodeExternalUrl($accountId, $id, sub {
            my ($publisher) = @_;
            return if $done;   # the deadline answered with the daemon path
            $handled = 1;
            eval {
                if ($publisher) {
                    Slim::Utils::Timers::killTimers($song, $_) for splice @deadlines;
                    # armed when the scan really starts: the resolve has its own deadline (99.1-06 A1-WR-2)
                    _scanExternalEpisode($url, $id, $publisher, $args, \$done, $answer, $fail, sub {
                        $deadline->(($serverPrefs->get('remotestreamtimeout') || 15) + EXTERNAL_SCAN_MARGIN_S,
                            sub { $fail->('the scan did not answer', 'PROBLEM_CONNECTING') });
                    });
                }
                else {
                    $pass->();
                }
                1;
            } or $fail->($@);
        }, _songMac($song));
        1;
    } or do {
        $log->warn("scanUrl: external episode $id: lookup died: " . _logSafe($@));
        $pass->() unless $handled;   # today's path
    };
    $deadline->(EXTERNAL_LOOKUP_DEADLINE_S, sub {
        $log->warn("scanUrl: external episode $id: no lookup answer after " . EXTERNAL_LOOKUP_DEADLINE_S
            . " s, the daemon path opens it (" . _songMac($song) . ")");
        $pass->();
    }) unless $handled || $done;
    return;
}

# _sendResolveRequest($state, $finish, $url) -- 99.1-06: one ranged HTTP/1.1 GET of the publisher's
# redirect chain, the socket closed at the headers. LMS follows 301, 302, 303 and 307 itself and ignores
# what onRedirect returns, so the hop bound is the maxRedirect it gets: the hops left. A 308 it does not
# follow; that one is followed here with the next request.
sub _sendResolveRequest {
    my ($state, $finish, $url) = @_;

    my $request = HTTP::Request->new(GET => $url);
    $request->protocol('HTTP/1.1');   # without it LMS sends HTTP/1.0 (Async/HTTP.pm)
    $request->header(Range => 'bytes=0-1');

    # every answer of LMS: close the socket at the headers, nothing after the first end of the chain
    my $answered = sub {
        my ($code) = @_;
        return sub {
            my ($http, @rest) = @_;
            eval {
                $http->disconnect;
                delete $state->{http};
                $code->($http, @rest) unless $state->{done};
                1;
            } or $finish->(undef, 'error ' . _logSafe($@));
        };
    };

    my $http = Slim::Networking::Async::HTTP->new;
    $state->{http} = $http;
    $http->send_request({
        request     => $request,
        maxRedirect => EXTERNAL_RESOLVE_MAX_HOPS - $state->{hops},
        Timeout     => EXTERNAL_RESOLVE_DEADLINE_S,
        onRedirect  => sub {
            my ($next) = @_;
            $state->{hops}++;
            if ($state->{done}) {   # the deadline fired: LMS would follow on, but refuses a non-http URL
                $next->uri(URI->new('about:blank'));
                return;
            }
            eval {
                if ($state->{hops} > EXTERNAL_RESOLVE_MAX_HOPS) {
                    # the bound here too: LMS 8.2.0 reads a maxRedirect of 0 as 7. It ignores what this
                    # returns, but refuses to request a URL that is not http(s)
                    $next->uri(URI->new('about:blank'));
                    $finish->(undef, 'redirect limit');
                }
                else {
                    $finish->(undef, 'not http') unless ($next->uri->scheme // '') =~ /\Ahttps?\z/i;
                }
                1;
            } or $finish->(undef, 'error ' . _logSafe($@));
        },
        onHeaders   => $answered->(sub {
            my ($http) = @_;
            my $code = $http->response->code // '';
            my $location = $code eq '308' ? $http->response->header('Location') : undef;
            if ($location) {
                return $finish->(undef, 'redirect limit') if $state->{hops} >= EXTERNAL_RESOLVE_MAX_HOPS;
                $state->{hops}++;
                my $next = URI->new_abs($location, $http->request->uri);
                return $finish->(undef, 'not http') unless ($next->scheme // '') =~ /\Ahttps?\z/i;
                return _sendResolveRequest($state, $finish, $next->as_string);
            }
            return $finish->(undef, "status $code") unless $code =~ /\A2\d\d\z/;
            $finish->($http->request->uri->as_string);
        }),
        onError     => $answered->(sub {
            my ($http, $error) = @_;
            $finish->(undef, _resolveErrorReason($http, $error));
        }),
    });
    return;
}

# _resolveErrorReason($http, $error) -- by the error text, never by the response code: LMS keeps the last
# 3xx response across followed hops, so a transport error after a hop still carries it
sub _resolveErrorReason {
    my ($http, $error) = @_;
    $error //= '';
    return 'redirect limit' if $error eq 'Redirection limit exceeded' || $error eq 'Redirection without location';
    return 'not http' if index($error, 'Cannot request non-HTTP URL') == 0;
    my $response = $http->response;
    return 'status ' . $response->code if $response && $error eq $response->status_line;
    return 'error ' . _logSafe($error);
}

# _resolvePublisherUrl($id, $publisher, $song, $cb) -- 99.1-06 (GAP_991_05): LMS scans and streams with
# HTTP/1.0, which a publisher's redirect host can refuse with 426 (GH #239). So the redirect chain is
# followed here with HTTP/1.1, within EXTERNAL_RESOLVE_MAX_HOPS hops and EXTERNAL_RESOLVE_DEADLINE_S.
# $cb->($final) is called exactly once: the URL that answered 2xx, or undef with one WARN line logged.
# Never dies.
sub _resolvePublisherUrl {
    my ($id, $publisher, $song, $cb) = @_;
    # the timer is keyed on this hash, never on the song: scanUrl counts the song's timers
    my $state = { done => 0, hops => 0 };

    my $finish = sub {
        my ($final, $reason) = @_;
        return if $state->{done}++;
        my $timer = delete $state->{timer};
        # nothing here may keep the callback from running: LMS waits for it
        if ($timer) {
            eval { Slim::Utils::Timers::killTimers($state, $timer); 1 }
                or $log->error("scanUrl: external episode $id: redirect timer: " . _logSafe($@));
        }
        eval {
            my $first = Plugins::SpotOn::API::SpClient::_urlHost($publisher);
            if (defined $final) {
                main::INFOLOG && $log->is_info && $log->info("scanUrl: external episode $id: "
                    . "publisher redirect resolved over HTTP/1.1 (hosts $first -> "
                    . Plugins::SpotOn::API::SpClient::_urlHost($final) . ", scheme "
                    . ($final =~ /\Ahttps:/i ? 'https' : 'http') . ", hops $state->{hops}) (" . _songMac($song) . ")");
            }
            else {
                $log->warn("scanUrl: external episode $id: "
                    . "publisher redirect not resolved ($reason), LMS gets the publisher URL (host $first) ("
                    . _songMac($song) . ")");
            }
            1;
        };
        eval { $cb->($final); 1 }
            or $log->error("scanUrl: external episode $id: redirect answer died: " . _logSafe($@));
    };

    eval {
        require HTTP::Request;
        require URI;
        require Slim::Networking::Async::HTTP;
        require Plugins::SpotOn::API::SpClient;

        $state->{timer} = sub {
            my $http = delete $state->{http};
            eval { $http->disconnect if $http; 1 }
                or $log->error("scanUrl: external episode $id: redirect socket: " . _logSafe($@));
            $finish->(undef, 'timeout');
        };
        Slim::Utils::Timers::setTimer($state, Time::HiRes::time() + EXTERNAL_RESOLVE_DEADLINE_S, $state->{timer});

        _sendResolveRequest($state, $finish, $publisher);
        1;
    } or $finish->(undef, 'error ' . _logSafe($@));
    return;
}

# _scanExternalEpisode($url, $id, $publisher, $args, $done, $answer, $fail) -- the publisher's redirect
# chain is resolved first, then LMS scans the URL it ends at (the publisher URL itself when the resolution
# fails); $url is the playlist entry. A scan that does not end in audio (an HTTP error, an HTML page) fails.
# $armed->() starts scanUrl's scan deadline, once the scan is under way.
sub _scanExternalEpisode {
    my ($url, $id, $publisher, $args, $done, $answer, $fail, $armed) = @_;
    my $song = $args->{song};

    require Slim::Utils::Scanner::Remote;
    my $started = 0;
    my $scan = sub {
        my ($target) = @_;
        return if $started++ || $$done;
        eval {
            Slim::Utils::Scanner::Remote->scanURL($target, { %$args, cb => sub {
                my ($scanned, $error) = @_;
                return if $$done;   # answered already: the late track is not taken over
                eval {
                    if ($scanned && Slim::Music::Info::isSong($scanned)) {
                        _takeScannedEpisode($url, $id, $target, $song, $scanned);
                        $answer->($scanned);
                    }
                    else {
                        my $why = $error || 'PROBLEM_OPENING_REMOTE_URL';
                        $fail->($why, $why);
                    }
                    1;
                } or $fail->($@);
            } });
            $armed->() unless $$done;
            1;
        } or $fail->($@);
    };

    eval {
        _resolvePublisherUrl($id, $publisher, $song, sub { $scan->($_[0] // $publisher) });
        1;
    } or do {
        $log->warn("scanUrl: external episode $id: redirect resolution died: " . _logSafe($@));
        $scan->($publisher);   # today's path
    };
    return;
}

# _takeScannedEpisode($url, $id, $publisher, $song, $scanned) -- the scanned track becomes the playlist
# entry: it streams the final URL and carries Spotify's title and duration, never the publisher file's.
sub _takeScannedEpisode {
    my ($url, $id, $publisher, $song, $scanned) = @_;

    # as the LMS Podcast plugin: the scanner can turn %21 into !, which breaks some publisher URLs
    require URI;
    if (URI->new($scanned->url)->path =~ /!/ && URI->new($publisher)->path !~ /!/) {
        (my $repaired = $scanned->url) =~ s/!/%21/g;
        $scanned->url($repaired);
    }
    # an overlapping scan of the same episode gets the same LMS track, renamed to the playlist url by then
    my $final = $scanned->url;
    $final = $publisher unless $final =~ m{\Ahttps?://}i;

    my $original = $song->track;
    my $meta     = $cache->get('spoton_meta_' . md5_hex($url));

    my $duration = $meta ? $meta->{duration} : undef;
    $duration = ($original && $original->can('secs')) ? $original->secs : undef
        unless $duration && $duration > 0;
    if ($duration && $duration > 0) {
        $scanned->secs($duration);
        $song->duration($duration);
    }

    my $title = ($original && $original->can('title')) ? $original->title : undef;
    if (!(defined $title && length $title) && _metaCurrent($meta) && $meta->{title}) {
        $title = $meta->{artist} ? "$meta->{title} - $meta->{artist}" : $meta->{title};
    }
    # LMS's scanner names an untagged file after its url: never show the publisher url as the title
    $title = _placeholderMeta($url)->{title}
        if !(defined $title && length $title) && ($scanned->title // '') =~ m{\A(?:\z|https?://)}i;
    $scanned->title($title) if defined $title && length $title;

    $scanned->redir(undef) if $scanned->can('redir');
    $scanned->cover(0);      # artwork comes from getMetadataFor, never from the publisher file
    $scanned->url($url);     # from here every url based lookup finds this track under the playlist entry
    Slim::Schema->clearContentTypeCache($url) if Slim::Schema->can('clearContentTypeCache');
    $song->master->currentPlaylistUpdateTime(Time::HiRes::time())
        if $song->master && $song->master->can('currentPlaylistUpdateTime');

    # last: a die above leaves the song unmarked, without a publisher stream url
    $song->streamUrl($final);
    $song->pluginData(externalStream => 1);

    main::INFOLOG && $log->is_info && $log->info("scanUrl: external episode $id handed to LMS (host "
        . Plugins::SpotOn::API::SpClient::_urlHost($final) . ", type " . ($scanned->content_type // 'unknown')
        . ", bitrate " . (($scanned->can('prettyBitRate') && $scanned->prettyBitRate) || 'unknown') . ") ("
        . _songMac($song) . ")");
    return;
}

# _songMac($song) -> the player id for a log line, never dies
sub _songMac {
    my ($song) = @_;
    my $mac = eval { $song->master->id };
    return defined $mac ? $mac : 'none';
}

# _logSafe($text) -> one line without any URL or query string (a publisher URL reaches the log as its host only)
sub _logSafe {
    my ($text) = @_;
    my ($line) = split /\n/, ($text // '');
    $line //= '';
    $line =~ s/[\x00-\x1f\x7f]//g;   # removed first: a CR inside a URL would cut it and leave its path
    $line =~ s{\S*://\S*}{<url>}g;
    $line =~ s{\?\S+}{?...}g;
    return $line;
}

# contentTypeFor($class, $client)
# Returns ($type, $resolver, $resolved): the per-player stream content type
# (the INPUT side of the LMS transcoding key) plus the two facts it was
# derived from. The ONE mapping from "what the backend resolved" to "which
# convert rule LMS runs": formatOverride (playback) and
# DaemonManager->effectiveFormat/effectiveOutput (every display surface) both
# call it, so what the player page says is what playback does (74b D-08).
#
# Four types, each with exactly ONE rule in custom-convert.conf so the
# player's format-preference order (TranscodingHelper.pm:352-396) can never
# change the outcome (74b D-14):
#   'soc' pure PCM passthrough          (soc pcm * *)
#   'sof' FLAC 16 via the bundled tool  (sof flc * *)
#   'smp' MP3 via the lame tool         (smp mp3 * *, Phase 76 D-07)
#   'son' OGG passthrough               (son ogg * *)
#
# 84-08 (SEAM-6.2): the backend names its format resolver
# (capabilitiesDefault->{formats}); the core calls it on DaemonManager and
# maps the answer. A resolver answers EITHER a format name
# ('pcm'|'flac'|'mp3' -- Phase 76 D-06, the bounded /stream family) OR the
# OGG-passthrough boolean (D-04/D-05/D-08). Mapping:
#   'mp3'          -> 'smp'
#   'flac'         -> 'sof' for an explicit FLAC choice, otherwise 'soc'
#                     (74b D-22: under Soloist the resolver answers 'flac'
#                     for Auto on an flc group, which keeps the stream on
#                     the LMS proxy path; the delivered format stays PCM
#                     through the soc pcm rule until Auto is staged to FLAC)
#   passthrough 1  -> 'son'
#   boolean 0      -> 'soc', except the librespot per-player pref: mp3 ->
#                     'smp'
#   anything else  -> 'soc'
sub contentTypeFor {
    my ($class, $client) = @_;

    require Plugins::SpotOn::Unified::DaemonManager;

    my $resolver = Plugins::SpotOn::Unified::DaemonManager->backendClass->capabilitiesDefault->{formats};
    my $resolved = Plugins::SpotOn::Unified::DaemonManager->$resolver($client);
    $resolved = '' unless defined $resolved;

    # The stored per-player choice (WR-04 chain). Both callers pass the
    # master, the pref lives there.
    my $stored = sub {
        return 'auto' unless $client;
        return $prefs->client($client)->get('streamFormat')
            || $prefs->client($client)->get('connectOggOverride')
            || 'auto';
    };

    my $type;
    if ($resolved eq 'mp3') {
        $type = 'smp';
    }
    elsif ($resolved eq 'flac') {
        # Under Soloist the resolver already answered with a NAME. Re-reading
        # the pref to pick a type would undo a capability downgrade (a
        # downgrade answers 'pcm', never 'flac', RESEARCH Pitfall 3), so the
        # pref is consulted only here, where it separates an explicit FLAC
        # choice from Auto.
        if ($stored->() eq 'flac') {
            $type = 'sof';
        }
        else {
            # 74b D-16/D-22: Auto on an flc group. While the staging seam
            # answers false Auto keeps today's PCM delivery through the soc
            # pcm rule (the stream is on the proxy path either way, the
            # resolver's answer decided that); once it answers true the same
            # proxied stream is delivered as FLAC through the sof rule.
            # Asked only in this branch, never in the path resolver.
            $type = Plugins::SpotOn::Unified::DaemonManager->autoFlacEnabled ? 'sof' : 'soc';
        }
    }
    elsif ($resolved eq '1') {
        $type = 'son';
    }
    elsif ($resolved =~ /^(?:0)?$/) {
        # The librespot boolean answered (no name): the per-player pref picks
        # the single-rule forcing type -- without it 'soc' would let flc/pcm
        # beat mp3 in the player's format-preference order.
        $type = 'soc';
        my $pref = $stored->();
        if ($pref eq 'mp3') {
            $type = 'smp';
        }
        elsif ($pref eq 'flac') {
            # 74b D-04 (code side) / D-15: an explicit FLAC pref under
            # librespot rides the same sof rule (16-bit input is padded
            # losslessly by $SAMPLESIZE$) when every member of the player or
            # sync group can play flc, otherwise it degrades to PCM.
            # Librespot Auto stays unchanged ('son' or 'soc').
            $type = Plugins::SpotOn::Unified::DaemonManager->groupSupportsFlac($client) ? 'sof' : 'soc';
        }
    }
    else {
        $type = 'soc';
    }

    return ($type, $resolver, $resolved);
}

# formatOverride($class, $song)
# Returns the content type (INPUT side of transcoding key) for the current song:
# one of 'soc' (PCM), 'sof' (FLAC), 'smp' (MP3), 'son' (OGG passthrough), see
# contentTypeFor above (74b D-14). For Auto the resolver's 'flac' decides the
# PATH (proxy instead of direct), the type decides the delivered format (74b
# D-22).
#
# LMS Song.pm constructs the transcoding profile key as:
#   formatOverride-outputFormat-*-*  (e.g. soc-pcm-*-* or sof-flc-*-*)
sub formatOverride {
    my ($class, $song) = @_;

    my $client = $song->master;
    my $url = $song->track->url || '';

    my ($fmt, $resolver, $resolved) = $class->contentTypeFor($client);

    $log->warn("[DIAG] formatOverride: mac=" . ($client ? $client->id : 'none') . " url=$url result=$fmt resolver=$resolver resolved=$resolved") if $prefs->get('diagnosticMode');
    return $fmt;
}

# canDirectStreamSong($class, $client, $song)
# Override base class to append seek offset for Browse daemon HTTP URLs.
# Base class (HTTP.pm) returns $direct without seek awareness; we append
# ?start_position=N so the Browse daemon starts decoding at the right offset.
sub canDirectStreamSong {
    my ($class, $client, $song) = @_;

    my $url = $song->currentTrack->url || '';
    my $directUrl = $class->canDirectStream($client, $url);
    return 0 unless $directUrl;

    if ($directUrl =~ m{/(?:track|episode)/} && $song->seekdata && $song->seekdata->{'timeOffset'}) {
        my $offset = $song->seekdata->{'timeOffset'};
        $directUrl .= '?start_position=' . $offset;
        $song->startOffset($offset);
    }

    # Phase 82 (D-04, Befund 1): the &start=<offset> rewrite for the
    # bounded /stream/track?uri=...&g=<gen> URL is REMOVED -- Befund 1
    # established that this restart path never reaches getNextTrack
    # (0/30 seek_arm on LMS `time`, § S-03), so the rewrite it was meant to
    # feed was dead code from the start. Seek/rewind now reach the daemon
    # via canDoAction/getSeekData's marker -> onStream -> requestTrack.

    return $directUrl;
}

# canDirectStream($class, $client, $url)
# Returns HTTP URL for single Connect players, 0 for sync groups and non-Connect.
# D-06: canDirectStream returns HTTP URL for single players; sync groups use new() proxy.
# T-05-16: URL is constructed from Slim::Utils::Network::serverAddr() + daemon port —
# both LMS-controlled, no user input in URL.
sub canDirectStream {
    my ($class, $client, $url) = @_;

    return 0 unless $client;

    # COMPAT-02: per-player streamingMode=proxy (or per-player 'global' resolving
    # to a global streamingMode=proxy default) forces LMS-relayed streaming for
    # BOTH Browse and Connect (D-02) and for every backend (WR-05: it runs
    # before any backend's direct-URL answer) — one gate at the top, no
    # duplication. D-03: this gate is orthogonal to sync-group gating, which
    # the backend's streamUrl applies. D-05: this gate is orthogonal to
    # codec/transcoding format selection.
    # Known, accepted side effect (review finding): in proxy mode this gate
    # returns before the translated-Connect-URL cleanup further down, so an entry
    # can remain in %_translatedConnectUrls; if the user later switches back to
    # direct, one stale entry causes a single harmless extra return 0 (the proxy
    # path in new() absorbs it) — bounded and accepted, no mitigation needed.
    if (_streamingModeIsProxy($client)) {
        main::INFOLOG && $log->is_info && $log->info(
            "canDirectStream: 0 (streamingMode=proxy)"
        );
        return 0;
    }

    # 84-08 (SEAM-6.2): the direct URL itself comes from the backend role
    # (streamUrl browse_direct / connect_direct) -- librespot
    # http://<serverAddr>:<port>/<type>/<id> resp. /stream, the per-track
    # bounded /stream?uri=...&g=<gen> endpoint for the other backend -- with
    # the backend's own format/daemon/synced gates; undef there means 0 here
    # (Synced: new()'s proxy substitution handles it).
    # T-05-16: URLs are built from Slim::Utils::Network::serverAddr() + the
    # daemon port -- both LMS-controlled, no user input in the URL.
    if ($url && $url =~ m{^spoton://(?:track|episode):[A-Za-z0-9]+\z}) {
        require Plugins::SpotOn::Unified::DaemonManager;
        my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
        my $ds_url = $be ? $be->streamUrl($client, $url, 'browse_direct') : undef;
        return defined $ds_url ? $ds_url : 0;
    }

    # Connect URL: direct stream to the daemon's /stream
    if ($url && $url =~ m{spoton://connect-}) {
        # Translated history URL: translate to Browse, skip Direct Stream
        if (delete $_translatedConnectUrls{$url}) {
            main::INFOLOG && $log->is_info && $log->info(
                "canDirectStream: 0 (translated Connect history URL)"
            );
            return 0;
        }
        require Plugins::SpotOn::Unified::DaemonManager;
        my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
        my $ds_url = $be ? $be->streamUrl($client, $url, 'connect_direct') : undef;
        return defined $ds_url ? $ds_url : 0;
    }

    return 0;
}

# requestString($self, $client, $url, $post, $seekdata)
# Override to suppress Range header for Connect proxy connections.
# The base class (HTTP.pm line 971) unconditionally adds "Range: bytes=0-".
# Sending Range to an infinite PCM stream endpoint may cause hyper to respond with
# 206 Partial Content, and triggers LMS's "Persistent service" reconnect path
# (HTTP.pm line 107: !$self->contentLength with Range present). For the binary's
# /stream endpoint, a plain GET without Range is the correct request.
# Non-stream URLs delegate to the base class unchanged (SUPER::requestString).
sub requestString {
    my ($self, $client, $url, $post, $seekdata) = @_;

    my $plain = _daemonRequestString($url);
    return $plain if defined $plain;

    return $self->SUPER::requestString($client, $url, $post, $seekdata);
}

# 79-61 (FULL-1 WR-01): true for the daemon's endless /stream and the Browse
# /track/ and /episode/ endpoints. Shared by the class-method overrides above
# and below (direct streaming) and by the proxied stream object class
# Plugins::SpotOn::ProtocolHandler::Stream at the end of this file.
sub _isDaemonStreamUrl {
    my ($url) = @_;
    return ($url && $url =~ m{:\d+/(?:stream\b|(?:track|episode)/)}) ? 1 : 0;
}

# The plain GET (no Range) for a daemon stream URL, undef for any other URL.
sub _daemonRequestString {
    my ($url) = @_;
    if (_isDaemonStreamUrl($url)) {
        require Slim::Utils::Misc;
        # Phase 28: also suppress Range for Browse daemon /track/ URLs (same reason as /stream).
        my ($server, $port, $path) = Slim::Utils::Misc::crackURL($url);
        my $host = ($port == 80) ? $server : "$server:$port";
        main::INFOLOG && $log->is_info && $log->info(
            "requestString: daemon proxy - plain GET (no Range) for $url"
        );
        return join($CRLF,
            "GET $path HTTP/1.0",
            "Accept: */*",
            "Cache-Control: no-cache",
            "Connection: close",
            "Host: $host",
            "", "",
        );
    }
    return undef;
}

# _playingTitleIsSilent($client) (89-10, ACC-02)
# True when the title LMS holds as playing has produced no audio: LMS reads
# elapsed 0 for it AND the player reports an empty output buffer (0 bytes
# decoded and waiting). LMS starts a stream that ended while buffering as a
# short track (StreamingController _StartStreamout -> _Playing), so a stream
# that ended with 0 bytes becomes a "playing" title that never sounds and
# never reports an end. A title that sounds has one of the two: its decode is
# complete before LMS asks for the next title (the player's decoder-ready
# report triggers that request), so its audio is either played (elapsed
# above 0) or waiting in the output buffer. No output buffer report (undef)
# proves nothing and reads as not silent.
sub _playingTitleIsSilent {
    my ($client) = @_;
    return 0 if $client->controller()->playingSongElapsed();
    my $out = $client->can('outputBufferFullness') ? $client->outputBufferFullness() : undef;
    return (defined $out && $out == 0) ? 1 : 0;
}

# handleDirectError($class, $client, $url, $response, $status_line)
# Called by Squeezebox2::directHeaders when the direct stream returns a non-2xx/3xx status.
# For Browse daemon 404: retry up to MAX_BROWSE_404_RETRIES times with a delay before skipping.
# Transient 404s (audio-key throttle from Spotify) often resolve within seconds.
sub handleDirectError {
    my ($class, $client, $url, $response, $status_line) = @_;

    if ($response == 404 && $url && $url =~ m{:\d+/(?:track|episode)/}) {
        my $streaming = $client->streamingSong();
        my $playing   = $client->playingSong();
        my $prefetch = ($streaming && $playing && $streaming != $playing) ? 1 : 0;
        if ($prefetch && _playingTitleIsSilent($client)) {
            # 89-10 (ACC-02): LMS holds a title as playing that has produced no
            # audio (run 89-05 of 2026-11-19: the helper's empty 200). Waiting
            # for its end would park the queue for the whole title length
            # (275.386 s there) with a silent player; there is no sounding
            # title to preserve (the reason for the deferred skip, 29-03
            # cbe61f7c). Handled as play context: the retry chain below.
            $log->warn("Browse daemon 404 for $url - the playing title has no audio (elapsed 0 s, output buffer 0) - handling as play context");
            $prefetch = 0;
        }
        if ($prefetch) {
            # Prefetch context: current track still playing, schedule skip at track end
            my $remaining = ($client->controller()->playingSongDuration() || 0)
                          - ($client->controller()->playingSongElapsed() || 0);
            $remaining = 1 if $remaining < 1;
            $log->warn("Browse daemon 404 for $url - prefetch context, scheduling skip in ${remaining}s");
            # M9: pass the failing URL — playback state can change before the
            # timer fires, and _skipUnavailable must not skip the wrong track.
            Slim::Utils::Timers::killTimers($client, \&_skipUnavailable);
            Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + $remaining, \&_skipUnavailable, $url);
            return;
        }

        # Play context: retry before skipping (audio-key throttle resilience)
        my $retryKey = $client->id . '|' . $url;
        my $attempt  = ($_browse404Retries{$retryKey} || 0) + 1;
        $_browse404Retries{$retryKey} = $attempt;

        if ($attempt <= MAX_BROWSE_404_RETRIES) {
            $log->warn("Browse daemon 404 for $url - retry $attempt/" . MAX_BROWSE_404_RETRIES
                      . " in " . BROWSE_404_RETRY_DELAY . "s");
            Slim::Utils::Timers::killTimers($client, \&_retryStream);
            Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + BROWSE_404_RETRY_DELAY,
                \&_retryStream);
            return;
        }

        # Exhausted retries — skip to next track and clean up
        $log->warn("Browse daemon 404 for $url - $attempt attempts exhausted, skipping to next track");
        if ($INC{'Plugins/SpotOn/Status.pm'}) {
            Plugins::SpotOn::Status->recordError('warn', 'Browse', "404 retries exhausted, skipping track");
        }
        delete $_browse404Retries{$retryKey};
        Slim::Utils::Timers::killTimers($client, \&_retryStream);
        Slim::Utils::Timers::killTimers($client, \&_skipUnavailable);
        Slim::Utils::Timers::setTimer($client, Time::HiRes::time() + 0.1, \&_skipUnavailable, $url);   # M9
        return;
    }

    $client->failedDirectStream($status_line);
}

# cancelBrowseRetries($class, $client) (89-02, D-15)
# Drops every pending Browse 404 retry or skip of one player: both timers and
# the player's entries of the retry hash. DaemonManager calls it right before
# the LMS stop it sends at the fork's refused-key limit marker -- a pending
# _retryStream would otherwise re-start the very title 2 s after the stop,
# and a pending _skipUnavailable would skip it at track end.
sub cancelBrowseRetries {
    my ($class, $client) = @_;
    return unless $client;

    Slim::Utils::Timers::killTimers($client, \&_retryStream);
    Slim::Utils::Timers::killTimers($client, \&_skipUnavailable);

    my $prefix = $client->id . '|';
    delete @_browse404Retries{ grep { index($_, $prefix) == 0 } keys %_browse404Retries };
    return;
}

# _retryStream($client)
# Re-triggers playback of the current track after a transient 404.
# Uses 'playlist index' with the current index to force a fresh stream attempt,
# which re-enters canDirectStream → handleDirectError if still 404.
sub _retryStream {
    my $client = shift;
    my $idx = Slim::Player::Source::streamingSongIndex($client) // 0;
    $log->info("Retrying stream for playlist index $idx");
    $client->execute(['playlist', 'index', $idx]);
}

sub _skipUnavailable {
    my ($client, $url) = @_;

    # M9: playback state may have changed between scheduling and firing
    # (manual skip, new track, stop) — a late skip would kill the WRONG track.
    # Only skip if the streaming song still matches the 404'd URL.
    if ($url) {
        my $streaming = $client->streamingSong();
        my $streamUrl = '';
        if ($streaming) {
            $streamUrl = $streaming->streamUrl
                || ($streaming->track ? ($streaming->track->url || '') : '')
                || '';
        }
        unless ($streaming && $streamUrl eq $url) {
            main::DEBUGLOG && $log->is_debug && $log->debug(
                "_skipUnavailable: streaming song changed (now: "
                . ($streamUrl || 'none') . ") - dropping stale skip for $url (M9)");
            return;
        }
    }

    # Clean up any leftover retry state for this client
    my $prefix = $client->id . '|';
    delete @_browse404Retries{ grep { index($_, $prefix) == 0 } keys %_browse404Retries };
    $client->execute(['playlist', 'index', '+1']);
}

# canEnhanceHTTP($self, $client, $url)
# Override to return 0 for Connect proxy stream URLs.
# The base class returns $prefs->get('useEnhancedHTTP') which may be non-zero.
# For infinite PCM streams the "Enhanced/Persistent" path (HTTP.pm line 107)
# causes immediate disconnection via range-based reconnections against an
# infinite body. Returning 0 forces LMS to use the normal non-enhanced path.
# Non-stream URLs delegate to the base class unchanged (SUPER::canEnhanceHTTP).
sub canEnhanceHTTP {
    my ($self, $client, $url) = @_;

    if (_isDaemonStreamUrl($url)) {
        # Phase 28: also return 0 for Browse daemon /track/ URLs (same reason as /stream).
        $log->warn("[DIAG] canEnhanceHTTP: url=$url result=0 reason=daemon_proxy_infinite_stream") if $prefs->get('diagnosticMode');
        main::INFOLOG && $log->is_info && $log->info(
            "canEnhanceHTTP: daemon proxy - returning 0 for $url"
        );
        return 0;
    }

    return $self->SUPER::canEnhanceHTTP($client, $url);
}

# new($class, $args)
# Two responsibilities:
# (a) D-08 Browse→Connect mutual exclusion: son:// URL starting while Connect is active
#     → stop the Connect daemon before returning normal stream object
# (b) D-06 Sync-group proxy: spoton://connect-* URL for synced players
#     → substitute HTTP URL so all sync members get audio from binary's HTTP server
#
# Note: DaemonManager require is on-demand (not at top level) per plan acceptance criteria.
sub new {
    my ($class, $args) = @_;

    my $url = $args->{url} || '';

    # 88-06 (D-03 Browse repair, GH #223): getNextTrack translated a dead
    # spoton://connect-* entry to Browse by setting the song's streamUrl to
    # spoton://track|episode:<id>. LMS still hands new() the connect-* URL,
    # and the (b) branch below would then stream the helper's /stream relay
    # (dead after the session moved: the player hangs at 0:00). Continue with
    # the translated URL so the (b2) block builds the /track/<id> (or
    # /episode/<id>) Browse URL. T-88-15: only the anchored track|episode form
    # is accepted, only for connect-* URLs; a live Connect entry has no
    # translated streamUrl and keeps the /stream relay (getNextTrack never
    # translates the librespot claim holder's own live entry, GH #219 WR-01).
    if ($url =~ m{^spoton://connect-} && blessed($args->{song}) && $args->{song}->can('streamUrl')) {
        my $translated = $args->{song}->streamUrl;
        if (defined $translated && $translated =~ m{^spoton://(?:track|episode):[A-Za-z0-9]+\z}) {
            $url  = $translated;
            $args = { %$args, url => $translated };
        }
    }

    # (a) D-08: spoton:// (Browse/single-track) URL while Connect is active.
    # Unified daemon handles Browse/Connect mutual exclusion internally via D-09/D-10 ActiveMode mutex.
    if ($url =~ m{^spoton://(?!connect-)}) {
        my $client = $args->{client};
        if ($client) {
            $client = $client->master if $client->can('master');
            main::INFOLOG && $log->is_info && $log->info(
                "D-08: Browse URL - unified daemon handles mode transition for " . $client->id
            );
        }
    }

    # (b2/b3) Browse URL substitution through the backend role (84-08,
    # SEAM-6.2). new() is only called when canDirectStream() returned 0, so
    # a spoton://track|episode URL always needs the daemon's HTTP endpoint:
    # synced players (sync-group proxy), proxy mode and the transcode path.
    # The role builds the URL -- librespot /<type>/<id>[?start_position=N]
    # (sets the song's startOffset for a seek), the per-track bounded
    # endpoint for the other backend -- and answers undef without an alive
    # daemon + stream port. The url LMS opened is passed explicitly: the
    # role must not re-derive it from the song (Song::open uses
    # `$redir || $track->url`). T-28-08: the regex below only lets an
    # already-validated [A-Za-z0-9]+ id through.
    if ($url =~ m{^spoton://(?:track|episode):[A-Za-z0-9]+\z}) {
        my $client = $args->{client};
        if ($client) {
            $client = $client->master if $client->can('master');
            require Plugins::SpotOn::Unified::DaemonManager;
            my $be   = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
            my $url2 = $be ? $be->streamUrl($client, $args->{song}, 'browse_proxy', url => $url) : undef;
            unless (defined $url2) {
                main::INFOLOG && $log->is_info && $log->info(
                    "Browse URL but no active unified daemon for " . $client->id . " - returning undef"
                );
                return undef;
            }
            $args = { %$args, url => $url2 };
        }
    }

    # (b) D-06: spoton://connect-* URL — substitute HTTP stream URL for sync-group proxy
    if ($url =~ m{spoton://connect-}) {
        my $client = $args->{client};
        if ($client) {
            $client = $client->master if $client->can('master');
            require Plugins::SpotOn::Unified::DaemonManager;
            my $helper = Plugins::SpotOn::Unified::DaemonManager->helperForClient($client);
            if ($helper && $helper->alive && $helper->_streamPort) {
                # CR-05 (82-25): hardcoded, not the auto-detected host IP --
                # see the (b2) block above for the full rationale.
                my $host    = '127.0.0.1';
                my $httpUrl = 'http://' . $host . ':' . $helper->_streamPort . '/stream';
                $log->warn("[DIAG] unified_connect_sync_proxy: mac=" . $client->id . " http_url=$httpUrl") if $prefs->get('diagnosticMode');
                $args = { %$args, url => $httpUrl };
            } else {
                main::INFOLOG && $log->is_info && $log->info(
                    "Connect URL but no active unified daemon for " . ($client ? $client->id : '?') . " - returning undef"
                );
                return undef;
            }
        }
    }

    # 79-61 (FULL-1 WR-01): the stream object is blessed into
    # Plugins::SpotOn::ProtocolHandler::Stream (an HTTP subclass, see the end
    # of this file). Slim::Formats::RemoteStream::new creates the socket with
    # the invocant's class and then calls $self->requestString and
    # $self->canEnhanceHTTP on it; as a plain HTTP object those calls never
    # reached the overrides above, so Range was always sent and Enhanced HTTP
    # followed the LMS pref against the endless daemon stream.
    return Plugins::SpotOn::ProtocolHandler::Stream->new($args);
}

# _openDeadConnectUrl($song, $url, $successCb, $errorCb) -- today's dead-URL
# handling of getNextTrack for a spoton://connect-* URL, moved here unchanged
# (88-06): a cached spotifyUri translates the entry to a Browse URL, otherwise
# the open fails. Terminal: it never calls the transfer path again.
sub _openDeadConnectUrl {
    my ($song, $url, $successCb, $errorCb) = @_;

    # A history URL has a cached spotifyUri (written by _fetchTrackMetadata after
    # the original Connect playback).
    my $meta = $cache->get('spoton_meta_' . md5_hex($url));
    if ($meta && $meta->{spotifyUri}
        && $meta->{spotifyUri} =~ m/^spotify:track:([A-Za-z0-9]+)\z/) {
        my $browseUrl = "spoton://track:$1";
        main::INFOLOG && $log->is_info && $log->info(
            "getNextTrack: translating dead Connect URL to $browseUrl"
        );
        $song->streamUrl($browseUrl);
        if (keys %_translatedConnectUrls >= 200) {
            delete $_translatedConnectUrls{(keys %_translatedConnectUrls)[0]};
        }
        $_translatedConnectUrls{$url} = 1;

        # Set duration from cached metadata for the translated Browse URL
        my $browseMeta = $cache->get('spoton_meta_' . md5_hex($browseUrl));
        if ($browseMeta && $browseMeta->{duration} && $browseMeta->{duration} > 0) {
            $song->duration($browseMeta->{duration});
        }

        $successCb->();
        return;
    }

    main::INFOLOG && $log->is_info && $log->info(
        "getNextTrack: dead Connect URL with no cached spotifyUri - cannot translate"
    );
    $errorCb->('PROBLEM_OPENING', 'No cached track ID for Connect history URL');
    return;
}

# _recheckUnplayable($accountId, $episodeId) -- 99-03: asks Spotify whether a locked title is playable by now
# (a purchase, new audiobook hours) and removes the lock record if it is. LMS skips through a queue of locked
# chapters title by title, so it asks at most once per account within UNPLAYABLE_RECHECK_S.
# The answer comes after the refused start; an error or a playable false keeps the record. A playable true
# also reads the other chapters or episodes of the show (99-04, A2-WR-1): a purchase frees a whole book.
sub _recheckUnplayable {
    my ($accountId, $episodeId) = @_;
    my $now = time();
    return if $now - ($_unplayableCheckAccountAt{$accountId} // 0) < UNPLAYABLE_RECHECK_S;
    $_unplayableCheckAccountAt{$accountId} = $now;

    require Plugins::SpotOn::API::SpClient;
    Plugins::SpotOn::API::SpClient->getEpisode($accountId, $episodeId, sub {
        my ($episode) = @_;
        return unless ref($episode) eq 'HASH' && $episode->{playable};
        Plugins::SpotOn::Plugin::_noteEpisodePlayability($accountId, $episodeId, 1);
        _refreshShowPlayability($accountId, $episode->{show});
    });
    return;
}

# _refreshShowPlayability($accountId, $show) -- 99-04: one pass over the pages of the show's list, REFRESH_PAGE_CAP
# at most, each title through the one writer of the lock record. A failed page ends the pass; records it did not
# reach are kept.
sub _refreshShowPlayability {
    my ($accountId, $show) = @_;
    return unless ref($show) eq 'HASH' && $show->{id};

    my $pages = 0;
    my $fetchPage;
    $fetchPage = sub {
        my ($offset) = @_;
        Plugins::SpotOn::API::SpClient->getShowEpisodes($accountId, $show->{id},
            { offset => $offset, limit => Plugins::SpotOn::API::SpClient->pageLimit('library') }, sub {
            my ($data) = @_;
            my $items = ($data && $data->{items}) || [];
            for my $ep (@$items) {
                next unless $ep && $ep->{id};
                Plugins::SpotOn::Plugin::_noteEpisodePlayability($accountId, $ep->{id}, $ep->{playable},
                    ($ep->{show} ? $ep->{show}{kind} : undef) // $show->{kind});
            }
            my $next = $offset + @$items;
            if (@$items && $next < ($data->{total} || 0) && ++$pages < REFRESH_PAGE_CAP) {
                $fetchPage->($next);
            } else {
                undef $fetchPage;
            }
        });
    };
    $fetchPage->(0);
    return;
}

# getNextTrack($class, $song, $successCb, $errorCb)
# Called by StreamingController before transcoding pipeline starts.
# Translates dead Connect history URLs to Browse URLs so the binary
# receives a valid spoton://track:ID instead of spoton://connect-TIMESTAMP.
sub getNextTrack {
    my ($class, $song, $successCb, $errorCb) = @_;

    # Scope-fence deviation (83-03-EXEC, Nutzerentscheidung, 2026-09-22):
    # unbedingte Eintrittsprotokollierung, VOR jedem Zweig -- die fuenf
    # bereits vorhandenen $log->info(...)-Aufrufe im Rumpf decken nur
    # Sonderpfade ab (tote Connect-URL-Uebersetzung, Deferral); der normale
    # Erfolgspfad einer live Connect-Session (isSpotifyConnect==wahr, weiter
    # unten) hatte bislang KEINE Protokollierung auf jedem Level. Exaktes
    # Idiom der sechs bestehenden [DIAG]-Zeilen dieser Datei (u.a. :187,
    # :206, :263, :284, :292, :311), kein neuer Mechanismus, kein neues Gate.
    $log->warn("[DIAG] getNextTrack: mac=" . ($song->master ? $song->master->id : 'none') . " url=" . ($song->track->url || '')) if $prefs->get('diagnosticMode');

    my $url = $song->track->url || '';

    # 99-03 (D-10): a chapter or episode Spotify reported as not playable for this account ends on LMS's
    # failed-open path, which shows the message on the player and goes on with the next title. No record means
    # play as before.
    if ($url =~ m{\Aspoton://episode:([A-Za-z0-9]{1,40})\z}) {
        my $episodeId = $1;
        require Plugins::SpotOn::Plugin;
        my $accountId = Plugins::SpotOn::Plugin::_getAccountId($song->master);
        my $kind = $accountId ? $cache->get("spoton_unplayable_${accountId}_$episodeId") : undef;
        if ($kind) {
            main::INFOLOG && $log->is_info && $log->info(
                "getNextTrack: episode $episodeId not started, kind=$kind reason=locked");
            # 99-04 (A2-WR-1): the recheck goes first. LMS asks for the next queue entry from inside the error
            # callback, so after it the check would go to the last locked title of the run.
            # RR1-IN-4: whatever the check does, LMS gets its callback
            eval { _recheckUnplayable($accountId, $episodeId); 1 }
                or $log->error("getNextTrack: lock check for episode $episodeId failed: $@");
            if ($kind eq 'audiobook') {
                $errorCb->('PLUGIN_SPOTON_BOOK_UNAVAILABLE');
            } else {
                $errorCb->('PLUGIN_SPOTON_EPISODE_UNAVAILABLE');
            }
            return;
        }
    }

    # 99.1-03 (D-30, D-31): scanUrl handed this episode to LMS. From here LMS's own HTTPS handler opens,
    # seeks and skips it; no daemon is asked. It returns before the Browse duration step below on purpose:
    # the song already has Spotify's duration.
    if ($song->can('pluginData') && $song->pluginData('externalStream')) {
        my ($episodeId) = $url =~ m{\Aspoton://episode:([A-Za-z0-9]{1,40})\z};
        $episodeId //= 'unknown';
        my $why = 'this LMS cannot';
        if ($song->can('_currentTrackHandler')
            && (eval { require Plugins::SpotOn::ProtocolHandler::External; 1 } or do { $why = _logSafe($@); 0 })) {
            $song->_currentTrackHandler('Plugins::SpotOn::ProtocolHandler::External');
            main::INFOLOG && $log->is_info && $log->info("getNextTrack: external episode $episodeId plays through the LMS stream handler ("
                . _songMac($song) . ")");
            $successCb->();
        }
        else {
            $log->warn("getNextTrack: external episode $episodeId: the stream handler cannot be switched ("
                . $why . ", " . _songMac($song) . ")");
            $errorCb->('PLUGIN_SPOTON_EPISODE_UNAVAILABLE');
        }
        return;
    }

    if ($url =~ m{spoton://connect-}) {
        my $client = $song->master;

        require Plugins::SpotOn::Connect;
        if (!Plugins::SpotOn::Connect->isSpotifyConnect($client)) {
            # 88-06 (D-03, D-05, GH #223/#159): Play on a player whose Connect
            # session moved away opens the player's own last Connect entry. The
            # pull-back is tried FIRST, the dead-URL translation to Browse below
            # is the fallback. This open is the ONLY transfer site (the 409 on
            # /control/play only ejects and reopens the entry, so one Play
            # gesture causes at most one /control/transfer, T-88-12). The Browse
            # fallback (_openDeadConnectUrl) is terminal in STATE, not by
            # construction: on_fallback records the entry (connectPullbackFellBack)
            # and an open of the same entry inside PULLBACK_FALLBACK_HOLD_S goes
            # straight to Browse (88 review WR-04, see below).
            #
            # LMS holds the song in TRACKWAIT until one of the two callbacks
            # runs (StreamingController::_getNextTrack, 629-760), so the open can
            # wait for the transfer outcome. A callback of a superseded open is
            # discarded by nextTrackCallbackId (_nextTrackReady 742-747,
            # _nextTrackError 758): when the session's own `start` issues its own
            # `playlist play`, this open simply never answers.
            #
            # Only an explicit Play of the player's own last Connect entry may
            # pull (T-88-31). LMS's _getNextTrack also runs for look-ahead
            # (_NextIfMore / _PlayAndNext, 1000-1025 and 1383, with $ifMoreTracks
            # and another song playing); an explicit Play goes through
            # _StopGetNext (972), which stops first, so the opened song is the
            # controller's only queued song and playingSong returns it
            # (playingSong is songqueue->[-1], 1805). Every other connect-*
            # open (a history entry, a look-ahead) translates at once as before.
            #
            # 88 review WR-04: ONE more caller has the shape of an explicit Play.
            # _StopNextIfMore (1017-1026, the StreamingFailed action in BUFFERING
            # and WAITING_TO_SYNC) also stops first and then opens a FRESH Song
            # for the entry as the only queued song. When the Browse fallback of
            # a pulled entry fails to stream (404 from /track/<id>, a daemon
            # restart, PROBLEM_OPENING), that retry came back here and sent a
            # second /control/transfer with no user gesture. The Song carries
            # nothing that tells the two apart (a new object each time), so the
            # fallback itself is recorded per player and holds for
            # PULLBACK_FALLBACK_HOLD_S; Connect.pm clears the record when it
            # stores a new entry (_rememberConnectPlayUrl).
            my $playing = $client ? $client->playingSong : undef;
            my $last    = Plugins::SpotOn::Connect->lastConnectPlayUrl($client);
            my $fellBack = $client ? $client->pluginData('connectPullbackFellBack') : undef;
            my $fellBackAge = (ref $fellBack eq 'HASH' && ($fellBack->{url} // '') eq $url)
                ? Time::HiRes::time() - ($fellBack->{at} // 0) : undef;
            if (defined $fellBackAge && $fellBackAge < PULLBACK_FALLBACK_HOLD_S) {
                main::INFOLOG && $log->is_info && $log->info(sprintf(
                    "getNextTrack: pull-back fell back %.1f s ago - no second transfer, Browse fallback for %s",
                    $fellBackAge, $url
                ));
            }
            elsif (defined $last && $last eq $url && $playing && $playing == $song) {
                require Plugins::SpotOn::Unified::DaemonManager;
                my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
                if ($be && $be->can('transferBack')) {
                    my $waiting = $be->transferBack(
                        on_fallback  => sub {
                            my ($why) = @_;
                            main::INFOLOG && $log->is_info && $log->info(
                                "getNextTrack: pull-back did not happen (" . ($why // '?') . ") - Browse fallback for $url"
                            );
                            # 88 review WR-04: the fallback is terminal for LMS's own retry
                            $client->pluginData(connectPullbackFellBack => { url => $url, at => Time::HiRes::time() });
                            # 101-08 A1-WR-04 (GH #247, D-09): a seek remembered for this pull-back goes with it - a
                            # later Play of the entry (inside the seek's ttl) must not apply a seek made before a full
                            # Browse playback
                            Plugins::SpotOn::Connect::_clearPendingSeek($client, 'pullback_fallback');
                            _openDeadConnectUrl($song, $url, $successCb, $errorCb);
                        },
                        on_confirmed => sub {
                            my ($cmd, $issuedPlay) = @_;
                            # the start handler's own `playlist play` superseded this open
                            return if $issuedPlay;
                            require Plugins::SpotOn::Unified::DaemonManager;
                            _applySampleHints($song, Plugins::SpotOn::Unified::DaemonManager->backendClass->capabilitiesDefault);
                            $successCb->();
                        },
                    );
                    return if $waiting;
                }
            }
            _openDeadConnectUrl($song, $url, $successCb, $errorCb);
            return;
        }

        # The claim holder: today's order, the dead history URL check first --
        # a history URL has a cached spotifyUri (written by _fetchTrackMetadata
        # after the original Connect playback) and translates to Browse
        # regardless of whether the phone is still connected.
        #
        # GH #219 WR-01 (88-08 rig run 0031, debug gh219-wr01-next-after-pause):
        # the one exception is the player's OWN live entry, the URL Connect.pm
        # last put into `playlist play` (librespot role only, the one with a
        # transferBack, as above; Soloist keeps today's rule, D-06). A live title
        # is cached with a spotifyUri exactly like a history one (Connect.pm
        # _isDeadHistoryUrl note), so the record cannot tell them apart. Translated,
        # the live entry became a Browse URL since 88-06 (new() adopts the
        # translation): an LMS jump (Next) on a live session opened the helper's
        # /track/<id>, the helper shut the player's own Spirc down (D-10) and the
        # /control/next + /control/play that _onPlaylistJump sends once the jump
        # request is done answered 409. The live entry is the running session:
        # it opens the /stream relay like the session's own first open.
        my $liveUrl;
        {
            require Plugins::SpotOn::Unified::DaemonManager;
            my $liveBe = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
            $liveUrl = Plugins::SpotOn::Connect->lastConnectPlayUrl($client)
                if $liveBe && $liveBe->can('transferBack');
        }
        unless (defined $liveUrl && $liveUrl eq $url) {
            my $meta = $cache->get('spoton_meta_' . md5_hex($url));
            if ($meta && $meta->{spotifyUri}
                && $meta->{spotifyUri} =~ m/^spotify:track:([A-Za-z0-9]+)\z/) {
                _openDeadConnectUrl($song, $url, $successCb, $errorCb);
                return;
            }
        }

        {
            # D-08 (Phase 76) / CR-01: the sample-size hint comes from the
            # backend role, set EXPLICITLY for every backend (S32LE from
            # fake-libpulse's /stream, S16LE from librespot) so the $SAMPLESIZE$
            # of the sof FLAC rule and the smp MP3 rule (74b D-14) and the
            # strm pcmsamplesize frame the stream correctly: RemoteTrack objects are cached in-memory by
            # URL (Slim::Schema::RemoteTrack %Cache) and survive a backend
            # switch within one LMS uptime, so a stale hint from the other
            # backend would otherwise misframe the stream (transcode:
            # $SAMPLESIZE$; direct: strm pcmsamplesize).
            require Plugins::SpotOn::Unified::DaemonManager;
            _applySampleHints($song, Plugins::SpotOn::Unified::DaemonManager->backendClass->capabilitiesDefault);
            $successCb->();
            return;
        }
    }

    # Set duration from cached metadata for Browse URLs before transcoding starts.
    # This gives LMS the earliest possible duration information for the seek bar.
    my $browseMeta = $cache->get('spoton_meta_' . md5_hex($url));
    if ($browseMeta && $browseMeta->{duration} && $browseMeta->{duration} > 0) {
        $song->duration($browseMeta->{duration});
    }

    # spoton://track|episode Browse URL: the backend role takes the track
    # request (84-08, SEAM-6.2). The sample hints come from its
    # capabilities and are set EXPLICITLY for every backend (D-08 Phase 76:
    # raw S32LE/44100/stereo from fake-libpulse's /stream, D-04; CR-01:
    # librespot S16LE -- RemoteTrack objects are cached in-memory by URL
    # and survive a backend switch within one LMS uptime, so relying on a
    # "never set" default would leave the other backend's hint in place).
    # They drive both the strm-frame pcm_sample_sizes mapping
    # (Squeezebox.pm:1129) and the $SAMPLESIZE$ substitution in the sof FLAC
    # and smp MP3 convert rules (74b D-14, TranscodingHelper.pm:449).
    #
    # control('track', source => 'getNextTrack') owns the callbacks: the
    # player engine's request (or its deferral while the daemon is still
    # coming up, or the named prerequisite failure), or librespot's direct
    # successCb. The position travels as ms (seekdata timeOffset).
    if ($url =~ m{^spoton://(?:track|episode):[A-Za-z0-9]+\z}) {
        my $client = $song->master;
        require Plugins::SpotOn::Unified::DaemonManager;
        my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
        unless ($be) {
            $successCb->();
            return;
        }

        _applySampleHints($song, $be->capabilities);

        # 96-01 (CONN-01, GH #203 CR-01, D-04): a title left paused on a switched-off player is
        # continued where it stopped. The lazy idle stop remembered the position; the owner's first
        # getNextTrack takes it (DaemonManager owns the record, url + index + age checks, consumed
        # on this read). It travels as seekdata, the one carrier onStream agrees with (a bare
        # position_ms is reset to 0 there). Seekdata the song already has is kept.
        if ($song->can('seekdata')) {
            my $resumePos = eval {
                Plugins::SpotOn::Unified::DaemonManager->takeLazyResume($client, $song, $url);
            };
            $song->seekdata({ timeOffset => $resumePos }) if defined $resumePos && !$song->seekdata;
        }

        my $posMs = ($song->can('seekdata') && $song->seekdata && defined $song->seekdata->{timeOffset})
            ? int($song->seekdata->{timeOffset} * 1000)
            : 0;

        $be->control('track', source => 'getNextTrack',
            url => $url, position_ms => $posMs, song => $song, duration => $song->duration,
            successCb => $successCb, errorCb => $errorCb,
        );

        # Clean slate on Browse entry (Phase 83.1 D-D1): the release happens
        # AFTER the player engine has decided, not before. Its own
        # connect->browse handoff already flips the mode to 'browse' for a
        # foreign uri from getNextTrack; a real in-session getNextTrack
        # (mode still 'connect') keeps its claim. No engine instance (a
        # deferred request, or a backend without one: state mode undef) ->
        # nothing to release.
        my $mode = $be->state->{mode};
        if (defined $mode && $mode ne 'connect') {
            # The require on the connect- branch above does not run here.
            require Plugins::SpotOn::Connect;
            Plugins::SpotOn::Connect->releaseConnectClaim($client, 'browse-entry');
        }

        return;
    }

    $successCb->();
}

# _applySampleHints($song, $caps) -- the backend's samplesize/samplerate/
# channels on the song's RemoteTrack (84-08; each `can`-guarded as before).
sub _applySampleHints {
    my ($song, $caps) = @_;
    my $track = $song->track or return;
    $track->samplesize($caps->{samplesize}) if $caps->{samplesize} && $track->can('samplesize');
    $track->samplerate($caps->{samplerate}) if $caps->{samplerate} && $track->can('samplerate');
    $track->channels($caps->{channels})     if $caps->{channels}   && $track->can('channels');
}

# onStream($class, $player, $song)
# D-05: verified against LMS 9.1.1 (StreamingController.pm:1311-1327; byte-
# identical with tag 9.1.1, see 82-RESEARCH.md § D-07) -- called for EVERY
# stream start (play, EOF/skip, seek N, rewind, reconnect, sync members),
# per player, right after Song::open, immediately before $player->play.
# There is no callback and $player->play runs in the SAME synchronous LMS
# command (Pitfall 2) -- Control arms synchronously when it dispatches from
# here (requestTrack's source => 'onStream').
#
# This is THE consumer for both absicht-erfassende markers (Befund 1/3,
# D-04): getNextTrack remains the entry point for ordinary title changes;
# a restart triggered by canDoAction('rew')/getSeekData (rewind, seek N,
# _Continue reconnect) is NEVER visible to getNextTrack (Befund 1 -- LMS's
# _JumpToTime bypasses it entirely) and reaches Control only here. Without
# a marker or seekdata, this call is the idempotent twin of getNextTrack
# for the SAME title (Befund 1 point 3) -- requestTrack's own idempotency
# absorbs the double entry.
sub onStream {
    my ($class, $player, $song) = @_;

    my $master = $song->master or return;
    # Sync-Mitglieder: onStream is called once per player in the group
    # (A4); only the master requests -- a player engine exists only for
    # the master anyway (the role resolves the master too, but this avoids
    # a second, redundant track request per synced player).
    return unless $player && $player->id eq $master->id;

    my $url = $song->track ? ($song->track->url || '') : '';
    return unless $url =~ m{^spoton://(?:track|episode):[A-Za-z0-9]+\z};

    # 84-08 (SEAM-6.2): the seekdata/marker/startOffset/track-request body
    # lives in the backend role (control('track', source => 'onStream'));
    # a backend without a player engine answers 'unsupported' before any
    # work, exactly the former "no engine -> return".
    require Plugins::SpotOn::Unified::DaemonManager;
    my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($master) or return;
    $be->control('track', source => 'onStream', url => $url, song => $song, duration => $song->duration);
    return;
}

# explodePlaylist($class, $client, $uri, $cb)
# Resolves spoton:// container URIs (album, playlist, show) into lists of individual
# playable track/episode URLs. Called by LMS when playing from Favorites.
# Single tracks/episodes pass through unchanged.
# T-22-01: regex-validated ID extraction — only [A-Za-z0-9]+ IDs reach API calls.
# T-22-02: pagination bounded by API total; max 50/100 per page.
# Forum #424 / GH #238: the playlist branch hands the next page to a 0-delay timer after a page
# that was answered synchronously (cache hit), so a warm list never blocks LMS for more than
# one page; the album and show branches page directly.
sub explodePlaylist {
    my ($class, $client, $uri, $cb) = @_;

    main::INFOLOG && $log->is_info && $log->info("explodePlaylist: $uri");

    # Single track — pass through unchanged
    if ($uri =~ m{^spoton://track:[A-Za-z0-9]+\z}) {
        $cb->([$uri]);
        return;
    }

    # Single episode — pass through unchanged
    if ($uri =~ m{^spoton://episode:[A-Za-z0-9]+\z}) {
        $cb->([$uri]);
        return;
    }

    # Album — fetch album info (name, images) + tracks, pre-cache metadata
    if ($uri =~ m{^spoton://album:([A-Za-z0-9]+)\z}) {
        my $albumId = $1;
        require Plugins::SpotOn::Plugin;
        my $accountId = Plugins::SpotOn::Plugin::_getAccountId($client);
        require Plugins::SpotOn::API::SpClient;

        Plugins::SpotOn::API::SpClient->getAlbum($accountId, $albumId, sub {
            my ($album, $err) = @_;
            unless ($album && $album->{name}) {
                main::INFOLOG && $log->is_info && $log->info(
                    "explodePlaylist: album $albumId fetch failed"
                );
                $cb->({ items => [] });
                return;
            }

            my $albumName        = $album->{name} || '';
            my $albumCover       = _largestImage($album->{images}) || '/html/images/cover.png';
            my $albumReleaseDate = $album->{release_date} // '';
            my $tracksData       = $album->{tracks} || {};
            my $total            = $tracksData->{total} || 0;

            # H5: pagination offsets and completion checks must count RAW page
            # items. @allItems is filtered (tracks without an id are skipped),
            # so using it as the API offset shifts every subsequent page back
            # by one per skipped track — re-fetching duplicates.
            my @allItems;
            my $fetched = scalar(@{ $tracksData->{items} || [] });
            for my $track (@{ $tracksData->{items} || [] }) {
                next unless $track && $track->{id};
                my $item = _buildExplodedTrackItem($track, $albumName, $albumCover);
                push @allItems, $item;
                _cacheExplodedTrack($item->{url}, $track, $albumName, $albumCover, $albumId, $albumReleaseDate);
            }

            if ($fetched >= $total) {
                main::INFOLOG && $log->is_info && $log->info(
                    "explodePlaylist: album $albumId => " . scalar(@allItems) . " tracks"
                );
                $cb->({ items => \@allItems });
                return;
            }

            my $fetchPage;
            $fetchPage = sub {
                my ($offset) = @_;
                Plugins::SpotOn::API::SpClient->getAlbumTracks($accountId, $albumId, {
                    offset => $offset,
                    limit  => Plugins::SpotOn::API::SpClient->pageLimit('library'),
                }, sub {
                    my ($data, $err) = @_;
                    unless ($data && $data->{items}) {
                        undef $fetchPage;
                        $cb->({ items => \@allItems });
                        return;
                    }
                    $fetched += scalar(@{ $data->{items} });   # H5: raw count
                    for my $track (@{ $data->{items} }) {
                        next unless $track && $track->{id};
                        my $item = _buildExplodedTrackItem($track, $albumName, $albumCover);
                        push @allItems, $item;
                        _cacheExplodedTrack($item->{url}, $track, $albumName, $albumCover, $albumId, $albumReleaseDate);
                    }
                    if ($fetched < $total && @{ $data->{items} }) {
                        $fetchPage->($fetched);
                    } else {
                        undef $fetchPage;
                        main::INFOLOG && $log->is_info && $log->info(
                            "explodePlaylist: album $albumId => " . scalar(@allItems) . " tracks"
                        );
                        $cb->({ items => \@allItems });
                    }
                });
            };
            $fetchPage->($fetched);
        });
        return;
    }

    # Playlist — fetch all tracks via recursive page fetch
    if ($uri =~ m{^spoton://playlist:([A-Za-z0-9]+)\z}) {
        my $playlistId = $1;
        require Plugins::SpotOn::Plugin;
        my $accountId = Plugins::SpotOn::Plugin::_getAccountId($client);
        require Plugins::SpotOn::API::SpClient;

        my @allItems;
        my $fetchPage;
        $fetchPage = sub {
            my ($offset) = @_;
            my $inCall = 1;    # true while getPlaylistItems has not returned: the page was answered synchronously
            Plugins::SpotOn::API::SpClient->getPlaylistItems($accountId, $playlistId, {
                offset => $offset,
                # 96.1-04 (D-08): pages of trackBatchSize, the same size as the playlist and Liked Songs play-all
                limit  => Plugins::SpotOn::API::SpClient->trackBatchSize,
            }, sub {
                my ($data, $err) = @_;
                my $answeredSynchronously = $inCall;
                unless ($data && $data->{items}) {
                    undef $fetchPage;
                    main::INFOLOG && $log->is_info && $log->info(
                        "explodePlaylist: playlist $playlistId => " . scalar(@allItems) . " tracks"
                    );
                    $cb->({ items => \@allItems });
                    return;
                }
                for my $plItem (@{ $data->{items} }) {
                    next unless $plItem;
                    Plugins::SpotOn::Plugin::_normalizeLibraryItem($plItem, 'track');
                    next unless $plItem->{track} && $plItem->{track}{id};
                    my $track = $plItem->{track};
                    my $albumInfo = $track->{album} || {};
                    my $albumName  = $albumInfo->{name};
                    my $albumCover = _largestImage($albumInfo->{images});
                    my $opmlItem = _buildExplodedTrackItem($track, $albumName, $albumCover);
                    push @allItems, $opmlItem;
                    _cacheExplodedTrack($opmlItem->{url}, $track,
                        $albumName, $albumCover, $albumInfo->{id});
                }
                my $total = $data->{total} || 0;
                if (scalar(@allItems) < $total && @{ $data->{items} }) {
                    my $nextOffset = $offset + scalar(@{ $data->{items} });
                    if ($answeredSynchronously) {
                        # cache hit: yield to the event loop before the next page (forum #424)
                        Slim::Utils::Timers::setTimer(undef, Time::HiRes::time(), sub {
                            $fetchPage->($nextOffset) if $fetchPage;
                        });
                    } else {
                        $fetchPage->($nextOffset);
                    }
                } else {
                    undef $fetchPage;
                    main::INFOLOG && $log->is_info && $log->info(
                        "explodePlaylist: playlist $playlistId => " . scalar(@allItems) . " tracks"
                    );
                    $cb->({ items => \@allItems });
                }
            });
            $inCall = 0;
        };
        $fetchPage->(0);
        return;
    }

    # Show — fetch all episodes via recursive page fetch
    if ($uri =~ m{^spoton://show:([A-Za-z0-9]+)\z}) {
        my $showId = $1;
        require Plugins::SpotOn::Plugin;
        my $accountId = Plugins::SpotOn::Plugin::_getAccountId($client);
        require Plugins::SpotOn::API::SpClient;

        my @allItems;
        my $total = 0;
        my $fetchPage;
        $fetchPage = sub {
            my ($offset) = @_;
            Plugins::SpotOn::API::SpClient->getShowEpisodes($accountId, $showId, {
                offset => $offset,
                limit  => Plugins::SpotOn::API::SpClient->pageLimit('library'),
            }, sub {
                my ($data, $err) = @_;
                unless ($data && $data->{items}) {
                    undef $fetchPage;
                    main::INFOLOG && $log->is_info && $log->info(
                        "explodePlaylist: show $showId => " . scalar(@allItems) . " episodes"
                    );
                    $cb->({ items => \@allItems });
                    return;
                }
                $total = $data->{total} || 0;
                my $pageItems = $data->{items};
                for my $ep (@{$pageItems}) {
                    next unless $ep && $ep->{id};
                    my $opmlItem = _buildExplodedEpisodeItem($ep);
                    push @allItems, $opmlItem;
                    _cacheExplodedEpisode($opmlItem->{url}, $ep);
                    # 99-03 (D-10): the lock record, by the same writer the menu lists use
                    Plugins::SpotOn::Plugin::_noteEpisodePlayability($accountId, $ep->{id}, $ep->{playable},
                        ($ep->{show} ? $ep->{show}{kind} : undef) // $cache->get("spoton_pf_showkind_$showId"));
                }
                if (scalar(@allItems) < $total && @{$pageItems} > 0) {
                    $fetchPage->($offset + scalar(@{$pageItems}));
                } else {
                    undef $fetchPage;
                    main::INFOLOG && $log->is_info && $log->info(
                        "explodePlaylist: show $showId => " . scalar(@allItems) . " episodes"
                    );
                    $cb->({ items => \@allItems });
                }
            });
        };
        $fetchPage->(0);
        return;
    }

    # Default: pass through unchanged
    $cb->([$uri]);
}

sub parseDirectHeaders {
    my ($class, $client, $url, @headers) = @_;

    my $song = $client->streamingSong();
    if ($song) {
        my $meta = $class->getMetadataFor($client, $url);
        if ($meta && $meta->{duration}) {
            $song->duration($meta->{duration});
        }

        # Finding 2: Set startOffset from ?start_position=N so LMS progress bar
        # reflects the actual playback position after seeking via Browse HTTP.
        if ($url && $url =~ /start_position=([\d.]+)/) {
            $song->startOffset($1 + 0);
        }
    }

    return Slim::Player::Protocols::HTTP->parseDirectHeaders($client, $url, @headers);
}

sub isRepeatingStream {
    my (undef, $song) = @_;
    return unless $song;
    my $url = $song->track->url || '';
    return $url =~ m{spoton://connect-} ? 1 : 0;
}

# 95.1-04 (WR-02, CR-01): LMS hook "Bug 10567" (Slim/Player/Squeezebox.pm,
# stream_s): once per stream it starts, LMS calls
#   $handler->transitionType($master, $controller->song(), $transitionType)
# and replaces the player's transition (crossfade, fade) with a DEFINED
# return value. The song is the one being STARTED (the SongStreamController
# of nextTrack), not the one that is ending: the first Connect title after a
# Browse title starts without transition, and a Browse title after a Connect
# title gets the player's own transition on librespot (the lead top-up runs in
# Connect mode only, so the budget is not touched by that one change; on
# Soloist it gets 0 as well, see 97.1-14 below).
#
# A Connect title returns 0 (no transition): a crossfade at a Connect title
# change would take lead away and trip the 95.1 lead budget. Two rules, on
# the track url of the song being started:
#  (a) spoton://connect-* is a Connect entry whatever the mode: librespot's
#      repeating entry and the Soloist entry without an item id. The librespot
#      role always answers mode undef, so the mode is not asked here.
#  (b) exactly spoton://(track|episode):<id> is the form Soloist Connect
#      enqueues per title (Connect.pm _playUrlFor, connectEntry 'pertrack'),
#      and the form Browse, Search and Library use. The url cannot tell them
#      apart, so it is a Connect entry only while the backend role reports
#      mode connect when the stream starts (_inConnectMode): the same Control
#      mode that gates the lead top-up (Control.pm:7368 and :7384), so the
#      titles that get 0 are the titles whose lead the budget counts.
# Boundaries: Browse to Connect, the transfer, takeover or wake sets mode
# connect before the first Connect title is dispatched (0). Connect to Connect
# keeps the mode (0). Connect to Browse: a title the daemon does not report
# turns the mode to browse in requestTrack before successCb, and a request
# deferred before Control exists is replayed through requestTrack once Control
# is up and reads the mode decided there (browse); both give undef on
# librespot, the player's transition applies (0 on Soloist, 97.1-14 below).
# One case needs its own note: a start or change Control emits from a
# playback_state frame (the case RR1-WR-01 of the 95.1-04 review names).
# Until 96.4-01 (D-10) it was emitted BEFORE observed.track was written, so the
# requestTrack it caused saw a title the daemon did not report and turned the
# mode to browse. Now observed.track is written first: requestTrack sees the
# uri the daemon reports and the mode stays connect.
#
# A rule (a) entry that getNextTrack translated to Browse carries streamUrl
# spoton://track:<id> (the exact form new() accepts); it plays as Browse and,
# on librespot, keeps the player's transition, so it returns undef (0 on
# Soloist, 97.1-14 below). Only the track form is
# produced today (ProtocolHandler.pm _openDeadConnectUrl, IN-03); the regex
# follows new() so the two stay identical. Every other title, and anything
# that is not a song, returns undef. LMS logs the override itself, so nothing
# is logged here. User decision 2026-12-04: only in Connect mode, before the
# beta; widened for Soloist by the user on 2026-12-16 (below).
#
# 97.1-14 (user 2026-12-16, todo soloist-browse-lms-transition-off): on the
# Soloist backend every spoton://track|episode:<id> title returns 0, in Browse
# as in Connect, and so does a Connect entry translated to such a title.
# Soloist applies the account's Crossfade in its own stream; with the app
# setting off it changes titles itself, and between titles from different
# albums that change measured about 500 ms of silence (rig lt0, 97.1-14 WR-11;
# Soloist's own `none` transition, not SpotOn). Returning 0 switches off every
# LMS transition the hook decides for these titles, so LMS never lays its own
# crossfade over Soloist's change. LMS asks the hook only for a start without an
# explicit fade: a start that carries its own fade-in or crossfade (an alarm
# with fade-in, `play <fadein>`) skips it and keeps that fade. librespot Browse
# keeps the player's transition: there LMS's crossfade is the only one.
sub transitionType {
    my ($class, $client, $song, $type) = @_;
    return unless blessed($song) && $song->can('track');
    my $track = $song->track;
    return unless defined $track;
    my $url = $track->url;
    return unless defined $url;
    if ($url =~ m{^spoton://connect-}) {
        if ($song->can('streamUrl')) {
            my $stream = $song->streamUrl;
            if (defined $stream && $stream =~ m{^spoton://(?:track|episode):[A-Za-z0-9]+\z}) {
                return 0 if _soloistBackend($client);
                return;
            }
        }
        return 0;
    }
    return unless $url =~ m{^spoton://(?:track|episode):[A-Za-z0-9]+\z};
    return 0 if _soloistBackend($client) || _inConnectMode($client);
    return;
}

# 1 while this server runs the Soloist backend (DaemonManager->backendName,
# the validated server-wide choice), else 0. Never dies, logs nothing.
sub _soloistBackend {
    my ($client) = @_;
    my $is = eval {
        require Plugins::SpotOn::Unified::DaemonManager;
        my $name = Plugins::SpotOn::Unified::DaemonManager->backendName;
        defined $name && $name eq 'soloist' ? 1 : 0;
    };
    return $is ? 1 : 0;
}

# 1 while the client's backend role reports mode connect, else 0. One state()
# read; never dies, logs nothing, reads no pref.
sub _inConnectMode {
    my ($client) = @_;
    my $in = eval {
        require Plugins::SpotOn::Unified::DaemonManager;
        my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
        my $mode;
        if ($be && $be->can('state')) {
            my $st = $be->state;
            $mode = $st->{mode} if ref($st) eq 'HASH';
        }
        defined $mode && $mode eq 'connect' ? 1 : 0;
    };
    return $in ? 1 : 0;
}

sub canSeek {
    my ($class, $client) = @_;
    # Both backends (librespot + soloist) support seek. librespot uses
    # ?start_position=N in canDirectStreamSong; soloist uses LMS-native
    # seek-restart with &start=N in the bounded URL (D-03 Phase 78).
    return Slim::Utils::Versions->compareVersions($::VERSION, '7.9.1') >= 0;
}

sub canTranscodeSeek {
    my ($class, $client) = @_;
    # Unified daemon: seek is handled via URL query parameters in
    # canDirectStreamSong (?start_position=N for librespot, &start=N
    # substitution for soloist bounded URLs), not via $START$ in the
    # transcoding command. Returning 0 keeps canDoSeek at 1 so streamMode
    # 'I' stays in the profile search and soc-pcm-*-* matches.
    return 0;
}

sub getSeekData {
    my ($class, $client, $song, $newtime) = @_;

    # 83.1-04 (D-B1): a Soloist connect session takes the SAME seekable/
    # noteSeekIntent/{timeOffset} path as browse. The restart chain
    # (_JumpToTime's _Stop+_Stream -> getNextTrack's same-uri handoff ->
    # onStream(seek=1) -> Control::requestTrack -> _reconcilePlan's connect
    # seek row -> arm + `send seek`, never a `play` with a uri) is the ONE seek
    # path for Soloist connect (Prinzip 3.1(4)).
    #
    # 79-28 D-23: a librespot connect seek travels over POST /control/seek
    # (Connect.pm _onSeek -> _forwardLibrespotSeek -> Backend::Librespot) and
    # the daemon's flush carries the jump, so LMS must NOT restart /stream:
    # undef here (GH #129 behaviour, restored behind the backend capability
    # connectSeekViaControl; Soloist reports 0 and keeps the restart chain).
    #
    # Known accepted paths that still restart the stream (59-REVIEW R-2/R-3):
    # - Pause -> seek -> play: _JumpPaused stores resumeTime (canSeek=1), the
    #   play calls _JumpToTime with restartIfNoSeek=1 which bypasses this
    #   undef. Under librespot that restart emits no unpause notification, so
    #   the daemon was never told to play and LMS sat at 0:00 (GH #247).
    #   Connect.pm _onLmsPlay now forwards that play (mark connectPausedSeek,
    #   stamped in _onSeek). The stream restart itself stays, and the CON-13
    #   startOffset adjustment still applies on the /stream reconnect.
    #   Seek-to-0 while paused IS suppressed via canDoAction('rew'), except
    #   right after a paused seek (session paused, mark connectPausedSeek
    #   set): that restart is allowed so the first Play plays (96.4 D-03).
    # - Seek beyond track duration (CLI only): LMS _Skip fires before
    #   getSeekData. No handler hook exists; accepted as known limitation.

    # Phase 82 (D-04, Befund 1/3): the second absicht-erfassende marker --
    # onStream is the only consumer. seekable=0 (Befund 2: no known
    # duration, or a confirmed 404) makes LMS itself skip the restart
    # (undef here means _JumpToTime returns without a _Stop/_Stream).
    # 84-08: asked through the backend role -- query('seekable') undef is
    # "no opinion" (no player engine), then no marker either.
    require Plugins::SpotOn::Unified::DaemonManager;
    if (my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($client)) {
        # LMS can ask before Connect.pm is loaded, see canDoAction.
        require Plugins::SpotOn::Connect;
        return undef if $be->capabilities->{connectSeekViaControl}
            && Plugins::SpotOn::Connect->isSpotifyConnect($client);
        my $url = $song->track->url;
        my $seekable = $be->query('seekable', url => $url);
        return undef if defined $seekable && !$seekable;
        $be->notify('noteSeekIntent', url => $url, target_ms => int($newtime * 1000)) if defined $seekable;
    }

    return { timeOffset => $newtime };
}

# canDoAction($class, $client, $url, $action)
# Connect mode (R-1, GH #129, kept per 83.1-04 plan-04 decision): block
# LMS-side track restart on seek-to-0. In connect, restart-at-0 can arrive
# from three distinct LMS sources -- an exact `time 0`, a `playlist jump -1`
# on the one-entry playlist, and a `jump +0` -- and LMS must not restart the
# stream for ANY of them: (a) `jump -1`/`+0` must become `skip_prev`
# (D-B2, Connect.pm::_onPlaylistJump -> Control::requestSkip), not an
# LMS-side track restart; (b) a REFUSED `skip_prev` (D-B4: the daemon's own
# `available_actions` lacks it) must leave NOTHING changed -- an LMS-side
# restart already fired would violate that; (c) restart-at-0 in connect is
# the daemon's own `skip_prev` semantics anyway (Spotify: a `time 0` inside
# the first ~3s of a track goes to the PREVIOUS track), never LMS's local
# concept of "rewind this stream". `_onSeek` (Connect.pm) routes an exact
# `time 0` to `requestSkip('prev', 'time0')`; the ['time'] event still
# fires and reaches that handler regardless of this guard -- returning 0 for
# 'rew' only suppresses the LMS-SIDE _Stop+_Stream restart in both
# _JumpToTime (playing) and _JumpPaused (paused). Track restart via
# prev-button: _onPlaylistJump forwards playlist jump -1 to
# Control::requestSkip('prev', ...), the same D-B2 route; `jump +0` see the
# 1B paragraph below.
# All other actions ('stop', 'pause', 'fwd') must stay allowed (return 1).
#
# Debug session connect-skip-prev-ton-bleibt (2026-09-24), user decision
# 1B -- DEVIATION from D-B2 for `jump +0`: the block above stays for every
# restart-at-0 LMS asks about on its own (`time 0`, `jump -1`, and LMS' own
# first call for `jump +0`, which arrives here BEFORE the `playlist jump`
# notification tells _onPlaylistJump which one it was). Exactly one
# restart passes: the one Control::requestRestart asks for itself once
# _onPlaylistJump knows it was `+0` -- its one-shot allowance for this url
# (consumeRestartAllowance) lets it fall through to the rewind marker
# below (seekable check + noteSeekIntent(url, 0)), so LMS restarts the
# stream and onStream arms `seek 0` (the D-B1 restart chain).
sub canDoAction {
    my ($class, $client, $url, $action) = @_;

    # Connect.pm is first loaded by Plugin::_startUnifiedDaemons, 4 s after
    # initPlugin. LMS asks 'rew' before that when a player joins a playing
    # sync group right after a restart (Squeezebox::reconnect ->
    # StreamingController::playerActive -> _JumpToTime); without the require
    # the call dies inside that player's HELO (GH #217).
    require Plugins::SpotOn::Connect;
    if ($action eq 'rew' && Plugins::SpotOn::Connect->isSpotifyConnect($client)) {
        # 84-08: the one-shot restart allowance is the player engine's
        # (query('consumeRestartAllowance'), read-and-clear); no engine ->
        # undef -> blocked, as before.
        require Plugins::SpotOn::Unified::DaemonManager;
        my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
        my $pausedSeekToZero = 0;
        # 96.4 D-03 BEGIN
        # GH #247 family: a relative seek to 0:00 while the session is paused. _JumpPaused stores resumeTime 0
        # without asking us; the Play then runs _JumpToTime(0), which asks 'rew' and, vetoed, leaves LMS PAUSED
        # (Connect.pm _onLmsPlay: not forwarded, lms_paused) - the first Play did nothing. Session paused AND the
        # paused-seek mark set (stamped by _onSeek) allows that one restart: it ends in BUFFERING, the state the
        # _onLmsPlay forward handles. The one-shot allowance of `jump +0` is not consumed here. Without the mark,
        # or with the session not paused, the veto below stays (Previous while paused stays paused, GH219-C5).
        my $master = $client->can('master') ? $client->master : $client;
        if (($master->pluginData('connectSessionPaused') // 0) == 1
            && ($master->pluginData('connectPausedSeek') // 0) == 1) {
            $pausedSeekToZero = 1;
            main::DEBUGLOG && $log->is_debug && $log->debug(
                "Connect mode: LMS-side restart for 'rew' allowed - paused seek landed on 0:00, the play is forwarded by _onLmsPlay (GH #247, D-03)"
            );
        }
        # 96.4 D-03 END
        unless ($pausedSeekToZero || ($be && $be->query('consumeRestartAllowance', url => $url))) {
            main::DEBUGLOG && $log->is_debug && $log->debug(
                "Connect mode: blocking LMS-side restart for 'rew' (seek-to-0 handled by requestSkip, D-B2)"
            );
            return 0;
        }
        main::DEBUGLOG && $log->is_debug && $log->debug(
            "Connect mode: LMS-side restart for 'rew' allowed -- jump +0 from the start via the seek path (1B)"
        ) unless $pausedSeekToZero;
    }

    # Phase 82 (D-04, Befund 1/3): 'rew' sets only a marker; the consumer is
    # onStream. No command is EVER sent from here -- the UPnP MediaRenderer
    # probe (AVTransport.pm:945) and _JumpPaused (player paused, ziel 0)
    # call this WITHOUT a restart following, so a marker set here must be
    # allowed to expire/leak-clear rather than assume a stream restart is
    # coming (SEEK_INTENT_TTL, Control::consumeSeekIntent).
    if ($action eq 'rew') {
        require Plugins::SpotOn::Unified::DaemonManager;
        if (my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($client)) {
            my $seekable = $be->query('seekable', url => $url);
            return 0 if defined $seekable && !$seekable;
            $be->notify('noteSeekIntent', url => $url, target_ms => 0) if defined $seekable;
        }
    }

    return 1;
}

# getMetadataFor($class, $client, $url)
# Returns cached track metadata for NowPlaying display (artwork, title, artist, album,
# duration, bitrate, type).
# - For Connect streams: uses song pluginData('info') set by Connect.pm _fetchTrackMetadata
# - For Browse streams: uses cache populated by Plugin.pm _trackItem/_albumTrackItem
# Cache key: 'spoton_meta_' + md5_hex(url). TTL: 3600s.
# Per STR-03: LMS calls this to populate the NowPlaying display.
sub getMetadataFor {
    my ($class, $client, $url, undef, $song) = @_;

    if (ref $url) {
        main::DEBUGLOG && $log->is_debug && $log->debug("getMetadataFor: url is " . ref($url) . ", stringifying");
        $url = "$url";
    }

    # Spotty pattern: fall back to currentSongForUrl when $song is not passed.
    # Must happen BEFORE any early returns so $song->duration can be set below.
    if ($client && !$song && $client->can('currentSongForUrl')) {
        $song = $client->currentSongForUrl($url);
    }

    # For Connect streams: try pluginData info first (set by Connect.pm _fetchTrackMetadata)
    # M8: only when the playing song IS the requested URL — a lookup for a
    # DIFFERENT connect- URL (history entry, stale queue item) must not get the
    # live session's metadata (bleed). Non-matching URLs fall through to the
    # cache-based history lookup below.
    if ($url && $url =~ m{spoton://connect-} && $client) {
        $client = $client->master if $client->can('master');
        my $connectSong = $client->playingSong();
        if ($connectSong
            && $connectSong->track
            && $connectSong->track->url
            && $connectSong->track->url eq $url
            && (my $info = $connectSong->pluginData('info'))) {
            return $info;
        }
    }

    # D-06, D-07 (rule since 79-60): Connect history URL translation - cache hit with spotifyUri
    # History items don't have an active playingSong, so we reach here for connect- URLs
    # that were cached by _fetchTrackMetadata in Connect.pm.
    if ($url && $url =~ m{spoton://connect-}) {
        my $connect_meta = $cache->get('spoton_meta_' . md5_hex($url));
        undef $connect_meta unless _metaCurrent($connect_meta);   # 79-43: unmarked = miss (refetch heals it)
        if ($connect_meta && $connect_meta->{spotifyUri}
            && $connect_meta->{spotifyUri} =~ m/^spotify:track:([A-Za-z0-9]+)\z/) {
            my $trackId    = $1;
            my $browseUrl  = "spoton://track:$trackId";
            # D-07 (rule since 79-60): a history entry that is NOT playing keeps the Browse
            # label - playing it again IS Browse. The playing song's label follows its real
            # source (Plugin::_displayMeta / _playingMode), not this branch. 79-67: type is
            # the short codec here; the two-part label with the mode is the track info item
            # (Plugin::_formatLineFor), which labels a url that is not playing Browse.
            require Plugins::SpotOn::Plugin;
            if ($client) {
                return { %$connect_meta,
                    type    => Plugins::SpotOn::Plugin->_typeShortForClient($client),
                    bitrate => Plugins::SpotOn::Plugin->_bitrateLabelForClient($client),
                    play    => $browseUrl,
                };
            }
            return { %$connect_meta, play => $browseUrl };
        }
        # No cached spotifyUri — fall through to async re-fetch path below
    }

    # Normalize: cache is keyed on spoton://track:ID but LMS may pass spoton:track:ID
    my $canonical = $url;
    if ($canonical && $canonical =~ m{^spoton:(?!//)}) {
        $canonical =~ s{^spoton:}{spoton://};
    }

    # COMPAT-03: canonicalize daemon HTTP URLs (direct-stream or proxy path) to
    # the same spoton://{type}:{id} cache key used by Browse. D-07: only
    # /track/{ID} and /episode/{ID} — /stream (Connect) has no track ID and is
    # served via pluginData('info'), not this cache. Must tolerate a trailing
    # ?start_position=N (seek offset, appended by canDirectStreamSong and the
    # new() sync-group proxy path) — without the optional group, canonicalization
    # silently fails on every seeked playback.
    if ($canonical && $canonical =~ m{^https?://[^/]+/(track|episode)/([A-Za-z0-9]+)(?:\?.*)?$}) {
        $canonical = "spoton://$1:$2";
    }

    # 79-43 (D-33 FULL-3 CR-01): a record without the current format marker can hold the byte form of the names
    # (beta.1, 7-day TTL); it takes the miss path below (placeholder plus async refetch, which writes it anew).
    my $meta = $cache->get('spoton_meta_' . md5_hex($canonical));
    undef $meta unless _metaCurrent($meta);

    # Fallback: try original URL if normalization didn't help
    if (!$meta && $canonical ne $url) {
        $meta = $cache->get('spoton_meta_' . md5_hex($url));
        undef $meta unless _metaCurrent($meta);
    }

    # D-03, D-04, D-05: cache miss — return placeholder immediately, fire async re-fetch
    unless ($meta) {
        _asyncRefetch($class, $client, $url, $canonical);
        return _placeholderMeta($url);
    }

    # 99.1-03 (D-30): an episode handed to LMS keeps Spotify's duration and title over the values of the
    # publisher file, also when the Spotify metadata arrives after the scan.
    my $external = $song && $song->can('pluginData') && $song->pluginData('externalStream');

    # Spotty pattern: propagate duration to $song object so LMS seek bar works.
    # Guard: only set when not already set to >0 (prevents overwrite on repeated calls).
    if ($song && $meta && $meta->{duration}
        && ($external || !($song->duration && $song->duration > 0))) {
        $song->duration($meta->{duration});
    }

    # Propagate metadata to RemoteTrack object for LMS songinfo and favorites:
    # - secs: infoDuration reads $track->secs, not $song->duration
    # - title: favorites uses $track->name (→ $track->title), falls back to URL
    if ($meta && eval { require Slim::Schema::RemoteTrack; 1 }) {
        my $track = Slim::Schema::RemoteTrack->fetch($canonical)
                 || Slim::Schema::RemoteTrack->fetch($url);
        if ($track) {
            if ($meta->{duration} && $track->can('secs')
                && ($external || !($track->secs && $track->secs > 0))) {
                $track->secs($meta->{duration});
            }
            if ($meta->{title} && $track->can('title') && ($external || !$track->title)) {
                my $display = $meta->{artist}
                    ? "$meta->{title} - $meta->{artist}"
                    : $meta->{title};
                $track->title($display);
            }
            if ($meta->{year} && $track->can('year') && !$track->year) {
                $track->year($meta->{year});
            }
            # LMS can still write the publisher file's embedded art after the hand-off (99.1-04 A3-WR-1), and
            # its image lands in LMS's own cache, which coverArt reads whatever the field says (RR1-IN-1)
            if ($external) {
                $track->cover(0) if $track->can('cover');
                Slim::Utils::Cache->new->remove('cover_' . $track->url);
            }
        }
    }

    if ($client) {
        require Plugins::SpotOn::Plugin;
        # 79-60 (forum #333): the playing/streaming song gets its real mode, the measured
        # Spotify side, no FLAC bitrate guess and the source bit depth (display only:
        # the track's samplesize stays the transport width the transcoder needs).
        return { %$meta, Plugins::SpotOn::Plugin->_displayMeta($client, $song) };
    }

    return $meta;
}

sub getIcon {
    my ($class, $url) = @_;

    if ($url) {
        my $canonical = $url;
        if ($canonical =~ m{^spoton:(?!//)}) {
            $canonical =~ s{^spoton:}{spoton://};
        }
        # COMPAT-03: same HTTP-to-spoton canonicalization as getMetadataFor(), so
        # icon lookups for daemon HTTP URLs hit the same cache entry.
        if ($canonical =~ m{^https?://[^/]+/(track|episode)/([A-Za-z0-9]+)(?:\?.*)?$}) {
            $canonical = "spoton://$1:$2";
        }
        my $meta = $cache->get('spoton_meta_' . md5_hex($canonical));
        return $meta->{cover} if $meta && $meta->{cover} && $meta->{cover} ne '/html/images/cover.png';
    }

    # 100-01 (D-01): the logo as decided at LMS start (Christmas variant 20 to 26 December, else the normal one)
    return Plugins::SpotOn::Logo::iconPath();
}

sub _buildExplodedTrackItem {
    my ($track, $albumName, $albumCover) = @_;
    my $title   = $track->{name} || '';
    my $artist  = join(', ', map { $_->{name} } @{ $track->{artists} || [] });
    my $url     = 'spoton://track:' . $track->{id};
    return {
        name     => "$title - $artist",
        title    => $title,
        artist   => $artist,
        album    => $albumName || '',
        line1    => $title,
        line2    => $artist . ($albumName ? " \x{2022} $albumName" : ''),
        url      => $url,
        play     => $url,
        image    => $albumCover || '/html/images/cover.png',
        duration => ($track->{duration_ms} || 0) / 1000,
        type     => 'audio',
    };
}

sub _buildExplodedEpisodeItem {
    my ($ep) = @_;
    my $show  = $ep->{show} || {};
    my $title = $ep->{name} || '';
    my $cover = _largestImage($ep->{images})
             || _largestImage($show->{images})
             || '/html/images/cover.png';
    my $url   = 'spoton://episode:' . $ep->{id};
    return {
        name     => $title,
        title    => $title,
        artist   => $show->{name} || '',
        album    => $show->{name} || '',
        line1    => $title,
        line2    => $show->{name} || '',
        url      => $url,
        play     => $url,
        image    => $cover,
        duration => ($ep->{duration_ms} || 0) / 1000,
        type     => 'audio',
    };
}

sub _cacheExplodedTrack {
    my ($trackUrl, $track, $albumName, $albumCover, $albumId, $albumReleaseDate) = @_;
    require Plugins::SpotOn::Plugin;
    my %ids = Plugins::SpotOn::Plugin::_extractTrackIds($track);
    $ids{albumId} = $albumId if defined $albumId;    # explicit album context overrides
    my $year = Plugins::SpotOn::Plugin::_releaseYear(
        $albumReleaseDate // ($track->{album} || {})->{release_date}
    );
    require Plugins::SpotOn::API::SpClient;   # 79-43 (D-33 FULL-3 CR-01): the format marker of spoton_meta records
    $cache->set('spoton_meta_' . md5_hex($trackUrl), {
        _spoton_fmt => Plugins::SpotOn::API::SpClient::TRACK_META_FORMAT(),
        title     => $track->{name} || '',
        artist    => join(', ', map { $_->{name} } @{ $track->{artists} || [] }),
        album     => $albumName || '',
        duration  => ($track->{duration_ms} || 0) / 1000,
        cover     => $albumCover || '/html/images/cover.png',
        icon      => $albumCover || '/html/images/cover.png',
        year      => $year,
        %ids,
    }, 3600);
}

sub _cacheExplodedEpisode {
    my ($epUrl, $ep) = @_;
    my $show  = $ep->{show} || {};
    my $cover = _largestImage($ep->{images})
             || _largestImage($show->{images})
             || '/html/images/cover.png';
    require Plugins::SpotOn::API::SpClient;   # 79-43 (D-33 FULL-3 CR-01): the format marker of spoton_meta records
    $cache->set('spoton_meta_' . md5_hex($epUrl), {
        _spoton_fmt => Plugins::SpotOn::API::SpClient::TRACK_META_FORMAT(),
        title    => $ep->{name} || '',
        artist   => $show->{name} || '',
        album    => $show->{name} || '',
        duration => ($ep->{duration_ms} || 0) / 1000,
        cover    => $cover,
        icon     => $cover,
        showId   => $show->{id},
        showName => $show->{name},
        showKind => $show->{kind},
    }, 3600);
}

# _placeholderMeta($url)
# Returns minimal metadata for immediate display while async re-fetch is in progress.
# D-03: cache miss returns placeholder, not empty hashref.
sub _placeholderMeta {
    my ($url) = @_;
    my $title = ($url && $url =~ m{spoton://(?:track|episode):}) ? 'Loading...' : '';
    return {
        cover => '/html/images/cover.png',
        icon  => '/html/images/cover.png',
        title => $title,
    };
}

# _asyncRefetch($class, $client, $url, $canonical)
# Fires an async API::SpClient->getTrack call for a cache-miss URL.
# D-04: extracts track ID from Browse URL or from cached spotifyUri for Connect URLs.
# D-05: debounce via %_pendingRefetch — one in-flight re-fetch per URL.
# Pitfall 4: delete from debounce hash is the FIRST action in the callback.
# Pitfall 3: Connect re-fetch stores result under Browse URL cache key.
sub _asyncRefetch {
    my ($class, $client, $url, $canonical) = @_;

    # D-05: debounce — skip if already fetching this URL
    return unless $url;

    # 79-68 (GH #167, D-35a): an episode or chapter the Soloist daemon is playing is displayed from the daemon's own
    # item, without a request. Ahead of the debounce and the negative cache on purpose: the first playback_state
    # frames carry an EMPTY item (spike 015) and a refetch started then may already have failed; the item that
    # arrives with track_changed must still win. Everything the item cannot serve falls through to getEpisode below.
    if ($canonical && $canonical =~ m{^spoton://episode:([A-Za-z0-9]+)\z}
        && _episodeFromRoleItem($client, $url, $canonical, $1))
    {
        return;
    }

    return if $_pendingRefetch{$url};

    # Phase 82 (Befund 2 / Pitfall 10): the metadata fetch for this exact url
    # failed within the last 60s (definitive) or 15s (transient) -- without
    # this short-circuit, every status poll (Material Skin: every 1-5s)
    # re-fires API requests against the app-wide 30s rate window (CLAUDE.md
    # § Rate Limits) for a title that will not resolve right now
    # (server.log:989-1009, measured -- not a timing corner).
    return if $cache->get('spoton_meta_neg_' . md5_hex($url));

    # Extract track/episode ID from Browse URL or from cached connect entry's spotifyUri
    my ($trackId, $episodeId);
    if ($canonical && $canonical =~ m{spoton://track:([A-Za-z0-9]+)}) {
        $trackId = $1;
    } elsif ($canonical && $canonical =~ m{spoton://episode:([A-Za-z0-9]+)}) {
        $episodeId = $1;
    } elsif ($url && $url =~ m{spoton://connect-}) {
        my $connect_meta = $cache->get('spoton_meta_' . md5_hex($url));
        if ($connect_meta && $connect_meta->{spotifyUri}
            && $connect_meta->{spotifyUri} =~ m/^spotify:track:([A-Za-z0-9]+)\z/) {
            $trackId = $1;
        }
        # 79-68: a librespot Connect episode (its metadata fetch stored spotify:episode:<id>)
        elsif ($connect_meta && $connect_meta->{spotifyUri}
            && $connect_meta->{spotifyUri} =~ m/^spotify:episode:([A-Za-z0-9]+)\z/) {
            $episodeId = $1;
        }
    }
    return unless $trackId || $episodeId;

    # Resolve accountId — T-11-03: only alphanumeric IDs reach here
    my $accountId;
    if ($client) {
        $accountId = $prefs->client($client)->get('activeAccount')
                  || $prefs->get('activeAccount')
                  || '';
    } else {
        $accountId = $prefs->get('activeAccount') || '';
    }

    # D-05: mark in-flight
    $_pendingRefetch{$url} = 1;

    require Plugins::SpotOn::API::SpClient;

    my $fetchCb = sub {
        my ($info, $err) = @_;

        # Pitfall 4: ALWAYS clear debounce first — even on error
        delete $_pendingRefetch{$url};

        unless ($info && $info->{name}) {
            # Quick 260910-upw + Fable-5 review of df80cdb (CR-01/WR-01),
            # 85-07 D-11: classify what the failure means for seek.
            #   - a real HTTP 404 from spclient (the only metadata source):
            #     this id has no metadata, the length will never arrive.
            #     Only this case fail-closes seek: noteMetadataMissing marks
            #     the uri non-seekable (canDoAction/getSeekData refuse the
            #     LMS-side restart) and surfaces exactly one errors[] entry.
            #   - anything else -- a transport error (code 0, "Connect timed
            #     out"), 5xx, no_token, 400, invalid_id -- says nothing about
            #     whether the title has metadata: no notify, and a later
            #     success can still resolve it (a WLAN hiccup must not cost a
            #     title its seek for the session, P5).
            #
            # CR-01: EVERY failure still keeps a per-url bound on the refetch
            # cadence via the negative cache. Without this, a fast-failing
            # 5xx/no_token/connect-timeout refetches on every status poll
            # (Material Skin: every 1-5s), throttled only by a reactive 429
            # -- exactly the "429 bursts" this project's core value forbids.
            # Transient failures get a short TTL (META_REFETCH_TRANSIENT_TTL)
            # so a later success still lands promptly; 404, 400 and
            # invalid_id (structurally permanent) keep the 60s bound.
            my ($code, $reason) = (0, '');
            if ($err && ref($err) eq 'HASH') {
                $code   = $err->{code}  || 0;
                $reason = $err->{error} // '';
            }

            my $definitive = ($code == 404);
            my $permanent  = ($definitive || $code == 400 || $reason eq 'invalid_id');

            $cache->set('spoton_meta_neg_' . md5_hex($url), 1,
                $permanent ? 60 : META_REFETCH_TRANSIENT_TTL);

            if ($definitive && $client) {
                # Best-effort -- see _applyRuntimeMetadata's identical guard.
                eval {
                    require Plugins::SpotOn::Unified::DaemonManager;
                    my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
                    $be->notify('noteMetadataMissing', url => $canonical || $url) if $be;
                    1;
                };
            }
            return;
        }

        my $title    = $info->{name};
        my $duration = ($info->{duration_ms} || 0) / 1000;
        my ($artist, $album, $cover, $year);

        if ($episodeId) {
            $artist = ($info->{show} || {})->{name} || '';
            $album  = ($info->{show} || {})->{name} || '';
            $cover  = _largestImage($info->{images})
                   || _largestImage(($info->{show} || {})->{images})
                   || '/html/images/cover.png';
            $year   = '';
        } else {
            $artist = join(', ', map { $_->{name} } @{ $info->{artists} || [] });
            $album  = ($info->{album} || {})->{name} || '';
            $cover  = _largestImage(($info->{album} || {})->{images})
                   || '/html/images/cover.png';
            require Plugins::SpotOn::Plugin;
            $year   = Plugins::SpotOn::Plugin::_releaseYear(($info->{album} || {})->{release_date});
        }

        my %new_meta = (
            _spoton_fmt => Plugins::SpotOn::API::SpClient::TRACK_META_FORMAT(),   # 79-43 (D-33 FULL-3 CR-01)
            title    => $title,
            artist   => $artist,
            album    => $album,
            duration => $duration,
            cover    => $cover,
            icon     => $cover,
            year     => $year,
        );

        if ($episodeId) {
            my $show = $info->{show} || {};
            $new_meta{showId}   = $show->{id};
            $new_meta{showName} = $show->{name};
            $new_meta{showKind} = $show->{kind};
        } else {
            require Plugins::SpotOn::Plugin;
            my %ids = Plugins::SpotOn::Plugin::_extractTrackIds($info);
            @new_meta{keys %ids} = values %ids;
        }

        # Pitfall 3: for Connect URLs, store under Browse URL key so future lookups find it
        # (79-68: an episode under its spoton://episode:<id> key)
        my $cacheUrl = ($url && $url =~ m{spoton://connect-})
            ? ($episodeId ? "spoton://episode:$episodeId" : "spoton://track:$trackId")
            : $canonical;

        _storeRefetchedMeta($client, $url, $cacheUrl, \%new_meta);
    };

    if ($episodeId) {
        Plugins::SpotOn::API::SpClient->getEpisode($accountId, $episodeId, $fetchCb);
    } else {
        Plugins::SpotOn::API::SpClient->getTrack($accountId, $trackId, $fetchCb);
    }
}

# _storeRefetchedMeta($client, $url, $cacheUrl, \%new_meta) -- the shared tail of a successful metadata refetch (the
# SpClient callback of _asyncRefetch and the 79-68 item bridge): cache the record, heal a Connect history record, hand
# the names to the runtime song and tell LMS to refresh Now Playing.
sub _storeRefetchedMeta {
    my ($client, $url, $cacheUrl, $newMeta) = @_;
    require Plugins::SpotOn::API::SpClient;   # 79-43 (D-33 FULL-3 CR-01): every spoton_meta writer stamps the format marker
    my %new_meta = (%$newMeta, _spoton_fmt => Plugins::SpotOn::API::SpClient::TRACK_META_FORMAT());

    $cache->set('spoton_meta_' . md5_hex($cacheUrl), \%new_meta, 604800);

    # 79-43 (D-33 FULL-3 CR-01): a Connect history record that was read without the current marker is healed
    # in place - its names are replaced by the fresh ones, everything else (spotifyUri, type, bitrate) stays.
    if ($url && $url =~ m{spoton://connect-}) {
        my $histKey = 'spoton_meta_' . md5_hex($url);
        my $hist    = $cache->get($histKey);
        if (ref($hist) eq 'HASH' && !_metaCurrent($hist)) {
            $cache->set($histKey, {
                %$hist,
                map { $_ => $new_meta{$_} } qw(_spoton_fmt title artist album duration cover icon year),
            }, 604800);
        }
    }

    $new_meta{url} ||= $cacheUrl;
    my $refetchSong;
    if ($client && $client->can('currentSongForUrl')) {
        $refetchSong = $client->currentSongForUrl($url)
                    || $client->currentSongForUrl($cacheUrl);
    }
    _applyRuntimeMetadata($client, $refetchSong, $cacheUrl, \%new_meta);

    # Notify LMS to refresh NowPlaying display
    if ($client) {
        require Slim::Control::Request;
        # 96 RV-RR1-WR-02: through DaemonManager, which also carries a lazy resume record along - a refetch is no change of the queue.
        # (DaemonManager is always loaded in the plugin; a test world without it keeps the plain stamp write.)
        if (Plugins::SpotOn::Unified::DaemonManager->can('bumpPlaylistUpdateTime')) {
            Plugins::SpotOn::Unified::DaemonManager->bumpPlaylistUpdateTime($client);
        }
        elsif ($client->can('currentPlaylistUpdateTime')) {
            $client->currentPlaylistUpdateTime(Time::HiRes::time());
        }
        Slim::Control::Request::notifyFromArray($client, ['newmetadata']);
    }
}

# _episodeFromRoleItem($client, $url, $canonical, $episodeId) -- 79-68 (GH #167, D-35a): the daemon's own item as the
# display source of a spoton://episode:<id> entry. Asks the player's backend role for its current item (Soloist: the
# last track_changed item, normalized by Control; the librespot role has none). Accepts it only when its uri IS
# spotify:episode:<id> and it carries a name, a show line and an https image; the record is then built without a
# request. The show line is the joined artists when the item has creators, else the parent name (album.name); the
# album stays the parent name. Returns 1 when it served the display, else 0 (the caller falls back to getEpisode).
sub _episodeFromRoleItem {
    my ($client, $url, $canonical, $episodeId) = @_;
    return 0 unless $client && $episodeId;

    my $item = eval {
        require Plugins::SpotOn::Unified::DaemonManager;
        my $be = Plugins::SpotOn::Unified::DaemonManager->backendFor($client);
        $be ? $be->query('currentItem') : undef;
    };
    return 0 unless ref($item) eq 'HASH' && defined $item->{uri} && $item->{uri} eq "spotify:episode:$episodeId";

    my $name = $item->{name};
    return 0 unless defined $name && !ref $name && length $name;
    my $album  = ref($item->{album}) eq 'HASH' ? $item->{album} : {};
    my $parent = (defined $album->{name} && !ref $album->{name}) ? $album->{name} : '';
    my $artistLine = join(', ', grep { defined && length } map { ref($_) eq 'HASH' ? $_->{name} : undef } @{ ref($item->{artists}) eq 'ARRAY' ? $item->{artists} : [] });
    $artistLine = $parent unless length $artistLine;
    return 0 unless length $artistLine;
    my $cover = _largestImage(ref($album->{images}) eq 'ARRAY' ? $album->{images} : []);
    return 0 unless $cover && $cover =~ m{^https://};

    require Plugins::SpotOn::API::SpClient;
    $cache->remove('spoton_meta_neg_' . md5_hex($url));
    my $dur = ($item->{duration_ms} && !ref $item->{duration_ms}) ? $item->{duration_ms} : 0;
    # 99-03: the item knows no show id; a stored one survives this new record. A current record is a hit and
    # never comes here (getMetadataFor), so only one of an older TRACK_META_FORMAT can bring a showId along.
    my $metaKey = 'spoton_meta_' . md5_hex($canonical);
    my $old     = $cache->get($metaKey);
    my %known   = (ref($old) eq 'HASH' && $old->{showId}) ? (showId => $old->{showId}, showKind => $old->{showKind}) : ();
    _storeRefetchedMeta($client, $url, $canonical, {
        _spoton_fmt => Plugins::SpotOn::API::SpClient::TRACK_META_FORMAT(),
        title    => $name,
        artist   => $artistLine,
        album    => $parent,
        duration => $dur / 1000,
        cover    => $cover,
        icon     => $cover,
        year     => '',
        showName => $parent,
        %known,
    });

    # 99-03 (D-08): showId and showKind for 'Zum Buch', by one getEpisode (Pathfinder queue) per episode id and
    # EPISODE_BACKFILL_DEBOUNCE_S. The display above does not wait for it.
    if (!%known && time() - ($_episodeBackfillAt{$episodeId} // 0) >= EPISODE_BACKFILL_DEBOUNCE_S) {
        my $accountId = $prefs->client($client)->get('activeAccount') || $prefs->get('activeAccount') || '';
        _backfillShow($accountId, $episodeId, $metaKey, EPISODE_BACKFILL_RETRIES);
    }
    return 1;
}

# _healShow($accountId, $episodeId, $metaKey) -- 99-04 (RR1-WR-1): the info menu of a record still without showId,
# once per EPISODE_BACKFILL_DEBOUNCE_S. An outage longer than the retries ends this way. LMS rebuilds that menu on
# every click, so the completed record keeps the rows the user sees for SHOW_HEAL_HOLD_S.
sub _healShow {
    my ($accountId, $episodeId, $metaKey) = @_;
    return if time() - ($_episodeBackfillAt{$episodeId} // 0) < EPISODE_BACKFILL_DEBOUNCE_S;
    _backfillShow($accountId, $episodeId, $metaKey, 0, SHOW_HEAL_HOLD_S);
    return;
}

# _backfillShow($accountId, $episodeId, $metaKey, $retries, $hold) -- adds showId, showName and showKind to the record.
# An error writes nothing; while the record lives (99-04, A2-WR-2) a timer asks again, $retries times at most, and
# after that _healShow. The timer asks again only after pathfinder_unavailable (99-04, RR1-IN-3), every other error
# stays, and it asks nothing for a record that is gone or has its showId by then.
sub _backfillShow {
    my ($accountId, $episodeId, $metaKey, $retries, $hold) = @_;
    my $known = $cache->get($metaKey);
    return unless ref($known) eq 'HASH' && !$known->{showId};
    $_episodeBackfillAt{$episodeId} = time();
    Plugins::SpotOn::API::SpClient->getEpisode($accountId, $episodeId, sub {
        my ($episode, $err) = @_;
        my $rec = $cache->get($metaKey);
        return unless ref($rec) eq 'HASH' && !$rec->{showId};
        if (ref($episode) ne 'HASH') {
            return unless $retries && ref($err) eq 'HASH' && ($err->{error} // '') eq 'pathfinder_unavailable';
            Slim::Utils::Timers::setTimer(undef, time() + EPISODE_BACKFILL_DEBOUNCE_S, sub {
                _backfillShow($accountId, $episodeId, $metaKey, $retries - 1);
            });
            return;
        }
        my $show = $episode->{show};
        return unless ref($show) eq 'HASH' && $show->{id};
        $cache->set($metaKey, {
            %$rec,
            showId   => $show->{id},
            showName => $show->{name} || $rec->{showName},
            showKind => $show->{kind},
            ($hold ? (showFrom => time() + $hold) : ()),
        }, 604800);
    });
    return;
}

sub _largestImage { Plugins::SpotOn::Plugin::_largestImage(@_) }

# _metaCurrent($meta) -- 79-43 (D-33 FULL-3 CR-01): true when a spoton_meta record carries the current format
# marker (_spoton_fmt >= SpClient's TRACK_META_FORMAT). A record without it can hold the byte form of the names;
# every reader that SHOWS names treats it as a miss. Readers of other fields (cover, duration, spotifyUri) do not ask.
sub _metaCurrent {
    my ($meta) = @_;
    return 0 unless ref($meta) eq 'HASH';
    my $fmt = $meta->{_spoton_fmt};
    require Plugins::SpotOn::API::SpClient;
    return (defined $fmt && $fmt =~ /\A\d+\z/ && $fmt >= Plugins::SpotOn::API::SpClient::TRACK_META_FORMAT()) ? 1 : 0;
}

# ============================================================
# 79-61 (FULL-1 WR-01): the class of the proxied stream object new() returns.
# It IS a Slim::Player::Protocols::HTTP (every other method of the stream
# object is unchanged); only requestString and canEnhanceHTTP route daemon
# stream URLs through the same rules as the class-method overrides above.
# @ISA is set without loading HTTP.pm here: LMS has loaded it before any
# stream opens (new() above always relied on it).
# ============================================================
package Plugins::SpotOn::ProtocolHandler::Stream;

our @ISA = ('Slim::Player::Protocols::HTTP');

# LMS 9.1's transcoding path (Slim::Player::Pipeline::sysread, taken by every Soloist stream LMS
# transcodes, e.g. FLAC via sox; the PCM passthrough has no Pipeline) closes this stream object, its source, at the source's EOF, drops the last reference to it and
# reads the transcoder (sox) in the same call. sox writes its last output only once its input is
# closed, so that read fails with EAGAIN. Leaving the call frees this object; RemoteStream::DESTROY
# closes the closed socket again, which sets $! to EBADF before Source::_readNextChunk checks it.
# LMS takes the EAGAIN for a read error, ends the song and throws away what sox still writes.
# How much that is depends on the music: FLAC packs a quiet or silent passage into a few bytes per
# frame, and sox keeps its output in a 4 KB stdio buffer until it is full, so the last seconds of a
# fade-out can sit in sox and are lost (measured 2026-11-15: up to ~4 s, with and without the
# end-gap early EOF; strace and a debug build showed errno 11 entering this DESTROY and 9 after
# the parent's). Keeping $! (and $@) across the destruction leaves LMS the real EAGAIN: it waits
# for sox's last output and ends the song on sox's EOF.
sub DESTROY {
    local ($!, $@);
    my $self = shift;
    eval { $self->SUPER::DESTROY(@_) };
    return;
}

sub requestString {
    my ($self, $client, $url, $post, $seekdata) = @_;
    my $plain = Plugins::SpotOn::ProtocolHandler::_daemonRequestString($url);
    return $plain if defined $plain;
    return $self->SUPER::requestString($client, $url, $post, $seekdata);
}

sub canEnhanceHTTP {
    my ($self, $client, $url) = @_;
    return 0 if Plugins::SpotOn::ProtocolHandler::_isDaemonStreamUrl($url);
    return $self->SUPER::canEnhanceHTTP($client, $url);
}

1;
