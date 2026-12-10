# MHGC DRS – organiser guide

The server delivers the script to every player through the welcome message (MOTD). Nothing is installed on the server or on players' PCs. Players need Custom Shaders Patch 0.2.5 or newer (tested target: 0.2.11).

## Set up
1. Build the MOTD text: `python3 tools/motd.py --url <script URL> --out motd.txt` (add `--set key=value` for options below). `dist/motd_race.txt` is ready for the default rules.
2. Paste the whole file into the server's welcome message (Assetto Hosting: Server → Players → Messages → MOTD) and save. Keep the tabs before `$CSP0:`: open the file in Notepad and copy from there; browsers and chat windows turn tabs into spaces, and then CSP finds no options.
3. Restart the server; it reads the MOTD when it starts.
4. Check: `python3 tools/motd.py --decode motd.txt` shows the options inside.


## Content Manager server (local or own PC)
CM rewrites the welcome message and turns tabs into spaces, so the encoded text does not work there. Use CM's own field instead: preset → Main → Custom Shaders Patch → Minimum version (Auto-fill) → **Extra options**, and paste the plain options:
```
[SCRIPT_...]
SCRIPT = '<script URL>'
REQUIRED = 0
```
The section name is literally `[SCRIPT_...]`: CSP numbers these sections itself; any other name is ignored.

## Options (keys in the `[SCRIPT_...]` section)
| Key | Default | Meaning |
|---|---|---|
| gapS | 1.0 | right when less than this many seconds behind the car ahead at the detection point |
| startAfterLaps | 2 | race: DRS enabled once the leader has completed this many laps |
| lappedCounts | 1 | a lapped car counts as the car ahead |
| freeInPractice, freeInQuali | 1 | free DRS use in the zones |
| disabled | 0 | DRS off for the whole event (rain etc.) |
| mode | block | block (DRS closed at once if opened without a right; works without track physics permission) · penalty · notify |
| warnings | 1 | violations that only warn before penalties start |
| penalty | slowdown | slowdown · pits · blackflag · none |
| penaltySeconds | 5 | slowdown length |
| lockPolarity | true | value of physics.allowCarDRS that blocks (only used where the track allows scripted physics) |
| zones | (track file) | override zones: `det,start,end;det,start,end` (spline 0–1) |
| skipZones | – | zone names to ignore, e.g. `ZONE_0` |
| jumpGuard | 1 | race start: flashing STOP - JUMP START when the car moves before the lights go out (the server's START_RULE still decides the penalty) |
| jumpWarnKmh | 1.0 | speed that triggers the jump-start warning |
| debug | 0 | extra HUD lines; more log |

Zones come from the track's `data/drs_zones.ini`. Broken zones are skipped with a warning (zandvoort_euroracers ZONE_0).

## After the race
Every client's CSP log (in `Documents\Assetto Corsa\logs`) has lines starting `[MHGC DRS]`: own detections with gaps, violations of every car running the script, and which cars run it.
