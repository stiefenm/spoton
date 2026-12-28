# libraryV3 health check (dev tooling)

A daily check from the dev environment that the Pathfinder `libraryV3` operation still answers the way
SpotOn reads it (MEAS-05, phase 97.2). Only `libraryV3` is checked (D-11). It is dev tooling: `tools/`
never enters the plugin zip (the build zips `Plugins/SpotOn/` only).

`check.pl` is a headless plugin host. It stubs the few Slim modules, loads the real
`Plugins/SpotOn/API/Login5.pm`, `Pathfinder.pm` and `SpClient.pm` of this tree and lets them send their
own request: `Pathfinder->libraryPlaylists($acct, { offset => 0, limit => 50 })` and
`SpClient->_rootlistPlaylists` for the rootlist count. A half-edited plugin tree is `setup probe_die`
(or `setup no_request` when the plugin swallows its own die), never "libraryV3 broken". Perl core and the
plugin tree only, no LWP or HTTP::Response.

## Run forms

| Command | Effect |
|---------|--------|
| `perl tools/libv3-check/check.pl` | timer mode: log line, state, notification on a change, exit 0 |
| `perl tools/libv3-check/check.pl --verdict-exit` | same, exit code follows the verdict |
| `perl tools/libv3-check/check.pl --known-bad[=VALUE]` | pushes VALUE (default `PRODUCER`) onto `variables.features` of the one libraryV3 request; implies `--verdict-exit`, writes no state, no log line, no notification |
| `--op <name>` | the op table row (default `libraryV3`); an unknown op is `setup unknown_op` |

`SPOTON_LIBV3_CHECK_DEADLINE` sets the run deadline in seconds (default 120).

## Files

| Path | Mode | Content |
|------|------|---------|
| `~/.config/spoton-libv3-check/credentials.json` | 0600 in a 0700 dir | librespot form `{"username", "auth_type": 1, "auth_data"}`; refused when group or other can read it |
| `~/.local/state/spoton-libv3-check/` | 0700 | created by the check |
| `.../check.log` | append | one line per normal run |
| `.../state.json` | rewritten via `state.json.tmp` | `health`, `since`, `notified`, `last_verdict`, `last_run`; one that exists but does not parse makes every run `setup state_invalid` (no request) until it is fixed or removed |
| `.../check.lock` | flock | held by the running check in every mode; a second run meanwhile is `setup locked`, sends nothing and writes nothing |

The run's curl config, body and header files live in a 0700 temp dir `spoton-libv3-check-*` under
`$TMPDIR`; it is removed on every exit path. The URL and headers go into a 0600 `-K` file, the body on
stdin, so no token, username or account id reaches a process argv.

Log line (counts only, also on stdout for the journal):

```
<ISO 8601 local> status=<ok|broken|ratelimited|unreachable|setup> reason=<token> http=<code|none> playlists=<n> pseudo=<0|1> total=<n|none> rootlist=<n|none> missing_name=<n> missing_cover=<n> libv3_requests=<n> requests=<n> refused=<n> warnings=<n> mode=<normal|known-bad>
```

`warnings` counts the Perl warnings of the run (their text can carry ids, so it is never printed). When the
state cannot be written the run adds the stdout line `<ISO 8601 local> state_write_failed` and sends no
notification (one it could not record would repeat every day).

## Verdicts (first match wins)

| Status | When | Changes health |
|--------|------|----------------|
| `setup` | the check itself: `locked`, `state_dir`, `state_invalid`, `no_credentials`, `creds_mode`, `creds_invalid`, `curl_missing`, `unknown_op` (all before any request), `guard_host`, `probe_die` | no |
| `ratelimited` | a 429 from any host (`rate_limited`), never broken | no |
| `unreachable` | `deadline`: the run deadline passed first | no |
| POST sent | its answer decides: curl failure or 000 `unreachable transport`, 5xx `unreachable http_5xx`, 3xx `unreachable http_3xx` (a POST redirect is never followed), other 4xx `broken http_<code>`; 200: `broken graphql_error`, `parse_error`, `unknown_shape`, `no_playlists`, `no_pseudo`, `missing_name` (above 5), `missing_cover` (above 5), else `ok` | ok, broken |
| no POST | login5, page or bundle failed or 5xx: `unreachable login5_unreachable`, `page_unreachable`, `bundle_unreachable`; a redirect not followed: `unreachable login5_redirect`, `page_redirect`, `bundle_redirect`; login5 4xx or invalid credentials: `setup login_failed`; page or bundle 4xx: `broken page_http_<code>`, `bundle_http_<code>`; `setup internal_error`, `setup mint_failed`; `broken op_missing`, `broken hash_broken` only after a 2xx page answer; else `setup no_request` | broken only |

A supporting request the plugin tolerated (a failed second bundle, a non-2xx rootlist) never changes the
verdict of an answered POST. Four earlier rules still win after an answered POST, because they are
decided first: a 429 from any host (also apresolve or rootlist) is `ratelimited`, the deadline passing
during the rootlist is `unreachable deadline`, a refused host, redirect target or URL (an apresolve host or
rootlist redirect outside the allow-list, a control character) is `setup guard_host`, a die of the plugin code
is `setup probe_die`. A broken POST in such a run is reported on the next run. `total` and
`rootlist` are logged, never compared.

## Exit codes

| Mode | Codes |
|------|-------|
| timer mode | 0 for every handled status |
| `--verdict-exit`, `--known-bad` | 0 ok, 1 broken, 2 ratelimited or unreachable, 3 setup |
| usage error | 3 |

## Request budget (D-12, D-14)

One run sends login5 once, the web player page and its bundles once each, exactly one libraryV3 POST
(`https://api-partner.spotify.com/pathfinder/v2/query`), apresolve once and one rootlist GET. The
transport refuses any repeat of a method and URL (the plugin's own 401 re-mint and 412 re-scrape are
capped this way), every request after a 429, and every POST other than login5 and Pathfinder or GET
outside https `*.spotify.com` / `*.spotifycdn.com`, and every URL or header with a control character
(`setup guard_host`). A GET redirect (301/302/303/307) is followed like LMS does, at most 3 hops, each hop
through the same guard; unlike LMS only an absolute, scheme-relative (`//host/...`) or absolute-path (`/...`)
Location is followed, a relative one without a leading slash is not (`unreachable <kind>_redirect`, never
broken). A hop the guard refuses, such as a redirect back to a URL of this run, is a redirect not followed. curl runs with `-q` (no `~/.curlrc`), `--globoff`, `--proto =https` and
`--max-redirs 0`, so one curl call is one request. Nothing is written to Spotify,
no playback starts, no device is taken over.

## Notification (D-10, D-15)

`notify-send` runs only when the health differs from the notified health (first run: only when
broken). `notified` is set only when notify-send returned 0, so a failed desktop notification is
retried on the next ok or broken run. No repeat reminder, no failure hook, no GitHub or forum step.

## Install

```
systemctl --user link ~/SynologyDrive/dev/spoton/tools/libv3-check/spoton-libv3-check.service
systemctl --user link ~/SynologyDrive/dev/spoton/tools/libv3-check/spoton-libv3-check.timer
systemctl --user daemon-reload
systemctl --user enable --now spoton-libv3-check.timer
systemctl --user list-timers
```

The units use the real path `%h/SynologyDrive/dev/spoton`, never the `~/dev` symlink. The user manager
has no network-online target, so the service waits for the network itself (`ExecStartPre=-nm-online -q
-t 60`; a failure there never stops the check). Journal:
`journalctl --user -t spoton-libv3-check -n 20`.

## Credentials

A one-time copy of rig account b (D-08), made with `umask 077` straight into
`~/.config/spoton-libv3-check/credentials.json`, never printed, never from the lavender LMS cache and
never below SynologyDrive. Re-pairing account b invalidates the copy: the check then reports
`setup login_failed` and the copy is repeated.

Recopy: `bash tools/vm-rig/libv3-credentials.sh copy` (rig tooling, not in the public tree; `identity` first shows whether rig account b is still the main account, printing only `ACCOUNT_B_ID_MATCH=yes|no`, or `ACCOUNT_B_ID_UNCHECKED reason=<sudo|no_candidates|unreadable>` with exit 3 when nothing could be compared).
Its id source: `~/.config/spoton-libv3-check/expect-id` (one line, the main account's 8-hex account id, mode 600, written once at the 97.2-03 install with the user's yes; `LIBV3_EXPECT_ID` overrides it for one run).

## Adding an op

Add a row to `%OPS` in `check.pl` with a `run` function (sends through the plugin's own call, calls
`$done` once) and a `judge` function (returns the result hash), plus a test block in
`t/core/88_libv3_check.t`. Not checked yet: `home`, `homeSection`, `fetchPlaylist`.
