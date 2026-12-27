#!/usr/bin/perl

# t/48_fake_libpulse_harness.t
#
# Debug-Sitzung `connect-seek-stoppt-wiedergabe` (2026-09-24). Bindet den
# C-Harness von fake-libpulse (`make test`, FAKE_LIBPULSE_TEST) in
# `prove -r t/` ein -- bisher lief er nur im x86_64-Zweig von
# `.github/workflows/build-fake-libpulse.yml`, also nie bei einer
# Perl-Aenderung und nie lokal im normalen Testlauf.
#
# Anlass: fake-libpulse fuehrte einen `g_flush_disconnect` aus, BEVOR es
# einen schon eingereihten `POST /seek-arm` gelesen hatte. Auf dem
# Proxy-Pfad schloss das den FRISCHEN Seek-Strom von LMS; LMS las EOF,
# spielte aus, stoppte die Ein-Titel-Playlist und reichte den Stopp als
# Pause an die Connect-Sitzung weiter. Live gemessen auf lavender-UAT
# (2026-09-24 07:04:57, 08:04:14, 08:07:22). Der Harness enthaelt dafuer
# sechs Tests (Arm eingereiht bei Flush-Zeitpunkt, Gegenprobe ohne Arm,
# erzwungene Varianten Warteschlange/Pending-Slot, Arm vor rennendem GET,
# /boundary ueberlebt den Durchgang) -- alle wurden vor dem Fix rot
# gezeigt bzw. toeten je eine Mutante an der Fix-Stelle.
#
# 84-17 (2026-10-01): acht weitere Regressionsnamen (Antwortkoerper von
# POST /boundary mit via=/boundary=/anchor=/drops=, Drain-Anker, Drop-Zaehler,
# Pop nur bis zur Marke); die Gesamtzahl der `ok:`-Zeilen steigt von 26 auf 34.
#
# 84-17 (Nachtrag, Nutzerentscheidung "Nie verwerfen, Daemon warten lassen"):
# ein volles Ring verwirft nie mehr Audio. Vier weitere Namen: der Schreiber
# wartet und nichts geht verloren (Form der Langschwanz-Messung: 80240 B frei,
# ein 81920-B-Schreibvorgang, vorher 1680 B verworfen), ein Flush gibt den
# wartenden Schreiber frei und verwirft den veralteten Rest, die Obergrenze
# (SPOTON_FAKEPULSE_WRITE_WAIT_MS) zaehlt die Verweigerung in drops=, und
# writable_size meldet genau den freien Platz. Die ok:-Zeilen steigen auf 40 (Nachtrag: writable_size meldet den freien Platz MINUS eine Reserve von 128 KiB, weil der Daemon bei writable_size > 0 immer einen ganzen Chunk schreibt).
#
# 84-20 (Q2, virtuelle Senke, Nutzerentscheidung "Ja, so uebernehmen" mit den Aenderungen des
# Zweitgutachtens): dreizehn weitere Namen `vsink: ...`. Mit SPOTON_FAKEPULSE_VSINK_MS=<T> verhaelt sich
# der Shim wie eine PulseAudio-Senke der Tiefe T: writable_size schrumpft beim Schreiben, waechst bei
# laufender (unkorkter) Uhr mit Wanduhrrate nach, ein Cork-Wechsel startet die Abflussuhr neu, ein Flush
# leert die Senke, underflow_cb und read_index/sink_usec folgen ihr (S16 zaehlt in Ausgabebytes). Die
# Harness-Uhr ist ein _Atomic-Override, die Fuelle bleibt eingefroren, solange ein Fall nichts vorstellt.
# Die ok:-Zeilen steigen auf mindestens 54.
#
# 84-22 (F-20-WRITER, Todo fake-libpulse-writer-bricht-nach-langer-pause-ab): fuenf weitere Namen `writer: ...`
# (vier vom Plan, einer aus dem Review der eigenen Aenderung). Der HTTP-Schreiber gab einen Client nach 2 s
# ohne Fortschritt als gegangen auf (`client-close: write error/disconnect`); ein Player, der ~15 s nicht liest
# (SIGSTOP, Netzaussetzer, Sync-Gruppe), verlor so seinen Strom. Jetzt: 4 s Lesepause bleibt angehaengt und
# bekommt die Zaehlerrampe lueckenlos, Flush und Takeover beenden den haengenden Schreibvorgang innerhalb eines
# Ticks ueber ihre eigenen Pfade, die Waisengrenze zaehlt Nichtfortschritt, ein nie fertig werdender Anfragekopf
# im Pending-Slot laeuft ab. Die ok:-Zeilen steigen um 5.
#
# 84-22 (Nachtrag, Nutzerentscheidung 180 s am Entscheidungs-Checkpoint 2a): ein sechster Name `writer: the orphan bound
# defaults to 180000 ms when the env is unset` pinnt die ausgelieferte Waisengrenze (define + Env-Ueberschreibung).
# Die ok:-Zeilen steigen damit um 6.
#
# 79-07 (84 WR-01): zwei weitere Namen (Teardown wartet auf einen blockierten Schreiber, Unref eines nicht aktiven
# Streams laesst flush_epoch unveraendert); die Untergrenze der ok:-Zeilen steigt um 2 auf 56.
#
# quick-261022-ca3: Ursache des CI-Flakes `reconnected client received no audio within 500ms` war die Harness-Arithmetik,
# nicht die Shim: die Lese-Helfer und sechs Warteschleifen massen die Zeit als Differenz ganzer Sekunden, die Frist eines
# Budgets unter 1000 ms feuerte also am ersten Sekundenwechsel. Jetzt zaehlen verstrichene Millisekunden; der Reconnect-Fall
# misst die Latenz vom Schreiben bis zum ersten Byte gegen 500 ms. Zwei Namen kommen hinzu (der Reconnect-Fall steht erstmals
# in der Liste, dazu die Sekundenwechsel-Probe der Helfer); die Untergrenze der ok:-Zeilen bleibt 56.
#
# 79-37 (79 D-31, Nutzerentscheidung "Ja, reparieren", 2026-10-23): die Luecken-Haltung des Shims. Nach einem
# Schreibstopp von mindestens HOLD_GAP_MS (Standard 500 ms) mit demselben Live-Client haelt der Shim die Bytes
# hinter dem Ende des alten Titels zurueck (Pop-Kappe in _ring_pop_timed), bis Controls Drain-POST die Grenze dort
# setzt oder die Haltung ausgelaufen ist. Der Namenspunkt `hold: archive natural end ...` faehrt die Archivform
# (8192-B-Schreibvorgaenge, 536848-B-Burst nach einer echten Pause von 3 s) und verlangt null Byte des naechsten
# Titels im alten Strom. Damit der Fall scheitern KANN, baut dieser Test hier die Mutante ohne die Kappe (der
# markierte Block D-31 HOLD_CAP_BEGIN/END wird aus dem Quelltext geschnitten) und laesst sie im Nur-Hold-Modus
# (FAKE_LIBPULSE_TEST_HOLD_ONLY=1) laufen: die Mutante MUSS den Fall verfehlen, der unveraenderte Harness MUSS ihn
# bestehen. Die Untergrenze der ok:-Zeilen steigt von 56 auf 64.
#
# 79-37 (Nachtrag, Task 2): zehn weitere Namen `hold: ...` fuer jeden Ausgang der Haltung (Ablauf ohne POST, Flush mit und
# ohne Arm, frischer Client, gleichmaessige Wiedergabe, POST /hold-release bei stehender Haltung und vor dem Refill,
# plain POST /boundary, HOLD_GAP_MS 0, negative 64-Bit-Uhr). Der Off-Loopback-Fall (403) steht NICHT in der Liste: ohne
# nicht-lokale IPv4-Adresse druckt er `skip:` statt `ok:`. Die Untergrenze der ok:-Zeilen steigt von 64 auf 74
# (63 + 1 + 10; der Harness druckt mit dem Off-Loopback-Fall 75).
#
# 79-47 (D-34, Nutzerentscheidung "beta.2: auch App-Uebernahme"): ein App-Spulen im Browse-Betrieb laesst den Daemon
# selbst flushen; der unarmierte Flush schloss bisher LMS' Strom, LMS las EOF und spielte den naechsten Titel. Mit
# POST /browse-keep?on=1 (Control setzt es ab 79-48) haelt ein unarmierter Flush den Client. Sechs Namen `browse: ...`:
# Flush mit Keep haelt den Client (S1), ohne Keep bzw. nach on=0 schliesst er wie bisher (S2), Drain-POST und neuer
# GET /stream beenden den alten Titel weiterhin (S3), ein armierter Flush verbraucht den Arm (S4), ein POST ohne on=
# wird mit 400 abgewiesen (S5). Die Mutante schneidet den markierten Block D-34 BROWSE_KEEP_BEGIN/END aus dem
# Quelltext (der alte unarmierte Flush-Disconnect) und laeuft im Nur-Browse-Modus (FAKE_LIBPULSE_TEST_BROWSE_ONLY=1):
# sie MUSS S1 verfehlen, der unveraenderte Harness MUSS ihn bestehen. Die Untergrenze der ok:-Zeilen steigt von 74
# auf 80.
#
# 79-50 (D-34 R2, Nutzerentscheidung "beta.2: das App-Spulen im Connect darf die Wiedergabe nicht beenden"): im Connect-Betrieb
# laesst ein App-Spulen den Daemon selbst flushen; der unarmierte Flush schloss LMS' Strom 9 ms spaeter, LMS las EOF und stoppte
# etwa 6,5 s danach (79-47 R2, R2_3). Perl erfaehrt erst 6-8 ms nach dem Flush, dass es ein Spulen war (der erste Daemon-Frame).
# Darum haelt der Shim einen unarmierten Flush-Disconnect jetzt FLUSH_DECIDE_MS lang offen (SPOTON_FAKEPULSE_FLUSH_DECIDE_MS,
# Standard 2000, 0 = kein Fenster) und haelt das Audio nach dem Flush zurueck; POST /seek-keep haelt den Client, POST /boundary
# (der Skip) oder die Frist schliesst ihn. Zwoelf Namen `connect: R2-C...` (elf Pflicht, der Off-Loopback-Fall druckt ohne
# nicht-lokale IPv4 `skip:` und steht nicht in der Liste): Keep haelt den Client (C1), Boundary schliesst sofort (C2), ohne Signal
# schliesst die Frist (C3), ein Keep nach dem Boundary wird abgewiesen (C4), ein Keep ohne Anstehendes aendert nichts (C5), Fenster 0
# ist der alte Vertrag (C6), ein stehender Schreibvorgang wird nie mittendrin abgeschnitten (C7), der Browse-Keep von 79-47 oeffnet
# kein Fenster (C8), ein wartender GET /stream ueberlebt einen Steuer-Neuankoemmling (C9, B1), ein verspaeteter /seek-arm beendet das
# Fenster (C10, W4), ein Takeover beendet es (C11, M1). Drei Mutanten laufen im Nur-Connect-Modus (FAKE_LIBPULSE_TEST_CONNECT_ONLY=1):
# der geschnittene Block D-34 R2_DEFER_BEGIN/END (sofortiger Disconnect) MUSS C1 verfehlen, der geschnittene Block R2_PROMOTE_BEGIN/END
# (das Boundary beendet das Fenster nicht) C2, und der durch die alte Zeile ersetzte Block R2_TAKEOVER_BEGIN/END C11. Die Untergrenze
# der ok:-Zeilen steigt von 80 auf 91.
#
# 79-51 (Runaway D2, .planning/debug/album-start-connect-runaway.md, E4/E5): ein Album-Start im pausierten Connect-Betrieb
# endete in "LMS ended in stop", weil ein Plant mit niemandem angeschlossen von LMS' frischem Strom geerbt wurde und diesen nach
# 0 Bytes schloss (094204 :25.328/.338 und 094408 :20.536/.550, jeweils `gen=-1 via=none ring_fill=0`). Der Shim vermerkt jetzt
# auch den Client eines begrenzten EOF als gegangen (g_departed_client_generation, beide Schliessstellen; Bloecke
# `79-51 D2_DEPART_BEGIN/END`, genau zwei) und verwirft beim Anschluss eines neuen Clients einen Waisen-Marker, der auf oder
# unter total_popped steht (Block `79-51 D2_ORPHAN_BEGIN/END`, genau einer; Log `boundary_discarded: orphan at attach`). Sieben
# Namen `runaway: D2-C...`: ein begrenztes EOF vermerkt seinen Client, der naechste Plant liest via=departed und der frische Client
# wird bedient (C1), ein Waisen-Marker auf dem Lesezeiger wird beim Anschluss verworfen (C2), D-04 bleibt (Marker ueber total_popped
# ohne Vermerk wird geerbt, C3), der Vermerk ist einmalig (C4), ein Anschluss loescht ihn (C5), nach begrenztem EOF plus Skip-Flush
# wird der Marker beim Anschluss verworfen und der naechste Titel nicht bei 8192 Bytes abgeschnitten (C6), und die Kosten ohne
# Flush sind festgeschrieben (C7: der Zwischeneintrag wird nicht mehr begrenzt). Zwei Mutanten laufen im Nur-Runaway-Modus
# (FAKE_LIBPULSE_TEST_RUNAWAY_ONLY=1): beide geschnittenen D2_DEPART-Bloecke MUESSEN C1 (die Plant-Antwort) UND C6 (der Vermerk
# selbst) verfehlen, der geschnittene D2_ORPHAN-Block C2. Die Untergrenze der ok:-Zeilen steigt von 91 auf 98.
#
# Debug-Sitzung `silent-browse-start-headers-closed` (2026-11-01, 79-63 Task 2: 2 von 5 Browse-Starts stumm, squeezelite
# `error reading headers: closed`): der Shim schloss den GET /stream des Players, bevor dessen Anfragekopf da war. Die
# Lese-Stelle der Hauptschleife nahm die poll-Bereitschaft des Sockets, den _pending_accept im selben Durchlauf aus dem
# Pending-Slot verdraengt hatte, und schloss bei read() == -1/EAGAIN. Ausgeloest live durch Controls onStream-/seek-arm, der
# ungelesen im Slot lag, waehrend der Thread wegen eines toten Clients (nach LMS-`stop`) 50 ms in _ring_pop_timed schlief, und
# durch squeezelites 0-100 ms spaeten Anfragekopf. Vier Namen `pending: P...`: ohne toten Client wird ein spaeter Kopf bedient
# (P0, Kontrolle, auch vor der Reparatur gruen), mit totem Client ueberlebt der GET den ungelesenen Arm (P1, die Live-Form), den
# Abbruch des verdraengten Sockets (P2) und einen Steuer-POST, der seine halben Kopfbytes im selben Durchlauf liest (P3). Die Faelle
# setzen ihre Verbindungen auf die steigende Flanke von g_test_pop_waiting (nur im Harness), damit die Verschraenkung jedes Mal
# dieselbe ist. Die Reparatur sind zwei markierte Bloecke in der Lese-Stelle: `SILENT-START POLLED_FD` (die Bereitschaft zaehlt
# nur fuer den Socket, den poll() gesehen hat) und `SILENT-START EAGAIN_KEEP` (EAGAIN laesst die Anfrage warten, die Regel von
# _pending_try_read). Drei Mutanten laufen im Nur-Pending-Modus (FAKE_LIBPULSE_TEST_PENDING_ONLY=1): ohne POLLED_FD MUSS P2
# fallen, ohne EAGAIN_KEEP P3, ohne beide (die alte Lese-Stelle) P1, P2 und P3, waehrend P0 gruen bleibt. Die Untergrenze der
# ok:-Zeilen steigt von 98 auf 102.
#
# Debug-Sitzung `skip-seek-arm-nach-flush` (2026-11-03, Messung lavender-UAT 09:44-09:46: jeder manuelle Skip im Browse unter
# Soloist zahlt ~3 s ohne Audio-Bytes, FLAC und PCM): Controls /seek-arm geht VOR dem WS-skip_next raus, aber der HTTP-Thread schlaeft
# bei leerem Ring und angehaengtem Client bis zu 50 ms in _ring_pop_timed und sieht seinen Backlog nicht. Soloists Flush kommt zuerst,
# ist unarmiert und raeumt unter Browse-Keep KEINEN g_flush_disconnect auf, also lief der Backlog-Durchgang von 0cb0837 nie. Der Thread
# las den Arm 8-57 ms nach dem Flush, hob g_seek_flush_armed fuer einen Flush an, der schon vorbei war, und das Drain-Tor hielt den neuen
# Titel SEEK_ARM_TTL_MS (3 s) zurueck. Der Keep-Zweig von pa_stream_flush hebt jetzt g_flush_keep_pending an und weckt den schlafenden
# Thread; dessen Schleifenkopf faehrt _flush_backlog_pass und loescht das Flag, ein dabei gelesener /seek-arm gehoert dem schon
# erfolgten Flush (Bloecke `SKIPARM KEEP_FLAG`, `SKIPARM KEEP_PASS`, `SKIPARM KEEP_CONSUME`, `SKIPARM KEEP_WINDOW`; der Anspruch des Flush
# auf einen Arm gilt nur SEEK_KEEP_ARM_WINDOW_MS = 50 ms, sonst schluckte das Flag unter einem haengenden Client-Schreibvorgang, der den
# Schleifenkopf nie erreicht, jeden spaeteren Arm). Sechs Namen `skiparm: K...`: die Kontrolle (Arm vor dem Flush gelesen, K0), die
# Live-Form (Arm ungelesen im Backlog, Thread im Leer-Ring-Warten, K1, vor der Reparatur rot: armed=1, ein einziger 16384-B-Chunk kommt an,
# der Rest wird 3 s gehalten), ein Arm NACH dem Durchgang armiert weiter den naechsten Flush (K2), ein ungelesener GET /stream geht im
# Durchgang nicht verloren (K3), und beim haengenden Schreibvorgang (Spielerpuffer voll, die Form des Testers) wird ein knapp danach
# gelesener Arm verbraucht (K4), ein 150 ms danach gelesener bleibt ein gewoehnlicher Arm (K5). Vier Mutanten laufen im Nur-Skiparm-Modus
# (FAKE_LIBPULSE_TEST_SKIPARM_ONLY=1): ohne KEEP_FLAG MUSS K1, K4 und K5 fallen, ohne KEEP_CONSUME K1 und K4, ohne KEEP_PASS (das Flag
# bleibt stehen) K2 und K3, ohne KEEP_WINDOW K5; K0 bleibt in jeder Mutante gruen (die Kontrolle ist kein Fehlerdetektor). Die Untergrenze
# der ok:-Zeilen steigt von 102 auf 108.
# 79-75 IN-01 (Fable-Review beta.5): K2b (Arm 20 ms nach dem Flush, im 50-ms-Fenster, aber nach dem Durchgang, bleibt ein gewoehnlicher
# Arm) und der fuenfte Mutant MUT_KEEP_FLAGCHECK (ein Textschnitt IM Block KEEP_CONSUME, der beide Flag-Pruefungen aus der Bedingung nimmt;
# der Produktcode bleibt ungemarkt und das gebaute libpulse.so.0 byte-gleich) MUSS K2b verfehlen. Sieben Namen, Untergrenze 109.
# 90-01 (Review der Uebernahme von PR #212, A1): die neun early-end-Zellen des Beitrags (Enden am Titelende, ff, Flush, Cork, aus, kurzer
# Strom, Env-Parse) stehen jetzt einzeln in der Liste; ein gestrichener oder umbenannter Name laesst den Test fehlschlagen. Untergrenze
# der ok:-Zeilen 120 (gezaehlt am Uebernahmestand, nicht geschaetzt).
# 96.2-01 (GH #245): eine Wiederholung derselben Anfrage vom selben LAN-Peer schneidet den laufenden /stream-Client nicht mehr ab; sie wird
# als Follower bedient (Tee der geschriebenen Chunks) und zum Client befoerdert, wenn der erste geht (D-01), jede echte Uebernahme bleibt wie
# vorher (D-02: neues g=, anderer Peer, Loopback, abgelaufenes Fenster 3000 ms, Client weg, nicht lesbare Anfragezeile, Fenster 0). Zwanzig
# Namen `dup: DUP-C1` bis `DUP-C20` (C2-C6 und C12 sind Kontrollen der unveraenderten Uebernahme; C7 HEAD, C8 Befoerderung, C9 und C10
# Follower schliesst mit dem Client, C14 Wiederholung bei haengendem Schreiben, C20 Client geht beim Grenz-Chunk). Drei Mutanten laufen im
# Nur-Dup-Modus (FAKE_LIBPULSE_TEST_DUP_ONLY=1): ohne den Block `96.2 DUP` (die Wiederholung uebernimmt wieder) MUSS C1 fallen, ohne
# `96.2 FOLLOW_CLOSE` (der Follower bleibt beim Schliessen des Clients offen) C9, ohne `96.2 FOLLOW_PROMOTE` (der Follower wird nicht
# befoerdert) C8. Die Untergrenze der ok:-Zeilen steigt von 120 auf 153 (gezaehlt am Stand dieses Plans, nicht geschaetzt). Neu ist auch
# eine Zeitpruefung des Hauptlaufs: er muss mindestens 15 s unter dem Timeout des Wrappers bleiben, damit ein langsamer Lauf nicht als
# Abbruch des Harness durch den Wrapper endet.
# 96.4-13 (GH #245, UAT-Luecke 1, D-A): eine Anfrage, deren Ziel nicht /stream ist (der WiiM fragt GET /jsonrpc.js unter Host:Port der
# Stream-URL), beendet den laufenden Strom nicht mehr; sie bekommt ein 307 auf die LMS-Adresse (Local-Adresse des Sockets, Port aus
# SPOTON_FAKEPULSE_LMS_HTTP_PORT), ohne Port ein 404. Neuer Name `dup: DUP-C31` (die WiiM-Folge), neuer Mutant MUT_OTHER (Block
# `96.4 OTHER`) MUSS C31 verfehlen. Nur-Dup-Zaehlung jetzt 31.
# 96.4-13 (D-B): die 96.2-Wiederholungsbehandlung (Verdikt dup, Follower, Fenster, Latch) und der 96.4-02-Parkplatz sind zurueckgebaut, eine
# neue /stream-Anfrage uebernimmt wieder immer (neueste gewinnt). Es bleiben die eigenstaendig begruendeten Teile: die Zeile client-request,
# die HEAD-Antwort (Block `96.4 HEAD`, Mutant MUT_HEAD faellt C7), die Haltung RR2-WR-01 (C27), die Null-Tick-Regel WR-04 (C21), die
# POLLED_FD-Regel RR3-WR-01 (C28) und Backlog 16. Achtzehn Zellen und vier Mutanten entfallen, C1/C16/C17 sind neu gefasst; der Nur-Dup-Lauf
# zaehlt 13 Zellen. Die Untergrenze der ok:-Zeilen faellt von 163 auf 150 (gezaehlt an einem vollen Lauf: 163 - 18 entfallene Zellen + 5 neue
# C31 bis C35 = 150, Hauptlauf 169 s von 240 s). Aufgabe 3 fuegt die Newcomer-Regel hinzu (ein vollstaendiger Nicht-Stream-Newcomer wird an Ort und Stelle beantwortet,
# der Belegplatz bleibt unberuehrt; Block `96.4 NEWCOMER`, Mutant MUT_NEWCOMER faellt C32) und die Zellen C32 bis C35 (C33 haengendes
# Schreiben, C34 404-Faelle, C35 Port-Parse): der Nur-Dup-Lauf zaehlt 17 Zellen.
# 96.4-15 (Fable-Review der Plaene 13 und 14, GH #245): drei Befunde im Shim. WR-01: eine Anfragezeile, die nicht parst, uebernimmt den Strom
# nur noch, wenn sie lose gelesen noch nach `<METHODE> /stream` aussieht (Block `96.4 RAW`, Mutant MUT_RAW faellt C18); jede andere bekommt ein
# 404 und der laufende Strom bleibt (C17 neu mit der Spalte raw_stream, C18 neu gefasst: drei Uebernahmen, vier 404). WR-02: ein Newcomer ohne
# Kopf neben besetztem Platz schliesst den Belegplatz nicht mehr, er wartet in einem Halter, bis sein Kopf da ist (Block `96.4 LATE`, Mutant
# MUT_LATE faellt C36). IN-05: die Traceline eines 307 oder 404 steht einmal je Ziel und Fenster (60 s), die naechste danach traegt repeats=<n>
# (Block `96.4 REQLOG`, Mutant MUT_REQLOG faellt C37; C31 zaehlt jetzt eine Zeile statt vier). Der Nur-Dup-Lauf zaehlt 19 Zellen, die
# Untergrenze der ok:-Zeilen steigt von 150 auf 152 (zwei neue Zellen C36 und C37).
# 96.4-15 Runde 2 (RR1): C38 (drei Verbindungen unterwegs: der aelteste Halter-Eintrag wird vor dem Newcomer entschieden, der juengste
# gewinnt; wirkt nur mit dem Aufruf von _late_service in _pending_accept), C37 mit einem zweiten Peer (eigene erste Zeile), neuer Mutant
# MUT_BOTH_LATE der Pending-Zellen (schneidet beide SILENT-START-Bloecke und `96.4 LATE`, P1 faellt wieder). Der Nur-Dup-Lauf zaehlt 20
# Zellen, die Untergrenze der ok:-Zeilen steigt auf 153.
# 96.4-15 Runde 3 (RR2): C39 (die Reihenfolge der Verbindungen vertauscht: der juengste Newcomer verbindet zuerst, der Kopf des Halters kommt
# waehrend seiner Kopfwartezeit; wirkt nur, wenn `_late_service` NACH der Wartezeit liest) und der Mutant MUT_HOLDER_FIRST (Block `96.4
# HOLDER_FIRST`) faellt C38 und C39. Der Nur-Dup-Lauf zaehlt 21 Zellen, die Untergrenze der ok:-Zeilen steigt auf 154.
# 96.2-03 (Review-Befunde, GH #245): fuenf weitere Namen `dup: DUP-C21` bis `DUP-C25` (C21 eine vollstaendige Wiederholung wird sofort
# klassifiziert (WR-04), C22 eine Wiederholung nach einer Uebernahme, die das haengende Schreiben beendet hat, macht sie nicht rueckgaengig
# (WR-02), C23 die dritte Anfrage schliesst die zweite nicht, zwei Follower (WR-03), C24 ein normal lesender Follower hinter kleinem
# Sendepuffer wird nicht verworfen (WR-06), C25 eine Traceline, wenn ein haengender Client einen Follower zurueckhaelt (IN-01)). Der
# Nur-Dup-Lauf zaehlt jetzt 25 Zellen. Das Wrapper-Timeout steigt von 180 auf 240 s (WR-07): der Hauptlauf braucht jetzt etwa 180 s, die
# 15-s-Regel bleibt. Die Untergrenze der ok:-Zeilen steigt von 153 auf 158 (gezaehlt an einem vollen Lauf, nicht geschaetzt).
#
# Der Test uebersetzt fake-libpulse.c mit -DFAKE_LIBPULSE_TEST in ein
# Temp-Verzeichnis (kein Build-Artefakt im Quellbaum), fuehrt den Harness
# aus und macht aus jeder `ok:`-/`FAIL:`-Zeile einen TAP-Punkt. Ohne
# C-Compiler oder ausserhalb von Linux: skip_all.

use strict;
use warnings;
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use Cwd qw(abs_path);

my $project_dir = dirname(dirname(dirname(abs_path($0))));   # t/<group>/x.t -> repo root
die "wrong project root: $project_dir" unless -f "$project_dir/Plugins/SpotOn/Plugin.pm";
my $src         = "$project_dir/Plugins/SpotOn/Bin/fake-libpulse/fake-libpulse.c";

plan skip_all => 'fake-libpulse harness is Linux-only' unless $^O eq 'linux';
die "missing $src (84-09: die, never skip)\n" unless -f $src;

my $cc;
for my $cand (grep { defined && length } ($ENV{CC}, 'gcc', 'cc')) {
    my $found = `command -v $cand 2>/dev/null`;
    chomp $found;
    if (length $found) { $cc = $found; last; }
}
plan skip_all => 'no C compiler (gcc/cc) available' unless $cc;

my $tmp = tempdir('fake-libpulse-harness-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $bin = "$tmp/fake-libpulse-test";

# Same flags as the Makefile's `fake-libpulse-test` target.
my $build = `"$cc" -O2 -Wall -Wextra -DFAKE_LIBPULSE_TEST -o "$bin" "$src" -lpthread -lm 2>&1`;
my $build_rc = $? >> 8;
is($build_rc, 0, 'harness compiles (-DFAKE_LIBPULSE_TEST)') or diag($build);
unlike($build, qr/warning:/, 'harness compiles without warnings') or diag($build);
if ($build_rc != 0) {
    done_testing();
    exit;
}

my $limit   = 240;    # Sekunden; 96.2-03 WR-07: der Hauptlauf braucht ~180 s (161 s plus die Zellen DUP-C21 bis C25), die Zeitpruefung unten haelt 15 s Abstand
# 96.2-03 WR-07: the old limit left 4 s of margin on a 161 s run (and the plan-03 cells added more); a slower CI runner would fail on time alone.
cmp_ok($limit, '>=', 240, 'wrapper timeout leaves a slower runner room: at least 240 s for a main run of about 180 s (the margin rule of 15 s stays)');
my $timeout = -x '/usr/bin/timeout' ? "/usr/bin/timeout $limit " : '';
my $t0  = time;
my $out = `$timeout"$bin" 2>&1`;
my $run_rc  = $? >> 8;
my $elapsed = time - $t0;

my @ok   = ($out =~ /^ok: (.*)$/mg);
my @fail = ($out =~ /^FAIL: (.*)$/mg);

pass("harness: $_") for @ok;
fail("harness: $_") for @fail;

is($run_rc, 0, 'harness exits 0') or diag($out);
like($out, qr/^All fake-libpulse HTTP mode tests passed$/m, 'harness reports all tests passed');
# 97.1-10 (GH #245, D-11 rank 1): four more checks, SH-1..SH-4 (flush_age_ms in the /boundary reply).
# 100-03 A4-IN-02: the floor is the counted value (159 `ok:` lines on 2026-12-18, SH-5 of 97.1-14 included), no slack.
# 98-10 D-16: three more cells (a number field needs a terminator, the raw= trace, the near-end garbage): 159 + 3 = 162.
cmp_ok(scalar(@ok), '>=', 162, 'harness ran at least the 162 known checks') or diag($out);
note("harness main run took ${elapsed}s (wrapper timeout ${limit}s)");
if ($timeout) {
    cmp_ok($elapsed, '<=', $limit - 15, 'harness main run leaves at least 15 s under the wrapper timeout')
        or diag("main run took ${elapsed}s of ${limit}s: raise the wrapper timeout deliberately, with a comment");
}

# The regression tests of this session must stay in the harness -- a
# silently deleted test would otherwise still leave "All ... passed".
for my $want (
    qr/^ok: queued seek-arm at flush time cancels the flush-disconnect/m,
    qr/^ok: unarmed flush without a queued arm still disconnects \(negative control\)/m,
    qr/^ok: seek-arm in the backlog at flush-disconnect time cancels it/m,
    qr/^ok: seek-arm in the pending at flush-disconnect time cancels it/m,
    qr/^ok: pending seek-arm survives a racing GET/m,
    qr/^ok: queued boundary at flush time survives the backlog pass/m,
    qr/^ok: seek-armed flush keeps client attached and serves only post-flush bytes/m,
    # debug connect-skip-prev-ton-bleibt (2026-09-24, decision 2A)
    qr/^ok: a boundary planted after an unarmed flush-disconnect belongs to the departed client/m,
    # 84-17 (L1 repair): POST /boundary answers with the shim's own skip/natural-end fact,
    # the drained-end placement, the drop counter and pops only up to the marker
    # 97.1-14 IN-3: a negative flush age reads none
    qr/^ok: 97\.1-14 SH-5 a stamp ahead of the clock/m,
    # 100-03 A4-IN-02: SH-1..SH-4 (flush_age_ms in the /boundary reply) by name, the floor above is the counted value
    qr/^ok: 97\.1-10 SH-1 the \/boundary reply carries the age of the last flush/m,
    qr/^ok: 97\.1-10 SH-2 with no flush since start the reply reads flush_age_ms=none/m,
    qr/^ok: 97\.1-10 SH-3 the early reply form \(anchor=early\) carries flush_age_ms too/m,
    qr/^ok: 97\.1-10 SH-4 a flush through the non-keep branch stamps the age/m,
    qr/^ok: boundary reply body carries via=live/m,
    qr/^ok: boundary reply body carries via=departed/m,
    qr/^ok: boundary reply body carries via=none/m,
    qr/^ok: live boundary anchored at the drain point/m,
    qr/^ok: live boundary without the anchor query is planted at total_pushed/m,
    qr/^ok: ring drop counter counts dropped bytes/m,
    qr/^ok: bounded EOF pops nothing past the marker/m,
    qr/^ok: bounded EOF exactly at the marker closes without a pop/m,
    # 84-17 (found live in the long-tail proof): the control endpoints are served while a client write is stalled
    qr/^ok: control POST is answered while the client write is stalled/m,
    # 84-17 (user decision: never discard, the daemon waits)
    qr/^ok: full ring: the writer waits and nothing is discarded/m,
    qr/^ok: flush releases a waiting writer and abandons the stale chunk/m,
    qr/^ok: write ceiling releases a stuck writer and counts the refusal/m,
    qr/^ok: a skip's pending flush-disconnect is answered via=departed at once/m,
    qr/^ok: writable_size reports the free space minus the reserve/m,
    qr/^ok: a daemon that stops at writable_size 0 never waits in the shim and loses nothing/m,
    # 84-20 (Q2): the virtual sink
    qr/^ok: vsink: writable_size reaches 0 after T ms written while corked/m,
    qr/^ok: vsink: a corked stream keeps writable_size at 0 while the clock runs/m,
    qr/^ok: vsink: an uncorked stream regains writable_size at the wall-clock rate/m,
    qr/^ok: vsink: uncork restarts the drain clock so a corked interval never drains/m,
    qr/^ok: vsink: flush empties the virtual sink/m,
    qr/^ok: vsink: no underflow_cb while the virtual sink holds data/m,
    qr/^ok: vsink: underflow_cb fires once when the virtual sink and the ring are empty/m,
    qr/^ok: vsink: read_index and sink_usec include the virtual sink/m,
    qr/^ok: vsink: S16 input fills the virtual sink in output bytes/m,
    qr/^ok: vsink: writable_size never exceeds the real free space minus the reserve/m,
    qr/^ok: vsink: default T applies when the env is unset/m,
    qr/^ok: vsink: T 0 keeps the 84-17 writable contract/m,
    qr/^ok: vsink: underrun edge survives push\/flush hammering with the virtual sink on/m,
    # 84-22 (F-20-WRITER): the writer no longer departs on a slow reader
    qr/^ok: writer: a client that stops reading for 4 s stays attached and gets contiguous bytes/m,
    qr/^ok: writer: a flush during a stalled write returns within one tick and closes via the flush path/m,
    qr/^ok: writer: a takeover during a stalled write is served/m,
    qr/^ok: writer: the orphan bound closes a never-reading client after the configured time/m,
    qr/^ok: writer: the orphan bound defaults to 180000 ms when the env is unset/m,
    qr/^ok: writer: a pending connection that never completes its request head is expired while a write is stalled/m,
    # 79-07 (84 WR-01): teardown waits for a blocked writer; unref of a stale stream leaves the epoch alone
    qr/^ok: pa_stream_unref returns only after a blocked writer left pa_stream_write/m,
    qr/^ok: unref of a non-active stream leaves flush_epoch unchanged/m,
    # quick-261022-ca3: the reconnect latency check and the second-boundary self-test of the read helpers
    qr/^ok: reconnect after flush-disconnect attaches and drains immediately/m,
    qr/^ok: test helpers: a sub-second read budget is measured in elapsed milliseconds across a wall-clock second boundary/m,
    # 79-37 D-31: the gap hold
    qr/^ok: hold: archive natural end leaves zero bytes of the next title in the old stream/m,
    qr/^ok: hold: without a POST the hold times out and the held bytes are served, none lost/m,
    qr/^ok: hold: an armed flush clears the hold and the kept client gets only post-flush bytes/m,
    qr/^ok: hold: an unarmed flush clears the hold and the departing client gets no byte of the next title/m,
    qr/^ok: hold: a fresh client is never held/m,
    qr/^ok: hold: steady playback never arms a hold/m,
    qr/^ok: hold: POST \/hold-release releases an active hold at once/m,
    qr/^ok: hold: POST \/hold-release before the refill suppresses the next arming/m,
    qr/^ok: hold: a plain POST \/boundary releases the hold and plants at total_pushed/m,
    qr/^ok: hold: HOLD_GAP_MS 0 turns the hold off/m,
    qr/^ok: hold: the hold arms when the monotonic clock reads negative \(32-bit wrap\)/m,
    # 79-47 D-34: browse keep
    qr/^ok: browse: with browse keep set an unarmed flush keeps the client and it gets only post-flush bytes/m,
    qr/^ok: browse: without browse keep an unarmed flush still closes the client \(never set, and after on=0\)/m,
    qr/^ok: browse: with browse keep set the drain POST \/boundary still ends the title and the gap hold applies/m,
    qr/^ok: browse: with browse keep set a new GET \/stream still supersedes the old client/m,
    qr/^ok: browse: with browse keep set an armed flush consumes the arm and keeps the client/m,
    qr/^ok: browse: a POST \/browse-keep without on=0 or on=1 is refused and changes nothing/m,
    # 79-50 D-34 R2: the connect decision window
    qr/^ok: connect: R2-C1 a keep inside the decision window keeps the client and it gets the post-flush bytes/m,
    qr/^ok: connect: R2-C2 a boundary inside the decision window closes the old client at once with no byte of the next title/m,
    qr/^ok: connect: R2-C3 with no signal the window closes the client at its deadline and withholds the next title/m,
    qr/^ok: connect: R2-C4 a keep after a boundary is refused and the client still ends/m,
    qr/^ok: connect: R2-C5 a keep with nothing pending is a no-op \(no arm, audio flows\) and a later unarmed flush still opens a window/m,
    qr/^ok: connect: R2-C6 with window 0 an unarmed flush closes at the next tick as before 79-50/m,
    qr/^ok: connect: R2-C7 a keep while a write is stalled completes the chunk in flight and then delivers the post-flush bytes/m,
    qr/^ok: connect: R2-C8 with browse keep set an unarmed flush keeps the client and opens no decision window/m,
    qr/^ok: connect: R2-C9 a \/seek-keep arriving while a GET \/stream waits in the pending slot is served in place and the GET survives/m,
    qr/^ok: connect: R2-C10 a late seek-arm consumed by the pending disconnect ends the window and the audio flows/m,
    qr/^ok: connect: R2-C11 a takeover inside the decision window ends the window: the new client gets audio and is not closed at the deadline/m,
    # 79-51 runaway D2: the departed record at a bounded close, the orphan discard at promotion
    qr/^ok: runaway: D2-C1 a bounded EOF records its client: the next plant \(nobody attached, ring empty\) reads via=departed and the fresh client is not closed at 0 bytes/m,
    qr/^ok: runaway: D2-C2 an orphan plant at or below total_popped is discarded when the next client attaches \(the fresh client is served\)/m,
    qr/^ok: runaway: D2-C3 a plant above total_popped with no departed record is still inherited/m,
    qr/^ok: runaway: D2-C4 the departed record is one-shot: a second plant with nobody attached reads via=none/m,
    qr/^ok: runaway: D2-C5 a live attach clears the departed record: a plant while the new client is attached reads via=live with its generation/m,
    qr/^ok: runaway: D2-C6 after a bounded EOF and a skip flush the next plant reads via=departed and its marker is discarded at the attach/m,
    qr/^ok: runaway: D2-C7 after a bounded EOF without a flush the next plant is discarded at the attach/m,
    # debug silent-browse-start-headers-closed (2026-11-01): a GET whose head is not there yet is never closed by the pending read
    qr/^ok: pending: P0 without a dead client a GET whose head comes 150 ms after its connect is answered \(control\)/m,
    qr/^ok: pending: P1 a GET whose head comes 150 ms after its connect survives an unread \/seek-arm in the slot while a dead client is attached/m,
    qr/^ok: pending: P2 a GET without its head yet is not closed by the hangup of the connection it replaced in the slot/m,
    qr/^ok: pending: P3 a GET with half its head survives a control POST that drains its bytes in the same tick/m,
    # debug skip-seek-arm-nach-flush (2026-11-03): a browse skip's arm read after the flush
    qr/^ok: skiparm: K0 an arm the HTTP thread read before the flush is consumed by it and the new title flows \(control\)/m,
    qr/^ok: skiparm: K1 with browse keep set an arm queued unread while the HTTP thread sleeps in the empty-ring wait is consumed by the flush that follows and the new title flows/m,
    qr/^ok: skiparm: K2 an arm that arrives after the keep flush still arms the next flush and is consumed by it/m,
    # 79-75 IN-01: an arm read inside the 50 ms window but AFTER the pass is a plain arm (a window-only mutant survived K0-K5)
    qr/^ok: skiparm: K2b an arm read 20 ms after the keep flush, inside the 50 ms window but after the backlog pass, is a plain arm for the next flush/m,
    qr/^ok: skiparm: K3 a GET \/stream queued unread at the keep flush still takes over and gets the new title/m,
    qr/^ok: skiparm: K4 during a stalled client write an arm queued before the keep flush and read by the write loop right after it is consumed by it/m,
    qr/^ok: skiparm: K5 during a stalled client write an arm read 150 ms after the keep flush is a plain arm for the next flush/m,
    # 90-01 (review of the PR #212 takeover, A1): the nine end-gap early EOF cells of the contributor's harness. A cell dropped or
    # renamed would still leave "All ... passed" and a floor met by the other cells.
    qr/^ok: early-end: a marked title end closes the old stream in the gap, the next client gets the whole next title/m,
    qr/^ok: early-end: ff=<all> empties the virtual sink at the early end, the next client gets the underflow edge at once/m,
    qr/^ok: early-end: ff=500 takes 500 ms out of the virtual sink, the rest drains as before/m,
    qr/^ok: early-end: without the mark the old stream stays open through the gap \(behaviour as before\)/m,
    qr/^ok: early-end: a seek flush after the mark voids it \(no early close in the next gap\)/m,
    qr/^ok: early-end: a corked \(paused\) stream is not ended early/m,
    qr/^ok: early-end: EARLY_END_GAP_MS 0 switches it off \(near_end=off, the stream stays open\)/m,
    qr/^ok: early-end: a stream younger than EARLY_END_MIN_STREAM_MS is not ended early \(LMS sync skipAhead guard\)/m,
    qr/^ok: early-end: SPOTON_FAKEPULSE_EARLY_END_GAP_MS parse \(env \/ default \/ invalid\)/m,
    # Fable WR-04: a mark further from the end than the sink depth (a stall) is refused
    qr/^ok: early-end: a mark further from the end than the sink depth is refused \(near_end=off reason=not_end, the stream stays open\)/m,
    # Fable recheck N-06: the not_end limit as literals and the voiding of an older mark by a refusal
    qr/^ok: early-end: the not_end limit against T 3000 is 4000 ms \(4001 refused, 4000 armed and ends the stream\)/m,
    qr/^ok: early-end: a not_end refusal voids an older mark \(armed, then refused, the stream stays open\)/m,
    # Fable WR-05: the T + 5 s freshness of the early record. (Its sibling, `POST /near-end is refused off-loopback`,
    # prints `skip:` on a host without a non-loopback IPv4 and is not listed, like the other off-loopback cells.)
    # 95-15 WR-06: the same holds for `connect top-up: POST /top-up is refused off-loopback` (skip-aware, not listed).
    qr/^ok: early-end: an early record older than T \+ 5 s is stale, the \/boundary plants as before \(anchor not early\)/m,
    # 95-15 SA-2: POST /top-up?ff= takes audio out of the virtual sink WITHOUT an early end (the Connect lead top-up)
    qr/^ok: connect top-up: ff=500 takes 500 ms out of the virtual sink and answers applied=500 asked=500/m,
    qr/^ok: connect top-up: the client stays attached \(no EOF\), every byte written afterwards arrives, no early-end state moves/m,
    qr/^ok: connect top-up: ff is bounded by what the sink holds \(the sink is empty after it, a second top-up answers applied=0\)/m,
    # 96.2 (GH #245): a repeat request from the same LAN peer keeps the running client (follower, tee, promotion)
    qr/^ok: dup: DUP-C1 a second request from the same peer for the same target takes over as before 96\.2: the old client gets EOF, the new one every byte \(D-B\) \(/m,
    qr/^ok: dup: DUP-C2 a new g= from the same peer is a takeover: the old client gets EOF, the new one the bytes \(/m,
    qr/^ok: dup: DUP-C3 the same target from another peer is a takeover \(/m,
    qr/^ok: dup: DUP-C5 the same target twice from a loopback peer is a takeover \(the LMS proxy case\) \(/m,
    qr/^ok: dup: DUP-C6 a request after the first client closed its socket is a takeover and the new client is served \(/m,
    qr/^ok: dup: DUP-C7 a HEAD from the same peer gets the header only and is closed; the running client keeps every byte without EOF \(/m,
    qr/^ok: dup: DUP-C16 trace: exactly one client-request line per request with verdict and reason \(attach, takeover, redirect\); one superseded line per takeover, none for the redirect; a takeover during a stalled write also writes exactly one line; the client-attach literal is unchanged and no follower or park line exists \(/m,
    qr/^ok: dup: DUP-C17 the classification table: every verdict\/reason pair of _classify_stream_request from synthetic inputs \(/m,
    qr/^ok: dup: DUP-C18 request line bounds: an unparsable line that still reads as \/stream is a takeover, any other unparsable line gets a 404 and the stream client keeps its connection \(/m,
    qr/^ok: dup: DUP-C21 a complete new request that arrives while audio is flowing is classified at once, not a 50 ms tick later: each of three requests is answered within 35 ms \(/m,
    qr/^ok: dup: DUP-C27 with an attached client and no audio, a request for a new title is not closed unanswered by its own second request 57 ms later: in twelve starts at different loop phases the first request always gets its header \(/m,
    qr/^ok: dup: DUP-C28 a connection that sent nothing and is reset in the slot does not take the next request with it: in twelve starts the title request always gets its header \(/m,
    # 96.4-13 (D-A, GH #245): a request that is not for the stream gets a 307 to LMS and never ends the running stream
    qr/^ok: dup: DUP-C31 the WiiM sequence \(GET \/jsonrpc\.js 140 ms after the \/stream GET, then once a second\) gets a 307 to the LMS address and never ends the running stream: the stream client keeps every byte without EOF \(D-A\) \(/m,
    qr/^ok: dup: DUP-C32 a jsonrpc request that arrives while a title request is still incomplete in the slot is answered with a 307 and does not close the title request: in six starts at different loop phases the poll gets the 307, the title request its header and bytes, and the old client EOF \(/m,
    qr/^ok: dup: DUP-C36 a poll whose head comes late does not close a title request whose head is later still: in six starts the poll gets the 307, the title request its header and bytes, and the old client EOF \(/m,
    qr/^ok: dup: DUP-C37 the trace line of a redirect is written once per target and window: the first poll of a target is always written, the next one after the window carries repeats=<n>, every poll still gets its 307; a second peer polling the same target has its own first line \(/m,
    qr/^ok: dup: DUP-C38 three connections in flight at a title start: the newest stream request keeps the stream although an older one waits in the holder: in five starts the last request gets its header, its bytes and no EOF \(/m,
    qr/^ok: dup: DUP-C39 the older request's head arrives while the newest connection waits for its own head: the newest stream request keeps the stream: in five starts the last request gets its header, its bytes and no EOF \(/m,
    qr/^ok: dup: DUP-C33 a non-stream request that arrives while the client's write is stalled is answered with a 307 and the write goes on: the stream client gets every byte with no gap and no EOF, no client is superseded \(/m,
    qr/^ok: dup: DUP-C34 without an LMS port a non-stream request gets a 404 and with a port an absolute-form target gets a 404: the running client keeps every byte without EOF \(reasons no_lms_port and bad_target\) \(/m,
    qr/^ok: dup: DUP-C35 the LMS port setting: unset -> 0 unset, 9000 -> 9000 env, 1 -> 1 env, 65535 -> 65535 env, 0 \/ 65536 \/ abc \/ 9000x \/ empty \/ ' 9000' \/ -1 -> 0 invalid \(/m,
    qr/^ok: connect top-up: an ff above NEAR_END_FF_MS_MAX is asked as the cap \(asked=10000\)/m,
    qr/^ok: connect top-up: a stream younger than EARLY_END_MIN_STREAM_MS is refused \(refused reason=young_stream\), the sink keeps its audio/m,
    qr/^ok: connect top-up: without an attached client the request is refused \(refused reason=no_client\)/m,
    qr/^ok: connect top-up: a missing, empty, non-numeric, zero or negative ff is refused \(refused reason=bad_request\), the sink is untouched/m,
    # 98-10 D-16 (95-15 IN-03, 95.1 IN-06 b): number fields need a terminator, the trace shows raw=, no blank BOUNDARY line
    qr/^ok: connect top-up: a number field needs a terminator \(ff=5abc, ff= 5, ff=\+5 are refused as bad_request; ff=5, ff=5&x=1 are applied\)/m,
    qr/^ok: connect top-up: the trace line shows the uncapped ff as raw=<n> \(ff=99999 asked=10000 raw=99999\), the reply body has no raw=, the BOUNDARY line has no blank line after it/m,
    qr/^ok: early-end: a near-end number field needs a terminator \(ms=9999x is absent so the mark arms, ff=5000x is absent so ff_ms=0, ff=5000 is read\)/m,
) {
    like($out, $want, "regression check present: $want");
}

# 79-37 D-31: the hold-cap mutant. The archive cell must be able to FAIL: cut the marked cap block out of the
# source, build that, and run it in hold-only mode -- it MUST fail the cell; the real binary MUST pass it.
{
    open(my $sfh, '<', $src) or die "cannot read $src: $!";
    my $code = do { local $/; <$sfh> };
    close $sfh;
    my $begins = () = $code =~ /D-31 HOLD_CAP_BEGIN/g;
    my $ends   = () = $code =~ /D-31 HOLD_CAP_END/g;
    my $cut    = $code;
    my $nrep   = ($cut =~ s{/\* D-31 HOLD_CAP_BEGIN \*/.*?/\* D-31 HOLD_CAP_END \*/}{}s) || 0;
    my $one    = ($begins == 1 && $ends == 1 && $nrep == 1 && $cut ne $code) ? 1 : 0;
    ok($one, '79-37 D-31: the hold-cap mutant source differs from the real source at exactly one marked block')
        or diag("begin markers=$begins end markers=$ends replaced=$nrep");

    my ($mcompiled, $mout, $mrc) = (0, '', 0);
    if ($one) {
        my $msrc = "$tmp/fake-libpulse-mutant.c";
        my $mbin = "$tmp/fake-libpulse-mutant";
        open(my $mfh, '>', $msrc) or die "cannot write $msrc: $!";
        print $mfh $cut;
        close $mfh;
        my $mbuild = `"$cc" -O2 -Wall -Wextra -DFAKE_LIBPULSE_TEST -o "$mbin" "$msrc" -lpthread -lm 2>&1`;
        $mcompiled = (($? >> 8) == 0 && -x $mbin) ? 1 : 0;
        diag($mbuild) unless $mcompiled;
        if ($mcompiled) {
            $mout = `FAKE_LIBPULSE_TEST_HOLD_ONLY=1 $timeout"$mbin" 2>&1`;
            $mrc  = $? >> 8;
        }
    }
    ok($mcompiled, '79-37 D-31: the hold-cap mutant compiles');
    ok(($mcompiled && $mrc != 0 && $mout =~ /^FAIL: hold: archive natural end/m) ? 1 : 0,
       '79-37 D-31: the hold-cap mutant fails the zero-residual cell')
        or diag("mutant exit=$mrc output:\n$mout");

    my $hout = `FAKE_LIBPULSE_TEST_HOLD_ONLY=1 $timeout"$bin" 2>&1`;
    my $hrc  = $? >> 8;
    ok(($hrc == 0 && $hout =~ /^ok: hold: archive natural end/m && $hout !~ /^FAIL: /m) ? 1 : 0,
       '79-37 D-31: the unmutated harness passes the zero-residual cell in hold-only mode')
        or diag("hold-only exit=$hrc output:\n$hout");
}

# 79-47 D-34: the browse-keep mutant. The S1 cell must be able to FAIL: cut the marked keep block out of the source
# (what is left is the old unarmed flush-disconnect), build that, and run it in browse-only mode -- it MUST fail S1;
# the real binary MUST pass every browse cell in that mode.
{
    open(my $sfh, '<', $src) or die "cannot read $src: $!";
    my $code = do { local $/; <$sfh> };
    close $sfh;
    my $begins = () = $code =~ /D-34 BROWSE_KEEP_BEGIN/g;
    my $ends   = () = $code =~ /D-34 BROWSE_KEEP_END/g;
    my $cut    = $code;
    my $nrep   = ($cut =~ s{/\* D-34 BROWSE_KEEP_BEGIN \*/.*?/\* D-34 BROWSE_KEEP_END \*/}{}s) || 0;
    my $one    = ($begins == 1 && $ends == 1 && $nrep == 1 && $cut ne $code) ? 1 : 0;
    ok($one, '79-47 D-34: the browse-keep mutant source differs from the real source at exactly one marked block')
        or diag("begin markers=$begins end markers=$ends replaced=$nrep");

    my ($mcompiled, $mout, $mrc) = (0, '', 0);
    if ($one) {
        my $msrc = "$tmp/fake-libpulse-browse-mutant.c";
        my $mbin = "$tmp/fake-libpulse-browse-mutant";
        open(my $mfh, '>', $msrc) or die "cannot write $msrc: $!";
        print $mfh $cut;
        close $mfh;
        my $mbuild = `"$cc" -O2 -Wall -Wextra -DFAKE_LIBPULSE_TEST -o "$mbin" "$msrc" -lpthread -lm 2>&1`;
        $mcompiled = (($? >> 8) == 0 && -x $mbin) ? 1 : 0;
        diag($mbuild) unless $mcompiled;
        if ($mcompiled) {
            $mout = `FAKE_LIBPULSE_TEST_BROWSE_ONLY=1 $timeout"$mbin" 2>&1`;
            $mrc  = $? >> 8;
        }
    }
    ok($mcompiled, '79-47 D-34: the browse-keep mutant compiles');
    ok(($mcompiled && $mrc != 0 && $mout =~ /^FAIL: browse: with browse keep set an unarmed flush keeps the client/m) ? 1 : 0,
       '79-47 D-34: the browse-keep mutant fails the keep cell (old unarmed flush-disconnect)')
        or diag("mutant exit=$mrc output:\n$mout");

    my $bout = `FAKE_LIBPULSE_TEST_BROWSE_ONLY=1 $timeout"$bin" 2>&1`;
    my $brc  = $? >> 8;
    my $bok  = () = $bout =~ /^ok: browse: /mg;
    ok(($brc == 0 && $bok == 6 && $bout !~ /^FAIL: /m) ? 1 : 0,
       '79-47 D-34: the unmutated harness passes all six browse cells in browse-only mode')
        or diag("browse-only exit=$brc ok=$bok output:\n$bout");
}

# 79-50 D-34 R2: the three decision-window mutants. Each cell must be able to FAIL: the marked block is cut (or, for the
# takeover, replaced by the line that was there before 79-50), the result built and run in connect-only mode -- it MUST fail
# its cell; the real binary MUST pass every connect cell in that mode. Each check also proves that the source differs from the
# real one at exactly one marked block.
{
    open(my $sfh, '<', $src) or die "cannot read $src: $!";
    my $code = do { local $/; <$sfh> };
    close $sfh;
    my $r2n = 0;
    for my $m (
        [ 'MUT_DEFER',    'R2_DEFER',    '',
          qr/^FAIL: connect: R2-C1 /m,  'the decision hold-back (an unarmed flush closes at once again)' ],
        [ 'MUT_PROMOTE',  'R2_PROMOTE',  '',
          qr/^FAIL: connect: R2-C2 /m,  'the boundary promotion (a boundary no longer ends the window)' ],
        [ 'MUT_TAKEOVER', 'R2_TAKEOVER', "if (!was_supersede && g_flush_disconnect) g_flush_disconnect = 0;\n",
          qr/^FAIL: connect: R2-C11 /m, 'the takeover clear (the window outlives a takeover and closes the new client)' ],
    ) {
        my ($label, $tag, $repl, $want, $what) = @$m;
        my $begins = () = $code =~ /D-34 ${tag}_BEGIN/g;
        my $ends   = () = $code =~ /D-34 ${tag}_END/g;
        my $cut    = $code;
        my $nrep   = ($cut =~ s{/\* D-34 ${tag}_BEGIN \*/.*?/\* D-34 ${tag}_END \*/}{$repl}s) || 0;
        my $one    = ($begins == 1 && $ends == 1 && $nrep == 1 && $cut ne $code) ? 1 : 0;
        ok($one, "79-50 D-34 R2: the $label mutant source differs from the real source at exactly one marked block")
            or diag("begin markers=$begins end markers=$ends replaced=$nrep");

        my ($mcompiled, $mout, $mrc) = (0, '', 0);
        if ($one) {
            $r2n++;
            my $msrc = "$tmp/fake-libpulse-r2-mutant-$r2n.c";
            my $mbin = "$tmp/fake-libpulse-r2-mutant-$r2n";
            open(my $mfh, '>', $msrc) or die "cannot write $msrc: $!";
            print $mfh $cut;
            close $mfh;
            my $mbuild = `"$cc" -O2 -Wall -Wextra -DFAKE_LIBPULSE_TEST -o "$mbin" "$msrc" -lpthread -lm 2>&1`;
            $mcompiled = (($? >> 8) == 0 && -x $mbin) ? 1 : 0;
            diag($mbuild) unless $mcompiled;
            if ($mcompiled) {
                $mout = `FAKE_LIBPULSE_TEST_CONNECT_ONLY=1 $timeout"$mbin" 2>&1`;
                $mrc  = $? >> 8;
            }
        }
        ok($mcompiled, "79-50 D-34 R2: the $label mutant compiles");
        ok(($mcompiled && $mrc != 0 && $mout =~ $want) ? 1 : 0,
           "79-50 D-34 R2: the $label mutant fails its cell: $what")
            or diag("mutant exit=$mrc output:\n$mout");
    }

    my $cout = `FAKE_LIBPULSE_TEST_CONNECT_ONLY=1 $timeout"$bin" 2>&1`;
    my $crc  = $? >> 8;
    my $cok  = () = $cout =~ /^ok: connect: R2-C\d+ /mg;
    ok(($crc == 0 && $cok == 11 && $cout !~ /^FAIL: /m) ? 1 : 0,
       '79-50 D-34 R2: the unmutated harness passes all eleven connect cells in connect-only mode')
        or diag("connect-only exit=$crc ok=$cok output:\n$cout");
}

# 96.4-09 (IN-01, Fable review): the takeover mutant must still be caught when the test or the machine stalls between the flush and the
# attach (a loaded full-suite run). The cell used a 1000 ms window and a 120 ms attach: a stall of about 880 ms let the window close the
# old client first, the mutant's line then behaved like the real block, and the mutant exited 0. The hook FAKE_LIBPULSE_TEST_C11_STALL_MS
# (test code only) adds that stall; the mutant MUST fail R2-C11 with a 1100 ms stall, the real binary MUST pass it.
{
    open(my $sfh, '<', $src) or die "cannot read $src: $!";
    my $code = do { local $/; <$sfh> };
    close $sfh;
    my $cut  = $code;
    my $nrep = ($cut =~ s{/\* D-34 R2_TAKEOVER_BEGIN \*/.*?/\* D-34 R2_TAKEOVER_END \*/}{if (!was_supersede && g_flush_disconnect) g_flush_disconnect = 0;\n}s) || 0;
    is($nrep, 1, '96.4-09 IN-01: the takeover mutant source differs at exactly the marked block');
    my ($mcompiled, $mout, $mrc) = (0, '', 0);
    if ($nrep == 1) {
        my $msrc = "$tmp/fake-libpulse-c11-stall-mutant.c";
        my $mbin = "$tmp/fake-libpulse-c11-stall-mutant";
        open(my $mfh, '>', $msrc) or die "cannot write $msrc: $!";
        print $mfh $cut;
        close $mfh;
        my $mbuild = `"$cc" -O2 -Wall -Wextra -DFAKE_LIBPULSE_TEST -o "$mbin" "$msrc" -lpthread -lm 2>&1`;
        $mcompiled = (($? >> 8) == 0 && -x $mbin) ? 1 : 0;
        diag($mbuild) unless $mcompiled;
        if ($mcompiled) {
            $mout = `FAKE_LIBPULSE_TEST_C11_STALL_MS=1100 FAKE_LIBPULSE_TEST_CONNECT_ONLY=1 $timeout"$mbin" 2>&1`;
            $mrc  = $? >> 8;
        }
    }
    ok($mcompiled, '96.4-09 IN-01: the takeover mutant (with the stall hook) compiles');
    ok(($mcompiled && $mrc != 0 && $mout =~ /^FAIL: connect: R2-C11 /m) ? 1 : 0,
       '96.4-09 IN-01: the takeover mutant still fails R2-C11 when the attach lands 1100 ms late')
        or diag("mutant exit=$mrc output:\n$mout");

    my $sout = `FAKE_LIBPULSE_TEST_C11_STALL_MS=1100 FAKE_LIBPULSE_TEST_CONNECT_ONLY=1 $timeout"$bin" 2>&1`;
    my $src_rc = $? >> 8;
    ok(($src_rc == 0 && $sout =~ /^ok: connect: R2-C11 /m && $sout !~ /^FAIL: /m) ? 1 : 0,
       '96.4-09 IN-01: the real binary passes every connect cell with the same 1100 ms stall')
        or diag("stalled connect-only exit=$src_rc output:\n$sout");
}

# 96.4-02 (D-15, 96.2-REVIEW WR-03): the stream socket's listen backlog is 16 (a burst of connects waits in the kernel queue instead of
# a dropped SYN and its one second retry), and the loop still takes ONE connection per pass: the accept block holds a single
# _pending_accept call, guarded by the hold. A backlog of one must not come back.
{
    open(my $pfh, '<', $src) or die "cannot read $src: $!";
    my $psrc = do { local $/; <$pfh> };
    close $pfh;
    my $l16 = () = $psrc =~ /listen\(fd, 16\)/g;
    is($l16, 1, '96.4 D-15 the stream socket listens with backlog 16 (listen(fd, 16), once)');
    unlike($psrc, qr/listen\(fd, 1\)/, '96.4 D-15 no listen backlog of one remains');
    my $acc = () = $psrc =~ /_pending_accept\(&pending, client_fd, "preempt"\)/g;
    is($acc, 1, '96.4 D-15 the loop accepts through one _pending_accept call per pass (the accept block stays single)');
    like($psrc, qr/if \(!hold_newcomer\) \{\s*_pending_accept\(&pending, client_fd, "preempt"\);\s*\}/,
         '96.4 D-15 that one accept sits under the hold (a taken slot keeps the newcomer in the backlog)');
}

# 96.4-13 (D-A, D-B, GH #245): the stream-server mutants, in dup-only mode (FAKE_LIBPULSE_TEST_DUP_ONLY=1). Each cuts one marked block:
# `96.4 HEAD` (a HEAD takes the stream over and gets audio) MUST fail C7, `96.4 OTHER` (a request that is not for the stream takes it over
# again) MUST fail C31, `96.4 NEWCOMER` (a poll closes a title request whose head is still on its way) MUST fail C32. The unmutated binary
# MUST pass all 21 dup cells in that mode (96.4-15: `96.4 RAW` MUST fail C18, `96.4 LATE` C36, `96.4 REQLOG` C37). Each check also proves that the source differs from the real one at exactly one marked block.
{
    open(my $sfh, '<', $src) or die "cannot read $src: $!";
    my $code = do { local $/; <$sfh> };
    close $sfh;
    my $dn = 0;
    for my $m (
        [ 'MUT_HEAD',           'HEAD',           qr/^FAIL: dup: DUP-C7 /m, 'the HEAD answer (a HEAD takes the stream over and gets audio)', '96\.4' ],
        [ 'MUT_OTHER',          'OTHER',          qr/^FAIL: dup: DUP-C31 /m, 'the answer to a non-stream request (a poll takes the stream over again)', '96\.4' ],
        [ 'MUT_NEWCOMER',       'NEWCOMER',       qr/^FAIL: dup: DUP-C32 /m, 'the newcomer rule (a poll closes a pending title request again)', '96\.4' ],
        [ 'MUT_RAW',            'RAW',            qr/^FAIL: dup: DUP-C18 /m, 'the loose read of an unparsable line (a long image URL takes the stream over again)', '96\.4' ],
        [ 'MUT_LATE',           'LATE',           qr/^FAIL: dup: DUP-C36 /m, 'the holder for a newcomer without a head (a late-head poll closes a pending title request again)', '96\.4' ],
        [ 'MUT_REQLOG',         'REQLOG',         qr/^FAIL: dup: DUP-C37 /m, 'the trace limit (every poll writes a line again)', '96\.4' ],
        [ 'MUT_HOLDER_FIRST',   'HOLDER_FIRST',   qr/\A(?=.*^FAIL: dup: DUP-C38 )(?=.*^FAIL: dup: DUP-C39 )/ms, 'the holder read before a newcomer is classified (an older request takes the stream from the newest again; both C38 and C39 fail, 100-03 A4-IN-03)', '96\.4' ],
    ) {
        my ($label, $tag, $want, $what, $pfx) = @$m;
        $pfx //= '96\.2';                      # 96.4-02: each row carries its own marker prefix (the phase that wrote the block)
        (my $ph = $pfx) =~ s/\\//g;               # '96\.4' -> '96.4' for the test names
        my $begins = () = $code =~ /${pfx} ${tag}_BEGIN/g;
        my $ends   = () = $code =~ /${pfx} ${tag}_END/g;
        my $cut    = $code;
        my $nrep   = ($cut =~ s{/\* ${pfx} ${tag}_BEGIN \*/.*?/\* ${pfx} ${tag}_END \*/}{}s) || 0;
        my $one    = ($begins == 1 && $ends == 1 && $nrep == 1 && $cut ne $code) ? 1 : 0;
        ok($one, "$ph dup: the $label mutant source differs from the real source at exactly one marked block")
            or diag("begin markers=$begins end markers=$ends replaced=$nrep");

        my ($mcompiled, $mout, $mrc) = (0, '', 0);
        if ($one) {
            $dn++;
            my $msrc = "$tmp/fake-libpulse-dup-mutant-$dn.c";
            my $mbin = "$tmp/fake-libpulse-dup-mutant-$dn";
            open(my $mfh, '>', $msrc) or die "cannot write $msrc: $!";
            print $mfh $cut;
            close $mfh;
            my $mbuild = `"$cc" -O2 -Wall -Wextra -DFAKE_LIBPULSE_TEST -o "$mbin" "$msrc" -lpthread -lm 2>&1`;
            $mcompiled = (($? >> 8) == 0 && -x $mbin) ? 1 : 0;
            diag($mbuild) unless $mcompiled;
            if ($mcompiled) {
                $mout = `FAKE_LIBPULSE_TEST_DUP_ONLY=1 $timeout"$mbin" 2>&1`;
                $mrc  = $? >> 8;
            }
        }
        ok($mcompiled, "$ph dup: the $label mutant compiles");
        ok(($mcompiled && $mrc != 0 && $mout =~ $want) ? 1 : 0,
           "$ph dup: the $label mutant fails its cell: $what")
            or diag("mutant exit=$mrc output:\n$mout");
    }

    my $dout = `FAKE_LIBPULSE_TEST_DUP_ONLY=1 $timeout"$bin" 2>&1`;
    my $drc  = $? >> 8;
    my $dok  = () = $dout =~ /^ok: dup: DUP-C\d+ /mg;
    ok(($drc == 0 && $dok == 21 && $dout !~ /^FAIL: /m) ? 1 : 0,
       '96.4-15 dup: the unmutated harness passes all 21 dup cells in dup-only mode')
        or diag("dup-only exit=$drc ok=$dok output:\n$dout");
}

# 79-51 runaway D2: the two shim mutants. MUT_D2_DEPART cuts BOTH `79-51 D2_DEPART` blocks (a bounded EOF no longer records its
# client): in runaway-only mode it MUST fail C1 (the plant reads via=none) AND C6 (the record's own effect: the next title is bounded at
# the marker again). MUT_D2_ORPHAN cuts the one `79-51 D2_ORPHAN` block (the orphan marker is inherited again): it MUST fail C2. The
# unmutated binary MUST pass all seven runaway cells in that mode. Each check also proves the source differs from the real one at
# exactly the expected number of marked blocks.
{
    open(my $sfh, '<', $src) or die "cannot read $src: $!";
    my $code = do { local $/; <$sfh> };
    close $sfh;
    my $r51n = 0;
    for my $m (
        [ 'MUT_D2_DEPART', 'D2_DEPART', 2, [ qr/^FAIL: runaway: D2-C1 /m, qr/^FAIL: runaway: D2-C6 /m ],
          'the departed record at both bounded-EOF closes (the next plant reads via=none and is inherited again)' ],
        [ 'MUT_D2_ORPHAN', 'D2_ORPHAN', 1, [ qr/^FAIL: runaway: D2-C2 /m ],
          'the orphan discard at the attach (the fresh client is closed at 0 bytes again)' ],
    ) {
        my ($label, $tag, $want_n, $wants, $what) = @$m;
        my $begins = () = $code =~ /79-51 ${tag}_BEGIN/g;
        my $ends   = () = $code =~ /79-51 ${tag}_END/g;
        my $cut    = $code;
        my $nrep   = ($cut =~ s{/\* 79-51 ${tag}_BEGIN \*/.*?/\* 79-51 ${tag}_END \*/}{}sg) || 0;
        my $one    = ($begins == $want_n && $ends == $want_n && $nrep == $want_n && $cut ne $code) ? 1 : 0;
        ok($one, "79-51 runaway D2: the $label mutant source differs from the real source at exactly $want_n marked block(s)")
            or diag("begin markers=$begins end markers=$ends replaced=$nrep (want $want_n)");

        my ($mcompiled, $mout, $mrc) = (0, '', 0);
        if ($one) {
            $r51n++;
            my $msrc = "$tmp/fake-libpulse-r51-mutant-$r51n.c";
            my $mbin = "$tmp/fake-libpulse-r51-mutant-$r51n";
            open(my $mfh, '>', $msrc) or die "cannot write $msrc: $!";
            print $mfh $cut;
            close $mfh;
            my $mbuild = `"$cc" -O2 -Wall -Wextra -DFAKE_LIBPULSE_TEST -o "$mbin" "$msrc" -lpthread -lm 2>&1`;
            $mcompiled = (($? >> 8) == 0 && -x $mbin) ? 1 : 0;
            diag($mbuild) unless $mcompiled;
            if ($mcompiled) {
                $mout = `FAKE_LIBPULSE_TEST_RUNAWAY_ONLY=1 $timeout"$mbin" 2>&1`;
                $mrc  = $? >> 8;
            }
        }
        ok($mcompiled, "79-51 runaway D2: the $label mutant compiles");
        my $all = ($mcompiled && $mrc != 0 && !grep { $mout !~ $_ } @$wants) ? 1 : 0;
        ok($all, "79-51 runaway D2: the $label mutant fails its cell(s): $what")
            or diag("mutant exit=$mrc output:\n$mout");
    }

    my $rout = `FAKE_LIBPULSE_TEST_RUNAWAY_ONLY=1 $timeout"$bin" 2>&1`;
    my $rrc  = $? >> 8;
    my $rok  = () = $rout =~ /^ok: runaway: D2-C\d+ /mg;
    ok(($rrc == 0 && $rok == 7 && $rout !~ /^FAIL: /m) ? 1 : 0,
       '79-51 runaway D2: the unmutated harness passes all seven runaway cells in runaway-only mode')
        or diag("runaway-only exit=$rrc ok=$rok output:\n$rout");
}

# debug silent-browse-start-headers-closed: the pending-read mutants, in pending-only mode
# (FAKE_LIBPULSE_TEST_PENDING_ONLY=1). MUT_POLLED_FD cuts the one `SILENT-START POLLED_FD` block (the replaced
# occupant's readiness is used again): it MUST fail P2. MUT_EAGAIN_KEEP cuts the one `SILENT-START EAGAIN_KEEP` block
# (EAGAIN closes again): it MUST fail P3. MUT_BOTH cuts both, the pre-fix read: it MUST fail P2 and P3 and keep P0 and P1 green. MUT_BOTH_LATE (96.4-15 RR1-IN-03) cuts both and `96.4 LATE`: it MUST fail P1, P2 and P3 and keep P0.
# 96.4-15 (WR-02): P1 used to fail here, too. A late-head GET accepted next to an occupant now waits in the holder (`96.4 LATE`) and
# is promoted at the loop top, before the poll set is built, so the replaced-occupant readiness of the pre-fix read can no longer reach it
# in P1's sequence (measured: baseline dc6c7b57 fails P1 under both cuts in 3 of 3 runs, this source passes it in 3 of 3). P1 stays a cell
# of the real binary and now also pins that the holder keeps it green. (The controls are not defect detectors). The unmutated binary MUST pass all four pending cells in that mode.
{
    open(my $sfh, '<', $src) or die "cannot read $src: $!";
    my $code = do { local $/; <$sfh> };
    close $sfh;
    my $pn = 0;
    for my $m (
        [ 'MUT_POLLED_FD',   [ 'POLLED_FD' ],                [ qr/^FAIL: pending: P2 /m ], [],
          'the readiness of the replaced occupant (the GET is closed by its hangup)' ],
        [ 'MUT_EAGAIN_KEEP', [ 'EAGAIN_KEEP' ],              [ qr/^FAIL: pending: P3 /m ], [],
          'the EAGAIN keep (the GET is closed when its bytes were read in the same tick)' ],
        [ 'MUT_BOTH',        [ 'POLLED_FD', 'EAGAIN_KEEP' ], [ qr/^FAIL: pending: P2 /m, qr/^FAIL: pending: P3 /m ],
          [ qr/^ok: pending: P0 /m, qr/^ok: pending: P1 /m ],
          'the pre-fix pending read (the live silent start; the controls P0 and P1 stay green)' ],
        # 96.4-15 (RR1-IN-03): P1 is held by two layers. With the holder (`96.4 LATE`) cut as well the pre-fix read fails P1 again.
        [ 'MUT_BOTH_LATE',   [ 'POLLED_FD', 'EAGAIN_KEEP', '96.4 LATE' ], [ qr/^FAIL: pending: P1 /m, qr/^FAIL: pending: P2 /m, qr/^FAIL: pending: P3 /m ],
          [ qr/^ok: pending: P0 /m ],
          'the pre-fix pending read without the holder (the live silent start comes back in P1 too; the control P0 stays green)' ],
    ) {
        my ($label, $tags, $wants, $keeps, $what) = @$m;
        my $cut  = $code;
        my $nrep = 0;
        my $one  = 1;
        for my $tag (@$tags) {
            # a bare name is a `SILENT-START` block; a name with a space ('96.4 LATE') is the whole marker prefix
            my $mk     = quotemeta($tag =~ /\s/ ? $tag : "SILENT-START $tag");
            my $begins = () = $code =~ /${mk}_BEGIN/g;
            my $ends   = () = $code =~ /${mk}_END/g;
            my $n      = ($cut =~ s{/\* ${mk}_BEGIN \*/.*?/\* ${mk}_END \*/}{}s) || 0;
            $nrep += $n;
            $one = 0 unless $begins == 1 && $ends == 1 && $n == 1;
        }
        $one = 0 if $cut eq $code;
        my $want_n = scalar(@$tags);
        ok($one, "silent start: the $label mutant source differs from the real source at exactly $want_n marked block(s)")
            or diag("replaced=$nrep (want $want_n, one BEGIN/END pair each)");

        my ($mcompiled, $mout, $mrc) = (0, '', 0);
        if ($one) {
            $pn++;
            my $msrc = "$tmp/fake-libpulse-pending-mutant-$pn.c";
            my $mbin = "$tmp/fake-libpulse-pending-mutant-$pn";
            open(my $mfh, '>', $msrc) or die "cannot write $msrc: $!";
            print $mfh $cut;
            close $mfh;
            my $mbuild = `"$cc" -O2 -Wall -Wextra -DFAKE_LIBPULSE_TEST -o "$mbin" "$msrc" -lpthread -lm 2>&1`;
            $mcompiled = (($? >> 8) == 0 && -x $mbin) ? 1 : 0;
            diag($mbuild) unless $mcompiled;
            if ($mcompiled) {
                $mout = `FAKE_LIBPULSE_TEST_PENDING_ONLY=1 $timeout"$mbin" 2>&1`;
                $mrc  = $? >> 8;
            }
        }
        ok($mcompiled, "silent start: the $label mutant compiles");
        my $all = ($mcompiled && $mrc != 0 && !(grep { $mout !~ $_ } @$wants) && !(grep { $mout !~ $_ } @$keeps)) ? 1 : 0;
        ok($all, "silent start: the $label mutant fails its cell(s): $what")
            or diag("mutant exit=$mrc output:\n$mout");
    }

    my $pout = `FAKE_LIBPULSE_TEST_PENDING_ONLY=1 $timeout"$bin" 2>&1`;
    my $prc  = $? >> 8;
    my $pok  = () = $pout =~ /^ok: pending: P\d /mg;
    ok(($prc == 0 && $pok == 4 && $pout !~ /^FAIL: /m) ? 1 : 0,
       'silent start: the unmutated harness passes all four pending cells in pending-only mode')
        or diag("pending-only exit=$prc ok=$pok output:\n$pout");
}

# debug skip-seek-arm-nach-flush: the four keep-flush mutants, in skiparm-only mode (FAKE_LIBPULSE_TEST_SKIPARM_ONLY=1). Each cuts one marked
# `SKIPARM <tag>` block: KEEP_FLAG (the keep flush raises no flag and wakes nobody) MUST fail K1, K4 and K5; KEEP_CONSUME (the queued arm is
# read as a plain arm again) K1 and K4; KEEP_PASS (the flag is never cleared) K2 and K3; KEEP_WINDOW (the claim never expires) K5. K0, the
# control, MUST stay green in every mutant, and the cells named in `keeps` are the ones the cut must NOT touch. The unmutated binary MUST pass
# all six cells in that mode.
{
    open(my $sfh, '<', $src) or die "cannot read $src: $!";
    my $code = do { local $/; <$sfh> };
    close $sfh;
    my $kn = 0;
    for my $m (
        [ 'MUT_KEEP_FLAG',    'KEEP_FLAG',    [ qr/^FAIL: skiparm: K1 /m, qr/^FAIL: skiparm: K4 /m, qr/^FAIL: skiparm: K5 /m ],
          [ qr/^ok: skiparm: K0 /m ],
          'the flag and the wake of the keep flush (the live skip: the arm is read after the flush and arms the next one)' ],
        [ 'MUT_KEEP_CONSUME', 'KEEP_CONSUME', [ qr/^FAIL: skiparm: K1 /m, qr/^FAIL: skiparm: K4 /m ],
          [ qr/^ok: skiparm: K0 /m, qr/^ok: skiparm: K5 /m ],
          'the consumption of the queued arm (it is read as a plain arm and holds the new title)' ],
        [ 'MUT_KEEP_PASS',    'KEEP_PASS',    [ qr/^FAIL: skiparm: K2 /m, qr/^FAIL: skiparm: K3 /m ],
          [ qr/^ok: skiparm: K0 /m, qr/^ok: skiparm: K1 /m ],
          'the backlog pass that clears the flag (a stale flag stands and the empty-ring wait is skipped for good)' ],
        [ 'MUT_KEEP_WINDOW',  'KEEP_WINDOW',  [ qr/^FAIL: skiparm: K5 /m ],
          [ qr/^ok: skiparm: K0 /m, qr/^ok: skiparm: K1 /m, qr/^ok: skiparm: K4 /m ],
          'the 50 ms claim window (a stalled write swallows every later arm)' ],
        # 79-75 IN-01: the window alone, without the flag. The cut is a text replacement INSIDE the KEEP_CONSUME block (the
        # product source stays unmarked and byte-identical to the shipped shim): the two flag tests leave the condition.
        [ 'MUT_KEEP_FLAGCHECK', 'KEEP_CONSUME', [ qr/^FAIL: skiparm: K2b /m ],
          [ qr/^ok: skiparm: K0 /m, qr/^ok: skiparm: K1 /m, qr/^ok: skiparm: K2 /m, qr/^ok: skiparm: K4 /m, qr/^ok: skiparm: K5 /m ],
          'the flag test of the claim (an arm read in the window after the pass is swallowed although the flag is long cleared)',
          sub { my ($c) = @_; my $n = ($c =~ s{(client_fd >= 0 && keep_in_window)\s*&& atomic_load\(&g_flush_keep_pending\)\s*&& atomic_exchange\(&g_flush_keep_pending, 0\)\)}{$1)}); return ($n == 1) ? $c : undef; } ],
    ) {
        my ($label, $tag, $wants, $keeps, $what, $textcut) = @$m;
        my $begins = () = $code =~ /SKIPARM ${tag}_BEGIN/g;
        my $ends   = () = $code =~ /SKIPARM ${tag}_END/g;
        my $cut    = $code;
        my $nrep   = $textcut ? 0 : (($cut =~ s{/\* SKIPARM ${tag}_BEGIN \*/.*?/\* SKIPARM ${tag}_END \*/}{}s) || 0);
        if ($textcut) {
            my $t = $textcut->($code);
            ($cut, $nrep) = defined $t ? ($t, 1) : ($code, 0);
        }
        my $one    = ($begins == 1 && $ends == 1 && $nrep == 1 && $cut ne $code) ? 1 : 0;
        ok($one, "skip arm: the $label mutant source differs from the real source at exactly one marked block")
            or diag("begin markers=$begins end markers=$ends replaced=$nrep");

        my ($mcompiled, $mout, $mrc) = (0, '', 0);
        my $mbin = '';
        if ($one) {
            $kn++;
            my $msrc = "$tmp/fake-libpulse-skiparm-mutant-$kn.c";
            $mbin = "$tmp/fake-libpulse-skiparm-mutant-$kn";
            open(my $mfh, '>', $msrc) or die "cannot write $msrc: $!";
            print $mfh $cut;
            close $mfh;
            my $mbuild = `"$cc" -O2 -Wall -Wextra -DFAKE_LIBPULSE_TEST -o "$mbin" "$msrc" -lpthread -lm 2>&1`;
            $mcompiled = (($? >> 8) == 0 && -x $mbin) ? 1 : 0;
            diag($mbuild) unless $mcompiled;
            if ($mcompiled) {
                $mout = `FAKE_LIBPULSE_TEST_SKIPARM_ONLY=1 $timeout"$mbin" 2>&1`;
                $mrc  = $? >> 8;
            }
        }
        ok($mcompiled, "skip arm: the $label mutant compiles");
        my $all = ($mcompiled && $mrc != 0 && !(grep { $mout !~ $_ } @$wants) && !(grep { $mout !~ $_ } @$keeps)) ? 1 : 0;
        ok($all, "skip arm: the $label mutant fails its cell(s): $what")
            or diag("mutant exit=$mrc output:\n$mout");

        # 79-75 WR-R2-01: K4 is the cell that detects the two mutants that remove the flag or the consumption of the claim in the
        # stalled-write shape. Its verdict must not depend on who wins a microsecond race. K4 sends the arm's head without its
        # terminating blank line before the flush, so the HTTP thread (woken by the connect itself) can only accept and read a
        # partial head. The hook FAKE_LIBPULSE_TEST_K4_DELAY_US adds 5 ms between that POST and the flush: this guards that the split
        # head stays in place (with a complete head the thread serves the arm before the flush and both mutants pass K4).
        # The mutants MUST still fail K4.
        if ($mcompiled && ($label eq 'MUT_KEEP_FLAG' || $label eq 'MUT_KEEP_CONSUME')) {
            my $dout = `FAKE_LIBPULSE_TEST_K4_DELAY_US=5000 FAKE_LIBPULSE_TEST_SKIPARM_ONLY=1 $timeout"$mbin" 2>&1`;
            ok(($dout =~ /^FAIL: skiparm: K4 /m) ? 1 : 0,
               "skip arm: the $label mutant is still caught by K4 when the accept and the partial read land 5 ms before the flush (guards the split head)")
                or diag("forced-race mutant output:\n$dout");
            # 79-75 IN-R3-01: the FAIL line of the exhausted attempts shows the client that WAS attached when it was judged
            ok(($dout =~ /^FAIL: skiparm: K4 .*attached=1 /m) ? 1 : 0,
               "skip arm: the $label mutant's K4 FAIL line reports the attached client of the last attempt")
                or diag("forced-race mutant output:\n$dout");
        }
    }

    # 79-75 WR-R2-01: the REAL build under the forced interleavings. (1) The accept and the partial read 5 ms before the flush: K4
    # stays ok. (2) The first attempt's reply lands 80 ms after the flush, outside the 50 ms claim window: K4 must retry and be ok
    # (attempts=2, or 3 or 4 when a later attempt's own tick is late too: the cell asserts "retried and ok", WR-R3-01; the cap is four so
    # that the forced-late cells keep one attempt of slack, ORCH-R4-01).
    my $dly = `FAKE_LIBPULSE_TEST_K4_DELAY_US=5000 FAKE_LIBPULSE_TEST_SKIPARM_ONLY=1 $timeout"$bin" 2>&1`;
    ok(($dly =~ /^ok: skiparm: K4 /m && $dly !~ /^FAIL: /m) ? 1 : 0, 'skip arm: the real build passes K4 when the accept and the partial read land 5 ms before the flush (guards the split head)')
        or diag($dly);
    my $late = `FAKE_LIBPULSE_TEST_K4_LATE_FIRST=1 FAKE_LIBPULSE_TEST_SKIPARM_ONLY=1 $timeout"$bin" 2>&1`;
    ok(($late =~ /^ok: skiparm: K4 .*attempts=[234] read_after_flush_ms=/m && $late !~ /^FAIL: /m) ? 1 : 0, 'skip arm: the real build passes K4 on a retry when the first reply lands outside the 50 ms window (late read forced)')
        or diag($late);

    # 79-75 WR-R3-01: the runner face again, now on the second attempt too: LATE_FIRST=2 holds the terminator of attempts 1 and 2,
    # so the judged attempt is the third. K4 must still be ok.
    my $late2 = `FAKE_LIBPULSE_TEST_K4_LATE_FIRST=2 FAKE_LIBPULSE_TEST_SKIPARM_ONLY=1 $timeout"$bin" 2>&1`;
    ok(($late2 =~ /^ok: skiparm: K4 .*attempts=[34] read_after_flush_ms=/m && $late2 !~ /^FAIL: /m) ? 1 : 0,
       'skip arm: the real build passes K4 when the first two replies land outside the 50 ms window (a later attempt judged)')
        or diag($late2);

    my $kout = `FAKE_LIBPULSE_TEST_SKIPARM_ONLY=1 $timeout"$bin" 2>&1`;
    my $krc  = $? >> 8;
    my $kok  = () = $kout =~ /^ok: skiparm: K\d\w* /mg;
    ok(($krc == 0 && $kok == 7 && $kout !~ /^FAIL: /m) ? 1 : 0,
       'skip arm: the unmutated harness passes all seven skiparm cells (K0-K5 and K2b) in skiparm-only mode')
        or diag("skiparm-only exit=$krc ok=$kok output:\n$kout");
}

done_testing();
