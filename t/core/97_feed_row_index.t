#!/usr/bin/perl
use strict;
use warnings;
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Cwd qw(abs_path);
use Time::HiRes ();

# quick 261224-gww: a click must hit the row that was shown.
# LMS numbers the rows of a feed reply { items, offset, total } as offset + 0, offset + 1, ...
# On a click or a play of row n it calls the feed again with index n and quantity 1 and reads
# items->[n - offset] (Slim/Control/XMLBrowser.pm). So every reply of one feed has to number its
# rows the same way, whatever branch answers. The cells below run the real feeds
# (_userPlaylistsFeed, SpotOnAddToPlaylist, _showFeed) against a synthetic library and show and
# compare shown(reply, n) = reply.items[n - reply.offset] between the reply that showed row n
# and the (index n, quantity 1) reply.
# Harness (stub modules, constants, timer queue): as in t/core/25_fetch_pages.t.

# A movable clock for the lifetime cells (the idiom of t/librespot/80_audiokey_attribution.t);
# unset, time() is the real clock. Installed before Plugin.pm is loaded, so its time() calls see it.
our $FAKE_NOW;
BEGIN { *CORE::GLOBAL::time = sub () { defined $main::FAKE_NOW ? $main::FAKE_NOW : CORE::time() }; }

my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));   # t/<group>/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

my $stub_dir  = tempdir(CLEANUP => 1);
my $cache_dir = tempdir(CLEANUP => 1);

sub write_stub {
    my ($dir, $pkg, $code) = @_;
    my @parts = split /::/, $pkg;
    my $file  = pop @parts;
    my $path  = $dir . '/' . join('/', @parts);
    make_path($path) unless -d $path;
    open(my $fh, '>', "$path/$file.pm") or die "Cannot write stub $pkg: $!";
    print $fh $code;
    close($fh);
}

write_stub($stub_dir, 'Log::Log4perl::Logger', <<'END');
package Log::Log4perl::Logger;
sub new     { bless {}, shift }
sub AUTOLOAD { }
sub can     { 1 }
1;
END

write_stub($stub_dir, 'Log::Log4perl', <<'END');
package Log::Log4perl;
sub get_logger { return bless {}, 'Log::Log4perl::Logger' }
sub init { }
1;
END

write_stub($stub_dir, 'Slim::Utils::Log', <<'END');
package Slim::Utils::Log;
use parent 'Exporter';
our @EXPORT_OK = qw(logger);
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    *{"${caller}::logger"} = \&logger;
}
sub addLogCategory { return bless {}, 'Slim::Utils::Log' }
sub logger { return bless {}, 'Slim::Utils::Log' }
sub info     { }
sub warn     { }
sub error    { }
sub debug    { }
sub is_info  { 0 }
sub is_debug { 0 }
sub AUTOLOAD { }
sub can      { 1 }
1;
END

my $prefs_cache_dir = $cache_dir;
write_stub($stub_dir, 'Slim::Utils::Prefs', <<"END");
package Slim::Utils::Prefs;
my %_store;
my %_ns_store = ( server => { cachedir => '$prefs_cache_dir' } );

sub import {
    my \$class = shift;
    my \$caller = caller;
    no strict 'refs';
    *{"\${caller}::preferences"} = \\&preferences;
}

sub preferences {
    my \$ns = \$_[0] eq 'Slim::Utils::Prefs' ? \$_[1] : \$_[0];
    return bless { _ns => \$ns }, 'Slim::Utils::Prefs';
}

sub init {
    my (\$self, \$defaults) = \@_;
    for my \$k (keys \%{\$defaults}) {
        \$_store{ \$self->{_ns} }{\$k} //= \$defaults->{\$k};
    }
}

sub get {
    my (\$self, \$key) = \@_;
    if (exists \$_ns_store{ \$self->{_ns} }) {
        return \$_ns_store{ \$self->{_ns} }{\$key};
    }
    return \$_store{ \$self->{_ns} }{\$key};
}

sub set {
    my (\$self, \$key, \$val) = \@_;
    \$_store{ \$self->{_ns} }{\$key} = \$val;
}

sub client {
    my (\$self, \$client) = \@_;
    my \$client_id = ref \$client ? \$client->id : (\$client // 'default');
    return bless { _ns => \$self->{_ns} . '_client_' . \$client_id }, 'Slim::Utils::Prefs';
}

# reset_store: wipe every namespace, put the seeded server namespace back to its seed (98-01, D-21)
sub reset_store {
    %_store = ();
    %_ns_store = ( server => { cachedir => '$prefs_cache_dir' } );
}

sub setChange { }
sub AUTOLOAD  { }
1;
END

write_stub($stub_dir, 'Slim::Utils::Cache', <<'END');
package Slim::Utils::Cache;
my %_store;
sub new    { bless {}, shift }
sub get    { $_store{$_[1]} }
sub set    { $_store{$_[1]} = $_[2]; 1 }
sub remove { delete $_store{$_[1]} }
sub clear  { %_store = () }
1;
END

write_stub($stub_dir, 'Slim::Utils::Timers', <<'END');
package Slim::Utils::Timers;
# 92-13 (GH #238): a queue, so that a test can step through the timers the plugin sets
our @queue;
sub setTimer   { my ($obj, $when, $cb, @args) = @_; push @queue, [ $obj, $when, $cb, @args ]; return }
sub killTimers { }
1;
END

write_stub($stub_dir, 'Slim::Utils::Strings', <<'END');
package Slim::Utils::Strings;
use parent 'Exporter';
our @EXPORT_OK = qw(string cstring);
sub import {
    my $class = shift;
    my $caller = caller;
    no strict 'refs';
    for my $fn (@_) {
        *{"${caller}::${fn}"} = \&{$fn};
    }
}
sub string  { $_[-1] }
sub cstring { $_[-1] }
1;
END

write_stub($stub_dir, 'Slim::Utils::Unicode', <<'END');
package Slim::Utils::Unicode;
sub utf8toLatin1Transliterate { $_[1] }
1;
END

write_stub($stub_dir, 'Slim::Networking::SimpleAsyncHTTP', <<'END');
package Slim::Networking::SimpleAsyncHTTP;
sub new  { bless {}, shift }
sub get  { }
sub post { }
1;
END

write_stub($stub_dir, 'Slim::Control::Request', <<'END');
package Slim::Control::Request;
sub subscribe       { }
sub addDispatch     { }
sub executeRequest  { }
1;
END

write_stub($stub_dir, 'Slim::Plugin::OPMLBased', <<'END');
package Slim::Plugin::OPMLBased;
sub new  { bless {}, shift }
sub initPlugin { }
sub can  { 1 }
sub AUTOLOAD { }
1;
END

write_stub($stub_dir, 'Slim::Utils::PluginManager', <<'END');
package Slim::Utils::PluginManager;
sub isEnabled { 1 }
1;
END

write_stub($stub_dir, 'JSON::XS', <<'END');
package JSON::XS;
use parent 'Exporter';
our @EXPORT_OK = qw(encode_json decode_json);
sub encode_json { '{}' }
sub decode_json { {} }
1;
END

write_stub($stub_dir, 'Digest::MD5', <<'END');
package Digest::MD5;
use parent 'Exporter';
our @EXPORT_OK = qw(md5_hex);
sub md5_hex { 'deadbeef' }
1;
END

# Minimal SpClient: the feeds call pageLimit and _episodeItem reads TRACK_META_FORMAT. The two
# list calls the cells need are set below at file level, where the fixtures are in scope.
write_stub($stub_dir, 'Plugins::SpotOn::API::SpClient', <<'END');
package Plugins::SpotOn::API::SpClient;
use constant TRACK_META_FORMAT => 2;   # 79-43: the format marker of the real module
sub pageLimit { return 50 }            # SpClient.pm PAGE_LIMITS: library => 50
1;
END

# _authRequiredItem loads TokenManager for the text row of a list that is empty without an error
write_stub($stub_dir, 'Plugins::SpotOn::API::TokenManager', <<'END');
package Plugins::SpotOn::API::TokenManager;
sub hasValidLogin { return 1 }
1;
END

BEGIN {
    no warnings 'redefine';
    *main::TRANSCODING = sub () { 0 };
    *main::WEBUI       = sub () { 0 };
    *main::SCANNER     = sub () { 0 };
    *main::INFOLOG     = sub () { 0 };
    *main::DEBUGLOG    = sub () { 0 };
    *main::ISWINDOWS   = sub () { 0 };
    *main::ISMAC       = sub () { 0 };
    *main::PERFMON     = sub () { 0 };
}

unshift @INC, $stub_dir, $project_dir;

# Load the module and initialize prefs
require Plugins::SpotOn::API::SpClient;   # the stub above: Plugin.pm loads it in initPlugin, which does not run here
require Plugins::SpotOn::Plugin;

my $prefs = Slim::Utils::Prefs::preferences('plugin.spoton');
$prefs->init({ recentSearches => [] });

# ============================================================
# Timer queue helpers (92-13): the Slim::Utils::Timers stub queues every setTimer call
# ============================================================
sub reset_timers { @Slim::Utils::Timers::queue = (); return }

# run_one_timer: runs the oldest queued timer, 1 when one ran, 0 when the queue was empty
sub run_one_timer {
    my $t = shift @Slim::Utils::Timers::queue or return 0;
    my ($obj, $when, $cb, @args) = @$t;
    $cb->($obj, @args);
    return 1;
}

# run_timers: steps until the queue is empty, returns the number of steps
sub run_timers {
    my $steps = 0;
    while (run_one_timer()) {
        die "run_timers: more than 10000 steps" if ++$steps > 10000;
    }
    return $steps;
}

# ============================================================
# Fixtures (synthetic: no real playlist, show or account)
# ============================================================
# Library: 120 entries, raw index 0..119. Four carry Made-For-You names; the feed hides them.
my %MFY_NAME = (52 => 'Daily Mix 1', 53 => 'Discover Weekly', 60 => 'Release Radar', 110 => 'MixTape 1');

sub lib_id { return sprintf('pl%03d', $_[0]) . ('x' x 17) }    # 22 characters of [0-9a-z]

my @LIB = map {
    {
        id     => lib_id($_),
        name   => $MFY_NAME{$_} // sprintf('List %03d', $_),
        owner  => { display_name => 'me' },
        images => [],
    }
} 0 .. 119;

# E: the list a user sees, the 116 entries without a Made-For-You name, in raw order
my @E       = map { $LIB[$_] } grep { !exists $MFY_NAME{$_} } 0 .. 119;
my %NAME_OF = map { $_->{id} => $_->{name} } @LIB;

# A playlist created in the Spotify app goes to the top of the library and shifts every other
# entry by one row. lib_with_new() is the library after that, for $LIB_OF{account}.
my $NEW_PL = { id => 'new' . ('n' x 19), name => 'Brand New', owner => { display_name => 'me' }, images => [] };
sub lib_with_new { return [ $NEW_PL, @LIB ] }
sub new_ident    { return "$NEW_PL->{id} $NEW_PL->{name}" }

# The library of a second account: 80 entries, no id or name in common with @LIB
my @OTHER = map {
    { id => sprintf('ot%03d', $_) . ('o' x 17), name => sprintf('Other %03d', $_), owner => { display_name => 'you' }, images => [] }
} 0 .. 79;
sub other_ident { my ($n) = @_; return $OTHER[$n] ? "$OTHER[$n]{id} $OTHER[$n]{name}" : '(past the end of the other library)' }

# Show: one show with 60 episodes P[0..59]
my $SHOW_ID  = 'show' . ('0' x 18);
my $SHOW_URI = "spotify:show:$SHOW_ID";

sub ep_id { return sprintf('ep%02d', $_[0]) . ('e' x 18) }

my @EP = map {
    {
        id           => ep_id($_),
        uri          => 'spotify:episode:' . ep_id($_),
        name         => sprintf('Episode %02d', $_),
        duration_ms  => 1_800_000,
        release_date => '2020-01-01',
        images       => [],
    }
} 0 .. 59;

# P: the play URL of episode k, the identity of an episode row
my @P = map { 'spoton://episode:' . $_->{id} } @EP;

my $TRACK_URI = 'spotify:track:' . ('t' x 22);

# ============================================================
# SpClient list calls: slices of the fixtures, counted, with a failure switch
# ============================================================
our %REQ;           # requests of the running feed call, by list (lib, show)
our %FAIL;          # list => error code: the call answers (undef, { error => code })
our %FAIL_AFTER;    # list => n: every request of the running feed call after the n-th fails (a list cut short)
our %LIB_OF;        # account => the library of that account; an account without an entry has @LIB
our %EP_OF;         # account => the episodes of the show for that account; an account without an entry has @EP
use constant REQ_LIMIT => 60;    # a runaway feed dies here instead of growing the process

sub slice_page {
    my ($list, $params) = @_;
    my $offset = $params->{offset} // 0;
    my $limit  = $params->{limit}  // 50;
    my $end    = $offset + $limit - 1;
    $end = $#{$list} if $end > $#{$list};
    my @slice = $offset <= $#{$list} ? @{$list}[$offset .. $end] : ();
    # fresh copies: nothing a feed writes into an entry reaches the fixture
    my @copy = map { { %$_, ($_->{owner} ? (owner => { %{ $_->{owner} } }) : ()), images => [] } } @slice;
    return { items => \@copy, total => scalar @{$list}, offset => $offset, limit => $limit };
}

{
    no warnings qw(redefine once);

    *Plugins::SpotOn::API::SpClient::getUserPlaylists = sub {
        my ($class, $accountId, $params, $cb) = @_;
        die 'getUserPlaylists: more than ' . REQ_LIMIT . " requests in one feed call\n" if ++$REQ{lib} > REQ_LIMIT;
        if ($FAIL{lib}) { $cb->(undef, { error => $FAIL{lib} }); return; }
        if (defined $FAIL_AFTER{lib} && $REQ{lib} > $FAIL_AFTER{lib}) { $cb->(undef, { error => 'rate_limited' }); return; }
        $cb->(slice_page($LIB_OF{ $accountId // '' } || \@LIB, $params));
    };

    *Plugins::SpotOn::API::SpClient::getShowEpisodes = sub {
        my ($class, $accountId, $showId, $params, $cb) = @_;
        die 'getShowEpisodes: more than ' . REQ_LIMIT . " requests in one feed call\n" if ++$REQ{show} > REQ_LIMIT;
        if ($FAIL{show}) { $cb->(undef, { error => $FAIL{show} }); return; }
        if (defined $FAIL_AFTER{show} && $REQ{show} > $FAIL_AFTER{show}) { $cb->(undef, { error => 'rate_limited' }); return; }
        $cb->(slice_page($EP_OF{ $accountId // '' } || \@EP, $params));
    };

    # the account of the running cell: the play-all cache is keyed by it, and the follow row
    # of a show needs one
    *Plugins::SpotOn::Plugin::_getAccountId = sub { return $main::ACCOUNT };

    # The Strings stub returns the key. The two duration strings are sprintf formats in the real
    # string file, so the key alone makes _formatEpisodeLine2 warn once per episode row.
    *Plugins::SpotOn::Plugin::cstring = sub {
        my $key = $_[-1];
        return "$key %d %d" if $key eq 'PLUGIN_SPOTON_DURATION_HM';
        return "$key %d"    if $key eq 'PLUGIN_SPOTON_DURATION_M';
        return $key;
    };
}

our $ACCOUNT = 'acct-none';
my $accountSeq = 0;
sub fresh_account { return sprintf('acct-%04d', ++$accountSeq) }    # an account no earlier request used

# ============================================================
# Call helpers
# ============================================================
our $CALLBACKS = 0;    # how often the last feed call answered

# call_feed($what, $code): runs one feed call to its end. $code gets the capturing callback.
# _fetchPages hands every further page to a 0-delay timer when a page was answered inside the
# call, so the reply only exists after run_timers(). Returns the reply; a feed that died or did
# not answer exactly once is reported as a failed test and yields an empty reply, so the cell
# still reaches its end.
sub call_feed {
    my ($what, $code) = @_;
    %REQ = ();
    reset_timers();
    my @replies;
    my $ran = eval { $code->(sub { push @replies, $_[0] }); run_timers(); 1 };
    my $err = $@;
    $CALLBACKS = scalar @replies;
    fail("$what: the feed call died: $err") unless $ran;
    fail("$what: the callback fired $CALLBACKS times, expected exactly once") if $ran && $CALLBACKS != 1;
    my $reply = $replies[0];
    return ref $reply eq 'HASH' ? $reply : { items => [] };
}

sub feed_args {
    my ($index, $qty) = @_;
    my %args = (index => $index);
    $args{quantity} = $qty if defined $qty;
    return \%args;
}

sub form { my ($index, $qty) = @_; return "(index $index, " . (defined $qty ? "quantity $qty" : 'no quantity') . ')' }

sub playlists {
    my ($acct, $index, $qty) = @_;
    local $ACCOUNT = $acct;
    return call_feed('playlists ' . form($index, $qty), sub {
        Plugins::SpotOn::Plugin::_userPlaylistsFeed(undef, $_[0], feed_args($index, $qty));
    });
}

{
    package FakePlayer;
    sub new { return bless { id => $_[1] }, $_[0] }
    sub id  { return $_[0]{id} }
}

# picker($acct, $index, $qty, $trackUri, $player): the add-to-playlist picker for $trackUri
# (default $TRACK_URI), asked for the player with the id $player (default: no player)
sub picker {
    my ($acct, $index, $qty, $trackUri, $player) = @_;
    local $ACCOUNT = $acct;
    my $client = defined $player ? FakePlayer->new($player) : undef;
    return call_feed('picker ' . form($index, $qty), sub {
        Plugins::SpotOn::Plugin::SpotOnAddToPlaylist($client, $_[0], feed_args($index, $qty),
            { spotifyUri => $trackUri // $TRACK_URI, accountId => $acct });
    });
}

# control_block($acct, $index, $qty): the rows a control client without feedMode is handed of the
# block it asks as (index, quantity), as { row => identity }. LMS asks the feed up to 10 rows
# before the client's index and passes on the rows from that index (Slim/Control/XMLBrowser.pm:
# index - j and quantity + j, j = 10 or the index when that is smaller; isControl is set).
sub control_block {
    my ($acct, $index, $qty) = @_;
    my $j = $index < 10 ? $index : 10;
    local $ACCOUNT = $acct;
    my $reply = call_feed('control block ' . form($index, $qty), sub {
        Plugins::SpotOn::Plugin::SpotOnAddToPlaylist(undef, $_[0],
            { index => $index - $j, quantity => $qty + $j, isControl => 1 },
            { spotifyUri => $TRACK_URI, accountId => $acct });
    });
    return { map { my $r = shown($reply, $_); $r ? ($_ => pl_ident($r)) : () } $index .. $index + $qty - 1 };
}

# A pick that is refused gets one row at the index asked. Its action is _refuseAddToPlaylist,
# which writes nothing and replies the add-to-playlist error text.
use constant REFUSED => '(refused)';

sub is_refusal {
    my ($row) = @_;
    return (ref $row eq 'HASH' && ref $row->{url} eq 'CODE'
        && $row->{url} == \&Plugins::SpotOn::Plugin::_refuseAddToPlaylist) ? 1 : 0;
}

# refusal_text($row): the text the action of a refusing row replies, '' when it replies none
sub refusal_text {
    my ($row) = @_;
    return '' unless is_refusal($row);
    my @replies;
    $row->{url}->(undef, sub { push @replies, $_[0] }, {}, @{ $row->{passthrough} || [] });
    my $items = (@replies == 1 && ref $replies[0] eq 'HASH') ? $replies[0]{items} : undef;
    return (ref $items eq 'ARRAY' && @$items == 1) ? ($items->[0]{name} // '') : '';
}

# pick($acct, $n, $trackUri, $player): the identity of the row LMS reads for a pick of row n
sub pick {
    my ($acct, $n, $trackUri, $player) = @_;
    return pl_ident(shown(picker($acct, $n, 1, $trackUri, $player), $n));
}

sub show {
    my ($acct, $index, $qty) = @_;
    local $ACCOUNT = $acct;
    return call_feed('show ' . form($index, $qty), sub {
        Plugins::SpotOn::Plugin::_showFeed(undef, $_[0], feed_args($index, $qty),
            { showId => $SHOW_ID, showUri => $SHOW_URI, showName => 'Show One' });
    });
}

# rows($reply): the rows of a reply; row_count: their number
sub rows      { my ($reply) = @_; return ref $reply->{items} eq 'ARRAY' ? @{ $reply->{items} } : () }
sub row_count { my @r = rows($_[0]); return scalar @r }

# shown($reply, $n): the row LMS reads for row n, items->[n - offset]; undef when the reply has none
sub shown {
    my ($reply, $n) = @_;
    my @r = rows($reply);
    my $i = $n - ($reply->{offset} || 0);
    return undef if $i < 0 || $i > $#r;
    return $r[$i];
}

use constant NO_ROW => '(no row)';

# Identity of a row as a string. A missing row is a marker value, never a die.
sub pl_ident {    # playlists feed: id and name
    my ($row) = @_;
    return NO_ROW unless ref $row eq 'HASH';
    return '(ignore row)' if $row->{ignore};
    return REFUSED if is_refusal($row);
    my $id = (ref $row->{passthrough} eq 'ARRAY' && ref $row->{passthrough}[0] eq 'HASH')
        ? $row->{passthrough}[0]{playlistId} : undef;
    return ($id // '(no id)') . ' ' . ($row->{name} // '(no name)');
}

sub pl_expect { my ($n) = @_; return $E[$n] ? "$E[$n]{id} $E[$n]{name}" : '(past the end of E)' }

sub ep_ident {    # show feed: the play URL, or a fixed marker for the follow row
    my ($row) = @_;
    return NO_ROW unless ref $row eq 'HASH';
    return '(ignore row)' if $row->{ignore};
    return 'FOLLOW' if ref $row->{url} eq 'CODE' && $row->{url} == \&Plugins::SpotOn::Plugin::SpotOnManageFollow;
    return $row->{play} // '(row without play URL: ' . ($row->{name} // '') . ')';
}

# none_bad(\@bad, $name): one assertion for a loop; lists the first deviations when it fails
sub none_bad {
    my ($bad, $name) = @_;
    my $ok = ok(!@$bad, $name);
    if (!$ok) {
        my @show = @$bad > 8 ? (@$bad[0 .. 7], '... ' . (@$bad - 8) . ' more') : @$bad;
        diag(join("\n", @show));
    }
    return $ok;
}

# ============================================================
# RED cells: fail before the fix of quick 261224-gww, pass after it
# ============================================================

subtest 'LP-1: a click on a row of a later page gets the playlist that row showed' => sub {
    for my $f ([50, 50], [40, 60]) {
        my ($index, $qty) = @$f;
        my $acct = fresh_account();
        my $page = playlists($acct, $index, $qty);
        my $last = ($page->{offset} || 0) + row_count($page) - 1;
        cmp_ok($last, '>=', 50, 'page ' . form($index, $qty) . ' has rows from row 50 on');

        my (@badPage, @badClick);
        for my $n (50 .. $last) {
            my $onPage = pl_ident(shown($page, $n));
            push @badPage, "row $n shows $onPage, expected " . pl_expect($n) if $onPage ne pl_expect($n);
            my $click = pl_ident(shown(playlists($acct, $n, 1), $n));
            push @badClick, "row $n showed $onPage, the click gets $click" if $click ne $onPage;
        }
        none_bad(\@badPage,  'page ' . form($index, $qty) . ': every row n >= 50 shows E[n]');
        none_bad(\@badClick, 'page ' . form($index, $qty) . ': (index n, quantity 1) gets the playlist row n showed');
    }
};

subtest 'LP-2: the first request (index n, quantity 1) gets E[n] with nothing cached' => sub {
    for my $n (0, 51, 52, 57, 115) {
        my $reply = playlists(fresh_account(), $n, 1);
        is(pl_ident(shown($reply, $n)), pl_expect($n), "row $n");
    }
};

subtest 'LP-3: offset and total are in the filtered list and a block is full' => sub {
    my $acct = fresh_account();
    for my $c ([0, 50, 50], [50, 50, 50], [100, 50, 16]) {
        my ($index, $qty, $want) = @$c;
        my $reply = playlists($acct, $index, $qty);
        is(row_count($reply), $want, form($index, $qty) . ": $want rows");
        is($reply->{offset}, $index, form($index, $qty) . ": offset $index");
        is($reply->{total}, 116, form($index, $qty) . ': total 116');
    }
};

subtest 'LP-4: after one page request the clicks are answered without a library request' => sub {
    my $acct = fresh_account();
    playlists($acct, 50, 50);
    my $requests = 0;
    for my $n (50, 51, 52, 57, 58, 60, 75, 90, 99, 115) {
        playlists($acct, $n, 1);
        $requests += $REQ{lib} // 0;
    }
    is($requests, 0, 'ten requests (index n, quantity 1) cause no getUserPlaylists call');
};

# picker rows: passthrough playlistId and the row name
subtest 'AP-1: add to playlist - the row picked is the playlist written to' => sub {
    my $acct = fresh_account();
    my $page = picker($acct, 50, 50);
    my $last = ($page->{offset} || 0) + row_count($page) - 1;
    cmp_ok($last, '>=', 50, 'page (index 50, quantity 50) has rows');

    my (@badPage, @badClick);
    for my $n (50 .. $last) {
        my $onPage = pl_ident(shown($page, $n));
        push @badPage, "row $n shows $onPage, expected " . pl_expect($n) if $onPage ne pl_expect($n);
        my $click = pl_ident(shown(picker($acct, $n, 1), $n));
        push @badClick, "row $n showed $onPage, the pick writes to $click" if $click ne $onPage;
    }
    none_bad(\@badPage,  'every row n shows id and name of E[n]');
    none_bad(\@badClick, '(index n, quantity 1) carries the playlistId row n showed');
};

subtest 'AP-2: add to playlist - a block is full and total is in the filtered list' => sub {
    my $reply = picker(fresh_account(), 50, 50);
    is(row_count($reply), 50, '(index 50, quantity 50): 50 rows');
    is($reply->{total}, 116, '(index 50, quantity 50): total 116');
};

subtest 'SF-1: a click after the large first block gets the episode that block showed' => sub {
    my $block = show(fresh_account(), 0, 25000);    # the form Material sends
    my @r     = rows($block);
    my @pos   = grep { $_ <= $#r && ep_ident($r[$_]) ne '(ignore row)' } 0 .. 5;
    push @pos, $#r if @r && !grep { $_ == $#r } @pos;
    cmp_ok(scalar @pos, '>=', 2, 'the block has rows to click');
    for my $n (@pos) {
        my $inBlock = ep_ident(shown($block, $n));
        my $click   = ep_ident(shown(show(fresh_account(), $n, 1), $n));
        cmp_ok($REQ{show} // 0, '>', 0, "row $n: the fresh account is answered by a fetch, not from a kept list");
        is($click, $inBlock, "row $n: (index $n, quantity 1) on a fresh account gets the row of the block");
    }
};

subtest 'SF-2: a click gets the same row whether the play-all list is kept or not' => sub {
    my $kept = fresh_account();
    show($kept, 0, undef);    # keeps the play-all list of this account
    for my $n (0, 1, 5, 59) {
        my $withList = ep_ident(shown(show($kept, $n, 1), $n));
        is($REQ{show} // 0, 0, "row $n: the account with the kept list is answered from it");
        my $without  = ep_ident(shown(show(fresh_account(), $n, 1), $n));
        cmp_ok($REQ{show} // 0, '>', 0, "row $n: the fresh account is answered by a fetch, not from a kept list");
        isnt($without, NO_ROW, "row $n: a fresh account has a row");
        is($withList, $without, "row $n: same row with the play-all list kept");
    }
};

subtest 'SF-3: a page from the kept play-all list numbers like the paged reply' => sub {
    my $kept = fresh_account();
    show($kept, 0, undef);
    my $reply = show($kept, 0, 50);
    is(row_count($reply), 50, '(index 0, quantity 50): 50 rows');
    is(ep_ident(shown($reply, 0)), 'FOLLOW', 'row 0 is the follow row');
    my @bad;
    for my $k (0 .. 48) {
        my $got = ep_ident(shown($reply, $k + 1));
        push @bad, 'row ' . ($k + 1) . " is $got, expected P[$k]" if $got ne $P[$k];
    }
    none_bad(\@bad, 'row k + 1 is P[k] for k 0..48');
    is($reply->{total}, 61, 'total 61');
};

# ============================================================
# Guards: pass before and after the fix
# ============================================================

subtest 'LP-G1: the play-all request gives E in order and a following click gets E[57]' => sub {
    for my $qty (undef, 25000) {
        my $acct  = fresh_account();
        my $reply = playlists($acct, 0, $qty);
        is_deeply([ map { pl_ident($_) } rows($reply) ], [ map { pl_expect($_) } 0 .. $#E ],
            form(0, $qty) . ': the 116 playlists of E in order');
        is(pl_ident(shown(playlists($acct, 57, 1), 57)), pl_expect(57),
            form(0, $qty) . ': a following (index 57, quantity 1) gets E[57]');
    }
};

subtest 'LP-G2: an index past the end ends with one empty reply' => sub {
    my $reply = playlists(fresh_account(), 500, 10);
    is($CALLBACKS, 1, 'fresh account: exactly one callback');
    is(row_count($reply), 0, 'fresh account: zero rows');

    my $kept = fresh_account();
    playlists($kept, 0, undef);    # keeps the list
    $reply = playlists($kept, 500, 10);
    is($CALLBACKS, 1, 'kept list: exactly one callback');
    is(row_count($reply), 0, 'kept list: zero rows');
};

subtest 'LP-G3: a failed library fetch shows one text row and is not kept' => sub {
    my $acct = fresh_account();
    my $reply;
    {
        local $FAIL{lib} = 'rate_limited';
        $reply = playlists($acct, 0, 50);
    }
    is(row_count($reply), 1, 'failing fetch: exactly one row');
    is((rows($reply))[0]{type}, 'textarea', 'failing fetch: the row is a text row');

    $reply = playlists($acct, 0, 50);
    is(row_count($reply), 50, 'fetch works again: 50 rows');
    is(scalar(grep { ($_->{type} // '') eq 'playlist' } rows($reply)), 50, 'fetch works again: all rows are playlists');
};

subtest 'LP-G4: a reply row changed by the caller does not reach the next reply' => sub {
    my $acct  = fresh_account();
    my $first = playlists($acct, 0, 50);
    my $row   = shown($first, 3);
    if (ref $row eq 'HASH') {
        $row->{name}        = 'changed by the caller';
        $row->{writtenByMe} = 1;
    }
    isnt($row, undef, 'first reply has row 3');
    my $second = playlists($acct, 0, 50);
    is(pl_ident(shown($second, 3)), pl_expect(3), 'next identical request: row 3 has its name');
    ok(!exists((shown($second, 3) || {})->{writtenByMe}), 'next identical request: the added key is not there');

    # the same through the kept list (review WR-03: only a later block or a click reads it)
    for my $n (1, 2) {
        my $click = playlists($acct, 3, 1);
        is($REQ{lib} // 0, 0, "click $n on row 3: answered from the kept list");
        is(pl_ident(shown($click, 3)), pl_expect(3), "click $n on row 3: the row has its name");
        ok(!exists((shown($click, 3) || {})->{writtenByMe}), "click $n on row 3: no key added by a caller");
        my $got = shown($click, 3);
        if (ref $got eq 'HASH') {
            $got->{name}        = 'changed by the caller';
            $got->{writtenByMe} = 1;
        }
    }
};

subtest 'AP-G1: add to playlist - a failed library fetch shows one text row' => sub {
    local $FAIL{lib} = 'rate_limited';
    my $reply = picker(fresh_account(), 0, 50);
    is(row_count($reply), 1, 'exactly one row');
    is((rows($reply))[0]{type}, 'textarea', 'the row is a text row');
};

subtest 'SF-G1: a play request queues P[0..59] in order and nothing else' => sub {
    my $reply    = show(fresh_account(), 0, undef);
    my @playable = grep { ref $_ eq 'HASH' && defined $_->{play} } rows($reply);
    my @others   = grep { !(ref $_ eq 'HASH' && defined $_->{play}) } rows($reply);
    is_deeply([ map { $_->{play} } @playable ], \@P, 'the rows with a play URL are P[0..59] in order');
    is(scalar(grep { !(ref $_ eq 'HASH' && $_->{ignore}) } @others), 0, 'every other row is an ignore row');
    is(scalar(grep { ref $_ eq 'HASH' && (exists $_->{url} || exists $_->{play}) } @others), 0,
        'no ignore row carries a url or a play field');
};

subtest 'SF-G2: the paged first block has the follow row at row 0 and episode k at row k + 1' => sub {
    my $reply = show(fresh_account(), 0, 50);
    cmp_ok($REQ{show} // 0, '>', 0, 'the fresh account is answered by a fetch, not from a kept list');
    is(ep_ident(shown($reply, 0)), 'FOLLOW', 'row 0 is the follow row');
    my @bad;
    for my $k (0 .. 48) {
        my $got = ep_ident(shown($reply, $k + 1));
        push @bad, 'row ' . ($k + 1) . " is $got, expected P[$k]" if $got ne $P[$k];
    }
    none_bad(\@bad, 'row k + 1 is P[k] for k 0..48');
    is($reply->{total}, 61, 'total 61');
};

# ============================================================
# Review round 1, WR-02 and WR-04: only a complete list is kept
# ============================================================
# A listing that was cut short by an error on a later page, or that failed, is answered but not
# kept. The request after it must be answered by a fetch (the list is whole again), never from a
# kept copy of the cut list or of the text row. $REQ counts the requests of the last feed call.

subtest 'LP-G5: paged request, page 2 fails - the cut list is answered but not kept' => sub {
    my $acct = fresh_account();
    my $reply;
    {
        local $FAIL_AFTER{lib} = 1;
        $reply = playlists($acct, 50, 50);
    }
    is(row_count($reply), 0, 'cut list (50 entries): no row from row 50 on');
    is($reply->{total}, 50, 'cut list: total 50');

    my $click = playlists($acct, 40, 1);
    cmp_ok($REQ{lib} // 0, '>', 0, 'the click after it is answered by a fetch');
    is($click->{total}, 116, 'the click after it sees the whole list');
    is(pl_ident(shown($click, 40)), pl_expect(40), 'the click after it gets E[40]');
};

subtest 'LP-G6: play-all request, page 2 fails - the cut list is answered but not kept' => sub {
    for my $qty (undef, 25000) {
        my $acct = fresh_account();
        my $reply;
        {
            local $FAIL_AFTER{lib} = 1;
            $reply = playlists($acct, 0, $qty);
        }
        is(row_count($reply), 50, form(0, $qty) . ': the 50 rows of page 1 are answered');

        my $click = playlists($acct, 40, 1);
        cmp_ok($REQ{lib} // 0, '>', 0, form(0, $qty) . ': the click after it is answered by a fetch');
        is($click->{total}, 116, form(0, $qty) . ': the click after it sees the whole list');
    }
};

subtest 'LP-G7: play-all request, the fetch fails - the text row is not kept' => sub {
    my $acct = fresh_account();
    my $reply;
    {
        local $FAIL{lib} = 'rate_limited';
        $reply = playlists($acct, 0, 25000);
    }
    is(row_count($reply), 1, 'failing fetch: exactly one row');
    is((rows($reply))[0]{type}, 'textarea', 'failing fetch: the row is a text row');

    my $click = playlists($acct, 0, 1);
    is(pl_ident(shown($click, 0)), pl_expect(0), 'fetch works again: row 0 is E[0]');
    is($click->{total}, 116, 'fetch works again: total 116');
};

subtest 'LP-G8: a listing that is not kept drops the list kept before it' => sub {
    for my $qty (25000, 50) {    # the play-all form and the paged form
        my $acct = fresh_account();
        playlists($acct, 0, $qty);    # complete: kept
        playlists($acct, 40, 1);
        is($REQ{lib} // 0, 0, form(0, $qty) . ' complete: the click needs no fetch');
        {
            local $FAIL_AFTER{lib} = 1;
            playlists($acct, 0, $qty);    # cut short: not kept
        }
        playlists($acct, 40, 1);
        cmp_ok($REQ{lib} // 0, '>', 0,
            form(0, $qty) . ' cut short after it: the click is answered by a fetch, not from the older list');
    }
};

subtest 'SF-G3: play-all request, page 2 fails - the cut episode list is answered but not kept' => sub {
    my $acct = fresh_account();
    my $reply;
    {
        local $FAIL_AFTER{show} = 1;
        $reply = show($acct, 0, 25000);
    }
    is(scalar(grep { ref $_ eq 'HASH' && defined $_->{play} } rows($reply)), 50, 'the 50 episodes of page 1 are answered');

    my $page = show($acct, 0, 50);
    cmp_ok($REQ{show} // 0, '>', 0, 'the page after it is answered by a fetch');
    is($page->{total}, 61, 'the page after it has total 61');
    is(ep_ident(shown($page, 0)), 'FOLLOW', 'the page after it has the follow row at row 0');
};

subtest 'SF-G4: play-all request, the fetch fails - the text row is not kept' => sub {
    my $acct = fresh_account();
    my $reply;
    {
        local $FAIL{show} = 'rate_limited';
        $reply = show($acct, 0, 25000);
    }
    is(row_count($reply), 1, 'failing fetch: exactly one row');
    is((rows($reply))[0]{type}, 'textarea', 'failing fetch: the row is a text row');

    my $page = show($acct, 0, 50);
    is(row_count($page), 50, 'fetch works again: 50 rows');
    is($page->{total}, 61, 'fetch works again: total 61');
    is(ep_ident(shown($page, 0)), 'FOLLOW', 'fetch works again: the follow row is at row 0');
};

# ============================================================
# Review round 1, WR-03: a listing from row 0 is always fetched
# ============================================================
# The kept list answers the later blocks and the clicks of a listing, nothing else. A listing
# from row 0 is fetched again, so it is as fresh as the library list of SpClient.

subtest 'LP-G9: a listing from row 0 is fetched; its later blocks and clicks read the list it showed' => sub {
    my $acct  = fresh_account();
    my $first = playlists($acct, 0, 50);
    is(pl_ident(shown($first, 0)), pl_expect(0), 'first listing: row 0 is E[0]');

    local $LIB_OF{$acct} = lib_with_new();    # the library changes while the listing is on the screen

    my $block = playlists($acct, 50, 50);
    is($REQ{lib} // 0, 0, 'later block of the listing: no fetch');
    is(pl_ident(shown($block, 57)), pl_expect(57), 'later block of the listing: row 57 is E[57]');
    my $click = playlists($acct, 57, 1);
    is($REQ{lib} // 0, 0, 'click: no fetch');
    is(pl_ident(shown($click, 57)), pl_expect(57), 'click: row 57 is the playlist the listing showed');

    my $again = playlists($acct, 0, 50);    # the list is opened again
    cmp_ok($REQ{lib} // 0, '>', 0, 'opened again: answered by a fetch');
    is(pl_ident(shown($again, 0)), new_ident(), 'opened again: row 0 is the new playlist');
    is($again->{total}, 117, 'opened again: total 117');
    $click = playlists($acct, 57, 1);
    is($REQ{lib} // 0, 0, 'click after it: no fetch');
    is(pl_ident(shown($click, 57)), pl_expect(56), 'click after it: row 57 is E[56], as the new listing showed');
};

subtest 'LP-G11: a failed listing from row 0 drops the list kept before it' => sub {
    my $acct = fresh_account();
    playlists($acct, 0, 50);    # complete: kept
    {
        local $FAIL{lib} = 'rate_limited';
        my $reply = playlists($acct, 0, 50);    # the screen now shows one text row
        is(row_count($reply), 1, 'failing listing: exactly one row');
        is((rows($reply))[0]{type}, 'textarea', 'failing listing: the row is a text row');
    }
    playlists($acct, 0, 1);
    cmp_ok($REQ{lib} // 0, '>', 0, 'the click after it is answered by a fetch, not from the older list');
};

# ============================================================
# Review round 1, WR-01: a pick writes to the playlist the picker showed
# ============================================================
# The picker keeps the list it showed. A pick (index n, quantity 1) reads row n of that list, not
# of a library list fetched at the moment of the pick. Review round 2 (WR-01, user decision
# 2026-12-24): a pick that cannot be shown to mean the row its screen showed writes nothing; it
# gets a row whose action replies the add-to-playlist error (cells AP-4, AP-7 .. AP-11).

subtest 'AP-3: a library change between showing and picking - the pick writes to the playlist shown' => sub {
    for my $f ([0, 200], [50, 50]) {
        my ($index, $qty) = @$f;
        my $acct = fresh_account();
        my $page = picker($acct, $index, $qty);
        my $last = ($page->{offset} || 0) + row_count($page) - 1;
        cmp_ok($last, '>=', $index + 49, 'page ' . form($index, $qty) . ' has rows');

        local $LIB_OF{$acct} = lib_with_new();    # a playlist is created while the picker is on the screen

        my @bad;
        for my $n ($index .. $last) {
            my $onPage = pl_ident(shown($page, $n));
            my $pick   = pl_ident(shown(picker($acct, $n, 1), $n));
            push @bad, "row $n showed $onPage, the pick writes to $pick" if $pick ne $onPage;
        }
        none_bad(\@bad, 'page ' . form($index, $qty) . ': every pick carries the playlistId its row showed');
    }
};

subtest 'AP-4: the same picker opened again with a changed library - the pick is refused, opened once more the picks follow the listing' => sub {
    my $acct = fresh_account();
    picker($acct, 0, 200);
    local $LIB_OF{$acct} = lib_with_new();

    my $again = picker($acct, 0, 200);
    cmp_ok($REQ{lib} // 0, '>', 0, 'opened again: answered by a fetch');
    is(pl_ident(shown($again, 0)), new_ident(), 'opened again: row 0 is the new playlist');
    is($again->{total}, 117, 'opened again: total 117');

    # Two listings for this player and track showed another playlist at row 57. LMS sends the
    # same pick for both screens, so which playlist it means cannot be shown.
    my $reply = picker($acct, 57, 1);
    is($REQ{lib} // 0, 0, 'pick of row 57: no fetch');
    is(pl_ident(shown($reply, 57)), REFUSED, 'pick of row 57: refused');
    is(refusal_text(shown($reply, 57)), 'PLUGIN_SPOTON_ADD_TO_PLAYLIST_ERROR',
        'pick of row 57: the action of the row replies the add-to-playlist error');
    is(pick($acct, 57), REFUSED, 'the same pick again: refused until the list is opened again');

    picker($acct, 0, 200);    # opened once more
    is(pick($acct, 0), new_ident(), 'opened once more, pick of row 0: the new playlist');
    is(pick($acct, 57), pl_expect(56), 'opened once more, pick of row 57: E[56], as the listing showed');
};

subtest 'AP-5: the picks after a listing need no library request' => sub {
    my $acct = fresh_account();
    picker($acct, 0, 200);
    my $requests = 0;
    for my $n (0, 51, 52, 57, 115) {
        picker($acct, $n, 1);
        $requests += $REQ{lib} // 0;
    }
    is($requests, 0, 'five picks (index n, quantity 1) cause no getUserPlaylists call');
};

subtest 'AP-6: a row from the kept list carries the track and the account of the asking call' => sub {
    my $acct  = fresh_account();
    my $other = 'spotify:track:' . ('u' x 22);
    picker($acct, 0, 200, $other);    # the picker of $other shows its rows
    picker($acct, 0, 200);            # the picker of $TRACK_URI: the kept list is the one of this call
    my $row = shown(picker($acct, 57, 1, $other), 57);
    is($REQ{lib} // 0, 0, 'answered from the kept list');
    my $pt = (ref $row eq 'HASH' && ref $row->{passthrough} eq 'ARRAY') ? $row->{passthrough}[0] : {};
    is($pt->{spotifyUri}, $other, 'spotifyUri of this call');
    is($pt->{accountId}, $acct, 'accountId of this call');
    is($pt->{playlistId}, $E[57]{id}, 'playlistId of E[57]');
    is($pt->{playlistName}, $E[57]{name}, 'playlistName of E[57]');
    is(ref $row eq 'HASH' ? $row->{type} : undef, 'link', 'type link');
    ok(ref $row eq 'HASH' && ref $row->{url} eq 'CODE' && $row->{url} == \&Plugins::SpotOn::Plugin::_doAddToPlaylist,
        'url is the add action');
};

subtest 'AP-G2: add to playlist - a list cut short on page 2 is answered but not kept' => sub {
    my $acct = fresh_account();
    my $reply;
    {
        local $FAIL_AFTER{lib} = 1;
        $reply = picker($acct, 0, 200);
    }
    is(row_count($reply), 50, 'the 50 rows of page 1 are answered');

    my $pick = picker($acct, 40, 1);
    is($REQ{lib} // 0, 0, 'the pick after it: no fetch');
    is(pl_ident(shown($pick, 40)), REFUSED, 'the pick after it: refused, there is no kept list');

    picker($acct, 0, 200);    # opened again, the fetch is whole
    $pick = picker($acct, 40, 1);
    is(pl_ident(shown($pick, 40)), pl_expect(40), 'opened again: the pick gets E[40]');
    is($pick->{total}, 116, 'opened again: the pick sees the whole list');
};

subtest 'AP-G3: add to playlist - a failed listing drops the list kept before it' => sub {
    my $acct = fresh_account();
    picker($acct, 0, 200);
    {
        local $FAIL{lib} = 'rate_limited';
        is(row_count(picker($acct, 0, 200)), 1, 'failing listing: one row');
    }
    my $pick = picker($acct, 40, 1);
    is($REQ{lib} // 0, 0, 'the pick after it: no fetch');
    is(pl_ident(shown($pick, 40)), REFUSED, 'the pick after it: refused, not answered from the older list');
};

subtest 'AP-G4: a picker row changed by the caller does not reach the next reply' => sub {
    my $acct = fresh_account();
    picker($acct, 0, 200);
    my $row = shown(picker($acct, 3, 1), 3);
    isnt($row, undef, 'the pick has row 3');
    if (ref $row eq 'HASH') {
        $row->{name} = 'changed by the caller';
        $row->{passthrough}[0]{playlistId} = 'changed' if ref $row->{passthrough} eq 'ARRAY';
    }
    is(pl_ident(shown(picker($acct, 3, 1), 3)), pl_expect(3), 'next pick of row 3: id and name of E[3]');
};

# ============================================================
# Review round 2, WR-03 and WR-04: the conditions of the kept read
# ============================================================
# A kept list answers a later block or a click when it is younger than its lifetime and reaches
# the index asked; a click on row 0 is a click, not a listing. A list that is empty without an
# error is not kept in the place of its text row.

subtest 'LP-G12: a click on row 0 reads the list its listing showed' => sub {
    for my $qty (50, 25000) {    # the paged form and the play-all form
        my $acct  = fresh_account();
        my $first = playlists($acct, 0, $qty);
        local $LIB_OF{$acct} = lib_with_new();
        my $click = playlists($acct, 0, 1);
        is($REQ{lib} // 0, 0, form(0, $qty) . ': the click on row 0 needs no fetch');
        is(pl_ident(shown($click, 0)), pl_ident(shown($first, 0)),
            form(0, $qty) . ': the click on row 0 gets the playlist row 0 showed');
    }
};

subtest 'KL-1: a kept list answers a click for 120 s and not longer' => sub {
    my $t0 = CORE::time();
    for my $qty (50, 25000) {    # the paged form and the play-all form
        my $acct = fresh_account();
        local $FAKE_NOW = $t0;
        playlists($acct, 0, $qty);
        local $LIB_OF{$acct} = lib_with_new();
        $FAKE_NOW = $t0 + 119;
        my $in = playlists($acct, 57, 1);
        is($REQ{lib} // 0, 0, 'playlists ' . form(0, $qty) . ', click at 119 s: no fetch');
        is(pl_ident(shown($in, 57)), pl_expect(57), 'playlists ' . form(0, $qty) . ', click at 119 s: the playlist the listing showed');
        $FAKE_NOW = $t0 + 121;
        my $late = playlists($acct, 57, 1);
        cmp_ok($REQ{lib} // 0, '>', 0, 'playlists ' . form(0, $qty) . ', click at 121 s: a fetch');
        is($late->{total}, 117, 'playlists ' . form(0, $qty) . ', click at 121 s: the list of the fetch');
    }
    {
        my $acct = fresh_account();
        local $FAKE_NOW = $t0;
        show($acct, 0, undef);
        $FAKE_NOW = $t0 + 119;
        show($acct, 5, 1);
        is($REQ{show} // 0, 0, 'show, click at 119 s: no fetch');
        $FAKE_NOW = $t0 + 121;
        my $late = show($acct, 5, 1);
        cmp_ok($REQ{show} // 0, '>', 0, 'show, click at 121 s: a fetch');
        is(ep_ident(shown($late, 5)), $P[4], 'show, click at 121 s: row 5 is P[4]');
    }
};

subtest 'KL-2: a request past the end of the kept list is fetched' => sub {
    {
        my $acct = fresh_account();
        playlists($acct, 0, 200);                 # 116 rows kept
        local $LIB_OF{$acct} = lib_with_new();    # 117 rows now
        my $reply = playlists($acct, 116, 1);
        cmp_ok($REQ{lib} // 0, '>', 0, 'playlists, click on row 116: a fetch');
        is(pl_ident(shown($reply, 116)), pl_expect(115), 'playlists, click on row 116: the last row of the grown list');
    }
    {
        my $acct = fresh_account();
        picker($acct, 0, 200);                    # 116 rows kept
        local $LIB_OF{$acct} = lib_with_new();    # 117 rows now
        my $reply = picker($acct, 116, 50);       # a later block that starts past the end
        cmp_ok($REQ{lib} // 0, '>', 0, 'picker, block from row 116: a fetch');
        is(pl_ident(shown($reply, 116)), pl_expect(115), 'picker, block from row 116: the last row of the grown list');
        is($reply->{total}, 117, 'picker, block from row 116: total 117');
    }
    {
        my $acct = fresh_account();
        show($acct, 0, undef);                    # follow row + 60 episodes kept: rows 0 .. 60
        my $reply = show($acct, 61, 1);
        cmp_ok($REQ{show} // 0, '>', 0, 'show, click on row 61: a fetch');
        is($CALLBACKS, 1, 'show, click on row 61: exactly one callback');
        is(row_count($reply), 0, 'show, click on row 61: zero rows');
    }
};

subtest 'SF-G6: a show without episodes - the text row of the play-all reply is not kept' => sub {
    my $acct = fresh_account();
    local $EP_OF{$acct} = [];
    my $reply = show($acct, 0, 25000);
    is(row_count($reply), 1, 'play-all request: exactly one row');
    is((rows($reply))[0]{type}, 'textarea', 'play-all request: the row is a text row');

    my $page = show($acct, 0, 50);
    cmp_ok($REQ{show} // 0, '>', 0, 'the page after it is answered by a fetch');
    is(ep_ident(shown($page, 0)), 'FOLLOW', 'the page after it has the follow row at row 0');
    is($page->{total}, 1, 'the page after it has total 1');
};

# ============================================================
# Review round 2, IN-02 and IN-03: a block or a click that fails
# ============================================================
# Only a listing from row 0 that fails drops the kept list. A later block or a click that had to
# be fetched and fails leaves it: the screen still shows the listing that list belongs to. A click
# whose fetch fails gets a row at the index it asked (LMS reads items->[n - offset]) that holds
# the text row, so the level the click opens shows the text.

# the two ways a fetch fails: every request, or every request after the first page
my @FAIL_FORMS = ([ 'fails', { lib => 'rate_limited' }, {} ], [ 'is cut short on page 2', {}, { lib => 1 } ]);

subtest 'LP-G13: a later block that fails does not drop the list its screen shows' => sub {
    for my $c (@FAIL_FORMS) {
        my ($what, $fail, $failAfter) = @$c;

        my $acct = fresh_account();
        playlists($acct, 0, 50);    # the listing on the screen: kept
        {
            local %FAIL       = %$fail;
            local %FAIL_AFTER = %$failAfter;
            playlists($acct, 500, 10);    # past the end of the kept list, so it is fetched
            cmp_ok($REQ{lib} // 0, '>', 0, "playlists, a block past the end that $what: it was fetched");
        }
        my $click = playlists($acct, 40, 1);
        is($REQ{lib} // 0, 0, "playlists, a block past the end that $what: the click after it needs no fetch");
        is(pl_ident(shown($click, 40)), pl_expect(40), "playlists, a block past the end that $what: the click gets E[40]");

        my $pacct = fresh_account();
        picker($pacct, 0, 200);
        {
            local %FAIL       = %$fail;
            local %FAIL_AFTER = %$failAfter;
            picker($pacct, 500, 10);
            cmp_ok($REQ{lib} // 0, '>', 0, "picker, a block past the end that $what: it was fetched");
        }
        is(pick($pacct, 40), pl_expect(40), "picker, a block past the end that $what: the pick after it is answered");
    }
};

subtest 'LP-G14: a click whose fetch fails gets a row at the index asked that opens to the text' => sub {
    for my $c ([ 'the fetch fails', { lib => 'rate_limited' }, {} ],
               [ 'page 2 fails and the row asked is past the cut', {}, { lib => 1 } ]) {
        my ($what, $fail, $failAfter) = @$c;
        my $acct = fresh_account();
        my $reply;
        {
            local %FAIL       = %$fail;
            local %FAIL_AFTER = %$failAfter;
            $reply = playlists($acct, 57, 1);
        }
        is($reply->{offset}, 57, "$what: the reply has its row at the index asked");
        my $row   = shown($reply, 57);
        my @inner = (ref $row eq 'HASH' && ref $row->{items} eq 'ARRAY') ? @{ $row->{items} } : ();
        is(scalar @inner, 1, "$what: the row LMS reads opens to one row");
        is(@inner ? $inner[0]{type} : undef, 'textarea', "$what: that row is a text row");
        is(@inner ? $inner[0]{name} : undef, 'PLUGIN_SPOTON_RATE_LIMITED', "$what: it names the rate limit");
        ok(ref $row eq 'HASH' && !exists $row->{url} && !exists $row->{play},
            "$what: the row LMS reads has no url and no play field");
    }

    my $reply;
    {
        local $FAIL_AFTER{lib} = 1;
        $reply = playlists(fresh_account(), 40, 1);
    }
    is(pl_ident(shown($reply, 40)), pl_expect(40), 'page 2 fails and the row asked is before the cut: the click gets E[40]');
};

# ============================================================
# Review round 2, WR-01: a pick that cannot be shown to mean one playlist writes nothing
# ============================================================
# The pick list lives PICK_LIST_TTL. Every reply with rows is noted for the player and the track
# of the request; a pick of row n is answered when every noted reply that showed row n to them had
# the playlist the kept list has there, and at least one did. Else the reply is one row at the
# index asked whose action replies PLUGIN_SPOTON_ADD_TO_PLAYLIST_ERROR; nothing is fetched.

subtest 'AP-7: a pick is answered for PICK_LIST_TTL after its listing, then refused' => sub {
    my $ttl = Plugins::SpotOn::Plugin::PICK_LIST_TTL();
    cmp_ok($ttl, '>', 120, 'the pick list lives longer than the 120 s of the play-all cache');

    my $acct = fresh_account();
    my $t0   = CORE::time();
    local $FAKE_NOW = $t0;
    my $page = picker($acct, 0, 200);
    local $LIB_OF{$acct} = lib_with_new();

    # another feed fetches in between: its eviction run leaves the pick list alone
    $FAKE_NOW = $t0 + 121;
    playlists(fresh_account(), 0, 50);

    $FAKE_NOW = $t0 + $ttl - 1;
    my $in = picker($acct, 57, 1);
    is($REQ{lib} // 0, 0, 'one second before the end: no fetch');
    is(pl_ident(shown($in, 57)), pl_ident(shown($page, 57)), 'one second before the end: the playlist the listing showed');

    $FAKE_NOW = $t0 + $ttl + 1;
    my $late = picker($acct, 57, 1);
    is($REQ{lib} // 0, 0, 'one second after the end: no fetch');
    is($late->{offset}, 57, 'one second after the end: the reply has its row at the index asked');
    is(pl_ident(shown($late, 57)), REFUSED, 'one second after the end: refused');
    is(refusal_text(shown($late, 57)), 'PLUGIN_SPOTON_ADD_TO_PLAYLIST_ERROR',
        'one second after the end: the action of the row replies the add-to-playlist error');
    ok(!exists((shown($late, 57) || {})->{passthrough}), 'one second after the end: the row carries no playlist');
};

subtest 'AP-8: both ages count - the kept list and what the screen was shown' => sub {
    my $ttl   = Plugins::SpotOn::Plugin::PICK_LIST_TTL();
    my $other = 'spotify:track:' . ('u' x 22);
    my $t0    = CORE::time();
    {
        my $acct = fresh_account();
        local $FAKE_NOW = $t0;
        picker($acct, 0, 50);     # the list is kept at t0
        $FAKE_NOW = $t0 + 1000;
        picker($acct, 50, 50);    # a later block from it: the screen was shown rows at t0 + 1000
        is($REQ{lib} // 0, 0, 'the later block is read from the kept list');
        $FAKE_NOW = $t0 + $ttl + 1;
        is(pick($acct, 57), REFUSED, 'the kept list is older than the lifetime: refused');
    }
    {
        my $acct = fresh_account();
        local $FAKE_NOW = $t0;
        picker($acct, 0, 200);            # this screen was shown its rows at t0
        $FAKE_NOW = $t0 + 1000;
        picker($acct, 0, 200, $other);    # the picker of another track: the kept list is from t0 + 1000
        $FAKE_NOW = $t0 + $ttl + 1;
        is(pick($acct, 57), REFUSED, 'the screen was shown its rows longer ago than the lifetime: refused');
        is(pick($acct, 57, $other), pl_expect(57), 'the picker listed later: its pick is answered');
    }
};

subtest 'AP-9: the same picker listed twice with different lists - a row both showed alike is answered, a row that differs is refused' => sub {
    my $acct = fresh_account();
    picker($acct, 0, 200);
    # a playlist appears at raw index 80, row 77 of the list shown: the rows above it keep their playlist
    local $LIB_OF{$acct} = [ @LIB[0 .. 79], $NEW_PL, @LIB[80 .. 119] ];
    my $second = picker($acct, 0, 200);
    is(pl_ident(shown($second, 77)), new_ident(), 'second listing: the new playlist is at row 77');
    is(pl_ident(shown($second, 90)), pl_expect(89), 'second listing: row 90 is E[89]');

    is(pick($acct, 40), pl_expect(40), 'row 40, the same playlist in both listings: answered');
    is(pick($acct, 90), REFUSED, 'row 90, another playlist in the second listing: refused');
};

subtest 'AP-10: the picker of another track or on another player neither disturbs a pick nor lends its listing' => sub {
    my $other = 'spotify:track:' . ('u' x 22);
    my ($p1, $p2) = ('aa:aa:aa:00:00:01', 'aa:aa:aa:00:00:02');
    for my $c ([ 'another track', $other, $p1 ], [ 'another player', $TRACK_URI, $p2 ]) {
        my ($what, $track2, $player2) = @$c;

        # the library changes between the two listings: screen two replaces the kept list
        my $acct = fresh_account();
        my $pageA = picker($acct, 0, 200, $TRACK_URI, $p1);
        local $LIB_OF{$acct} = lib_with_new();
        my $pageB = picker($acct, 0, 200, $track2, $player2);
        my $pickA = picker($acct, 57, 1, $TRACK_URI, $p1);
        is($REQ{lib} // 0, 0, "$what, changed library: the pick of screen one needs no fetch");
        is(pl_ident(shown($pickA, 57)), REFUSED,
            "$what, changed library: the pick of screen one is refused, the kept list has another playlist at its row");
        is(pick($acct, 57, $track2, $player2), pl_ident(shown($pageB, 57)),
            "$what, changed library: the pick of screen two gets the playlist its listing showed");

        # the same library in both listings: both screens pick what they showed
        my $same = fresh_account();
        picker($same, 0, 200, $TRACK_URI, $p1);
        picker($same, 0, 200, $track2, $player2);
        is(pick($same, 57, $TRACK_URI, $p1), pl_expect(57), "$what, same library: the pick of screen one is answered");
        is(pick($same, 57, $track2, $player2), pl_expect(57), "$what, same library: the pick of screen two is answered");

        # a screen that listed nothing cannot pick from the listing of the other
        my $lone = fresh_account();
        picker($lone, 0, 200, $TRACK_URI, $p1);
        is(pick($lone, 57, $track2, $player2), REFUSED, "$what: a pick without a listing of its own is refused");
    }
};

subtest 'AP-11: a pick of a row no reply showed is refused' => sub {
    my $acct = fresh_account();
    picker($acct, 0, 50);    # rows 0 .. 49 of 116 are on the screen
    is(pick($acct, 40), pl_expect(40), 'row 40, in the block shown: answered');
    is(pick($acct, 57), REFUSED, 'row 57, in no block shown: refused');

    picker($acct, 0, 50);
    picker($acct, 50, 50);
    is($REQ{lib} // 0, 0, 'opened again, the later block is read from the kept list');
    is(pick($acct, 57), pl_expect(57), 'row 57 after its block was shown: answered');
};

# Review 3, WR-01: a control client without feedMode is handed less than the feed replies. Of a
# later block the 10 rows before the client's index are on its screen from the block before, so
# the reply must not be noted as having shown them.
subtest 'AP-12: control client - a later block is noted from the row the client is handed' => sub {
    # no library change: every row a block handed is answered, a row no block handed is refused
    {
        my $acct   = fresh_account();
        my %screen = (%{ control_block($acct, 0, 20) }, %{ control_block($acct, 20, 20) });
        is(scalar keys %screen, 40, 'two blocks hand the client the rows 0 .. 39');
        my @bad;
        for my $n (0, 9, 10, 19, 20, 29, 30, 39) {
            my $got = pick($acct, $n);
            push @bad, "row $n: screen $screen{$n}, pick $got" unless $got eq $screen{$n};
        }
        none_bad(\@bad, 'a pick of a row a block handed gets the row on the screen');
        is(pick($acct, 40), REFUSED, 'row 40, handed by no block: refused');
    }

    # The list is open for longer than the lifetime, a playlist was created meanwhile, the client
    # scrolls on: block 1 comes from the new list, the screen holds rows 0 .. 19 from the old one.
    my $t0 = CORE::time();
    for my $n (12, 15, 19, 25) {
        my $acct = fresh_account();
        local $FAKE_NOW = $t0;
        my %screen = %{ control_block($acct, 0, 20) };
        local $LIB_OF{$acct} = lib_with_new();
        $FAKE_NOW = $t0 + Plugins::SpotOn::Plugin::PICK_LIST_TTL() + 1;
        %screen = (%screen, %{ control_block($acct, 20, 20) });
        cmp_ok($REQ{lib} // 0, '>', 0, "row $n: block 1 is fetched, the kept list has run out");
        $FAKE_NOW++;
        my $got = pick($acct, $n);
        if ($n < 20) {
            ok($got eq REFUSED || $got eq $screen{$n},
                "row $n, on the screen from block 0: refused or the row on the screen ($screen{$n}), got $got");
        }
        else {
            is($got, $screen{$n}, "row $n, handed with block 1: the row on the screen");
        }
    }
};

# Review 3, WR-02: after a refusal no pick on the list still on the screen can work. The reply of
# the refusing action leads out of the picker, with the value the reply of a successful add has.
# LMS puts nextWindow on the go action of the row; a row with a type of text or textarea gets no
# action, so the row has no type.
subtest 'AP-13: the reply of a refused pick leads out of the picker' => sub {
    my $acct = fresh_account();
    my $row  = shown(picker($acct, 57, 1), 57);    # nothing was listed: the pick is refused
    ok(is_refusal($row), 'a pick without a listing gets the refusing row') or return;

    my $writes = 0;
    no warnings qw(redefine once);
    local *Plugins::SpotOn::API::SpClient::addToPlaylist = sub { $writes++; $_[-1]->({}, undef) };
    my @replies;
    $row->{url}->(undef, sub { push @replies, $_[0] }, {}, @{ $row->{passthrough} || [] });
    is(scalar @replies, 1, 'the refusing action answers once');
    is($writes, 0, 'it writes nothing');
    my $items = ref $replies[0] eq 'HASH' ? $replies[0]{items} : undef;
    is(ref $items eq 'ARRAY' ? scalar @$items : -1, 1, 'its reply has one row') or return;
    my $r = $items->[0];
    is($r->{name}, 'PLUGIN_SPOTON_ADD_TO_PLAYLIST_ERROR', 'the row is the add-to-playlist error text');
    is($r->{nextWindow}, 'grandparent', 'the row carries nextWindow grandparent: selecting it closes the reply and the picker');
    ok(!exists $r->{type}, 'the row has no type, so LMS gives it the action that carries nextWindow');
    ok(!exists $r->{url} && !exists $r->{items}, 'the row opens nothing');
};

# ============================================================
# Review round 1, WR-05: a kept list belongs to one account
# ============================================================
# The kept-list keys carry the account. Account two has another library (@OTHER) or asks for its
# own follow row; a key without the account would answer it from the list account one keeps.

subtest 'LP-G10: the kept playlists of one account are not served to another account' => sub {
    for my $qty (50, 25000) {    # the paged form and the play-all form keep under the same key
        my ($one, $two) = (fresh_account(), fresh_account());
        local $LIB_OF{$two} = \@OTHER;
        playlists($one, 0, $qty);    # account one keeps its list
        my $click = playlists($two, 57, 1);
        is(pl_ident(shown($click, 57)), other_ident(57), form(0, $qty) . ' kept by account one: account two gets its own row 57');
        is($click->{total}, 80, form(0, $qty) . ' kept by account one: account two gets its own total');
    }
};

subtest 'AP-G5: add to playlist - the kept list of one account is not served to another account' => sub {
    my ($one, $two) = (fresh_account(), fresh_account());
    local $LIB_OF{$two} = \@OTHER;
    picker($one, 0, 200);    # account one keeps the list its picker showed
    is(pick($two, 57), REFUSED, 'account two, nothing listed: its pick is refused, not answered from the list of account one');
    picker($two, 0, 200);    # account two keeps its own
    my $pick = picker($one, 57, 1);
    is(pl_ident(shown($pick, 57)), pl_expect(57), 'account one picks its own row 57');
    is($pick->{total}, 116, 'account one gets its own total');
    $pick = picker($two, 57, 1);
    my $row = shown($pick, 57);
    is(pl_ident($row), other_ident(57), 'account two picks its own row 57');
    is($pick->{total}, 80, 'account two gets its own total');
    my $pt = (ref $row eq 'HASH' && ref $row->{passthrough} eq 'ARRAY') ? $row->{passthrough}[0] : {};
    is($pt->{accountId}, $two, 'the row carries the asking account');
};

subtest 'SF-G5: the kept episode list of one account is not served to another account' => sub {
    my ($one, $two) = (fresh_account(), fresh_account());
    show($one, 0, undef);    # account one keeps the play-all list, its follow row at row 0
    my $row = shown(show($two, 0, 1), 0);
    cmp_ok($REQ{show} // 0, '>', 0, 'account two is answered by a fetch');
    is(ep_ident($row), 'FOLLOW', 'row 0 of account two is the follow row');
    my $pt = (ref $row eq 'HASH' && ref $row->{passthrough} eq 'ARRAY') ? $row->{passthrough}[0] : {};
    is($pt->{accountId}, $two, 'the follow row carries the asking account');
};

done_testing();
