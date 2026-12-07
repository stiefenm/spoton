#!/usr/bin/env python3
"""large-add-driver-lms.py - JSON-RPC helper of tools/uat/large-add-driver.sh (plan 96.1-07, D-06).

Rig tooling, never in the release zip. Python 3 standard library only. Talks JSON-RPC to the LMS
named by --lms-url and to no other host.

Usage (common options after the subcommand: --lms-url URL, --player MAC, --deny-host H, repeatable):
  ready <max_s>            LMS answers `version`, then one player is connected      READY=ok|no_lms|no_player
  settle <max_s>           30 s in which every serverstatus answer took < 250 ms     SETTLE=ok|timeout
  queue0                   stop, clear the player's queue, read 0 back               QUEUE=0|nonzero
  idle [--n 40]            n serverstatus calls 250 ms apart, read only              IDLE_BASELINE_96_1 n= p50_ms= max_ms=
  players                  how many players of the LMS carry --player (count only)
  version                  LMS version
  pref <name> [value]      read (and set) ONE named server pref; only persistPlaylists and
                           maxPlaylistLength are allowed, never a whole prefs file
  debug-get <category>     the runtime log level of a category (JSON-RPC `debug <category> ?`)
  debug-set <category> <L> set it (OFF FATAL ERROR WARN INFO DEBUG); runtime only, gone after an
                           LMS restart

Before any connection the host of --lms-url and every --deny-host entry are resolved (both address
families, numeric form) and a match exits 2: the user's own LMS must never be reached from here.
Prints versions, counts, levels and timings only; it reads no prefs file and prints no secrets.
Exit codes: 0 ok | 1 the check failed (not ready, not settled, queue not empty, no answer) | 2 refused
or bad argument.
"""
import argparse
import ipaddress
import json
import socket
import sys
import time
import urllib.parse
import urllib.request

LEVELS = ("OFF", "FATAL", "ERROR", "WARN", "INFO", "DEBUG")
ALLOWED_PREFS = ("persistPlaylists", "maxPlaylistLength")
CATEGORY_CHARS = set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.")


def refuse(msg):
    sys.stderr.write("REFUSED: %s\n" % msg)
    sys.exit(2)


def addresses_of(host):
    """The host text plus every address it resolves to, normalized (IPv4-mapped IPv6 as IPv4)."""
    host = host.strip().strip("[]").lower()
    found = {host}
    try:
        infos = socket.getaddrinfo(host, None, socket.AF_UNSPEC, socket.SOCK_STREAM)
    except OSError:
        infos = []
    for info in infos:
        raw = info[4][0].split("%")[0]
        try:
            ip = ipaddress.ip_address(raw)
        except ValueError:
            continue
        found.add(str(ip))
        if ip.version == 6 and ip.ipv4_mapped is not None:
            found.add(str(ip.ipv4_mapped))
    try:
        found.add(str(ipaddress.ip_address(host)))
    except ValueError:
        pass
    return found


def check_deny(url, denies):
    if not url:
        refuse("--lms-url is empty")
    host = urllib.parse.urlparse(url).hostname
    if not host:
        refuse("--lms-url has no host")
    mine = addresses_of(host)
    for d in denies:
        if mine & addresses_of(d):
            refuse("the LMS host is on the deny list")


class Lms:
    def __init__(self, url, player):
        self.url = url
        self.player = player

    def rpc(self, player, cmd, timeout=30):
        body = json.dumps({"id": 1, "method": "slim.request", "params": [player, cmd]}).encode()
        t0 = time.monotonic()
        req = urllib.request.Request(self.url, body, {"Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=timeout) as r:
            d = json.loads(r.read())
        return d.get("result"), (time.monotonic() - t0) * 1000


def cmd_ready(lms, args):
    t0 = time.monotonic()
    ver = None
    while time.monotonic() - t0 < args.max_s:
        try:
            res, _ = lms.rpc("", ["version", "?"], 5)
            ver = res.get("_version") if isinstance(res, dict) else None
            if ver:
                break
        except Exception:
            pass
        time.sleep(2)
    if not ver:
        print("READY=no_lms")
        return 1
    while time.monotonic() - t0 < args.max_s:
        try:
            res, _ = lms.rpc("", ["serverstatus", 0, 10], 10)
            pl = [p for p in ((res or {}).get("players_loop") or []) if p.get("connected")]
            if pl:
                print("READY=ok waited_s=%d" % round(time.monotonic() - t0))
                return 0
        except Exception:
            pass
        time.sleep(2)
    print("READY=no_player")
    return 1


def cmd_settle(lms, args):
    t0 = time.monotonic()
    ws = None
    n = 0
    while time.monotonic() - t0 < args.max_s:
        tick = time.monotonic()
        try:
            _, ms = lms.rpc("", ["serverstatus", 0, 10], 10)
            ok = ms < 250
        except Exception:
            ok = False
        if ok:
            if ws is None:
                ws = tick
                n = 0
            n += 1
            if tick - ws >= 30:
                print("SETTLE=ok waited_s=%d window_samples=%d" % (round(time.monotonic() - t0), n))
                return 0
        else:
            ws = None
        d = tick + 0.25 - time.monotonic()
        if d > 0:
            time.sleep(d)
    print("SETTLE=timeout max_s=%d" % args.max_s)
    return 1


def cmd_queue0(lms, args):
    if not args.player:
        refuse("queue0 needs --player")
    lms.rpc(args.player, ["stop"])
    lms.rpc(args.player, ["playlist", "clear"])
    for _ in range(3):
        res, _ = lms.rpc(args.player, ["playlist", "tracks", "?"])
        if str((res or {}).get("_tracks")) == "0":
            print("QUEUE=0")
            return 0
        time.sleep(0.5)
    print("QUEUE=nonzero")
    return 1


def cmd_idle(lms, args):
    ws = []
    for i in range(args.n):
        tick = time.monotonic()
        try:
            _, ms = lms.rpc("", ["serverstatus", 0, 10], 10)
        except Exception:
            print("IDLE_BASELINE_96_1=failed n=%d" % i)
            return 1
        ws.append(ms)
        d = tick + 0.25 - time.monotonic()
        if d > 0:
            time.sleep(d)
    ws.sort()
    print("IDLE_BASELINE_96_1 n=%d p50_ms=%d max_ms=%d" % (args.n, int(ws[(len(ws) - 1) // 2] + 0.5), int(ws[-1] + 0.5)))
    return 0


def cmd_players(lms, args):
    if not args.player:
        refuse("players needs --player")
    res, _ = lms.rpc("", ["serverstatus", 0, 50], 15)
    pl = res.get("players_loop") if isinstance(res, dict) else None
    print(sum(1 for p in (pl or []) if str(p.get("playerid", "")).lower() == args.player.lower()))
    return 0


def cmd_version(lms, args):
    res, _ = lms.rpc("", ["version", "?"], 10)
    v = res.get("_version") if isinstance(res, dict) else None
    print(v if v else "NA")
    return 0 if v else 1


def cmd_pref(lms, args):
    if args.name not in ALLOWED_PREFS:
        refuse("pref %s is not one of: %s" % (args.name, ", ".join(ALLOWED_PREFS)))
    if args.value is not None:
        lms.rpc("", ["pref", args.name, args.value])
    res, _ = lms.rpc("", ["pref", args.name, "?"])
    v = res.get("_p2") if isinstance(res, dict) else None
    print("NA" if v is None else v)
    return 0 if v is not None else 1


def valid_category(c):
    return bool(c) and set(c) <= CATEGORY_CHARS


def cmd_debug_get(lms, args):
    if not valid_category(args.category):
        refuse("bad log category")
    res, _ = lms.rpc("", ["debug", args.category, "?"])
    v = res.get("_value") if isinstance(res, dict) else None
    print("NA" if not v else v)
    return 0 if v else 1


def cmd_debug_set(lms, args):
    if not valid_category(args.category):
        refuse("bad log category")
    if args.level not in LEVELS:
        refuse("level %s is not one of: %s" % (args.level, " ".join(LEVELS)))
    lms.rpc("", ["debug", args.category, args.level])
    print("DEBUG_SET category=%s level=%s" % (args.category, args.level))
    return 0


def build_parser():
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--lms-url", required=True)
    common.add_argument("--player", default="")
    common.add_argument("--deny-host", action="append", default=[])
    ap = argparse.ArgumentParser(description="JSON-RPC helper of large-add-driver.sh")
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name, fn in (("ready", cmd_ready), ("settle", cmd_settle)):
        p = sub.add_parser(name, parents=[common])
        p.add_argument("max_s", type=int)
        p.set_defaults(fn=fn)
    for name, fn in (("queue0", cmd_queue0), ("players", cmd_players), ("version", cmd_version)):
        sub.add_parser(name, parents=[common]).set_defaults(fn=fn)
    p = sub.add_parser("idle", parents=[common])
    p.add_argument("--n", type=int, default=40)
    p.set_defaults(fn=cmd_idle)
    p = sub.add_parser("pref", parents=[common])
    p.add_argument("name")
    p.add_argument("value", nargs="?")
    p.set_defaults(fn=cmd_pref)
    p = sub.add_parser("debug-get", parents=[common])
    p.add_argument("category")
    p.set_defaults(fn=cmd_debug_get)
    p = sub.add_parser("debug-set", parents=[common])
    p.add_argument("category")
    p.add_argument("level")
    p.set_defaults(fn=cmd_debug_set)
    return ap


def main(argv):
    args = build_parser().parse_args(argv)
    check_deny(args.lms_url, args.deny_host)
    if getattr(args, "n", 40) < 2:
        refuse("--n must be at least 2")
    return args.fn(Lms(args.lms_url, args.player), args)


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError) as exc:
        sys.stderr.write("ERROR: %s\n" % exc.__class__.__name__)
        sys.exit(1)
