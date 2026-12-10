# Troubleshooting

Common issues and how to resolve them. Always update to the [latest release](https://github.com/stiefenm/spoton/releases/latest) before troubleshooting — many issues are fixed in newer versions.

## Soloist build expired or renewal failed

Soloist builds from Spotify's CDN expire 90 days after release, so SpotOn keeps track of the remaining lifetime and renews automatically. SpotOn Settings (backend = Soloist) always shows the current state:

- **Expiring soon (14 days or less):** an informational line names the version and days remaining; a renewal starts automatically and retries once a day until it succeeds. A build that exits with error code 10 (already expired) triggers an immediate renewal instead of waiting for the next daily check.
- **Renewing:** the settings page shows the in-progress phase (downloading, extracting, testing, switching in).
- **Renewal failed:** the reason is shown, and SpotOn retries the next day. The switch to a freshly renewed build only happens while the player is idle — never during playback — so it may take a little longer to reach a player that never stops.
- **Rolled back:** if a newly switched-in build fails to start, or crashes three times within 30 minutes of the switch, SpotOn automatically restores the previous (still valid) build and shows the versions and the reason. **Blind spot:** a build that runs but produces silent/broken audio is not detected by this check — always confirm playback after a renewal.
- **Placed binary active/ignored:** see below.

You can also click **Renew Soloist now** at any time to trigger the same pipeline manually (useful right after Spotify publishes a new build, or to verify the renewal path works at all).

### Placing your own Soloist build

If automatic renewal from Spotify's CDN fails, or you prefer to fetch the build yourself, download the archive from the link on the settings page and place either the `.tar.gz` archive or the extracted `soloist` binary into the folder named there: `<cachedir>/spoton/soloist/manual/`. SpotOn checks the folder about once a minute, runs the same version check and a short test start the automatic path uses, and switches to it (again only while the player is idle).

While a valid placed build is present, automatic renewal from the CDN pauses entirely — the settings page states this and shows the placed build's own version and remaining lifetime. Placing an invalid file (wrong version, fails its test start), or letting the placed build itself expire, makes SpotOn ignore it and resume the automatic CDN renewal on its own; the reason is always shown. To go back to automatic renewal at any time, simply empty the manual folder.

Soloist is Spotify's software: don't modify, decompile, or reverse engineer it, and don't redistribute the archive or binary (Spotify Developer Terms V.11) — the link on the settings page always points to Spotify's own download page.

## Soloist does not start: glibc too old

**Symptoms:** with the Soloist backend selected, Soloist does not start, and the SpotOn status page (and the diagnostic report) shows:

> Soloist cannot run on this system: glibc 2.36 found, Soloist needs glibc 2.38 or newer (Raspberry Pi OS Trixie / Debian 13 or newer). Update the system or select the librespot backend.

The version after "glibc" is the one found on your system. On such a system SpotOn Settings also shows no "Soloist is available on this system" hint.

**Fix:** update the operating system to a release with glibc 2.38 or newer (for example Debian 13 or Raspberry Pi OS Trixie), or select **librespot** in SpotOn Settings. librespot has no glibc floor of this kind. Docker images based on Debian 12 (bookworm, glibc 2.36) are too old for Soloist.

SpotOn supports Soloist on Linux only. Spotify also offers Soloist for Windows and macOS (Apple Silicon), but SpotOn captures Soloist's audio through a PulseAudio stand-in that exists for Linux only, so on Windows and macOS SpotOn always uses librespot, whatever is selected.

## Soloist does not start, the status says version_unparsable or a missing library

**Symptoms:** with the Soloist backend selected, Soloist does not start. The SpotOn status page (and the diagnostic report) shows:

> Soloist cannot start: the system library libatomic.so.1 is missing. Install the package that provides it (Debian: libatomic1), then restart LMS.

The diagnostic report has the line `Soloist start check: missing library libatomic.so.1 (install the package that provides it; Debian: libatomic1)`, and a renewal or a placed build on the settings page reads `missing_library:libatomic.so.1` as its reason. Older SpotOn versions showed only `version_unparsable` here, and server.log read `Soloist: unexpected --version output (0 bytes)`.

**Cause:** Soloist needs a few system libraries that minimal Debian, LXC and Docker images leave out. The two that are usually missing are `libatomic.so.1` and `libgcc_s.so.1`.

**Fix:** install the package named in the message, then restart LMS:

```
apt install libatomic1
apt install libgcc-s1
```

On other distributions, install the package that provides the library named in the message. If the status page also shows "glibc too old" (see above), installing the library is not enough: that system cannot run Soloist, use librespot.

`version_unparsable` on its own (without a library name) means the Soloist binary started but printed something SpotOn does not recognise as a version. Delete the Soloist folder in the LMS cache (`<cachedir>/spoton/soloist/`) and restart LMS so SpotOn downloads it again.

## Key refused: Spotify Soloist API key not saved, or Spotify refuses audio keys

**The Spotify Soloist API key was not saved.** SpotOn checks the key before it stores it. If it contains characters such a key cannot have, or is too short, the settings page says:

> The Spotify Soloist API key contains invalid characters or is too short - it was not saved.

Copy the key again from Spotify (without spaces or line breaks) and save once more. As long as no key is stored, the Soloist fields say "No Spotify Soloist API key configured - Soloist cannot start without one.". Get the key with your Spotify Premium account as described in [Spotify's Soloist documentation](https://developer.spotify.com/documentation/soloist/concepts/authentication).

**Spotify refuses audio keys (librespot).** Every track Spotify delivers is encrypted, and a player needs the matching key to play it. librespot, the library behind the default backend, asks Spotify for that key with an older kind of request. Spotify has replaced that with a newer copy-protection scheme (DRM) and moves accounts over in groups. Once an account is on the new scheme, Spotify no longer answers the old request for it: the key is refused from the first track on, for every track, whatever the login method, the player or the librespot version. The account itself is fine: Spotify's own apps and certified devices use the new scheme and play.

Spotify decides per account which ones are moved. Accounts created recently are on the new scheme from the start, which is why it is typically newer accounts that fail. Older accounts are moved group by group, so an old account can be hit as well, and accounts that play today may follow; the switch goes one way only. It is per account, not per plan: in one family plan single members can be refused while the others, including the plan owner, keep playing, and adding or removing a member changes nothing for the rest. How the player was paired does not matter either. SpotOn cannot change this for the librespot backend: the new scheme is not documented, and librespot cannot use it without reverse engineering and shipping secrets taken from Spotify's apps.

What SpotOn does: after 5 titles in a row that Spotify refused, it stops (Browse) or pauses (Spotify Connect, queue and session are kept) instead of skipping through the whole queue. The message reads `Spotify: this account cannot play here` and `See SpotOn settings`. Where you see it depends on how you control the player:

- Material Skin: a notification at the top of the window for about 15 seconds, only in a browser where this player is the selected player.
- A Squeezebox with a screen: on its screen.
- Default skin with a player without a screen, for example squeezelite: no message anywhere. Check the SpotOn status page, which lists the refusal (see below).

Pressing play tries once more; if that title is refused again, SpotOn stops again at once. On a Spotify Connect player, resume playback from the Spotify app: Play on the LMS side does nothing there. The SpotOn status page shows:

> Account abcd**** cannot play with librespot: Spotify refuses its audio keys. Select the Soloist backend in the SpotOn settings. (AesKeyError 0x0001)

If someone else's Spotify app took over the player (for example a family member), the status page names that account masked and the player, shows the same advice and link as its own row, and does not mark the account that set up SpotOn. That entry and its advice row leave the status page one hour after the last refused title on that player (each refusal starts the hour again).

What to do: on Linux with glibc 2.38 or newer and your own Spotify Soloist API key, select the Soloist backend in the SpotOn settings. On macOS or Windows the status page says: There is no way out on this system (macOS or Windows). On a Linux server this account plays with the Soloist backend, for example LMS in Docker, in a VM or on a small Linux machine. On a Linux system where Soloist cannot run, the status page says that this account cannot play with librespot and that Soloist is not available on this system.

Rapid skipping can also cause a short throttling warning ("Spotify is throttling audio keys ..."); that one is a different thing and recovers within a few minutes by itself.

## Soloist: pairing a player (tap in the Spotify app)

With the Soloist backend, each player is paired once, in addition to the account pairing (step 1). SpotOn Settings says:

> Enable the Soloist backend and wait for the daemon to start, then select this player once in your Spotify app's device picker. Pairing is per player and fully automatic - no command line needed; credentials are stored locally.

1. Switch the backend to **Soloist** and save. SpotOn downloads Soloist from Spotify and starts one daemon per player.
2. In the Spotify app on a phone or computer **in the same network**, open the devices menu and tap the player once.
3. The player's line in SpotOn Settings then reads "Paired with Spotify".

In a sync group only the group's master runs a Soloist daemon; pair and select the master. If the player is not listed in the Spotify app, see [mDNS / ZeroConf and Pairing](#mdns--zeroconf-and-pairing).

## Using a proxy

**When to use it:** your network cannot reach Spotify directly (restricted region, corporate or ISP filtering) but you have an HTTP proxy that can. Any HTTP proxy that supports `CONNECT` works, for example Squid, tinyproxy, or the HTTP port of an xray/sing-box/Clash client.

**Setup:** in SpotOn Settings, open **Network proxy**, keep **Type** at *HTTP (CONNECT)*, enter the **Host** (a name, an IPv4 address or an IPv6 address) and the **Port** (for example `3128`), and press **Test**. Leave the host empty for a direct connection. When you save a changed proxy (set, changed, or cleared), the running SpotOn daemons restart within a few seconds to pick it up, even during playback; saving without changing it does not restart them. Invalid values are reported next to the field and nothing is saved.

**What goes through the proxy:** all SpotOn traffic to Spotify: the librespot helper, Soloist (SpotOn hands it the proxy when it starts it, and ignores any `HTTPS_PROXY` in the LMS environment when the field is empty), the plugin's own requests, and account pairing. The **Network** line on the status page and the `Network proxy:` line of the diagnostic report show `direct` or the proxy in use.

**Limitations:**
- Port 80 is not supported (the playback binary cannot use a port-80 proxy); use another port.
- SOCKS (`socks5://`) is not supported. SOCKS clients such as xray, sing-box, or Clash can usually expose an additional HTTP proxy port; use that one.
- Proxy authentication (`user:pass@`) is not supported yet.
- There is no automatic fallback: if the proxy fails, SpotOn does not connect directly.
- An account pairing that is already running keeps the route it started with; start it again after changing the proxy.
- Cover images (`i.scdn.co`) are fetched by your browser, players, or the LMS image proxy and load directly, not through this proxy.
- LMS's own **Web proxy** setting is unrelated; LMS ignores it for HTTPS anyway. Use the SpotOn fields.
- The network proxy is tested with LMS 9.x.

**Log messages** (all transport errors start with `proxy: `):
- `proxy: CONNECT rejected: 403 Forbidden` - the proxy refused the tunnel; check its `Allow` / ACL rules and that the port to Spotify (443) is permitted
- `proxy: timeout` - no answer within 5 seconds; wrong host/port, firewall, or the proxy is down. Also when the proxy accepts the tunnel but nothing comes through it (for example an xray/sing-box/Clash HTTP port whose upstream is down)
- `proxy: cannot connect to <host>:<port>: ...` - the TCP connection to the proxy failed (for example `Connection refused`: nothing listens on that port; or a timeout: the host is unreachable)
- `proxy: unreachable (recent failure, retry in Ns)` - the proxy timed out or refused the connection less than 30 seconds ago, so SpotOn does not wait for it again until then (this keeps LMS responsive); the **Test** button always tries for real
- `proxy: connection closed` - the proxy closed the connection before replying
- `proxy: malformed response` - the address is not an HTTP proxy (for example a SOCKS port)
- `proxy: TLS setup failed: ...` - the encrypted connection could not be prepared (local TLS/OpenSSL problem in LMS's Perl, before anything is sent)
- `proxy: TLS handshake failed: ...` - the tunnel was established but the connection to Spotify failed inside it

**Log error "proxy is configured but SpotOn binary lacks proxy support":** a proxy is configured, but the chosen librespot helper was built without proxy support. SpotOn refuses to start the librespot daemon rather than connect directly, and the **Network** row on the status page shows `(librespot blocked: ...)`. Select the bundled helper in Settings, or clear the proxy. Account pairing needs the same support: with a helper that lacks it, pairing stops at once with "Account pairing needs proxy support in the librespot helper - select the bundled helper or clear the proxy." instead of waiting until it times out. (The same log text appears as "-- not starting pairing".)

## Collecting Diagnostic Data

SpotOn can write a single text file with everything support needs: system and player information, the status of the Spotify sign-in and the daemons, the transcoding rules, the recent errors, the daemon logs and the matching lines of the LMS server log. It works without enabling anything.

1. Go to **SpotOn Settings** (Server Settings > SpotOn)
2. Scroll to **Diagnostics** and click **Download Diagnostic Report**. If you prefer the address bar, open `/plugins/SpotOn/settings/diagnosticBundle` on your LMS address, for example `http://<lms>:9000/plugins/SpotOn/settings/diagnosticBundle`.
3. Open the `.txt` file and read through it before you share it
4. Attach it to your GitHub issue or forum post

The report has eight sections, each between a `=== BEGIN <name> ===` and an `=== END <name> ===` line: system, backend, players, environment, transcoding, status, daemon logs and server log. The Diagnostics area of the settings page lists them next to the download button.

Personal data is replaced by placeholders before the file is written, the same value always by the same placeholder: player MAC addresses keep their vendor part and become `Player-1`, `Player-2` (also in file names), addresses in your local network become `LAN-1` (IPv6: `LAN6-1`), public IPv6 addresses, such as that of your internet connection, become `IP6-1`, Spotify device IDs become `DEVICE-1`, the Spotify display name, user IDs, tokens, keys, passwords and e-mail addresses become `[REDACTED]`, and your home folder name is cut from file paths. Not replaced are player names and models, Spotify item IDs and titles, version numbers, error texts and public IPv4 addresses. Nothing leaves your machine unless you attach the file yourself.

The **Diagnostic Mode** checkbox is not needed for the download. It only turns on detailed logging and restarts the SpotOn daemons: enable it, reproduce the issue, then download the report so the logs in it contain the failing moment.

### If the SpotOn settings page does not open

Then the report cannot be downloaded from the page. Use the LMS server log instead: **LMS Settings > Advanced > Logging**, open **server.log**, or call `http://<lms>:9000/server.log?lines=1000` (or `?zip=1` for a compressed copy). Paste the lines around the failure into the issue, including the lines that do not mention SpotOn.

## FAQ: very large playlists

**Only the first part of a very large playlist plays. Where is the rest?**

LMS only queues as many titles as its setting **Maximum Playlist Length** allows (LMS Settings > Advanced > Performance) and drops the rest, with a brief message.

**How do I play more titles?**

On the same page, raise **Maximum Playlist Length** and set **Database Memory Config** to High or Maximum (the LMS high-memory option, `dbhighmem`; it needs an LMS restart). Without it LMS keeps details of at most 500 streamed titles in memory, whatever the limit says.

**Why does such a playlist take longer to start?**

LMS adds the titles one by one, which takes a few seconds longer per 1000 titles (about 3 to 4 seconds per 1000 titles on a Raspberry Pi 3B+).

## Known Issues

### Plugin update fails: "digest does not match" right after a release

**Symptoms:** Shortly after a new SpotOn release, the plugin page reports `digest does not match ... SpotOn will not be installed`, with an "expected" sha that is the new release and a "got" sha that is something else.

**Cause:** LMS keeps the downloaded plugin archive as `DownloadedPlugins/SpotOn.zip`. A partial or stale download cached from an earlier attempt, or a brief CDN hiccup just after the release, leaves a file whose checksum no longer matches the one in the repository. The repository itself uses a version-pinned download URL, so the fixed file always matches its sha once it is fetched cleanly.

**Solution:** Clear the cached download and let LMS fetch it fresh:
1. Stop LMS
2. Remove `cache/DownloadedPlugins/SpotOn.zip` (Docker: `/config/cache/DownloadedPlugins/SpotOn.zip`)
3. Start LMS and update SpotOn again

The official 3rd-party repository can also take a short while to publish a new version; waiting a few minutes and retrying resolves a transient mismatch.

### Daemon doesn't start (Docker)

**Symptoms:** Log shows `SpotOn daemon did not announce HTTP stream port (timeout) - aborting` repeatedly, followed by `crashed 3 times within less than 5 minutes - disabling discovery for 30 min`.

**Cause:** Docker networking can prevent the daemon from reaching LMS or announcing itself via mDNS.

**Solutions:**
- Make sure you are running the latest SpotOn version
- Use `--network host` in your Docker run command, or ensure the container can reach the LMS host IP
- Verify the SpotOn binary runs: exec into the container and run `/path/to/spoton --check` — you should see `ok spoton vX.Y.Z`

If the issue persists, collect a diagnostic bundle and include your Docker setup (docker-compose.yml or run command) in the issue.

### OGG playback issues on some players

**Symptoms:** Tracks skip early, stutter, or fail to play when streaming format is set to "OGG" or "Auto".

**Cause:** Spotify's OGG Vorbis stream contains non-standard metadata headers that some players handle poorly. Hardware players (Squeezebox Radio, Touch) cannot decode OGG natively — LMS must transcode on the fly, which can add latency and cause buffer issues.

**Solutions:**
- Go to **SpotOn Player Settings** and change **Streaming Format** to **"PCM"** or **"FLAC"** — these are universally compatible
- If you experience slow track changes on hardware players (10-20s delay), this is typically caused by the player's audio buffer draining. PCM/FLAC reduces this significantly
- Collect a diagnostic bundle during the issue and open a ticket

### Sync groups: one short stutter at the start, or constant stutter on a desktop squeezelite

**Symptoms:** In a sync group, one very brief stutter within the first second after the group starts.

**Cause (known limitation):** LMS re-aligns the group members shortly after a start; with the Soloist backend this can cause a single short hiccup on one member. In our last measurement, skips and title changes inside the group were clean.

**If a squeezelite on PulseAudio/PipeWire stutters in groups:** such a player gets PipeWire's 2 s default buffer, which makes LMS skip it by about 2 s after each start. Use the ALSA build of squeezelite (for example on HiFiBerry hardware), or set `PULSE_LATENCY_MSEC=100` in the player's service environment.

### Soloist: gap or cut-off at a title change

**Symptoms:** With the Soloist backend, a short silence at a title change, or the last seconds of a quietly ending title are cut off.

**Cause:** Since 4.1.0, SpotOn hands the next title over without a gap: when Soloist moves on to the next title by itself, SpotOn lets LMS start the next title's stream after a small buffer instead of waiting for a full one. Two cases are known limitations:
- A seek into the last seconds of a title (roughly the last 15 seconds) keeps the old behaviour. The next title change can still have a short silence, and in a sync group LMS may skip the first seconds of the next title.
- In Spotify Connect mode (the Spotify app started the playback), the gap at the first title change after a seek is unchanged.

**Solution:** To compare with the old behaviour, or to switch the new handover off, enter `pref plugin.spoton:soloistEarlyEnd 0` on the LMS command line interface (CLI, port 9090 by default). `pref plugin.spoton:soloistEarlyEnd 1` switches it on again. No restart is needed. If you hear a gap outside the two cases above, collect a diagnostic bundle right after it happens and open an issue.

### Soloist: titles end about 10 seconds early (Crossfade)

**Symptoms:** With the Soloist backend, a title fades out about 10 seconds before its end when the next title in the LMS queue is from another album. An album played in its own order stays gapless.

**Cause:** The Crossfade setting of your Spotify account. Soloist applies it to the titles SpotOn queues from LMS (Browse playback). See [#245](https://github.com/stiefenm/spoton/issues/245).

**Solution:** Switch Crossfade off in the Spotify app (Settings - Playback). While it is on, SpotOn shows an orange notice on its settings page and the line `Spotify crossfade (account): on` in the diagnostic report, and writes a warning starting `Spotify account crossfade: on` to the LMS log. The state is read again every few minutes, so the notice disappears after you switch Crossfade off. SpotOn does not change the setting itself: it belongs to your Spotify account and would change it on your phone and every other Spotify app as well. In Spotify Connect mode (the Spotify app started the playback) the setting of the app applies as you chose it.

### Soloist: end of a title cut off with the DisableShuffle plugin

**Symptoms:** With the Soloist backend and a playlist or album started from the Spotify app, the last seconds of each title are cut off (up to about 10 seconds). Before 4.1.0, the first title repeated instead and playback stopped after it.

**Cause:** The **DisableShuffle** plugin has an option **Disable Add to Playlist**. When it is set to Yes, the plugin jumps to every entry that is added to the LMS queue. SpotOn adds the next title to the queue shortly before the current one ends, so the plugin starts it right away.

**Solution:** In the DisableShuffle settings, set **Disable Add to Playlist** to No (its default), or disable the plugin. Since 4.1.0 the playlist plays through either way; the option only costs the end of each title. See [#234](https://github.com/stiefenm/spoton/issues/234).

### Several Spotify accounts on Soloist players

**What the Account row means:** since 4.1.0 the SpotOn status page shows an **Account** row for each Soloist player. `paired` means Soloist on that player is signed in to the Spotify account you set up in SpotOn. `guest ...abcd` (the last 4 characters of the account id) means someone else connected to that player from their own Spotify app, for example a family member, and Soloist stayed signed in to their account. Several accounts can play on different Soloist players of one LMS at the same time.

**While a player shows `guest`:**
- A title you start from LMS (Browse) on that player also plays on the guest's Spotify account, not on yours.
- To get your own account back, connect to that player once from your own Spotify app. SpotOn does not switch it back by itself, also not after an LMS restart.
- A player that you paired with another Spotify account than the one set up in SpotOn also shows `guest`. That is expected and changes nothing for playback.

**Don't Stop the Music during a Spotify Connect session:** while the Spotify app controls a Soloist player, Don't Stop the Music adds no songs, and songs it added before stay in the LMS queue and are not played. LMS writes one warning per title change to its server log, `Found Plugins::SpotOn::Plugin active - I'm not going to interfere with it.`; this is expected. If the app takes the player over while Don't Stop the Music is still collecting SpotOn's suggestions, LMS can add a single Random Mix entry to the queue (only when LMS's Random Mix plugin is enabled, which is its default).

**Known limitation:** starting in the Spotify app the title that LMS is already playing on that player restarts the title in LMS instead of handing the player to the app, and the app's album is then not followed. This is planned for a later release.

### Spotify-Konto koppeln (pair a Spotify account)

**Symptoms:** SpotOn Settings shows no account, an account is marked "Bitte Konto einmal koppeln" / "Please pair this account once", or the Spotify app never lists the pairing device.

**How pairing works:** open **SpotOn Settings**, step **1. Spotify-Konto koppeln (einmal pro Konto)**, and press **Konto koppeln** (*Pair account*). SpotOn announces a device named `SpotOn Authorization (<your library name>)` on your network for about **5 minutes**; the button shows a countdown and a waiting text. In the Spotify app on a phone or computer **in the same network**:

1. **Play any track first** — the Spotify app only lists devices while something is playing.
2. Open the devices menu and pick `SpotOn Authorization (...)`.
3. Keep the settings page open. When SpotOn has received the login, the page reloads itself and step 1 shows a check mark.

One pairing creates the account **and** its playback credentials; there is no separate browser login and no Developer App. The account is whichever Spotify account the app is logged in with: a different user adds a second account, the same user refreshes the existing one. With the **Soloist** backend, step **2. Player koppeln (nur Soloist, einmal pro Player)** additionally pairs each player once, because Soloist exports no credentials — the page shows one line why there are two steps.

**Common causes and fixes:**
- **The device is not listed** — the phone is not in the same network or VLAN as the LMS host, the router/firewall blocks mDNS (UDP port 5353), or LMS runs in a Docker bridge network. Use `--network host`, or skip mDNS entirely with the `__DISCOVER__` folder (next section).
- **"Pairing failed" or the window ran out** — nobody picked the device within 5 minutes. Press **Konto koppeln** again. A second press right after a successful pairing is answered with "the account was just paired"; reload the page.
- **The wrong account appeared** — pairing takes the account the Spotify app is currently logged in with. Remove it with **Remove** in the account list and pair again after switching accounts in the app.

**LAN guests:** while the pairing window is open, anybody on your network can choose the device in their own Spotify app and add *their* account to your SpotOn. Press **Cancel** as soon as you are done, and remove accounts you do not recognise in the account list.

**Accounts from an older SpotOn:** SpotOn migrates existing accounts once when LMS starts. An account whose stored login is unusable is kept and marked "Bitte Konto einmal koppeln"; one pairing with the same Spotify account fixes it and keeps the account's settings.

**If an account still fails after pairing again**, clear its cache and start fresh:

```bash
# 1. Stop LMS

# 2. Remove the account's cache directory (find the account ID hash in
#    SpotOn Settings, or remove all account directories to reset everything):
#    Linux (typical path — adjust for your setup):
rm -rf /var/lib/squeezeboxserver/cache/spoton/<accountId>/

#    Docker (typical path):
rm -rf /config/cache/spoton/<accountId>/

# 3. Start LMS, then pair the account again in SpotOn Settings
```

If the issue persists, collect a diagnostic bundle and open an issue.

### After the update from 3.5.x: pair an account again

SpotOn 4.0 no longer uses the Spotify Web API, its browser login or a Developer App. When LMS starts after the update, SpotOn migrates each account once:

- **An account that already had playback credentials** (paired in the Spotify app, or authorized in 3.5.x) is taken over silently with all its settings. Nothing to do.
- **An account that only had the browser login** cannot be used any more. It stays in the list and is marked "Please pair this account once" (German: "Bitte Konto einmal koppeln"); the SpotOn menu shows the same item.
- **A custom client ID** entered in 3.5.x is removed without a notice, because nothing uses it any more. Its old login tokens are deleted as well.

To fix a marked account: open **SpotOn Settings**, step **1**, press **Konto koppeln** (*Pair account*) and pick `SpotOn Authorization (...)` in the Spotify app while a track is playing, with the **same** Spotify account. The account keeps its settings, and the mark disappears after the page reloads. If the Spotify app cannot see the device, use the `__DISCOVER__` folder (next section).

The backend stays librespot after the update. On a Linux system that can run Soloist, SpotOn Settings additionally shows the "Soloist is available on this system" hint; you can ignore it.

### Konto ohne mDNS koppeln (Docker/VLAN): der __DISCOVER__-Ordner

Use this when the Spotify app cannot see the pairing device (Docker bridge network, separate VLANs, firewalled mDNS, pCP). You produce the login file on **any machine in the phone's network** and hand it to LMS.

**Step 1:** Download the SpotOn binary for that machine's platform from the [latest release](https://github.com/stiefenm/spoton/releases/latest).

**Step 2:** Run the pairing helper there:

```bash
spoton -n "SpotOn Setup" --cache /tmp/spoton-auth --discover-once
```

On Windows (Command Prompt or PowerShell, in the folder that holds `spoton.exe`):

```bat
spoton.exe -n "SpotOn Setup" --cache %TEMP%\spoton-auth --discover-once
```

The file then lies in `%TEMP%\spoton-auth\credentials.json`.

**Step 3:** In the Spotify app (same network as that machine), **play a track**, open the devices menu and pick **SpotOn Setup**. The helper writes `/tmp/spoton-auth/credentials.json` and exits.

**Step 4:** Copy that file to `<cachedir>/spoton/__DISCOVER__/credentials.json` on the LMS host **while LMS runs**:

```bash
# Linux (typical path — adjust if your cache directory differs)
sudo -u squeezeboxserver mkdir -p /var/lib/squeezeboxserver/cache/spoton/__DISCOVER__
sudo cp /tmp/spoton-auth/credentials.json /var/lib/squeezeboxserver/cache/spoton/__DISCOVER__/
sudo chown -R squeezeboxserver:nogroup /var/lib/squeezeboxserver/cache/spoton/__DISCOVER__/
```

On Windows the cache directory is typically `C:\ProgramData\Lyrion\Cache\spoton\`.

**Step 5:** Open **SpotOn Settings**. The page load takes the file: SpotOn checks it, creates the account, installs its credentials and removes the file and the folder. The account appears in the list and a line "Konto aus dem Ordner __DISCOVER__ übernommen" confirms it. A file that is dropped while LMS is stopped is imported at the next LMS start.

A file SpotOn cannot use (not valid JSON, not a SpotOn `credentials.json`, larger than 64 KB, or a symbolic link) is **left in place** and the settings page says so; the LMS log carries a `Credentials:` warning with the reason. Fix or replace the file and reload the page.

**Docker / Kubernetes notes:**
- The cache directory (and with it `__DISCOVER__`) must be a **writable volume** — never a ConfigMap, a secret mount or any other read-only mount. SpotOn moves the file out of the folder during the import.
- Do not place `credentials.json` directly in a hash-named account directory (e.g. `e20xxxxx/`). SpotOn only learns about accounts through the import or a pairing; a file placed by hand is not registered.
- If you created hash directories by hand earlier, or deleted an account in the list, remove the **stale 8-hex account directories** under `<cachedir>/spoton/` before importing.
- Pairing started from inside a container may announce an address the phone cannot reach (the helper then runs without knowing the LMS address). That is exactly the case this folder is for.

### SpotOn no longer uses the Web API

Older SpotOn versions needed a Spotify Developer App and a browser login, and showed symptoms such as "Browse/Search return HTTP 400 or empty results" or frequent rate limiting (HTTP 429) tied to that app's quota. SpotOn no longer does: browse and search run over Spotify's own client endpoints (spclient and Pathfinder) with the **account's own login** from the pairing above, rate limits (429) are absorbed by SpotOn's own request limits and retries, and **no Developer App is needed or used**. There is nothing to configure for it. If Browse or Search return errors, check that the account in SpotOn Settings shows a check mark at step 1 (pair it again if not), then collect a diagnostic bundle.

### "Made For You" playlists missing or empty

**Symptoms:** The "Made For You" section under SpotOn > Home is empty, shows only a single line of text, or shows fewer mixes than the Spotify app. Daily Mixes, Discover Weekly, and other algorithmic playlists are not all shown.

**Context:** Made for You needs **no setup**: there is nothing to copy from your browser and nothing to enter in SpotOn Settings. SpotOn reads the list from Spotify's own home page with the account's pairing login (step 1 in SpotOn Settings). It is best-effort — Spotify can change that page without notice, and SpotOn then says so in the menu instead of showing an empty list silently.

**What the visible lines mean:**

- **"Spotify home is unreachable right now: showing your saved mixes only. Details on the SpotOn status page."** (`MFY_FALLBACK`) — a degraded state. Spotify's home page did not answer as expected, so SpotOn lists only the mixes it finds in your own library (the saved `Daily Mix`, `Discover Weekly`, ... playlists). Nothing is broken on your side; the full list returns by itself once the home page answers again.
- **"Made for You is unreachable right now. Details on the SpotOn status page."** (`MFY_HASH_BROKEN`) — neither the home page nor your library yielded a mix. Check that the account shows a check mark at step 1 in SpotOn Settings (pair it again if not), then open the SpotOn status page: its Made for You card shows whether the home page answered, which operation is missing, and whether the saved-mixes list is active.

**If it stays that way:** wait a few minutes and open the section again; if it persists for a day, collect a diagnostic bundle and report it. A mix you never saved or followed cannot appear in the degraded list, so follow it once in the Spotify app.

### Tracks skip or fail with "404" in logs (CDN errors)

**Symptoms:** Tracks skip to the next song after a few seconds, or playback fails entirely. The LMS log shows `Browse daemon 404` or `attempts exhausted, skipping to next track`.

**Cause:** Spotify occasionally returns bad CDN endpoints that respond with HTTP 404. This is a server-side issue on Spotify's end.

**Solutions:**
- **Update to v2.1.6 or later** — includes an upgraded librespot with CDN fallback (automatically tries the next CDN URL on 404) plus SpotOn's own 404 retry layer (3 attempts with 2s delay)
- If errors persist after updating, you can block specific bad CDN hosts via `/etc/hosts` — see the [forum thread](https://forums.lyrion.org/forum/user-forums/3rd-party-software/1826188-announce-spoton) for known problematic hosts

## mDNS / ZeroConf and Pairing

SpotOn uses mDNS (ZeroConf) for two purposes:

1. **Pairing an account (setup step 1)** — you press **Konto koppeln** in SpotOn Settings and pick SpotOn's pairing device in the Spotify app. This uses mDNS so the Spotify app can discover the pairing device on your local network. It is a one-time step per account; see "Spotify-Konto koppeln" above.

2. **Guest Spotify Connect discovery** — lets someone else on your LAN see your LMS player in their Spotify app's device list and hand off playback to it, without needing a SpotOn account of their own.

### If the Spotify app can't find the pairing device

This happens when mDNS doesn't work between your phone/computer and the LMS host:
- **Docker** — use `--network host`, or use the `__DISCOVER__` folder (see above)
- **Different VLANs/subnets** — use the `__DISCOVER__` folder
- **Firewall** blocks mDNS (UDP port 5353) — open it, or use the `__DISCOVER__` folder

The `__DISCOVER__` folder adds an account without mDNS on the LMS host: you create the login file on any machine in the phone's network and copy it over. It works in any network topology.

### Windows Server checklist

The Spotify app does not list the SpotOn device on a Windows Server host, although the same binary is found on a Windows 11 machine in the same network? That points at the host, not at the account. Work through these points:

- **Network profile and firewall scope.** Check the profile of the active network adapter (Domain, Private or Public) and whether an inbound firewall rule for exactly that profile allows **UDP 5353** and the daemon program. The daemon's TCP port is chosen by Windows on every start, so allow the program `spoton.exe` (Windows Defender Firewall, Allow an app, or `New-NetFirewallRule -DisplayName "SpotOn daemon" -Program <path>\spoton.exe -Profile <Domain|Private> -Direction Inbound -Action Allow`, with the profile that the adapter reports) rather than a port number. Scope the rule to the profile of your LAN; do not open it for all profiles and do not switch the firewall off.
- **Several adapters.** Hyper-V virtual switch, NIC teaming or a VPN adapter: find out which adapter holds the LAN the phone is on.
- **VM on a NAT network.** A phone cannot see a VM behind NAT. Use a bridged adapter.
- **Another mDNS responder.** Bonjour or iTunes, or another Connect service, may already answer on UDP 5353 on the same host.
- **Same subnet and VLAN.** The phone and the server must be in the same subnet and VLAN.
- **What SpotOn does.** SpotOn passes no bind address and no interface option to the daemon, so there is no SpotOn setting to try. How the daemon binds for discovery on Windows was not verified and is not claimed here. The upstream librespot change PR 1724 (IPv4 fallback when IPv6 is disabled at kernel level) is closed, unmerged and Linux-only, so it is not the cause.
- **Fallback.** Pair the account through the `__DISCOVER__` route from any Windows 11 machine in the phone's network (see "Konto ohne mDNS koppeln" above, with the Windows command).

## Windows: Daemon Timeout or "Binary not found"

Make sure you are running the latest SpotOn version. Earlier versions had Windows-specific issues with daemon startup.

Update via: LMS Settings → Plugins → Check for Updates → Restart LMS.

### Windows Defender Firewall

You may need to add the SpotOn binary to the Windows Defender Firewall allowed apps list. The binary is located at:

```
C:\ProgramData\Lyrion\Cache\InstalledPlugins\Plugins\SpotOn\Bin\x86_64-win64\spoton.exe
```

Go to: Windows Security → Firewall & network protection → Allow an app through firewall → Add the path above.

If the issue persists after updating, collect a diagnostic bundle and open a [GitHub issue](https://github.com/stiefenm/spoton/issues).
