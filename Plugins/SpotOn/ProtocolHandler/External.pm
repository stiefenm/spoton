package Plugins::SpotOn::ProtocolHandler::External;

# 99.1-03 (D-30, D-31, GH #239): the stream handler of a podcast episode hosted outside Spotify.
# ProtocolHandler::scanUrl has LMS scan the publisher URL, getNextTrack sets this class as the song's
# handler. Transcoding, seek, redirects and skip are the inherited LMS behaviour; SpotOn only chooses the
# URL, names the scanned format, keeps its proxy setting and answers title and artwork itself.

use strict;
use warnings;

use base qw(Slim::Player::Protocols::HTTPS);

use Slim::Utils::Log;

my $log = logger('plugin.spoton');

# same as the LMS Podcast plugin: open the song's streamUrl, unless this is a redirect
sub new {
    my ($class, $args) = @_;
    $args->{url} = $args->{song}->streamUrl unless $args->{redir};
    if (main::INFOLOG && $log->is_info) {
        require Plugins::SpotOn::API::SpClient;
        $log->info('External: LMS opens the publisher stream itself (host '
            . Plugins::SpotOn::API::SpClient::_urlHost($args->{url}) . ') ('
            . Plugins::SpotOn::ProtocolHandler::_songMac($args->{song}) . ')');
    }
    return $class->SUPER::new($args);
}

# The format of the scanned publisher track, never LMS's url keyed content type: getFormatForURL answers
# 'soc' for the playlist url, and a cached 'soc' would pass the publisher bytes on as raw PCM (99.1-04 A1-CR-2)
sub formatOverride {
    my ($class, $song) = @_;
    return $song->currentTrack->content_type;
}

sub canDirectStreamSong {
    my ($class, $client, $song) = @_;
    if (Plugins::SpotOn::ProtocolHandler::_streamingModeIsProxy($client)) {
        main::INFOLOG && $log->is_info && $log->info('External: proxy setting in force, LMS streams the publisher file ('
            . Plugins::SpotOn::ProtocolHandler::_songMac($song) . ')');
        return 0;
    }
    return $class->SUPER::canDirectStreamSong($client, $song);
}

sub getMetadataFor {
    shift;
    return Plugins::SpotOn::ProtocolHandler->getMetadataFor(@_);
}

sub getIcon {
    shift;
    return Plugins::SpotOn::ProtocolHandler->getIcon(@_);
}

1;
