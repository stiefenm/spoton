# Changelog

All notable changes to SpotOn will be documented in this file.
Format based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

## [4.2.1-beta.6] - 2027-01-01

**Installing this beta.** This is the sixth beta of SpotOn 4.2.1. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you removed it, add it again under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.2.1beta6 as an update over 4.2.1beta5. Restart LMS after the update. Each entry below says which backend it is for.

### Added
- **Audiobooks in the SpotOn menus (both backends).** "New Search" has an "Audiobooks" section, and Library has its own "Audiobooks" entry for your saved books; "My Podcasts" no longer lists books. A book opens its chapter list. Chapters your account cannot play stay listed with "(not available)" and show a message instead of starting. While a chapter plays, its info menu offers "SpotOn: Go to Audiobook".
- **librespot: podcast episodes that Spotify does not host itself (for example Radio France) now play from the SpotOn menus.** SpotOn hands the publisher's audio file to LMS, which streams, seeks and skips it with its own means; the playlist entry keeps the Spotify title, cover and length. Starting such an episode from the Spotify app (Connect) does not work yet. ([#239](https://github.com/stiefenm/spoton/issues/239))

### Fixed
- **Soloist: after each start of a player's Soloist daemon (an LMS restart, or switching the backend to librespot and back), Spotify delivered OGG 160 instead of the quality set in SpotOn until SpotOn noticed it after three titles.** SpotOn now writes the quality setting once on every daemon start; a quality chosen for this player in the Spotify app is replaced by SpotOn's setting at the next daemon start. ([#254](https://github.com/stiefenm/spoton/issues/254))

## [4.2.1-beta.5] - 2026-12-28

**Installing this beta.** This is the fifth beta of SpotOn 4.2.1. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you removed it, add it again under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.2.1beta5 as an update over 4.2.1beta4. Restart LMS after the update. Each entry below says which backend it is for.

### Fixed
- **Soloist: the warning about a delivered quality below the player's setting (4.2.1-beta.4) also covers titles played from the Spotify app, contrary to the beta.4 notes.** Not covered: Spotify app titles that reach LMS without a track id, and titles whose quality line is too old in the log. With the SpotOn log level at Info, the log names the result of the check for each title.

### Changed
- **Library > Playlists (both backends): on a large library SpotOn now writes each playlist owner's name to its cache once per refresh instead of once per playlist, so a refresh does less disk work.**

## [4.2.1-beta.4] - 2026-12-27

**Installing this beta.** This is the fourth beta of SpotOn 4.2.1. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you removed it, add it again under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.2.1beta4 as an update over 4.2.1beta3. Restart LMS after the update. Each entry below says which backend it is for.

### Fixed
- **librespot: when Spotify refuses audio keys, SpotOn now stops (or pauses, with Spotify Connect) and shows the message once per stop.** Before, further refused titles could bring the same stop and message again.
- **Both backends: SpotOn no longer treats a Spotify address with a line break at its end as a valid one.**
- **Soloist: cleaning up the audio cache no longer holds up LMS when a player's Soloist daemon starts.** It now runs in small steps after the daemon has stopped, and in one go when LMS shuts down.

### Added
- **Soloist: a warning in the LMS log when Spotify keeps delivering below the player's quality setting.** It comes after three titles in a row, once per start of the player's daemon, and only for titles started from LMS, not from the Spotify app. If Spotify still has the same setting stored, SpotOn sends it once more. Nothing is shown on the player.
- **More log lines to diagnose problems such as https://github.com/stiefenm/spoton/issues/237.** With librespot, the daemon log now has millisecond time stamps, names the plugin, helper and librespot versions at start, says why a Spotify session ended and how long a refused stream request had waited. With Spotify Connect, the LMS log also records more about pause, seek and title changes.

### Changed
- **The librespot helper stays version 4.2.1, but it is a new build.** It writes the log lines described above.

### Known issues
- **librespot: a new try right after such a stop can, in rare cases, go without a new stop and message.** They come with a later try, or after the helper restarts.
- The known issues of 4.2.1-beta.2 below still apply.

## [4.2.1-beta.3] - 2026-12-24

**Installing this beta.** This is the third beta of SpotOn 4.2.1. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you removed it, add it again under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.2.1beta3 as an update over 4.2.1beta2. Restart LMS after the update. The changes are in the Spotify menus and apply to both backends, librespot and Soloist.

### Fixed
- **Library > Playlists: a click on a playlist opens that playlist, also on later pages of the list.** Before, a playlist could open or play a different one when a Spotify mix (Daily Mix, Discover Weekly, Release Radar) sat earlier in the library: these mixes are hidden from the list but were still counted.
- **Add to playlist: the track goes to the playlist that was picked.** Before, it could go to another playlist, for the same reason, or when a playlist was created or removed in the Spotify app while the list was open. A pick that no longer matches the list on the screen adds nothing and shows "Could not add to playlist": open the list again and pick once more. This happens when the list has been open for more than 30 minutes, or when it was opened a second time for the same track after the playlists changed.
- **Podcast episode lists: a click on an episode plays that episode.** Before, the episode above it could play, or the follow entry could open, when the list had been open for more than two minutes.

### Changed
- **The librespot helper stays version 4.2.1.** It is the same helper as in 4.2.1-beta.2.

### Known issues
- The known issues of 4.2.1-beta.2 below still apply.

## [4.2.1-beta.2] - 2026-12-24

**Installing this beta.** This is the second beta of SpotOn 4.2.1. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you removed it, add it again under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.2.1beta2 as an update over 4.2.1beta1. Restart LMS after the update. All changes are for librespot with Spotify Connect; Soloist is unchanged.

### Fixed
- **librespot with PCM and Spotify Connect: after a pause, in the Spotify app or in LMS, the player's buffer is filled again when playback resumes.** Before, every pause used up about a third of a second of the buffer and nothing refilled it, so after a few pauses the player ran with almost no reserve. The same applies to a Next after pauses. On our test setup the buffer no longer shrinks from pause to pause. OGG is not changed. Fixed, please confirm: https://github.com/stiefenm/spoton/issues/251
- **librespot with Spotify Connect: on a title that Spotify plays from another release of the same song, LMS no longer gets a change of title after the session came back, so the progress does not jump back to 0:00 and the duration stays right.** Fixed, please confirm: https://github.com/stiefenm/spoton/issues/252

### Changed
- **The librespot helper stays version 4.2.1.** It carries a librespot fix for a title that Spotify plays from another release of the same song, see https://github.com/stiefenm/spoton/issues/252.

### Known issues
- **librespot with PCM: a very short rest of the previous title, about 20 ms, can still be heard after Next.**
- **librespot with Spotify Connect: a pause in the Spotify app reaches the player about a third of a second later, because LMS fades the volume out first.** The player's buffer is now filled again after the pause; the delay itself is not changed.
- The known issues of 4.2.0 below still apply.

## [4.2.1-beta.1] - 2026-12-22

**Installing this beta.** This is the first beta of SpotOn 4.2.1. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you removed it, add it again under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.2.1beta1 as an update over 4.2.0. Restart LMS after the update. All changes are for librespot with Spotify Connect; Soloist is unchanged.

### Fixed
- **librespot with Spotify Connect: Play in the Spotify app after a longer pause in the app is no longer ignored.** Before, LMS could stop following the session after such a pause. Fixed, please confirm: https://github.com/stiefenm/spoton/issues/250
- **librespot with Spotify Connect: Play in LMS or Material after the paused session was moved to another device now brings the session back and continues where it was paused**, instead of waiting in buffering for minutes. Fixed, please confirm: https://github.com/stiefenm/spoton/issues/247
- **librespot with Spotify Connect: a new position set in LMS while the paused session is on another device is kept**, so Play continues from there once the session is back. Fixed, please confirm: https://github.com/stiefenm/spoton/issues/247
- **librespot with Spotify Connect: Previous, or another change of title or position, while paused no longer plays a piece of the old audio first when you press Play.** A pause with nothing changed still resumes at once. Fixed, please confirm: https://github.com/stiefenm/spoton/issues/247
- **librespot with Spotify Connect: on a title that Spotify plays from another release of the same song, a position set while the session was away is no longer lost when the session comes back, and Play after the title was reloaded during a pause no longer restarts the stream when nothing changed.** Found in our own tests of the fix for https://github.com/stiefenm/spoton/issues/247.
- **librespot with Spotify Connect: a rare stall without sound after a seek right after the session was taken back to the player is fixed.** Found in our own tests of the fix for https://github.com/stiefenm/spoton/issues/247.
- **librespot with PCM: Next starts the new title sooner again, about as fast as before 4.2.0.** Fixed, please confirm: https://github.com/stiefenm/spoton/issues/236
- **librespot with OGG: a Next that arrives just after the player asked for the new stream no longer plays a moment of the old title.** Fixed, please confirm: https://github.com/stiefenm/spoton/issues/236
- **librespot with OGG: pressing Previous several times while playing no longer empties the player's buffer step by step.** Fixed, please confirm: https://github.com/stiefenm/spoton/issues/236
- **librespot with Spotify Connect: the progress bar in Material follows a single Previous again** instead of running on for a few seconds. Fixed, please confirm: https://github.com/stiefenm/spoton/issues/236
- **librespot: when the Spotify session is on another device, the player's stream request is answered at once** instead of after up to 5 seconds.
- **librespot: taking a session back to the player is faster, and a hand-over from the Spotify app no longer ends the session early.** The librespot helper now carries two upstream librespot changes for hand-overs (https://github.com/librespot-org/librespot/pull/1885 and https://github.com/librespot-org/librespot/pull/1814). On our test setup the 3-second wait at a hand-over is gone, and the first sound after taking the session back came after about 1.7 seconds instead of about 5 seconds. Reported in https://github.com/stiefenm/spoton/issues/247.

### Changed
- **The librespot helper is version 4.2.1.**

### Known issues
- **librespot with PCM: a very short rest of the previous title, about 20 ms, can still be heard after Next.**
- **librespot with Spotify Connect: a pause in the Spotify app reaches the player about a third of a second later, because LMS fades the volume out first.** A reported emptying of the player's buffer during that time did not show on our test setup; this beta does not change it.
- The known issues of 4.2.0 below still apply.

## [4.2.0] - 2026-12-19

**SpotOn 4.2 is an update over 4.1.0 for both backends.** Soloist keeps a Connect-off player out of the Spotify app's device list, fills the reserve against the short silence at title ends, crossfades as set in the Spotify app and plays as loud as librespot. With librespot, Next, Play after moving the position while paused, and stop or clear in LMS behave better during a Spotify Connect session. The Christmas greeting and the Christmas logo are new, and the fixes of the eleven 4.2 betas are included. The plugin manager offers 4.2.0 as an update over 4.1.0 and over every 4.2 beta. Restart LMS after the update. The sections below sum up what changes when you come from 4.1.0; the 4.2 beta entries further down list every change in detail.

**Updating from 4.1.0.** Nothing to do: your settings, accounts and pairings are kept, and the backend stays as it is. If you tested the 4.2 betas, the beta repository offers 4.2.0 as well; you can keep the beta repository URL or remove it under **Settings > Plugins > Additional Repositories**.

**The Christmas logo is new in 4.2.0 and has no beta of its own.** The fixes marked "fixed, please confirm" shipped in betas without a confirmation from the reporter; please say in the linked issue whether they work for you.

### Added
- **Christmas logo** - From 20 to 26 December the SpotOn logo wears a Christmas decoration: in the app menu, on the SpotOn tile of Material Skin, and as the cover of titles that have no picture of their own. It follows the Christmas greeting switch in SpotOn Settings. The logo is chosen when LMS starts, so a change of the date or of the switch shows after the next LMS restart.
- **Christmas greeting** - From 20 to 26 December SpotOn now and then shows a short Christmas greeting when a title starts, and always for a Christmas song. While that title keeps playing, the greeting comes back every 60 seconds. Titles and album covers stay unchanged. You can switch it off in SpotOn Settings.
- **Soloist: an Unpair button for each player on the SpotOn settings page** - it removes the Spotify pairing of that player and restarts the player unpaired, so it can be paired again with the same or another account. Other players and settings stay as they are.

### Changed
- **Soloist: Spotify Connect off no longer leaves the player in the Spotify app** - a paired player with Spotify Connect switched off runs no daemon while it is idle and is not listed in the Spotify app's device list. SpotOn starts the daemon when you play from LMS and stops it again after about a minute of idle time, or when you switch the player off. Switching such a player off in the middle of a title and on again continues the title where it stopped, and a player whose Spotify login has expired stays in the device list after a failed play, so it can be paired again. This retires the known issue of 4.1.0 about a Connect-off player in the device list. Fixed, please confirm: https://github.com/stiefenm/spoton/issues/203
- **Soloist may play louder after the update** - with Volume Normalization off (the default) Soloist now plays as loud as librespot, about 2.7 to 7 dB louder than before this change (measured against 4.2.0beta8). Switch Volume Normalization on for Soloist's own, quieter and more even level. The setting now shows for both librespot and Soloist. A change takes effect at the next start of the Soloist daemon, which SpotOn waits for while the player is in use. Reported in https://github.com/stiefenm/spoton/issues/241.
- **Soloist: LMS's own player transition is switched off for Soloist titles** - the crossfade, fade-in and fade-out of the player in LMS no longer apply; the Crossfade setting in the Spotify app decides. With it off, titles from different albums can have a pause of about half a second between them. SpotOn cannot set Crossfade per player, because the setting in the Spotify app applies to the whole account.
- **Spotify Connect: a crossfade or other transition set for the player in LMS is no longer used for Spotify Connect titles** - titles started from SpotOn's menus in LMS keep the player's transition.
- **The diagnostic report shows when SpotOn last read the account's Crossfade setting** - for example `(read 2 h ago)`.
- **The help text of the streaming mode setting explains which players it applies to** - Direct only applies to PCM and, with librespot, OGG; grouped players, FLAC and MP3 always go through LMS.
- **The librespot helper is version 4.1.1** - it writes new diagnostic lines for title changes and stream requests.

### Fixed
- **Soloist: the daemon start no longer times out when the LMS data folder is on NFS or another network file system whose clock lags behind** - the check whether the daemon's port file is fresh no longer compares file times with the server clock. Fixed, please confirm: https://github.com/stiefenm/spoton/issues/244
- **librespot: Next from LMS or Material no longer plays a short piece of the previous track, also not right after a title started, and the new track starts sooner.** Pausing and then pressing play again can still play a short piece of the old position; this is tracked separately. Fixed, please confirm: https://github.com/stiefenm/spoton/issues/236
- **Soloist with Spotify Connect: fewer short silences before the next title after you moved the position** - SpotOn hands the player a few seconds of music in reserve before such a title end, also for two titles that play into each other and for a title whose Spotify file is shorter than the length LMS knows. The cases where the silence can remain are listed under Known issues. Fixed, please confirm: https://github.com/stiefenm/spoton/issues/213
- **librespot with Spotify Connect: Play after moving the position while paused continues from the new position**, also when the Connect session had moved away from the player and after moving back to 0:00. Fixed, please confirm: https://github.com/stiefenm/spoton/issues/247
- **librespot: stopping or clearing the LMS playlist during a Spotify Connect session now pauses the session in the Spotify app**, so Play in the app continues it in LMS again (before, LMS stayed stopped).
- **Soloist with direct streaming: a WiiM player, or any player that asks the stream address for LMS pages, no longer skips every title** - such a request was taken for a new stream and cut the running one off. It is now sent on to LMS, as in Proxy mode. Reported in https://github.com/stiefenm/spoton/issues/245.
- **Soloist with Crossfade on in the Spotify account: titles played from SpotOn's menus no longer end about 10 seconds early** - SpotOn now tells the fade apart from a real Next in the app, and Soloist crossfades into the next title of the LMS queue. Reported in https://github.com/stiefenm/spoton/issues/245.
- **Soloist: when the Spotify app hands a paused session to a player (for example right after its pairing), LMS no longer shows the player as playing at 0:00 without sound.**
- **Soloist: a stop or power-off while the first title is still being prepared wins** - the title no longer starts afterwards and the player is no longer switched on again.
- **Soloist with the Spotify app as remote: a title whose file is several seconds shorter than the length LMS knows no longer makes LMS skip the following title.** The end of such a title is marked with the time really left.
- **A large Spotify playlist played or added from SpotOn's menus or played from an LMS favourite is ready sooner** - SpotOn loads the titles in pages of 200 instead of 100. Reported in https://github.com/stiefenm/spoton/issues/238.

### Known issues
- **Soloist with Crossfade on: if the Spotify account still holds a paused session from earlier, the first title changes of a new Browse session can play without crossfade.**
- **Soloist with Crossfade off in the Spotify app: Soloist itself adds a half-second pause between titles from different albums.** It was measured at 500 ms; with normal music it is rarely noticeable.
- **Soloist with Spotify Connect: a title that ends less than 12 seconds after you moved the position in LMS can still be followed by the short silence.** SpotOn does not hand the player its reserve for such a title end.
- **Soloist with Spotify Connect: on a player that does not report its buffered audio correctly, the short silence can come back after about 30 titles in a row.** On such a player SpotOn limits the reserve it hands over, and every title end takes some of it away. The silence can then return until the next start, skip or seek in LMS.
- **Soloist with Spotify Connect: after a real loss of the reserve the next title end can still be followed by the short silence.** When the player loses its reserve right after SpotOn has filled it (a drop-out of the audio output, a reconnect to Spotify), SpotOn cannot tell that from a wrong report of the player. The next title end then gets only a small reserve, so the short silence can occur once, and the full reserve is back as soon as the report of the player shows the reserve again. When the reserve was lost completely, or a part of it is lost at every title end, SpotOn holds the reserve back until the next start, skip or seek in LMS. A seek in the Spotify app may do the same; that was not measured.
- **Soloist with Spotify Connect: a player that resamples its output gets no reserve.** SpotOn reads the buffer of such a player as fuller than it is, so the short silence can remain there.
- **Soloist with Spotify Connect: the progress display of the Spotify app runs ahead of the sound.** With the reserve the display runs about 3 seconds ahead of the sound as a rule, and up to about 4.5 seconds ahead after a jump in the title; on a player whose wrong buffer report SpotOn does not detect, it can be ahead by more.

## [4.2.0-beta.11] - 2026-12-18

**Installing this beta.** This is the eleventh beta of SpotOn 4.2. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you removed it, add it again under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.2.0beta11 as an update over 4.2.0beta10 and the earlier betas, and over 4.1.0. Restart LMS after the update.

### Fixed
- **Soloist: when the Spotify app hands a paused session to a player (for example right after its pairing), LMS no longer shows the player as playing at 0:00 without sound.**
- **Christmas greeting: the setting's help text now says that a greeted title shows the greeting again every 60 seconds.**
- **SpotOn Settings: the Volume Normalization setting was hidden when Soloist was selected.** It now shows for both librespot and Soloist.

### Known issues
- **Soloist with Crossfade on: if the Spotify account still holds a paused session from earlier, the first title changes of a new Browse session can play without crossfade.**
- **Soloist with Crossfade off in the Spotify app: Soloist itself adds a half-second pause between titles from different albums.** It was measured at 500 ms; with normal music it is rarely noticeable.
- **Soloist with Spotify Connect: a title that ends less than 12 seconds after you moved the position in LMS can still be followed by the short silence.** SpotOn does not hand the player its reserve for such a title end.
- **Soloist with Spotify Connect: on a player that does not report its buffered audio correctly, the short silence can come back after about 30 titles in a row.** On such a player SpotOn limits the reserve it hands over, and every title end takes some of it away. The silence can then return until the next start, skip or seek in LMS.
- **Soloist with Spotify Connect: after a real loss of the reserve the next title end can still be followed by the short silence.** When the player loses its reserve right after SpotOn has filled it (a drop-out of the audio output, a reconnect to Spotify), SpotOn cannot tell that from a wrong report of the player. The next title end then gets only a small reserve, so the short silence can occur once, and the full reserve is back as soon as the report of the player shows the reserve again. When the reserve was lost completely, or a part of it is lost at every title end, SpotOn holds the reserve back until the next start, skip or seek in LMS. A seek in the Spotify app may do the same; that was not measured.
- **Soloist with Spotify Connect: a player that resamples its output gets no reserve.** SpotOn reads the buffer of such a player as fuller than it is, so the short silence can remain there.
- **Soloist with Spotify Connect: the progress display of the Spotify app runs ahead of the sound.** With the reserve the display runs about 3 seconds ahead of the sound as a rule, and up to about 4.5 seconds ahead after a jump in the title; on a player whose wrong buffer report SpotOn does not detect, it can be ahead by more.

## [4.2.0-beta.10] - 2026-12-16

**Installing this beta.** This is the tenth beta of SpotOn 4.2. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you removed it, add it again under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.2.0beta10 as an update over 4.2.0beta9 and the earlier betas, and over 4.1.0. Restart LMS after the update.

### Added
- **Christmas greeting** - From 20 to 26 December SpotOn now and then shows a short Christmas greeting when a title starts, and always for a Christmas song. While that title keeps playing, the greeting comes back every 60 seconds. Titles and album covers stay unchanged. You can switch it off in SpotOn Settings.

### Known issues
- **Soloist with Crossfade on: a Next in the Spotify app while the fade is running can skip one title too many.**
- **Soloist: when the Spotify app hands a paused session to a player right after its pairing, LMS can show the player as playing at 0:00 while nothing plays.**
- **Soloist with Spotify Connect: a title that ends less than 12 seconds after you moved the position in LMS can still be followed by the short silence.** SpotOn does not hand the player its reserve for such a title end.
- **Soloist with Spotify Connect: on a player that does not report its buffered audio correctly, the short silence can come back after about 30 titles in a row.** On such a player SpotOn limits the reserve it hands over, and every title end takes some of it away. The silence can then return until the next start, skip or seek in LMS.
- **Soloist with Spotify Connect: after a real loss of the reserve the next title end can still be followed by the short silence.** When the player loses its reserve right after SpotOn has filled it (a drop-out of the audio output, a reconnect to Spotify), SpotOn cannot tell that from a wrong report of the player. The next title end then gets only a small reserve, so the short silence can occur once, and the full reserve is back as soon as the report of the player shows the reserve again. When the reserve was lost completely, or a part of it is lost at every title end, SpotOn holds the reserve back until the next start, skip or seek in LMS. A seek in the Spotify app may do the same; that was not measured.
- **Soloist with Spotify Connect: a player that resamples its output gets no reserve.** SpotOn reads the buffer of such a player as fuller than it is, so the short silence can remain there.
- **Soloist with Spotify Connect: the progress display of the Spotify app runs ahead of the sound.** With the reserve the display runs about 3 seconds ahead of the sound as a rule, and up to about 4.5 seconds ahead after a jump in the title; on a player whose wrong buffer report SpotOn does not detect, it can be ahead by more.

## [4.2.0-beta.9] - 2026-12-16

**Installing this beta.** This is the ninth beta of SpotOn 4.2. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you removed it, add it again under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.2.0beta9 as an update over 4.2.0beta8 and the earlier betas, and over 4.1.0. Restart LMS after the update.

### Fixed
- **Soloist with Crossfade on in the Spotify account: titles played from SpotOn's menus no longer end about 10 seconds early** - SpotOn took the start of the fade for a skip in the Spotify app and moved LMS on. It now tells the fade apart from a real Next in the app, and Soloist crossfades into the next title of the LMS queue. Reported in https://github.com/stiefenm/spoton/issues/245.
- **Soloist was quieter than librespot** - SpotOn's Volume Normalization setting now also switches Soloist's own normalisation. Reported in https://github.com/stiefenm/spoton/issues/241.

### Changed
- **Soloist may play louder after the update** - with Volume Normalization off (the default) Soloist now plays as loud as librespot, about 2.7 to 7 dB louder than in 4.2.0beta8. Switch Volume Normalization on for Soloist's own, quieter and more even level. A change takes effect at the next start of the Soloist daemon, which SpotOn waits for while the player is in use. A newly paired player gets the setting through one restart of its Soloist daemon after the pairing.
- **Soloist: LMS's own player transition is switched off for Soloist titles** - the crossfade, fade-in and fade-out of the player in LMS no longer apply; the Crossfade setting in the Spotify app decides. With it off, titles from different albums can have a pause of about half a second between them.
- **Soloist: SpotOn cannot set Crossfade per player** - the Crossfade setting in the Spotify app applies to the whole account, so it is the same on every player of that account. The help text of the Soloist quality setting and TROUBLESHOOTING say so.
- **The settings notice about Crossfade is removed** - with the fix above, Crossfade on in the Spotify account needs no action any more.
- **The diagnostic report shows when SpotOn last read the account's Crossfade setting** - for example `(read 2 h ago)`, and it reads the setting again first when that is more than a day ago.
- **The help text of the streaming mode setting explains which players it applies to** - Direct only applies to PCM and, with librespot, OGG; grouped players, FLAC and MP3 always go through LMS.

### Known issues
- **Soloist with Crossfade on: a Next in the Spotify app while the fade is running can skip one title too many.**
- **Soloist: when the Spotify app hands a paused session to a player right after its pairing, LMS can show the player as playing at 0:00 while nothing plays.**
- **Soloist with Spotify Connect: a title that ends less than 12 seconds after you moved the position in LMS can still be followed by the short silence.** SpotOn does not hand the player its reserve for such a title end.
- **Soloist with Spotify Connect: on a player that does not report its buffered audio correctly, the short silence can come back after about 30 titles in a row.** On such a player SpotOn limits the reserve it hands over, and every title end takes some of it away. The silence can then return until the next start, skip or seek in LMS.
- **Soloist with Spotify Connect: after a real loss of the reserve the next title end can still be followed by the short silence.** When the player loses its reserve right after SpotOn has filled it (a drop-out of the audio output, a reconnect to Spotify), SpotOn cannot tell that from a wrong report of the player. The next title end then gets only a small reserve, so the short silence can occur once, and the full reserve is back as soon as the report of the player shows the reserve again. When the reserve was lost completely, or a part of it is lost at every title end, SpotOn holds the reserve back until the next start, skip or seek in LMS. A seek in the Spotify app may do the same; that was not measured.
- **Soloist with Spotify Connect: a player that resamples its output gets no reserve.** SpotOn reads the buffer of such a player as fuller than it is, so the short silence can remain there.
- **Soloist with Spotify Connect: the progress display of the Spotify app runs ahead of the sound.** With the reserve the display runs about 3 seconds ahead of the sound as a rule, and up to about 4.5 seconds ahead after a jump in the title; on a player whose wrong buffer report SpotOn does not detect, it can be ahead by more.

## [4.2.0-beta.8] - 2026-12-11

**Installing this beta.** This is the eighth beta of SpotOn 4.2. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you removed it, add it again under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.2.0beta8 as an update over 4.2.0beta7 and the earlier betas, and over 4.1.0. Restart LMS after the update.

### Fixed
- **Soloist: when LMS knows a title as shorter than its Spotify file, the end of the title is marked with the time really left** - the change to the next title is then prepared as for any other title.
- **Soloist with the Spotify app as remote: a title whose file is several seconds shorter than the length LMS knows no longer makes LMS skip the following title** - this happened when the title ended by itself.
- **Soloist with Spotify Connect: the audio reserve before a title change is filled against the time really left** - this applies when the length LMS knows is shorter than the file.

### Known issues
- **Soloist with Spotify Connect: a title that ends less than 12 seconds after you moved the position in LMS can still be followed by the short silence.** SpotOn does not hand the player its reserve for such a title end.
- **Soloist with Spotify Connect: on a player that does not report its buffered audio correctly, the short silence can come back after about 30 titles in a row.** On such a player SpotOn limits the reserve it hands over, and every title end takes some of it away. The silence can then return until the next start, skip or seek in LMS.
- **Soloist with Spotify Connect: after a real loss of the reserve the next title end can still be followed by the short silence.** When the player loses its reserve right after SpotOn has filled it (a drop-out of the audio output, a reconnect to Spotify), SpotOn cannot tell that from a wrong report of the player. The next title end then gets only a small reserve, so the short silence can occur once, and the full reserve is back as soon as the report of the player shows the reserve again. When the reserve was lost completely, or a part of it is lost at every title end, SpotOn holds the reserve back until the next start, skip or seek in LMS. A seek in the Spotify app may do the same; that was not measured.
- **Soloist with Spotify Connect: a player that resamples its output gets no reserve.** SpotOn reads the buffer of such a player as fuller than it is, so the short silence can remain there.
- **Soloist with Spotify Connect: the progress display of the Spotify app runs ahead of the sound.** With the reserve the display runs about 3 seconds ahead of the sound as a rule, and up to about 4.5 seconds ahead after a jump in the title; on a player whose wrong buffer report SpotOn does not detect, it can be ahead by more.

## [4.2.0-beta.7] - 2026-12-10

**Installing this beta.** This is the seventh beta of SpotOn 4.2. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you removed it, add it again under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.2.0beta7 as an update over 4.2.0beta6 and the earlier betas, and over 4.1.0. Restart LMS after the update.

### Fixed
- **Soloist with direct streaming: a WiiM player, or any player that asks the stream address for LMS pages, no longer skips every title** - such a request was taken for a new stream and cut the running one off. It is now sent on to LMS, as in Proxy mode. Reported in https://github.com/stiefenm/spoton/issues/245.

### Changed
- **Soloist: a new request for a title replaces the running one again** - two earlier changes are taken back, because they were built for a cause that turned out to be wrong. One is the beta.4 copy of the running stream for a player that asks again for the same title. The other is the beta.6 answer to a late second request for the same title. See https://github.com/stiefenm/spoton/issues/245.

### Added
- **Soloist: an Unpair button for each player on the SpotOn settings page** - it removes the Spotify pairing of that player and restarts the player unpaired, so it can be paired again with the same or another account. Other players and settings stay as they are.

### Known issues
- **Soloist with Spotify Connect: a title that ends less than 12 seconds after you moved the position in LMS can still be followed by the short silence.** SpotOn does not hand the player its reserve for such a title end.
- **Soloist with Spotify Connect: on a player that does not report its buffered audio correctly, the short silence can come back after about 30 titles in a row.** On such a player SpotOn limits the reserve it hands over, and every title end takes some of it away. The silence can then return until the next start, skip or seek in LMS.
- **Soloist with Spotify Connect: after a real loss of the reserve the next title end can still be followed by the short silence.** When the player loses its reserve right after SpotOn has filled it (a drop-out of the audio output, a reconnect to Spotify), SpotOn cannot tell that from a wrong report of the player. The next title end then gets only a small reserve, so the short silence can occur once, and the full reserve is back as soon as the report of the player shows the reserve again. When the reserve was lost completely, or a part of it is lost at every title end, SpotOn holds the reserve back until the next start, skip or seek in LMS. A seek in the Spotify app may do the same; that was not measured.
- **Soloist with Spotify Connect: a player that resamples its output gets no reserve.** SpotOn reads the buffer of such a player as fuller than it is, so the short silence can remain there.
- **Soloist with Spotify Connect: the progress display of the Spotify app runs ahead of the sound.** With the reserve the display runs about 3 seconds ahead of the sound as a rule, and up to about 4.5 seconds ahead after a jump in the title; on a player whose wrong buffer report SpotOn does not detect, it can be ahead by more.

## [4.2.0-beta.6] - 2026-12-09

**Installing this beta.** This is the sixth beta of SpotOn 4.2. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you removed it, add it again under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.2.0beta6 as an update over 4.2.0beta5 and the earlier betas, and over 4.1.0. Restart LMS after the update.

### Fixed
- **Soloist: a player that opens a title twice no longer loses the first request** - when a second request for the same title arrives while the first one is still being read, the late request is now answered instead of closed. Reported in https://github.com/stiefenm/spoton/issues/245.
- **Soloist with Crossfade on for the Spotify account: SpotOn now detects and reports it** - with Crossfade on, titles played from SpotOn's menus can end about 10 seconds early. SpotOn now shows a notice on its settings page and a line in the diagnostic report. You have to switch Crossfade off in the Spotify app; SpotOn does not change your account setting. Reported in https://github.com/stiefenm/spoton/issues/245.
- **Soloist: a stop or power-off while the first title is still being prepared wins** - when you stop the player or switch it off right after starting a title, before Soloist is ready, the title no longer starts afterwards and the player is no longer switched on again.
- **Spotify Connect with librespot: Next right after a title started no longer plays a piece of the previous title** - a skip that arrives shortly after the new stream started now counts. The daemon also writes new diagnostic lines for title changes and stream requests. The librespot helper in this beta is version 4.1.1. Reported in https://github.com/stiefenm/spoton/issues/236 and https://github.com/stiefenm/spoton/issues/237.
- **Spotify Connect with librespot: Play after a paused seek also works when the session had moved away** - when the Connect session left the player while it was paused, Play in LMS now still reaches the daemon and Spotify continues. Play after moving back to 0:00 while paused now also continues instead of doing nothing. Reported in https://github.com/stiefenm/spoton/issues/247.

### Known issues
- **Soloist with Spotify Connect: a title that ends less than 12 seconds after you moved the position in LMS can still be followed by the short silence.** SpotOn does not hand the player its reserve for such a title end.
- **Soloist with Spotify Connect: on a player that does not report its buffered audio correctly, the short silence can come back after about 30 titles in a row.** On such a player SpotOn limits the reserve it hands over, and every title end takes some of it away. The silence can then return until the next start, skip or seek in LMS.
- **Soloist with Spotify Connect: after a real loss of the reserve the next title end can still be followed by the short silence.** When the player loses its reserve right after SpotOn has filled it (a drop-out of the audio output, a reconnect to Spotify), SpotOn cannot tell that from a wrong report of the player. The next title end then gets only a small reserve, so the short silence can occur once, and the full reserve is back as soon as the report of the player shows the reserve again. When the reserve was lost completely, or a part of it is lost at every title end, SpotOn holds the reserve back until the next start, skip or seek in LMS. A seek in the Spotify app may do the same; that was not measured.
- **Soloist with Spotify Connect: a player that resamples its output gets no reserve.** SpotOn reads the buffer of such a player as fuller than it is, so the short silence can remain there.
- **Soloist with Spotify Connect: the progress display of the Spotify app runs ahead of the sound.** With the reserve the display runs about 3 seconds ahead of the sound as a rule, and up to about 4.5 seconds ahead after a jump in the title; on a player whose wrong buffer report SpotOn does not detect, it can be ahead by more.

## [4.2.0-beta.5] - 2026-12-08

**Installing this beta.** This is the fifth beta of SpotOn 4.2. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you removed it, add it again under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.2.0beta5 as an update over 4.2.0beta4, over 4.2.0beta3, over 4.2.0beta2, over 4.2.0beta1 and over 4.1.0. Restart LMS after the update.

### Fixed
- **Spotify Connect with librespot: Play after moving the position while paused continues from the new position** - when a Connect session was paused in LMS, the position was moved (for example with the progress bar in Material) and Play was pressed, the player stayed at 0:00 and Spotify did not continue. Play now resumes Spotify from the new position, and a plain pause and play still sends play only once. Reported in https://github.com/stiefenm/spoton/issues/247.

### Known issues
- **Soloist with Spotify Connect: a title that ends less than 12 seconds after you moved the position in LMS can still be followed by the short silence.** SpotOn does not hand the player its reserve for such a title end.
- **Soloist with Spotify Connect: on a player that does not report its buffered audio correctly, the short silence can come back after about 30 titles in a row.** On such a player SpotOn limits the reserve it hands over, and every title end takes some of it away. The silence can then return until the next start, skip or seek in LMS.
- **Soloist with Spotify Connect: after a real loss of the reserve the next title end can still be followed by the short silence.** When the player loses its reserve right after SpotOn has filled it (a drop-out of the audio output, a reconnect to Spotify), SpotOn cannot tell that from a wrong report of the player. The next title end then gets only a small reserve, so the short silence can occur once, and the full reserve is back as soon as the report of the player shows the reserve again. When the reserve was lost completely, or a part of it is lost at every title end, SpotOn holds the reserve back until the next start, skip or seek in LMS. A seek in the Spotify app may do the same; that was not measured.
- **Soloist with Spotify Connect: a player that resamples its output gets no reserve.** SpotOn reads the buffer of such a player as fuller than it is, so the short silence can remain there.
- **Soloist with Spotify Connect: the progress display of the Spotify app runs ahead of the sound.** With the reserve the display runs about 3 seconds ahead of the sound as a rule, and up to about 4.5 seconds ahead after a jump in the title; on a player whose wrong buffer report SpotOn does not detect, it can be ahead by more.

## [4.2.0-beta.4] - 2026-12-07

**Installing this beta.** This is the fourth beta of SpotOn 4.2. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you removed it, add it again under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.2.0beta4 as an update over 4.2.0beta3, over 4.2.0beta2, over 4.2.0beta1 and over 4.1.0. Restart LMS after the update.

### Fixed
- **A player that asks for the same title two or three times in a row no longer has every title cut off after a moment** - this concerns Soloist with the stream format PCM and the direct path. When a player asks again for the title it is already playing, within the first seconds and from the same address, the new request now gets a copy of the running stream and the first one keeps playing, instead of the first one being closed. If the first request ends, the copy carries on without a gap. A seek, the next title or another player still take the stream over as before. Reported in https://github.com/stiefenm/spoton/issues/245.
- **Soloist with Spotify Connect switched off: a paused title whose start then failed can keep its place** - when the start of a paused title gets no answer within 20 seconds, or the player's daemon is stopped during the start, LMS still moves on to the next title as before. If you play the paused title again right away, while LMS is still trying to start the next title (about 20 seconds), or if it was the last or only title in the queue, it continues where it stopped instead of from the beginning. Once the next title has started, or has failed to start as well, going back to the paused one starts it from the beginning, as in beta.3.
- **Soloist with Spotify Connect switched off: the place of a paused title also survives when the player's daemon goes away while the player is switched off** - this covers a daemon that crashed, a player that was renamed and an update of the Soloist program that stops an idle daemon, not only the stop about a minute after the player was switched off. The title continues where it stopped when the player is switched on again.
- **A large Spotify playlist played from an LMS favourite is loaded in pages of 200 titles** - SpotOn now loads it the same way as when the playlist is played from SpotOn's menus, instead of in pages of 100.

### Known issues
- **Soloist with Spotify Connect: a title that ends less than 12 seconds after you moved the position in LMS can still be followed by the short silence.** SpotOn does not hand the player its reserve for such a title end.
- **Soloist with Spotify Connect: on a player that does not report its buffered audio correctly, the short silence can come back after about 30 titles in a row.** On such a player SpotOn limits the reserve it hands over, and every title end takes some of it away. The silence can then return until the next start, skip or seek in LMS.
- **Soloist with Spotify Connect: after a real loss of the reserve the next title end can still be followed by the short silence.** When the player loses its reserve right after SpotOn has filled it (a drop-out of the audio output, a reconnect to Spotify), SpotOn cannot tell that from a wrong report of the player. The next title end then gets only a small reserve, so the short silence can occur once, and the full reserve is back as soon as the report of the player shows the reserve again. When the reserve was lost completely, or a part of it is lost at every title end, SpotOn holds the reserve back until the next start, skip or seek in LMS. A seek in the Spotify app may do the same; that was not measured.
- **Soloist with Spotify Connect: a player that resamples its output gets no reserve.** SpotOn reads the buffer of such a player as fuller than it is, so the short silence can remain there.
- **Soloist with Spotify Connect: the progress display of the Spotify app runs ahead of the sound.** With the reserve the display runs about 3 seconds ahead of the sound as a rule, and up to about 4.5 seconds ahead after a jump in the title; on a player whose wrong buffer report SpotOn does not detect, it can be ahead by more.

## [4.2.0-beta.3] - 2026-12-06

**Installing this beta.** This is the third beta of SpotOn 4.2. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you removed it, add it again under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.2.0beta3 as an update over 4.2.0beta2, over 4.2.0beta1 and over 4.1.0. Restart LMS after the update.

### Fixed
- **Soloist with Spotify Connect switched off: switching the player off in the middle of a title and on again continues the title where it stopped** - this also holds after SpotOn has stopped the player's daemon about a minute after the player was switched off. The title no longer has to be started again from the menus. ([#203](https://github.com/stiefenm/spoton/issues/203))
- **Soloist with Spotify Connect switched off: a player whose Spotify login has expired stays in the Spotify app's device list after a failed play, so it can be selected there and paired again** - SpotOn now leaves the daemon of such a player running instead of stopping it as idle. ([#203](https://github.com/stiefenm/spoton/issues/203))
- **A large Spotify playlist played or added from SpotOn's menus is ready sooner** - SpotOn now loads the titles of the playlist in pages of 200 instead of 100. On a Raspberry Pi 3B+, with playlists of 2500 to 3500 titles, playback starts and the queue is complete about 2 to 4.5 seconds sooner. The single pause in which LMS stops answering while the titles go into the queue (10 to 18 seconds for 2500 to 3500 titles on that computer) is unchanged; it is still being worked on. ([#238](https://github.com/stiefenm/spoton/issues/238))

### Known issues
- **Soloist with Spotify Connect: a title that ends less than 12 seconds after you moved the position in LMS can still be followed by the short silence.** SpotOn does not hand the player its reserve for such a title end.
- **Soloist with Spotify Connect: on a player that does not report its buffered audio correctly, the short silence can come back after about 30 titles in a row.** On such a player SpotOn limits the reserve it hands over, and every title end takes some of it away. The silence can then return until the next start, skip or seek in LMS.
- **Soloist with Spotify Connect: after a real loss of the reserve the next title end can still be followed by the short silence.** When the player loses its reserve right after SpotOn has filled it (a drop-out of the audio output, a reconnect to Spotify), SpotOn cannot tell that from a wrong report of the player. The next title end then gets only a small reserve, so the short silence can occur once, and the full reserve is back as soon as the report of the player shows the reserve again. When the reserve was lost completely, or a part of it is lost at every title end, SpotOn holds the reserve back until the next start, skip or seek in LMS. A seek in the Spotify app may do the same; that was not measured.
- **Soloist with Spotify Connect: a player that resamples its output gets no reserve.** SpotOn reads the buffer of such a player as fuller than it is, so the short silence can remain there.
- **Soloist with Spotify Connect: the progress display of the Spotify app runs ahead of the sound.** With the reserve the display runs about 3 seconds ahead of the sound as a rule, and up to about 4.5 seconds ahead after a jump in the title; on a player whose wrong buffer report SpotOn does not detect, it can be ahead by more.

## [4.2.0-beta.2] - 2026-12-04

**Installing this beta.** This is the second beta of SpotOn 4.2. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you removed it, add it again under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.2.0beta2 as an update over 4.2.0beta1 and over 4.1.0. Restart LMS after the update.

### Fixed
- **Soloist with Spotify Connect: fewer short silences before the next title after you moved the position** - with Soloist and Spotify Connect, a title that ended on its own after you had moved the position could be followed by a short silence before the next title. SpotOn now hands the player a few seconds of music in reserve before such a title end. The cases where the silence can remain are listed under Known issues. ([#213](https://github.com/stiefenm/spoton/issues/213))
- **Spotify Connect: the reserve against a short silence now also covers two titles that play into each other without a pause** - when an album plays two titles straight into each other, SpotOn could miss the end of the second one and leave out the reserve it builds up against a short silence at the next title change; it now recognises that title end as well.

### Changed
- **Spotify Connect: a crossfade or other transition set for the player in LMS is no longer used for Spotify Connect titles** - while the player plays a Spotify Connect session, SpotOn has LMS start each title without the transition, so the reserve SpotOn builds up against a short silence at a title change is not used up. Titles started from SpotOn's menus in LMS (Browse, Search, Library) keep the player's transition.

### Known issues
- **Soloist with Spotify Connect: a title that ends less than 12 seconds after you moved the position in LMS can still be followed by the short silence.** SpotOn does not hand the player its reserve for such a title end.
- **Soloist with Spotify Connect: on a player that does not report its buffered audio correctly, the short silence can come back after about 30 titles in a row.** On such a player SpotOn limits the reserve it hands over, and every title end takes some of it away. The silence can then return until the next start, skip or seek in LMS.
- **Soloist with Spotify Connect: after a real loss of the reserve the next title end can still be followed by the short silence.** When the player loses its reserve right after SpotOn has filled it (a drop-out of the audio output, a reconnect to Spotify), SpotOn cannot tell that from a wrong report of the player. The next title end then gets only a small reserve, so the short silence can occur once, and the full reserve is back as soon as the report of the player shows the reserve again. When the reserve was lost completely, or a part of it is lost at every title end, SpotOn holds the reserve back until the next start, skip or seek in LMS. A seek in the Spotify app may do the same; that was not measured.
- **Soloist with Spotify Connect: a player that resamples its output gets no reserve.** SpotOn reads the buffer of such a player as fuller than it is, so the short silence can remain there.
- **Soloist with Spotify Connect: the progress display of the Spotify app runs ahead of the sound.** With the reserve the display runs about 3 seconds ahead of the sound as a rule, and up to about 4.5 seconds ahead after a jump in the title; on a player whose wrong buffer report SpotOn does not detect, it can be ahead by more.
- **Soloist with Spotify Connect switched off: switching the player off in the middle of a title loses the position.** About a minute after the player is switched off, SpotOn stops its daemon. Switching the player on again then does not continue the paused title where it stopped; it may play the next title or start the title over, and in some cases a title may start on the switched-off player for about a minute. To avoid it for now, stop playback (not just pause it) before switching the player off, or keep Spotify Connect switched on for that player. A fix is planned for the next beta. ([#203](https://github.com/stiefenm/spoton/issues/203))
- **Soloist with Spotify Connect switched off: a player whose Spotify login has expired cannot be paired again** while Connect is off, because its daemon only runs during playback. Switch Spotify Connect on for that player, pair it in the Spotify app, then switch Connect off again.

## [4.2.0-beta.1] - 2026-12-02

**Installing this beta.** This is the first beta of SpotOn 4.2. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you removed it after 4.1.0, add it again under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.2.0beta1 as an update over 4.1.0. Restart LMS after the update.

### Changed
- **Soloist: Spotify Connect off no longer leaves the player in the Spotify app** - a paired player with Spotify Connect switched off now runs no daemon while it is idle and is not listed in the Spotify app's device list. SpotOn starts the daemon when you play from LMS and stops it again after about a minute of idle time, or when you switch the player off; either way the player leaves the Spotify app's device list, and your next play starts it again. The Status page and SpotOn Settings show such a player as "idle, starts on playback" instead of a stopped daemon, and the note next to the Connect switch describes this. This retires the known issue of 4.1.0 that a Connect-off player stays in the device list while its daemon runs. A player that is not paired yet stays listed so that it can be paired. ([#203](https://github.com/stiefenm/spoton/issues/203))

### Fixed
- **Soloist: the daemon start no longer times out when the LMS data folder is on NFS or another network or FUSE file system** - the check whether the daemon's port file is fresh no longer compares file times with the server clock, which failed when that file system's clock lagged behind; the reporter confirmed the cause. ([#244](https://github.com/stiefenm/spoton/issues/244))
- **librespot: Next from LMS or Material no longer plays a short piece of the previous track, and the new track starts sooner** ([#236](https://github.com/stiefenm/spoton/issues/236)). Pausing and then pressing play again can still play a short piece of the old position; this is tracked separately.
- **librespot: stopping or clearing the LMS playlist during a Spotify Connect session now pauses the session in the Spotify app**, so Play in the app continues it in LMS again (before, LMS stayed stopped).

### Known issues
- **Soloist with Spotify Connect switched off: switching the player off in the middle of a title loses the position.** About a minute after the player is switched off, SpotOn stops its daemon. Switching the player on again then does not continue the paused title where it stopped; it may play the next title or start the title over, and in some cases a title may start on the switched-off player for about a minute. To avoid it for now, stop playback (not just pause it) before switching the player off, or keep Spotify Connect switched on for that player. A fix is planned for the next beta. ([#203](https://github.com/stiefenm/spoton/issues/203))
- **Soloist with Spotify Connect switched off: a player whose Spotify login has expired cannot be paired again** while Connect is off, because its daemon only runs during playback. Switch Spotify Connect on for that player, pair it in the Spotify app, then switch Connect off again.

## [4.1.0] - 2026-11-27

**SpotOn 4.1 is an update over 4.0.0 for both backends.** SpotOn's librespot helper is built on a current librespot, and accounts that Spotify refuses audio keys for under librespot now get a clear stop instead of a skip through the whole queue. Soloist title changes no longer fall silent after a start, skip or seek, several Spotify accounts can play on one LMS with Soloist, and a playlist started from the Spotify app keeps playing next to plugins like Disable Shuffle. Spotify's own song, artist and playlist radios are new, and the fixes of beta 6 and four more fixes from the last tests are included. The plugin manager offers 4.1.0 as an update over 4.0.0 and over every 4.1 beta. Restart LMS after the update. The sections below summarise what changes when you come from 4.0.0; the 4.1 beta entries further down list every change in detail.

**Updating from 4.0.0.** Nothing to do: your settings, accounts and pairings are kept, and the backend stays as it is. If you tested the 4.1 betas, the beta repository offers 4.1.0 as well; you can keep the beta repository URL or remove it under **Settings > Plugins > Additional Repositories**.

### Added
- **Spotify Radio** - the More menu of a track offers "SpotOn: Song radio" and "SpotOn: Artist radio", each artist page starts with "Artist radio", an album gets its artist's radio and a playlist gets "SpotOn: Playlist radio". Made For You ends with a folder "Radios" that holds the radios Spotify suggests on your home page. Contributed by patapovich in [#205](https://github.com/stiefenm/spoton/pull/205). ([#82](https://github.com/stiefenm/spoton/issues/82))
- **Soloist: several Spotify accounts** - several accounts can play through Spotify Connect on different Soloist players of one LMS at the same time. The status page shows which account each Soloist player is signed in to (`paired`, or `guest ...abcd` when someone else connected from their own Spotify app), and the diagnostic report hides a guest's account id. ([#231](https://github.com/stiefenm/spoton/issues/231))

### Changed
- **librespot updated** - the librespot helper is built on a current librespot with fixes that are not yet in a librespot release, among them a back-off when Spotify briefly refuses audio keys and a retry when an audio key request times out. The helper is now version 4.1.0; it tells SpotOn whether a Connect session ended because the connection was lost or because you switched devices, and whether a session arrived already paused.
- **Accounts that Spotify refuses audio keys for (librespot)** - after 5 refused titles in a row SpotOn stops (Browse) or pauses (Spotify Connect) instead of skipping through the whole queue, and the player shows `Spotify: this account cannot play here`. The status page names the refused account masked, files it under the account that really plays, and gives the advice that fits your system; [TROUBLESHOOTING.md](https://github.com/stiefenm/spoton/blob/main/TROUBLESHOOTING.md) explains the cause. ([#227](https://github.com/stiefenm/spoton/issues/227))
- **Soloist failure messages** - every reason why Soloist could not be downloaded or renewed is now shown in SpotOn Settings as one plain sentence with the next step, for example that the system is too old (Soloist needs Debian 13 / Ubuntu 24.04 or newer) or which library is missing and how to install it. The red "Soloist binary not found" line no longer shows once a renewal has failed. The hint that a Soloist player is not paired yet also appears as a Material Skin notification.
- Spotify Connect (librespot): a pause in the Spotify app during the first seconds of a Connect start is passed on to LMS. This is covered by tests of the code only; the test setup could not reproduce the original timing. ([#230](https://github.com/stiefenm/spoton/issues/230))

### Fixed
- Soloist: the first title change after a start, skip or seek no longer leaves a gap of silence, the quiet last seconds of a title are no longer cut off, and the first title change after SpotOn takes over the session from another device no longer stops for about 4 seconds. ([#213](https://github.com/stiefenm/spoton/issues/213))
- Soloist: a title whose length in Spotify's catalog differs from its audio file no longer hangs at its end or repeats its last seconds; LMS moves on to the next title.
- Soloist: a playlist started from the Spotify app no longer repeats a title and stops when another plugin, such as Disable Shuffle with "Disable Add to Playlist" set to Yes, starts the next title early. With such a plugin the next title can start up to 9 seconds early; setting that option to No avoids it. ([#234](https://github.com/stiefenm/spoton/issues/234))
- Soloist: with Don't Stop the Music enabled, an album started from the Spotify app keeps playing. ([#234](https://github.com/stiefenm/spoton/issues/234))
- Soloist: pressing play or starting an album in the Spotify app after an LMS title ended no longer loops back to LMS's old title; starting an album or playlist in the app always hands the player to the app; a title you queue in the app is recognised as yours; and several rare cases where the app and SpotOn act on the same player at the same moment end the right way. The #225 fix was contributed by patapovich in [PR #226](https://github.com/stiefenm/spoton/pull/226). ([#225](https://github.com/stiefenm/spoton/issues/225))
- Soloist: the settings page no longer keeps showing "failed (no_key)" after you saved the Soloist API key following a failed check, and no longer keeps the sentence of a failed renewal once its cause is gone and a Soloist build is active again, for example after you installed a missing library and restarted LMS.
- Soloist: a player whose own quality level is set to Automatic now uses Automatic instead of the global level.
- Spotify Connect: when the connection to Spotify's servers drops, the session reconnects by itself and keeps playing. ([#207](https://github.com/stiefenm/spoton/issues/207))
- Spotify Connect: Play on an LMS player whose Connect session moved elsewhere takes the session back to this player. ([#223](https://github.com/stiefenm/spoton/issues/223))
- Spotify Connect: a late stop message from an earlier session or an outdated device update from Spotify no longer pauses or ends the current session. ([#219](https://github.com/stiefenm/spoton/issues/219))
- Spotify Connect (librespot): a session that is already paused in the Spotify app when it moves to an LMS player leaves LMS stopped instead of at play 0:00 without sound, and a pause in the app in the first seconds after a start pauses LMS once audio is playing. ([#230](https://github.com/stiefenm/spoton/issues/230))
- Spotify Connect (librespot): when the connection to Spotify is lost, the player is no longer switched off with "Switch off after Connect" on; a deliberate switch to another device still switches it off. ([#151](https://github.com/stiefenm/spoton/issues/151))
- Spotify Connect (librespot): saving the Connect switch, the passthrough format or the bitrate of a player no longer restarts its helper while a title is playing; the change is applied once the player has been idle for a few minutes. ([#232](https://github.com/stiefenm/spoton/issues/232))
- librespot: the two known issues of 4.0.0 are fixed: Next in the LMS web interface after a pause in the last 30 seconds of a title, and the stall of about 3 seconds when you tap the same title again after a pause.
- Browse: a title that Spotify refused while LMS already showed it as playing is retried and skipped like any other unavailable title.
- Adding a very large Spotify playlist to the queue, or playing it from a favourite, no longer blocks LMS for minutes, and the players stay connected. Adding a playlist from the SpotOn menu in Material Skin or an app loads only as many titles as the LMS queue takes (2500 by default); the Default skin's web interface and playing a playlist are not limited that way. ([#238](https://github.com/stiefenm/spoton/issues/238))
- Library > Playlists: the playlist details SpotOn remembers are kept per Spotify account, and Spotify's DJ entry is no longer listed. ([#209](https://github.com/stiefenm/spoton/issues/209))
- Album track lists show the track numbers again. ([#233](https://github.com/stiefenm/spoton/issues/233))

### Known issues
- Adding a very large playlist with a high LMS queue limit can make LMS pause for a few seconds, longer on a Raspberry Pi 4. ([#238](https://github.com/stiefenm/spoton/issues/238))
- Spotify Connect: after an LMS restart, the Spotify app no longer shows a paused Connect session on the player. Select the player in the Spotify app again to continue; with librespot, press play after that.
- Soloist: a player with Spotify Connect switched off stays in the Spotify app's device list for as long as its daemon runs, and SpotOn refuses playback started from the app on such a player. ([#203](https://github.com/stiefenm/spoton/issues/203))
- Soloist: a player signed in as a guest plays a title you start from LMS (Browse) on the guest's account too. Connect to the player once from your own Spotify app to get your account back.
- Soloist: starting in the Spotify app the title that LMS is already playing on that player restarts it in LMS instead of handing the player to the app.
- Soloist: when the Spotify app started the playback, the gap at the first title change after a seek is unchanged, and a seek into roughly the last 15 seconds of a title keeps the old behaviour. ([#213](https://github.com/stiefenm/spoton/issues/213))
- While Spotify Connect is playing, the More menu of Now Playing has no radio entries. Start a radio from Browse instead.
- The other known issues of 4.0.0 still apply: the Soloist time display in web interfaces that poll LMS on their own timer, Soloist in the official Lyrion Docker image, and Made for You names in English.

## [4.1.0-beta.6] - 2026-11-27

**Installing this beta.** This is the sixth beta of SpotOn 4.1. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you do not have it yet, add it under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.1.0beta6 as an update over 4.1.0beta5, 4.1.0beta4, 4.1.0beta3, 4.1.0beta2, 4.1.0beta1 and 4.0.0. Restart LMS after the update. The changes below are for both backends, Soloist and Spotify Connect (librespot), except where a line names one of them. This beta also brings a new version of SpotOn's librespot helper, 4.1.0.

### Fixed

- Adding a very large Spotify playlist, one with thousands of titles, to the queue, or playing it from a favourite, no longer blocks LMS, and the players stay connected. SpotOn now loads such a playlist in steps. Adding a playlist from the SpotOn menu in Material Skin or an app loads only as many titles as the LMS queue takes (2500 by default); the Default skin's web interface and playing a playlist are not limited that way. ([#238](https://github.com/stiefenm/spoton/issues/238))
- Library > Playlists: the playlist details SpotOn remembers are now kept per Spotify account, so a second account on the same LMS no longer sees the first account's covers and details. Details remembered before the update are loaded again once for each account. ([#209](https://github.com/stiefenm/spoton/issues/209))
- Library > Playlists no longer lists Spotify's DJ entry.
- Album track lists show the track numbers again. Titles SpotOn remembered from before the update are loaded again the first time you open them. ([#233](https://github.com/stiefenm/spoton/issues/233))
- Spotify Connect (librespot): saving the Connect switch, the passthrough format or the bitrate of a player no longer restarts its helper while a title is playing, which cut the title short. The title keeps playing, and the change is applied after the player has been without playback for a few minutes; the player settings page shows a note while a change is waiting. Switching Connect off for a player that is in a Connect session still applies at once. ([#232](https://github.com/stiefenm/spoton/issues/232))
- Spotify Connect (librespot): a session that is already paused in the Spotify app when it moves to an LMS player now leaves LMS stopped, where it used to sit at play 0:00 without sound, and play in the app then starts it. ([#230](https://github.com/stiefenm/spoton/issues/230))
- Spotify Connect (librespot): when the connection to Spotify is lost, the player is no longer switched off after the session ended, with the player setting "Switch off after Connect" on. A deliberate switch to another device still switches it off. After such a lost connection the player stays on until you switch it off by hand. ([#151](https://github.com/stiefenm/spoton/issues/151))
- Soloist: a player whose own quality level is set to Automatic now uses Automatic; before, SpotOn read it as "global" and used the global level instead.
- Soloist: an error while a stopped daemon is handled no longer stops the check for crashed daemons.
- Spotify Connect (librespot): shutting SpotOn down no longer leaves a timer of an open Connect session behind.

### Changed

- Spotify Connect (librespot): a pause in the Spotify app during the first seconds of a Connect start is now passed on to LMS: LMS pauses when it is already playing, otherwise it pauses once when the title starts. The test setup could not reproduce the original timing of that case, so this change is covered by tests of the code only and was not verified there. ([#230](https://github.com/stiefenm/spoton/issues/230))
- The librespot helper is now version 4.1.0. It tells SpotOn whether a Connect session ended because the connection was lost or because you switched devices, and whether a session arrived already paused.

### Known limitations

- Soloist: a player with Spotify Connect switched off stays in the Spotify app's device list for as long as its daemon runs, and SpotOn refuses playback started from the app on such a player. The player settings show a note next to the switch and the README says the same. A follow-up change is being prepared. ([#203](https://github.com/stiefenm/spoton/issues/203))

## [4.1.0-beta.5] - 2026-11-25

**Installing this beta.** This is the fifth beta of SpotOn 4.1. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you do not have it yet, add it under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.1.0beta5 as an update over 4.1.0beta4, 4.1.0beta3, 4.1.0beta2, 4.1.0beta1 and 4.0.0. Restart LMS after the update. The change below is for both backends, Soloist and Spotify Connect (librespot).

### Added

- Spotify Radio ([#82](https://github.com/stiefenm/spoton/issues/82)): the More menu of a track now offers "SpotOn: Song radio" and "SpotOn: Artist radio", and each artist page starts with "Artist radio". These are Spotify's own radios: the radio playlist Spotify makes for a song or an artist, with 50 tracks. The More menu of a SpotOn album or playlist offers a radio as well: an album gets its artist's radio, which is what Spotify answers for an album, and a playlist gets "SpotOn: Playlist radio", Spotify's station for that playlist. You can open a radio, play it, or add it with Play next or Add to end, as with a playlist. SpotOn asks Spotify for a radio only when you open or play it, and remembers the answer for 6 hours.

- Made For You now ends with a folder "Radios" that holds the artist and song radios Spotify suggests on your home page. The list of mixes itself stays without radios.

Spotify Radio was contributed by patapovich in [#205](https://github.com/stiefenm/spoton/pull/205).

### Known limit

- While Spotify Connect is playing, the More menu of Now Playing has no radio entries. Start a radio from Browse instead.

## [4.1.0-beta.4] - 2026-11-24

**Installing this beta.** This is the fourth beta of SpotOn 4.1. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you do not have it yet, add it under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.1.0beta4 as an update over 4.1.0beta3, 4.1.0beta2, 4.1.0beta1 and 4.0.0. Restart LMS after the update. The change below is for the Soloist backend.

### Fixed

- Soloist: a playlist you start from the Spotify app on a Soloist player no longer repeats a title and then stops when another LMS plugin starts the next title early. The case seen was the Disable Shuffle plugin with its option "Disable Add to Playlist" set to Yes, which starts every title SpotOn queues at once; SpotOn then removed that title again, so LMS went back to the previous one. SpotOn now keeps that title and the playlist plays on. With such a plugin the next title can start up to 9 seconds before the current one ends; setting "Disable Add to Playlist" to No avoids that. ([#234](https://github.com/stiefenm/spoton/issues/234))

## [4.1.0-beta.3] - 2026-11-23

**Installing this beta.** This is the third beta of SpotOn 4.1. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you do not have it yet, add it under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.1.0beta3 as an update over 4.1.0beta2, 4.1.0beta1 and 4.0.0. Restart LMS after the update. The changes below are for the Soloist backend, except the one marked Spotify Connect (librespot).

### Added

- Soloist: the SpotOn status page shows for each Soloist player which Spotify account it is signed in to. `paired` is the account you paired the player with; `guest ...abcd` (the last 4 characters of the account id) means someone else connected to that player from their own Spotify app, and Soloist stays signed in to that account. [TROUBLESHOOTING.md](https://github.com/stiefenm/spoton/blob/main/TROUBLESHOOTING.md) explains how to get your own account back. ([#231](https://github.com/stiefenm/spoton/issues/231))
- Diagnostic report: the account id of a guest on a Soloist player is now hidden too: an id of 8 characters or fewer completely, a longer one except its last 4 characters. ([#231](https://github.com/stiefenm/spoton/issues/231))

### Fixed

- Soloist: several Spotify accounts can now play through Spotify Connect on different Soloist players of one LMS at the same time, without stopping each other. Two players of the same account still hand the session over to each other as before. ([#231](https://github.com/stiefenm/spoton/issues/231))
- Soloist: with Don't Stop the Music enabled, an album you start from the Spotify app on a Soloist player now keeps playing. While the Spotify app controls the player, Don't Stop the Music adds no songs; songs it added before stay in the LMS queue and are not played. LMS then writes one warning per title change to its server log, `Found Plugins::SpotOn::Plugin active - I'm not going to interfere with it.`, which is expected. One case remains: if the app takes the player over while Don't Stop the Music is still collecting SpotOn's suggestions, LMS can add a single Random Mix entry to the queue instead. LMS does this only when its Random Mix plugin is enabled, which it is by default. ([#234](https://github.com/stiefenm/spoton/issues/234))
- Soloist: pressing play or starting an album in the Spotify app after an LMS title ended on the same player no longer loops back to LMS's old title. The app's session now takes the player over as a normal Spotify Connect session. Contributed by patapovich in [PR #226](https://github.com/stiefenm/spoton/pull/226). ([#225](https://github.com/stiefenm/spoton/issues/225))
- Soloist: a title you add to the queue in the Spotify app is now recognised as yours even when SpotOn had already queued the same title as LMS's next title.
- Spotify Connect (librespot): pausing in the Spotify app during the first seconds after a Connect session starts now pauses LMS once audio is playing. Before, LMS kept playing until its buffer ran dry and then sat at 0:00 without sound. ([#230](https://github.com/stiefenm/spoton/issues/230))
- Soloist: three rare cases where the Spotify app and SpotOn act on the same player at the same moment now end the right way. When you start a title in the app just as LMS starts, skips or seeks, or just as SpotOn restarts a stalled title, SpotOn now sees the app's title first: it no longer restarts the old title over it or lets it play without pausing it or handing the player to the app. A title you queued yourself in the Spotify app that is also LMS's next title is no longer treated as SpotOn's own entry, so SpotOn does not skip it out of the queue when you jump to another title. And when the app starts an album after the player left Spotify Connect for other music, SpotOn now pauses it instead of leaving it playing in Soloist with no sound on the player.

### Known issues
- Soloist: a player that is signed in as a guest plays a title you start from LMS (Browse) on the guest's Spotify account too. To get your own account back, connect to the player once from your own Spotify app; SpotOn does not switch it back by itself.
- Soloist: starting in the Spotify app the title that LMS is already playing on that player restarts the title in LMS instead of handing the player to the app, and the app's album is then not followed. This is a known limitation and is planned for a later release.
- Spotify Connect (librespot): transferring a session that is already paused in the Spotify app to an LMS player still behaves as before. This needs a change in SpotOn's librespot helper and is planned for a later release. ([#230](https://github.com/stiefenm/spoton/issues/230))

## [4.1.0-beta.2] - 2026-11-22

**Installing this beta.** This is the second beta of SpotOn 4.1. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you do not have it yet, add it under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.1.0beta2 as an update over 4.1.0beta1 and over 4.0.0. Restart LMS after the update. The changes below are for the Soloist backend.

### Fixed

- Soloist: the first title change after you start, skip or seek no longer leaves a gap of silence (about 1.5 s on a single player, about 5 s in a sync group). At the end of a title Soloist waits about 3 seconds for its audio to drain before it starts the next title. LMS only opened the next stream after that wait, and right after a start, skip or seek the player's buffer is too short to cover both. SpotOn now ends the old stream as soon as the title's last audio has been sent, so LMS opens the next title during the wait, and the player starts decoding it at once instead of waiting for about 2 seconds of it. Soloist also starts the next title up to about 2.5 seconds earlier, so the players still have enough of the old title left when the new one arrives (`pref plugin.spoton:soloistEarlyEndLeadMs 0` switches only this part off). After a seek into roughly the last 15 seconds of a title, and for a title shorter than that, nothing changes: after such a short stream LMS's sync can skip the first seconds of the next title in a sync group, and ending that stream early would make this happen every time. To compare with the old behaviour, `pref plugin.spoton:soloistEarlyEnd 0` on the LMS CLI switches this off and `pref plugin.spoton:soloistEarlyEnd 1` switches it on again, without a restart. `SPOTON_FAKEPULSE_EARLY_END_GAP_MS=0` in LMS's environment also switches it off; the Soloist daemon reads it when it starts, so restart LMS after you set it. ([#213](https://github.com/stiefenm/spoton/issues/213))

- Soloist: the last seconds of a title that ends quietly, for example in a fade-out, are no longer cut off. At the end of a Soloist stream LMS often ended the song before its FLAC encoder had written the last of it, and dropped that. On a quiet ending the encoder holds several seconds, because quiet audio compresses to a few bytes; in a sync group the players then ran out and the group was silent for several seconds before the next title. ([#213](https://github.com/stiefenm/spoton/issues/213))

- Soloist: when SpotOn takes over the Spotify session from another device, the next title is queued in Soloist again, so the first title change no longer stops for about 4 seconds while Soloist's autoplay starts a different title. ([#213](https://github.com/stiefenm/spoton/issues/213))

- Soloist: starting an album or a playlist in the Spotify app on a player SpotOn is playing now always hands that player to the app. When you had played the same album in the last few minutes, SpotOn took the app's first title for its own autoplay and paused it, and LMS went on with its own next title.

- Soloist: when Soloist moves on to the next title by itself in Browse, SpotOn now lets LMS start the next title's stream after a small buffer instead of waiting for a full one, so the players have the new title before the old one runs out. In our measurements this is what carried the title changes, on a single player and in a sync group. `pref plugin.spoton:soloistEarlyEnd 0` switches it off together with the early end above. ([#213](https://github.com/stiefenm/spoton/issues/213))

### Known issues
- Soloist, Spotify Connect: when the Spotify app started the playback, the gap at the first title change after a seek is unchanged. This is a known limitation and is planned for a later release.
- Soloist: a seek into the last seconds of a title (roughly the last 15 seconds) keeps the old behaviour. The next title change can still have a short silence, and in a sync group LMS may skip the first seconds of the next title. This is a known limitation. ([#213](https://github.com/stiefenm/spoton/issues/213))

## [4.1.0-beta.1] - 2026-11-20

**Installing this beta.** This is the first beta of SpotOn 4.1. It comes through the beta repository URL `https://stiefenm.github.io/spoton/beta/repo.xml`; if you removed it after 4.0.0, add it again under **Settings > Plugins > Additional Repositories** and save. The Plugins page then offers SpotOn 4.1.0beta1 as an update over 4.0.0. Restart LMS after the update. The changes below are for the librespot backend; the Soloist backend only gets the Material Skin notification for its pairing hint.

### Changed
- **librespot updated** - the librespot helper is now built on a current librespot with fixes that are not yet in a librespot release, among them a back-off when Spotify briefly refuses audio keys (for example after rapid skipping) and a retry when an audio key request times out.
- **Accounts that Spotify refuses audio keys for** - after 5 titles in a row that Spotify refused, SpotOn now stops (Browse) or pauses (Spotify Connect, queue and session are kept) instead of skipping through the whole queue. The player shows `Spotify: this account cannot play here` and `See SpotOn settings`: on a Squeezebox screen, and in Material Skin as a notification for about 15 seconds. Pressing play tries once more; on a Spotify Connect player, resume from the Spotify app. ([#227](https://github.com/stiefenm/spoton/issues/227))
- **Status page explains refused audio keys** - the SpotOn status page names the refused account masked, explains what it means with a link to the troubleshooting guide, and gives the advice that fits your system: the Soloist backend on Linux where it can run, or a Linux server for this account on macOS and Windows. [TROUBLESHOOTING.md](https://github.com/stiefenm/spoton/blob/main/TROUBLESHOOTING.md) describes the cause: Spotify refuses librespot's kind of key request per account, mostly for newer accounts, and SpotOn cannot change that for librespot.
- **Refusals filed under the account that really plays** - when someone else's Spotify app takes over a player (for example a family member), the refusal is shown for that account and that player and no longer marks the account that set up SpotOn. Such an entry leaves the status page one hour after the last refused title on that player.
- **Soloist** - the hint that a player is not paired yet also appears as a Material Skin notification.

### Fixed
- Spotify Connect: when the connection to Spotify's servers drops, the session now reconnects by itself and keeps playing if it was playing, instead of stopping about 30 seconds before the end of the current title. ([#207](https://github.com/stiefenm/spoton/issues/207))
- Spotify Connect: Play on an LMS player whose Connect session moved to another device or another LMS player now takes the session back to this player; if it does not arrive within about 8 seconds, the last title plays without Connect. ([#223](https://github.com/stiefenm/spoton/issues/223))
- Spotify Connect: a late stop message from an earlier Connect session can no longer pause or end the current one, and a pause in the Spotify app right after a title started is remembered, so a later Next in LMS follows it. ([#219](https://github.com/stiefenm/spoton/issues/219))
- Spotify Connect: an outdated device update from Spotify that arrives while a player takes over the session no longer ends that session.
- Browse: a title that Spotify refused while LMS already showed it as playing without sound is now retried and skipped like any other unavailable title, instead of staying silent for its full length.
- A refusal that 4.0.0 remembered, which could be filed under the wrong account, is cleared once after the update; an account that is really refused shows up again with its next refused title.
- librespot: after a pause in the last 30 seconds of a title, Next in the LMS web interface no longer leaves the Spotify app showing the player as paused, and playback no longer stops at the end of that title. (Known issue of 4.0.0)
- librespot: tapping the same title again after a pause no longer stalls for about 3 seconds before it plays. (Known issue of 4.0.0)

### Known issues
- The other known issues of 4.0.0 still apply: the Soloist time display in web interfaces that poll LMS on their own timer, Soloist in the official Lyrion Docker image, and Made for You names in English.

## [4.0.0] - 2026-11-15

**SpotOn 4.0 is a large update over 3.5.x.** It no longer uses the Spotify Web API, needs no Spotify Developer App or client ID, and adds a second playback backend, Soloist (Spotify's own client, Linux only), next to librespot. The plugin manager offers it as an update over 3.5.8 and over every 4.0 beta. Restart LMS after the update. The sections below summarise what changes when you come from 3.5.x; the 4.0 beta entries further down list every change in detail.

**Updating from 3.5.x.** Your settings and accounts are taken over and the backend stays librespot. An account that only had the browser login from 3.5.x is marked "Please pair this account once": press **Konto koppeln** (*Pair account*) in SpotOn Settings and pick the `SpotOn Authorization` device in your Spotify app while a track is playing. A custom client ID from 3.5.x is removed, because nothing uses it any more. Step by step, including what to do when the pairing device does not show up: [UPGRADING.md](https://github.com/stiefenm/spoton/blob/main/UPGRADING.md). If the Plugins page fails to download the update with `Header line too long (limit is 8192)`, GitHub sent a longer header than LMS accepts; try again later.

### Added
- **No Web API, no Developer App** - Browse, Search and Library run over Spotify's own client endpoints with the login of your paired account. There is no Web API quota, no rate-limit pages and no client ID to set up.
- **Pairing in the Spotify app** - accounts are paired once by picking the `SpotOn Authorization` device in the Spotify app, like connecting to a speaker. Where the app cannot see the device (Docker, VLANs), a `credentials.json` can be dropped into the `__DISCOVER__` folder instead (see [TROUBLESHOOTING.md](https://github.com/stiefenm/spoton/blob/main/TROUBLESHOOTING.md)).
- **Soloist backend (Linux only)** - Spotify's own client as a second backend, chosen in SpotOn Settings. It needs a Linux host with glibc 2.38 or newer (for example Debian 13 or Raspberry Pi OS Trixie) and your own Spotify Soloist API key; each player is paired once by tapping it in the Spotify app. With Soloist, Spotify's quality setting goes up to Lossless and players receive FLAC 16, PCM or MP3. SpotOn downloads Soloist from Spotify on your LMS host, never ships it, and renews it automatically before it expires.
- **Stream formats that deliver what they say** - per-player Stream Format with real FLAC 16, PCM, MP3 and, with librespot, OGG passthrough; the player settings page shows what each player receives.
- **Help & feedback in SpotOn Settings** - links to the project page, the upgrade guide, the troubleshooting guide, problem reports, the release status, the forum thread and an optional donation. The LMS plugin list links to the project page.
- **Upgrade guide for 3.x users** - [UPGRADING.md](https://github.com/stiefenm/spoton/blob/main/UPGRADING.md) explains what changes and what to do after the update; SpotOn Settings links to it next to every account that needs pairing.

### Changed
- **Platforms** - Windows and macOS run librespot only. Soloist runs on Linux x86_64 and aarch64 (tested, including a Raspberry Pi) and armhf (included, not tested).

### Removed
- **Web API login (PKCE), Developer App and custom client ID**.

### Known issues
- librespot: if you pause in the last 30 seconds of a title and then press Next in the LMS web interface, the next title plays but the Spotify app can still show the player as paused, and playback stops at the end of that title until you press Play.
- librespot: tapping the same track again after a pause can stall for about 3 seconds before it plays.
- Soloist: after a title changes by itself, a web interface that polls LMS on its own timer (for example the default skin) can show the old title's time for 1 to 2 seconds. Material Skin is not affected.
- Soloist: the official Lyrion Docker image is based on Debian 12 (glibc 2.36), so Soloist cannot run there and SpotOn uses librespot; an image based on Debian 13 works.
- Made for You: names that SpotOn looks up itself can come in English even when your Spotify account uses another language.

## [4.0.0-beta.13] - 2026-11-15

**Installing this beta.** Same beta repository URL as before (`https://stiefenm.github.io/spoton/beta/repo.xml`); the Plugins page offers SpotOn 4.0.0beta13 as an update over 4.0.0beta12. Restart LMS after the update. The fixes below apply to both backends unless they name one.

### Fixed

- Sync groups: right after LMS started, a sync group playing a SpotOn title could stay at "playing" at 0:00 without sound until you pressed stop and play. It happened when a player of the group connected in the first 4 seconds after SpotOn started; the server log then showed `Can't locate object method "isSpotifyConnect"`. In the same 4 seconds, restarting the title, and with the librespot backend also seeking, failed with the same error.
- "Clear logs" in the SpotOn settings no longer cuts off the librespot log of running players; it empties the log files instead of deleting them, so new log lines and the diagnostics report keep working.
- librespot backend: Next in the LMS web interface while a Spotify Connect session is paused now plays the next title instead of leaving the player stuck at 0:00 without sound.

### Known issues

- librespot backend: if you pause in the last 30 seconds of a title and then press Next in the LMS web interface, the next title plays but the Spotify app can still show the player as paused, and playback stops at the end of that title until you press Play. The cause is in librespot; it will be fixed with the librespot update after 4.0.0.

## [4.0.0-beta.12] - 2026-11-15

**Installing this beta.** Same beta repository URL as before (`https://stiefenm.github.io/spoton/beta/repo.xml`); the Plugins page offers SpotOn 4.0.0beta12 as an update over 4.0.0beta11. Restart LMS after the update. The first fix is for the Soloist backend, the second for the librespot backend.

### Fixed

- Soloist no longer crashes at start on processors without AVX (for example Intel Celeron J4125); the bundled audio helper library is built for all 64-bit Intel/AMD processors again.

- librespot backend: a player that was switched off after a Connect session no longer switches itself on when the Spotify connection reconnects later. Next and Previous on a paused leftover Connect entry after the Spotify session has ended stop it instead of replaying the last title.

## [4.0.0-beta.11] - 2026-11-14

**Installing this beta.** Same beta repository URL as before (`https://stiefenm.github.io/spoton/beta/repo.xml`); the Plugins page offers SpotOn 4.0.0beta11 as an update over 4.0.0beta10. Restart LMS after the update. The fixes below apply to both backends unless they name one.

### Fixed

- Diagnostic report: the LMS server.log extract was always empty; the report now finds the server log where LMS writes it. If it still cannot find the file, the report says so instead of leaving the section empty.

- Play All, Add and Insert on an album or artist opened from a track's More menu (Material skin) no longer fail with an error.

- Material home rows: a second playlist or folder opened from a SpotOn row within a minute no longer shows an empty list.

- Play All on an album could queue only one track after the artist's albums were listed again; it now queues the whole album.

- Artist pages: Albums, Singles and Compilations now each show only their own releases instead of the same combined list; Appears On lists the releases the artist appears on.

- Artist pages: Appears On now lists the first 100 releases and shows how many there are in total, so Play All there no longer queues hundreds of albums.

- librespot backend: a track tapped in a playlist in the Spotify app now plays that track instead of the first one.

### Known issues

- Soloist: after a title changes by itself, a web interface that asks LMS for the status on its own timer, for example the default skin, can still show the old title's time for about 1 to 2 seconds before it corrects itself. It is most visible when you skipped close to the end of the previous title. Material Skin is not affected since 4.0.0-beta.10. The cause is in LMS; SpotOn cannot change it.

## [4.0.0-beta.10] - 2026-11-12

**Installing this beta.** Same beta repository URL as before (`https://stiefenm.github.io/spoton/beta/repo.xml`); the Plugins page offers SpotOn 4.0.0beta10 as an update over 4.0.0beta9. Restart LMS after the update. Both fixes below are for the Soloist backend.

### Fixed

- Soloist: the audio quality you chose could stay at 160 kbit/s even though the settings said Lossless. A player that had been given its quality before it was paired with your Spotify account kept the lower quality until you changed the setting again. SpotOn now sets the quality once, right after a player is paired and logged in. Players that already exist get this one write after the update. After that, SpotOn does not touch the quality again, so a change you make in the Spotify app stays.
- Soloist: a player set to "global" or without its own quality now starts with the global quality. When the global quality changes while a player is offline, the player picks it up when it comes back.
- Soloist: after a title changed by itself, the progress bar in the LMS web interface (for example Material) could jump into the middle of the title and correct itself a few seconds later. SpotOn now holds back the display update for a moment until the player reports the new title's position. As a price, the new title and cover can appear up to about 2 seconds later than before, usually about 1 second.

## [4.0.0-beta.9] - 2026-11-12

**Installing this beta.** Same beta repository URL as before (`https://stiefenm.github.io/spoton/beta/repo.xml`); the Plugins page offers SpotOn 4.0.0beta9 as an update over 4.0.0beta8. Restart LMS after the update. The fix below is for the Soloist backend.

### Fixed

- Soloist: at the natural end of a title in a playlist, a fraction of a second of the old title could be heard again right before the next title started. It happened with FLAC through the proxy and with PCM, since 4.0.0-beta.6. The hang watchdog took the short stall at the very end of a title for a hang and replayed the last seconds of the old title into the stream. The watchdog now ignores a stall in the last 6 seconds of a title when SpotOn knows the title length. A real hang in the middle of a title is still replayed as before.

## [4.0.0-beta.8] - 2026-11-11

**Installing this beta.** Same beta repository URL as before (`https://stiefenm.github.io/spoton/beta/repo.xml`); the Plugins page offers SpotOn 4.0.0beta8 as an update over 4.0.0beta7. Restart LMS after the update. The Connect fixes below are for the librespot backend.

### Fixed

- Made for You: mixes that Spotify lists without a name now show their name; SpotOn looks it up once and remembers it. If no name can be found, the entry reads "Mix (name not available)" instead of a playlist ID.
- Made for You: when Spotify lists a mix twice and only one copy carries a name, that name is shown.
- Library > Playlists: every playlist shows its cover again instead of the generic playlist icon, including the covers Spotify assembles from album art. The first opening after a change can take a few seconds longer while the covers are loaded; later openings use the saved values. ([#200](https://github.com/stiefenm/spoton/issues/200))
- Library > Playlists: the second line shows the owner's name as Spotify displays it instead of the Spotify user name. Your own playlists leave the line empty, and playlists by Spotify read "Spotify". ([#200](https://github.com/stiefenm/spoton/issues/200))
- Library > Playlists: the list appears after at most about 10 seconds, even when Spotify is slow to send the covers and owner names. Covers and owner names that have not arrived by then show the next time you open the list. ([#200](https://github.com/stiefenm/spoton/issues/200))
- Connect (librespot): when LMS opens the stream again after you paused and resumed playback, for example when a sync group restarts, SpotOn now sends the stream at once. Before, it waited about 10 seconds and then sent a stream the player could not play until the next track.
- Connect (librespot): when LMS reconnects to the stream late, the first audio SpotOn sends is at most about 2.5 seconds older than what Spotify is playing at that moment. Before, it could be up to about a minute old, and the sound then stayed behind the position LMS showed.
- Soloist: the audio cache of each player no longer grows without limit and can no longer fill the disk. SpotOn now tells Soloist to keep it at 1 GB. Before Soloist starts for a player, SpotOn also deletes the oldest cached tracks until the cache is below 1 GB. Each time it deletes at least one track and spends at most about 2 seconds deleting, so a cache that has already grown shrinks over the next starts. ([#208](https://github.com/stiefenm/spoton/issues/208))

### Known issues

- Made for You: names that SpotOn has to look up itself can come in English even when your Spotify account uses another language, so the list may mix languages.
- Made for You: why Spotify sometimes sends mixes without a name is not known yet. SpotOn now writes one warning to the server log (at most once an hour, starting with "SpClient: Made for You") that describes what Spotify sent. If you see "Mix (name not available)", please attach the diagnostic report.
- Library > Playlists: if Spotify rejects the request that delivers these covers and owner names, SpotOn uses the plain playlist list for one hour: playlists without their own picture show the generic icon, and other users' playlists show the owner's user name. The status page shows this in the line "Library metadata". ([#200](https://github.com/stiefenm/spoton/issues/200))
- Library > Playlists: playlists inside folders, and in libraries with more than 500 playlists some of the others, can keep the generic icon and the owner's user name. In such large libraries the line "Library metadata" on the status page shows how many playlists lie beyond this limit; SpotOn asks Spotify about them again at most once a day. This has not been tested with a real library of more than 500 playlists. ([#200](https://github.com/stiefenm/spoton/issues/200))
- Library > Playlists: a playlist for which Spotify has no cover at all keeps the generic playlist icon; SpotOn does not draw a replacement cover. ([#200](https://github.com/stiefenm/spoton/issues/200))
- Connect (librespot): in a rare case where LMS pauses the player while Spotify keeps playing on it, and you then choose another track in the Spotify app, the time LMS shows can stay at 0 or be wrong for about as long as the previous track had played. The sound itself is right. This is tracked for a later release.
- Connect (librespot): if a player stops taking its stream for a few minutes without disconnecting and continues exactly while a new track starts, that track can stay silent until the following track. This is tracked for a later release.
- Connect (librespot): tapping the same track again after a pause can still stall for about 3 seconds before it plays. This is tracked for a later release. ([#201](https://github.com/stiefenm/spoton/issues/201))
- Connect (librespot): if the connection between the SpotOn daemon and Spotify drops during playback, the current track plays on until about 30 seconds before its end; then the player turns inactive and LMS pauses, and playing from LMS is refused. Selecting the player again in the Spotify app and pressing Play brings it back at the same position; restarting the daemon is not needed. This is tracked for a later release. ([#207](https://github.com/stiefenm/spoton/issues/207))

Everything else is as in 4.0.0-beta.7 below.

## [4.0.0-beta.7] - 2026-11-09

**Installing this beta.** Same beta repository URL as before (`https://stiefenm.github.io/spoton/beta/repo.xml`); the Plugins page offers SpotOn 4.0.0beta7 as an update over 4.0.0beta6. Restart LMS after the update. The fixes below are for the librespot backend.

### Fixed

- Connect (librespot): after pausing, a different track started in the Spotify app now plays on the LMS player; LMS no longer stays paused with the app showing the new track. ([#201](https://github.com/stiefenm/spoton/issues/201))
- Connect (librespot): a Connect player no longer blocks when nothing reads its stream, for example after a Browse takeover; a daemon restart is no longer needed to recover. ([#202](https://github.com/stiefenm/spoton/issues/202))
- Connect (librespot): after a handoff in the middle of a track, the position LMS shows stays within about a second of the Spotify app on the OGG passthrough path (it ran up to 4 seconds behind). A handoff at the very start of a session is not covered by this fix yet. ([#128](https://github.com/stiefenm/spoton/issues/128))
- Connect (librespot): a short stall after resuming playback from the Spotify app is gone.

### Known issues

- Connect (librespot): tapping the same track again after a pause can still stall for about 3 seconds before it plays. This is tracked for a later release. ([#201](https://github.com/stiefenm/spoton/issues/201))

Everything else is as in 4.0.0-beta.6 below.

## [4.0.0-beta.6] - 2026-11-05

**Installing this beta.** Same beta repository URL as before (`https://stiefenm.github.io/spoton/beta/repo.xml`); the Plugins page offers SpotOn 4.0.0beta6 as an update over 4.0.0beta5. Restart LMS after the update.

### Fixed

- Soloist: SpotOn no longer piles up its own next-track entries in your Spotify queue when you skip or jump around in an LMS playlist. Entries that earlier versions already left there stay until you remove them in the Spotify app (Queue); SpotOn cannot delete queue entries.
- Status page (Soloist): each player card now shows that player's own Spotify Connect setting; it read "Connect: No" for every player.
- Status page (Soloist): the Audio Keys row reads "Not used (Soloist)" instead of a "Denied" left over from earlier librespot use. ([#188](https://github.com/stiefenm/spoton/issues/188))
- Diagnostic report: Soloist log lines in the report no longer carry terminal color codes, which showed up as "[0m" in the text; each line keeps its E, W or I severity letter.

### Changed

- Diagnostic report: what the report contains and what it replaces is now explained on its own page; the link "What's in the report?" next to the download button in SpotOn Settings opens it in a new tab.

Everything else is as in 4.0.0-beta.5 below.

## [4.0.0-beta.5] - 2026-11-04

**Installing this beta.** Same beta repository URL as before (`https://stiefenm.github.io/spoton/beta/repo.xml`); the Plugins page offers SpotOn 4.0.0beta5 as an update over 4.0.0beta4. Restart LMS after the update.

### Fixed

- Soloist: skipping to the next track from the SpotOn menus no longer waits about 3 seconds before the next track starts.

### Changed

- Diagnostic report: the download in SpotOn Settings works without enabling diagnostic mode; the switch only turns on detailed logging. The report now also covers the host environment, transcoding rules, player details, the status page's error list and a wider server.log extract, and it replaces player and network addresses, device ids and the Spotify display name by placeholders. The settings page explains what the report contains and what is redacted; open the file before attaching it to an issue.
- Troubleshooting: a Windows Server checklist for a player the Spotify app cannot find, and the Windows command for the `__DISCOVER__` pairing fallback. ([#174](https://github.com/stiefenm/spoton/issues/174))

Everything else is as in 4.0.0-beta.4 below.

## [4.0.0-beta.4] - 2026-11-02

**Installing this beta.** Same beta repository URL as before (`https://stiefenm.github.io/spoton/beta/repo.xml`); the Plugins page offers SpotOn 4.0.0beta4 as an update over 4.0.0beta3. Restart LMS after the update.

### Fixed

- Soloist: podcast episodes and audiobook chapters started from the Spotify app now play and show their title, show and cover. ([#167](https://github.com/stiefenm/spoton/issues/167))
- Podcasts in the SpotOn menus show their names again: "My Podcasts" lists your followed shows by name, a show lists its episodes and pages through all of them, and an episode started from the menus, from Favorites or by URL shows its title, show and cover instead of "Loading...". An audiobook chapter opened by URL plays and shows its title, book and cover too; there is no audiobook menu in SpotOn yet. ([#167](https://github.com/stiefenm/spoton/issues/167))
- Switching a player off after Spotify Connect no longer stops working after the first session since the server start. ([#151](https://github.com/stiefenm/spoton/issues/151))

### Added

- New player setting "Switch off after Connect": a player that was off before a Spotify Connect session switches off again about 30 seconds after the session ends. Off by default, set per player on the SpotOn Player settings page. ([#151](https://github.com/stiefenm/spoton/issues/151))

### Changed

- The power-off after Spotify Connect from 4.0.0-beta.1 ("Player power state restored after a Connect session ends") now needs the new setting; without it the player stays on. ([#151](https://github.com/stiefenm/spoton/issues/151))

Everything else is as in 4.0.0-beta.3 below.

## [4.0.0-beta.3] - 2026-11-01

**Installing this beta.** Same beta repository URL as before (`https://stiefenm.github.io/spoton/beta/repo.xml`); the Plugins page offers SpotOn 4.0.0beta3 as an update over 4.0.0beta2.2. Restart LMS after the update.

### Fixed

- Search: a row in a search result list now opens exactly the item it shows, also after an LMS restart, and long result lists open faster because pages that were already fetched are reused. ([#168](https://github.com/stiefenm/spoton/issues/168))
- Soloist: when a system library is missing (for example libatomic), the server log, the status page and the settings page now name the library and the package to install. ([#177](https://github.com/stiefenm/spoton/issues/177))
- Soloist: the server log and the status page now say why Soloist cannot run in the official Lyrion Docker image: it is based on Debian 12 (glibc 2.36), and Soloist needs glibc 2.38 or newer. Use librespot there, or an image based on Debian 13. ([#183](https://github.com/stiefenm/spoton/issues/183))
- Soloist: a start from the SpotOn menus could stay silent while LMS showed the player as playing, most often on the first start after a stop. This had been there since 4.0.0-beta.1.
- Soloist: music from the SpotOn menus now starts about 3 seconds sooner. Before, the first 3 seconds of every start were held back.
- Now Playing shows Connect or Browse correctly. The bitrate is the one Spotify delivered for the playing track (none when SpotOn has no reading for it) instead of an estimated FLAC bitrate, and the bit depth is the real one of the source. In Material Skin the line reads like "Spotify • 1400k, 16bit, 44.1kHz, FLAC".
- Track info: the first row shows Spotify's format and what the player gets, for example "FLAC 1400k · PCM, SpotOn Browse"; the "File format" and "Sample size" rows show the real format and the source bit depth for SpotOn tracks.
- Status page: under Soloist the Auth Health "Connect" row shows the running daemon, and during a Connect session the player's name. The labels on the English page are English. (forum #333)
- Player settings are split into a General section and a section for the playback backend you use; a setting that only one backend reads only appears with that backend. The MP3 option says where its bitrate is set: in LMS, Player Settings, Audio, Bitrate Limiting.
- Fixes from the code reviews: a player that was never paired is recognised more reliably, the Soloist version check can no longer start a second copy of LMS or hang on a program file that keeps writing, and stopping or restarting a playing Soloist player no longer freezes LMS for several seconds.
- Soloist, Connect mode: when you move playback from one LMS player to another in the Spotify app, the old player now pauses.
- The diagnostic bundle contains only the last 2 MB of server.log.
- The two documented Soloist status messages (command_result and options_changed) no longer write "classify unknown" warnings to server.log; command_result now writes a quiet INFO line instead.
- SpotOn's Soloist backend runs on Linux only. Spotify also offers Soloist for Windows and macOS (Apple Silicon), which SpotOn does not use there because its audio capture is Linux-only (docs, settings text, the error message on Windows/macOS).
- The key is called "Spotify Soloist API key" everywhere a user reads it, in all 11 languages (formerly spak key).

### Added

- The daylist in Made For You (#180): it is the first entry, followed by your Daily Mixes, Discover Weekly and Release Radar. ([#180](https://github.com/stiefenm/spoton/issues/180))
- New lists in Made For You: every other list Spotify generates for your account appears in a folder named after its row on Spotify's home, for example Fun Workout Mix, Classic Rock Mix, Reggae Mix, TOTO-Mix, 2010s Mix, Rémi Panossian Trio-Mix and Soul Mix. Artist radios are left out for now; editorial playlists and your own playlists stay where they were.

### Known issues

- Made For You: some rows on Spotify's home hold one list that changes on every request, so a folder can show different lists each time it is opened (at most every five minutes).
- Soloist, Connect mode: a transfer that the Spotify app announces without a device change is not started automatically; press play.
- Soloist: in rare cases the playback service can crash right when a track ends or playback is stopped; SpotOn restarts it on its own, which causes a short gap and the Connect device can briefly disappear from the Spotify app.
- Soloist: if several control requests reach the playback service at the same moment around a track change, one can be lost; this has not been observed in testing.
- librespot: the pairing service on your local network does not limit the size of incoming requests; a misbehaving device on the same network can make pairing fail or stop the service until SpotOn restarts it.
- Soloist, Connect mode: after a seek in the Spotify app, LMS shows the new position at once, but you hear it only after about 6 to 7 seconds, on some setups later. The music is not meant to stop.
- Soloist, Connect mode: after restarting a quiet track from the Spotify app, the music starts again from the beginning while the LMS time display can stay at the old position.

Everything else is as in 4.0.0-beta.2.2 below.

## [4.0.0-beta.2.2] - 2026-10-30

**Installing this hotfix.** Same beta repository URL as before (`https://stiefenm.github.io/spoton/beta/repo.xml`); the Plugins page offers SpotOn 4.0.0beta2.2 as an update over 4.0.0beta2.1. Restart LMS after the update.

### Fixed

- Soloist on piCorePlayer played no audio, neither from the Spotify app nor from the SpotOn menus: the daemon fell back to a silent audio driver and restarted every few seconds. LMS on piCorePlayer starts as root and switches only its effective user, and Linux then drops the library settings SpotOn passes to Soloist. On such systems SpotOn now starts Soloist with matching user ids; all other systems start it exactly as before. ([#184](https://github.com/stiefenm/spoton/issues/184))
- The diagnostics no longer show "glibc: not detected" when `ldd --version` ends with a dot after the version number, as on piCorePlayer, and the backend hint now sees the glibc version there.

Everything else is as in 4.0.0-beta.2.1 below.

## [4.0.0-beta.2.1] - 2026-10-29

**Installing this hotfix.** Same beta repository URL as before (`https://stiefenm.github.io/spoton/beta/repo.xml`); the Plugins page offers SpotOn 4.0.0beta2.1 as an update over 4.0.0beta2. Restart LMS after the update. Everything else is as in 4.0.0-beta.2 below.

### Fixed

- A player that was never paired with Spotify no longer runs through a whole playlist when it is played from the SpotOn menus. In 4.0.0-beta.2 each title waited about 20 seconds and then failed, silently and without any explanation. Now playback stops at the first title and the existing hint is shown: "Not paired yet - playback will fail until this player is selected once in the Spotify app."
- Workaround for 4.0.0-beta.2: select the new player once in the device list of the Spotify app before playing from the SpotOn menus. That pairs it.

## [4.0.0-beta.2] - 2026-10-28

**Installing this beta.** This beta is a GitHub pre-release and uses the same repository URL as 4.0.0-beta.1. In LMS, open **Settings > Plugins > Additional Repositories**, add `https://stiefenm.github.io/spoton/beta/repo.xml` and save; the Plugins page then offers SpotOn 4.0.0beta2 as an install, or as an update if 4.0.0beta1 is installed. Without that URL LMS keeps offering 3.5.8, and the final 4.0.0 will be offered as an update over the beta. Removing the URL stops further beta updates; LMS does not move a plugin back to an older version by itself. The zip is downloaded from GitHub's release page, and that download sometimes fails in LMS with `Header line too long (limit is 8192)`: GitHub occasionally sends a header longer than LMS accepts. Try again later, or install by hand as below.

**Installing this beta by hand.** Download `SpotOn-v4.0.0-beta.2.zip` and `SHA256SUMS.txt` from the release page and check the zip's SHA-256 against its line there. Stop LMS. If SpotOn is installed, move the folder `<cachedir>/InstalledPlugins/Plugins/SpotOn` out of `InstalledPlugins/` as a backup. Unzip the archive into `<cachedir>/InstalledPlugins/`, so that `Plugins/SpotOn/` is created there, and give it the owner of the LMS service (on Debian `squeezeboxserver`). Start LMS. To go back, stop LMS and put the backup folder back.

Everything else is as in 4.0.0-beta.1 below.

### Fixed

- Settings page: the step marks of the setup block no longer show up as "â" on some LMS installs.
- Settings page: after a successful pairing the setup block shows the paired account instead of asking you to pair again.
- Settings page: the red "Soloist binary not found" line now turns into "Soloist ready" without a page reload once the binary is there.
- Pairing no longer fails when it overlaps SpotOn's hourly cleanup of leftover processes.
- Soloist: a pause in the Spotify app right after starting or skipping a track now pauses the LMS player.
- Track, artist and album names with umlauts and other non-ASCII characters now show correctly in Liked Songs, playlists, albums and the currently playing information. Names stored by 4.0.0-beta.1 are fetched again the next time they are shown.
- Soloist: the stream quality setting now reaches players whose name has umlauts.
- The Spotify username no longer appears in server.log or in the diagnostic bundle.
- Settings page: the Soloist binary line keeps checking after a failed status request.
- Soloist: while LMS plays a Spotify list, pause, play, seeking, next and previous in the Spotify app now control LMS. Starting something else in the Spotify app hands playback over to the app (Connect mode), while Spotify's own autoplay at the end of the list does not.
- Soloist, Connect mode: a seek in the Spotify app no longer ends playback on the LMS player a few seconds later.
- Soloist, Connect mode: starting an album in the Spotify app while the Connect session is paused now plays that album instead of running through several tracks and stopping.
- Soloist, Connect mode: opening a single track from outside the Spotify app (for example from a link) while a Connect session is paused no longer stops the LMS player about two seconds later.

### Known issues

- Soloist, Connect mode: after a seek in the Spotify app, LMS shows the new position at once, but you hear it only after about 6 to 7 seconds, on some setups later. The music is not meant to stop.
- Soloist, Connect mode: after restarting a quiet track from the Spotify app, the music starts again from the beginning while the LMS time display can stay at the old position.

## [4.0.0-beta.1] - 2026-10-25

**Installing this beta.** This beta is a GitHub pre-release with its own repository URL. In LMS, open **Settings > Plugins > Additional Repositories**, add `https://stiefenm.github.io/spoton/beta/repo.xml` and save; the Plugins page then offers SpotOn 4.0.0beta1 as an install or update. Without that URL LMS keeps offering 3.5.8, and the final 4.0.0 will be offered as an update over the beta. Removing the URL stops further beta updates; LMS does not move a plugin back to an older version by itself. The zip is downloaded from GitHub's release page, and that download sometimes fails in LMS with `Header line too long (limit is 8192)`: GitHub occasionally sends a header longer than LMS accepts. Try again later, or install by hand as below. This plugin-manager route is new with this beta; the manual route below is the tested one.

**Installing this beta by hand.** Download `SpotOn-v4.0.0-beta.1.zip` and `SHA256SUMS.txt` from the release page and check the zip's SHA-256 against its line there. Stop LMS. If SpotOn is installed, move the folder `<cachedir>/InstalledPlugins/Plugins/SpotOn` out of `InstalledPlugins/` as a backup. Unzip the archive into `<cachedir>/InstalledPlugins/`, so that `Plugins/SpotOn/` is created there, and give it the owner of the LMS service (on Debian `squeezeboxserver`). Start LMS. To go back, stop LMS and put the backup folder back. This route was tested on a Raspberry Pi (Linux) that had SpotOn installed before.

### Added
- **Soloist backend (Linux only)** - Spotify's official client as a second backend next to librespot, chosen in SpotOn Settings. It runs on Linux only (x86_64, aarch64, armhf), needs glibc 2.38 or newer and your own spak key, and each player pairs once by tapping it in the Spotify app. SpotOn downloads Soloist from Spotify on your LMS host and never ships it. With Soloist, Spotify's quality setting goes up to Lossless and the player receives FLAC 16, PCM or MP3. Tested on x86_64 Linux and on a Raspberry Pi (aarch64); armhf is not tested.
- **Automatic Soloist renewal and own builds** - Soloist builds expire 90 days after release. SpotOn renews them automatically 14 days before expiry, switches a player to the new build only while it is idle, and rolls back if the new build fails to start. You can also place your own build in `<cachedir>/spoton/soloist/manual/`; while a valid placed build is present, the automatic renewal pauses.
- **Soloist hint on systems that can run it** - librespot stays the default backend. On a Linux system that can run Soloist, SpotOn Settings shows a hint with a link to Spotify's key page and a field for the spak key; once a key is stored, the page offers the switch to Soloist.
- **Per-architecture audio shim for Soloist** - the plugin zip now carries the small PulseAudio stand-in library Soloist needs for each Linux architecture (x86_64, aarch64, armhf), so Soloist starts on a Raspberry Pi without a hand-built file.
- **Soloist audio pipeline keeps full output precision** - the audio pipeline now preserves Soloist's full output precision end to end (S32LE instead of a 16-bit down-conversion).
- **Explicit MP3 stream format now actually forces MP3** - a dedicated `smp` rule (via the system `lame` binary) serves both backends; if `lame` is missing, LMS shows a clear stream error instead of silently playing a different format.
- **"Up Next" Connect queue in the SpotOn menu** - shows the currently playing track and the live Spotify Connect queue on demand (exactly one API request per menu open, no polling). Soloist only. ([#135](https://github.com/stiefenm/spoton/issues/135))
- **Play All / Add to Queue on flat track lists** - Recently Played, Top Tracks, and Liked Songs now expose Material Skin's hover play actions. ([#161](https://github.com/stiefenm/spoton/issues/161))
- **Browse "More" menu matches the Now Playing track menu** - track and episode context menus in Browse now come from the same Track Info framework as Now Playing, adding Add to Playlist and the standard LMS items that were previously missing. ([#94](https://github.com/stiefenm/spoton/issues/94))
- **Backend-aware Stream Format dropdown** - OGG passthrough (librespot-only) is hidden from the per-player Stream Format setting when the Soloist backend is active; a stored OGG choice is preserved and restored when switching back to librespot.
- **Browse/Search/Library unified onto spclient.spotify.com via login5** - stored-credential accounts (ZeroConf/Keymaster/Soloist pairing) now serve Browse, Search, and Library reads through Spotify's internal spclient API instead of the public Web API. Since Phase 85 there is no Web API fallback behind it any more: an account without usable credentials gets a "Konto koppeln" (pair account) item instead. Search now returns up to 20 track results (double the Web API's Dev-Mode cap of 10), previously-removed `popularity`/`label` metadata fields are restored, and Liked Songs load without Web-API paging. Library writes (save/remove tracks/shows, add-to-playlist) run over spclient as well. A standalone `tools/spclient-smoke.pl` script is available for manual verification of the login5 + spclient chain without a running LMS instance.
- **Persistent Soloist daemon per player** - Spotify Connect for the Soloist backend now runs through a long-lived per-player daemon instead of spawning a process per track, closing the two-process data-dir lock hazard of the previous per-track model. Browse playback and Connect both stream through the same daemon's HTTP endpoint.
- **App-tap pairing replaces SSH `--pair`** - enable the Soloist backend and wait for the daemon to start, then select the player once in the Spotify app's device picker. No command line or SSH access needed; pairing is per player.
- **Seek restored for Soloist Browse playback** - the persistent daemon model lifts the hard seek-disable the previous per-track transcoder path required.
- **Build-expiry warning in Settings** - the per-player Soloist status table shows live daemon/pairing state, and a countdown warns before the pinned build's 90-day expiry (with a hard notice once expired).

### Changed
- **One-time pairing after the update from 3.5.x** - SpotOn migrates every account once when LMS starts. Accounts with playback credentials are taken over silently with their settings. An account that only had the browser login is marked "Please pair this account once"; one pairing with the same Spotify account in SpotOn Settings (**Konto koppeln**) fixes it. A custom client ID from 3.5.x is removed without a notice, because nothing uses it any more. The backend stays librespot after the update.
- **Platforms** - Windows and macOS run librespot only; Soloist exists for Linux only. This release was tested on Linux (fresh install and upgrade from 3.5.8, Debian 13), on a Raspberry Pi (Debian 13) and on Windows 11 (Browse playback; Spotify Connect on Windows not tested). macOS is CI compile only, not tested.

### Fixed
- **Stream Format now delivers what it says** - FLAC 16 is real lossless 16-bit FLAC, converted by LMS through a dedicated rule; PCM stays raw PCM and MP3 stays MP3. With Soloist, Auto picks FLAC 16 on FLAC-capable players, and players set to FLAC or Auto receive real FLAC for the first time. The player settings page now shows what each player receives. Known limitation: if you change a player's Stream Format and press Play within about 2 to 5 seconds, playback stops shortly after because SpotOn restarts its playback service for the new format; pressing Play again works, and the format display is correct a few seconds later.
- **SpotOn no longer hijacks standard MP3/Ogg internet radio** - SpotOn's internal `son` (Ogg passthrough) and `smp` (MP3 forcing) content types registered under the standard `audio/ogg` and `audio/mpeg` MIME strings; because LMS's type loader is last-writer-wins and plugin rows load after the server's own `types.conf`, every MP3 internet radio station on an LMS with SpotOn installed was routed into SpotOn's MP3-forcing rule instead of LMS's normal MP3 handling and never started playing (stuck at `waitingToPlay`), and Ogg radio was similarly routed into SpotOn's Ogg passthrough rule. Both content types now use SpotOn-specific MIME strings (`audio/x-sb-spoton-ogg`, `audio/x-sb-spoton-mp3`), matching the existing `soc` (Connect) row's namespacing; SpotOn's own Browse/Connect streams are unaffected since they resolve their format via `formatOverride`, never via MIME. The Ogg variant has shipped since v2.2.4; the MP3 variant was never in a release before this one.
- **Soloist Browse playback no longer pauses itself right after starting** - the daemon's confirmation of the exact track SpotOn had just requested was misclassified as an "unexpected" track change (a false positive of the autoplay defense), causing spurious corrections and, on the last queued track, an immediate session end with audio stopping after about a second.
- **Browse playback no longer hijacked by a restored Connect session after a daemon restart** - when Soloist restores its previous Spotify session on startup, the stale Connect claim is now released properly, so the next Browse play goes through the Browse path instead of being intercepted by Connect handlers.
- **Cyclic Browse stutter on the Soloist backend turned into a clean (possibly delayed) start** - the stream handoff to the player is now deferred until Soloist demonstrably produces audio (two-stage readiness check, up to 30 s), so LMS's ~10 s premature-end retry loop no longer collides with Soloist's slow decoder startup. The old failure mode (progressive stutter, ~5 s silence, position resetting to 0, repeating endlessly) becomes a bounded buffering wait; stalls longer than 30 s fall back gracefully to the previous behavior.
- **Player no longer hangs in BUFFERING after deselecting the device while paused** - control commands sent to an inactive Connect target now report a distinct status and LMS ejects the stale stream instead of buffering forever. ([#159](https://github.com/stiefenm/spoton/issues/159))
- **Group players no longer restart the song endlessly after pause → skip → play** - a skip while Spotify is paused no longer force-unpauses the group against a silent source. ([#158](https://github.com/stiefenm/spoton/issues/158))
- **Progress bar no longer lags behind after a mid-song Connect handoff** - the playback position is resynced the moment audio actually starts flowing to LMS. ([#128](https://github.com/stiefenm/spoton/issues/128))
- **Player power state restored after a Connect session ends** - a player that Connect powered on is powered off again when the session ends; players that were already on stay on. ([#151](https://github.com/stiefenm/spoton/issues/151))
- **No more surprise auto-play after an LMS restart** - a dormant Connect session re-announced by a freshly (re)started daemon no longer starts playback on its own; the session stays visible and manually resumable.
- **Connect track skips reconnect in under a second (Soloist)** - the historical ~8s audio gap on Spotify-app skips is gone in the final pipeline (5 measured runs, 0.13 to 0.88s), and permanent timing instrumentation ships for any recurrence.
- **Search pagination no longer returns empty pages for mixed results** - the spclient search offset guard now compares against the track-filtered result count.

### Removed
- **`sox` dependency and the per-track Soloist launcher** - the per-track `sol` convert-conf rule/content-type and the generated per-track wrapper script are fully retired now that Soloist runs exclusively as the persistent daemon above.
- **`spoton-helper protobuf` subcommand** - superseded by the pure-Perl `ProtobufLite.pm` decoder used directly by the new spclient unification above; no external process is needed to decode collection/recently-played/rootlist data anymore.
- **Web API login (PKCE), Developer App and custom client ID** - SpotOn no longer uses the Spotify Web API, its browser login or a per-user Developer App. Accounts pair in the Spotify app, Browse/Search/Library run over Spotify's client endpoints, and the Web API token part of the status page is gone.

## [3.5.8] - 2026-08-22

### Fixed
- **"Recently Played" and "Made For You" home icons now theme-aware on Material Skin** — icons use the Material Skin `MTL_icon_` convention (`history`, `auto_awesome`) for automatic light/dark theme adaptation, matching the Top Tracks icon (`trophy` via icon-map.json). PNG fallbacks remain for non-Material skins. ([#124](https://github.com/stiefenm/spoton/issues/124))
- **JiveLite / piCorePlayer lists no longer show empty rows past the first API page** — all Browse, Library, Search, and Add-to-Playlist menus now fill JiveLite's fixed 200-item blocks with bounded multi-page fetches, instead of stalling at Spotify's single-page API limit (10-100 items depending on endpoint) and leaving trailing positions permanently empty. Partial failures during a multi-page fetch now report a truncated-but-consistent item count instead of an unfillable total. ([#157](https://github.com/stiefenm/spoton/issues/157))
- **Rate-limit state cleared on Client ID switch** — switching Client IDs no longer carries stale rate-limit cooldown from the previous ID.

## [3.5.7] - 2026-08-18

### Fixed
- **Concurrent Browse requests during a 429 window no longer show empty pages** — when one request triggers a 429, other Browse (GET) requests arriving during the Retry-After window are now deferred and retried automatically after the window closes (with jitter to prevent bursts), instead of returning an instant "No results" page with no log trace. Write requests (play/pause/seek/volume) keep fail-fast behavior. ([#155](https://github.com/stiefenm/spoton/issues/155))
- **Rate-limit short-circuits now visible in server.log** — upgraded from debug to info level across all three API pipelines, making the "invisible empty page" pattern diagnosable at normal log verbosity.
- **"Temporarily rate limited" message instead of "No results"** — when a request is rate-limited and cannot be deferred, the OPML menu now shows a localized explanation (11 languages) instead of the confusing generic "No results".

## [3.5.6] - 2026-08-18

### Fixed
- **Transparent auto-retry on 429 rate limits** — when Spotify returns a 429 with a short Retry-After (≤30s), SpotOn now waits and retries once automatically instead of showing an instant "no result" page. Covers all three API pipelines (Browse, Pathfinder Home, Web Player Playlists). A second consecutive 429 still fails fast as before. ([#155](https://github.com/stiefenm/spoton/issues/155))

## [3.5.5] - 2026-08-18

### Changed
- **Settings UX polish** — Client ID section is now the first item in Account Settings. Removed redundant nested details section (single wizard remains). Removed devmode quota warning and redundant Redirect URI hint from the auth section. "Default mode" relabeled to "bundled ID" in the remove link.
- **Re-authorization banner** — after changing the Client ID, a prominent orange banner appears at the top of Settings linking to the Connect Account section, matching the playback auth banner style.

## [3.5.4] - 2026-08-18

### Fixed
- **Client ID section moved to top of Account Settings** — the shared-quota warning and custom ID input are now the first item users see, instead of being buried below Pathfinder Hash.

## [3.5.3] - 2026-08-18

### Fixed
- **`/login` handler no longer returns 404** — the handler registration used a regex object as a hash key, which stringified to `(?^:^login$)` instead of matching `login`. Now uses a plain string key. ([D-01](https://github.com/stiefenm/spoton/issues/147))
- **Local rate-limit short-circuits now distinguishable from real 429s** — a single Spotify 429 no longer cascades into phantom 429s on unrelated endpoints. Local cache-based short-circuits are tagged as `rate_limited_local` with debug logging, making the Status page's 429 count accurate. ([#152](https://github.com/stiefenm/spoton/issues/152))
- **Classic Skin Settings page reloads after OAuth** — the PKCE success popup now redirects the opener tab back to Settings, so the connected account state is immediately visible without a manual page reload.

### Changed
- **Bundled Client ID skips startup limit probe** — SpotOn no longer sends 8 API requests to detect endpoint limits on every LMS restart when using the bundled Client ID. The limits are known constants for the shared ncspot Extended Quota app. Saves API quota across 138+ installations. The `force` re-probe option remains available.
- **Settings UX clearly communicates shared vs. private API quota** — bundled mode shows an amber shared-quota warning recommending a personal Client ID; custom mode shows a green private-quota confirmation. The Client ID input is now directly visible (not inside a collapsed section), and a re-authorization hint appears when accounts are already connected.
- **Client ID description reframed** — bundled mode is presented as "works out of the box but shared", custom mode as "recommended for the best experience" (previously: bundled as default, custom as "advanced").
- **i18n: 4 new + 3 reworded string keys** across all 11 languages (CS, DA, DE, EN, ES, FR, IT, NL, NO, PL, SV) with genuine translations.

### Added
- **TROUBLESHOOTING.md: rate-limit section** — explains the shared-bucket cause of frequent 429s and recommends creating a personal Spotify Developer App.

## [3.5.2] - 2026-08-17

### Fixed
- **Audio key timeout no longer drops the session** — librespot now retries audio key requests up to 2 times on timeout after AP reconnects, and fails the track cleanly instead of feeding encrypted bytes to the decoder. Previously, a single 1500ms timeout after an access-point reconnect would cause "continuing without decryption" → decoder failure → session drop. Binary rebuilt with patched librespot (`spoton v3.0.2`). ([#150](https://github.com/stiefenm/spoton/issues/150), upstream [librespot#1742](https://github.com/librespot-org/librespot/pull/1742))

## [3.5.1] - 2026-08-17

### Fixed
- **Health check no longer restarts daemon mid-playback on AP drops** — Signal 1 (`session_valid=false`) now defers daemon restart while actively playing (`idle_secs ≤ 30`). Transient Spotify access-point reconnects no longer kill active Connect sessions. ([#149](https://github.com/stiefenm/spoton/issues/149))
- **Audio key response timeout now detected by Auth Health** — `classifyAudioKeyError` recognizes client-side key timeouts after AP reconnects and surfaces them in the Status page. Previously these failures were invisible to all monitoring. ([#150](https://github.com/stiefenm/spoton/issues/150))

## [3.5.0] - 2026-08-16

### Added
- **Authorize Playback (ZeroConf pairing)** — a new "Authorize Playback" section in Settings lets you pair SpotOn with the Spotify app via mDNS discovery. Start pairing, then select the shown device in your Spotify app. This replaces the previous auto-derivation approach and is required once per account for playback and Spotify Connect. ([#147](https://github.com/stiefenm/spoton/issues/147))
- **Browser fallback for playback authorization** — for networks where the Spotify app can't discover SpotOn via mDNS (Docker, VLANs), a browser-based authorization flow is available as a nested option inside the Authorize Playback section.
- **Auth Health dashboard** — the Status page now shows "Web API Token" and "Playback Credentials" as separate rows with credential source (Spotify app pairing / browser authorization) and clear remediation guidance when either is missing.
- **Provenance migration** — existing accounts from pre-3.5 are automatically tagged with their credential source on first startup; no re-authorization needed.
- **`--get-token` mode restored in librespot binary** — the capability manifest now includes `get_token: true` for integrations that need Web API tokens from librespot.
- **OPML playback-auth hint** — when playback credentials are missing, the browse menu shows a non-blocking hint directing the user to SpotOn Settings instead of failing silently.

### Changed
- **Settings page reorganized into three sections** — Account (authorization, pairing, sp_dc, Pathfinder, Custom App), Global Settings, Diagnostics. The Custom Developer App control is always visible as a collapsed details element (no longer hidden behind a preference). ([#147](https://github.com/stiefenm/spoton/issues/147))
- **Two-step authorization model** — step 1 connects your Spotify account (Web API), step 2 authorizes playback via pairing. All UI text across 11 languages reflects this model. ([#147](https://github.com/stiefenm/spoton/issues/147))
- **Default PKCE identity switched to ncspot Extended Quota Client ID** — the previous default shared a global rate-limit bucket with all librespot and Spotify Desktop users, causing 429 errors. The new default has its own dedicated bucket. ([#147](https://github.com/stiefenm/spoton/issues/147))
- **Onboarding guide updated** — four steps: Connect Account, Authorize Playback, optional sp_dc cookie, optional Pathfinder hash. The Developer App step was removed (not needed for default mode).

### Fixed
- **429 rate limiting on /me and Web API calls** — eliminated by switching from the shared Keymaster Client ID to the ncspot Extended Quota ID with its own rate-limit bucket. ([#147](https://github.com/stiefenm/spoton/issues/147))
- **Credential crash-loop auto-derivation removed** — daemon credential crashes now escalate to a playback-auth flag with exponential backoff instead of silently re-deriving credentials in a loop. ([#147](https://github.com/stiefenm/spoton/issues/147))
- **Limit probe no longer competes with user requests after 429** — the endpoint limit detection now checks for active rate-limit state before firing and retries after 30s, preventing probe calls from extending a 429 window.
- **Pairing status poll no longer runs forever on server reset** — the polling JS now handles the `idle` state as a terminal condition, resetting the UI instead of polling indefinitely.
- **Browser fallback 30-minute cooldown cleared on fresh authorization** — a new OAuth round-trip now resets the derive rate limiter so users aren't stuck waiting after transient failures.
- **`/login` raw handler anchored** — the LMS raw function handler now uses an anchored regex (`qr{^login$}`) preventing it from hijacking unrelated URLs containing "login" in their path.
- **Pairing cleanup on plugin shutdown** — `cancelPairing()` is now called during `shutdownPlugin` to stop the mDNS helper and polling timer.

## [3.4.0] - 2026-08-08

### Added
- **Recent search history (last 50 entries, newest-first)** — the dedicated search page now shows a "New Search" input followed by previous queries, each with a context menu to delete a single entry or clear all history. History is stored, deduplicated, and capped at 50 entries. Contributed by @urknall in [PR #145](https://github.com/stiefenm/spoton/pull/145).

### Fixed
- **PCM double attenuation in Connect fallback mode** — the binary now uses a PassthroughMixer that tracks the Spotify volume slider and keeps VolumeChanged events flowing but never attenuates decoded samples; LMS/squeezelite is the single volume attenuator in every mode (previously ~-6 dB extra at LMS volume 50 in PCM mode). Credit the analysis by @urknall in [#143](https://github.com/stiefenm/spoton/issues/143). ([#144](https://github.com/stiefenm/spoton/issues/144))
- **Fixed-output players (Digital Volume Control off) and sync groups with a fixed-output master are now genuinely bit-perfect in PCM mode** — the broken `VolumeCtrl::Fixed` semantics of the previous volume path no longer apply. ([#144](https://github.com/stiefenm/spoton/issues/144))
- **Classic Skin split the SpotOn main menu into separate sections** — the top-level Search entry used `type => 'search'`, which Classic Skin interprets as a section break. It now uses `type => 'link'` and navigates to the dedicated search page, matching Spotty's two-step UX pattern. ([PR #145](https://github.com/stiefenm/spoton/pull/145))

### Changed
- **librespot dev-branch pin refreshed to `9c7d7561`** — descendant of the CDN-fallback fix ([librespot#1722](https://github.com/librespot-org/librespot/pull/1722)), which remains included.

## [3.3.5] - 2026-08-04

### Fixed
- **Spotify app volume slider showed arbitrary default for fixed-volume players** — the `fixed` branch now seeds `--initial-volume 100` so the slider starts at 100% instead of librespot's internal default. Note: the flag is 0–100 scale (u8), scaled to 0–65535 internally by the daemon. ([#137](https://github.com/stiefenm/spoton/issues/137))
- **Account switch toast in Material Skin showed raw HTML** — the confirmation item no longer carries `type => 'text'`, which triggered Material Skin's client-side div-wrapping. Matches the Like/Unlike confirmation shape that already toasts correctly. ([#136](https://github.com/stiefenm/spoton/issues/136))
- **Auth Health Dashboard showed "Audio Key: Denied" after daemon crash-loop recovery** — the `denied` cache state (TTL `never`) was never cleared. Now clears the stale denial when no error signature is present and the player is actively streaming, proving audio keys are being granted. ([#141](https://github.com/stiefenm/spoton/issues/141))

## [3.3.4] - 2026-08-03

### Fixed
- **Account switcher stranded Material Skin and Classic users on the confirmation page** — switcher items no longer carry `type => 'link'`, so Material Skin's inline action handling executes the switch and shows the confirmation as a toast instead of navigating into a new page; JiveLite keeps navigating back via `nextWindow => 'parent'`. Classic shows the confirmation page (ecosystem standard, same as Spotty). Follow-up to the v3.3.3 fix. ([#136](https://github.com/stiefenm/spoton/issues/136))
- **Sync group membership changes no longer restart the Connect daemon / drop the Spotify Connect session** — the device name now uses a static localized suffix (e.g. "Kitchen (Group)") instead of the composed syncname ("Kitchen & Living Room & Bedroom"), so adding or removing members to an already-synced group no longer triggers a daemon restart. Solo-to-group and group-to-solo transitions still restart (idle-guarded to protect active streams). Device appears as "PlayerName (Group)" in the Spotify app while synced. ([#143](https://github.com/stiefenm/spoton/issues/143))

## [3.3.3] - 2026-08-02

### Fixed
- **Material Skin HomeExtra rows returned page 1 for every page** — the memoization cache key now includes pagination args (index/quantity) so subsequent pages within the 60s TTL return their own items instead of re-serving page 1. ([#133](https://github.com/stiefenm/spoton/issues/133))
- **Menu shows the previous account name after switching** — the account switcher now returns to a re-fetched main menu via `nextWindow => 'parent'` so the active account name updates immediately. ([#136](https://github.com/stiefenm/spoton/issues/136))
- **Connect always used digital volume attenuation** — players with Digital Volume Control disabled in LMS player settings now start librespot with `--volume-ctrl fixed` for external amps (full-scale output, Spotify-app slider does not attenuate). Players with digital volume enabled keep the existing linear behavior. ([#137](https://github.com/stiefenm/spoton/issues/137))
- **Status page account order shuffled between auto-refreshes** — `getAccountIds()` now returns sorted keys and `renderAuthHealth` sorts `Object.keys()` at render time, pinning display order regardless of Perl hash randomization. ([#138](https://github.com/stiefenm/spoton/issues/138))
- **Material Skin home rows did not refresh after account switch, authentication, or removal** — a new `refresh()` helper clears the HomeExtra memoization cache and signals Material Skin, wired at four state-change points. ([#139](https://github.com/stiefenm/spoton/issues/139))

## [3.3.2] - 2026-07-27

### Added
- **Material Skin: Main Menu and Playlists as HomeExtra scrolled rows** — SpotOn's top-level navigation (Home, Search, Library, Podcasts) and the user's playlists are now available as optional scrolled rows on the Material Skin home screen, matching Spotty's feature set. Enable them in Material Skin's home screen settings. ([#132](https://github.com/stiefenm/spoton/issues/132))

## [3.3.1] - 2026-07-25

### Fixed
- **Search overview counts now match drill-in totals** — the search overview and drill-in page now use the same single-type API calls. Previously, the combined multi-type search returned different per-type totals, so the overview label disagreed with the drill-in's actual pagination total. ([#130](https://github.com/stiefenm/spoton/issues/130))
- **Podcast search (Shows/Episodes) now paginates past the first 10 results** — drill-in maps the LMS page index to the API offset and reports `offset`/`total` back to the menu framework, including nameless-entry ignore placeholders and a 50-offset cap matching Dev Mode limits. ([#130](https://github.com/stiefenm/spoton/issues/130))
- **Search items named "0" were hidden** — the nameless-entry predicate treated the literal name `"0"` as falsy. Now uses `defined` check. ([#130](https://github.com/stiefenm/spoton/issues/130))
- **Search icon missing in Classic Skin** — the main menu search entry used an incorrect image path.
- **Artist feed missing grid/cover toggle in Material Skin** — Albums, Singles, Compilations, and Appears On category items now have image keys, enabling Material Skin's view toggle. ([#124](https://github.com/stiefenm/spoton/issues/124))
- **Podcast feed missing grid/cover toggle** — My Podcasts, Shows, and Episodes category items now have image keys.

## [3.3.0] - 2026-07-24
### Added
- **Seek from JiveLite/LMS UIs now works during Spotify Connect playback** — the seek slider was disabled for Connect streams (`canSeek` returned 0). Seeking now forwards the target position to the Connect binary via `/control/seek` without restarting the LMS stream. Relative seeks (`+N`/`-N`) and seek-to-0 are supported. ([#129](https://github.com/stiefenm/spoton/issues/129))

### Fixed
- **Search category results were capped at the first API page** — drilling into Tracks/Albums/Artists/Playlists from search showed the same first 10 results on every page. `_searchTypeFeed` now maps the LMS page index to the API offset and reports `offset`/`total` back to the menu framework, enabling real pagination. ([#130](https://github.com/stiefenm/spoton/issues/130))
- **Search pagination breaks when API returns nameless entries** — nameless items are now mapped to XMLBrowser `ignore` placeholders instead of being filtered out, keeping offset/total aligned across page boundaries. ([#130](https://github.com/stiefenm/spoton/issues/130))
- **Search total exceeds Spotify's 1000-offset limit** — the advertised total is now capped at 1000 to prevent paging into guaranteed API errors. ([#130](https://github.com/stiefenm/spoton/issues/130))

## [3.2.3] - 2026-07-23
### Fixed
- **Connect progress bar divergence on mid-song resume** — the change handler no longer pushes a premature `newmetadata` notification at track-change time, which was sending a definitive position=0 to LMS clients before the real position arrived. The notification is now deferred to `_fetchTrackMetadata`'s failure paths (stale-API discard, 429 backoff, parse error), preserving the rapid-skip progress reset from the #126 fix without the eager wrong push. ([#126](https://github.com/stiefenm/spoton/issues/126))
- **Mid-song Connect resume position stays at 0** — the `needs_position_sync` flag in the librespot Connect handler now survives an intervening `TrackChanged Some→Some` event. Previously, a second TrackChanged before the first Playing event unconditionally cleared the flag, so the seek notification with the real position never fired. Both Playing handler branches now consume the flag via atomic swap. (librespot-spoton 3.0.1, [#126](https://github.com/stiefenm/spoton/issues/126))

## [3.2.2] - 2026-07-23
### Fixed
- **Connect seek/skip doesn't update progress bar on JiveLite/SqueezePlay** — the seek and track-change handlers in Connect mode now trigger a status push so subscribed displays resync immediately. Previously, LMS silently dropped the notification because no nested command was executed. ([#126](https://github.com/stiefenm/spoton/issues/126))
- **UTF-8 double-encoding on Status and Settings pages** — player names and other non-ASCII text (e.g. "Küche") now render correctly instead of mojibake ("KÃ¼che"). The `_jsonResponse` helper was wrapping `to_json()` output in a redundant `encode('UTF-8', ...)`. ([#125](https://github.com/stiefenm/spoton/issues/125))

### Added
- **Home feed icons for Material Skin grid/cover toggle** — Recently Played, Made For You, and Top Tracks entries now carry menu icons, enabling the grid/cover-view toggle on the Home feed. ([#124](https://github.com/stiefenm/spoton/issues/124))
- **Search result category icons** — Top Result, Tracks, Albums, Artists, and Playlists categories in search results now have distinct icons.
- **Made For You as Material Skin scrolled row** — available in MS Settings → Home Screen alongside Recently Played and Top Tracks. Degrades cleanly when sp_dc is not configured. ([#125](https://github.com/stiefenm/spoton/issues/125))

## [3.2.1] - 2026-07-23
### Fixed
- **Autoplay silently overrides Don't Stop The Music** — the Autoplay toggle in SpotOn Player Settings now controls Spotify Connect autoplay only and no longer writes to the DSTM provider setting. SpotOn no longer auto-claims DSTM for all players, and saving SpotOn settings no longer overwrites your chosen DSTM provider (LastMix, MusicIP, Random Mix, etc.). To use SpotOn recommendations for Browse queues, select "SpotOn Recommendations" in LMS Player Settings > Don't Stop The Music. ([#117](https://github.com/stiefenm/spoton/issues/117))

### Added
- **DSTM status display** — SpotOn Player Settings now shows the current Don't Stop The Music provider status as read-only info, with a hint pointing to LMS Player Settings for configuration.

## [3.2.0] - 2026-07-22
### Fixed
- **Material Skin grid-view toggle broken by artwork-less items** — playlists, albums, or tracks without Spotify artwork now show LMS-core fallback images instead of empty strings, so Material Skin's grid/cover-view toggle stays available for the entire list. Applied to all 8 item builders. ([#124](https://github.com/stiefenm/spoton/issues/124))

### Added
- **Material Skin home-screen integration** — new HomeExtras module registers "Recently Played" and "Top Tracks" as scrolled rows on the Material Skin home screen. Loads silently as a no-op when Material Skin is not installed. ([#125](https://github.com/stiefenm/spoton/issues/125))
- **Menu icons for all skins** — top-level entries (Home, Search, Library, Podcasts, Account Switcher) and library submenu entries (Liked Songs, Albums, Artists, Playlists) now have distinct icons, improving navigation in Material Skin and all other LMS skins.
- **HomeExtras robustness** — scrolled-row feeds filter out error/auth textarea items (preventing junk cards) and memoize results for 60s per player (preventing uncached API calls on every home-screen refresh).

## [3.1.3] - 2026-07-21
### Fixed
- **DSTM silent failures** — five bugs in Don't Stop The Music that caused silent fallback to local music: multi-artist query strings that Spotify couldn't match, unclamped random offset producing empty results, `getLimit('search')` returning 0 for blocked endpoints, and dead code (`_searchForSeeds`) that wasted API calls and could trigger rate-limit self-sabotage.
- **DSTM single-artist feedback loop** — only the first seed artist was used, producing tracks from one artist that then reinforced itself in successive cycles. Now collects up to 3 unique artists from a deep seed window (last 20 playlist tracks), shuffles per cycle, and excludes previously DSTM-generated tracks via tagging.
- **DSTM self-queueing** — search results could include tracks already in the playlist. Now builds an exclusion set from the current playlist and filters results against it.
- **Artist name mangling** — "Tyler, The Creator" was incorrectly split into "Tyler". Now preserves comma-containing artist names where the post-comma text starts lowercase.
- **Lazy re-probe hardening** — blocked endpoints stayed permanently blocked after re-probe (cleared now), auth failures mid-probe disabled future re-probes (restored now), and any HTTP 400 triggered probe storms (now gated on limit-related error messages only).

### Added
- **DSTM diversity pool** — injects up to 3 tracks from the user's Spotify top tracks (medium-term, cached 30 min) into each DSTM mix for taste-relevant variety beyond the seed artists.
- **DSTM recent-URI deduplication** — per-client rolling list of the last 30 DSTM-queued URIs (24h TTL) prevents the same tracks from reappearing across successive cycles.
- **Lazy API limit re-probe** — when a limit-related HTTP 400 occurs and the last probe was more than 6 hours ago, SpotOn automatically re-probes endpoint limits without requiring an LMS restart. ([#123](https://github.com/stiefenm/spoton/issues/123))

## [3.1.2] - 2026-07-20
### Fixed
- **Artist Albums pagination broken in Material Skin** — `_artistAlbumsFeed` fetched only one API page but reported the full `total` to LMS, causing Material Skin to show "scroll for more" indefinitely. Added the same play-all/`_fetchAllPages` pattern that `_playlistFeed` already had. Also applied to `_savedAlbumsFeed`, `_userPlaylistsFeed`, and `_savedShowsFeed` which had the same structural vulnerability for large collections. ([#121](https://github.com/stiefenm/spoton/issues/121))
- **Stale API limits after Client ID switch** — the binary-search limit detection was not re-triggered when switching between custom and bundled Client IDs. The Status page continued to show limits from the previous Client ID, and the higher caps of the bundled ID were not utilized. Now calls `Client->reset()` on Client ID change so the probe re-runs after re-authentication. ([#122](https://github.com/stiefenm/spoton/issues/122))

## [3.1.1] - 2026-07-18
### Fixed
- **Playlists empty for Development Mode Client IDs** — Spotify's Feb 2026 API changes serve a different response schema for Dev Mode apps (`item` key instead of `track`/`album`/`show`). SpotOn assumed the legacy schema everywhere, causing empty playlists, saved tracks, saved albums, and saved shows. Added `_normalizeLibraryItem` helper at all 8 consumer sites to handle both schemas transparently. ([#119](https://github.com/stiefenm/spoton/issues/119))

## [3.1.0] - 2026-07-18
### Added
- **Bundled Client ID (fallback)** — SpotOn ships a shared community Client ID with Extended Quota access. Users whose own Developer App has API restrictions (HTTP 400/403) can remove their Client ID from Settings to use the fallback. The ID is borrowed from the ncspot open-source project without explicit permission — users are encouraged to use their own Client ID when possible.
- **Granular API Limit Detection** — probes 5 endpoint classes individually on startup (search, library, artist albums, album tracks, playlist items) instead of 2. Each class gets its own binary-search limit detection. A 403 on one endpoint no longer aborts detection for the others. Detected limits and blocked endpoints are shown on the Status page.
- **PKCE token invalidation on Client ID change** — switching between bundled and custom Client ID (or changing to a different custom ID) automatically deletes stored tokens and prompts re-authentication.
- **TokenManager revocation detection** — distinguishes `invalid_client` (revoked Client ID) from `invalid_grant` (user revocation) with targeted messages in Settings and OPML.

### Changed
- **Settings UX** — bundled mode uses a loopback redirect URI with copy-paste auth flow (no Spotify Developer App required). Custom mode continues to use the GitHub Pages relay. The copy-paste field is visible from page load in bundled mode.
- **API limit clamping** — `getArtistAlbums` and `getAlbumTracks` now internally clamp the `limit` parameter to the detected value (defense-in-depth), matching the existing `search()` behavior.

### Fixed
- **Artist albums HTTP 400** — `_artistAlbumsFeed` used the `library` limit class (50) for the `artists/{id}/albums` endpoint, which Spotify caps differently for Dev Mode apps. Now uses a dedicated `artist_albums` limit class. ([#118](https://github.com/stiefenm/spoton/issues/118))

## [3.0.3] - 2026-07-17
### Added
- **API Limit Auto-Detection** — on startup, probes Spotify's enforced `limit` parameter maximum per endpoint class (Search, Library, Playlist Items) using binary search. Uses detected limits dynamically instead of hardcoded values. Displayed on the Status page under "API Limits". Apps with higher quotas automatically get better pagination; restricted apps stay within their enforced bounds.

## [3.0.2] - 2026-07-17
### Fixed
- **Search returns HTTP 400 for some Client IDs** — search calls sent `limit=50`, but the Feb 2026 Dev Mode changes cap `/v1/search` at `limit=10`. Spotify enforces this per-app; now hard-clamped to 10 across all search call sites. ([#118](https://github.com/stiefenm/spoton/issues/118))
- **DSTM causes API throttling under PKCE** — Don't Stop The Music fired up to 12 API calls in a ~100ms burst, risking 429 rate limiting that could disrupt playback. Removed dead `/recommendations` endpoint (removed by Spotify Nov 2024), staggered seed searches with 200ms delays, reduced seed count from 5 to 3. Worst case now 7 calls over ~1.4s.
- **HTTP 400 errors show no detail on Status page** — 400 responses now include Spotify's error message (e.g. "HTTP 400 for search: Invalid limit") instead of just the status code.

## [3.0.1] - 2026-07-17
### Fixed
- **Windows: Clear Logs blocked by open stderr handle** — v3.0 made stderr capture always-on, which held a file lock on Windows preventing log deletion. Handle is now closed immediately on Windows (read-by-path still works).
- **PKCE success page opens without LMS navigation** — after auth, the popup tab now closes automatically instead of redirecting to a frameless Settings page.
- **Status page card order** — Auth Health card moved to the top, followed by API & Tokens, Player, Errors, System Info.
- **Popup-blocker awareness** — added a note near the PKCE auth button that browsers must allow pop-ups.

## [3.0.0] - 2026-07-17
### Changed
- **Authentication**: PKCE OAuth replaces ZeroConf/Keymaster as the primary auth mechanism
- **Token management**: PKCE-native TokenManager with refresh token rotation
- **Connect**: Stored credentials derived from PKCE tokens (no ZeroConf needed for Connect)
- **Auth Health Dashboard**: Per-account status indicators, shown on the Status page

### Added
- **PKCE OAuth flow** via GitHub Pages static relay (one-click browser auth)
- **sp_dc cookie support** for Made For You playlists (Pathfinder integration)
- **Credential derivation**: automatic conversion of PKCE tokens to Connect credentials
- **Migration detection and guided re-auth flow** for existing v2.x accounts
- **Auth Health Dashboard** showing PKCE, sp_dc, Connect, migration, and audio-key status
- **Client-ID PKCE setup wizard** in Settings

### Removed
- **Keymaster token service** (`hm://keymaster/token/authenticated`) — all code paths removed
- **ZeroConf as auth mechanism** (retained only for guest LAN Connect discovery)
- **`--get-token` binary mode** (replaced by PKCE refresh in pure Perl)
- **Dual-token flavor system** in Client.pm (single PKCE token per account)

### Fixed
- **Playlist play-all from folder-level "Play now"**: CLI/Material Skin-driven play-all commands leave `quantity` undefined (unlike the Classic/Web UI, which sends `quantity>=500`). The play-all trigger now fires on `quantity` being undefined OR `>=500`, applied uniformly across Liked Songs, Shows, Albums, and Playlists.

## [2.3.18] - 2026-07-09
### Fixed
- **Connect silent failure with LMS password protection (GH #116)**: when LMS password protection is enabled, the Connect daemon's JSON-RPC notify to LMS was silently rejected with HTTP 401. SpotOn sent the stored SHA1 password hash via Basic Auth, but LMS re-hashed it (double hash), causing a mismatch on every request. Added the `X-Scanner` header that LMS accepts for backend processes authenticating with the stored hash directly — matching Spotty's original implementation. Connect now works with password protection enabled.

## [2.3.17] - 2026-07-09
### Fixed
- **Keymaster 403 shows as confusing JSON parse error (GH #99)**: when librespot exits with code 0 but Keymaster returns HTTP 403, the output contains only stderr log lines. The JSON parser misinterpreted the timestamp `[` as a JSON array start, producing `JSON parse error on --get-token` instead of the actual cause. The parse-failure path now runs the same Keymaster diagnostics (HTTP status code, error payload) as the exit-nonzero path, showing `keymaster_status: HTTP 403` and `no valid token in --get-token output` instead.

## [2.3.16] - 2026-07-09
### Fixed
- **Daemon crash-loop on multi-player systems (GH #113)**: daemon starts are now staggered with a 3-second delay between players, preventing simultaneous mDNS port contention. With 6 players, daemons start over ~15 seconds instead of all at once. Delay scales down automatically for 20+ players to fit within the watchdog window.
- **Port-capture timeout too short**: increased the async port-announcement timeout from 5 seconds to 10 seconds, reducing false-positive timeout aborts on slower systems.
- **Stagger timers survive plugin shutdown**: pending stagger timers are now properly cancelled during plugin shutdown, preventing orphaned daemon processes.

### Changed
- **Diagnostic report: Token & API Status section**: the downloadable diagnostic report now includes account display name, API request/429 counters, rate-limit status, and recent token error history — making Keymaster 403 issues immediately visible without requiring server.log analysis.
- **Diagnostic report: removed dead browse-errors.log section**: the "Browse Errors" section referenced a log file that was never written. Removed from the diagnostic bundle, log size calculation, and clear-logs handler.

## [2.3.15] - 2026-07-06
### Fixed
- **Browse playback error when daemon not running**: `ProtocolHandler::new()` now returns `undef` when the unified daemon is not running for a Browse URL, matching the existing Connect URL behavior. Previously, the raw `spoton://track:...` URL fell through to LMS's generic HTTP handler, causing a confusing `Couldn't resolve IP address for: track` DNS error instead of a clean stream-open failure. Reported by @jmhunter in GH #112.

## [2.3.14] - 2026-07-06
### Fixed
- **Connect OGG no audio on first track**: the `/stream` handler hardcoded a 3-page OGG header count, but Vorbis Comment and Setup headers can share a single page (2 pages total). When only 2 arrived, the 3-second timeout fired, headers were skipped, and squeezelite received an undecodable stream — progress bar looping at 0–1s with no audio. Replaced the fixed count with an `AtomicBool` completion signal from the sink, snapshotted headers inside the wait loop to eliminate a TOCTOU race, and added a `>= 2` fallback at timeout for the audio-key throttle scenario. Reported by @urknall on Raspberry Pi.

## [2.3.13] - 2026-07-06
### Fixed
- **Connect OGG stale header replay on rapid skip**: the `/stream` handler now verifies that buffered OGG headers match the current track's serial before replaying them. Previously, a rapid skip could cause LMS to receive headers from the previous track before the sink had processed the new serial, corrupting the Vorbis decoder setup. Shared `ogg_header_serial` atomic between sink and handler, with serial validation in the header-wait loop and replay skip on mismatch. Reported by @urknall via Telegram.

## [2.3.12] - 2026-07-05
### Fixed
- **ReplayGain double adjustment (GH #108)**: when SpotOn normalization is enabled, LMS no longer additionally applies its "Default Adjustment for Remote Streams." New `trackGain()` method in ProtocolHandler suppresses the LMS-side adjustment when librespot already handles gain. Reported by @CornelisJ.
- **Connect OGG gapless timeline drift**: replaced per-track rate-limiter reset with a continuous cumulative OGG timeline across serial boundaries. Eliminates the buffer-latency gap between gapless tracks and prevents progressive timing drift in long playlists. Improvements from PR #107 by @urknall.
- **Connect OGG rapid-skip header corruption**: OGG header pages are now buffered individually (per-page) instead of as whole decoder chunks. Fixes reconnecting clients receiving invalid stream setup data when a chunk spans a track boundary during rapid skipping.
- **Connect OGG granule offset**: first audio page frames are now fully counted in the continuous timeline (granule_offset = 0 at serial change), preventing ~93ms per-track accumulation over long gapless sessions.
- **Connect OGG header continuation pages**: header detection now accepts granule ≤ 0 (not just == 0), correctly handling Vorbis setup headers that span OGG page boundaries.

### Changed
- **Connect OGG zero-copy**: `Bytes::from()` for chunk ownership and `chunk.slice()` for header page references eliminate unnecessary memory copies on the audio hot path.
- **Connect PCM gapless simplified**: removed explicit rate-limiter reset on PCM track transitions — gapless PCM audio is continuous, so `frames_consumed` and `began_at` naturally carry across track boundaries.

## [2.3.11] - 2026-07-05
### Fixed
- **Windows: Browse/Library broken since v2.3.2**: `Proc::Background` stdout redirect silently fails on Windows services — the async token fetch (introduced in v2.3.2) never got the `ISWINDOWS` guard that `Daemon.pm` already had. Token JSON went nowhere, causing `--get-token` to always fail. Now uses `SPOTON_TOKEN_FILE` env var on Windows, matching the proven `SPOTON_PORT_FILE` pattern. Forum #183 by @foxesden.

## [2.3.10] - 2026-07-05
### Fixed
- **Connect track transition rate limiting**: reset the Connect stream rate limiter on track changes without re-applying the 2s buffer latency as a pause. Prevents audio gaps on gapless transitions. PR #106 by @urknall, with additional fixes for buffer_latency_ns permanence and start()/dispatcher race guard.
- **Connect OGG header race on skip**: the `/stream` relay now waits up to 3s for OGG header pages before starting delivery, fixing intermittent `vorbis_decode error: -132` when LMS reconnected before the new track's headers were buffered.
- **Forum monitor CI**: fixed non-fast-forward push failure when concurrent runs landed between checkout and push.

## [2.3.9] - 2026-07-04
### Fixed
- **Daemon restart on normalization toggle**: changing the "Volume Normalization" checkbox in Server Settings now immediately restarts the librespot daemon. Previously, `formatOverride()` would return the new format (OGG passthrough) while the daemon still output PCM, causing silence until LMS restart or the 60s watchdog caught up.

## [2.3.8] - 2026-07-04
### Added
- **Release year metadata**: album release year is now propagated through all track metadata paths (browse items, connect updates, album tracks, deferred cache flushes, async refetch) and displayed in LMS track info via the native `infoYear` provider. PR #104 by @urknall.

### Fixed
- **Volume normalization was a no-op**: the "Volume Normalization" checkbox in SpotOn settings had no effect — the `--enable-volume-normalisation` flag was passed to the daemon but never parsed. Now wired through to both Browse and Connect PlayerConfig. Users switching from Spotty with normalization enabled may have experienced louder (potentially clipping) output. Note: normalization has no effect in OGG Passthrough mode (librespot only normalizes decoded PCM).
- **Auto format + normalization**: when streaming format is set to "Auto" and normalization is enabled, SpotOn now selects PCM instead of OGG Passthrough — otherwise normalization would silently do nothing.
- **Release year "0000" guard**: Spotify's placeholder date `"0000"` for tracks with unknown release dates is now filtered out instead of displaying year 0000.

## [2.3.7] - 2026-07-03
### Added
- **Runtime metadata propagation**: `setCurrentTitle` is now called on both the logical (`spoton://`) and stream (HTTP) URL so renderers that key display metadata off the stream URL (e.g. UPnPBridge/WiiM) get correct titles. `_applyRuntimeMetadata` propagates duration and title to the playing song with a recursion guard, gated to the actively playing song only. Based on PR #100 by @urknall.
- **OPML item enrichment**: track, episode, and album item builders now include explicit `title`, `artist`, `album`, and `favorites_title` fields for richer metadata on third-party controllers and correct favorites naming.
- **Songinfo duration**: track duration is now propagated to the `RemoteTrack` object so LMS songinfo (Titelinformationen / More menu) displays track length.

### Fixed
- **Favorites naming**: saving a track to favorites from the songinfo page now shows "Title — Artist" instead of the raw `spoton://` URL.
- **streamFormat labels**: removed confusing "(DirectStream)" suffix from OGG Passthrough and PCM option labels; replaced "DirectStream-capable" with "when supported" in descriptions. Suggested by @urknall.
- **streamFormat description**: removed outdated "Connect always uses PCM DirectStream" reference; now points to Connect OGG Override.
- **Streaming Mode description**: added "changes take effect on next track" hint to all 11 locales.

## [2.3.5] - 2026-07-03
### Added
- **Streaming Mode preference**: per-player Direct/Proxy toggle with a global server-wide default. Proxy mode forces LMS to relay the stream, preserving metadata for third-party players like WiiM via UPnPBridge. Configurable in Server Settings (global default) and Player Settings (per-player override). Addresses #96.
- **URL canonicalization**: `getMetadataFor()` and `getIcon()` now map daemon HTTP URLs (`http://host:PORT/track/ID`) to `spoton://track:ID` cache keys, eliminating metadata cache misses when LMS calls `parseDirectHeaders()` with the direct-stream URL.

## [2.3.4] - 2026-07-03
### Fixed
- **Token parse error on Keymaster 403**: when librespot exits 0 but outputs only stderr log noise (e.g. `[timestamp ERR ...]` from a Keymaster 403), the `[` was misinterpreted as a JSON array start, producing a confusing parse error. Now runs Keymaster diagnostics (HTTP status, error payload) and logs a clear message. Fixes #99.

## [2.3.3] - 2026-07-02
### Fixed
- **Third-party player metadata**: exploded track items now include separate `title`, `artist`, and `album` fields that LMS maps onto the RemoteTrack object. This allows `standardTitle()` to compose the client's configured `titleFormat` (e.g. "Title by Artist from Album") instead of showing only the combined "Title - Artist" string. Fixes metadata display on WiiM Ultra and similar players that rely on `current_title`. Fixes #96.
- **Time::HiRes import**: added missing `use Time::HiRes` in ProtocolHandler.pm and guarded `currentPlaylistUpdateTime()` calls with `->can()` in both Connect.pm and ProtocolHandler.pm to prevent runtime errors on clients that don't implement the method. Based on PR #98 by @urknall.

## [2.3.2] - 2026-07-02
### Fixed
- **API deadlock prevention**: `uri_escape_utf8` for non-ASCII search queries (Björk, CJK) — previously could leak `$inflightCount` and deadlock all API requests. Cache lookup now runs before token fetch to avoid unnecessary token refreshes.
- **Token fetch timeout**: async token fetch with 15s watchdog replaces blocking backtick call that could hang the LMS event loop. Added in-flight coalescing to prevent token refresh stampede on cache expiry.
- **Credentials cleanup**: `removeAccount` now deletes the credentials directory from disk.
- **Web UI crash**: `_getAccountId` no longer crashes with undef `$client` when browsing SpotOn from the web UI without an attached player.
- **Album pagination loop**: album explode now uses the raw API offset instead of filtered count, preventing an infinite loop when tracks are skipped (e.g., unavailable tracks).
- **Connect metadata bleed**: `change`/`seek`/`volume` events now have Connect guards — metadata from Connect playback no longer overwrites Browse metadata. `newTrack` flag leak fixed with 10s expiry timer.
- **Pause after Spotify disconnect**: `ready` handler no longer force-resumes playback after a Spotify app disconnect — player stays paused if it was paused.
- **Crash-loop cooldown**: watchdog no longer resets the 30-minute cooldown every 60s. Health-restart rate-limit is now tied to the player MAC, not the daemon object.
- **Credentials in process list**: LMS auth credentials are passed via environment variable instead of command-line argument, no longer visible in `ps aux`.
- **Daemon subscriptions**: event subscriptions are now properly unsubscribed on shutdown.
- **Async port wait**: daemon port detection no longer blocks the LMS event loop for up to 5s.
- **Rapid-skip session teardown**: superseded Browse requests now return HTTP 409 instead of counting as failures that could tear down the Spotify session. `browse_cancel` properly aborts the stream.
- **Stream relay generation**: reconnecting `/stream` clients get their own relay channel instead of sharing one — prevents audio corruption.
- **Connect/Browse timeouts**: LMS notify calls in Rust have a 10s timeout instead of the 2min OS default. Graceful shutdown no longer hangs on active `/stream` clients.
- **Reconnect backoff**: failed Browse reconnects use exponential backoff instead of infinite immediate retry.
- **DSTM multi-account**: Don't Stop The Music now uses the per-client account instead of only the global account.
- **Discovery PID tracking**: `bsd_glob` replaces glob for Windows compatibility. Discovery process PID is tracked for clean shutdown.
- **Cache version constant**: unified across all modules to prevent silent cache schema divergence.
- **pgrep safety**: helper process detection uses `quotemeta` to prevent regex injection from binary paths.

## [2.3.1] - 2026-07-02
### Fixed
- **Bitrate preference**: `--bitrate` flag is now wired to the librespot daemon, honoring the per-player bitrate preference (96/160/320 kbps). NowPlaying metadata shows the actual stream bitrate instead of always displaying "320k". Fixes #97.
- **Metadata polling for third-party players**: `currentPlaylistUpdateTime()` is now called before `newmetadata` notifications in both Connect and Browse async metadata paths, ensuring polling clients (WiiM Ultra, web UI) detect metadata updates via `playlist_timestamp`. Follows the Podcast/RemoteLibrary plugin pattern.
- **Exploded track item title format**: replaced em dash (U+2014) with standard dash in track `name` field for consistent `current_title` formatting across players.
- **`--check` capability manifest**: `lms-auth` is now correctly reported as `true`.

## [2.3.0] - 2026-07-02
### Added
- **OGG Vorbis Passthrough (Connect)**: Spotify Connect streams can now deliver raw OGG/Vorbis to players that support it, skipping CPU-intensive PCM decoding. Auto-detected via player format announcement; configurable per-player (`streamFormat` pref: auto/ogg/pcm).
- **OGG Vorbis Passthrough (Browse)**: single-track Browse playback also supports OGG passthrough with the same auto-detection logic.
- **Shared passthrough resolver**: `resolvePassthroughForClient()` in DaemonManager provides a single source of truth for OGG passthrough decisions across Browse, Connect, and NowPlaying display.
- **Context Menu cleanup**: removed `trackInfoURL` override from ProtocolHandler — LMS now shows its native Song Info items instead of the broken Spotify web link. Fixes #55.
- **Favorites artwork**: added `getIcon()` to ProtocolHandler so LMS Favorites show album artwork instead of the generic SpotOn plugin icon.

### Fixed
- **Connect OGG rate-limiting**: granule_position-based wall-clock pacing ensures OGG data flows at real-time speed, preventing Spirc/audio desync where the Spotify app skipped ahead while LMS was still buffering.
- **Gapless track transitions (OGG)**: OGG serial number change detection resets the rate-limiter on gapless transitions — librespot does not call stop()/start() between gapless tracks, so the serial number is the only reliable track boundary signal.
- **Connect Pause/Resume**: resume handler now uses `track->url` (the original `spoton://connect-*` URL) instead of `streamUrl` (which becomes the HTTP proxy URL after `canDirectStream`). Previously, resume always restarted the stream from 0:00.
- **Resume position offset**: captures the first audio page's granule_position as a baseline offset so the rate-limiting formula starts from 0 relative to `began_at` after pause/resume, instead of sleeping for the entire track prefix.
- **Negative granule guard**: `.max(0)` before i64-to-u128 cast prevents a negative relative_granule (from a missed serial change in a multi-page chunk) from wrapping to ~2^64 and hanging the audio thread for ~420 years.
- **OGG header replay on Connect reconnect**: buffered OGG BOS + Vorbis setup headers are replayed when squeezelite reconnects to the `/stream` endpoint, ensuring the decoder always receives valid stream initialization.
- **Keymaster 403 diagnostics**: error payload is now parsed and logged with client-id context; no-op fallback eliminated.
- **explodePlaylist format**: returns OPML items hash instead of bare URL array, fixing playlist population in some LMS skins.
- **Song Info web link**: shows Spotify web link instead of raw `spoton://` URL.

### Changed
- **NowPlaying format display**: shows actual stream format (PCM vs OGG) based on passthrough state instead of always showing OGG.
- **Context menu prefix**: SpotOn context menu items now prefixed with "SpotOn:" for clarity.

## [2.2.0] - 2026-06-30
### Added
- **Session Health Monitoring**: the unified daemon's `/health` endpoint now returns JSON with `session_valid`, `session_age_secs`, and `idle_secs` fields. The Perl side polls each daemon every 60 seconds and proactively restarts daemons with stale Spotify sessions (invalid session or >4h idle) before users experience cold-start playback failure.
- **Status Page: Session Health**: the diagnostic status page now shows per-daemon session validity, session age, and idle time with live-updating green/red indicators.

### Fixed
- **me/* endpoint fallback**: API requests to `me/*` endpoints (library, playlists, player state) now fall back to the bundled token when Keymaster returns 403 for a custom Client ID. Previously, only Browse/Search had this fallback — library and player endpoints failed silently. (#91)
- **Status page crash resilience**: all five data collectors in `_statusDataHandler` are now wrapped in `eval` guards — a failing collector returns an empty default instead of crashing the entire status page.
- **Browse fail counter race**: the consecutive-failure counter is no longer incorrectly reset when `serve_track_request` returns a slow 404 after the 500ms early-status timeout.
- **Health restart crash-loop**: health-triggered daemon restarts are now rate-limited to once per 5 minutes, preventing indefinite restart cycles when a session is permanently dead.
- **Health check error logging**: JSON parse errors from the `/health` endpoint are now logged with the raw response body instead of being silently discarded.
- **Status page XHR pileup**: added 4-second request timeout and switched from `setInterval` to `setTimeout`-chained polling to prevent request accumulation when LMS is slow.
- **Stale health data display**: the status page now shows "invalid" when the health endpoint is unreachable, instead of displaying the last successful (potentially outdated) snapshot.

### Changed
- **Watchdog log cleanup**: three `initHelpers` log lines that fired every 5 seconds (>800/day) downgraded from INFO to DEBUG.

## [2.1.8] - 2026-06-29
### Fixed
- **Custom Client ID fallback**: when a custom Spotify Developer App Client ID fails token retrieval (Keymaster 403/404), SpotOn now automatically falls back to the bundled token for Browse/Search/Library requests. Previously, a failing custom Client ID caused "No results" with no recovery. Fixes #86, #91.

### Changed
- **Custom Client ID documentation**: Settings page, Setup Guide, README, and Troubleshooting now clarify that custom Client IDs only work with older (pre-2025) Spotify Developer Apps. Newly created apps are rejected by Spotify's Keymaster server — this is a Spotify-side restriction, not a SpotOn bug.

## [2.1.7] - 2026-06-29
### Fixed
- **Pause guard**: pause commands that were silently swallowed during HTTP stream setup or track transitions are now detected and re-applied automatically. Uses a per-client timer chain that monitors play mode for up to 5 seconds after a pause, re-issuing the pause if the stream setup overrides it. Explicit user resume clears the guard immediately.

### Changed
- **Custom Client ID docs**: README now notes that Developer App owners must have Spotify Premium (required since Feb 2026). Added troubleshooting entry for empty search results with custom client IDs.
- **CDN 404 troubleshooting**: added entry for track skip / 404 errors with upgrade and `/etc/hosts` workaround guidance.

## [2.1.6] - 2026-06-29
### Changed
- **librespot upgraded to dev branch** (post-v0.8.0): includes CDN fallback fix (#1722), 32-bit overflow fix (#1678), multi-address connection fix (#1651), credential file permissions (#1650), and volume-ctrl fixed fix (#1642). Combined with SpotOn's existing 404 retry layer (3 attempts, 2s delay), this provides significantly improved playback reliability against Spotify CDN issues.

### Added
- **Diagnostic logging for pause events**: tracks `newsong` race conditions and pause mode state for intermittent pause-not-working investigation

## [2.1.5] - 2026-06-28
### Fixed
- **Connect credential isolation**: Connect sessions from a different Spotify user no longer overwrite the Browse account's `credentials.json`. Reconnect sessions now use a credential-free cache, preserving audio key caching while preventing credential writes. Fixes regression from Phase 14 where `Spirc::new()` always called `store_credentials=true`.

## [2.1.4] - 2026-06-28
### Fixed
- **Multi-account switch**: Settings page account switch now clears per-player overrides so all players fall back to the new global account. Previously, players that had been switched via the OPML menu silently ignored the Settings switch. (#75)
- **Account removal cleanup**: removing an account now clears per-player preferences pointing to the deleted account
- **OPML switch breadcrumb**: removed nested "SpotOn" link from account switch confirmation to prevent breadcrumb stacking in Default skin

## [2.1.3] - 2026-06-28
### Fixed
- **Browse 404 retry crash**: `_retryStream` called non-existent `shuffleIndex` — replaced with correct `streamingSongIndex` API. Affected users who hit a transient 404 from the browse daemon (e.g. audio-key throttle, CDN issues). (#60)
- **Docker/s6 daemon startup**: `Proc::Background` stdout redirect fails in Docker containers with s6 process supervisor — the daemon's port announcement was never captured. Now uses `SPOTON_PORT_FILE` env var on all platforms so the daemon writes its port directly to the tempfile. (#60)
- **Manual credential transfer docs**: instructions in TROUBLESHOOTING.md were broken — placing `credentials.json` in a hash directory never registered the account in preferences. Replaced with the `__DISCOVER__/` flow (place file, visit Settings page). Added Docker/Kubernetes notes. (#52)

## [2.1.2] - 2026-06-26
### Fixed
- **Play-All performance**: large playlists and Liked Songs (1000+ tracks) no longer cause song skips or extreme slowdown. Metadata cache writes are now deferred to background batches of 50 per event-loop tick, preventing SQLite I/O from blocking audio streaming. Reduces API token usage from 200+ to <30 for 1633 Liked Songs. (#51)

## [2.1.1] - 2026-06-26
### Added
- **Add to Playlist**: track and episode context menus now include "Add to Playlist" — shows a paginated picker of the user's Spotify playlists, selecting one adds the item via Spotify API with confirmation popup

### Fixed
- **Playlist pagination**: playlist picker reads pagination offset from correct LMS parameter source

## [2.1.0] - 2026-06-26
### Added
- **More Context Menu**: track info menu now shows Artist View, Album View, and Like/Unlike for tracks; View Show and Follow/Unfollow for episodes. Navigation items link directly into SpotOn Browse. Resolves #29, #33.

### Fixed
- **Cache-key normalization**: trackInfoMenu now normalizes `spoton:` to `spoton://` before cache lookup, preventing silent Artist/Album View disappearance when LMS passes non-double-slash URL form
- **Episode menu guard**: Follow/Unfollow item for episodes is now guarded behind showId availability check, preventing invalid API calls on cache miss
- **Like item consistency**: Like/Unlike item attributes (`type`, `favorites`) aligned between trackInfoMenu and trackInfoURL entry points

### Changed
- **Shared ID extraction**: artist/album ID extraction consolidated into `_extractTrackIds()` helper, replacing 4 inline copies across Plugin.pm, ProtocolHandler.pm, and Connect.pm

## [2.0.9] - 2026-06-25
### Added
- **Status Page**: standalone diagnostic dashboard at `/plugins/SpotOn/status.html` — dark-themed 4-card grid with Player Daemon Health, API & Tokens, Recent Errors, and System Info. Auto-polls every 5 seconds, pauses when browser tab is hidden. Link in Settings Diagnostics section.
- **API telemetry**: request counter, 429 counter, and rate-limit status tracked in Client.pm with `statusSnapshot()` method for Status Page
- **Error ring-buffer**: last 30 errors stored in Status.pm, displayed newest-first in Status Page

### Fixed
- **Browse 404 retry**: transient audio-key throttles from Spotify no longer cause immediate track skip — retries up to 3 times with 2-second delay before skipping. Prevents playlist playback from stopping when consecutive tracks hit temporary 404s.
- **Search routing**: search requests now route through bundled token with limit raised to 50 results per type

## [2.0.8] - 2026-06-25
### Added
- **Troubleshooting guide**: setup page links to TROUBLESHOOTING.md for Docker/VLAN/mDNS issues with manual credential transfer instructions (11 languages)

### Fixed
- **Windows: static VCRUNTIME**: Visual C++ Runtime is now statically linked — no separate redistributable install needed
- **Windows: log file fallback**: daemon falls back to stderr logging if SPOTON_LOG_FILE can't be opened (prevents crash-loop on permissions errors)
- **Windows: shell escaping**: escape `%` characters in cmd.exe commands to prevent environment variable injection
- **Windows: orphan cleanup**: use `tasklist` instead of PowerShell (avoids enterprise execution policy restrictions)

## [2.0.7] - 2026-06-25
### Fixed
- **Windows daemon startup**: Proc::Background stdout/stderr redirect fails on Windows services (no valid STDOUT/STDERR file descriptors). Port capture now uses `SPOTON_PORT_FILE` env var — daemon writes port directly to a file. Daemon logging uses `SPOTON_LOG_FILE` env var — logs written to file instead of stderr. Both mechanisms bypass Proc::Background handle redirect entirely. (#40)
- **Windows orphan cleanup**: replaced deprecated `wmic` with PowerShell `Get-Process` + PID-based filtering

## [2.0.6] - 2026-06-25
### Fixed
- **Windows daemon startup**: replaced pipe+IO::Select with cross-platform tempfile polling for port capture — IO::Select fails on pipe filehandles on Windows where select() only works on sockets (#40)
- **Windows orphan cleanup**: replaced deprecated `wmic` (removed from Windows 11) and blanket `taskkill /IM` with PowerShell `Get-Process` + PID-based filtering that protects active daemons
- **Tempfile robustness**: eval-wrapped tempfile creation, stale tempfile cleanup on daemon start, partial-write guard with EOL anchor

## [2.0.5] - 2026-06-24
### Fixed
- **Windows binary compatibility**: switched from MinGW cross-compilation to native MSVC build on GitHub Actions — the MinGW-built binary failed to run on Windows 11 with "incompatible with 64-bit Windows" error (#40)

## [2.0.4] - 2026-06-24
### Fixed
- **Diagnostic bundle download truncated**: Content-Length header and actual body size could mismatch on non-ASCII log content — now encodes to UTF-8 before measuring and sending
- **Diagnostic bundle expanded**: now includes unified daemon logs (`*-unified.log`), browse error log, and SpotOn-related entries from LMS server.log (last 200 lines)
- **Log size calculation**: Settings page now shows total size of all SpotOn logs (connect + unified + browse errors), not just connect logs
- **Clear logs**: now also deletes unified daemon logs alongside connect and browse error logs

## [2.0.3] - 2026-06-24
### Fixed
- **Browse session auto-reconnect**: when the Spotify TCP connection drops overnight, Browse mode now detects consecutive track failures and automatically reconnects the session — previously all tracks failed with 404 until LMS restart
- **Event dispatcher after Spirc reconnect**: Connect notifications (start/stop/volume/seek) no longer silently stop working after a ZeroConf credential rotation — the event dispatcher is now respawned with a fresh player event channel
- **CSRF protection on settings endpoints**: clearLogs, discovery/start, and discovery/stop now validate X-Requested-With header when LMS authentication is enabled
- **Windows token refresh**: shell commands for `--get-token` now use double-quotes on Windows instead of Unix single-quotes, fixing "filename, directory name, or volume label syntax is incorrect" errors (#40)
- **Diagnostic bundle expanded**: now includes unified daemon logs (`*-unified.log`) and SpotOn-related entries from LMS server.log — log size calculation and clear-logs updated accordingly
- **Cache version alignment**: ProtocolHandler, Connect, and DontStopTheMusic modules now use the same cache namespace version as Plugin.pm
- **12 code review findings**: use warnings in 3 modules, Retry-After minimum backoff, UTF-8 Content-Length, helperCheck explicit return, library action allowlist, HTTP body limit on /control/*, CRLF sanitization, TCP graceful shutdown, translated URL cap, fetchAllPages circular reference cleanup, reconnect timeout 503, source-before-execute for Connect loop prevention

## [2.0.2] - 2026-06-24
### Fixed
- **Browse session auto-reconnect**: when the Spotify TCP connection drops overnight, Browse mode now detects consecutive track failures and automatically reconnects the session — previously all tracks failed with 404 until LMS restart

## [2.0.1] - 2026-06-23
### Fixed
- **Play All performance**: Material Skin Play All on large lists (1600+ liked songs) no longer triggers individual API calls per track — results are served from an in-memory cache populated by the initial batch fetch (15s instead of 10+ minutes)
- **formatOverride dead fallback**: removed `son` fallback that referenced deleted transcoding pipelines — always returns `soc` now, preventing silent playback failure when the daemon is temporarily down
- **Browse sync-proxy missing alive check**: added `$helper->alive` guard to prevent routing to a crashed daemon's stale port
- **Connect toggle not detected**: toggling Spotify Connect on/off in player settings now correctly restarts the daemon with the updated `--enable-connect` flag
- **DSTM auto-config respects user choice**: auto-configuration of Don't Stop The Music provider only applies to players that never saved their SpotOn settings, avoiding silent overwrite of the user's deliberate choice
- **Play-all cache eviction**: `_playAllItemCache` entries older than 120s are now proactively evicted to prevent unbounded memory growth on long-running LMS instances

## [2.0.0] - 2026-06-23
### Added
- **Unified Browse + Connect daemon**: Browse and Spotify Connect now run in a single persistent process per player instead of separate daemons — eliminates per-track process spawning, halves memory footprint
- **HTTP track serving**: Browse mode streams tracks via HTTP from the persistent daemon instead of the old pipe-based `--single-track` pipeline — no process startup delay, no broken-pipe edge cases
- **Podcast episode route**: `/episode/{id}` endpoint in the unified daemon for podcast streaming alongside `/track/{id}`
- **Rapid-skip debounce**: `browse_abort_gen` counter detects superseded track requests and cancels them before hitting Spotify's audio-key API
- **Daemon lifecycle: account removal**: removing a Spotify account now immediately stops all daemons and restarts them with fresh credentials on ZeroConf re-authentication (~2s instead of up to 60s)
- **Daemon lifecycle: scheduleInit()**: public method for external callers (TokenManager, Settings) to trigger daemon restart without function-reference issues
- **DSTM auto-configuration**: Don't Stop The Music provider is now automatically set for all players with autoplay enabled — no more silent DSTM failures on players that never opened SpotOn settings

### Fixed
- **Sync group: stale daemon name after unsync** — name-mismatch check in `startHelper()` detects when a daemon's Spirc name doesn't match the current sync state and restarts it (fixes [#25](https://github.com/stiefenm/spoton/issues/25))
- **Sync group: no Connect audio on re-sync** — merged LMS event dispatcher and mode-watcher into a single async task, eliminating the race condition that dropped the `start` notification to LMS (fixes [#25](https://github.com/stiefenm/spoton/issues/25))
- **Early track skip in Browse mode** — tracks no longer cut short before finishing; the old pipe-based architecture could lose buffered data on process exit, especially with FLAC transcoding (fixes [#28](https://github.com/stiefenm/spoton/issues/28))
- **Browse/Connect mode transitions** — Spirc shutdown on Browse takeover, ready-event suppression during Browse, Connect metadata bleed prevention
- **Settings/Player.pm** — fixed stale `Connect::DaemonManager` reference (module removed in v2.0), now uses `Unified::DaemonManager->scheduleInit()`

### Changed
- **Autoplay tooltip** updated to explain it controls both Connect autoplay and Browse DSTM together
- `custom-convert.conf` simplified to single `soc pcm * *` entry (all legacy `son-*` pipelines removed)
- Binary version bumped to 2.0.0
- All `--single-track` mode code removed from Rust binary
- Legacy Browse::DM, Browse::Daemon, Connect::DM, Connect::Daemon Perl modules removed

### Removed
- `browseMode` / `daemonMode` toggle preferences (unified is the only mode)
- `son-*` transcoding pipelines from `custom-convert.conf`
- `--single-track` and `--browse-daemon` CLI modes from the Rust binary

## [1.9.1] - 2026-06-22
### Fixed
- Prefetch hang watchdog redesigned: URL-based "same song after 10s?" check replaces fragile elapsed-arithmetic approach — more robust, seek-safe, max 13s worst-case hang

## [1.9.0] - 2026-06-22
### Added
- **Browse Error Recovery**: Unavailable tracks (region-locked, removed, CDN error) are now detected via `PlayerEvent::Unavailable` — binary exits with code 1 within seconds instead of hanging forever
- **Browse Error Diagnostics**: Single-track stderr captured to `browse-errors.log` when diagnosticMode is on; included in diagnostic bundle under "Browse Errors" section; Clear Logs removes it
- **Prefetch Hang Watchdog**: Detects when player stalls at end of track because the next track's pipeline failed (unavailable, audio key error) and forces skip automatically

### Changed
- Single-track safety-net timeout reduced from 30s to 5s (Unavailable events fire within 1-2s)
- Binary version bumped to 1.3.0 (new PlayerEvent channel loop replaces `await_end_of_track`)

### Fixed
- diagnosticMode rapid-toggle race condition: `killTimers` before `setTimer` prevents duplicate Connect daemon instances
- STDERRLOG injection unified from two-pass substitution to single regex (eliminates implicit ordering dependency)
- 500KB log tail-read pattern extracted to `_readLogTail` helper (was duplicated in diagnostic bundle)
- clearLogs message no longer reports misleading "deleted N of M" count

### Known Limitations
- Rapid skipping through many tracks can trigger Spotify audio-key throttling (`error audio key 0 2`) causing temporary skip of available tracks — this is a Spotify-side session-burst rate limit, identical to Spotty behavior. A persistent Browse daemon (Backlog #8) would eliminate this.
- Prefetch of unavailable tracks causes ~10-30s of audio stalling at the end of the preceding song before the watchdog forces a skip — LMS buffer management limitation, also addressed by Backlog #8.

## [1.7.8] - 2026-06-21
### Fixed
- `getMetadataFor` no longer logs Error-level backtrace when LMS passes `Slim::Schema::RemoteTrack` instead of URL string — downgraded to debug (fixes [#14](https://github.com/stiefenm/spoton/issues/14))

### Changed
- Connect daemon `RUST_LOG` now tied to diagnosticMode setting — `spoton=info,librespot=warn` when off (default), `spoton=debug,librespot=info` when on
- Connect daemon stderr routed to `/dev/null` when diagnosticMode is off — no more `*-connect.log` files in normal operation
- Toggling diagnosticMode restarts all Connect daemons so log settings take effect immediately
- Connect log total size shown next to "Clear Logs" button in settings

## [1.7.7] - 2026-06-20
### Added
- Play-all on playlists, liked songs, albums, and podcast shows now fetches ALL tracks/episodes via full API pagination (fixes [#16](https://github.com/stiefenhofer/spoton/issues/16))
- Reusable `_fetchAllPages` async paginator helper for all feed functions
- Recursive pagination in ProtocolHandler show-explode path (matching existing album/playlist patterns)

### Fixed
- Play-all detection threshold raised to `qty >= 500` to avoid triggering full pagination during normal browsing on non-Material-Skin clients
- Circular reference memory leak in recursive `$fetchPage` closures (broken with `undef` at exit points)
- Missing null-track guard in `_savedTracksFeed` play-all branch (consistent with `_playlistFeed`)

## [1.7.6] - 2026-06-19
### Fixed
- Material Skin now shows "OGG, SpotOn Connect" instead of just "OGG" (parenthesized part was stripped)
- `glob()` replaced with `bsd_glob()` to handle spaces in LMS cache directory paths

### Changed
- Deduplicated `_largestImage` across Plugin, ProtocolHandler, and Connect modules
- Extracted `_jsonResponse` helper in Settings (eliminates 5x JSON response boilerplate)
- Extracted `_extractShowIds` in API Client (eliminates 3x URI-to-ID regex)
- Merged `_doShowLibraryAction` into `_doLibraryAction` with options parameter
- Forum monitor draft generation now retries 3x with backoff on transient API errors

## [1.7.5] - 2026-06-19
### Fixed
- Stale credentials from failed auto-setup permanently blocked ZeroConf re-authentication
- Duplicate variable declarations in `startDiscovery` caused Perl warnings on every call
- Off-by-one in podcast show feed when Follow button was present on first page
- Developer App ID setup guide now correctly marked as "optional, recommended" (was "optional, advanced")

## [1.7.4] - 2026-06-18
### Fixed
- ZeroConf discovery auth race condition: credentials were deleted before account creation because `location.reload()` replayed the POST form data, re-triggering `startDiscovery()`
- Discovery start/stop buttons no longer trigger spurious "changes saved" banner (moved from form POST to AJAX endpoints)
- IPv6 discovery fallback: systems with `ipv6.disable=1` can now use ZeroConf discovery (dual-stack bind falls back to IPv4)

### Changed
- Setup guide rewritten: account connection is now step 1, Developer App moved to optional section at the bottom
- Setup guide now explains that Spotify app won't show a success animation (expected behavior)
- Connect-hint image removed from setup guide (replaced by detailed text instructions)
- Binary updated to v1.2.0 with vendored librespot-discovery patch

## [1.7.3] - 2026-06-18
### Changed
- Connect daemon log is now truncated on each daemon start instead of appending indefinitely
- Diagnostic report download is now a proper button (was a styled link)

### Added
- "Clear Daemon Logs" button in Settings (always visible, deletes all `*-connect.log` files)

## [1.7.2] - 2026-06-18
### Changed
- `getMetadataFor` ref guard now logs a backtrace (`logBacktrace`) to trace the caller when LMS passes an object instead of a URL string

### Added
- Troubleshooting entry: ZeroConf auth shows "Connecting" forever in Spotify app (expected behavior, credentials are received successfully)

## [1.7.1] - 2026-06-17
### Fixed
- Streaming crash on Squeezebox hardware: `parseDirectHeaders` called non-existent SUPER method on `RemoteStream` — now delegates to `Slim::Player::Protocols::HTTP` explicitly
- Perl warning `md5_hex called with reference argument` when LMS passes object instead of URL string to `getMetadataFor`
- Zombie daemons after plugin disable/uninstall: added `shutdownPlugin()` to stop all Connect daemons and cancel timers on plugin shutdown

## [1.7.0] - 2026-06-17
### Fixed
- Seek bar showed 0:00 duration — seeking was impossible (duration propagation via `$song->duration()`)
- LMS Favorites unplayable — items used `spotify:` URIs instead of `spoton://` URLs
- Queue showed "Loading..." for all tracks after playing album/playlist from Favorites

### Added
- `explodePlaylist`: resolves album, playlist, and show containers from Favorites into playable tracks
- Metadata pre-caching during container resolution — queue shows titles and artwork immediately
- Episode support in async metadata refetch (`_asyncRefetch`)
- `parseDirectHeaders` for Connect DirectStream duration propagation

## [1.6.3] - 2026-06-16
### Fixed
- Follow/Unfollow button restored in show feed with correct offset correction

## [1.6.2] - 2026-06-16
### Fixed
- Episode click opened wrong item when Follow button was present (index shift)

## [1.6.1] - 2026-06-16
### Fixed
- Search results opened wrong item — Material Skin re-request offset bug
- Show save/remove uses correct `me/shows` endpoints instead of unified `me/library`

## [1.6.0] - 2026-06-15
### Added
- Podcast support: browse saved shows, search podcasts, play episodes
- Show details with episode list, explicit content markers
- Follow/Unfollow shows via library actions
- Episode info view with lazy-load show navigation
- Play/Queue/Favorites buttons on track and episode items (songinfo)
- 27 new i18n string keys across 11 languages for podcast UI
- TROUBLESHOOTING.md and enhanced GitHub issue templates

### Changed
- Date and duration formatting refactored to `cstring()` for full i18n support

## [1.5.1] - 2026-06-15
### Fixed
- Docker: daemon uses actual LMS server address instead of hardcoded `127.0.0.1`
- Docker: mDNS discovery routes through LMS host with loopback fallback guard
- Connect reconnect: reset `current_track` on Stopped event to prevent silent playback
- Player Settings now distinguishable from Server Settings in sidebar

### Added
- Credential pre-check before Connect daemon start (prevents crash-loop)
- Built-in diagnostic system: enable in Settings, download diagnostic bundle
- DIAG logging across all modules (Client, TokenManager, Connect, Daemon, ProtocolHandler)
- Clickable link from Server Settings to active player's SpotOn settings
- Settings split into separate server and player settings classes

## [1.5.0] - 2026-06-14
### Added
- Podcast API foundation: `getShow`, `getShowEpisodes`, `getSavedShows`, `search(type=show,episode)`
- Podcast browse: saved shows list, show detail with episodes, podcast search
- `user-read-playback-position` scope for episode resume points
- Setup guide hint in 11 languages

### Fixed
- Dark theme: replaced hardcoded light-theme colors with `rgba`/opacity
- Publisher display: embedded in show name for Default skin compatibility

## [1.4.3] - 2026-06-13
### Fixed
- Deduplicated discovery UI entries
- String test coverage aligned with actual keys

## [1.4.2] - 2026-06-13
### Fixed
- Account switcher UX with add-account discovery feedback
- CI conditional Rust build (skip rebuild when only Perl changes)

## [1.4.1] - 2026-06-12
### Fixed
- Like/Unlike Material Skin compatibility and state display
- Release binary naming collision (platform suffix added)

### Added
- Auto-build plugin ZIP in CI release job

## [1.4.0] - 2026-06-11
### Added
- macOS Universal Binary (Intel + Apple Silicon) via CI `lipo` + ad-hoc codesign
- `Helper.pm` auto-detects macOS and selects `Bin/darwin/spoton`
- Gatekeeper hint on Settings page for macOS users (11 languages)
- macOS build jobs in CI pipeline

## [1.3.0] - 2026-06-10
### Added
- Like/Unlike button for tracks and albums
- Connect credential isolation (per-player cache directories)
- Connect volume sync between Spotify and LMS

## [1.1.0] - 2026-06-06
### Added
- Multi-arch binary distribution (6 Linux targets + Windows)
- Stream metadata in Songinfo (mode, format, bitrate)
- Connect-DSTM (Don't Stop The Music) with Spirc-native autoplay
- Track history with artwork and async re-fetch
- `spoton://` URI scheme for Spotty coexistence
- 11-language i18n, Setup Guide, Credits
- Production deployment with monitoring

## [1.0.0] - 2026-06-03
### Added
- Initial release: Browse, Search, Library via OPML menus
- Single-track streaming with 5 format modes (Auto/OGG/PCM/FLAC/MP3)
- Spotify Connect with bidirectional controls and sync groups
- ZeroConf + Dual-Token Auth (one-click setup via Spotify app)
- Per-player settings (bitrate, format, Connect toggle, Autoplay toggle)
- mDNS discovery for Spotify Connect visibility

[Unreleased]: https://github.com/stiefenm/spoton/compare/v2.0.1...HEAD
[2.0.1]: https://github.com/stiefenm/spoton/compare/v2.0.0...v2.0.1
[2.0.0]: https://github.com/stiefenm/spoton/compare/v1.9.1...v2.0.0
[1.9.1]: https://github.com/stiefenm/spoton/compare/v1.9.0...v1.9.1
[1.9.0]: https://github.com/stiefenm/spoton/compare/v1.7.8...v1.9.0
[1.6.3]: https://github.com/stiefenm/spoton/compare/v1.6.2...v1.6.3
[1.6.2]: https://github.com/stiefenm/spoton/compare/v1.6.1...v1.6.2
[1.6.1]: https://github.com/stiefenm/spoton/compare/v1.6.0...v1.6.1
[1.6.0]: https://github.com/stiefenm/spoton/compare/v1.5.1...v1.6.0
[1.5.1]: https://github.com/stiefenm/spoton/compare/v1.5.0...v1.5.1
[1.5.0]: https://github.com/stiefenm/spoton/compare/v1.4.3...v1.5.0
[1.4.3]: https://github.com/stiefenm/spoton/compare/v1.4.2...v1.4.3
[1.4.2]: https://github.com/stiefenm/spoton/compare/v1.4.1...v1.4.2
[1.4.1]: https://github.com/stiefenm/spoton/compare/v1.4.0...v1.4.1
[1.4.0]: https://github.com/stiefenm/spoton/compare/v1.3.4...v1.4.0
[1.3.0]: https://github.com/stiefenm/spoton/compare/v1.1...v1.3.0
[1.1.0]: https://github.com/stiefenm/spoton/compare/v1.0.0...v1.1
[1.0.0]: https://github.com/stiefenm/spoton/releases/tag/v1.0.0
