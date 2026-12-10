# MHGC DRS

Realistic DRS rules for Assetto Corsa club races on a plain acServer, delivered as a CSP online script (players install nothing). Built for the MHGC Marlboro Masters cup (Formula RSS 3 V6). Standalone: no other tools or services needed.

Status: 0.2.1 – tested in game 10.12. (local CM server, Zandvoort, CSP 0.2.11): practice DRS free, race 17/17 unallowed openings closed within 8 ms, 0 violations.

- Organiser guide: `docs/ORGANIZER.md` · Players (EN/FI): `docs/PLAYERS.md`
- Script for the server: `dist/mhgc_drs.lua` (built by `python3 tools/bundle.py`)
- Welcome-message texts: `dist/motd_race.txt`, `dist/motd_test.txt` (built by `tools/motd.py`)

## Rules (defaults, all configurable)
- Race: DRS enabled once the leader has completed 2 laps.
- Right to use DRS: less than 1.000 s behind the car directly ahead at a detection point; valid only in the activation area after that point.
- Lapped cars count as the car ahead; cars in the pit lane do not.
- Practice and qualifying: free use in the zones.
- Zones come from the track's `data/drs_zones.ini`.

## Layout
- `src/drs_zones.lua` – zone file parser and track-position geometry
- `src/drs_rules.lua` – rules engine (order-independent, favourable to the driver on late data)
- `src/drs_policy.lua` – enforcement for the player's own car: block, penalty or notify
- `src/main.lua` – CSP glue: zones, crossings, online events, lock, penalties, HUD, log
- `tests/run.lua` – unit tests: `luajit tests/run.lua`
- `tests/csp_sim.lua` – the bundled script against a CSP stub, simulated race: `luajit tests/csp_sim.lua`

All three modules are plain Lua 5.1 with no CSP calls, so they run in tests and tools as well as in the game.
