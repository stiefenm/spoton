package Plugins::SpotOn::Logo;

# 100-01 (D-01 .. D-04): the SpotOn logo of 20 to 26 December.
#
# The decision is taken ONCE, in init() at LMS start, and stored: the app menu icon (Plugin::_pluginDataFor), the
# fallback cover (ProtocolHandler::getIcon) and the Material tile (deployMaterial) all read the stored value, so a
# later clock or pref change shows only after the next LMS start (D-04). Switch and window come from
# ChristmasGreeting::logoWanted (D-03: no second setting, no copy of the window constants). install.xml and
# everything under Plugins/ stay as shipped (D-02): the Christmas files are new files with their own names.
#
# Compile-time dependencies: Slim::Utils::Log and core modules only (Plugin.pm and ProtocolHandler.pm `use` this).

use strict;
use warnings;

use File::Spec::Functions qw(catfile);
use Slim::Utils::Log;

use constant ICON_NORMAL => 'plugins/SpotOn/html/images/SpotOn_MTL_svg_spoton.png';
# Material derives its svg name from MTL_svg_<name>.png: "spoton-xmas" is served from <prefs>/material-skin/images/spoton-xmas.svg
use constant ICON_XMAS   => 'plugins/SpotOn/html/images/SpotOn_MTL_svg_spoton-xmas.png';
use constant SRC_NORMAL  => 'spoton_material.svg';
use constant DST_NORMAL  => 'spoton.svg';
use constant SRC_XMAS    => 'spoton-xmas_material.svg';
use constant DST_XMAS    => 'spoton-xmas.svg';

my $log = logger('plugin.spoton');

# Seam: (wanted, pref, date) in list context. ChristmasGreeting is required here, at run time and inside init's eval,
# so a load failure of the cosmetic module only costs the logo (the normal logo and one WARN).
our $DECIDE = sub {
    require Plugins::SpotOn::ChristmasGreeting;
    return Plugins::SpotOn::ChristmasGreeting::logoWanted();
};

my ($WANTED, $PREF, $DATE);

# init() -> 1 | 0: decide once; a stored value is kept (D-04).
sub init {
    return $WANTED if defined $WANTED;

    my ($want, $pref, $date) = (0, 0, '-');
    my $ok = eval { ($want, $pref, $date) = $DECIDE->(); 1 };
    if ($ok) {
        $WANTED = $want ? 1 : 0;
        $PREF   = $pref ? 1 : 0;
        $DATE   = defined $date ? $date : '-';
    }
    else {
        my $err = $@ || 'unknown error';
        $err =~ s/\s+\z//;
        $WANTED = 0;
        $PREF   = 0;
        $DATE   = '-';
        $log->warn("Christmas logo: failed stage=load error=$err");
    }
    return $WANTED;
}

sub wanted { return $WANTED ? 1 : 0 }

# iconPath() -> the menu path of the logo as stored (Christmas or normal): the fallback cover of getIcon.
sub iconPath { return $WANTED ? ICON_XMAS : ICON_NORMAL }

# overrideIcon() -> the Christmas path when wanted, else undef (the caller then keeps the stock install.xml value).
sub overrideIcon { return $WANTED ? ICON_XMAS : undef }

# deployMaterial($srcDir, $destDir) -> 'ok' | 'failed'
# spoton.svg as before; spoton-xmas.svg when wanted, a leftover one overwritten with the normal logo when not (never
# removed: stored Material references to it must resolve, 100-03 A3-WR-01). A file is copied when the
# destination is absent or its content differs (whole-file compare, never mtime, D-04). Never dies: every file
# system result is checked, the first failure is one WARN "Christmas logo: failed stage=deploy" and the result is 'failed'.
# One INFO line with the decision follows (plugin.spoton defaults to WARN: the line shows with INFO only).
sub deployMaterial {
    my ($srcDir, $destDir) = @_;
    my @errors;

    my $dirOk = eval {
        require File::Path;
        File::Path::make_path($destDir) unless -d $destDir;
        -d $destDir ? 1 : 0;
    };
    my ($base, $xmas) = ('failed', 'failed');
    if (!$dirOk) {
        push @errors, "cannot create $destDir" . ($@ ? ": $@" : '');
    }
    else {
        $base = _sync(catfile($srcDir, SRC_NORMAL), catfile($destDir, DST_NORMAL), \@errors);
        if ($WANTED) {
            $xmas = _sync(catfile($srcDir, SRC_XMAS), catfile($destDir, DST_XMAS), \@errors);
        }
        else {
            # 100-03 (review A3-WR-01): never remove it. Material stores the svg NAME of a pinned tile (and an LMS favorite
            # keeps the fallback cover path), so a missing file turns that tile into the dice icon. A leftover
            # spoton-xmas.svg gets the normal logo's content instead; without one nothing is created.
            my $stale = catfile($destDir, DST_XMAS);
            $xmas = -e $stale ? _sync(catfile($srcDir, SRC_NORMAL), $stale, \@errors) : 'none';
        }
    }

    # 100-03 (review A3-WR-03): the Christmas icon path is only usable with its svg in place. A failed Christmas
    # deploy (also an unusable destination dir) gives the normal logo, like a load failure does; Plugin.pm captures
    # the icon after this call (LP-ORDER-1).
    $WANTED = 0 if $WANTED && $xmas eq 'failed';

    if (@errors) {
        (my $msg = $errors[0]) =~ s/\s+\z//;
        $log->warn("Christmas logo: failed stage=deploy error=$msg");
    }
    if ($log->is_info) {
        $log->info(sprintf('Christmas logo: wanted=%d date=%s pref=%d material=%s base=%s',
            $WANTED ? 1 : 0, defined $DATE ? $DATE : '-', $PREF ? 1 : 0, $xmas, $base));
    }
    return @errors ? 'failed' : 'ok';
}

# _sync($src, $dest, \@errors) -> 'copied' | 'same' | 'failed'
sub _sync {
    my ($src, $dest, $errors) = @_;

    my $new = _slurp($src);
    if (!defined $new) {
        push @$errors, "cannot read $src";
        return 'failed';
    }
    my $old = -e $dest ? _slurp($dest) : undef;
    return 'same' if defined $old && $old eq $new;

    require File::Copy;
    if (!File::Copy::copy($src, $dest)) {
        push @$errors, "cannot copy $src to $dest: $!";
        return 'failed';
    }
    return 'copied';
}

sub _slurp {
    my ($path) = @_;
    open(my $fh, '<:raw', $path) or return undef;
    local $/;
    my $c = <$fh>;
    close $fh;
    return defined $c ? $c : '';
}

# test only: forget the stored decision
sub _resetForTest { ($WANTED, $PREF, $DATE) = (undef, undef, undef); return }

1;
