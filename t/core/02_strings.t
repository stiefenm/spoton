#!/usr/bin/perl
use strict;
use warnings;
use Test::More;
use File::Basename qw(dirname);
use Cwd qw(abs_path);

# Resolve the project root (t/<group>/x.t sits two levels below it)
my $test_dir     = dirname(abs_path($0));
my $project_dir  = dirname(dirname($test_dir));   # t/<group>/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";
my $strings_file = "$project_dir/Plugins/SpotOn/strings.txt";

ok(-f $strings_file, "strings.txt exists at $strings_file");

SKIP: {
    skip "strings.txt not found", 1 unless -f $strings_file;

    open(my $fh, '<:encoding(UTF-8)', $strings_file)
        or die "Cannot open $strings_file: $!";
    my $content = do { local $/; <$fh> };
    close($fh);

    # Required keys that must have both EN and DE
    # Updated in Plan 04.3-03: PKCE strings removed, ZeroConf strings added
    my @bilingual_keys = qw(
        PLUGIN_SPOTON
        PLUGIN_SPOTON_NAME
        PLUGIN_SPOTON_BINARY_MISSING
        PLUGIN_SPOTON_BINARY_STATUS
        PLUGIN_SPOTON_ACCOUNT_SETTINGS
        PLUGIN_SPOTON_BITRATE
        PLUGIN_SPOTON_ACTIVE_ACCOUNT
        PLUGIN_SPOTON_RATE_LIMIT_HINT
        PLUGIN_SPOTON_ACCOUNT_NONE
        PLUGIN_SPOTON_ACCOUNT_ACTIVE
        PLUGIN_SPOTON_ACCOUNT_SWITCH
        PLUGIN_SPOTON_ACCOUNT_REMOVE
        PLUGIN_SPOTON_AUTH_ERROR
        PLUGIN_SPOTON_ADD_ANOTHER
        PLUGIN_SPOTON_PLAYER_RESTART_DEFERRED_LIVE
        PLUGIN_SPOTON_PLAYER_RESTART_DEFERRED_IDLE
        PLUGIN_SPOTON_CONNECT_POWER_OFF
        PLUGIN_SPOTON_CONNECT_POWER_OFF_DESC
        PLUGIN_SPOTON_CONNECT_POWER_OFF_LABEL
        PLUGIN_SPOTON_SOLOIST_FAIL_NO_KEY
        PLUGIN_SPOTON_SOLOIST_FAIL_GLIBC
        PLUGIN_SPOTON_SOLOIST_FAIL_LIBRARY
        PLUGIN_SPOTON_SOLOIST_FAIL_DOWNLOAD
        PLUGIN_SPOTON_SOLOIST_FAIL_BELOW_MINIMUM
        PLUGIN_SPOTON_SOLOIST_FAIL_START
        PLUGIN_SPOTON_SOLOIST_FAIL_INSTALL
        PLUGIN_SPOTON_SOLOIST_FAIL_VERSION
        PLUGIN_SPOTON_SOLOIST_FAIL_OTHER
        PLUGIN_SPOTON_CONNECT_OFF_SOLOIST_NOTE
        PLUGIN_SPOTON_SOLOIST_DAEMON_IDLE
        PLUGIN_SPOTON_SOLOIST_UNPAIR
        PLUGIN_SPOTON_SOLOIST_UNPAIR_CONFIRM
        PLUGIN_SPOTON_SOLOIST_UNPAIR_RUNNING
        PLUGIN_SPOTON_SOLOIST_UNPAIR_DONE
        PLUGIN_SPOTON_SOLOIST_UNPAIR_BUSY
        PLUGIN_SPOTON_SOLOIST_UNPAIR_FAILED
        PLUGIN_SPOTON_CONNECTED_AS
        PLUGIN_SPOTON_ACCOUNT_REMOVE_CONFIRM
        PLUGIN_SPOTON_STEP1_TITLE
        PLUGIN_SPOTON_STEP2_TITLE
        PLUGIN_SPOTON_ZEROCONF_SETUP
        PLUGIN_SPOTON_ZEROCONF_STEP1
        PLUGIN_SPOTON_ZEROCONF_INSTRUCTIONS
        PLUGIN_SPOTON_WAITING_FOR_CONNECTION
        PLUGIN_SPOTON_START_DISCOVERY
        PLUGIN_SPOTON_STOP_DISCOVERY
        PLUGIN_SPOTON_CONNECT_HINT_ALT
        PLUGIN_SPOTON_NORMALIZATION
        PLUGIN_SPOTON_NORMALIZATION_DESC
        PLUGIN_SPOTON_NORMALIZATION_LABEL
        PLUGIN_SPOTON_LIKE
        PLUGIN_SPOTON_UNLIKE
        PLUGIN_SPOTON_ACCOUNT_SWITCHED
        PLUGIN_SPOTON_LIKED
        PLUGIN_SPOTON_UNLIKED
        PLUGIN_SPOTON_LIKE_ERROR
        PLUGIN_SPOTON_LIKE_ERROR_SCOPE
        PLUGIN_SPOTON_MANAGE_LIKE
        PLUGIN_SPOTON_HOME
        PLUGIN_SPOTON_SEARCH
        PLUGIN_SPOTON_LIBRARY
        PLUGIN_SPOTON_ALBUMS
        PLUGIN_SPOTON_ARTISTS
        PLUGIN_SPOTON_PLAYLISTS
        PLUGIN_SPOTON_AUDIOBOOKS
        PLUGIN_SPOTON_NO_SAVED_AUDIOBOOKS
        PLUGIN_SPOTON_UNAVAILABLE_MARK
        PLUGIN_SPOTON_BOOK_UNAVAILABLE
        PLUGIN_SPOTON_EPISODE_UNAVAILABLE
        PLUGIN_SPOTON_BOOK_VIEW
        PLUGIN_SPOTON_LIKED_SONGS
        PLUGIN_SPOTON_RECENTLY_PLAYED
        PLUGIN_SPOTON_MADE_FOR_YOU
        PLUGIN_SPOTON_MFY_RADIOS
        PLUGIN_SPOTON_MFY_FALLBACK
        PLUGIN_SPOTON_MFY_HASH_BROKEN
        PLUGIN_SPOTON_TOP_TRACKS_UNAVAILABLE
        PLUGIN_SPOTON_SEARCH_LIMITED
        PLUGIN_SPOTON_TOP_TRACKS
        PLUGIN_SPOTON_NO_RESULTS
        PLUGIN_SPOTON_TRACKS
        PLUGIN_SPOTON_TOP_RESULT
        PLUGIN_SPOTON_SINGLES
        PLUGIN_SPOTON_COMPILATIONS
        PLUGIN_SPOTON_APPEARS_ON
        PLUGIN_SPOTON_ARTIST_VIEW
        PLUGIN_SPOTON_ALBUM_VIEW
        PLUGIN_SPOTON_PODCASTS
        PLUGIN_SPOTON_MY_PODCASTS
        PLUGIN_SPOTON_PODCAST_SEARCH
        PLUGIN_SPOTON_SHOWS
        PLUGIN_SPOTON_EPISODES
        PLUGIN_SPOTON_N_RESULTS
        PLUGIN_SPOTON_MANAGE_FOLLOW
        PLUGIN_SPOTON_FOLLOW_SHOW
        PLUGIN_SPOTON_UNFOLLOW_SHOW
        PLUGIN_SPOTON_SHOW_FOLLOWED
        PLUGIN_SPOTON_SHOW_UNFOLLOWED
        PLUGIN_SPOTON_SHOW_ACTION_ERROR
        PLUGIN_SPOTON_SHOW_VIEW
        PLUGIN_SPOTON_DURATION_HM
        PLUGIN_SPOTON_DURATION_M
        PLUGIN_SPOTON_DATE_TODAY
        PLUGIN_SPOTON_DATE_YESTERDAY
        PLUGIN_SPOTON_DATE_N_DAYS_AGO
        PLUGIN_SPOTON_MONTH_1
        PLUGIN_SPOTON_MONTH_2
        PLUGIN_SPOTON_MONTH_3
        PLUGIN_SPOTON_MONTH_4
        PLUGIN_SPOTON_MONTH_5
        PLUGIN_SPOTON_MONTH_6
        PLUGIN_SPOTON_MONTH_7
        PLUGIN_SPOTON_MONTH_8
        PLUGIN_SPOTON_MONTH_9
        PLUGIN_SPOTON_MONTH_10
        PLUGIN_SPOTON_MONTH_11
        PLUGIN_SPOTON_MONTH_12
        PLUGIN_SPOTON_EXPLICIT
        PLUGIN_SPOTON_RESUME_UNPLAYED
        PLUGIN_SPOTON_RESUME_IN_PROGRESS
        PLUGIN_SPOTON_RESUME_FINISHED
        PLUGIN_SPOTON_NEW_SEARCH
        PLUGIN_SPOTON_CLEAR_SEARCH_HISTORY
        PLUGIN_SPOTON_PLAYER_AUTH_INSTRUCTIONS
        PLUGIN_SPOTON_PLAYER_AUTH_CANCEL_BTN
        PLUGIN_SPOTON_PLAYER_AUTH_FAILED
        PLUGIN_SPOTON_SETTINGS_ACCOUNT_SECTION
        PLUGIN_SPOTON_SETTINGS_BACKEND_SECTION
        PLUGIN_SPOTON_SOLOIST_PAIRED
        PLUGIN_SPOTON_SOLOIST_NOT_PAIRED
        PLUGIN_SPOTON_SOLOIST_PAIR_HOWTO
        PLUGIN_SPOTON_STEP_ACCOUNT_TITLE
        PLUGIN_SPOTON_STEP_PLAYER_TITLE
        PLUGIN_SPOTON_STEP_WHY_TWO
        PLUGIN_SPOTON_STEP_PLAYER_NOT_NEEDED
        PLUGIN_SPOTON_ACCOUNT_PAIR_BUTTON
        PLUGIN_SPOTON_ACCOUNT_PAIR_WAITING
        PLUGIN_SPOTON_ACCOUNT_PAIR_SUCCESS
        PLUGIN_SPOTON_ACCOUNT_PAIR_TIMEOUT
        PLUGIN_SPOTON_ACCOUNT_PAIR_JUST_PAIRED
        PLUGIN_SPOTON_ACCOUNT_NEEDS_PAIRING
        PLUGIN_SPOTON_DISCOVER_IMPORTED
        PLUGIN_SPOTON_DISCOVER_INVALID
        PLUGIN_SPOTON_STATUS_LIBMETA
        PLUGIN_SPOTON_STATUS_LIBMETA_NOT_CHECKED
        PLUGIN_SPOTON_STATUS_LIBMETA_OK
        PLUGIN_SPOTON_STATUS_LIBMETA_OK_PARTIAL
        PLUGIN_SPOTON_STATUS_LIBMETA_FALLBACK
        PLUGIN_SPOTON_STATUS_LIBMETA_OK_CAPPED
    );

    # Obsolete keys that must NOT be present
    # Phase 02.1 cleanup (username/password flow removed):
    my @removed_keys = qw(
        PLUGIN_SPOTON_ACCOUNT_USERNAME
        PLUGIN_SPOTON_ACCOUNT_PASSWORD
        PLUGIN_SPOTON_ACCOUNT_ADD
        PLUGIN_SPOTON_ACCOUNT_ADD_BTN
    );

    # Plan 04.3-03 cleanup (PKCE/OAuth flow removed):
    my @pkce_removed_keys = qw(
        PLUGIN_SPOTON_SETUP_WIZARD
        PLUGIN_SPOTON_STEP1_BODY
        PLUGIN_SPOTON_DASHBOARD_LINK
        PLUGIN_SPOTON_CLIENT_ID_LABEL
        PLUGIN_SPOTON_CLIENT_ID_HINT
        PLUGIN_SPOTON_CONNECT_BTN
        PLUGIN_SPOTON_SETUP_HINT
        PLUGIN_SPOTON_AUTH_STATE_ERROR
        PLUGIN_SPOTON_AUTH_DENIED
        PLUGIN_SPOTON_AUTH_SUCCESS
        PLUGIN_SPOTON_AUTH_REDIRECT
        PLUGIN_SPOTON_AUTH_FAILED
        PLUGIN_SPOTON_BACK_TO_SETTINGS
        PLUGIN_SPOTON_CLIENT_ID_REQUIRED
        PLUGIN_SPOTON_OPEN_SPOTIFY
        PLUGIN_SPOTON_OPEN_SPOTIFY_HINT
        PLUGIN_SPOTON_CLOSE_TAB
    );

    # Keys that only require EN (format identifiers etc.)
    my @en_only_keys = qw(
    );

    # Build lookup of what exists
    # strings.txt format: KEY\n\tEN\tvalue\n\tDE\tvalue\n
    my %has_en;
    my %has_de;
    my %key_seen;    # every KEY header line, whatever languages it carries

    # Parse each line
    my $current_key = '';
    for my $line (split /\n/, $content) {
        if ($line =~ /^([A-Z][A-Z0-9_]+)\s*$/) {
            $current_key = $1;
            $key_seen{$1} = 1;
        } elsif ($line =~ /^\t(EN|DE)\t(.+)$/) {
            my ($lang, $val) = ($1, $2);
            if ($lang eq 'EN') {
                $has_en{$current_key} = 1;
            } elsif ($lang eq 'DE') {
                $has_de{$current_key} = 1;
            }
        }
    }

    # Verify bilingual keys
    for my $key (@bilingual_keys) {
        ok($has_en{$key}, "$key has EN translation");
        ok($has_de{$key}, "$key has DE translation");
    }

    # 96.4-14 (D-C): the six Unpair texts - exact EN, DE present, plain hyphens only
    {
        my %expected_en = (
            PLUGIN_SPOTON_SOLOIST_UNPAIR         => 'Unpair',
            PLUGIN_SPOTON_SOLOIST_UNPAIR_CONFIRM => 'Unpair %s from Spotify? Playback on this player stops, its Spotify login is removed and it restarts unpaired. Select it once in the Spotify app to pair it again.',
            PLUGIN_SPOTON_SOLOIST_UNPAIR_RUNNING => 'Unpairing - the player restarts.',
            PLUGIN_SPOTON_SOLOIST_UNPAIR_DONE    => 'Unpaired - select this player once in the Spotify app to pair it again.',
            PLUGIN_SPOTON_SOLOIST_UNPAIR_BUSY    => 'Busy - please try again in a moment.',
            PLUGIN_SPOTON_SOLOIST_UNPAIR_FAILED  => 'Unpairing failed - see the LMS server log.',
        );
        for my $key (sort keys %expected_en) {
            my ($block) = $content =~ /^\Q$key\E\n((?:\t[^\n]*\n)+)/m;
            $block //= '';
            my ($en) = $block =~ /^\tEN\t([^\n]*)$/m;
            my ($de) = $block =~ /^\tDE\t([^\n]*)$/m;
            is($en, $expected_en{$key}, "96.4-14 unpair ui: $key EN text is exact");
            ok(defined $de && length $de, "96.4-14 unpair ui: $key has a DE text");
            unlike($block, qr/[\x{2013}\x{2014}]/, "96.4-14 unpair ui: $key has no en or em dash");
        }
    }

    # Verify EN-only keys
    for my $key (@en_only_keys) {
        ok($has_en{$key}, "$key has EN translation");
    }

    # Verify obsolete Phase 02.1 keys are removed
    for my $key (@removed_keys) {
        ok(!$has_en{$key} && !$has_de{$key}, "$key is removed (obsolete in Phase 02.1)");
    }

    # Verify PKCE/OAuth keys removed in Plan 04.3-03
    for my $key (@pkce_removed_keys) {
        ok(!$has_en{$key} && !$has_de{$key}, "$key is removed (PKCE flow removed in Plan 04.3-03)");
    }

    # Plan 65-04: the bundled-mode info line is obsolete — the default PKCE
    # identity is no longer a shared community Client ID, and the template
    # now shows PLUGIN_SPOTON_DEFAULT_AUTH_INFO instead.
    ok(!$has_en{'PLUGIN_SPOTON_BUNDLED_MODE_INFO'} && !$has_de{'PLUGIN_SPOTON_BUNDLED_MODE_INFO'},
        'PLUGIN_SPOTON_BUNDLED_MODE_INFO is removed (Keymaster default, Plan 65-04)');

    # Plan 66-03: the 66-02 Settings reorg removed the standalone Browse-setup
    # and Made-For-You-setup guide steps and the custom-Developer-App title
    # (the reworded guide now covers account + playback + sp_dc + Pathfinder
    # in four steps; the Custom App section is header-less inside details).
    my @phase66_removed_keys = qw(
        PLUGIN_SPOTON_SETUP_BROWSE_TITLE
        PLUGIN_SPOTON_SETUP_BROWSE_DESC
        PLUGIN_SPOTON_SETUP_DEVAPP_TITLE
        PLUGIN_SPOTON_MADE_FOR_YOU_SECTION
        PLUGIN_SPOTON_CONNECT_DERIVE_FAILED
    );
    for my $key (@phase66_removed_keys) {
        ok(!$has_en{$key} && !$has_de{$key},
            "$key is removed (Settings reorg, Plan 66-03)");
    }

    # 85-12 (decision-D17 pathfinder-login5-plus-rootlist, cookie-free; D-19): the sp_dc
    # field, its setup-guide step, the dashboard line, the secrets-down hint and the manual
    # Pathfinder hash field + setup-guide step are gone -- 18 keys, none referenced under
    # Plugins/SpotOn any more.
    my @phase85_removed_keys = map { "PLUGIN_SPOTON_$_" } qw(
        DASHBOARD_SPDC SETUP_SPDC_TITLE SETUP_SPDC_DESC SETUP_PATHFINDER_TITLE SETUP_PATHFINDER_DESC
        SP_DC SP_DC_DESC SP_DC_HOWTO_TITLE SP_DC_HOWTO SP_DC_STATUS_VALID SP_DC_STATUS_EXPIRED
        SP_DC_STATUS_EMPTY SP_DC_EXPIRED_HINT MFY_SECRETS_DOWN
        PATHFINDER_HASH PATHFINDER_HASH_DESC PATHFINDER_HASH_HOWTO_TITLE PATHFINDER_HASH_HOWTO
    );
    is(scalar(@phase85_removed_keys), 18, '85-12: the removed-keys list holds 18 keys');
    for my $key (@phase85_removed_keys) {
        ok(!$has_en{$key} && !$has_de{$key} && !$key_seen{$key},
            "$key is removed (cookie-free, 85-12)");
    }

    # 85-14 (D-01, D-02): the PKCE flow, the Client-ID field and wizard, the re-auth and v2.x
    # migration hints, the Keymaster browser fallback, the quota hints and the old playback-
    # authorization page are gone -- 61 keys, none referenced under Plugins/SpotOn any more
    # (checked per key with `command grep -rn <KEY> Plugins/SpotOn --include=*.pm --include=*.html`).
    # PLUGIN_SPOTON_ADD_ANOTHER stays: t/core/09 pins it and it is no PKCE string.
    my @phase85_pkce_removed_keys = map { "PLUGIN_SPOTON_$_" } qw(
        AUTH_REQUIRED BUNDLED_ID_REVOKED BUNDLED_SHARED_QUOTA_HINT CLIENT_ID_DESC CLIENT_ID_PLACEHOLDER
        CLIENT_ID_REAUTH_HINT CLIENT_ID_SETTINGS CLIENT_ID_WIZARD_TITLE CUSTOM_APP_REMOVE
        CUSTOM_APP_SETUP CUSTOM_APP_TITLE CUSTOM_QUOTA_OK DASHBOARD_MIGRATION DASHBOARD_MIGRATION_DONE
        DASHBOARD_MIGRATION_NEEDED DASHBOARD_PKCE DASHBOARD_PKCE_OK DASHBOARD_PKCE_REAUTH
        DEGRADED_MODE_WARNING MIGRATION_REQUIRED MIGRATION_SETTINGS_HINT PKCE_AUTH PKCE_AUTH_DESC
        PKCE_CONNECT_BTN PKCE_ERROR PKCE_MANUAL_BTN PKCE_MANUAL_DESC PKCE_MANUAL_TITLE
        PKCE_NEEDS_CLIENT_ID PKCE_OPENING PKCE_POPUP_NOTE PKCE_REAUTH_BANNER PKCE_SUCCESS
        PLAYBACK_AUTH_REQUIRED PLAYER_AUTH_BANNER PLAYER_AUTH_BROWSER_DESC PLAYER_AUTH_BROWSER_FAILED
        PLAYER_AUTH_BROWSER_PASTE_HINT PLAYER_AUTH_BROWSER_START_BTN PLAYER_AUTH_BROWSER_SUBMIT_BTN
        PLAYER_AUTH_BROWSER_TITLE PLAYER_AUTH_DESC PLAYER_AUTH_MISMATCH PLAYER_AUTH_SOURCE_BROWSER
        PLAYER_AUTH_SOURCE_ZEROCONF PLAYER_AUTH_START_BTN PLAYER_AUTH_STATUS_OK
        PLAYER_AUTH_STATUS_REQUIRED PLAYER_AUTH_SUCCESS PLAYER_AUTH_TIMEOUT PLAYER_AUTH_TITLE
        PLAYER_AUTH_WAITING REAUTH_REQUIRED REAUTH_REQUIRED_SETTINGS REGISTER_APP_LINK
        SETUP_DEVAPP_DESC SETUP_GUIDE_TITLE SETUP_PKCE_DESC SETUP_PKCE_TITLE SETUP_PLAYBACK_DESC
        SETUP_PLAYBACK_TITLE
    );
    is(scalar(@phase85_pkce_removed_keys), 61, '85-14: the PKCE removed-keys list holds 61 keys');
    for my $key (@phase85_pkce_removed_keys) {
        ok(!$has_en{$key}, "$key has no EN entry (PKCE flow removed, 85-14)");
        ok(!$has_de{$key}, "$key has no DE entry (PKCE flow removed, 85-14)");
        ok(!$key_seen{$key}, "$key has no key line at all (PKCE flow removed, 85-14)");
    }

    # 85-15 (D-01): PLUGIN_SPOTON_LIKE_ERROR_SCOPE is still read (Plugin.pm, a 403 on a library
    # write), but the OAuth scope / "re-authenticate via Settings" wording is gone -- there is no
    # such path any more; every language now points to the pairing button (ACCOUNT_PAIR_BUTTON).
    {
        my ($like) = $content =~ /^PLUGIN_SPOTON_LIKE_ERROR_SCOPE\n((?:\t[^\n]*\n)+)/m;
        my ($pair) = $content =~ /^PLUGIN_SPOTON_ACCOUNT_PAIR_BUTTON\n((?:\t[^\n]*\n)+)/m;
        ok(defined $like && defined $pair, '85-15: LIKE_ERROR_SCOPE and ACCOUNT_PAIR_BUTTON are both defined');
        my %like = map { /^\t([A-Z]{2})\t(.*)$/ ? ($1 => $2) : () } split /\n/, ($like // '');
        my %pair = map { /^\t([A-Z]{2})\t(.*)$/ ? ($1 => $2) : () } split /\n/, ($pair // '');
        is(scalar(keys %like), 11, '85-15: LIKE_ERROR_SCOPE has all 11 languages');
        my @stale = grep { $like{$_} =~ /user-library-modify|Re-authenticate|scope/i || $like{$_} =~ /Erneut anmelden/ } keys %like;
        is(scalar(@stale), 0, '85-15: LIKE_ERROR_SCOPE no longer names an OAuth scope or a re-authentication via Settings')
            or diag("stale: @stale");
        my @nopair = grep { index($like{$_}, $pair{$_} // "\0") < 0 } keys %like;
        is(scalar(@nopair), 0, '85-15: LIKE_ERROR_SCOPE names the pairing button in every language')
            or diag("no pairing button: @nopair");
    }

    # Phase 67: removed strings
    for my $key (qw(
        PLUGIN_SPOTON_DEFAULT_AUTH_INFO
        PLUGIN_SPOTON_DEVMODE_QUOTA_WARNING
        PLUGIN_SPOTON_PKCE_REDIRECT_NOTE
    )) {
        ok(!$has_en{$key} && !$has_de{$key},
            "$key is removed (Phase 67 Client ID UX cleanup)");
    }

    # Verify correct indentation: lines must use Tab, not spaces
    my $bad_indent = 0;
    for my $line (split /\n/, $content) {
        # Translation lines should start with \t followed by language code
        if ($line =~ /^ +(?:EN|DE)\t/) {
            $bad_indent++;
        }
    }
    is($bad_indent, 0, "All translation lines use Tab indentation (not spaces)");

    # Permanent regression test (Phase 53 D-15/D-16): the Keymaster HTTP
    # service is fully removed from the auth architecture (PKCE-only). No
    # translation value may reintroduce a "keymaster" reference. This checks
    # translation VALUES only (lines matching \tLANG\ttext), not key names,
    # so a future Keymaster-named key would not itself trip this assertion --
    # it targets user-facing string content specifically.
    my @keymaster_hits;
    for my $line (split /\n/, $content) {
        if ($line =~ /^\t[A-Z]{2}\t(.+)$/ && $1 =~ /keymaster/i) {
            push @keymaster_hits, $line;
        }
    }
    is(scalar(@keymaster_hits), 0,
        "No translation value references 'keymaster' (Phase 53 permanent regression guard)")
        or diag("Found keymaster reference(s): " . join("; ", @keymaster_hits));

    # 85-08 (D-19): the visible Made-for-You / Top-Tracks / search lines exist in all eleven languages.
    my %langs_of;
    my $cur;
    for my $line (split /\n/, $content) {
        if ($line =~ /^(PLUGIN_SPOTON\w*)\s*$/) { $cur = $1; next; }
        $langs_of{$cur}{$1} = $2 if defined $cur && $line =~ /^\t([A-Z]{2})\t(.+)$/;
    }
    for my $key (qw(PLUGIN_SPOTON_MFY_FALLBACK PLUGIN_SPOTON_MFY_HASH_BROKEN PLUGIN_SPOTON_TOP_TRACKS_UNAVAILABLE PLUGIN_SPOTON_SEARCH_LIMITED PLUGIN_SPOTON_MFY_RADIOS)) {
        for my $lang (qw(CS DA DE EN ES FR IT NL NO PL SV)) {
            ok(defined $langs_of{$key}{$lang} && length $langs_of{$key}{$lang}, "$key has a $lang translation");
        }
    }

    # 91 (RAD-04): the Radios folder of Made For You has exactly the eleven shipped languages, no em or en dash.
    is(scalar(keys %{ $langs_of{PLUGIN_SPOTON_MFY_RADIOS} || {} }), 11, "91: PLUGIN_SPOTON_MFY_RADIOS has exactly the eleven shipped languages");
    is(scalar(grep { $langs_of{PLUGIN_SPOTON_MFY_RADIOS}{$_} =~ /[\x{2013}\x{2014}]/ } keys %{ $langs_of{PLUGIN_SPOTON_MFY_RADIOS} || {} }), 0,
        "91: PLUGIN_SPOTON_MFY_RADIOS carries no em or en dash");

    # 93-02 (D-10): the nine Soloist failure sentences exist in exactly the eleven shipped languages,
    # non-empty, without an em or en dash. %s placeholders are counted so a translation cannot drop one.
    my %fail_args = (
        PLUGIN_SPOTON_SOLOIST_FAIL_GLIBC => 1, PLUGIN_SPOTON_SOLOIST_FAIL_LIBRARY => 2, PLUGIN_SPOTON_SOLOIST_FAIL_OTHER => 1,
    );
    for my $key (qw(PLUGIN_SPOTON_SOLOIST_FAIL_NO_KEY PLUGIN_SPOTON_SOLOIST_FAIL_GLIBC PLUGIN_SPOTON_SOLOIST_FAIL_LIBRARY
                    PLUGIN_SPOTON_SOLOIST_FAIL_DOWNLOAD PLUGIN_SPOTON_SOLOIST_FAIL_BELOW_MINIMUM PLUGIN_SPOTON_SOLOIST_FAIL_START
                    PLUGIN_SPOTON_SOLOIST_FAIL_INSTALL PLUGIN_SPOTON_SOLOIST_FAIL_VERSION PLUGIN_SPOTON_SOLOIST_FAIL_OTHER)) {
        for my $lang (qw(CS DA DE EN ES FR IT NL NO PL SV)) {
            ok(defined $langs_of{$key}{$lang} && length $langs_of{$key}{$lang}, "93-02: $key has a $lang translation");
            my $n = () = ($langs_of{$key}{$lang} // '') =~ /%s/g;
            is($n, $fail_args{$key} // 0, "93-02: $key $lang carries exactly " . ($fail_args{$key} // 0) . ' %s placeholder(s)');
        }
        is(scalar(keys %{ $langs_of{$key} || {} }), 11, "93-02: $key has exactly the eleven shipped languages");
        my @dash = grep { $langs_of{$key}{$_} =~ /[\x{2013}\x{2014}]/ } keys %{ $langs_of{$key} || {} };
        is(scalar(@dash), 0, "93-02: $key carries no em or en dash");
    }

    # 94-02 (CONN-01, D-04): the neutral idle state of a lazy Connect-off player on the Settings page, and the
    # reworded Connect-off note (it no longer says the player is still listed in the Spotify app: an idle lazy
    # player is not). Exactly the eleven shipped languages, non-empty, no em or en dash.
    for my $key (qw(PLUGIN_SPOTON_SOLOIST_DAEMON_IDLE PLUGIN_SPOTON_CONNECT_OFF_SOLOIST_NOTE)) {
        for my $lang (qw(CS DA DE EN ES FR IT NL NO PL SV)) {
            ok(defined $langs_of{$key}{$lang} && length $langs_of{$key}{$lang}, "94-02: $key has a $lang translation");
        }
        is(scalar(keys %{ $langs_of{$key} || {} }), 11, "94-02: $key has exactly the eleven shipped languages");
        my @dash = grep { $langs_of{$key}{$_} =~ /[\x{2013}\x{2014}]/ } keys %{ $langs_of{$key} || {} };
        is(scalar(@dash), 0, "94-02: $key carries no em or en dash");
    }
    is($langs_of{PLUGIN_SPOTON_SOLOIST_DAEMON_IDLE}{EN}, 'Idle, starts on playback', '94-02: the idle state EN text');
    unlike($langs_of{PLUGIN_SPOTON_CONNECT_OFF_SOLOIST_NOTE}{EN}, qr/still listed/i, '94-02: the EN Connect-off note no longer claims the player is still listed in the Spotify app');
    like($langs_of{PLUGIN_SPOTON_CONNECT_OFF_SOLOIST_NOTE}{EN}, qr/disappears from the Spotify app while the player is idle.*connects that device when you play from LMS/, '94-02: the EN note describes the lazy behaviour');
    unlike($langs_of{PLUGIN_SPOTON_CONNECT_OFF_SOLOIST_NOTE}{DE}, qr/weiter in der Spotify-App/, '94-02: the DE note no longer claims the player is still listed either');

    # 94 review fix WR-02 + IN-04: the note is honest about power-off (the device is disconnected shortly after
    # the player is switched off or left idle, the next play is a cold start) and names the hidden Spotify
    # DEVICE as what is connected and disconnected, never "the player" (which reads as switching the
    # Squeezebox off). Pinned in all eleven languages.
    # (this file has no `use utf8`: the literal stems are decoded here to match the decoded strings)
    my $u = sub { my $s = shift; utf8::decode($s); return qr/\Q$s\E/; };
    my %poweroff = map { $_->[0] => $u->($_->[1]) } (
        [CS => 'vypnutí přehrávače'],    [DA => 'slukket'],         [DE => 'Ausschalten des Players'], [EN => 'switched off or left idle'],
        [ES => 'apagar el reproductor'], [FR => 'extinction du lecteur'], [IT => 'spegnimento del player'], [NL => 'uitgeschakeld'],
        [NO => 'slått av'],              [PL => 'wyłączeniu odtwarzacza'], [SV => 'stängts av'],
    );
    my %device = map { $_->[0] => $u->($_->[1]) } (
        [CS => 'zařízení'], [DA => 'enheden'], [DE => 'Gerät'], [EN => 'device'], [ES => 'dispositivo'], [FR => 'appareil'],
        [IT => 'dispositivo'], [NL => 'apparaat'], [NO => 'enheten'], [PL => 'urządzenie'], [SV => 'enheten'],
    );
    for my $lang (qw(CS DA DE EN ES FR IT NL NO PL SV)) {
        my $t = $langs_of{PLUGIN_SPOTON_CONNECT_OFF_SOLOIST_NOTE}{$lang} // '';
        like($t, $poweroff{$lang}, "94 review WR-02: the $lang Connect-off note says the device goes after the player is switched off");
        like($t, $device{$lang},   "94 review IN-04: the $lang Connect-off note names the Spotify device, not the player, as what is connected");
    }
    unlike($langs_of{PLUGIN_SPOTON_CONNECT_OFF_SOLOIST_NOTE}{EN}, qr/stops the player|starts it when|stops it again/, '94 review IN-04: the EN note no longer says SpotOn starts or stops "the player"');
    like($langs_of{PLUGIN_SPOTON_CONNECT_OFF_SOLOIST_NOTE}{EN}, qr/the next play from LMS then connects it afresh/, '94 review WR-02: the EN note says the next play is a cold start');

    # 79-69 T2 (GH #151, D-36): the three tokens of the power-off-after-Connect setting exist in
    # all eleven languages, and no value carries an em or en dash (plain "-" only).
    for my $key (qw(PLUGIN_SPOTON_CONNECT_POWER_OFF PLUGIN_SPOTON_CONNECT_POWER_OFF_DESC PLUGIN_SPOTON_CONNECT_POWER_OFF_LABEL)) {
        for my $lang (qw(CS DA DE EN ES FR IT NL NO PL SV)) {
            ok(defined $langs_of{$key}{$lang} && length $langs_of{$key}{$lang}, "79-69 T2 e: $key has a $lang translation");
        }
        is(scalar(keys %{ $langs_of{$key} || {} }), 11, "79-69 T2 e: $key has exactly the eleven shipped languages");
        my @dash = grep { $langs_of{$key}{$_} =~ /[\x{2013}\x{2014}]/ } keys %{ $langs_of{$key} || {} };
        is(scalar(@dash), 0, "79-69 T2 e: $key carries no em or en dash");
    }

    # 261110-is9 T1: the label of a Made for You entry whose name is unknown (never its playlist id), in all
    # eleven languages. No `use utf8` in this file: the German umlaut is written as an escape.
    {
        my $key = 'PLUGIN_SPOTON_MFY_UNNAMED';
        for my $lang (qw(CS DA DE EN ES FR IT NL NO PL SV)) {
            ok(defined $langs_of{$key}{$lang} && length $langs_of{$key}{$lang}, "is9 T1 strings: $key has a $lang translation");
        }
        is(scalar(keys %{ $langs_of{$key} || {} }), 11, "is9 T1 strings: $key has exactly the eleven shipped languages");
        is($langs_of{$key}{EN}, 'Mix (name not available)', "is9 T1 strings: $key EN text");
        is($langs_of{$key}{DE}, "Mix (Name nicht verf\x{fc}gbar)", "is9 T1 strings: $key DE text");
        my @dash = grep { $langs_of{$key}{$_} =~ /[\x{2013}\x{2014}]/ } keys %{ $langs_of{$key} || {} };
        is(scalar(@dash), 0, "is9 T1 strings: $key carries no em or en dash");
    }

    # 79-72 (D-45, D-45b, item 6): the diagnostic page text comes from the ONE list module. Walk its section list,
    # its redaction list and its eight fixed keys (79-82 D-56: the page link text and the page title joined the six), plus the two
    # reworded switch/download descriptions: every key
    # exists in exactly the eleven shipped languages, non-empty, without an em or en dash. Diagnostics.pm needs
    # no Slim stub (it requires no Slim module), so it loads here directly.
    {
        unshift @INC, $project_dir;
        require Plugins::SpotOn::Diagnostics;
        my @diag_keys = (
            (map { ($_->{title}, $_->{desc}) } Plugins::SpotOn::Diagnostics::sections()),
            (map { $_->{key} } Plugins::SpotOn::Diagnostics::redactions()),
            Plugins::SpotOn::Diagnostics::fixedKeys(),
            qw(PLUGIN_SPOTON_DIAG_MODE_DESC PLUGIN_SPOTON_DIAG_DOWNLOAD_DESC),
        );
        is(scalar(@diag_keys), 35, '79-72 D-45 / 79-82 D-56 / 90.1-04: 8 titles + 8 descriptions + 9 redactions + 8 fixed + 2 reworded = 35 keys to walk');
        is(scalar(keys %{ { map { $_ => 1 } @diag_keys } }), 35, '79-72 D-45 / 79-82 D-56 / 90.1-04: the 35 keys are distinct');
        for my $key (@diag_keys) {
            for my $lang (qw(CS DA DE EN ES FR IT NL NO PL SV)) {
                ok(defined $langs_of{$key}{$lang} && length $langs_of{$key}{$lang}, "79-72 D-45: $key has a $lang translation");
            }
            is(scalar(keys %{ $langs_of{$key} || {} }), 11, "79-72 D-45: $key has exactly the eleven shipped languages");
            my @dash = grep { $langs_of{$key}{$_} =~ /[\x{2013}\x{2014}]/ } keys %{ $langs_of{$key} || {} };
            is(scalar(@dash), 0, "79-72 D-45: $key carries no em or en dash");
        }
        like($langs_of{PLUGIN_SPOTON_DIAG_MODE_DESC}{EN}, qr/restart/i, '79-72 D-43: the EN switch description names the daemon restart');
        like($langs_of{PLUGIN_SPOTON_DIAG_SWITCH_TEXT}{EN}, qr/restart/i, '79-72 D-45b: the EN switch text names the daemon restart');
        # owner decision 2026-11-04: global IPv6 addresses are replaced (IP6-N); only public IPv4 addresses stay readable
        for my $lang (qw(CS DA DE EN ES FR IT NL NO PL SV)) {
            like($langs_of{PLUGIN_SPOTON_DIAG_NOT_REDACTED}{$lang}, qr/IPv4/, "79-72 D-44: the not-redacted text names public IPv4 ($lang)");
            unlike($langs_of{PLUGIN_SPOTON_DIAG_NOT_REDACTED}{$lang}, qr/IPv6/, "79-72 D-44: the not-redacted text no longer lists an IPv6 address as readable ($lang)");
            like($langs_of{PLUGIN_SPOTON_DIAG_RED_LANIPS}{$lang}, qr/IP6-1/, "79-72 D-44: the redaction list names the IP6-N placeholder ($lang)");
            # 90.1 review R2 IN-03: since CR-01 an id of 8 characters or fewer shows nothing; the transparency text says so (the
            # last-4 rule and the 8-character threshold, as digits in every language)
            like($langs_of{PLUGIN_SPOTON_DIAG_RED_GUESTIDS}{$lang}, qr/4.*\b8\b/s, "90.1 R2 IN-03: the guest id text names the last 4 characters and the 8-character threshold ($lang)");
        }
        like($langs_of{PLUGIN_SPOTON_DIAG_RED_GUESTIDS}{EN}, qr/8 characters or fewer are hidden completely/, '90.1 R2 IN-03: the EN guest id text says short ids are hidden completely');
        like($langs_of{PLUGIN_SPOTON_DIAG_RED_GUESTIDS}{DE}, qr/8 Zeichen ganz ausgeblendet/, '90.1 R2 IN-03: the DE guest id text says short ids are hidden completely');

        # 79-82 (D-56): the explanation lives on its own page. The switch text names the switch (it no longer says "above"),
        # the download description points at the link next to the button (it no longer says "list above"), in every language.
        # ASCII fragments only: this file has no `use utf8`, a non-ASCII literal would never match the decoded value
        my %old_download_tail = (
            CS => 'viz seznam', DA => 'se listen ovenfor', DE => 'siehe die Liste oben', EN => 'see the list above',
            ES => 'vea la lista de arriba', FR => 'voir la liste ci-dessus', IT => "vedi l'elenco qui sopra",
            NL => 'zie de lijst hierboven', NO => 'se listen ovenfor', PL => 'zobacz list', SV => 'se listan ovan',
        );
        for my $lang (qw(CS DA DE EN ES FR IT NL NO PL SV)) {
            like($langs_of{PLUGIN_SPOTON_DIAG_SWITCH_TEXT}{$lang}, qr/\Q$langs_of{PLUGIN_SPOTON_DIAG_MODE}{$lang}\E/,
                 "79-82 D-56: the switch text names the switch (its heading text) instead of pointing above ($lang)");
            unlike($langs_of{PLUGIN_SPOTON_DIAG_DOWNLOAD_DESC}{$lang}, qr/\Q$old_download_tail{$lang}\E/,
                   "79-82 D-56: the download description no longer points at a list above ($lang)");
        }
        unlike($langs_of{PLUGIN_SPOTON_DIAG_SWITCH_TEXT}{EN}, qr/^The switch above/, '79-82 D-56: the EN switch text no longer starts with "The switch above"');
        unlike($langs_of{PLUGIN_SPOTON_DIAG_DOWNLOAD_DESC}{EN}, qr/list above/, '79-82 D-56: the EN download description no longer says "list above"');
        like($langs_of{PLUGIN_SPOTON_DIAG_DOWNLOAD_DESC}{EN}, qr/link next to this button/, '79-82 D-56: the EN download description points at the link next to the button');
        is($langs_of{PLUGIN_SPOTON_DIAG_PAGE_LINK}{EN}, "What's in the report?", '79-82 D-56: the EN link text');
        is($langs_of{PLUGIN_SPOTON_DIAG_PAGE_LINK}{DE}, 'Was steht im Bericht?', '79-82 D-56: the DE link text');

        my $slurp = sub {
            my ($path) = @_;
            return '' unless open(my $fh, '<:encoding(UTF-8)', $path);
            local $/;
            my $t = <$fh>;
            close($fh);
            return $t // '';
        };
        my $page_path = "$project_dir/Plugins/SpotOn/HTML/EN/plugins/SpotOn/diagnostics.html";
        my $html_path = "$project_dir/Plugins/SpotOn/HTML/EN/plugins/SpotOn/settings/basic.html";
        my $page = $slurp->($page_path);
        my $html = $slurp->($html_path);
        ok(length $page, '79-82 D-56: diagnostics.html exists');
        like($page, qr/FOREACH \w+ IN diagSections\b/, '79-82 D-45/D-56: diagnostics.html renders the section list from diagSections');
        like($page, qr/FOREACH \w+ IN diagRedactions\b/, '79-82 D-45/D-56: diagnostics.html renders the redaction list from diagRedactions');
        like($page, qr/data-diag-section=/, '79-82 D-56: every section entry carries data-diag-section');
        like($page, qr/data-diag-redaction=/, '79-82 D-56: every redaction entry carries data-diag-redaction');
        like($page, qr/diagNotRedactedKey/, '79-82 D-45b/D-56: diagnostics.html shows the not-redacted text from the list module');
        for my $onpage (qw(PLUGIN_SPOTON_DIAG_SWITCH_TEXT PLUGIN_SPOTON_DIAG_SECTIONS_HEAD PLUGIN_SPOTON_DIAG_REDACTIONS_HEAD
                           PLUGIN_SPOTON_DIAG_LOCAL_ONLY PLUGIN_SPOTON_DIAG_PAGE_TITLE PLUGIN_SPOTON_DIAG_MODE)) {
            like($page, qr/\Q$onpage\E/, "79-82 D-56: diagnostics.html shows $onpage");
        }
        unlike($page, qr/<script/i, '79-82 D-56: diagnostics.html carries no script element (everything is rendered on the server)');

        for my $moved (qw(diagSections diagRedactions diagNotRedactedKey PLUGIN_SPOTON_DIAG_SWITCH_TEXT
                          PLUGIN_SPOTON_DIAG_SECTIONS_HEAD PLUGIN_SPOTON_DIAG_REDACTIONS_HEAD)) {
            unlike($html, qr/\Q$moved\E/, "79-82 D-56: basic.html no longer renders $moved (moved to the page)");
        }
        for my $kept (qw(PLUGIN_SPOTON_DIAG_LOCAL_ONLY PLUGIN_SPOTON_DIAG_OPEN_FIRST PLUGIN_SPOTON_DIAG_PAGE_LINK)) {
            like($html, qr/\Q$kept\E/, "79-82 D-56: basic.html keeps $kept next to the download button");
        }
        like($html, qr{href="/plugins/SpotOn/diagnostics\.html" target="_blank"}, '79-82 D-56: basic.html links the page in a new tab (the form of the SpotOn Status link)');
    }

    # 85-11 (D-24, D-02, D-23): the two-step settings page and the __DISCOVER__ notices exist
    # in all eleven languages -- 12 keys, 132 lines. PLUGIN_SPOTON_STEP_ACCOUNT_TITLE and
    # PLUGIN_SPOTON_STEP_PLAYER_TITLE carry the numbered headings; the German wording of the
    # three user-facing anchors is pinned verbatim.
    my @phase85_keys = map { "PLUGIN_SPOTON_$_" } qw(
        STEP_ACCOUNT_TITLE STEP_PLAYER_TITLE STEP_WHY_TWO STEP_PLAYER_NOT_NEEDED
        ACCOUNT_PAIR_BUTTON ACCOUNT_PAIR_WAITING ACCOUNT_PAIR_SUCCESS ACCOUNT_PAIR_TIMEOUT
        ACCOUNT_PAIR_JUST_PAIRED ACCOUNT_NEEDS_PAIRING DISCOVER_IMPORTED DISCOVER_INVALID
    );
    is(scalar(@phase85_keys), 12, '85-11: twelve new keys are pinned');
    for my $key (@phase85_keys) {
        for my $lang (qw(CS DA DE EN ES FR IT NL NO PL SV)) {
            ok(defined $langs_of{$key}{$lang} && length $langs_of{$key}{$lang}, "$key has a $lang translation");
        }
        is(scalar(keys %{ $langs_of{$key} || {} }), 11, "$key has exactly the eleven shipped languages");
    }
    is($langs_of{PLUGIN_SPOTON_STEP_ACCOUNT_TITLE}{DE}, '1. Spotify-Konto koppeln (einmal pro Konto)',
        'D-24: the DE step-1 heading is pinned');
    is($langs_of{PLUGIN_SPOTON_STEP_PLAYER_TITLE}{DE}, '2. Player koppeln (nur Soloist, einmal pro Player)',
        'D-24: the DE step-2 heading is pinned');
    is($langs_of{PLUGIN_SPOTON_ACCOUNT_PAIR_BUTTON}{DE}, 'Konto koppeln', 'D-21: the DE pairing button label is pinned');
    is($langs_of{PLUGIN_SPOTON_ACCOUNT_NEEDS_PAIRING}{DE}, 'Bitte Konto einmal koppeln', 'D-02: the DE needsPairing hint is pinned');
    like($langs_of{PLUGIN_SPOTON_STEP_WHY_TWO}{DE}, qr/Soloist keine Zugangsdaten herausgibt/,
        'D-24: the DE why-two-steps line says Soloist exports no credentials');
    for my $key (qw(PLUGIN_SPOTON_DISCOVER_IMPORTED PLUGIN_SPOTON_DISCOVER_INVALID)) {
        for my $lang (qw(CS DA DE EN ES FR IT NL NO PL SV)) {
            like($langs_of{$key}{$lang} // '', qr/__DISCOVER__/, "$key ($lang) names the __DISCOVER__ folder");
        }
    }
}

# ============================================================
# 74b-02 Task 3 (D-13, D-21, D-01): the format help text promises no 24-bit FLAC,
# no PCM-delivered-as-FLAC note and no bit-exact claim; the FLAC option label
# reads FLAC 16. The eleven old note sentences are captured verbatim (they were
# the shipped help text before this plan) so the guard can fail against them.
# ============================================================
{
    use utf8;
    my $desc_file = "$project_dir/Plugins/SpotOn/strings.txt";
    open(my $dfh, '<:encoding(UTF-8)', $desc_file) or die "Cannot read strings.txt: $!";
    my $dcontent = do { local $/; <$dfh> };
    close($dfh);
    my %v74b;
    my $dcur;
    for my $dl (split /\n/, $dcontent) {
        if ($dl =~ /^(PLUGIN_SPOTON\w*)\s*$/) { $dcur = $1; next; }
        $v74b{$dcur}{$1} = $2 if defined $dcur && $dl =~ /^\t([A-Z]{2})\t(.+)$/;
    }
    my @L = qw(CS DA DE EN ES FR IT NL NO PL SV);

    my %OLD_NOTE = (
        CS => q{Poznámka: na přehrávačích s podporou FLAC je i explicitní volba PCM doručena jako bezeztrátový FLAC (LMS vybírá formáty podle pořadí preferencí přehrávače).},
        DA => q{Bemærk: på FLAC-kompatible afspillere leveres et eksplicit PCM-valg stadig som tabsfri FLAC (LMS vælger formater i afspillerens præferencerækkefølge).},
        DE => q{Hinweis: Auf FLAC-fähigen Playern wird eine explizite PCM-Auswahl dennoch als verlustfreies FLAC ausgeliefert (LMS wählt Formate in der Präferenz-Reihenfolge des Players).},
        EN => q{Note: on FLAC-capable players an explicit PCM selection is still delivered as lossless FLAC (LMS picks formats in the player's preference order).},
        ES => q{Nota: en reproductores compatibles con FLAC, una selección explícita de PCM se entrega igualmente como FLAC sin pérdidas (LMS elige los formatos según el orden de preferencia del reproductor).},
        FR => q{Remarque : sur les lecteurs compatibles FLAC, une sélection PCM explicite est tout de même délivrée en FLAC sans perte (LMS choisit les formats selon l'ordre de préférence du lecteur).},
        IT => q{Nota: sui lettori compatibili FLAC una selezione esplicita di PCM viene comunque consegnata come FLAC senza perdite (LMS sceglie i formati nell'ordine di preferenza del lettore).},
        NL => q{Let op: op FLAC-compatibele spelers wordt een expliciete PCM-keuze toch als verliesvrije FLAC geleverd (LMS kiest formaten in de voorkeursvolgorde van de speler).},
        NO => q{Merk: på FLAC-kompatible spillere leveres et eksplisitt PCM-valg likevel som tapsfri FLAC (LMS velger formater i spillerens preferanserekkefølge).},
        PL => q{Uwaga: na odtwarzaczach obsługujących FLAC jawny wybór PCM i tak jest dostarczany jako bezstratny FLAC (LMS wybiera formaty według kolejności preferencji odtwarzacza).},
        SV => q{Obs: på FLAC-kompatibla spelare levereras ett explicit PCM-val ändå som förlustfri FLAC (LMS väljer format i spelarens preferensordning).},
    );

    my $D = $v74b{PLUGIN_SPOTON_STREAM_FORMAT_DESC} || {};
    is(join(',', sort keys %$D), join(',', @L), '74b-02 D-13: PLUGIN_SPOTON_STREAM_FORMAT_DESC has exactly the eleven languages');
    for my $lang (@L) {
        my $t = $D->{$lang} // '';
        unlike($t, qr/24[- ]?bit/i, "74b-02 D-13: DESC ($lang) promises no 24-bit FLAC");
        ok(index($t, $OLD_NOTE{$lang}) < 0, "74b-02 D-13: DESC ($lang) no longer carries the PCM-delivered-as-FLAC note");
        unlike($t, qr/bit[- ]?(?:exact|perfect)|bitgenau|bitperfekt/i, "74b-02 D-21: DESC ($lang) makes no bit-exact claim");
        unlike($t, qr/[\x{2013}\x{2014}]/, "74b-02: DESC ($lang) uses only '-' as dash");
        like($v74b{PLUGIN_SPOTON_STREAM_FORMAT_FLAC}{$lang} // '', qr/FLAC 16/, "74b-02 D-01: the FLAC option label ($lang) reads FLAC 16");
    }
    is(scalar(keys %{ $v74b{PLUGIN_SPOTON_STREAM_FORMAT_FLAC} || {} }), 11, '74b-02 D-01: the FLAC option label has the eleven languages');

    for my $k (qw(LINE VIA_DIRECT VIA_PROXY REASON_NO_FLC REASON_NO_LAME REASON_RULE MP3_NOTE)) {
        my $key = "PLUGIN_SPOTON_STREAM_FORMAT_$k";
        is(join(',', sort keys %{ $v74b{$key} || {} }), join(',', @L), "74b-02: $key has exactly the eleven languages");
        my @dash = grep { ($v74b{$key}{$_} // '') =~ /[\x{2013}\x{2014}]/ } @L;
        is(scalar(@dash), 0, "74b-02: $key carries no em or en dash");
    }
    for my $k (qw(LINE REASON_RULE)) {
        my @nos = grep { ($v74b{"PLUGIN_SPOTON_STREAM_FORMAT_$k"}{$_} // '') !~ /%s/ } @L;
        is(scalar(@nos), 0, "74b-02: PLUGIN_SPOTON_STREAM_FORMAT_$k keeps its %s placeholder in every language");
    }
}

# ============================================================
# 79-24 (RF-74b-IN-04 and its MP3_NOTE sibling, D-08, D-02 promise discipline):
# the 16-bit FLAC conversion reduces a source with more than 16 bits, so
# neither the format help text nor the lossy-MP3 note may claim it is lossless
# or that FLAC 16 "keeps" a Lossless / Very high quality. Two separate cell
# groups; each starts with an exact-eleven parse guard so an empty parse can
# never pass.
# ============================================================
{
    use utf8;
    open(my $fh, '<:encoding(UTF-8)', "$project_dir/Plugins/SpotOn/strings.txt") or die "Cannot read strings.txt: $!";
    my $content = do { local $/; <$fh> };
    close($fh);
    my (%val, $cur);
    for my $l (split /\n/, $content) {
        if ($l =~ /^(PLUGIN_SPOTON\w*)\s*$/) { $cur = $1; next; }
        $val{$cur}{$1} = $2 if defined $cur && $l =~ /^\t([A-Z]{2})\t(.+)$/;
    }
    my @L = qw(CS DA DE EN ES FR IT NL NO PL SV);

    # the word each language uses for "lossless" in the FLAC 16 sentence
    my %DESC_CLAIM = (
        CS => qr/bezeztrát|bezztrát/i,
        DA => qr/tabsfri/i,
        DE => qr/verlustfrei/i,
        EN => qr/lossless/i,
        ES => qr/sin pérdida/i,
        FR => qr/sans perte/i,
        IT => qr/senza perdit/i,
        NL => qr/verliesvrij/i,
        NO => qr/tapsfri/i,
        PL => qr/bezstratn/i,
        SV => qr/förlustfri/i,
    );
    my $D = $val{PLUGIN_SPOTON_STREAM_FORMAT_DESC} || {};
    is(join(',', sort keys %$D), join(',', @L), '79-24 IN-04: PLUGIN_SPOTON_STREAM_FORMAT_DESC has exactly the eleven languages');
    my @desc_claims = grep { ($D->{$_} // '') =~ $DESC_CLAIM{$_} } @L;
    is(join(',', @desc_claims), '', '79-24 IN-04: no DESC language calls the FLAC 16 conversion lossless (languages still claiming are listed)');

    # "FLAC 16" followed by each language's "keeps it" clause
    my %KEEP_CLAIM = (
        CS => qr/FLAC 16 ji zachová/i,
        DA => qr/FLAC 16 bevarer/i,
        DE => qr/FLAC 16 erhält/i,
        EN => qr/FLAC 16 keeps/i,
        ES => qr/FLAC 16 la conserva/i,
        FR => qr/FLAC 16 la conserve/i,
        IT => qr/FLAC 16 la mantiene/i,
        NL => qr/FLAC 16 behoudt/i,
        NO => qr/FLAC 16 beholder/i,
        PL => qr/FLAC 16 ją zachowuje/i,
        SV => qr/FLAC 16 bevarar/i,
    );
    my $N = $val{PLUGIN_SPOTON_STREAM_FORMAT_MP3_NOTE} || {};
    is(join(',', sort keys %$N), join(',', @L), '79-24 MP3-NOTE: PLUGIN_SPOTON_STREAM_FORMAT_MP3_NOTE has exactly the eleven languages');
    my @keep_claims = grep { ($N->{$_} // '') =~ $KEEP_CLAIM{$_} } @L;
    is(join(',', @keep_claims), '', '79-24 MP3-NOTE: no note language says FLAC 16 keeps the Spotify quality (languages still claiming are listed)');

    # 79-60 Task 2: the "(setting)" marker of the format label's Spotify side
    my $FS = $val{PLUGIN_SPOTON_FORMAT_SETTING} || {};
    is(join(',', sort keys %$FS), join(',', @L), '79-60: PLUGIN_SPOTON_FORMAT_SETTING has exactly the eleven languages');
    is($FS->{EN}, 'setting', '79-60: PLUGIN_SPOTON_FORMAT_SETTING EN "setting"');
    is($FS->{DE}, 'Einstellung', '79-60: PLUGIN_SPOTON_FORMAT_SETTING DE "Einstellung"');
    is(join(',', grep { ($FS->{$_} // '') =~ /[\x{2013}\x{2014}()]/ } @L), '', '79-60: the marker carries no dash and no brackets (the label adds them)');

    # 79-60 Task 4: player settings sections and plain per-field texts, every language
    for my $k (qw(PLUGIN_SPOTON_PLAYER_SECTION_GENERAL PLUGIN_SPOTON_PLAYER_SECTION_GENERAL_DESC PLUGIN_SPOTON_PLAYER_SECTION_LIBRESPOT PLUGIN_SPOTON_PLAYER_SECTION_SOLOIST
                  PLUGIN_SPOTON_PLAYER_SECTION_OTHER_BACKEND PLUGIN_SPOTON_STREAM_FORMAT_MP3_LMS PLUGIN_SPOTON_MP3_LIMIT_NONE
                  PLUGIN_SPOTON_MP3_LIMIT_KBPS)) {
        my $V = $val{$k} || {};
        is(join(',', sort keys %$V), join(',', @L), "79-60: $k has exactly the eleven languages");
        is(join(',', grep { ($V->{$_} // '') =~ /[\x{2013}\x{2014}]/ } @L), '', "79-60: $k carries no en or em dash");
    }
    for my $k (qw(PLUGIN_SPOTON_PLAYER_SECTION_OTHER_BACKEND PLUGIN_SPOTON_STREAM_FORMAT_MP3_LMS PLUGIN_SPOTON_MP3_LIMIT_KBPS)) {
        my $V = $val{$k} || {};
        is(join(',', grep { (() = ($V->{$_} // '') =~ /%s/g) != 1 } @L), '', "79-60: $k has exactly one %s in every language");
    }
    my %SCOPE = (PLUGIN_SPOTON_BITRATE_OVERRIDE_DESC => 'librespot', PLUGIN_SPOTON_DISCOVERY_ENABLED_DESC => 'librespot',
                 PLUGIN_SPOTON_AUTOPLAY_ENABLED_DESC => 'librespot', PLUGIN_SPOTON_SOLOIST_QUALITY_DESC => 'Soloist');
    for my $k (sort keys %SCOPE) {
        my $V = $val{$k} || {};
        is(join(',', grep { ($V->{$_} // '') !~ /\Q$SCOPE{$k}\E/ } @L), '', "79-60: $k names its backend ($SCOPE{$k}) in every language");
    }
    like($val{PLUGIN_SPOTON_STREAM_FORMAT_MP3_LMS}{EN} // '', qr/Bitrate Limiting/, '79-60: the EN MP3 line names the LMS setting "Bitrate Limiting" (LMS SETUP_MAXBITRATE, verbatim)');
    like($val{PLUGIN_SPOTON_STREAM_FORMAT_MP3_LMS}{DE} // '', qr/Bitraten-Beschr\x{e4}nkung/, '79-60: the DE MP3 line names the LMS setting "Bitraten-Beschr\x{e4}nkung" (LMS SETUP_MAXBITRATE, verbatim)');
    is($val{PLUGIN_SPOTON_PLAYER_SECTION_GENERAL}{DE} // '', 'Allgemein', '79-60: DE General section "Allgemein"');
}

# ============================================================
# 89-02 (D-10/D-11a): the two-line text a player shows when Spotify refuses its account's audio keys.
# Exactly the eleven languages, the EN texts exact, plain hyphen only, L1 at most 48 and L2 at most 32 code
# points (the player display is narrow). The file is decoded before the length is taken.
# ============================================================
{
    use utf8;
    open(my $fh, '<:encoding(UTF-8)', "$project_dir/Plugins/SpotOn/strings.txt") or die "Cannot read strings.txt: $!";
    my $content = do { local $/; <$fh> };
    close($fh);
    my (%val, $cur);
    for my $l (split /\n/, $content) {
        if ($l =~ /^(PLUGIN_SPOTON\w*)\s*$/) { $cur = $1; next; }
        $val{$cur}{$1} = $2 if defined $cur && $l =~ /^\t([A-Z]{2})\t(.+)$/;
    }
    my %MAX = (PLUGIN_SPOTON_AUDIOKEY_PLAYER_L1 => 48, PLUGIN_SPOTON_AUDIOKEY_PLAYER_L2 => 32);
    for my $k (sort keys %MAX) {
        my $V = $val{$k} || {};
        is(join(',', sort keys %$V), 'CS,DA,DE,EN,ES,FR,IT,NL,NO,PL,SV', "89-02: $k has exactly the eleven languages");
        is(join(',', grep { $V->{$_} =~ /[\x{2013}\x{2014}]/ } sort keys %$V), '', "89-02: $k carries no em or en dash in any language");
        is(join(',', grep { length($V->{$_}) > $MAX{$k} } sort keys %$V), '', "89-02: $k is at most $MAX{$k} code points in every language");
    }
    is($val{PLUGIN_SPOTON_AUDIOKEY_PLAYER_L1}{EN} // '', 'Spotify: this account cannot play here', '89-02: L1 EN text exact');
    is($val{PLUGIN_SPOTON_AUDIOKEY_PLAYER_L2}{EN} // '', 'See SpotOn settings', '89-02: L2 EN text exact');
}

done_testing();
