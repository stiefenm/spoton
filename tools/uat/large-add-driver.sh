#!/usr/bin/env bash
# large-add-driver.sh - measurement driver of the Pi pause run (GH #238, plan 96.1-08).
# Rig tooling, never in the release zip. Built in plan 96.1-07 (D-06) from the 96-09 driver (outside
# git), with its stdin defect fixed: the plan table is read into an array, every step runs with
# stdin from /dev/null, a count guard fails a short walk, and the host values are parameters.
#
# Usage:
#   large-add-driver.sh plan                                  print the plan table (offline)
#   large-add-driver.sh check-order                           order check over the cell labels of the plan (offline)
#   large-add-driver.sh probe                                 read-only: Pi readiness fields (PI_READY_96_1)
#   large-add-driver.sh run --before <rev> --after <rev>      deploy by commit, walk the plan
#   large-add-driver.sh restore                               put the Pi's backed-up plugin tree back
#   Source it with DRV_LIB_ONLY=1 to define the functions only (the test does).
#
# Parameters (environment). All required ones are read once; a missing one exits 2 naming it, before
# any ssh. Nothing about the host is hard-coded here: address, account, player, playlist and paths
# are values the caller gives.
#   DRV_PI              address or name of the measuring Pi (checked against the deny list)
#   DRV_SSH_USER        ssh account on the Pi
#   DRV_DENY_HOSTS      space-separated hosts the driver must never touch (mandatory, not empty;
#                       the user's own LMS belongs here); also handed to the tool and the helper
#   DRV_PLAYER_MAC      MAC of the one player on the Pi (six hex pairs)
#   DRV_PI_MODEL        text the Pi's /proc/device-tree/model must contain
#   DRV_PLAYLIST        name of the SpotOn playlist the cells add or play
#   DRV_PLAYLIST_COUNT  its number of titles (the tool resolves name and count before every run)
#   DRV_RUNROOT         run data directory; refused when inside the repo work tree (a sibling whose
#                       path merely starts with the repo path as a string is fine)
#   DRV_EVIDENCE        file the evidence lines are appended to (its directory must exist)
#   DRV_CACHE           directory on the Pi holding InstalledPlugins/, spoton.db and the backup
# Optional: DRV_LMS_PORT (9000), DRV_WINDOW (W1), DRV_POLL_TIMEOUT_S (30), DRV_LMS_INIT and
#   DRV_LMS_LOG (the LMS init script and server.log on the Pi), DRV_HELPER and DRV_TOOL (replace the
#   helper and the measuring tool, the test does), DRV_REPO (repo top, test seam).
#
# Evidence lines appended to DRV_EVIDENCE: PI_READY_96_1, BACKUP_96_1, BUILDS_96_1, ORDER_CHECK=,
#   IDLE_BASELINE_96_1, DEPLOY_96_1, RESULT_96_1, LOGLEVELS_96_1, CLOCK_96_1, PLAN_WALKED_96_1,
#   RESTORE_96_1. They carry versions, hashes and timings only; the driver reads no prefs file and
#   prints no credential.
#
# Exit codes of run: 0 done | 1 order check not PASS | 2 parameter or guard refusal | 3 idle baseline
#   failed | 4 a cell aborted twice | 5 count_short on the after build (the backup is restored, no
#   repeat) | 6 deploy or restore failed | 7 plan walked short | 9 preparation of a run failed
set -u
set -o pipefail

# ---------------------------------------------------------------------------
# parameters and derived values (nothing here touches a host)
# ---------------------------------------------------------------------------
DRV_LMS_PORT=${DRV_LMS_PORT:-9000}
DRV_WINDOW=${DRV_WINDOW:-W1}
DRV_POLL_TIMEOUT_S=${DRV_POLL_TIMEOUT_S:-30}
DRV_LMS_INIT=${DRV_LMS_INIT:-/usr/local/etc/init.d/slimserver}
DRV_LMS_LOG=${DRV_LMS_LOG:-/var/log/slimserver/server.log}
REPO=${DRV_REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && git rev-parse --show-toplevel)}
REQUIRED_PARAMS=(DRV_PI DRV_SSH_USER DRV_DENY_HOSTS DRV_PLAYER_MAC DRV_PI_MODEL DRV_PLAYLIST DRV_PLAYLIST_COUNT DRV_RUNROOT DRV_EVIDENCE DRV_CACHE)
PLAN_N=9

# check_params: every required parameter set, the deny list not empty, the Pi not on it, the run
# root outside the repo work tree. Returns 0, or 2 with a message naming the cause. No ssh.
check_params() {
  local p v d top root pi_addrs d_addrs a b
  for p in "${REQUIRED_PARAMS[@]}"; do
    v=${!p:-}
    [ -n "$v" ] || { echo "REFUSED: $p is not set" >&2; return 2; }
  done
  [ -n "${DRV_DENY_HOSTS//[[:space:]]/}" ] || { echo "REFUSED: DRV_DENY_HOSTS has no entry" >&2; return 2; }
  [[ "$DRV_POLL_TIMEOUT_S" =~ ^[0-9]+$ ]] && [ "$DRV_POLL_TIMEOUT_S" -ge 1 ] && [ "$DRV_POLL_TIMEOUT_S" -le 600 ] \
    || { echo "REFUSED: DRV_POLL_TIMEOUT_S is not a number from 1 to 600" >&2; return 2; }
  [[ "$DRV_PLAYLIST_COUNT" =~ ^[0-9]+$ ]] || { echo "REFUSED: DRV_PLAYLIST_COUNT is not a number" >&2; return 2; }
  [[ "$DRV_PLAYER_MAC" =~ ^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$ ]] || { echo "REFUSED: DRV_PLAYER_MAC is not six hex pairs" >&2; return 2; }
  [ -d "$(dirname "$DRV_EVIDENCE")" ] || { echo "REFUSED: DRV_EVIDENCE is not in an existing directory" >&2; return 2; }
  # deny list: the Pi by text, then by the addresses both resolve to
  pi_addrs=$(getent ahosts "$DRV_PI" 2>/dev/null | awk '{print tolower($1)}' | sort -u)
  for d in $DRV_DENY_HOSTS; do
    if [ "${DRV_PI,,}" = "${d,,}" ]; then echo "REFUSED: DRV_PI is on the deny list" >&2; return 2; fi
    d_addrs=$(getent ahosts "$d" 2>/dev/null | awk '{print tolower($1)}' | sort -u)
    if [ -n "$pi_addrs" ] && [ -n "$d_addrs" ] && [ -n "$(comm -12 <(printf '%s\n' "$pi_addrs") <(printf '%s\n' "$d_addrs"))" ]; then
      echo "REFUSED: DRV_PI resolves to an address of a deny entry" >&2; return 2
    fi
  done
  # run data stays outside git: resolved paths, equal to the repo top or below it (with a slash)
  top=$(realpath -m "$REPO")
  root=$(realpath -m "$DRV_RUNROOT")
  if [ "$root" = "$top" ] || [[ "$root" == "$top"/* ]]; then
    echo "REFUSED: DRV_RUNROOT is inside the repo work tree" >&2; return 2
  fi
  return 0
}

DENY_ARGS=()
for d in ${DRV_DENY_HOSTS:-}; do DENY_ARGS+=(--deny-host "$d"); done
LMS_HOSTPART=${DRV_PI:-}
case "$LMS_HOSTPART" in *:*) LMS_HOSTPART="[$LMS_HOSTPART]";; esac
LMS_URL="http://$LMS_HOSTPART:$DRV_LMS_PORT/jsonrpc.js"
PIOK=""
if [ -n "${DRV_HELPER:-}" ]; then read -r -a HELPER_CMD <<< "$DRV_HELPER"; else HELPER_CMD=(python3 -I "$REPO/tools/uat/large-add-driver-lms.py"); fi
if [ -n "${DRV_TOOL:-}" ]; then read -r -a TOOL_CMD <<< "$DRV_TOOL"; else TOOL_CMD=(perl "$REPO/tools/uat/large-add-measure.pl"); fi
BK_TAR=${DRV_CACHE:-}/spoton-96-1-backup.tar
BK_SUM=${DRV_CACHE:-}/spoton-96-1-backup.sha256
STRETCH_CATS=(formats.xml player.playlist)   # the two categories a stretch cell raises to INFO (D-01, D-02)
PLUGIN_DIR=""
BUILD_BEFORE=""
BUILD_AFTER=""
DEPLOYED_LIST=""      # sorted file list of the build deployed last in this process
ONDEPLOYED=""
BACKUP_DONE=""

# the LMS helper: subcommand and its arguments first, then the common options
hl() { "${HELPER_CMD[@]}" "$@" --lms-url "$LMS_URL" --player "$DRV_PLAYER_MAC" "${DENY_ARGS[@]}"; }

ts() { date +%Y-%m-%dT%H:%M:%S%z; }
log() { mkdir -p "${DRV_RUNROOT:-.}" 2>/dev/null; echo "$(ts) $*" | tee -a "${DRV_RUNROOT:-.}/driver.log" >&2; }
e() { printf '%s\n' "$*" >> "$DRV_EVIDENCE"; }

# ---------------------------------------------------------------------------
# ssh: pi() is the ssh that must never read a caller's stdin (-n); pi_feed() is the only one with
# stdin and gets its file as an explicit redirect
# ---------------------------------------------------------------------------
pi() {
  ssh -n -o BatchMode=yes -o ConnectTimeout=10 "$DRV_SSH_USER@$DRV_PI" "$@"
}

pi_feed() { # $1 file to send on stdin, rest: the remote command
  local f=$1
  shift
  ssh -o BatchMode=yes -o ConnectTimeout=10 "$DRV_SSH_USER@$DRV_PI" "$@" < "$f"
}

# ---------------------------------------------------------------------------
# the plan (ABBA plus two stretch segments) and the walk
# ---------------------------------------------------------------------------
plan_table() {
  printf '%s\n' \
    'DEPLOY before' \
    'SEGMENT 1 build=before limit=2500 logs=default' \
    'DEPLOY after' \
    'SEGMENT 2 build=after limit=2500 logs=default' \
    'SEGMENT 3 build=after limit=3500 logs=default' \
    'DEPLOY before' \
    'SEGMENT 4 build=before limit=3500 logs=default' \
    'SEGMENT 5 build=before limit=2500 logs=stretch' \
    'SEGMENT 6 build=before limit=3500 logs=stretch'
}

# the cells of one segment: the default profile runs the three cells of 96-09 (P=1), a stretch
# segment only the two play cells (D-01: the stretch split needs the play flow, not the add)
cells_of() { # $1 limit $2 logs
  if [ "$2" = stretch ]; then
    printf '%s\n' "L$1-cold-spoton-play-p1" "L$1-warm-spoton-play-p1"
  else
    printf '%s\n' "L$1-cold-spoton-add-p1" "L$1-cold-spoton-play-p1" "L$1-warm-spoton-play-p1"
  fi
}

# every cell label of the plan in run order (check-order walks them: 16 for the 9-line plan)
plan_labels() {
  local PLAN=() line kind a b c d
  mapfile -t PLAN < <(plan_table)
  for line in "${PLAN[@]}"; do
    read -r kind a b c d <<< "$line"
    [ "$kind" = SEGMENT ] && cells_of "${c#limit=}" "${d#logs=}"
  done
  return 0
}

# ---------------------------------------------------------------------------
# the Pi: model guard, plugin directory, LMS stop/start, clock
# ---------------------------------------------------------------------------
pi_ready() { # the model guard, once per process
  [ -n "$PIOK" ] && return 0
  local m
  m=$(pi 'cat /proc/device-tree/model' | tr -d '\0\r') || m=""
  case "$m" in
    *"$DRV_PI_MODEL"*) PIOK=1; return 0;;
  esac
  log "STOP: model guard failed (read: ${m:-nothing})"
  return 98
}

# the installed SpotOn plugin dir, found once by its install.xml under the cachedir (exactly one);
# the grep inside the quoted remote commands is the Pi's own, everything local uses `command grep`
locate_plugin_dir() {
  [ -n "$PLUGIN_DIR" ] && return 0
  local out n
  out=$(pi "grep -l 'Plugins::SpotOn::Plugin' \$(find $DRV_CACHE/InstalledPlugins -name install.xml 2>/dev/null) /dev/null 2>/dev/null; exit 0" | tr -d '\r' | sed '/^$/d')
  n=$(printf '%s' "$out" | sed -n '$=')
  [ "${n:-0}" -eq 1 ] || { log "STOP: expected exactly one SpotOn install.xml under $DRV_CACHE/InstalledPlugins, found ${n:-0}"; return 1; }
  PLUGIN_DIR=$(dirname "$out")
  case "$PLUGIN_DIR" in
    "$DRV_CACHE"/InstalledPlugins/?*/SpotOn) ;;
    *) log "STOP: plugin dir $PLUGIN_DIR is not <cachedir>/InstalledPlugins/<group>/SpotOn"; PLUGIN_DIR=""; return 1;;
  esac
}

lms_stop() {
  pi "sudo $DRV_LMS_INIT stop >/dev/null 2>&1; for i in \$(seq 1 60); do pgrep -f 'slimserver.p[l]' >/dev/null || exit 0; sleep 1; done; exit 1"
}

lms_start() {
  pi "sudo $DRV_LMS_INIT start >/dev/null 2>&1; exit 0"
  hl ready 300 | tee -a "$DRV_RUNROOT/driver.log" >&2
}

# cold: LMS stopped, spoton cache db moved aside, LMS started (D-14c of phase 96)
cold_restart() {
  local aside=$DRV_CACHE/spoton-cold-aside
  lms_stop || { log "cold_restart: LMS did not stop"; return 1; }
  pi "rm -rf $aside && mkdir -p $aside && for f in $DRV_CACHE/spoton.db $DRV_CACHE/spoton.db-shm $DRV_CACHE/spoton.db-wal; do [ -e \$f ] && mv \$f $aside/; done; ls $aside | tr '\n' ' '; echo; exit 0" | sed 's/^/aside: /' | tee -a "$DRV_RUNROOT/driver.log" >&2
  lms_start
}

# clock sample (D-01): the Pi's wall clock in ms against ours, the offset taken at the midpoint of
# the round trip, so a Pi server.log time stamp can be put on the tool's timeline
clock_sample() { # prints "offset_ms=<int> rtt_ms=<int>"
  local t0 r t1
  t0=$(date +%s%3N)
  r=$(pi 'perl -MTime::HiRes=time -e "printf q(%d), time()*1000"' | tr -d '\r\n')
  t1=$(date +%s%3N)
  [[ "$r" =~ ^[0-9]+$ ]] || return 1
  echo "offset_ms=$((r - (t0 + t1) / 2)) rtt_ms=$((t1 - t0))"
}

# ---------------------------------------------------------------------------
# one cell
# ---------------------------------------------------------------------------
setpref() { # name value: set and read back (only the two prefs the helper allows)
  local got
  got=$(hl pref "$1" "$2") || return 1
  [ "$got" = "$2" ] || { log "pref $1 wanted $2 got $got"; return 1; }
}

# Prepare one run. $1 L $2 P $3 cache(warm|cold) $4 source
prepare() {
  local L=$1 P=$2 C=$3 S=$4 lf=$DRV_RUNROOT/last_spoton_fetch_epoch
  hl queue0 >/dev/null || { log "prepare: queue not 0 before prep"; return 1; }
  if [ "$C" = cold ]; then
    cold_restart || return 1
    echo 0 > "$lf"
  fi
  setpref persistPlaylists "$P" || return 1
  setpref maxPlaylistLength "$L" || return 1
  hl queue0 >/dev/null || { log "prepare: queue not 0 after prefs"; return 1; }
  if [ "$C" = warm ] && [ "$S" = spoton ]; then
    local last now need
    last=$(cat "$lf" 2>/dev/null || echo 0); now=$(date +%s); need=$((last + 310 - now))
    if [ "$need" -gt 0 ]; then log "warm: waiting ${need}s for the 310 s rule"; sleep "$need"; fi
  fi
  hl settle 900 | tee -a "$DRV_RUNROOT/driver.log" >&2 || { log "prepare: settle gate not met"; return 2; }
  log "prepared L=$L P=$P cache=$C source=$S readback persist=$(hl pref persistPlaylists) maxpl=$(hl pref maxPlaylistLength)"
}

# "formats.xml:INFO,player.playlist:INFO", the text of the LOGLEVELS_96_1 set= field
stretch_set_text() {
  local c out=()
  for c in "${STRETCH_CATS[@]}"; do out+=("$c:INFO"); done
  (IFS=,; echo "${out[*]}")
}

# Log profile of a stretch cell (D-01, D-02): formats.xml and player.playlist go to INFO for this run
# only, through LMS's own runtime debug command; the LMS start line is not touched (no --perfwarn).
# The levels read before are kept and put back; a read-back that differs is an error.
LEVELS_WAS=()
log_profile_on() {
  local c v
  LEVELS_WAS=()
  for c in "${STRETCH_CATS[@]}"; do
    v=$(hl debug-get "$c") || return 1
    LEVELS_WAS+=("$v")
  done
  for c in "${STRETCH_CATS[@]}"; do hl debug-set "$c" INFO >/dev/null || return 1; done
  for c in "${STRETCH_CATS[@]}"; do
    v=$(hl debug-get "$c") || return 1
    [ "$v" = INFO ] || { log "log level read-back: $c is $v, not INFO"; return 1; }
  done
}

log_profile_off() { # returns 0 when every category reads back the level it had before
  local i c v ok=0
  for i in "${!LEVELS_WAS[@]}"; do
    c=${STRETCH_CATS[$i]}
    hl debug-set "$c" "${LEVELS_WAS[$i]}" >/dev/null || ok=1
  done
  for i in "${!LEVELS_WAS[@]}"; do
    c=${STRETCH_CATS[$i]}
    v=$(hl debug-get "$c") || { ok=1; continue; }
    [ "$v" = "${LEVELS_WAS[$i]}" ] || { log "log level restore: $c reads $v, wanted ${LEVELS_WAS[$i]}"; ok=1; }
  done
  [ "${#LEVELS_WAS[@]}" -eq "${#STRETCH_CATS[@]}" ] || ok=1
  return $ok
}

# One run. $1 seg $2 logs(default|stretch) $3 cell $4 k. Writes result.txt; returns 0 when a result
# exists afterwards, 9 when the run could not start (preparation, clock, log profile).
one_run() {
  local seg=$1 logs=$2 cell=$3 k=$4
  local label=$cell-r$k dir=$DRV_RUNROOT/$DRV_WINDOW/S$1/$3-r$4
  local L P C S O rc cs
  L=${cell#L}; L=${L%%-*}
  C=$(echo "$cell" | cut -d- -f2); S=$(echo "$cell" | cut -d- -f3); O=$(echo "$cell" | cut -d- -f4); P=${cell##*-p}
  [ "$S" = spoton ] || { log "STOP: $label: only spoton cells are driven here"; return 9; }
  if [ -f "$dir/result.txt" ]; then log "skip $label (result.txt exists)"; return 0; fi
  if [ -d "$dir" ]; then mv "$dir" "$dir.interrupted-$(date +%H%M%S)"; log "renamed unfinished $label to .interrupted-"; fi
  mkdir -p "$dir"
  prepare "$L" "$P" "$C" "$S"; rc=$?
  if [ $rc -ne 0 ]; then
    log "STOP: preparation of $label failed rc=$rc"
    echo "prep_failed rc=$rc" > "$dir/prep-failed.txt"
    return 9
  fi
  cs=$(clock_sample) || { log "STOP: no clock sample of the Pi before $label"; return 9; }
  e "CLOCK_96_1 seg=$seg case=$label $cs"
  if [ "$logs" = stretch ]; then
    log_profile_on || { log "STOP: the log profile of $label could not be set"; log_profile_off; return 9; }
  fi
  local count=$DRV_PLAYLIST_COUNT expect
  expect=$(( count < L ? count : L ))
  local logn dmn
  logn=$(pi "wc -l < $DRV_LMS_LOG" | tr -d ' \r')
  dmn=$(pi 'dmesg | wc -l' | tr -d ' \r')
  pi 'cat /proc/net/wireless' > "$dir/wireless-before.txt" 2>&1
  local t0; t0=$(ts)
  log "RUN $label start expect=$expect logs=$logs"
  local targs=(run --lms-url "$LMS_URL" --player "$DRV_PLAYER_MAC" --case "$label" --op "$O" --source "$S"
    --name "$DRV_PLAYLIST" --count "$count" --path-name Library --path-name Playlists --expect "$expect" --out "$dir"
    --interval-ms 250 --tail-s 10 --max-s 600 --poll-timeout-s "$DRV_POLL_TIMEOUT_S" --menu-timeout 600
    --note cache="$C" --note p="$P" --note limit="$L" --note logs="$logs" "${DENY_ARGS[@]}")
  # at the 600 s cap the driver ends the tool and does NOT let it run its own cleanup against a hung
  # LMS; hang_recover restarts the LMS and clears the queue instead (96-09 rule)
  "${TOOL_CMD[@]}" "${targs[@]}" > "$dir/stdout.txt" 2> "$dir/stderr.txt" < /dev/null &
  capwait $! "$dir"
  rc=$?
  local t1; t1=$(ts)
  date +%s > "$DRV_RUNROOT/last_spoton_fetch_epoch"
  if [ "$logs" = stretch ]; then
    if log_profile_off; then
      e "LOGLEVELS_96_1 seg=$seg case=$label set=$(stretch_set_text) restored=ok at=$(ts)"
    else
      log "STOP: the log levels of $label did not restore"
      e "LOGLEVELS_96_1 seg=$seg case=$label set=$(stretch_set_text) restored=failed at=$(ts)"
      return 9
    fi
  fi
  # attribution material: server.log slice, wlan markers
  pi "tail -n +$((logn + 1)) $DRV_LMS_LOG" > "$dir/serverlog-slice.txt" 2>/dev/null
  pi "dmesg | tail -n +$((dmn + 1))" > "$dir/dmesg-slice.txt" 2>/dev/null
  pi 'cat /proc/net/wireless' > "$dir/wireless-after.txt" 2>&1
  { command grep -iE 'disconnect|reconnect|wlan|wpa|wireless|slimproto|Client' "$dir/serverlog-slice.txt"
    command grep -iE 'wlan0|brcmfmac|link (is|becomes)|disassoc|deauth|roam|carrier' "$dir/dmesg-slice.txt"; } > "$dir/wlan-marks.txt" 2>/dev/null
  echo "start=$t0 end=$t1 exit=$rc server_log_lines_before=$logn" > "$dir/run-times.txt"
  if [ ! -f "$dir/result.txt" ] || ! command grep -q '^RESULT case=' "$dir/result.txt" 2>/dev/null; then
    local reason verdict
    if [ $rc -eq 3 ]; then reason=$(sed -n 's/^SETUP_ERROR reason=\([a-z_]*\).*/\1/p' "$dir/stdout.txt" | head -1); [ -n "$reason" ] || reason=no_result_line
      verdict=SETUP_ERROR
    elif [ $rc -eq 2 ]; then reason=exit2; verdict=LMS_UNREACHABLE
    elif [ $rc -eq 0 ] || [ $rc -eq 1 ]; then reason=no_result_line; verdict=TOOL_FAILED
    else reason=exit$rc; verdict=TOOL_FAILED; fi
    echo "RESULT case=$label op=$O source=$S verdict=$verdict reason=$reason exit=$rc by=driver at=$(ts)" > "$dir/result.txt"
  fi
  log "RUN $label end: $(command grep '^RESULT case=' "$dir/result.txt" | cut -c1-260)"
  if [ -f "$dir/cap-kill.txt" ]; then
    hang_recover "$dir" "$label" "$t0" "$t1" || return 9
  fi
  return 0
}

# wait for the tool; at command t_send + 603 s (the tool's --max-s 600 plus its 0.2 s monitor step and
# 2.8 s grace) or, when the command was never sent, 900 s after the tool start, end it with TERM (no
# cleanup, no result.txt), then take the tool's own RESULT line from `analyze` on the samples written
# so far. Returns the tool's exit code, or 2 after a kill.
capwait() { # $1 pid $2 dir
  local tpid=$1 dir=$2 t_start now ts_cmd
  t_start=$(date +%s)
  while kill -0 "$tpid" 2>/dev/null; do
    now=$(date +%s)
    ts_cmd=$(awk -F'\t' 'NR==2 && $1 ~ /^[0-9.]+$/ {printf "%d", $1}' "$dir/cmd.tsv" 2>/dev/null)
    if { [ -n "$ts_cmd" ] && [ "$now" -ge $((ts_cmd + 603)) ]; } || [ "$now" -ge $((t_start + 900)) ]; then
      kill -TERM "$tpid" 2>/dev/null
      wait "$tpid" 2>/dev/null
      echo "tool ended by the driver at $(ts): cap reached with the tool still running (cleanup against the hung LMS skipped)" > "$dir/cap-kill.txt"
      log "CAPKILL $dir"
      if [ ! -f "$dir/result.txt" ]; then
        local line; line=$("${TOOL_CMD[@]}" analyze "$dir" 2>>"$dir/stderr.txt" | command grep '^RESULT case=')
        [ -n "$line" ] && printf 'CLEANUP=skipped_by_driver\n%s\n' "$line" > "$dir/result.txt"
      fi
      return 2
    fi
    sleep 1
  done
  wait "$tpid"
}

# after a run the tool was cut off from (the Pi LMS did not answer): restart the Pi LMS, wait until
# it answers, clear the queue, read 0 back.
hang_recover() { # $1 dir $2 label $3 cmd-start $4 tool-end
  local dir=$1 label=$2 r0 r1
  r0=$(ts); log "HANG_RECOVER $label: restarting the Pi LMS at $r0"
  lms_stop || { log "STOP: hang recovery of $label: LMS did not stop"; return 1; }
  lms_start || { log "STOP: hang recovery of $label: LMS did not come back"; return 1; }
  r1=$(ts)
  hl queue0 >/dev/null || { log "STOP: hang recovery of $label: queue not 0"; return 1; }
  echo "label=$label run_start=$3 tool_end=$4 cap_s=600 restart_begin=$r0 ready_and_queue0=$(ts) lms_ready_at=$r1" > "$dir/hang-recovery.txt"
  log "HANG_RECOVER $label done: $(cat "$dir/hang-recovery.txt")"
  return 0
}

# $1 text with a RESULT line -> field $2
fld() { sed -n "s/.* $2=\([A-Za-z_0-9.]*\).*/\1/p" <<< "$1" | head -1; }

# the run's RESULT line: the analyze of its samples when it agrees with result.txt on the verdict, else result.txt
result_line_of() {
  local d=$1 a r
  r=$(command grep -h '^RESULT case=' "$d/result.txt" 2>/dev/null | head -1)
  a=$("${TOOL_CMD[@]}" analyze "$d" 2>/dev/null | command grep '^RESULT case=' | head -1)
  if [ -n "$a" ] && { [ -z "$r" ] || [ "$(fld "$a" verdict)" = "$(fld "$r" verdict)" ]; }; then printf '%s' "$a"; else printf '%s' "$r"; fi
}

# one RESULT_96_1 line per run in the evidence. Returns 0 for a result: MEASURED, or INCOMPLETE with
# reason cmd_unanswered or poll_timeout (a hang counts as the result, D-07, STATE.md phase-96 ruling:
# never repeated). 5 for count_short on the after build (no repeat, the caller restores). 1 for any
# other abort (repeat once at the end of the segment).
note_result() { # $1 seg $2 cell $3 k $4 build $5 logs
  local dir=$DRV_RUNROOT/$DRV_WINDOW/S$1/$2-r$3 line v r
  line=$(result_line_of "$dir")
  v=$(fld "$line" verdict); r=$(fld "$line" reason)
  command grep -qF "dir=$dir " "$DRV_EVIDENCE" 2>/dev/null || e "RESULT_96_1 build=$4 seg=$1 logs=${5:-default} dir=$dir $line"
  [ "$v" = MEASURED ] && return 0
  if [ "$v" = INCOMPLETE ]; then
    case "$r" in
      cmd_unanswered|poll_timeout) return 0;;
      count_short) if [ "$4" = after ]; then log "count_short on the after build: $2-r$3"; return 5; fi;;
    esac
  fi
  return 1
}

run_segment() { # $1 n $2 build $3 limit $4 logs
  local seg=$1 build=$2 L=$3 logs=${4:-default} cell rc twice="" todo=() cells=()
  mapfile -t cells < <(cells_of "$L" "$logs")
  log "SEGMENT $seg build=$build limit=$L logs=$logs window=$DRV_WINDOW"
  for cell in "${cells[@]}"; do
    one_run "$seg" "$logs" "$cell" 1; rc=$?
    [ $rc -eq 9 ] && { log "SEGMENT $seg stopped (preparation)"; return 9; }
    note_result "$seg" "$cell" 1 "$build" "$logs"; rc=$?
    [ $rc -eq 5 ] && return 5
    [ $rc -eq 1 ] && todo+=("$cell")
  done
  # any other abort repeats once, at the end of its segment
  for cell in ${todo[@]+"${todo[@]}"}; do
    log "REPEAT cell=$cell reason=aborted after=$cell-r1 at=$(ts)"
    one_run "$seg" "$logs" "$cell" 2; rc=$?
    [ $rc -eq 9 ] && { log "SEGMENT $seg stopped (preparation of repeat)"; return 9; }
    note_result "$seg" "$cell" 2 "$build" "$logs"; rc=$?
    [ $rc -eq 5 ] && return 5
    [ $rc -eq 1 ] && twice="$twice $cell"
  done
  [ -n "$twice" ] && { log "STOP: cell(s) aborted twice:$twice"; return 4; }
  return 0
}

# ---------------------------------------------------------------------------
# deploy by commit, backup, restore (every file is compared by sha256 afterwards)
# ---------------------------------------------------------------------------
# number of distinct file names on lines that differ between manifest $1 (wanted) and $2 (found)
count_mismatch() {
  diff <(LC_ALL=C sort "$1") <(LC_ALL=C sort "$2") | sed -n 's/^[<>] [^ ]*  //p' | LC_ALL=C sort -u | wc -l | tr -d ' '
}

# sorted sha256 manifest ("<sha>  ./<path>") of the files below $1, produced on the Pi
pi_manifest() { pi "cd '$1' && find . -type f | sort | while read -r f; do sha256sum \"\$f\"; done" | tr -d '\r'; }

# one-time backup of the installed plugin tree (tar and manifest) in the Pi's cache directory
backup_installed() {
  local have files tsum
  [ -n "$BACKUP_DONE" ] && return 0
  have=$(pi "[ -f $BK_TAR ] && echo t; [ -f $BK_SUM ] && echo s; exit 0" | tr -d '\r\n')
  case "$have" in
    ts) ;;
    "")
      pi "rm -f $BK_TAR.part $BK_SUM.part; cd '$PLUGIN_DIR' && tar -cf $BK_TAR.part . && find . -type f | sort | while read -r f; do sha256sum \"\$f\"; done > $BK_SUM.part && mv $BK_TAR.part $BK_TAR && mv $BK_SUM.part $BK_SUM" \
        || { log "STOP: the backup of the installed plugin tree failed"; return 1; };;
    *) log "STOP: only part of the backup exists ($have)"; return 1;;
  esac
  files=$(pi "sed -n '\$=' $BK_SUM" | tr -d '\r ')
  tsum=$(pi "sha256sum $BK_TAR" | cut -d' ' -f1)
  e "BACKUP_96_1 path=$BK_TAR sha256=${tsum:-NA} files=${files:-0} at=$(ts)"
  BACKUP_DONE=1
}

# resolve the two revs to commits; BUILDS_96_1 is the first evidence line of a run (D-04: the before
# build is a parameter, plan 96.1-08 passes the published v4.2.0-beta.3 tag)
resolve_builds() { # $1 rev before $2 rev after
  local b a
  b=$(git -C "$REPO" rev-parse --verify --quiet "${1:-}^{commit}") || { echo "REFUSED: unknown rev for --before: ${1:-}" >&2; return 2; }
  a=$(git -C "$REPO" rev-parse --verify --quiet "${2:-}^{commit}") || { echo "REFUSED: unknown rev for --after: ${2:-}" >&2; return 2; }
  BUILD_BEFORE=$b
  BUILD_AFTER=$a
  e "BUILDS_96_1 before=$b after=$a at=$(ts)"
}

# deploy_build <before|after>: LMS stopped, the installed tree backed up once, the commit's
# Plugins/SpotOn unpacked over the installed dir (files the commit does not carry, e.g. the CI
# binary, stay; files only the build deployed before carried are removed), every file compared by
# sha256 with the git blob, LMS started and waited for. Returns 6 on any failure.
deploy_build() {
  local which=$1 c sc files mism left f nstale=0 rmargs=""
  case "$which" in
    before) c=$BUILD_BEFORE;;
    after) c=$BUILD_AFTER;;
    *) log "STOP: deploy of unknown build '$which'"; return 6;;
  esac
  [ "${#c}" -eq 40 ] || { log "STOP: no commit resolved for the $which build"; return 6; }
  pi_ready || return 6
  lms_stop || { log "STOP: LMS did not stop for the deploy"; return 6; }
  locate_plugin_dir || return 6
  backup_installed || return 6
  sc=$(mktemp -d "${TMPDIR:-/tmp}/96-1-deploy.XXXXXX") || return 6
  mkdir "$sc/x"
  git -C "$REPO" archive --format=tar "$c:Plugins/SpotOn" | tar -xf - -C "$sc/x" || { log "STOP: git archive of $c failed"; rm -rf "$sc"; return 6; }
  tar --format=ustar -C "$sc/x" -cf "$sc/pack.tar" . || { log "STOP: repack failed"; rm -rf "$sc"; return 6; }
  ( cd "$sc/x" && find . -type f | LC_ALL=C sort ) > "$sc/list"
  ( cd "$sc/x" && while read -r f; do sha256sum "$f"; done < "$sc/list" ) > "$sc/want"
  # files only the previous deploy of this process carried
  : > "$sc/stale"
  if [ -n "$DEPLOYED_LIST" ]; then
    printf '%s\n' "$DEPLOYED_LIST" | sed '/^$/d' | LC_ALL=C comm -23 - "$sc/list" > "$sc/stale"
  fi
  while read -r f; do
    [[ "$f" =~ ^\./[A-Za-z0-9_./+-]+$ ]] || { log "STOP: stale file name $f is not a plain path"; rm -rf "$sc"; return 6; }
    rmargs="$rmargs '$f'"
    nstale=$((nstale + 1))
  done < "$sc/stale"
  if [ "$nstale" -gt 0 ]; then
    pi "cd '$PLUGIN_DIR' && rm -f -- $rmargs" || { log "STOP: removing the stale files failed"; rm -rf "$sc"; return 6; }
  fi
  pi_feed "$sc/pack.tar" "cd '$PLUGIN_DIR' && tar -xf -" || { log "STOP: unpack on the Pi failed (the Pi may hold a mixed tree: restore)"; rm -rf "$sc"; ONDEPLOYED=1; return 6; }
  ONDEPLOYED=1
  pi_feed "$sc/list" "cd '$PLUGIN_DIR' && while read -r f; do if [ -f \"\$f\" ]; then sha256sum \"\$f\"; else echo \"missing  \$f\"; fi; done" | tr -d '\r' > "$sc/got"
  files=$(sed -n '$=' "$sc/want"); files=${files:-0}
  mism=$(count_mismatch "$sc/want" "$sc/got")
  if [ "$nstale" -gt 0 ]; then
    left=$(pi "cd '$PLUGIN_DIR' && for f in $rmargs; do [ -e \"\$f\" ] && echo \"\$f\"; done; exit 0" | sed -n '$=')
    mism=$((mism + ${left:-0}))
  fi
  e "DEPLOY_96_1 build=$which commit=$c files=$files mismatched=$mism at=$(ts)"
  DEPLOYED_LIST=$(cat "$sc/list")
  rm -rf "$sc"
  if [ "$files" -eq 0 ] || [ "$mism" -ne 0 ]; then log "STOP: deploy of $c: files=$files mismatched=$mism (LMS stays stopped; run: restore)"; return 6; fi
  lms_start || { log "STOP: LMS did not come back after the deploy"; return 6; }
  return 0
}

# restore_backup: LMS stopped, the installed dir replaced by the backed-up tar (staged next to it),
# manifest compared, LMS started
restore_backup() {
  local sc files mism stage=$DRV_CACHE/spoton-96-1-restore-stage
  pi_ready || return 6
  lms_stop || { log "STOP: LMS did not stop for the restore"; return 6; }
  locate_plugin_dir || return 6
  pi "[ -f $BK_TAR ] && [ -f $BK_SUM ]" || { log "STOP: no backup in $DRV_CACHE"; return 6; }
  pi "rm -rf $stage && mkdir $stage && cd $stage && tar -xf $BK_TAR && rm -rf '$PLUGIN_DIR' && mv $stage '$PLUGIN_DIR'" \
    || { log "STOP: the restore failed (run: restore again)"; return 6; }
  ONDEPLOYED=""
  DEPLOYED_LIST=""
  sc=$(mktemp -d "${TMPDIR:-/tmp}/96-1-restore.XXXXXX") || return 6
  pi "cat $BK_SUM" | tr -d '\r' > "$sc/want"
  pi_manifest "$PLUGIN_DIR" > "$sc/got"
  files=$(sed -n '$=' "$sc/want"); files=${files:-0}
  mism=$(count_mismatch "$sc/want" "$sc/got")
  e "RESTORE_96_1 files=$files mismatched=$mism at=$(ts)"
  rm -rf "$sc"
  if [ "$files" -eq 0 ] || [ "$mism" -ne 0 ]; then log "STOP: restore: files=$files mismatched=$mism (LMS stays stopped)"; return 6; fi
  lms_start || { log "STOP: LMS did not come back after the restore"; return 6; }
  return 0
}

# ---------------------------------------------------------------------------
# probe (read only) and idle baseline
# ---------------------------------------------------------------------------
probe() {
  local lms spoton pm players rl res cs rtt lv1 lv2 lvl=read ok=0
  pi_ready || return 1
  locate_plugin_dir || return 1
  lms=$(hl version | tr -d ' \r')
  spoton=$(pi "grep '<version>' '$PLUGIN_DIR/install.xml'" | tr -d '\r' | sed 's/.*<version>\(.*\)<\/version>.*/\1/')
  pm=$(pi "sha256sum '$PLUGIN_DIR/Plugin.pm'" | cut -d' ' -f1)
  [[ "$pm" =~ ^[0-9a-f]{64}$ ]] || { pm=NA; ok=1; }
  players=$(hl players)
  [ "$players" = 1 ] || ok=1
  rl=$("${TOOL_CMD[@]}" resolve --lms-url "$LMS_URL" --player "$DRV_PLAYER_MAC" --path-name Library --path-name Playlists \
    --name "$DRV_PLAYLIST" --count "$DRV_PLAYLIST_COUNT" "${DENY_ARGS[@]}" 2>/dev/null | command grep '^RESOLVED ' | head -1)
  res=$(printf '%s\n' "$rl" | sed -n 's/.* count=\([0-9][0-9]*\)$/count_\1/p')
  [ "$res" = "count_$DRV_PLAYLIST_COUNT" ] || ok=1
  if cs=$(clock_sample); then rtt=${cs##*rtt_ms=}; cs=ok; else rtt=NA; cs=failed; ok=1; fi
  lv1=$(hl debug-get "${STRETCH_CATS[0]}") || lvl=failed
  lv2=$(hl debug-get "${STRETCH_CATS[1]}") || lvl=failed
  [ "$lvl" = read ] || ok=1
  e "PI_READY_96_1 model=ok lms=${lms:-NA} spoton=${spoton:-NA} plugin_pm_sha=$pm players=${players:-NA} resolve=${res:-none} clock=$cs rtt_ms=$rtt loglevels=$lvl at=$(ts)"
  command grep '^PI_READY_96_1 ' "$DRV_EVIDENCE" | tail -1
  return $ok
}

# the idle baseline: the LMS host against the deny list again, then the helper's idle
idle_baseline() {
  local d
  for d in $DRV_DENY_HOSTS; do
    [ "${DRV_PI,,}" = "${d,,}" ] && { log "REFUSED: the LMS host $DRV_PI is on the deny list"; return 99; }
  done
  hl idle --n 40
}

# walk_plan: the whole plan table is read into an array first, so no step can eat the lines that are
# left; every step gets stdin from /dev/null; a walk that ends with fewer lines done than the table
# has never returns 0 (7), and PLAN_WALKED_96_1 says how far it got.
walk_plan() {
  local PLAN=() line kind a b c d n=0 rc=0
  mapfile -t PLAN < <(plan_table)
  for line in "${PLAN[@]}"; do
    read -r kind a b c d <<< "$line"
    case $kind in
      SEGMENT) run_segment "$a" "${b#build=}" "${c#limit=}" "${d#logs=}" </dev/null; rc=$?;;
      DEPLOY) deploy_build "$a" </dev/null; rc=$?;;
      *) rc=2;;
    esac
    [ $rc -eq 0 ] || break
    n=$((n + 1))
  done
  if [ $rc -eq 0 ] && [ "$n" -ne "$PLAN_N" ]; then
    e "PLAN_WALKED_96_1 walked=$n of=$PLAN_N rc=7 at=$(ts)"
    return 7
  fi
  e "PLAN_WALKED_96_1 walked=$n of=$PLAN_N rc=$rc at=$(ts)"
  return $rc
}

run_all() { # $1 rev of the before build, $2 rev of the after build
  local oc rc idl labels=()
  resolve_builds "${1:-}" "${2:-}" || return 2
  mkdir -p "$DRV_RUNROOT/$DRV_WINDOW"
  PIOK=""
  pi_ready || return 9
  mapfile -t labels < <(plan_labels)
  oc=$("${TOOL_CMD[@]}" order-check "${labels[@]}"); rc=$?
  e "$oc"
  { [ $rc -eq 0 ] && [ "$oc" = "ORDER_CHECK=PASS cells=${#labels[@]}" ]; } || { log "STOP: order check: $oc"; return 1; }
  idl=$(idle_baseline) || { log "STOP: idle baseline failed"; return 3; }
  idl=$(printf '%s\n' "$idl" | command grep '^IDLE_BASELINE_96_1 n=40 ' | head -1)
  [ -n "$idl" ] || { log "STOP: no idle baseline line"; return 3; }
  e "$idl"
  walk_plan; rc=$?
  if [ $rc -eq 5 ]; then
    log "count_short on the after build: no repeat, restoring the backup"
    restore_backup || return 6
    return 5
  fi
  if [ $rc -ne 0 ] && [ -n "$ONDEPLOYED" ]; then log "NOTE: the Pi runs a deployed build; run: restore"; fi
  return $rc
}

usage() {
  echo "usage: large-add-driver.sh plan | check-order | probe | run --before <rev> --after <rev> | restore" >&2
}

if [ -z "${DRV_LIB_ONLY:-}" ]; then
  case "${1:-}" in
    plan) plan_table; exit 0;;
    check-order)
      # offline: the tool's order-check over the labels of the plan; no host is touched
      mapfile -t oc_labels < <(plan_labels)
      "${TOOL_CMD[@]}" order-check "${oc_labels[@]}"
      exit $?;;
    probe) check_params || exit $?; probe; exit $?;;
    restore) check_params || exit $?; restore_backup; exit $?;;
    run)
      shift
      before=""; after=""
      while [ $# -gt 0 ]; do
        case "$1" in
          --before) [ $# -ge 2 ] || { usage; exit 2; }; before=$2; shift 2;;
          --after) [ $# -ge 2 ] || { usage; exit 2; }; after=$2; shift 2;;
          *) usage; exit 2;;
        esac
      done
      { [ -n "$before" ] && [ -n "$after" ]; } || { usage; exit 2; }
      check_params || exit $?
      run_all "$before" "$after"
      exit $?;;
    *) usage; exit 2;;
  esac
fi
