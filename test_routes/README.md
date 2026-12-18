# Test routes (GPX)

Fake GPS tracks for the Android emulator. They're set in Manhattan because its
straight street grid makes routes easy to generate. Positions are approximate
(within roughly 50 m of the real streets), so some paths may clip building corners.
For road-perfect drives, use the emulator's **Routes** tab instead. These files cover
the special cases that tab can't: stops, noise, spikes, gaps and odd speeds.

## How to play one
Emulator: **... (Extended controls) > Location > Single points > Load GPX/KML**,
pick a file, then press **Play**. Use the speed control (1x to 5x) to fast-forward
long ones.

## The scenarios

| File | What happens | What your app should do |
|---|---|---|
| 01_stationary_jitter | Sits still for 30 min with 20 m GPS noise | Send nothing. Noise isn't movement |
| 02_walk_to_store | ~0.8 mi walk with crosswalk waits, 10 min in a store | Walking. Default rate (or Viewing rate if someone's watching) |
| 03_walk_indoor_mall | Slow wandering with heavy indoor noise | Jumpy dots. Accuracy threshold should stop most sends |
| 04_city_drive_red_lights | 25 mph with 30-60 s red lights, then parks | ONE trip. Red lights don't end it |
| 05_drive_with_gas_stop | Drive, 4 min stop, drive | Merge test: one trip or two? (merge rule: gap < 5 min) |
| 06_drive_traffic_crawl | ~5 mph stop-and-go | Still a drive. Tests slow-traffic sending |
| 07_drive_gps_spikes | 40 mph, one 1000+ mph jump, a 1-2 s burst at ~90 | Top speed ~40. Spikes filtered out |
| 08_driveway_shuffle | Car moves 25 m and back | NOT a trip (under 0.3 mi) |
| 09_sustained_65mph | Long steady ~65 mph stretch | Top speed ~65 (sustained 5+ s) |
| 10_bus_ride | 15 mph with stops every 4 blocks, then walks | Probably shows as "driving". Counts toward Drives / Total mi |

Speeds in the files are rounded to whole-second steps, so they can read a few mph
off target (e.g. 68-69 instead of 65).

## Regenerating
`python generate_routes.py` rebuilds all files. Edit the scenarios at the bottom
of the script to make new ones.
