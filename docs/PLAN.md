# Location sending and GPS plan

_Copy of the design doc (rev 36, Dec 2026). The live version is the Claude Doc; update both when a decision changes._

Read GPS as precisely as each feature needs, and send only as often as someone needs to see. Live detail is delivered only while someone is looking; everything else waits on the server.

## Goals and principles

- **GPS reading is the biggest battery cost while moving.** Turn GPS fully off when still, and use cell/Wi-Fi (no GPS) for walkers nobody is watching.
- **Separate radio wake-ups are the main cost while still.** No periodic “still here” messages; group sends together when the radio is already awake.
- **Data size barely matters; the number of separate wake-ups does.** Batch history into one upload instead of many small ones.
- **Receivers are never woken for routine updates.** Updates wait on the server until someone opens the app. Only important events notify people.
- **Precision is never thrown away.** Detailed readings stay on the phone and go up in batches for history and stats; only the live pin is less fresh when nobody is looking.
- **Debug and testing shortcuts are debug-only**, labeled in code and listed in `DEV_NOTES.md`.

## Building blocks

Every rule below uses these three definitions.

**Activity states**

| State | Includes | Detected by |
| --- | --- | --- |
| Still | Not moving | Motion sensors (accelerometer, step counter) |
| Walking | Walking, running | Motion sensors + GPS speed |
| Driving | Car, plus cycling, bus and train (phones often report these as driving) | Motion sensors + GPS speed |
| Unknown | App start, restart, low-confidence readings | Library has no confident activity |

**Unknown-activity rule**

1. Use the last known activity if there is one from the past few minutes.
2. No history: use GPS speed. Over about 15 mph counts as driving; moving under that counts as walking.
3. Nothing to go on: treat as walking (cheapest reading level).

**actuallyMoved**

A timer-based send only happens if the phone actually moved:

```
actuallyMoved = motion sensors say moving
             AND distance from the last SENT location > max(20 m, reading accuracy)
```

Measuring from the last sent location (not the last reading) lets slow, steady movement add up. Using the reading’s accuracy keeps GPS noise from counting as movement.

## GPS reading strength

GPS is off when still, cell/Wi-Fi only for walkers, and real GPS whenever someone is driving.

| State | Accuracy level | What it uses | Reading rate |
| --- | --- | --- | --- |
| Still | Off | Motion sensors only | None until motion is detected |
| Walking | Low | Cell towers / Wi-Fi, no GPS | About every 500 m or 5 min, plus one GPS snapshot per upload |
| Driving, on battery | High | Real GPS | About every 50 m |
| Driving, charging | Navigation | Best GPS | About every 1 s |
| Driving, someone viewing | Navigation | Best GPS | About every 1 s (for an accurate peak speed) |
| Locate request (walker) | High | Real GPS | Continuous while the viewer is focused on them (minimum 30 s), then back to Low |

Accuracy levels: **High / Navigation** = the GPS chip (most battery). **Balanced** = Wi-Fi and cell, about 100 m, little or no GPS. **Low** = cell towers and passive readings, no GPS (cheapest).

**Driving must be set explicitly.** The location library’s stock `balanced` preset switches to Wi-Fi/cell accuracy (150 m) once it detects driving. That is too rough for miles and top speed, so the app overrides it with GPS accuracy while driving.

While driving, the GPS chip stays on for the whole drive at these rates. Reading every 2–7 s instead of every 1 s saves little, because the chip stays locked on satellites either way.

## Sending when nobody is viewing

With nobody looking, a phone uploads a small “latest location” at most every 15 minutes, a history batch at the nightly sync, and anything important immediately.

| What | When | Contents |
| --- | --- | --- |
| Latest location | Every 15 min (sent from 14 min on), only if actuallyMoved; during a drive, even without a move | Position, time, accuracy, activity, battery |
| Important moment | Immediately | Latest location + the event |
| History batch | Nightly sync (around 2 am), as ONE encrypted message per room | All detailed readings since the last batch (trips, path) |
| Still | Nothing | No periodic “still here” messages |

**1 minute of slack.** A latest location may go out from 14 minutes after the last one. Readings don’t land on exact minutes; without the slack, a reading at 14:58 would be skipped and the next chance would be one reading later, turning 15 minutes into 30.

**During a drive, no move needed.** While a drive is on (`driving: true`), the 15-minute latest location goes out even if the phone hasn't actually moved (a long standstill in traffic), so viewers' car badge, which drops after 20 minutes without a message, stays on for the whole drive. Outside drives the moved-only rule stays.

**GPS snapshot for uploads.** Every latest-location upload and every important moment (stopping, arriving, leaving, low battery) uses one quick GPS reading, so the pin lands on the right sidewalk instead of 20–100 m off.

1. Try for a GPS reading for up to \~15 s.
2. Accuracy of 20 m or better: send it (outdoors about 5–10 m; downtown between tall buildings 10–30 m).
3. No good fix (indoors, weak signal): send the best Wi-Fi/cell reading with its accuracy.
4. Return to Low.

Cost: GPS runs about 2–10 s per 15 min (about 1% of the time), a small fraction of a percent of battery per hour, and the send shares the upload’s radio wake-up.

**Important moments** (sent immediately, with a visible notification where it matters). They always go out, even when the phone moved less than 10 m since the last send (Grid’s own duplicate filter doesn’t apply to them); so does the drive’s 15-minute keep-alive during a standstill. Built for: stopping, drive start/end, the keep-alive; battery moments must be marked the same way when built.

- Trip started and trip ended (includes the driving flag, so viewers know who is driving)
  - Built: every location message carries `driving: true/false` while plan rules are on. The reading where a drive starts or ends is always sent. When the change is noticed without a reading in hand (the parked timer, a motion change), the app takes a quick GPS reading (or uses the last one if under 10 min old) and sends it. A change in the flag is sent even when the phone moved less than 10 m. The 15-minute timer counts from these sends. Every location message carries the flag, whatever sent it (also replies to a location request and the send when someone joins). If the app restarts mid-drive, the drive is picked up from saved state and the next reading goes out right away with `driving: true`. Viewers save each person’s latest flag and send time, so the badge survives the viewer’s own restart (the 20-minute rule still applies).
- Arriving at or leaving a saved place (geofences run on the phone)
- Low Power Mode (iPhone) or Battery Saver (Android) turned on: send location right away, with the alert “Sarah turned on Battery Saver — location may be limited.” Android’s Battery Saver stops location whenever the screen is off, so this captures a good last location first.
- Low battery: one final update at 10% or below
- SOS
- Final update when the person stops moving, so others see where they arrived

**Batch timing:** send the history batch when the radio is already awake (right after a latest-location upload, a Locate reply or a sync), or immediately when on Wi-Fi and charging.

**“Here since”** comes from the time of the last upload. A phone that hasn’t moved sends nothing, so its last upload marks when it arrived.

## When someone opens the app

Opening the app wakes nobody except people who are currently driving; walkers are refreshed when the viewer focuses on them (profile open and zoomed in) or taps Locate.

**On open**

1. The viewer’s app pulls the latest data already on the server. No one else is woken.
2. Each person shows their last upload with “Updated X min ago” (at most about 15 min old if they moved).
3. For each person currently driving, the viewer’s app posts a viewing lease: “send to me until \<now + 3 min>”. The lease is an unencrypted room state event in the direct room with the driver (or a shared group room if there’s no direct room): type `m.grid.live_lease`, state key = the viewer’s user ID, content `{ until: <absolute time> }`. It holds only the viewer’s ID and a time, never a location.
4. While the app stays open, it renews the lease about every minute. When the app closes, renewals stop and the lease expires on its own.
5. A viewer whose app is already open sends a lease as soon as a person’s car badge appears, not just at the next renewal. “Viewing” means the app is on screen (any tab).

**Drivers: live stream to the viewer only**

| Item | Rule |
| --- | --- |
| How the driver learns | The driver reads the viewers’ lease state events. With the app open, from the room state the app already syncs. A swiped-away driver’s phone asks the server for the rooms’ state directly (no sync, so the app’s sync position and message inbox are never touched) during a drive: every 60 s when no lease is active, every 15 s while one is. One path for both. Backup: if the viewer gets no live update within 20–30 s, its app sends one push (waits for our own server; Grid’s push gateway can’t reach this app); still nothing shows “Can’t get live updates. Last update X ago.” (after 30 s) |
| Lease expiry | Each lease carries an absolute expiry. The driver ignores one that has already expired, and never honors one for more than 3 min after it was posted (the server’s time on the state event; if that’s unknown, when this phone first saw it). Reading the same state again never extends it |
| Who may post a lease | Every member may post their own lease: the rooms’ power levels allow `m.grid.live_lease` at level 0 (the server only accepts a state key equal to the sender). New rooms are created this way; for older rooms any member allowed to change power levels (normally the creator) adds it once their app has synced, retrying with backoff (30 s doubling, then every 10 min) until it succeeds. Until then the other person can’t ask in that room (a shared group room is used if there is one). The viewer and the updater use one check for “may I post a lease here” (the level needed for `m.grid.live_lease`, else state_default, against the user’s own level), from the room’s full current state; if the phone’s copy says no, it asks the server once more before giving up, and tries again in 15 s instead of waiting for the next minute’s renewal |
| Send rate | Every 15 s while a lease is active |
| Each send carries | Current speed, peak speed since last send (filtered), heading, battery |
| Who receives it | Only the viewer, as encrypted device-to-device (to-device) messages: never a room, so no location is kept in room history. The driver answers only people it’s sharing location with right now (same checks as a location update: sharing windows, pause, incognito, expired groups, at home) |
| When the lease expires | Back to the nobody-viewing rules |
| Multiple viewers | Follow the latest lease expiry among them |

**Peak speed since last send** is the highest speed held for 5+ seconds, from readings with accuracy of about 30 m or better, after dropping impossible jumps. It can read slightly below a true instant peak, but never shows a parent a false spike. While a lease is active, the driver’s phone reads GPS about every 1 s, so each 15-second window has about 15 readings to judge from.

**Built (Phase 1, driver live stream).** Messages: `m.grid.live_lease` (lease, room state, viewer → driver), `m.grid.live` (live point: position, accuracy, speed, peak, heading, battery, trip id), `m.grid.live.path` (drive so far, in parts). The driver streams only during a drive with plan rules on. With the app open, GPS reads about every 1 s while any lease is active; swiped away, it keeps the drive’s normal GPS (a reading about every 50 m or 15 s), so the peak there comes from fewer readings. The swiped-away check never reads the to-device inbox: it only asks the server for room state, so the app still gets every message it missed when it comes back. The server keeps the lease state (like all room state), but it holds only who asked and until when. The viewer’s card shows “LIVE · PEAK 52 MPH” while points arrive, and the pin and orange trail move with each point. Locate (Phase 2) and the push backup are not built yet.

**Walkers and still people: Locate button**

The **Locate** button appears on a person’s profile card. The first time the viewer zooms in on that person, the app presses it for them; after that, the viewer presses it themselves.

1. **Button appears** when the viewer opens a person’s profile card.
2. **Automatic press, once:** only on a very obvious zoom (all of: that person’s card is open; the viewer zoomed in with their own fingers, not the app’s automatic camera move; zoom is 16.5 or closer, near the map’s maximum of 17; that person’s pin is in the middle half of the screen; held for 2 seconds), the button switches on by itself (“Locating precisely”), so the viewer sees it was activated by zooming. This happens once per person per app session (from opening the app until it is closed or backgrounded).
3. **Manual press after that:** for the rest of the session, locating that person again requires tapping the button, subject to the cooldown.
4. **First start of each locate:** one push wakes that phone; it takes a fresh GPS reading and sends it to the viewer.
5. **While the viewer stays focused** (card open and zoomed in), the viewer’s app renews about every 10 s over the person’s now-open connection, with no more pushes. Their phone stays on High and sends to the viewer only, every 10 m or 10 s.
6. **When the viewer stops** (closes the card, zooms out or closes the app), renewals stop. The phone finishes a 30-second minimum on High, then returns to normal.
7. **No answer after 15–20 s:** “Couldn’t reach Sarah’s phone. Last seen 12 min ago (battery 34%).”
8. **Safety cap:** after 15 minutes of continuous locating, the viewer’s app asks “Keep locating?” and stops if there is no answer.

**Cooldown:** 60 s per person, counted from the start, and it limits pushes only. If the viewer returns while that phone is still awake (inside its High window), locating resumes over the open connection with no push. Otherwise the button shows “Locate available in 20 s”. On iPhone, a woken app gets roughly 30 s to run and active location updates can extend it; confirm on a real iPhone.

## Driving: trips, recording and stats

The weekly card shows **Drives #**, **Total mi #** and **Top speed #**, all computed on the phone from GPS readings recorded during trips.

**Trip detection**

| Rule | Value |
| --- | --- |
| Trip starts | A fresh report of driving (within 2 min), or GPS speed of about 15 mph or more that the position confirms (see Speed check); GPS turns on immediately |
| Speed check | A GPS speed of 15+ mph only counts as driving evidence if the position moved to match: the distance from the previous reading is at least half of speed × time and more than both readings’ accuracy combined. If the previous reading is older than \~10 min, speed alone doesn’t count; the next reading has to confirm it (before a drive, readings come minutes apart; the “half of speed × time” check is what rejects stuck speeds). When a reading shows 15+ mph that can’t be confirmed yet, the phone immediately takes one quick GPS reading and uses it to confirm, so a drive starts within \~15–20 s; at most once every 5 min, so a phone stuck reporting a speed while still doesn’t keep waking GPS. Applies to starting a drive and to keeping one alive (evidence resets the parked and walk-away clocks). A fresh “driving” activity report still counts by itself. Reason: phones can report a stale speed while standing still (seen on the emulator: \~30 mph forever), which started a drive and kept it alive for good |
| Trip ends | Parked: motion sensors say not moving for 10+ min (checked on a timer, since a parked phone may send no readings; long lights and drive-thru lines don’t end a drive), or walked away: walking reported and a known speed under \~5 mph for 2+ min. The end is noticed after that wait, but the trip ends where and when the car stopped (see Recording) |
| Slow traffic | Once a trip is in progress, low speed alone never ends it, and a reading without a speed can’t confirm walking. GPS stays on for the whole drive |
| Merge | A new drive merges into the previous trip if it starts within 10 minutes of that trip’s actual stop time, however the trip ended (parked, walk-away, or silent) |
| Minimum trip | Trips under 0.3 mi are discarded (driveway shuffles) |

**Recording** (on the phone, during a trip)

- Each point stores time, latitude/longitude, GPS speed, accuracy and heading (about 30–40 bytes).
- On battery: a point about every 50 m. Charging: every reading the location service delivers (about every 5 s with the app open, 15 s while killed; about 1 s only once the live stream exists, while someone is viewing).
- The reading just before the drive was noticed (if under 6 min old) becomes the trip’s first point, so the trail starts where the car did, not where it reached 15 mph.
- The trip ends where and when the car stopped, not when the end was noticed: at the start of the still period (parked), the start of the walking (walked away), or the last reading (killed app gone silent). The phone keeps its last \~12 min of readings (one per 15 s) during a drive to find that point; readings after it (parked GPS jitter, the walk away) are left out, so durations aren’t padded by the 10-min wait.
- Points are kept on the phone (encrypted, 28 days); the drive survives the app being killed or reopened mid-drive.

**Cleaning before stats**

- Drop points with accuracy worse than \~30 m.
- Drop impossible jumps (implied speed over \~120 mph).
- Top speed must be sustained for 5+ seconds across several points (the lowest speed of any run of 2+ readings spanning 5 s; the best such run wins).
- Distance only counts once the car is 25 m from the last counted point, so GPS jitter between close readings doesn’t add phantom distance.

**Stats and display**

- Per trip: distance, duration, top speed, start and end place. Weekly totals run Monday to Sunday.
- Labeled “Drives” and “Total mi” (not “miles driven”), since bus and train rides may be counted.
- Trip summary and its simplified path upload when the trip ends (see Drive trails).
- Start and end place: the nearest town from the app’s offline place list (no network lookup).

**Path display for viewers**

- A car icon on the marker while driving. Built: shown while the person’s latest location message says `driving: true` and is at most 20 minutes old (a driver sends at least every 15 minutes for the whole drive, moving or not, and the drive end goes out right away, so an older one means the phone went quiet). A late-processed older message never replaces a newer one.
- The icon animates along the path between points, one point behind.
- Animate only when points are ≤ 60 s apart; larger gaps jump to the newest point and draw a static line.

**Retention:** 28 days on phones, at most 48 hours on the server (see Server, retention and sync).

## Battery rules

Battery level goes with every send, and at 10% the phone sends one final update with its location, then stops GPS and boosts.

- **Every send** includes battery percent and charging state.
- **10% cutoff:** whenever the app learns the battery is at 10% or below, it sends one final update with location and everyone gets the same alert: “Sarah is at 9% — temporarily stopping location.” Then GPS turns off and automatic locating stops until the phone charges above 10%. Fires once per discharge; location resumes quietly after charging.
- **Locate at 10% or below:** still allowed, but as one fresh reading only (no live window), with a 5-minute cooldown per person instead of 60 s. The button shows “Sarah’s battery is 8%. Locate takes one reading.” There is no lower shutoff.
- **iPhone:** the check runs every time the app wakes (moving, a Locate reply, background refresh), and triggers the moment it sees 10% or below, even if the battery has already dropped further. A phone that sits still overnight may die before the app wakes; viewers then see “Not responding, battery was X%”. No user-set Shortcuts automation is required.
- **Android:** the location service keeps the app running, so the alert fires right at 10%. With Battery Saver on, Locate may fail while the screen is off; the “Couldn’t reach” message covers it.

**Rough battery costs** (approximate; varies by phone, carrier and signal)

| Activity | Approximate cost |
| --- | --- |
| GPS on while driving | \~2–3% per hour |
| Sends every \~37 s while driving (500 m at 30 mph) | \~1.5–2% per hour |
| Sends every 15 s while driving | \~4–6% per hour |
| One Locate request | Well under 0.1% |
| One separate radio wake-up | \~5–10 J (battery holds \~65,000 J) |

The 15-second stream is used only while someone is viewing a driver, so it costs nothing the rest of the time. Charging in the car makes driving costs zero.

## Server, retention and sync

The server is an encrypted mailbox: it holds messages at most 48 hours until phones pick them up, and each person’s own phone is the master copy of their history.

**Retention**

| Data | On the server | On each phone |
| --- | --- | --- |
| Latest location | Until replaced, at most 48 h | Until replaced |
| Location history and drive paths | At most 48 h (in transit only) | 28 days |
| Driving reports (daily trips and stats) | At most 48 h | 28 days (4 weeks of reports) |
| Viewing leases, Locate requests | Minutes, at most 24 h | Not stored |
| Server logs (IP addresses, timestamps) | 24–48 h, never locations | Not applicable |
| Deleted account | Removed right away | Wiped from that phone and removed from others’ phones |

The server software (Synapse) purges messages older than 48 hours automatically, so the limit is enforced, not just promised.

**What the server keeps longer:** only what it needs to run. Accounts (usernames and login credentials), each device’s public encryption keys, circle membership, and push tokens. It never stores readable locations.

**Nightly sync**

1. Around 2 am, the server sends one silent push to every phone in the circle (one push a day, well within Apple’s limits).
2. Each phone uploads its day (trips, stats, path data) and downloads everyone else’s.
3. iPhone may run it later than 2 am; the 48-hour mailbox covers that. Android schedules it reliably, ideally while charging.
4. Trips still upload the moment they end (for the 15-minute trail), so today’s drives appear in reports the same day; the nightly sync fills anything missed.

**Master copy and gap repair**

- Each person’s own phone keeps the master copy of their own history.
- A phone that was offline longer than 48 hours, or a new phone after a reinstall, asks family members’ phones to resend the missing days. Nothing extra stays on the server.

**Other server rules**

- The server is self-hosted Matrix (Synapse) plus a push gateway (Sygnal) with our own Firebase project and Apple push key, about $5–6/month plus a \~$10/year domain.
- It sees metadata only: who is in a circle, when messages are sent, IP addresses.
- Receivers’ phones are not woken for routine updates; they download when the app opens or at the nightly sync. Visible notifications (arrivals, low battery, Battery Saver, SOS) still wake them.
- Viewing leases are normal encrypted messages, not Matrix state events (state events are generally not end-to-end encrypted).
- The live driver stream goes only to the viewer, through the pair’s direct room or an encrypted device-to-device message.
- Until our server is running, the app points at Grid’s servers for testing (see `DEV_NOTES.md`).

## Platform notes and edge cases

The main limits come from iPhone push rules and from emulators lacking real motion sensors.

**iPhone**

- Silent pushes are throttled by iOS and never arrive if the person force-quit the app. Locate must show an honest “couldn’t reach” state.
- A driving app stays running with background location, so it can hold its own server connection and receive viewing requests without push.
- Background App Refresh turns off in Low Power Mode.

**Android**

- The location library runs a foreground service, so the app keeps running while tracking. High-priority pushes arrive promptly.
- Some manufacturers kill background apps aggressively; the Pixel does not.
- **Killed app timing.** The foreground service keeps running after the app is swiped away and hands its readings to a background handler that applies the same plan rules. While killed, the handler sets the service’s reading interval itself: **every 15 s during a drive, every 5 min otherwise** (so a drive start is noticed within about 5 minutes, and stops and arrivals go out promptly).
- **Backup timer while the app is alive.** The handler ignores readings while the app is alive, and only takes over once it gets a reading after the app has died. The library stretches the service interval to as much as 30 min in the background, so with plan rules on the app holds it at **15 min or less** (re-applied every time the library changes its settings: going to the background, activity changes). That guarantees the handler takes over within 15 minutes of the app being killed. Shorter library values (for example while driving) are kept.

**Swiping the app away (force close)**

| Driver's phone | Live view | Drive and trip |
| --- | --- | --- |
| Android | Starts within about 1 min (lease check every 60 s), then every 15 s | Keeps recording from 15 s readings; drive ends after 10 min parked (walk-away can't be seen) |
| iPhone | Doesn't start; continuous GPS stops | Only iOS wake-ups on big moves; gaps in trail, distance undercounted, top speed unreliable |

- **End at next wake-up (iPhone):** nothing runs between iOS wake-ups, so at each wake-up, if a drive has had no reading for 10+ min, it ends at the last reading.
- **Dead man's switch notification (both platforms):** during a drive the app keeps a local notification scheduled about 2 min ahead and pushes it back with every reading. If the app is swiped away or the location service is killed, readings stop and the phone shows it by itself: "Location sharing paused. Tap to resume." Quiet (no sound), since the person may be driving. No server involved.
- Swiping away stops background location for every iPhone location app; this is the most that can be done without the person reopening the app.

**Emulator testing**

- Emulators have no real motion sensors, so the library reports “still” during GPX playback and sends few updates. Use the debug-only **Force moving (emulator testing)** switch (Settings > tap version 5 times > Developer Tools > Location Debugging).
- The library never reports “walking” on an emulator either, so the sender falls back to its unknown-activity rule.
- After a route stops, the emulator keeps reporting the route’s last speed and direction. Finish with Location > Single points > Set location, or cold boot.
- Play routes at 1x when checking results; faster playback inflates speeds and shortens stops.
- Test routes live in `test_routes/normal` and `test_routes/edge_cases`.

**What only a real phone can test:** battery drain, real motion detection, background behavior. Run a baseline day on Grid’s Balanced mode first to have a number to beat.

## Drive trails, history and driving reports

Every drive draws an orange trail from its starting point to the car, live while someone watches and for 15 minutes after the drive ends; the same path data feeds location history, trip history and driving reports.

**Live drive trail**

| Item | Rule |
| --- | --- |
| Look | Orange line from the trip’s start point (a dot) to the car icon |
| Viewer opens the app mid-drive | When the driver’s phone accepts the viewing lease, it first sends the trip-so-far path (the trip simplification, at most 1,500 points, split into messages of at most 500 points to stay well under the server’s event size limit), then the 15-second live points extend the line |
| While watching | Each live point extends the line; the car icon animates along it |
| After the drive ends | Trail stays visible for 15 minutes, then disappears from the live map |
| How it’s drawn | Inside the map (a native line layer), like the pins, so it never drifts while panning |

**Trip end upload:** when a trip ends, the phone uploads the trip summary plus its full path (simplified) right away, not in the hourly batch. That lets anyone who opens the app in the next 15 minutes see the trail, and it puts the trip in history immediately. A 20-minute drive is roughly 400 points, about 10 KB before simplification.

**Path simplification:** before sending, drop points that add no shape (straight stretches need only their ends). The phone keeps the full-detail path for stats.

**Trip message (`m.grid.trip`).** One encrypted message per room: trip id, start and end time, distance, top speed, and the simplified path (points within 15 m of the line dropped; coordinates rounded to about 1 m; at most 1,500 points). It goes only to rooms that would get a location update right now (same sharing windows, pause, incognito and at-home checks, judged at the trip’s end point), never to linked agents. A merged trip (gas stop) keeps its id, so its re-upload replaces the first copy. Receivers keep it 28 days and drop it when the contact is removed.

**Built so far:** the trail after a drive ends (from the trip message), the driving report, and the live trail while watching a driver (drive so far + live points; it stays 2 min after the last point, then the finished trip’s trail takes over). Not yet: the car icon animating along the path.

**History**

| View | Shows | Built from |
| --- | --- | --- |
| Location history | A day timeline: places visited with arrival and leave times, and drives between them | Latest-location uploads, GPS snapshots, important moments, trip uploads |
| Trip history | List of drives: start and end place, time, distance, duration, top speed; tap to see the orange path on the map | Trip-end uploads |
| Driving report | Weeks listed as This week, Last week, Dec 7 – 13, Nov 30 – Dec 6 (Monday to Sunday); this week fills in day by day; each week shows Drives, Total mi, Top speed and per-drive details; tapping a drive shows its orange path. Opened from **Drives** on a person’s card, or **My drives** on your own profile. Distance follows the speed-unit setting (mi for mph, km otherwise) | Trip summaries |

- Walking paths in history are sparse (uploads every 15 min), so history shows walks as places and times, not detailed walking routes.
- Retention: 28 days of location history, paths and driving reports, kept on phones only.
- Grid already stores per-room location history and has a history screen (`location_history_modal.dart`, `room_location_history_repository.dart`); these features extend it.

**Who can see which history.** A phone only serves history (location history, trips, driving reports) from periods when it was actually sharing live location with the person asking. Each phone keeps a small per-person sharing log and filters by it; the server can't read history, so the owner's phone enforces this.

- New friend or new group member: history starts when you connected. After 28 days, all visible history is from after that point.
- Pauses, sharing windows, incognito, leaving and rejoining: those gaps never appear in that person's history.
- Optional admin request: when inviting to a group, the admin can ask to see the invitee's past 28 days, marked optional or required to join. The invite screen says so plainly before accepting ("Sarah asks to see your location history and drives from the past 28 days"), with "Share past history" / "Join without it" (optional) or "Share and join" / "Decline" (required). It's a one-time handover that can't be taken back.
- Rooms are created with history visibility "joined", so new members can't read room messages from before they joined.

## Compared with Grid today

Grid uses a fixed mode the user picks (Light, Balanced, Live) all day; this plan adapts to activity and to whether anyone is looking.

|  | Grid Balanced (sending) | Grid Live (sending) | This plan |
| --- | --- | --- | --- |
| Walking | 100 m or 60 s | 25 m or 30 s | Latest location ≤ every 15 min if moved |
| Driving | 250 m or 30 s (cruise 750 m / 90 s) | 100 m or 15 s | Latest location ≤ every 15 min; 15 s stream only while viewed |
| Activity unknown | 100 m or 60 s | 100 m or 60 s | Unknown-activity rule (last known, then speed, then walking) |
| Still | “Still here” every 5 min | “Still here” every 45 s | Nothing |
| Timer sends without moving | Yes | Yes | No (actuallyMoved) |
| Walking GPS (app closed) | Real GPS every 20 m | Real GPS every 5 m | Cell/Wi-Fi only |
| Driving GPS (app closed) | Wi-Fi/cell, 150 m | Real GPS, 50 m | Real GPS, 50 m (1 s when charging) |
| Someone viewing | No change | No change | Drivers stream every 15 s; Locate for walkers |

Grid already has: activity-aware sending, a final update on stop, cruise mode, GPS pausing when still, battery and speed in each location message, and a manual “ping” of your own location (`grabLocationAndPing`).

**Where the changes go in Grid’s code**

| Change | File |
| --- | --- |
| Send rules, actuallyMoved, unknown-activity rule, viewing input | `lib/services/location/location_dispatch.dart` |
| GPS accuracy per state (driving GPS override) | `lib/services/location/libre_location_service.dart` |
| Viewing lease and live stream | `lib/services/live/` (`live_messages.dart` formats, `live_driver_state.dart` leases + peak speed, `live_driver.dart` driver side, `live_viewer.dart` viewer side); `live_lease_grant.dart` lease power level for older rooms; wired in `room_service.dart`, `sync_manager.dart`, `main.dart`, `android_background_task.dart` |
| Locate messages | `lib/services/room_service.dart`, `lib/services/message_processor.dart` |
| Locate push handling | `lib/services/push/` |
| Trip detection, recording, stats | New service (to be created) |
| Car and battery badges on pins | `lib/screens/map/native_user_markers.dart` (car badge wired: `driving` flag via `UserDeviceStatusCache`; battery badge waiting for data) |

## Parked features and open decisions

**Parked for later**

- **Track closely:** a button above a person within 0.5 mi that puts both phones on High (send every 10 m or 15 s) for meetups. Tracked person sees a banner with Stop; ends on exit, Stop, app closed (1 min without renewal) or an unanswered “Still tracking?” prompt (every 15–30 min).
- **On-and-off GPS while driving on battery** (a few seconds every 30–60 s) to save battery, with top speed labeled “sampled”. Only if real-phone tests show driving is a meaningful share of drain.
- **Google activity recognition on Android** (Play Services; needs the Physical activity permission). The location library detects driving from the accelerometer and GPS speed only, so on Android a drive is noticed from cell/Wi-Fi implied speed, usually within 1–2 minutes. Plug it into `reportPlanActivity` in `location_dispatch.dart`.
- **Map-matching paths to roads** (needs a self-hosted routing service such as OSRM to keep routes private).
- **Converting the home pin and group map icons** to in-map markers, so nothing on the map drifts.

**Decided**

- Drivers do not see a “being viewed” indicator.
- Stats weeks run Monday to Sunday.
- Locate cooldown is 60 s per person, counted from the tap.

**Open decisions**

- [ ] Confirm the 3-minute lease length and 1-minute renewal after real-phone testing.
