# Test routes (GPX)

Fake GPS tracks for the Android emulator, in two folders:

- **`normal/`**: everyday trips. The app should handle these smoothly.
- **`edge_cases/`**: situations that commonly cause bugs: GPS noise, impossible
  jumps, tiny "trips", stops right at a rule's boundary. Use them to check the
  filters and rules work.

They're set in Manhattan because its straight street grid makes routes easy to
generate. Positions are approximate (within roughly 50 m of the real streets), so
some paths may clip building corners. For road-perfect drives, use the emulator's
**Routes** tab instead.

## How to play one
Emulator: **... (Extended controls) > Location > Single points > Load GPX/KML**,
pick a file, then press **Play**.

**Play at 1x when checking results.** Faster playback makes the phone think it's
moving faster (65 mph at 5x reads as about 325 mph) and shortens every stop. Use
2x-5x only to watch the marker move.

## normal/

| File | What happens | What your app should do |
|---|---|---|
| 02_walk_to_store | ~0.8 mi walk with crosswalk waits, 10 min in a store | Walking. Default rate (or Viewing rate if someone's watching); "here since" set in the store |
| 04_city_drive_red_lights | 25 mph with 30-60 s red lights, then parks | ONE trip of about 2.7 mi. Red lights don't end it |
| 06_drive_traffic_crawl | ~5 mph stop-and-go | Still one drive. Tests slow-traffic sending |
| 09_sustained_65mph | Long steady ~65 mph stretch | Top speed about 65 (sustained 5+ s) |
| 10_bus_ride | 15 mph with stops every 4 blocks, then walks | Probably shows as "driving". Counts toward Drives / Total mi |

## edge_cases/

| File | What happens | What your app should do | Typical bug it catches |
|---|---|---|---|
| 01_stationary_jitter | Sits still for 30 min with 20 m GPS noise | Send nothing | Noise counted as movement; marker wanders |
| 03_walk_indoor_mall | Slow wandering with heavy indoor noise | Few sends; accuracy threshold blocks most | Constant sends; dot jumping around |
| 05_drive_with_gas_stop | Drive, 4 min stop, drive | Follows the merge rule (gap < 5 min = one trip) | Trip split in two, or wrongly merged |
| 07_drive_gps_spikes | 40 mph, one 1000+ mph jump, a 1-2 s burst at ~90 | Top speed about 40; no zigzag; distance not inflated | "Top speed 1,152 mph"; extra miles |
| 08_driveway_shuffle | Car moves 25 m and back | NOT a trip (under 0.3 mi) | 0.0x mi trips cluttering history |

Speeds are rounded to whole-second steps, so they can read a few mph off target
(e.g. 68-69 instead of 65).

## Regenerating
`python generate_routes.py` rebuilds every file into the right folder. Edit the
scenarios at the bottom of the script to make new ones. Scenarios whose number
is in `EDGE_CASES` (top of the script) go in `edge_cases/`; the rest go in `normal/`.
