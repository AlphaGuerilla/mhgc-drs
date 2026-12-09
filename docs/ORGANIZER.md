# MHGC DRS – organiser guide

The server delivers the script to every player through the welcome message (MOTD). Nothing is installed on the server or on players' PCs. Players need Custom Shaders Patch 0.2.5 or newer (tested target: 0.2.11).

## Set up
1. Build the MOTD text: `python3 tools/motd.py --url <script URL> --out motd.txt` (add `--set key=value` for options below). `dist/motd_race.txt` is ready for the default rules.
2. Paste the whole file into the server's welcome message (Assetto Hosting: Server → Players → Messages → MOTD) and save. Keep the tabs before `$CSP0:`: copy from the file, not from a chat window.
3. Restart the server; it reads the MOTD when it starts.
4. Check: `python3 tools/motd.py --decode motd.txt` shows the options inside.

Local test instead: Content Manager → Server → preset → welcome message, the same text.

## Options (`[SCRIPT_MHGC_DRS]` keys)
| Key | Default | Meaning |
|---|---|---|
| gapS | 1.0 | right when less than this many seconds behind the car ahead at the detection point |
| startAfterLaps | 2 | race: DRS enabled once the leader has completed this many laps |
| lappedCounts | 1 | a lapped car counts as the car ahead |
| freeInPractice, freeInQuali | 1 | free DRS use in the zones |
| disabled | 0 | DRS off for the whole event (rain etc.) |
| mode | block | block (DRS locked without a right) · penalty · notify |
| warnings | 1 | violations that only warn before penalties start |
| penalty | slowdown | slowdown · pits · blackflag · none |
| penaltySeconds | 5 | slowdown length |
| zones | (track file) | override zones: `det,start,end;det,start,end` (spline 0–1) |
| skipZones | – | zone names to ignore, e.g. `ZONE_0` |
| debug | 0 | extra HUD lines; more log |

Zones come from the track's `data/drs_zones.ini`. Broken zones are skipped with a warning (zandvoort_euroracers ZONE_0).

## After the race
Every client's CSP log (in `Documents\Assetto Corsa\logs`) has lines starting `[MHGC DRS]`: own detections with gaps, violations of every car running the script, and which cars run it.
