#!/usr/bin/perl
use strict;
use warnings;
use utf8;
no warnings 'once';
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use File::Spec::Functions qw(catdir catfile);
use Cwd qw(abs_path);
use POSIX ();

# 100-01: the Christmas logo of 4.2.0 (D-01 .. D-05).
# One decision at LMS start (Plugins::SpotOn::Logo::init, switch and window from ChristmasGreeting::logoWanted)
# reaches the app menu icon (Plugin::_pluginDataFor), the fallback cover (ProtocolHandler::getIcon) and the
# Material tile (Logo::deployMaterial). Cell families: LW window/pref matrix, LW-PROD production pref seam,
# LI init-once, LI-FAIL load failure, LN names, LP/LP-ORDER Plugin.pm glue, LG getIcon, LD deploy in a tempdir,
# LS static assets. Stubs: Slim::Utils::Log and ::Prefs only; the real ChristmasGreeting and Logo are loaded.

my $test_dir    = dirname(abs_path($0));
my $project_dir = dirname(dirname($test_dir));   # t/<group>/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";

our (@LOG, $PREFVAL, @PREFNS, @PREFGET);

BEGIN {
    package Slim::Utils::Log;
    sub logger   { return bless {}, 'Slim::Utils::Log' }
    sub info     { shift; push @main::LOG, [ 'info',  join('', @_) ]; return }
    sub warn     { shift; push @main::LOG, [ 'warn',  join('', @_) ]; return }
    sub error    { shift; push @main::LOG, [ 'error', join('', @_) ]; return }
    sub debug    { shift; push @main::LOG, [ 'debug', join('', @_) ]; return }
    sub is_info  { return 1 }
    sub is_debug { return 0 }
    sub import {
        my $caller = caller;
        no strict 'refs';
        *{"${caller}::logger"} = \&logger;
    }
    $INC{'Slim/Utils/Log.pm'} = __FILE__;
}
{
    package Slim::Utils::Prefs;
    sub preferences { push @main::PREFNS, $_[0]; return bless {}, 'StubPrefs' }
}
{
    package StubPrefs;
    sub get { push @main::PREFGET, $_[1]; return $main::PREFVAL }
}

unshift @INC, $project_dir;

my $CG   = 'Plugins::SpotOn::ChristmasGreeting';
my $LOGO = 'Plugins::SpotOn::Logo';

my $have_cg = eval { require Plugins::SpotOn::ChristmasGreeting; 1 };
ok($have_cg, '100-01 LOAD require Plugins::SpotOn::ChristmasGreeting;') or diag($@);
my $have_logo = eval { require Plugins::SpotOn::Logo; 1 };
ok($have_logo, '100-01 LOAD require Plugins::SpotOn::Logo;') or diag($@);

my $PROD_PREF_ON = do { no strict 'refs'; ${"${CG}::PREF_ON"} };
my $DEFAULT_DECIDE = do { no strict 'refs'; ${"${LOGO}::DECIDE"} };

sub cg_seam { my ($n, $v) = @_; no strict 'refs'; ${"${CG}::$n"} = $v; return }
sub logo_call {
    my ($name, @args) = @_;
    no strict 'refs';
    return eval { &{"${LOGO}::$name"}(@args) };
}
sub logo_call_list {
    my ($name, @args) = @_;
    no strict 'refs';
    my @r = eval { &{"${LOGO}::$name"}(@args) };
    return @r;
}
sub logo_set_decide { my ($c) = @_; no strict 'refs'; ${"${LOGO}::DECIDE"} = $c; return }
sub warns { return map { $_->[1] } grep { $_->[0] eq 'warn' } @LOG }
sub infos { return map { $_->[1] } grep { $_->[0] eq 'info' } @LOG }
sub slurp { my ($p) = @_; open(my $fh, '<:raw', $p) or return undef; local $/; my $c = <$fh>; close $fh; return $c }
sub spew  { my ($p, $c) = @_; open(my $fh, ">:raw", $p) or return 0; print $fh $c; close $fh; return 1 }
sub local_epoch {
    my ($y, $m, $d, $H, $M, $S) = @_;
    return POSIX::mktime($S // 0, $M // 0, $H // 0, $d, $m - 1, $y - 1900, 0, 0, -1);
}

my $ICON_XMAS   = 'plugins/SpotOn/html/images/SpotOn_MTL_svg_spoton-xmas.png';
my $ICON_NORMAL = 'plugins/SpotOn/html/images/SpotOn_MTL_svg_spoton.png';
my $IMG_DIR     = "$project_dir/Plugins/SpotOn/HTML/EN/plugins/SpotOn/html/images";

# --- LW: window x pref matrix through the seams $NOW / $PREF_ON ----------------------------------------------
{
    my $PREF;
    cg_seam('PREF_ON', sub { return !defined $PREF || $PREF ? 1 : 0 });
    my @dates = ([2026,12,19], [2026,12,20], [2026,12,23], [2026,12,26], [2026,12,27], [2026,12,31], [2027,1,1], [2026,7,15]);
    for my $pv ([on => 1], [off => 0], [undef => undef]) {
        my ($pname, $pval) = @$pv;
        for my $d (@dates) {
            my ($y, $m, $dd) = @$d;
            my $epoch = local_epoch($y, $m, $dd, 12, 0, 0);
            cg_seam('NOW', sub { return $epoch });
            $PREF = $pval;
            my $want = ((!defined $pval || $pval) && $m == 12 && $dd >= 20 && $dd <= 26) ? 1 : 0;
            my $got  = eval { scalar Plugins::SpotOn::ChristmasGreeting::logoWanted() };
            ok(defined $got && $got == $want, sprintf('100-01 LW pref=%s date=%04d-%02d-%02d logoWanted=%d', $pname, $y, $m, $dd, $want))
                or diag(explain({ got => $got, err => $@ }));
        }
    }
    $PREF = 1;
    cg_seam('NOW', sub { return local_epoch(2026, 12, 21, 9, 30, 0) });
    my @l = eval { Plugins::SpotOn::ChristmasGreeting::logoWanted() };
    ok(@l == 3 && $l[0] == 1 && $l[1] == 1 && $l[2] eq '2026-12-21', '100-01 LW-LIST list context gives (wanted, pref, date)')
        or diag(explain({ got => \@l, err => $@ }));
    # the constants of the greeting are the window (D-03: not duplicated)
    ok(Plugins::SpotOn::ChristmasGreeting::inWindow(local_epoch(2026, 12, 20, 0, 0, 1)) == 1
        && Plugins::SpotOn::ChristmasGreeting::inWindow(local_epoch(2026, 12, 19, 23, 59, 59)) == 0,
        '100-01 LW-EDGE the window edge is the greeting\'s own (20 December 00:00:01 in, 19 December 23:59:59 out)');
}

# --- LW-PROD: the production $PREF_ON seam against the stubbed prefs ---------------------------------------------
{
    cg_seam('NOW', sub { return local_epoch(2026, 12, 22, 12, 0, 0) });
    cg_seam('PREF_ON', $PROD_PREF_ON);
    my @r;
    @PREFNS = (); @PREFGET = ();
    for my $v (undef, 0, 1) {
        $PREFVAL = $v;
        push @r, scalar(eval { Plugins::SpotOn::ChristmasGreeting::logoWanted() }) // 'undef';
    }
    ok($r[0] eq '1', '100-01 LW-PROD pref value undef counts as on');
    ok($r[1] eq '0', '100-01 LW-PROD pref value 0 is off');
    ok($r[2] eq '1', '100-01 LW-PROD pref value 1 is on');
    ok(@PREFNS && !(grep { $_ ne 'plugin.spoton' } @PREFNS) && @PREFGET && !(grep { $_ ne 'christmasGreeting' } @PREFGET),
        '100-01 LW-PROD namespace plugin.spoton and key christmasGreeting')
        or diag(explain({ ns => \@PREFNS, keys => \@PREFGET }));
}

# --- LI: the decision is taken once (D-04) -------------------------------------------------------------------------
{
    my $PREF = 1;
    cg_seam('PREF_ON', sub { return !defined $PREF || $PREF ? 1 : 0 });
    my $NOW = local_epoch(2026, 12, 21, 12, 0, 0);
    cg_seam('NOW', sub { return $NOW });
    # the module's own default decide seam is the one under test here
    logo_set_decide($DEFAULT_DECIDE);
    logo_call('_resetForTest');
    ok(!defined logo_call('overrideIcon'), '100-01 LI-0 before init overrideIcon is undef');
    ok((logo_call('iconPath') // '') eq $ICON_NORMAL, '100-01 LI-0b before init iconPath is the normal icon');
    @LOG = ();
    logo_call('init');
    ok(logo_call('wanted'), '100-01 LI-1 init inside the window stores wanted=1');
    ok((logo_call('iconPath') // '') eq $ICON_XMAS && (logo_call('overrideIcon') // '') eq $ICON_XMAS,
        '100-01 LI-2 iconPath and overrideIcon are the Christmas icon');
    $NOW = local_epoch(2026, 7, 15, 12, 0, 0);
    $PREF = 0;
    ok(logo_call('wanted') && (logo_call('iconPath') // '') eq $ICON_XMAS && (logo_call('overrideIcon') // '') eq $ICON_XMAS,
        '100-01 LI-3 a later clock or pref change changes neither wanted nor iconPath nor overrideIcon');
    logo_call('init');
    ok(logo_call('wanted') && (logo_call('iconPath') // '') eq $ICON_XMAS, '100-01 LI-4 a second init keeps the stored value');
    # and the other way round: stored 0 stays 0
    logo_call('_resetForTest');
    logo_call('init');    # now: July, pref off
    ok(!logo_call('wanted') && (logo_call('iconPath') // '') eq $ICON_NORMAL && !defined logo_call('overrideIcon'),
        '100-01 LI-5 init outside the window stores wanted=0, normal icon, no override');
    $NOW = local_epoch(2026, 12, 21, 12, 0, 0); $PREF = 1;
    ok(!logo_call('wanted') && (logo_call('iconPath') // '') eq $ICON_NORMAL,
        '100-01 LI-6 a later change into the window does not switch the logo on before the next start');
}

# --- LI-FAIL: a dying decide seam gives the normal logo and one WARN ------------------------------------------------
{
    logo_set_decide(sub { die "boom\n" });
    logo_call('_resetForTest');
    @LOG = ();
    my $lived = eval { logo_call('init'); 1 };
    ok($lived && !logo_call('wanted'), '100-01 LI-FAIL-1 a dying decide seam gives wanted=0 and init does not die');
    ok((logo_call('iconPath') // '') eq $ICON_NORMAL && !defined logo_call('overrideIcon'), '100-01 LI-FAIL-2 normal icon, no override');
    my @w = warns();
    ok(@w == 1 && $w[0] =~ /^Christmas logo: failed stage=load\b/, '100-01 LI-FAIL-3 exactly one WARN "Christmas logo: failed stage=load"')
        or diag(explain(\@LOG));
}

# --- LN: names (research: Material derives the svg name from MTL_svg_<name>.png) ----------------------------------
{
    logo_set_decide(sub { return (1, 1, '2026-12-20') });
    logo_call('_resetForTest');
    logo_call('init');
    my $p = logo_call('iconPath') // '';
    ok($p =~ m{MTL_svg_[a-z0-9-]+\.png$}, '100-01 LN-1 the Christmas icon path has the Material form MTL_svg_<name>.png');
    my ($name) = $p =~ m{MTL_svg_([^.]*)\.};
    ok(defined $name && $name eq 'spoton-xmas', '100-01 LN-2 its Material name is spoton-xmas');
    ok(-f "$project_dir/Plugins/SpotOn/HTML/EN/$p", '100-01 LN-3 the Christmas icon file exists under HTML/EN');
    my $np = do { logo_call('_resetForTest'); logo_set_decide(sub { return (0, 0, '2026-07-15') }); logo_call('init'); logo_call('iconPath') // '' };
    ok($np eq $ICON_NORMAL && -f "$project_dir/Plugins/SpotOn/HTML/EN/$np", '100-01 LN-4 the normal icon path stays and its file exists');
    # the deploy destination's basename equals the Material name
    my $t = tempdir(CLEANUP => 1);
    logo_set_decide(sub { return (1, 1, '2026-12-20') });
    logo_call('_resetForTest'); logo_call('init');
    logo_call('deployMaterial', $IMG_DIR, catdir($t, 'material-skin', 'images'));
    ok(-f catfile($t, 'material-skin', 'images', "$name.svg"), '100-01 LN-5 the Material destination basename equals the name derived from the icon path');
}

# --- LP: Plugin.pm _pluginDataFor glue, compiled into a stub package ----------------------------------------------
my $plugin_src = slurp("$project_dir/Plugins/SpotOn/Plugin.pm") // '';
{
    my ($sub) = $plugin_src =~ /^(sub _pluginDataFor \{.*?^\})/ms;
    ok(defined $sub, '100-01 LP-0 Plugin.pm defines sub _pluginDataFor');
    {
        package StubBase;
        sub _pluginDataFor { my ($c, $k) = @_; return "base:$k" }
    }
    my $ok = 0;
    if (defined $sub) {
        $ok = eval "package StubPlugin; our \@ISA = ('StubBase'); $sub; 1";
    }
    ok($ok, '100-01 LP-1 the _pluginDataFor of Plugin.pm compiles in a stub package') or diag($@);
    logo_set_decide(sub { return (1, 1, '2026-12-20') });
    logo_call('_resetForTest'); logo_call('init');
    my $i  = $ok ? eval { StubPlugin->_pluginDataFor('icon') } : undef;
    my $v  = $ok ? eval { StubPlugin->_pluginDataFor('version') } : undef;
    my $b  = $ok ? eval { StubPlugin->_pluginDataFor('basedir') } : undef;
    ok(defined $i && $i eq $ICON_XMAS, '100-01 LP-2 key icon with the logo wanted gives the Christmas path');
    ok(defined $v && $v eq 'base:version' && defined $b && $b eq 'base:basedir',
        '100-01 LP-3 keys version and basedir reach LMS unchanged (base value) while the logo is wanted')
        or diag(explain({ v => $v, b => $b }));
    logo_set_decide(sub { return (0, 0, '2026-07-15') });
    logo_call('_resetForTest'); logo_call('init');
    my $i0 = $ok ? eval { StubPlugin->_pluginDataFor('icon') } : undef;
    ok(defined $i0 && $i0 eq 'base:icon', '100-01 LP-4 key icon without the logo gives the base value');
}

# --- LP-ORDER: Logo::init before the Material deploy and before SUPER::initPlugin ----------------------------------
{
    my $pi = index($plugin_src, 'Plugins::SpotOn::Logo::init();');
    my ($dm) = $plugin_src =~ /^(\s+_deployMaterialSkinIcon\(\);)/m;
    my $pd = defined $dm ? index($plugin_src, $dm) : -1;
    my $ps = index($plugin_src, '$class->SUPER::initPlugin(');
    ok($pi >= 0 && $pd >= 0 && $ps >= 0 && $pi < $pd && $pd < $ps,
        '100-01 LP-ORDER-1 Plugin.pm calls Logo::init before _deployMaterialSkinIcon() and before SUPER::initPlugin')
        or diag("init=$pi deploy=$pd super=$ps");
    ok($plugin_src =~ /^use Plugins::SpotOn::Logo \(\);/m, '100-01 LP-ORDER-2 Plugin.pm loads Plugins::SpotOn::Logo at compile time');
    my ($dsub) = $plugin_src =~ /^(sub _deployMaterialSkinIcon \{.*?^\})/ms;
    ok(defined $dsub && $dsub =~ /Plugins::SpotOn::Logo::deployMaterial\(/ && $dsub !~ /\bstat\(/,
        '100-01 LP-ORDER-3 _deployMaterialSkinIcon hands over to Logo::deployMaterial and has no mtime early return (D-04)');
}

# --- LG: ProtocolHandler getIcon ends in Logo::iconPath() ---------------------------------------------------------
{
    my $ph = slurp("$project_dir/Plugins/SpotOn/ProtocolHandler.pm") // '';
    my ($gi) = $ph =~ /^(sub getIcon \{.*?^\})/ms;
    ok(defined $gi && $gi =~ /return\s+Plugins::SpotOn::Logo::iconPath\(\);\s*\}\s*\z/,
        '100-01 LG-1 the last return of getIcon is Logo::iconPath()');
    ok(defined $gi && $gi !~ /['"][^'"]*SpotOn_MTL_svg[^'"]*['"]/, '100-01 LG-2 getIcon holds no quoted SpotOn_MTL_svg icon literal');
    ok($ph =~ /^use Plugins::SpotOn::Logo \(\);/m, '100-01 LG-3 ProtocolHandler loads Plugins::SpotOn::Logo');
}

# --- LD: deploy in a tempdir -------------------------------------------------------------------------------------------
{
    my $t = tempdir(CLEANUP => 1);
    my $src = catdir($t, 'src');
    mkdir $src or die;
    spew(catfile($src, 'spoton_material.svg'),      "<svg>base</svg>\n");
    spew(catfile($src, 'spoton-xmas_material.svg'), "<svg>xmas</svg>\n");
    my $dest = catdir($t, 'prefs', 'material-skin', 'images');
    my ($db, $dx) = (catfile($dest, 'spoton.svg'), catfile($dest, 'spoton-xmas.svg'));

    logo_set_decide(sub { return (1, 1, '2026-12-20') });
    logo_call('_resetForTest'); logo_call('init');
    @LOG = ();
    my $r = logo_call('deployMaterial', $src, $dest);
    ok(defined $r && $r eq 'ok' && (slurp($db) // '') eq "<svg>base</svg>\n" && (slurp($dx) // '') eq "<svg>xmas</svg>\n" && !warns(),
        '100-01 LD-1 wanted: spoton.svg and spoton-xmas.svg are created with the sources\' content (dest dir made)')
        or diag(explain({ ret => $r, log => \@LOG }));
    my @i = infos();
    ok(@i == 1 && $i[0] =~ /^Christmas logo: wanted=1 date=2026-12-20 pref=1 material=\w+ base=\w+$/,
        '100-01 LD-2 one INFO line "Christmas logo: wanted=1 date=<date> pref=1 material=<word> base=<word>"')
        or diag(explain(\@i));

    spew($dx, "old content\n");
    utime(1000000000, 1000000000, $dx);
    logo_call('deployMaterial', $src, $dest);
    ok((slurp($dx) // '') eq "<svg>xmas</svg>\n", '100-01 LD-3 a spoton-xmas.svg with other content is rewritten (content, not mtime, decides)');

    utime(1000000000, 1000000000, $dx, $db);
    @LOG = ();
    logo_call('deployMaterial', $src, $dest);
    ok((stat($dx))[9] == 1000000000 && (stat($db))[9] == 1000000000 && (slurp($dx) // '') eq "<svg>xmas</svg>\n",
        '100-01 LD-4 equal files are left alone (mtime unchanged)');

    # a newer source with the same content is no reason to copy, an older source with other content is
    spew(catfile($src, 'spoton-xmas_material.svg'), "<svg>xmas2</svg>\n");
    utime(900000000, 900000000, catfile($src, 'spoton-xmas_material.svg'));
    logo_call('deployMaterial', $src, $dest);
    ok((slurp($dx) // '') eq "<svg>xmas2</svg>\n", '100-01 LD-5 changed source content is deployed even if the source is older than the destination');

    my $lived = 0;
    # not wanted: a stale spoton-xmas.svg is NOT removed (100-03 A3-WR-01: Material stores the svg name of a pinned
    # tile, a missing file turns it into the dice icon) - it gets the normal logo's content; spoton.svg is kept
    logo_set_decide(sub { return (0, 0, '2026-12-27') });
    logo_call('_resetForTest'); logo_call('init');
    @LOG = ();
    $r = logo_call('deployMaterial', $src, $dest);
    ok(defined $r && $r eq 'ok' && -e $dx && (slurp($dx) // '') eq "<svg>base</svg>\n" && (slurp($db) // '') eq "<svg>base</svg>\n" && !warns(),
        '100-01 LD-6 not wanted: a stale spoton-xmas.svg keeps existing with the NORMAL logo\'s content and spoton.svg is kept (100-03 A3-WR-01)')
        or diag(explain({ ret => $r, log => \@LOG }));
    @i = infos();
    ok(@i == 1 && $i[0] =~ /^Christmas logo: wanted=0 date=2026-12-27 pref=0 material=\w+ base=\w+$/, '100-01 LD-7 the INFO line reports wanted=0 once')
        or diag(explain(\@i));
    unlink $dx;
    @LOG = ();
    $r = logo_call('deployMaterial', $src, $dest);
    ok(defined $r && $r eq 'ok' && !-e $dx && !warns(), '100-01 LD-8 not wanted and nothing stale: ok, no spoton-xmas.svg is created, no WARN');
    # 100-03 A3-WR-01 (LD-6b): a stale file whose normal source is gone -> failed with one WARN, never dies
    spew($dx, "<svg>xmas-old</svg>\n");
    my $nosrc = catdir($t, 'nosrc');
    mkdir $nosrc or die;
    @LOG = ();
    $lived = 0;
    $r = eval { my $x = logo_call('deployMaterial', $nosrc, $dest); $lived = 1; $x };
    my @w6 = warns();
    ok($lived && defined $r && $r eq 'failed' && @w6 == 1 && $w6[0] =~ /^Christmas logo: failed stage=deploy\b/ && (slurp($dx) // '') eq "<svg>xmas-old</svg>\n",
        '100-03 LD-6b not wanted, stale spoton-xmas.svg and no readable normal source: failed with one WARN, the file is left as it was, never dies')
        or diag(explain({ ret => $r, log => \@LOG }));
    unlink $dx;

    # a failing copy: the destination dir cannot be made (its parent is a regular file)
    logo_set_decide(sub { return (1, 1, '2026-12-20') });
    logo_call('_resetForTest'); logo_call('init');
    my $blocker = catfile($t, 'blocker');
    spew($blocker, "x");
    @LOG = ();
    $lived = 0;
    $r = eval { my $x = logo_call('deployMaterial', $src, catdir($blocker, 'images')); $lived = 1; $x };
    my @w = warns();
    ok($lived && defined $r && $r eq 'failed' && @w == 1 && $w[0] =~ /^Christmas logo: failed stage=deploy\b/,
        '100-01 LD-9 a failing copy returns failed with one WARN "Christmas logo: failed stage=deploy" and never dies')
        or diag(explain({ ret => $r, log => \@LOG }));

    # 100-03 A3-WR-03: a failed deploy of the Christmas svg gives the NORMAL logo (a stored icon path whose svg is
    # missing makes Material show the dice icon), like a load failure does. The decision is stored before the deploy.
    logo_set_decide(sub { return (1, 1, '2026-12-20') });
    my $dest11 = catdir($t, 'prefs11', 'material-skin', 'images');
    my $src11  = catdir($t, 'src11');
    mkdir $src11 or die;
    spew(catfile($src11, 'spoton_material.svg'), "<svg>base</svg>\n");    # no spoton-xmas_material.svg
    logo_call('_resetForTest'); logo_call('init');
    is(logo_call('iconPath'), 'plugins/SpotOn/html/images/SpotOn_MTL_svg_spoton-xmas.png', '100-03 LD-11 setup: wanted before the deploy');
    @LOG = ();
    $r = logo_call('deployMaterial', $src11, $dest11);
    @w = warns();
    ok(defined $r && $r eq 'failed' && @w == 1 && $w[0] =~ /^Christmas logo: failed stage=deploy\b/,
        '100-03 LD-11 a missing Christmas source: failed with one WARN') or diag(explain({ ret => $r, log => \@LOG }));
    ok(logo_call('wanted') == 0 && logo_call('iconPath') eq 'plugins/SpotOn/html/images/SpotOn_MTL_svg_spoton.png' && !defined logo_call('overrideIcon'),
        '100-03 LD-11 ... and the logo is the normal one (wanted 0, iconPath normal, no override)') or diag(explain(\@LOG));
    @i = infos();
    ok(@i == 1 && $i[0] =~ /^Christmas logo: wanted=0 date=2026-12-20 pref=1 material=failed base=\w+$/,
        '100-03 LD-11 ... and the INFO line says wanted=0 material=failed') or diag(explain(\@i));
    # the same when the destination dir cannot be made
    logo_call('_resetForTest'); logo_call('init');
    @LOG = ();
    $r = logo_call('deployMaterial', $src, catdir($blocker, 'images'));
    ok(defined $r && $r eq 'failed' && logo_call('wanted') == 0 && logo_call('iconPath') eq 'plugins/SpotOn/html/images/SpotOn_MTL_svg_spoton.png',
        '100-03 LD-12 an unusable destination dir: failed and the normal logo') or diag(explain({ ret => $r, log => \@LOG }));
    # and a good deploy keeps the Christmas logo
    logo_call('_resetForTest'); logo_call('init');
    $r = logo_call('deployMaterial', $src, catdir($t, 'prefs12', 'images'));
    ok(defined $r && $r eq 'ok' && logo_call('wanted') == 1 && logo_call('iconPath') eq 'plugins/SpotOn/html/images/SpotOn_MTL_svg_spoton-xmas.png',
        '100-03 LD-13 a good deploy keeps the Christmas logo');

    # the real sources of the repo
    my $real = catdir($t, 'real', 'images');
    logo_call('_resetForTest'); logo_call('init');
    @LOG = ();
    $r = logo_call('deployMaterial', $IMG_DIR, $real);
    ok(defined $r && $r eq 'ok'
        && (slurp(catfile($real, 'spoton.svg')) // 'a') eq (slurp("$IMG_DIR/spoton_material.svg") // 'b')
        && (slurp(catfile($real, 'spoton-xmas.svg')) // 'a') eq (slurp("$IMG_DIR/spoton-xmas_material.svg") // 'b'),
        '100-01 LD-10 the shipped Material sources are deployed byte for byte')
        or diag(explain({ ret => $r, log => \@LOG }));
}

# --- LS: static assets and D-02/D-03 ------------------------------------------------------------------------------------
{
    my $png = slurp("$IMG_DIR/SpotOn_MTL_svg_spoton-xmas.png") // '';
    my ($w, $h) = length($png) >= 24 && substr($png, 0, 8) eq "\x89PNG\r\n\x1a\n" ? unpack('x16NN', substr($png, 0, 24)) : (0, 0);
    ok($w == 256 && $h == 256, '100-01 LS-1 the Christmas tile is a 256x256 PNG');
    my $svg = slurp("$IMG_DIR/spoton-xmas_material.svg") // '';
    ok($svg ne '' && $svg !~ /#fff|white|style=|rgb\(|gradient/i, '100-01 LS-2 the Material SVG has no white, style, rgb or gradient fill');
    my @bad = grep { $_ !~ /"(?:#000|#000000|none)"$/ } $svg =~ /((?:fill|stroke)="[^"]*")/g;
    ok($svg ne '' && !@bad, '100-01 LS-3 every fill and stroke of the Material SVG is #000 or none') or diag(explain(\@bad));
    ok($svg =~ /viewBox="0 0 24 24"/, '100-01 LS-4 the Material SVG keeps the 24x24 viewBox');
    my $ix = slurp("$project_dir/Plugins/SpotOn/install.xml") // '';
    ok($ix =~ m{<icon>plugins/SpotOn/html/images/SpotOn_MTL_svg_spoton\.png</icon>}, '100-01 LS-5 install.xml keeps the normal icon (D-02)');
    my $logo = slurp("$project_dir/Plugins/SpotOn/Logo.pm") // '';
    ok($logo ne '' && $logo !~ /\b(?:MONTH|DAY_FROM|DAY_TO)\b/, '100-01 LS-6 Logo.pm defines no window constants of its own (D-03)');
    ok($logo ne '' && $logo !~ /^\s*use\s+(?!strict|warnings|constant|File::|Slim::Utils::Log)/m, '100-01 LS-7 Logo.pm uses only core modules and Slim::Utils::Log at compile time')
        or diag(join "\n", $logo =~ /^(\s*use\s+.*)$/mg);
}

done_testing();
