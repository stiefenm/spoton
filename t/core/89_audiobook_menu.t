#!/usr/bin/perl
use strict;
use warnings;
# t/core/89_audiobook_menu.t -- 99-01, FEAT-01: the way from "Neue Suche" into an audiobook. The
# overview lists a section for audiobooks, a book row opens the chapter list, and every chapter row
# plays spoton://episode:<id>. Plugin, SpClient and Pathfinder are the REAL modules; only
# Pathfinder->query is stubbed and answers by operation name from real reply shapes
# (t/fixtures/pathfinder/99-audiobooks-search.json and 79-71-podcasts.json). Shared stubs: the
# t/core/75_search_replay.t set, with a Slim::Utils::Timers stub that queues every timer
# (_fetchPages hands a further page to a timer when a page was answered inside the call).
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use Cwd qw(abs_path);
use Digest::MD5 ();
use JSON::PP ();
use Storable ();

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
    if (exists \$_ns_store{ \$self->{_ns} }) {
        \$_ns_store{ \$self->{_ns} }{\$key} = \$val;
        return;
    }
    \$_store{ \$self->{_ns} }{\$key} = \$val;
}

sub client {
    my (\$self, \$client) = \@_;
    my \$client_id = ref \$client ? \$client->id : (\$client // 'default');
    return bless { _ns => \$self->{_ns} . '_client_' . \$client_id }, 'Slim::Utils::Prefs';
}

sub setChange { }
sub AUTOLOAD  { }
1;
END

write_stub($stub_dir, 'Slim::Utils::Cache', <<'END');
package Slim::Utils::Cache;
use Storable ();
our (%_store, %_ttl);
sub new    { bless {}, shift }
sub get    { my $v = $_store{$_[1]}; ref $v ? Storable::dclone($v) : $v }
sub set    { $_store{$_[1]} = ref $_[2] ? Storable::dclone($_[2]) : $_[2]; $_ttl{$_[1]} = $_[3]; 1 }
sub remove { delete $_store{$_[1]} }
sub clear  { %_store = (); %_ttl = () }
1;
END

# 99-03: what ProtocolHandler loads, and a DaemonManager that counts the backend lookups of getNextTrack
write_stub($stub_dir, 'Slim::Utils::Versions', <<'END');
package Slim::Utils::Versions;
sub compareVersions { 0 }
1;
END

write_stub($stub_dir, 'Slim::Utils::Network', <<'END');
package Slim::Utils::Network;
sub serverAddr { '127.0.0.1' }
1;
END

write_stub($stub_dir, 'Slim::Formats::RemoteStream', <<'END');
package Slim::Formats::RemoteStream;
sub new { bless {}, shift }
1;
END

write_stub($stub_dir, 'Plugins::SpotOn::Unified::DaemonManager', <<'END');
package Plugins::SpotOn::Unified::DaemonManager;
our $backend_lookups = 0;
sub backendFor { $backend_lookups++; return undef }
1;
END

write_stub($stub_dir, 'Slim::Utils::Timers', <<'END');
package Slim::Utils::Timers;
our @queue;
sub setTimer   { push @queue, [ @_ ] }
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

write_stub($stub_dir, 'JSON::XS::VersionOneAndTwo', <<'END');
package JSON::XS::VersionOneAndTwo;
use parent 'Exporter';
our @EXPORT = qw(from_json to_json);
use JSON::PP ();
sub from_json { JSON::PP::decode_json($_[0]) }
sub to_json   { JSON::PP::encode_json($_[0]) }
1;
END

# SpClient imports uri_escape_utf8; URI is not a core module and the test runs without the LMS tree
write_stub($stub_dir, 'URI::Escape', <<'END');
package URI::Escape;
use parent 'Exporter';
our @EXPORT_OK = qw(uri_escape uri_escape_utf8);
sub uri_escape      { $_[0] }
sub uri_escape_utf8 { $_[0] }
1;
END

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

require Plugins::SpotOn::Plugin;
require Plugins::SpotOn::API::SpClient;     # the REAL facade (search, getShow, getShowEpisodes)
require Plugins::SpotOn::API::Pathfinder;   # the REAL mappers and section handling
require Plugins::SpotOn::ProtocolHandler;   # 99-03: the REAL getNextTrack

my $prefs = Slim::Utils::Prefs::preferences('plugin.spoton');
$prefs->init({ recentSearches => [] });

{
    package MockClient;
    use overload '""' => sub { ${$_[0]} };
    sub new { my ($cls, $id) = @_; $id //= 'player1'; bless \$id, $cls }
    sub id  { ${$_[0]} }
    sub can { 0 }
    sub playingSong { return undef }
}

# ------------------------------------------------------------------------------------------------
# Fixtures and the Pathfinder server: query() answers by operation name, pages by offset/limit
# ------------------------------------------------------------------------------------------------
sub fixture {
    my $f = "$project_dir/t/fixtures/pathfinder/$_[0]";
    open(my $fh, '<:raw', $f) or BAIL_OUT("cannot read fixture $f: $!");
    local $/;
    return JSON::PP->new->utf8->decode(<$fh>);
}

my $FX99 = fixture('99-audiobooks-search.json');
my $FX71 = fixture('79-71-podcasts.json');
my $BOOKS = $FX99->{data}{searchV2}{audiobooks};

# the sections of the overview besides the audiobooks one: one synthetic item each
my %OTHER = (
    tracksV2  => [ { item => { data => { __typename => 'Track', uri => 'spotify:track:T1', name => 'Track One', artists => { items => [] }, albumOfTrack => { uri => 'spotify:album:L1', name => 'L' } } } } ],
    albumsV2  => [ { data => { __typename => 'Album', uri => 'spotify:album:A1', name => 'Album One', artists => { items => [] } } } ],
    artists   => [ { data => { __typename => 'Artist', uri => 'spotify:artist:R1', profile => { name => 'Artist One' } } } ],
    playlists => [ { data => { __typename => 'Playlist', uri => 'spotify:playlist:P1', name => 'List One' } } ],
);

my @calls;          # { op, vars }
my %BOOK_SERVER;    # items / total of the audiobooks section (default: the fixture)
my %CHAPTERS;       # items / total / pageCap of the chapter list (default: the 79-71 chapters)

sub reset_server {
    %BOOK_SERVER = (items => $BOOKS->{items}, total => $BOOKS->{totalCount});
    my $page = $FX71->{chapters}{data}{podcastUnionV2}{chaptersV2};
    %CHAPTERS = (items => $page->{items}, total => $page->{totalCount}, pageCap => 50);
    @calls = ();
    return;
}

sub page_of {
    my ($list, $offset, $limit) = @_;
    my $hi = $offset + $limit - 1;
    $hi = $#$list if $hi > $#$list;
    return $offset <= $hi ? [ @$list[ $offset .. $hi ] ] : [];
}

my %ANSWER = (
    searchDesktop => sub {
        my ($vars) = @_;
        my %v2;
        for my $sect (keys %OTHER) {
            $v2{$sect} = { totalCount => 1, items => page_of($OTHER{$sect}, $vars->{offset}, $vars->{limit}) };
        }
        $v2{audiobooks} = {
            totalCount => $BOOK_SERVER{total},
            items      => page_of($BOOK_SERVER{items}, $vars->{offset}, $vars->{limit}),
        };
        return { data => { searchV2 => \%v2 } };
    },
    # the per-type op of the books (99-02): the same section, on its own
    searchAudiobooks => sub {
        my ($vars) = @_;
        return { data => { searchV2 => { audiobooks => {
            totalCount => $BOOK_SERVER{total},
            items      => page_of($BOOK_SERVER{items}, $vars->{offset}, $vars->{limit}),
        } } } };
    },
    queryShowMetadataV2 => sub { return Storable::dclone($FX71->{show_audiobook}) },
    queryBookChapters   => sub {
        my ($vars) = @_;
        my $limit = $vars->{limit} < $CHAPTERS{pageCap} ? $vars->{limit} : $CHAPTERS{pageCap};
        return { data => { podcastUnionV2 => { __typename => 'Audiobook', chaptersV2 => {
            totalCount => $CHAPTERS{total},
            items      => page_of($CHAPTERS{items}, $vars->{offset}, $limit),
        } } } };
    },
);

{
    no warnings qw(redefine once);
    # The Strings stub returns the last argument (the count for N_RESULTS, else the key); the two
    # duration strings are sprintf formats in the real string file
    *Plugins::SpotOn::Plugin::cstring = sub {
        my (undef, $key) = @_;
        return "$key %d %d" if $key eq 'PLUGIN_SPOTON_DURATION_HM';
        return "$key %d"    if $key eq 'PLUGIN_SPOTON_DURATION_M';
        return $_[-1];
    };
    *Plugins::SpotOn::API::Pathfinder::query = sub {
        my ($class, $acct, $op, $vars, $cb) = @_;
        push @calls, { op => $op, vars => { %$vars } };
        my $answer = $ANSWER{$op} or return $cb->(undef, { error => 'op_missing' });
        $cb->($answer->($vars));
    };
    *Plugins::SpotOn::API::SpClient::_hasLogin5Creds = sub { return 1 };
}

my $accountSeq = 0;
sub fresh_client {
    my $n = ++$accountSeq;
    my $client = MockClient->new("player$n");
    $prefs->client($client)->set('activeAccount', sprintf('acct-%04d', $n));
    return $client;
}

sub run_timers {
    my $steps = 0;
    while (my $t = shift @Slim::Utils::Timers::queue) {
        my ($obj, $when, $cb, @args) = @$t;
        $cb->($obj, @args);
        die "run_timers: more than 1000 steps" if ++$steps > 1000;
    }
    return;
}

# feed($what, $code): runs one feed call to its end. A feed that dies or does not answer is a failed
# test with an empty reply, so every cell still reaches its end.
sub feed {
    my ($what, $code) = @_;
    my @replies;
    @Slim::Utils::Timers::queue = ();
    unless (eval { $code->(sub { push @replies, $_[0] }); run_timers(); 1 }) {
        fail("$what: the feed call died: $@");
    }
    fail("$what: the feed answered " . scalar(@replies) . ' times') if @replies != 1;
    return $replies[0] || { items => [] };
}

sub items_of { return @{ $_[0]->{items} || [] } }

# ============================================================
# T1: search fixture -> section -> book row -> chapter list -> playable chapter URL
# ============================================================
{
    reset_server();
    my ($result, $err);
    Plugins::SpotOn::API::Pathfinder->search('acct-t1', { q => 'miles', type => 'audiobook', limit => 10 },
        sub { ($result, $err) = @_ });
    my $sect = ($result && $result->{audiobooks}) || {};
    my @items = @{ $sect->{items} || [] };
    my $first = $items[0] || {};
    is(join('|', $sect->{total} // 'none', scalar @items), '264|4',
        '99-01 T1 parse: type audiobook answers the audiobooks section with total 264 and 4 items');
    is_deeply(
        [ $first->{id}, $first->{name}, [ map { $_->{name} } @{ $first->{authors} || [] } ], (@{ $first->{images} || [] } ? 1 : 0) ],
        [ '6b97c5DkcWC0AULVWzJOIK', 'Miles', [ 'Miles Davis' ], 1 ],
        '99-01 T1 parse: the first book has id, title, author list and images');
}

{
    reset_server();
    my $client = fresh_client();
    my $reply = feed('overview', sub { Plugins::SpotOn::Plugin::_searchFeed($client, $_[0], { search => 'miles' }) });
    my @searches = grep { $_->{op} =~ /^search/ } @calls;
    is(join('|', scalar @searches, ($searches[0] || {})->{op} // 'none'), '1|searchDesktop',
        '99-01 T1 overview: one searchDesktop request for the whole overview');

    my @types;
    {
        no warnings 'redefine';
        my $orig = \&Plugins::SpotOn::API::SpClient::search;
        local *Plugins::SpotOn::API::SpClient::search = sub { push @types, $_[2]{type}; goto &$orig };
        feed('overview types', sub { Plugins::SpotOn::Plugin::_searchFeed(fresh_client(), $_[0], { search => 'miles davis' }) });
    }
    is_deeply(\@types, [ 'track,album,artist,playlist,audiobook' ],
        '99-01 T1 overview: the one search call names the five types, audiobook last');

    my @names = map { $_->{name} // '' } items_of($reply);
    is_deeply(
        [ grep { /\APLUGIN_SPOTON_(?:TRACKS|ALBUMS|ARTISTS|PLAYLISTS|AUDIOBOOKS)\z/ } @names ],
        [ map { "PLUGIN_SPOTON_$_" } qw(TRACKS ALBUMS ARTISTS PLAYLISTS AUDIOBOOKS) ],
        '99-01 T1 overview: the audiobook section follows Tracks, Albums, Artists and Playlists');
    my ($section) = grep { ($_->{name} // '') eq 'PLUGIN_SPOTON_AUDIOBOOKS' } items_of($reply);
    is($section ? $section->{line2} : 'no section', 264, '99-01 T1 overview: the section line carries the total');
}

{
    reset_server();
    my $client = fresh_client();
    my $overview = feed('overview', sub { Plugins::SpotOn::Plugin::_searchFeed($client, $_[0], { search => 'miles' }) });
    my ($section) = grep { ($_->{name} // '') eq 'PLUGIN_SPOTON_AUDIOBOOKS' } items_of($overview);
    my $pt = $section ? $section->{passthrough}[0] : { query => 'miles', type => 'audiobook' };
    my $list = feed('book list', sub {
        Plugins::SpotOn::Plugin::_searchTypeFeed($client, $_[0], { index => 0, quantity => 4 }, $pt);
    });
    my $row = (items_of($list))[0] || {};
    is_deeply(
        [ map { $row->{$_} // 'none' } qw(name line2 type favorites_url) ],
        [ 'Miles', 'Miles Davis', 'playlist', 'spoton://show:6b97c5DkcWC0AULVWzJOIK' ],
        '99-01 T1 row: title, author as second line, playlist type and favourite URL');
    ok(ref $row->{url} eq 'CODE' && $row->{url} == \&Plugins::SpotOn::Plugin::_showFeed,
        '99-01 T1 row: the book row opens _showFeed');
    ok(!exists $row->{play} && !exists $row->{itemActions}, '99-01 T1 row: no play URL and no radio action on a book row');

    @calls = ();
    my $chapters = ref $row->{url} eq 'CODE'
        ? feed('chapter list', sub {
            $row->{url}->($client, $_[0], { index => 0, quantity => 200 }, @{ $row->{passthrough} });
          })
        : { items => [] };
    my @rows = items_of($chapters);
    my @audio = grep { ($_->{type} // '') eq 'audio' } @rows;
    my $follow = $rows[0] || {};
    ok(ref $follow->{url} eq 'CODE' && $follow->{url} == \&Plugins::SpotOn::Plugin::SpotOnManageFollow,
        '99-01 T1 chapters: the follow row comes first');
    is(scalar @audio, 3, '99-01 T1 chapters: three audio rows');
    is(scalar(grep { ($_->{url} // '') =~ m{\Aspoton://episode:[A-Za-z0-9]{22}\z} } @audio), 3,
        '99-01 T1 chapters: every chapter row plays spoton://episode:<id>');
    my %ops = map { $_->{op} => 1 } @calls;
    ok($ops{queryBookChapters} && !$ops{queryPodcastEpisodes},
        '99-01 T1 chapters: the list is read with queryBookChapters');
}

# ============================================================
# T2: slots, empty and capped totals, degraded mode, page boundary
# ============================================================

# rawBook($n): one synthetic entry of the audiobooks section
sub rawBook {
    my ($n) = @_;
    return { __typename => 'AudiobookResponseWrapper', data => { __typename => 'Audiobook',
        uri => "spotify:show:B$n", name => "Book $n", authorsV2 => [ { name => "Author $n" } ] } };
}

sub book_server {
    my (@items) = @_;
    %BOOK_SERVER = (items => \@items, total => scalar @items);
    return;
}

# drill(\%client_or_undef, $index, $quantity): the audiobooks drill-down reply for a query of its own
sub drill {
    my ($client, $index, $qty) = @_;
    return feed('drill-down', sub {
        Plugins::SpotOn::Plugin::_searchTypeFeed($client, $_[0], { index => $index, quantity => $qty },
            { query => 'edges', type => 'audiobook' });
    });
}

sub row_names {
    return map { $_->{ignore} ? '(ignore)' : ($_->{name} // '') } items_of($_[0]);
}

sub audiobook_section {
    my ($client, $what) = @_;
    my $reply = feed($what, sub { Plugins::SpotOn::Plugin::_searchFeed($client, $_[0], { search => 'edges' }) });
    my ($section) = grep { ($_->{name} // '') eq 'PLUGIN_SPOTON_AUDIOBOOKS' } items_of($reply);
    return ($section, $reply);
}

{
    reset_server();
    book_server(rawBook(0), { data => { __typename => 'GenericError' } }, map { rawBook($_) } 2 .. 4);
    my $result;
    Plugins::SpotOn::API::Pathfinder->search('acct-slot', { q => 'edges', type => 'audiobook', limit => 10 },
        sub { ($result) = @_ });
    my @items = @{ ($result && $result->{audiobooks}{items}) || [] };
    is(scalar @items, 5, '99-01 T2 slot: an unmappable audiobook entry keeps five entries of five');
    is_deeply($items[1], {}, '99-01 T2 slot: the unmappable entry at position 1 is a nameless slot');

    my $list = drill(fresh_client(), 0, 5);
    is_deeply([ (row_names($list))[ 0 .. 2 ] ], [ 'Book 0', '(ignore)', 'Book 2' ],
        '99-01 T2 slot: the drill-down shows an ignore row at index 1, the next book stays at index 2');
}

{
    reset_server();
    my $result;
    Plugins::SpotOn::API::Pathfinder->search('acct-op', { q => 'edges', type => 'audiobook', limit => 7, offset => 20 },
        sub { ($result) = @_ });
    is(join('|', map { "$_->{op}:$_->{vars}{offset}:$_->{vars}{limit}" } @calls), 'searchAudiobooks:20:7',
        '99-01 T2 op: type audiobook alone pages searchAudiobooks with the requested offset and limit');
}

{
    reset_server();
    $BOOK_SERVER{total} = 5000;
    my ($section) = audiobook_section(fresh_client(), 'capped overview');
    is($section ? $section->{line2} : 'no section', 1000, '99-01 T2 cap: the section line carries at most 1000');

    reset_server();
    $BOOK_SERVER{total} = 5000;
    is(drill(fresh_client(), 0, 4)->{total}, 1000, '99-01 T2 cap: the drill-down total is at most 1000');

    reset_server();
    book_server();
    my ($none, $reply) = audiobook_section(fresh_client(), 'overview without books');
    my @names = map { $_->{name} // '' } items_of($reply);
    ok(!$none && (grep { $_ eq 'PLUGIN_SPOTON_PLAYLISTS' } @names),
        '99-01 T2 empty: total 0 gives no audiobook section, the other sections stay');
}

{
    reset_server();
    local $ANSWER{searchDesktop};    # no answer: the query stub reports op_missing
    no warnings qw(redefine once);
    local *Plugins::SpotOn::API::SpClient::_searchContextTracks = sub {
        my ($class, $acct, $query, $offset, $limit, $cb) = @_;
        $cb->({ items => [ { id => 'T1', uri => 'spotify:track:T1', name => 'Track One', artists => [] } ], total => 1 });
    };
    my ($section, $reply) = audiobook_section(fresh_client(), 'degraded overview');
    my @names = map { $_->{name} // '' } items_of($reply);
    ok(!$section && (grep { $_ eq 'PLUGIN_SPOTON_SEARCH_LIMITED' } @names),
        '99-01 T2 degraded: the limited overview lists no audiobook section');
}

{
    reset_server();
    book_server();
    my $list = drill(fresh_client(), 0, 10);
    is_deeply([ row_names($list) ], [ 'PLUGIN_SPOTON_NO_RESULTS' ],
        '99-01 T2 empty: an empty drill-down is one "no results" row');
}

{
    reset_server();
    book_server(map { rawBook($_) } 0 .. 14);
    no warnings qw(redefine once);
    local *Plugins::SpotOn::API::SpClient::pageLimit = sub { return 10 };
    my $client = fresh_client();
    my @rows = (row_names(drill($client, 0, 10)), row_names(drill($client, 10, 10)));
    is_deeply(\@rows, [ map { "Book $_" } 0 .. 14 ],
        '99-01 T2 page: rows continue across the page boundary without gap or duplicate');
    is_deeply([ map { $_->{vars}{offset} } @calls ], [ 0, 10 ], '99-01 T2 page: one request per page');
}

{
    reset_server();
    %CHAPTERS = (items => [], total => 0, pageCap => 50);
    my $client = fresh_client();
    my $list = feed('book without chapters', sub {
        Plugins::SpotOn::Plugin::_showFeed($client, $_[0], { index => 0, quantity => 200 },
            { showId => '01DbzJA9caChG3VDgVmnFc', showName => 'Empty' });
    });
    is(join('|', scalar(items_of($list)), $list->{total} // 'none', (items_of($list))[0]{name} // ''),
        '1|1|PLUGIN_SPOTON_MANAGE_FOLLOW',
        '99-01 T2 empty: a book without chapters shows the follow row only, as a show does');
}

# ============================================================
# T3 (D-06): play-all and add of a book -- page order from chapter 1, the queue limit for an add or
# insert only, and a list cut at that limit never enters the play-all cache. Row numbering is the one
# of _showFeed: the follow row (an ignore row in the play-all reply) at row 0, chapter k at row k + 1.
# ============================================================

my $server_prefs = Slim::Utils::Prefs::preferences('server');

sub chapter_id { return sprintf('ch%020d', $_[0]) }    # 22 base62 characters

# book_of($n, $pageCap): a book of $n chapters built from the first real chapter entry
sub book_of {
    my ($n, $pageCap) = @_;
    my $template = $FX71->{chapters}{data}{podcastUnionV2}{chaptersV2}{items}[0];
    my @items = map {
        my $it  = Storable::dclone($template);
        my $uri = 'spotify:episode:' . chapter_id($_);
        $it->{entity}{_uri}       = $uri;
        $it->{entity}{data}{uri}  = $uri;
        $it->{entity}{data}{name} = "Track $_";
        $it;
    } 1 .. $n;
    %CHAPTERS = (items => \@items, total => $n, pageCap => $pageCap);
    return;
}

sub book_feed {
    my ($client, $args) = @_;
    return feed('book', sub {
        Plugins::SpotOn::Plugin::_showFeed($client, $_[0], $args,
            { showId => '01DbzJA9caChG3VDgVmnFc', showName => 'Book' });
    });
}

# control($method): the args LMS passes for a playlist command of a control client (no index, no quantity)
sub control { return { isControl => 1, params => { (defined $_[0] ? (_method => $_[0]) : ()) } } }

# chapter_rows($reply): one word per row: ignore, follow or the chapter's play URL
sub chapter_rows {
    return map {
          $_->{ignore}                                                            ? 'ignore'
        : ref $_->{url} eq 'CODE' && $_->{url} == \&Plugins::SpotOn::Plugin::SpotOnManageFollow ? 'follow'
        :                                                                           ($_->{url} // '')
    } items_of($_[0]);
}

sub expected_rows { my ($first, $n) = @_; return [ $first, map { 'spoton://episode:' . chapter_id($_) } 1 .. $n ] }

sub chapter_requests { return scalar grep { $_->{op} eq 'queryBookChapters' } @calls }

{
    reset_server();
    book_of(16, 10);
    $server_prefs->set('maxPlaylistLength', 0);
    my $reply = book_feed(fresh_client(), {});
    is_deeply([ chapter_rows($reply) ], expected_rows('ignore', 16),
        '99-01 T3 order: play-all lists an ignore row, then the 16 chapters in the order of the two pages');
    is_deeply([ map { $_->{vars}{offset} } grep { $_->{op} eq 'queryBookChapters' } @calls ], [ 0, 10 ],
        '99-01 T3 order: the two pages are read from offset 0');
}

for my $method (qw(add insert)) {
    reset_server();
    book_of(16, 50);
    $server_prefs->set('maxPlaylistLength', 10);
    my $client = fresh_client();
    my $reply = book_feed($client, control($method));
    is_deeply([ chapter_rows($reply) ], expected_rows('ignore', 10),
        "99-01 T3 cap: $method from a control client queues the first 10 chapters, numbered as ever");

    @calls = ();
    my $browse = book_feed($client, { index => 0, quantity => 200 });
    is_deeply([ (chapter_requests() ? 'fetched' : 'from the cache'), [ chapter_rows($browse) ] ],
        [ 'fetched', expected_rows('follow', 16) ],
        "99-01 T3 cache: after a capped $method the next browse reads the book again, all 16 chapters");
}

for my $limit (16, 17) {
    reset_server();
    book_of(16, 50);
    $server_prefs->set('maxPlaylistLength', $limit);
    my $client = fresh_client();
    my $reply = book_feed($client, control('add'));
    is_deeply([ chapter_rows($reply) ], expected_rows('ignore', 16),
        "99-01 T3 whole: add with a queue limit of $limit takes all 16 chapters");

    @calls = ();
    book_feed($client, { index => 0, quantity => 200 });
    is(chapter_requests(), 0, "99-01 T3 whole: with a limit of $limit the complete list is kept");
}

{
    reset_server();
    book_of(16, 50);
    $server_prefs->set('maxPlaylistLength', 10);
    for my $method ('play', undef) {
        my $reply = book_feed(fresh_client(), control($method));
        is_deeply([ chapter_rows($reply) ], expected_rows('ignore', 16),
            '99-01 T3 play: ' . ($method // 'no method') . ' is never capped');
    }
    $server_prefs->set('maxPlaylistLength', 0);
}

# ============================================================
# 99-02 T1 (D-02, D-03, D-05): Bibliothek -> Hörbücher over the saved-shows set, partitioned by show kind.
# The saved set is served at SpClient::_collectionAll; kind and name come through getShow and the real
# Pathfinder mapper over the 79-71 show records.
# ============================================================

my $PODCAST_URI = 'spotify:show:1SzqOFS7bQ61WHixnftnYH';
my $BOOK_URI    = 'spotify:show:01DbzJA9caChG3VDgVmnFc';
my $BOOK_TITLE  = $FX71->{show_audiobook}{data}{podcastUnionV2}{name};
my $POD_TITLE   = $FX71->{show_podcast}{data}{podcastUnionV2}{name};

my @SAVED;       # the collection entries of the saved-shows set, newest first
my %SAVED_BY;    # accountId => entries, for an account with a set of its own
my $SAVED_ERR;   # an error the collection read answers with
{
    no warnings qw(redefine once);
    *Plugins::SpotOn::API::SpClient::_collectionAll = sub {
        my ($class, $acct, $set, $cb) = @_;
        return $cb->(undef, { %$SAVED_ERR }) if $SAVED_ERR;
        return $cb->([ map { +{%$_} } @{ $SAVED_BY{$acct} || \@SAVED } ], undef);
    };
}

# saved_set(@uris): a fresh server, an empty cache and that saved set
sub saved_set {
    my (@uris) = @_;
    reset_server();
    Slim::Utils::Cache->clear;
    undef $SAVED_ERR;
    %SAVED_BY = ();
    my $at = 1000;
    @SAVED = map { +{ uri => $_, added_at => $at-- } } @uris;
    return;
}

# show_answer($vars): the 79-71 record of the show the query asks for
sub show_answer {
    my ($vars) = @_;
    return Storable::dclone($vars->{uri} eq $BOOK_URI ? $FX71->{show_audiobook} : $FX71->{show_podcast});
}

# audiobooks_feed($client, $args): the reply of the fifth library entry
sub audiobooks_feed {
    my ($client, $args) = @_;
    my $lib = feed('library', sub { Plugins::SpotOn::Plugin::_libraryFeed($client, $_[0], {}) });
    my $entry = (items_of($lib))[4] || {};
    return { items => [] } unless ref $entry->{url} eq 'CODE';
    return feed('audiobooks', sub { $entry->{url}->($client, $_[0], $args) });
}

{
    local $ANSWER{queryShowMetadataV2} = \&show_answer;

    saved_set();
    my $client = fresh_client();
    my $lib = feed('library', sub { Plugins::SpotOn::Plugin::_libraryFeed($client, $_[0], {}) });
    my @entries = items_of($lib);
    my $fifth = $entries[4] || {};
    is(join('|', scalar @entries, $fifth->{name} // 'none', $fifth->{type} // 'none'), '5|PLUGIN_SPOTON_AUDIOBOOKS|link',
        '99-02 T1 entry: the library has a fifth entry Hoerbuecher of type link');
    ok(ref $fifth->{url} eq 'CODE' && $fifth->{url} == \&Plugins::SpotOn::Plugin::_savedAudiobooksFeed,
        '99-02 T1 entry: it opens _savedAudiobooksFeed');

    saved_set($PODCAST_URI, $BOOK_URI);
    $client = fresh_client();
    my $list = audiobooks_feed($client, { index => 0, quantity => 200 });
    my @rows = items_of($list);
    my $row = $rows[0] || {};
    is_deeply([ scalar @rows, $list->{total}, map { $row->{$_} // 'none' } qw(name line2 type) ],
        [ 1, 1, $BOOK_TITLE, 'Alexander Dragone', 'playlist' ],
        '99-02 T1 list: of a saved podcast and a saved book only the book is listed, with its author, total 1');

    my $chapters = ref $row->{url} eq 'CODE'
        ? feed('saved book chapters', sub {
            $row->{url}->($client, $_[0], { index => 0, quantity => 200 }, @{ $row->{passthrough} });
          })
        : { items => [] };
    my @chapterRows = items_of($chapters);
    my $follow = $chapterRows[0] || {};
    ok(ref $follow->{url} eq 'CODE' && $follow->{url} == \&Plugins::SpotOn::Plugin::SpotOnManageFollow,
        '99-02 T1 chapters: the opened book starts with the follow row');
    is(scalar(grep { ($_->{type} // '') eq 'audio' && ($_->{url} // '') =~ m{\Aspoton://episode:} } @chapterRows), 3,
        '99-02 T1 chapters: the three chapter rows play spoton://episode:<id>');

    my $all = audiobooks_feed(fresh_client(), {});
    is_deeply([ row_names($all) ], [ $BOOK_TITLE ], '99-02 T1 play-all: the request without quantity lists the book only');

    for my $case ([ 'nothing saved', [] ], [ 'only a podcast saved', [ $PODCAST_URI ] ]) {
        my ($what, $uris) = @$case;
        for my $args ({ index => 0, quantity => 200 }, {}) {
            saved_set(@$uris);
            my $reply = audiobooks_feed(fresh_client(), $args);
            is_deeply([ map { [ $_->{name}, $_->{type} ] } items_of($reply) ],
                [ [ 'PLUGIN_SPOTON_NO_SAVED_AUDIOBOOKS', 'textarea' ] ],
                "99-02 T1 hint: $what, " . (keys %$args ? 'browse' : 'play-all') . ' shows the one hint row');
        }
    }

    for my $args ({ index => 0, quantity => 200 }, {}) {
        saved_set($BOOK_URI);
        $SAVED_ERR = { error => 'rate_limited' };
        my $client = fresh_client();
        my $reply = audiobooks_feed($client, $args);
        is_deeply([ row_names($reply) ], [ 'PLUGIN_SPOTON_RATE_LIMITED' ],
            '99-02 T1 error: a failed read, ' . (keys %$args ? 'browse' : 'play-all') . ', shows the error row, not the hint');
    }

    saved_set($PODCAST_URI, $BOOK_URI);
    my ($result, $err);
    Plugins::SpotOn::API::SpClient->getSavedShows('acct-nokind', { offset => 0, limit => 50 },
        sub { ($result, $err) = @_ });
    is_deeply(
        [ $result->{total}, map { $_->{show}{name} } @{ $result->{items} || [] } ],
        [ 2, $POD_TITLE, $BOOK_TITLE ],
        '99-02 T1 no kind unchanged: without kind both shows come back in collection order, total 2');
}

# ============================================================
# 99-02 T3 (D-02): "Meine Podcasts" without books, both menus partitioned over the full saved list; the book
# follow on the saved-shows route; the per-type search op.
# ============================================================

my $POD2_URI = 'spotify:show:' . ('2' x 22);   # a second podcast
my $STUB_URI = 'spotify:show:' . ('3' x 22);   # a show whose record cannot be read

sub id_of { return (split /:/, $_[0])[-1] }

# show_answer_t3($vars): as show_answer, plus the second podcast and the unreadable show
sub show_answer_t3 {
    my ($vars) = @_;
    return (undef, { error => 'unknown_shape' }) if $vars->{uri} eq $STUB_URI;
    return show_answer($vars) if $vars->{uri} ne $POD2_URI;
    my $r = Storable::dclone($FX71->{show_podcast});
    $r->{data}{podcastUnionV2}{uri}  = $POD2_URI;
    $r->{data}{podcastUnionV2}{name} = 'Second Podcast';
    return $r;
}

# podcasts_feed($client, $args): the reply of "Meine Podcasts"
sub podcasts_feed {
    my ($client, $args) = @_;
    return feed('my podcasts', sub { Plugins::SpotOn::Plugin::_savedShowsFeed($client, $_[0], $args) });
}

sub show_ids { return [ map { $_->{passthrough}[0]{showId} } grep { $_->{passthrough} } items_of($_[0]) ] }
sub metadata_requests { return scalar grep { $_->{op} eq 'queryShowMetadataV2' } @calls }

{
    local $ANSWER{queryShowMetadataV2} = \&show_answer_t3;
    my @mixed = ($PODCAST_URI, $BOOK_URI, $POD2_URI, $STUB_URI);
    my @podIds = map { id_of($_) } $PODCAST_URI, $POD2_URI, $STUB_URI;

    saved_set(@mixed);
    my $list = podcasts_feed(fresh_client(), { index => 0, quantity => 200 });
    is_deeply([ show_ids($list), $list->{total} ], [ \@podIds, 3 ],
        '99-02 T3 podcasts: the two podcasts and the unreadable show, in collection order, total 3, no book');

    saved_set(@mixed);
    is_deeply(show_ids(podcasts_feed(fresh_client(), {})), \@podIds,
        '99-02 T3 podcasts play-all: the same three shows, no book');

    saved_set(@mixed);
    my $client = fresh_client();
    my $first  = podcasts_feed($client, { index => 0, quantity => 2 });
    my $second = podcasts_feed($client, { index => 2, quantity => 2 });
    is_deeply([ show_ids($first), $first->{total}, show_ids($second), $second->{total} ],
        [ [ @podIds[ 0, 1 ] ], 3, [ $podIds[2] ], 3 ],
        '99-02 T3 page: a partition page boundary continues without gap or duplicate, total 3 on both pages');

    saved_set(@mixed);
    my $books = audiobooks_feed(fresh_client(), { index => 0, quantity => 200 });
    is_deeply([ [ row_names($books) ], $books->{total} ], [ [ $BOOK_TITLE ], 1 ],
        '99-02 T3 books: an unreadable show is not listed as a book, total 1');

    saved_set($BOOK_URI);
    my $onlyBooks = podcasts_feed(fresh_client(), { index => 0, quantity => 200 });
    is_deeply([ $onlyBooks->{total}, scalar(items_of($onlyBooks)) ], [ 0, 0 ],
        '99-02 T3 empty: with only books saved "Meine Podcasts" has total 0');

    saved_set($PODCAST_URI, $BOOK_URI, $POD2_URI);
    podcasts_feed(fresh_client(), { index => 0, quantity => 200 });
    @calls = ();
    audiobooks_feed(fresh_client(), { index => 0, quantity => 200 });
    podcasts_feed(fresh_client(), { index => 0, quantity => 200 });
    is(metadata_requests(), 0, '99-02 T3 cache: a second partition build within the cache sends no request');

    saved_set();
    my $clientA = fresh_client();
    my $clientB = fresh_client();
    $SAVED_BY{ $prefs->client($clientA)->get('activeAccount') } = [ { uri => $BOOK_URI }, { uri => $PODCAST_URI } ];
    $SAVED_BY{ $prefs->client($clientB)->get('activeAccount') } = [ { uri => $POD2_URI } ];
    my @seen = map { show_ids($_) } audiobooks_feed($clientA, {}), podcasts_feed($clientA, {});
    push @seen, [ row_names(audiobooks_feed($clientB, { index => 0, quantity => 200 })) ],
        show_ids(podcasts_feed($clientB, { index => 0, quantity => 200 }));
    is_deeply(\@seen,
        [ [ id_of($BOOK_URI) ], [ id_of($PODCAST_URI) ], [ 'PLUGIN_SPOTON_NO_SAVED_AUDIOBOOKS' ], [ id_of($POD2_URI) ] ],
        '99-02 T3 accounts: two accounts never see each other\'s rows');

    saved_set($BOOK_URI);
    $client = fresh_client();
    my $row = (items_of(audiobooks_feed($client, { index => 0, quantity => 200 })))[0] || {};
    my $chapters = ref $row->{url} eq 'CODE'
        ? feed('book', sub { $row->{url}->($client, $_[0], { index => 0, quantity => 200 }, @{ $row->{passthrough} }) })
        : { items => [] };
    my $follow = (items_of($chapters))[0] || {};
    my @checked;
    my $menu = { items => [] };
    {
        no warnings qw(redefine once);
        local *Plugins::SpotOn::API::SpClient::checkShows = sub {
            my ($class, $acct, $uris, $cb) = @_;
            push @checked, @$uris;
            $cb->([ 1 ]);
        };
        $menu = feed('follow state', sub { $follow->{url}->($client, $_[0], {}, @{ $follow->{passthrough} }) })
            if ref $follow->{url} eq 'CODE';
    }
    is_deeply([ \@checked, [ row_names($menu) ] ], [ [ $BOOK_URI ], [ 'PLUGIN_SPOTON_UNFOLLOW_SHOW' ] ],
        '99-02 T3 follow: a book\'s follow row still reads checkShows, the store "Hörbücher" reads');
}

{
    reset_server();
    my $result;
    Plugins::SpotOn::API::Pathfinder->search('acct-t3op', { q => 'miles', type => 'audiobook', limit => 10, offset => 10 },
        sub { ($result) = @_ });
    my $call = $calls[0] || { vars => {} };
    my $vars = $call->{vars};
    is(join('|', scalar @calls, $call->{op} // 'none', join(',', sort keys %$vars)),
        '1|searchAudiobooks|includeAlbumPreReleases,includeAudiobooks,includeAuthors,includeEpisodeContentRatingsV2,'
        . 'includePreReleases,limit,offset,searchTerm',
        '99-02 T3 op: type audiobook alone sends searchAudiobooks with the per-type variables');
    reset_server();
    Plugins::SpotOn::API::Pathfinder->search('acct-t3map', { q => 'miles', type => 'audiobook', limit => 10 },
        sub { ($result) = @_ });
    my $sect = ($result && $result->{audiobooks}) || {};
    is(join('|', $sect->{total} // 'none', scalar @{ $sect->{items} || [] }, $sect->{items}[0]{name} // 'none'),
        '264|4|Miles', '99-02 T3 op: its data.searchV2.audiobooks items are mapped as books');
}

# ============================================================
# 99-03 T1 (D-09, D-10): a chapter Spotify reports as not playable is listed with a marker and refuses to
# start with a player message of its kind. No locked book was ever captured, so the variant is synthetic:
# a deep copy of the real 79-71 entries with playability.playable set to JSON false.
# ============================================================

{
    package MockSong;
    sub new      { my ($class, %args) = @_; return bless {%args}, $class }
    sub master   { return $_[0]{master} }
    sub track    { return $_[0]{track} }
    sub duration { my $self = shift; $self->{duration} = shift if @_; return $self->{duration} }
}
{
    package MockTrack;
    sub new { my ($class, $url) = @_; return bless { url => $url }, $class }
    sub url { return $_[0]{url} }
}

# locked_copy($items, $index): the entries with entry $index reported as not playable
sub locked_copy {
    my ($items, $index) = @_;
    my $copy = Storable::dclone($items);
    my $p = $copy->[$index]{entity}{data}{playability};
    $p->{playable} = JSON::PP::false();
    $p->{reason}   = 'SYNTHETIC_99_03';
    return $copy;
}

# next_track($client, $url): what getNextTrack answered, and how often it asked for a backend
sub next_track {
    my ($client, $url) = @_;
    my (@ok, @err);
    my $song = MockSong->new(master => $client, track => MockTrack->new($url));
    local $Plugins::SpotOn::Unified::DaemonManager::backend_lookups = 0;
    unless (eval {
        Plugins::SpotOn::ProtocolHandler->getNextTrack($song, sub { push @ok, [@_] }, sub { push @err, [@_] });
        1;
    }) {
        fail("getNextTrack died: $@");
    }
    return { ok => scalar @ok, err => [ map { $_->[0] // '' } @err ],
             backend => $Plugins::SpotOn::Unified::DaemonManager::backend_lookups };
}

sub account_of { return $prefs->client($_[0])->get('activeAccount') }
sub lock_key   { my ($client, $id) = @_; return 'spoton_unplayable_' . account_of($client) . "_$id" }
sub lock_of    { return Slim::Utils::Cache->get(lock_key(@_)) }

my $CHAPTER_ITEMS = $FX71->{chapters}{data}{podcastUnionV2}{chaptersV2}{items};
my @CHAPTER_IDS   = map { id_of($_->{entity}{_uri}) } @$CHAPTER_ITEMS;

# T1 mapper
{
    my $map   = \&Plugins::SpotOn::API::Pathfinder::_mapEpisode;
    my $entry = sub { return $map->({ data => Storable::dclone($_[0]) }) || {} };
    my $ch    = $entry->($CHAPTER_ITEMS->[0]{entity}{data});
    is_deeply([ $ch->{playable}, $ch->{show}{id}, $ch->{show}{kind}, (length($ch->{show}{name} // '') ? 1 : 0) ],
        [ 1, '01DbzJA9caChG3VDgVmnFc', 'audiobook', 1 ],
        '99-03 T1 map: a real chapter is playable and its show carries id, name and the kind audiobook');

    my $locked = $entry->(locked_copy($CHAPTER_ITEMS, 1)->[1]{entity}{data});
    is($locked->{playable}, 0, '99-03 T1 map: playability.playable JSON false gives playable 0');

    my $word = locked_copy($CHAPTER_ITEMS, 1)->[1]{entity}{data};
    $word->{playability}{playable} = 'false';
    is($entry->($word)->{playable}, 0, '99-03 T1 map: the string "false" gives playable 0');

    my $bare = Storable::dclone($CHAPTER_ITEMS->[0]{entity}{data});
    delete $bare->{playability};
    $bare->{restrictions}{paywallContent} = JSON::PP::true();
    my $mapped = $entry->($bare);
    is_deeply([ (exists $mapped->{playable} ? 'key' : 'no key'), $mapped->{playable} ], [ 'key', undef ],
        '99-03 T1 map: without playability the value is undef, whatever paywallContent says');

    my $pod = $entry->($FX71->{episodes_p1}{data}{podcastUnionV2}{episodesV2}{items}[0]{entity}{data});
    is($pod->{show}{kind}, 'podcast', '99-03 T1 map: a podcast episode carries the show kind podcast');
}

# T1 rows, record and gate of a book
{
    Slim::Utils::Cache->clear;
    reset_server();
    my $clean = book_feed(fresh_client(), { index => 0, quantity => 200 });
    my @cleanRows = items_of($clean);

    %CHAPTERS = (%CHAPTERS, items => locked_copy($CHAPTER_ITEMS, 1));
    my $client = fresh_client();
    my @rows = items_of(book_feed($client, { index => 0, quantity => 200 }));

    my @audio      = grep { ($_->{type} // '') eq 'audio' } @rows;
    my @cleanAudio = grep { ($_->{type} // '') eq 'audio' } @cleanRows;
    is_deeply(
        [ map { $_->{name} } @audio ],
        [ $cleanAudio[0]{name}, "$cleanAudio[1]{name} PLUGIN_SPOTON_UNAVAILABLE_MARK", $cleanAudio[2]{name} ],
        '99-03 T1 row: only the locked chapter 2 carries the marker, as a suffix of its name');
    is_deeply(
        [ scalar @rows, map { $_->{url} } @audio ],
        [ scalar @cleanRows, map { $_->{url} } @cleanAudio ],
        '99-03 T1 row: row count, order and play URLs are those of the unlocked list');
    is($audio[1]{line1}, $audio[1]{name}, '99-03 T1 row: the two-line title carries the same marker');
    is($audio[1]{favorites_title}, $cleanAudio[1]{favorites_title},
        '99-04 A3-IN-3: a favourite of the locked chapter is named without the marker');

    is_deeply(
        [ lock_of($client, $CHAPTER_IDS[1]), $Slim::Utils::Cache::_ttl{ lock_key($client, $CHAPTER_IDS[1]) },
          lock_of($client, $CHAPTER_IDS[0]), lock_of($client, $CHAPTER_IDS[2]) ],
        [ 'audiobook', 2592000, undef, undef ],
        '99-03 T1 record: the locked chapter has a record of value audiobook for 30 days, the others none');

    is_deeply(next_track($client, "spoton://episode:$CHAPTER_IDS[1]"),
        { ok => 0, err => [ 'PLUGIN_SPOTON_BOOK_UNAVAILABLE' ], backend => 0 },
        '99-03 T1 gate: the locked chapter ends with the book message, no successCb, no backend asked');
    is_deeply(next_track($client, "spoton://episode:$CHAPTER_IDS[0]"),
        { ok => 1, err => [], backend => 1 },
        '99-03 T1 gate: the playable chapter 1 starts as before');
    is_deeply(next_track(fresh_client(), "spoton://episode:$CHAPTER_IDS[1]"),
        { ok => 1, err => [], backend => 1 },
        '99-03 T1 gate: a second account without a record is not gated');
}

# T1 podcast episode
{
    Slim::Utils::Cache->clear;
    reset_server();
    my $page  = $FX71->{episodes_p1}{data}{podcastUnionV2};
    my $items = locked_copy($page->{episodesV2}{items}, 0);
    local $ANSWER{queryShowMetadataV2}  = \&show_answer;
    local $ANSWER{queryPodcastEpisodes} = sub {
        my ($vars) = @_;
        return { data => { podcastUnionV2 => { __typename => 'Podcast', episodesV2 => {
            totalCount => scalar @$items,
            items      => page_of($items, $vars->{offset}, $vars->{limit}),
        } } } };
    };
    my $client = fresh_client();
    feed('podcast', sub {
        Plugins::SpotOn::Plugin::_showFeed($client, $_[0], { index => 0, quantity => 200 },
            { showId => id_of($PODCAST_URI), showName => 'Podcast' });
    });
    my $id = id_of($items->[0]{entity}{_uri});
    is(lock_of($client, $id), 'podcast', '99-03 T1 record: a locked podcast episode has a record of value podcast');
    is_deeply(next_track($client, "spoton://episode:$id"),
        { ok => 0, err => [ 'PLUGIN_SPOTON_EPISODE_UNAVAILABLE' ], backend => 0 },
        '99-03 T1 gate: a locked podcast episode ends with the episode message, not the book one');
}

# ============================================================
# 99-03 T3: the book played from favourites (explodePlaylist), a lock that Spotify lifts again (by a later
# list or by the gate's own rate-limited check), records written before this phase, and odd URLs.
# ============================================================

my $SHOW_BOOK = id_of($BOOK_URI);

# explode($client, $showId): the queue rows explodePlaylist gives for spoton://show:<id>
sub explode {
    my ($client, $showId) = @_;
    my $reply = feed('explode', sub {
        Plugins::SpotOn::ProtocolHandler->explodePlaylist($client, "spoton://show:$showId", $_[0]);
    });
    return items_of($reply);
}

sub book_page {
    my ($lockedIndex) = @_;
    my $items = defined $lockedIndex ? locked_copy($CHAPTER_ITEMS, $lockedIndex) : Storable::dclone($CHAPTER_ITEMS);
    %CHAPTERS = (items => $items, total => scalar @$items, pageCap => 50);
    return;
}

{
    Slim::Utils::Cache->clear;
    reset_server();
    book_page(1);
    my $client = fresh_client();
    my @queue = explode($client, $SHOW_BOOK);
    is_deeply([ map { $_->{url} } @queue ], [ map { "spoton://episode:$_" } @CHAPTER_IDS ],
        '99-03 T3 explode: a book from favourites queues all chapters in order, the locked one too');
    is_deeply([ map { lock_of($client, $_) } @CHAPTER_IDS ], [ undef, 'audiobook', undef ],
        '99-03 T3 explode: the explode path writes the lock record of chapter 2');
    is_deeply([ map { next_track($client, "spoton://episode:$_") } @CHAPTER_IDS ],
        [ { ok => 1, err => [], backend => 1 },
          { ok => 0, err => [ 'PLUGIN_SPOTON_BOOK_UNAVAILABLE' ], backend => 0 },
          { ok => 1, err => [], backend => 1 } ],
        '99-03 T3 explode: chapter 2 is refused, chapters 1 and 3 next to it start');

    book_page(undef);
    explode($client, $SHOW_BOOK);
    is_deeply([ lock_of($client, $CHAPTER_IDS[1]), next_track($client, "spoton://episode:$CHAPTER_IDS[1]") ],
        [ undef, { ok => 1, err => [], backend => 1 } ],
        '99-03 T3 lifted: a later explode that reports playable true removes the record');

    book_page(1);
    my $browser = fresh_client();
    book_feed($browser, { index => 0, quantity => 200 });
    book_page(undef);
    book_feed($browser, { index => 0, quantity => 200 });
    is_deeply([ lock_of($browser, $CHAPTER_IDS[1]), next_track($browser, "spoton://episode:$CHAPTER_IDS[1]") ],
        [ undef, { ok => 1, err => [], backend => 1 } ],
        '99-03 T3 lifted: a later list build that reports playable true removes the record');
}

# a locked podcast from favourites
{
    Slim::Utils::Cache->clear;
    reset_server();
    my $items = locked_copy($FX71->{episodes_p1}{data}{podcastUnionV2}{episodesV2}{items}, 0);
    local $ANSWER{queryShowMetadataV2}  = \&show_answer;
    local $ANSWER{queryPodcastEpisodes} = sub {
        my ($vars) = @_;
        return { data => { podcastUnionV2 => { __typename => 'Podcast', episodesV2 => {
            totalCount => scalar @$items,
            items      => page_of($items, $vars->{offset}, $vars->{limit}),
        } } } };
    };
    my $client = fresh_client();
    explode($client, id_of($PODCAST_URI));
    my $id = id_of($items->[0]{entity}{_uri});
    is_deeply([ lock_of($client, $id), next_track($client, "spoton://episode:$id")->{err} ],
        [ 'podcast', [ 'PLUGIN_SPOTON_EPISODE_UNAVAILABLE' ] ],
        '99-03 T3 podcast: a locked episode from favourites is refused with the episode message');
}

# the gate's refresh check
{
    Slim::Utils::Cache->clear;
    my (@asked, @held);
    no warnings qw(redefine once);
    local *Plugins::SpotOn::API::SpClient::getEpisode = sub {
        my (undef, $acct, $id, $cb) = @_;
        push @asked, "$acct $id";
        push @held, $cb;
        return;
    };
    my $lock = sub {
        my ($client, $id) = @_;
        Slim::Utils::Cache->set(lock_key($client, $id), 'audiobook', 2592000);
        return "spoton://episode:$id";
    };
    my $refused = { ok => 0, err => [ 'PLUGIN_SPOTON_BOOK_UNAVAILABLE' ], backend => 0 };

    my $client = fresh_client();
    my $url = $lock->($client, 'locked9903a');
    my @answers = map { next_track($client, $url) } 1, 2;
    is_deeply([ \@answers, \@asked ], [ [ $refused, $refused ], [ account_of($client) . ' locked9903a' ] ],
        '99-03 T3 recheck: two starts within 60 s are both refused at once and ask getEpisode once');

    my $burst = fresh_client();
    @asked = ();
    my @five = map { next_track($burst, $lock->($burst, "burst9903$_")) } 1 .. 5;
    is_deeply([ \@five, \@asked ], [ [ ($refused) x 5 ], [ account_of($burst) . ' burst99031' ] ],
        '99-03 T3 burst: five locked chapters skipped through send one getEpisode in total');

    my $other = fresh_client();
    @asked = ();
    next_track($other, $lock->($other, 'burst99031'));
    is_deeply(\@asked, [ account_of($other) . ' burst99031' ],
        '99-03 T3 burst: a second account gets its own single check in the same minute');

    for my $case ([ 'playable true', [ { playable => 1 } ], undef, 1 ],
                  [ 'playable false', [ { playable => 0 } ], 'audiobook', 0 ],
                  [ 'no playability', [ { playable => undef } ], 'audiobook', 0 ],
                  [ 'an error', [ undef, { error => 'pathfinder_unavailable' } ], 'audiobook', 0 ]) {
        my ($what, $answer, $record, $passes) = @$case;
        my $c = fresh_client();
        my $u = $lock->($c, 'answer9903');
        @held = ();
        next_track($c, $u);
        $held[0]->(@$answer) if $held[0];
        is_deeply([ scalar @held, lock_of($c, 'answer9903'), next_track($c, $u)->{ok} ], [ 1, $record, $passes ],
            "99-03 T3 answer: after $what the record is " . ($record ? 'kept' : 'gone'));
    }
}

# records of an earlier version, and URLs the gate does not take
{
    Slim::Utils::Cache->clear;
    my $client = fresh_client();
    Slim::Utils::Cache->set('spoton_meta_' . Digest::MD5::md5_hex('spoton://episode:old9903'),
        { title => 'Track 1', artist => 'Book', showId => $SHOW_BOOK, showName => 'Book', duration => 17 }, 604800);
    my $menu = Plugins::SpotOn::Plugin::trackInfoMenu($client, 'spoton://episode:old9903', {}, {}) || [];
    is_deeply(
        [ next_track($client, 'spoton://episode:old9903'),
          [ grep { /\APLUGIN_SPOTON_(?:BOOK|SHOW)_VIEW\z/ } map { $_->{name} // '' } @$menu ] ],
        [ { ok => 1, err => [], backend => 1 }, [ 'PLUGIN_SPOTON_SHOW_VIEW' ] ],
        '99-03 T3 old: a record from before this phase starts as before, with the show wording');

    my @odd = ('a' x 41, 'bad-id', 'abc_def');
    Slim::Utils::Cache->set(lock_key($client, $_), 'audiobook', 2592000) for @odd;
    my @read;
    my @answers;
    {
        no warnings qw(redefine once);
        my $get = \&Slim::Utils::Cache::get;
        local *Slim::Utils::Cache::get = sub { push @read, $_[1] if ($_[1] // '') =~ /^spoton_unplayable_/; goto &$get };
        @answers = map { next_track($client, "spoton://episode:$_") } @odd;
    }
    is_deeply([ [ map { $_->{err} } @answers ], \@read ], [ [ [], [], [] ], [] ],
        '99-03 T3 odd: an id over 40 characters or with other characters never reads the lock record');
}

# ============================================================
# 99-04 A1-WR-1, A1-WR-2: a show whose kind cannot be read, and the kind partition across blocks and clicks
# ============================================================

my %FAIL_META;   # show uri => the error its metadata query answers with
my %BOOK_NAME = map { ('spotify:show:' . ($_ x 22)) => "Book $_" } qw(4 5 6);
my ($BOOK4, $BOOK5, $BOOK6) = sort keys %BOOK_NAME;
my $P4_URI   = 'spotify:show:' . ('7' x 22);   # a further podcast
my $GONE_URI = 'spotify:show:' . ('8' x 22);   # a show Spotify no longer has

sub show_answer_a1 {
    my ($vars) = @_;
    my $uri = $vars->{uri};
    return (undef, { %{ $FAIL_META{$uri} } }) if $FAIL_META{$uri};
    return { data => { podcastUnionV2 => { __typename => 'NotFound' } } } if $uri eq $GONE_URI;
    if ($BOOK_NAME{$uri}) {
        my $r = Storable::dclone($FX71->{show_audiobook});
        @{ $r->{data}{podcastUnionV2} }{qw(uri name)} = ($uri, $BOOK_NAME{$uri});
        return $r;
    }
    if ($uri eq $P4_URI) {
        my $r = Storable::dclone($FX71->{show_podcast});
        @{ $r->{data}{podcastUnionV2} }{qw(uri name)} = ($uri, 'Fourth Podcast');
        return $r;
    }
    return show_answer_t3($vars);
}

{
    local $ANSWER{queryShowMetadataV2} = \&show_answer_a1;

    for my $case ([ 'a rate limit', { error => 'rate_limited', code => 429 }, '\APLUGIN_SPOTON_RATE_LIMITED\z' ],
                  [ 'a failed lookup', { error => 'unknown_shape' }, '\APLUGIN_SPOTON_(?:NO_RESULTS|ACCOUNT_NEEDS_PAIRING)\z' ]) {
        my ($what, $error, $want) = @$case;
        for my $args ({ index => 0, quantity => 200 }, {}) {
            %FAIL_META = ($BOOK4 => $error);
            saved_set($BOOK4);
            my @names = row_names(audiobooks_feed(fresh_client(), $args));
            like(join('|', @names), qr/$want/,
                "99-04 A1-WR-1: $what on the only saved show is an error row, not the hint, "
                . (keys %$args ? 'browse' : 'play-all'));
        }
    }

    %FAIL_META = ($BOOK5 => { error => 'unknown_shape' });
    saved_set($BOOK4, $BOOK5);
    my $client = fresh_client();
    my @all = row_names(audiobooks_feed($client, {}));
    %FAIL_META = ();
    my @again = row_names(audiobooks_feed($client, { index => 0, quantity => 200 }));
    is_deeply([ \@all, \@again ], [ [ 'Book 4' ], [ 'Book 4', 'Book 5' ] ],
        '99-04 A1-WR-1: a play-all list with an unread show is not kept, the next browse reads again');

    %FAIL_META = ();
    saved_set($PODCAST_URI, $GONE_URI);
    is_deeply([ row_names(audiobooks_feed(fresh_client(), { index => 0, quantity => 200 })) ],
        [ 'PLUGIN_SPOTON_NO_SAVED_AUDIOBOOKS' ],
        '99-04 A1-WR-1 guard: a show Spotify no longer has is no unread kind, the hint stays');

    %FAIL_META = ($BOOK4 => { error => 'unknown_shape' });
    saved_set($PODCAST_URI, $BOOK4, $POD2_URI, $P4_URI);
    $client = fresh_client();
    my $first = podcasts_feed($client, { index => 0, quantity => 2 });
    %FAIL_META = ();
    my $second = podcasts_feed($client, { index => 2, quantity => 2 });
    is_deeply([ show_ids($first), $first->{total}, show_ids($second), $second->{total} ],
        [ [ map { id_of($_) } $PODCAST_URI, $BOOK4 ], 4, [ map { id_of($_) } $POD2_URI, $P4_URI ], 4 ],
        '99-04 A1-WR-2 podcasts: a lookup that heals between two blocks drops no show');
    is_deeply(show_ids(podcasts_feed($client, { index => 1, quantity => 1 })), [ id_of($BOOK4) ],
        '99-04 A1-WR-2 click: a click on row 1 opens the show listed there');
    is_deeply(show_ids(podcasts_feed($client, { index => 0, quantity => 200 })),
        [ map { id_of($_) } $PODCAST_URI, $POD2_URI, $P4_URI ],
        '99-04 A1-WR-2 fresh: the next listing from row 0 reads the kinds again');

    %FAIL_META = ($BOOK4 => { error => 'unknown_shape' });
    saved_set($BOOK4, $BOOK5, $BOOK6, $BOOK_URI);
    $client = fresh_client();
    my $one = audiobooks_feed($client, { index => 0, quantity => 2 });
    %FAIL_META = ();
    my $two = audiobooks_feed($client, { index => 2, quantity => 2 });
    is_deeply([ [ row_names($one) ], $one->{total}, [ row_names($two) ], $two->{total} ],
        [ [ 'Book 5', 'Book 6' ], 3, [ $BOOK_TITLE ], 3 ],
        '99-04 A1-WR-2 books: a lookup that heals between two blocks duplicates no book');
    is_deeply([ row_names(audiobooks_feed($client, { index => 0, quantity => 1 })) ], [ 'Book 5' ],
        '99-04 A1-WR-2 click: a click on row 0 opens the book listed there');
}

# 99-04 RR1-WR-3: the partition belongs to one account, lives KIND_PARTITION_TTL and serves a click on row 0
{
    local $ANSWER{queryShowMetadataV2} = \&show_answer_a1;
    %FAIL_META = ();

    saved_set();
    my ($clientA, $clientB) = (fresh_client(), fresh_client());
    $SAVED_BY{ account_of($clientA) } = [ map { +{ uri => $_ } } $BOOK4, $BOOK5, $BOOK6 ];
    $SAVED_BY{ account_of($clientB) } = [ map { +{ uri => $_ } } $BOOK6, $BOOK_URI ];
    audiobooks_feed($clientA, { index => 0, quantity => 200 });
    is_deeply([ row_names(audiobooks_feed($clientB, { index => 1, quantity => 2 })) ], [ $BOOK_TITLE ],
        '99-04 RR1-WR-3 account: a later block of account B shows the books of B');

    for my $case ([ 118, $POD2_URI ], [ 121, $PODCAST_URI ]) {
        my ($age, $want) = @$case;
        saved_set($PODCAST_URI, $POD2_URI);
        my $client = fresh_client();
        podcasts_feed($client, { index => 0, quantity => 200 });
        @SAVED = reverse @SAVED;
        $Plugins::SpotOn::API::SpClient::_kindPartition{ account_of($client) . ':podcast' }{ts} = time() - $age;
        is_deeply(show_ids(podcasts_feed($client, { index => 1, quantity => 1 })), [ id_of($want) ],
            "99-04 RR1-WR-3 lifetime: a list $age s old is " . ($age < 120 ? 'still read' : 'built anew'));
    }

    %FAIL_META = ($BOOK4 => { error => 'unknown_shape' });
    saved_set($BOOK4, $PODCAST_URI);
    my $client = fresh_client();
    podcasts_feed($client, { index => 0, quantity => 200 });
    %FAIL_META = ();
    is_deeply(show_ids(podcasts_feed($client, { index => 0, quantity => 1 })), [ id_of($BOOK4) ],
        '99-04 RR1-WR-3 click: a podcast click on row 0 opens the show listed there, though its lookup healed');
}

# 99-04 RR1-IN-1: a listing the user keeps reading keeps its rows
{
    local $ANSWER{queryShowMetadataV2} = \&show_answer_a1;
    %FAIL_META = ();
    saved_set($PODCAST_URI, $POD2_URI);
    my $client = fresh_client();
    podcasts_feed($client, { index => 0, quantity => 200 });
    @SAVED = reverse @SAVED;
    my $key = account_of($client) . ':podcast';
    my @got;
    for (1, 2) {
        $Plugins::SpotOn::API::SpClient::_kindPartition{$key}{ts} -= 100;
        push @got, show_ids(podcasts_feed($client, { index => 1, quantity => 1 }));
    }
    is_deeply(\@got, [ [ id_of($POD2_URI) ], [ id_of($POD2_URI) ] ],
        '99-04 RR1-IN-1: two clicks 100 s apart both read the list of the listing');
}

# 99-04 RR1-IN-4: a recheck that dies does not take the refusal with it
{
    Slim::Utils::Cache->clear;
    no warnings qw(redefine once);
    local *Plugins::SpotOn::API::SpClient::getEpisode = sub { die "boom\n" };
    my $client = fresh_client();
    Slim::Utils::Cache->set(lock_key($client, 'die9904'), 'audiobook', 2592000);
    is_deeply(next_track($client, 'spoton://episode:die9904'),
        { ok => 0, err => [ 'PLUGIN_SPOTON_BOOK_UNAVAILABLE' ], backend => 0 },
        '99-04 RR1-IN-4: LMS still gets its error callback');
}

# ============================================================
# 99-04 A2-WR-1, A3-WR-6: the recheck asks about the title the user pressed Play on, and its answer frees the book
# ============================================================
{
    Slim::Utils::Cache->clear;
    reset_server();
    my (@asked, @held);
    no warnings qw(redefine once);
    local *Plugins::SpotOn::API::SpClient::getEpisode = sub {
        my (undef, $acct, $id, $cb) = @_;
        push @asked, $id;
        push @held, $cb;
        return;
    };
    my $client = fresh_client();
    my @queue = @CHAPTER_IDS;
    Slim::Utils::Cache->set(lock_key($client, $_), 'audiobook', 2592000) for @queue;

    # LMS runs the error callback at once and asks for the next queue entry from inside it
    my $backend = 0;
    my $play;
    $play = sub {
        my ($i) = @_;
        return unless $i < @queue;
        my $song = MockSong->new(master => $client,
            track => MockTrack->new("spoton://episode:$queue[$i]"));
        Plugins::SpotOn::ProtocolHandler->getNextTrack($song, sub { $backend++ }, sub { $play->($i + 1) });
        return;
    };
    local $Plugins::SpotOn::Unified::DaemonManager::backend_lookups = 0;
    $play->(0);
    is_deeply(\@asked, [ $queue[0] ],
        '99-04 A2-WR-1: skipping through a locked queue asks about the title Play was pressed on');

    $held[0]->({ playable => 1, show => { id => '01DbzJA9caChG3VDgVmnFc', kind => 'audiobook' } }) if $held[0];
    run_timers();
    is_deeply([ map { lock_of($client, $_) } @queue ], [ (undef) x scalar(@queue) ],
        '99-04 A2-WR-1: a title that became playable frees the other chapters of its book');

    Slim::Utils::Cache->set(lock_key($client, 'age9904'), 'audiobook', 2592000);
    my $acct = account_of($client);
    for my $case ([ 59, 0 ], [ 61, 1 ]) {
        my ($age, $want) = @$case;
        $Plugins::SpotOn::ProtocolHandler::_unplayableCheckAccountAt{$acct} = time() - $age;
        @asked = ();
        next_track($client, 'spoton://episode:age9904');
        is(scalar @asked, $want,
            "99-04 A3-WR-6: a check $age s ago " . ($want ? 'allows' : 'still blocks') . ' the next recheck');
    }
}

# 99-04 RR1-WR-2: the pass over the book writes what Spotify says of each chapter, page by page
for my $case ([ 'every page read', 0, [ undef, 'audiobook', undef ] ],
              [ 'a failed second page', 1, [ undef, 'audiobook', 'audiobook' ] ]) {
    my ($what, $fail, $want) = @$case;
    Slim::Utils::Cache->clear;
    reset_server();
    my $items = Storable::dclone($CHAPTER_ITEMS);
    $items->[1]{entity}{data}{playability}{playable} = 'false';
    %CHAPTERS = (items => $items, total => scalar @$items, pageCap => 2);
    my $real = $ANSWER{queryBookChapters};
    local $ANSWER{queryBookChapters} = sub {
        return (undef, { error => 'unknown_shape' }) if $fail && $_[0]{offset};
        return $real->(@_);
    };
    my @held;
    no warnings qw(redefine once);
    local *Plugins::SpotOn::API::SpClient::getEpisode = sub { push @held, $_[3]; return };
    my $client = fresh_client();
    Slim::Utils::Cache->set(lock_key($client, $_), 'audiobook', 2592000) for @CHAPTER_IDS, 'sibling9904';
    next_track($client, 'spoton://episode:sibling9904');
    @calls = ();
    $held[0]->({ playable => 1, show => { id => $SHOW_BOOK, kind => 'audiobook' } }) if $held[0];
    run_timers();
    is_deeply([ [ map { lock_of($client, $_) } @CHAPTER_IDS ],
            [ map { $_->{vars}{offset} } grep { $_->{op} eq 'queryBookChapters' } @calls ] ],
        [ $want, [ 0, 2 ] ],
        "99-04 RR1-WR-2: $what, a chapter Spotify still refuses stays locked");
}

# 99-04 RR1-IN-2: the pass over one show is bounded
{
    Slim::Utils::Cache->clear;
    reset_server();
    %CHAPTERS = (items => [ (@$CHAPTER_ITEMS) x 10 ], total => 2000, pageCap => 1);
    my @held;
    no warnings qw(redefine once);
    local *Plugins::SpotOn::API::SpClient::getEpisode = sub { push @held, $_[3]; return };
    my $client = fresh_client();
    Slim::Utils::Cache->set(lock_key($client, 'cap9904'), 'audiobook', 2592000);
    next_track($client, 'spoton://episode:cap9904');
    @calls = ();
    $held[0]->({ playable => 1, show => { id => $SHOW_BOOK, kind => 'audiobook' } }) if $held[0];
    run_timers();
    is(chapter_requests(), 10, '99-04 RR1-IN-2: a long show is read for ten pages, then the pass ends');
}

# 99-04 A2-WR-3, A3-IN-1: one limit, per account
{
    Slim::Utils::Cache->clear;
    my @asked;
    no warnings qw(redefine once);
    local *Plugins::SpotOn::API::SpClient::getEpisode = sub { push @asked, $_[2]; return };
    my $client = fresh_client();
    Slim::Utils::Cache->set(lock_key($client, 'one9904'), 'audiobook', 2592000);
    next_track($client, 'spoton://episode:one9904');
    $Plugins::SpotOn::ProtocolHandler::_unplayableCheckAccountAt{ account_of($client) } = time() - 61;
    next_track($client, 'spoton://episode:one9904');
    is(scalar @asked, 2,
        '99-04 A2-WR-3: after the account window the same title is asked again, there is no second limit');
}

# ============================================================
# 99-04 A3-WR-2 .. A3-WR-5: cells that could not tell the right answer from a wrong one
# ============================================================

# A3-WR-2: the second line is the authors, the publisher only without them
{
    my $record = sub {
        my (%change) = @_;
        my $r = Storable::dclone($FX71->{show_audiobook});
        my $u = $r->{data}{podcastUnionV2};
        $u->{publisher} = { name => 'Some Publisher' };
        $u->{authorsV2} = $change{authors};
        delete $u->{authorsV2} unless $change{authors};
        return $r;
    };
    for my $case ([ 'two authors', [ { name => 'Author A' }, { name => 'Author B' } ], 'Author A, Author B' ],
                  [ 'no authors', undef, 'Some Publisher' ]) {
        my ($what, $authors, $want) = @$case;
        local $ANSWER{queryShowMetadataV2} = sub { return $record->(authors => $authors) };
        saved_set($BOOK_URI);
        my $row = (items_of(audiobooks_feed(fresh_client(), { index => 0, quantity => 200 })))[0] || {};
        is($row->{line2}, $want, "99-04 A3-WR-2: a saved book with $what");
    }
    reset_server();
    my $list = feed('book list', sub {
        Plugins::SpotOn::Plugin::_searchTypeFeed(fresh_client(), $_[0], { index => 0, quantity => 4 },
            { query => 'miles', type => 'audiobook' });
    });
    is((items_of($list))[3]{line2}, '5 Minuten, 5 Minuten Biografien, Ralf Erkel',
        '99-04 A3-WR-2: a search row names all its authors');
}

# A3-WR-3: the opened row reads its own book
{
    Slim::Utils::Cache->clear;
    reset_server();
    my $client = fresh_client();
    my $list = feed('book list', sub {
        Plugins::SpotOn::Plugin::_searchTypeFeed($client, $_[0], { index => 0, quantity => 4 },
            { query => 'miles', type => 'audiobook' });
    });
    my $row = (items_of($list))[0] || {};
    @calls = ();
    feed('chapter list', sub {
        $row->{url}->($client, $_[0], { index => 0, quantity => 200 }, @{ $row->{passthrough} });
    }) if ref $row->{url} eq 'CODE';
    my %asked = map { $_->{op} => $_->{vars}{uri} }
        grep { $_->{op} =~ /\A(?:queryShowMetadataV2|queryBookChapters)\z/ } @calls;
    my $uri = 'spotify:show:6b97c5DkcWC0AULVWzJOIK';
    is_deeply(\%asked, { queryShowMetadataV2 => $uri, queryBookChapters => $uri },
        '99-04 A3-WR-3: both queries carry the uri of the opened row');
}

# A3-WR-5: the words of playability.playable
{
    my @got;
    for my $word ('true', '1', 'false', '0', 'UNKNOWN', '') {
        my $data = Storable::dclone($CHAPTER_ITEMS->[0]{entity}{data});
        $data->{playability}{playable} = $word;
        push @got, (Plugins::SpotOn::API::Pathfinder::_mapEpisode({ data => $data }) || {})->{playable};
    }
    is_deeply(\@got, [ 1, 1, 0, 0, undef, undef ],
        '99-04 A3-WR-5: true, 1, false and 0 are read, any other word says nothing');

    Slim::Utils::Cache->clear;
    reset_server();
    my $items = Storable::dclone($CHAPTER_ITEMS);
    $items->[1]{entity}{data}{playability}{playable} = 'UNKNOWN';
    %CHAPTERS = (%CHAPTERS, items => $items);
    my $client = fresh_client();
    my @rows = items_of(book_feed($client, { index => 0, quantity => 200 }));
    is_deeply([ lock_of($client, $CHAPTER_IDS[1]),
            scalar(grep { ($_->{name} // '') =~ /PLUGIN_SPOTON_UNAVAILABLE_MARK/ } @rows) ],
        [ undef, 0 ], '99-04 A3-WR-5: an unknown word locks no chapter and marks no row');
}

# A3-WR-4: what _savedAudiobooksFeed keeps of a play-all
{
    local $ANSWER{queryShowMetadataV2} = \&show_answer_a1;
    %FAIL_META = ();
    my $reads = 0;
    my $orig = \&Plugins::SpotOn::API::SpClient::_collectionAll;
    no warnings qw(redefine once);
    local *Plugins::SpotOn::API::SpClient::_collectionAll = sub { $reads++; goto &$orig };

    saved_set($BOOK4, $BOOK5);
    my $client = fresh_client();
    audiobooks_feed($client, {});
    my $before = $reads;
    my @names = row_names(audiobooks_feed($client, { index => 0, quantity => 200 }));
    is_deeply([ \@names, $reads - $before ], [ [ 'Book 4', 'Book 5' ], 0 ],
        '99-04 A3-WR-4: a browse after a play-all is answered from the kept list');

    saved_set();
    $client = fresh_client();
    audiobooks_feed($client, {});
    @SAVED = ({ uri => $BOOK4, added_at => 1 });
    is_deeply([ row_names(audiobooks_feed($client, { index => 0, quantity => 200 })) ], [ 'Book 4' ],
        '99-04 A3-WR-4: the hint is not kept, a book saved after it is listed');

    saved_set($BOOK4);
    $client = fresh_client();
    my $past = audiobooks_feed($client, { index => 5, quantity => 5 });
    is_deeply([ row_names($past) ], [], '99-04 A3-WR-4: a block past the end of a list is empty, not the hint');

    my @many = map { 'spotify:show:' . sprintf('%022d', $_) } 1 .. 60;
    $BOOK_NAME{$_} = "Many $_" for @many;
    saved_set(@many);
    $client = fresh_client();
    my $pages = \&Plugins::SpotOn::API::SpClient::getSavedShows;
    {
        local *Plugins::SpotOn::API::SpClient::getSavedShows = sub {
            my (undef, undef, $params, $cb) = @_;
            return $cb->(undef, { error => 'rate_limited' }) if $params->{offset};
            goto &$pages;
        };
        audiobooks_feed($client, {});
    }
    $before = $reads;
    is_deeply([ scalar(items_of(audiobooks_feed($client, { index => 0, quantity => 200 }))), $reads - $before ],
        [ 60, 1 ], '99-04 A3-WR-4: a play-all cut by an error is not kept, the next browse reads again');
}

done_testing;
