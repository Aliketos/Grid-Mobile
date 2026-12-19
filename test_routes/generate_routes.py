import math, os, random, datetime
HERE = os.path.dirname(os.path.abspath(__file__))
EDGE_CASES = {'01', '03', '05', '07', '08'}
random.seed(7)
# Local frame anchored near 5th Ave & 42nd St, Manhattan (approximate).
LAT0, LON0 = 40.75318, -73.98064
MLAT = 111132.0
MLON = 111320.0*math.cos(math.radians(LAT0))
B = math.radians(29.0)                     # Manhattan grid tilt
AVE = (math.sin(B), math.cos(B))           # uptown along avenues (east, north)
ST  = (math.cos(B), -math.sin(B))          # crosstown toward the East Side
BLOCK = 80.4                               # street-to-street spacing (m)
AVE_OFF = {'5th':0,'Madison':128,'Park':253,'Lex':378,'3rd':578,'2nd':778,'1st':978}
def grid(ave, street):
    a = (street-42)*BLOCK; c = AVE_OFF[ave]
    return (a*AVE[0]+c*ST[0], a*AVE[1]+c*ST[1])
def ll(p):
    return (LAT0+p[1]/MLAT, LON0+p[0]/MLON)
MPH = 0.44704

class Track:
    def __init__(self, start):
        self.t = datetime.datetime(2026,1,5,14,0,0)
        self.pts = []; self.pos = start
    def emit(self, p, jitter=0.0):
        q = (p[0]+random.gauss(0,jitter), p[1]+random.gauss(0,jitter)) if jitter else p
        self.pts.append((ll(q), self.t))
    def move(self, to, speed, step=2.0, jitter=0.5):
        dx, dy = to[0]-self.pos[0], to[1]-self.pos[1]
        d = math.hypot(dx, dy)
        step = max(1, int(round(step)))
        n = max(1, int(round(d/(speed*step))))   # whole-second steps; speed adjusts slightly
        for i in range(1, n+1):
            self.t += datetime.timedelta(seconds=step)
            self.emit((self.pos[0]+dx*i/n, self.pos[1]+dy*i/n), jitter)
        self.pos = to
    def wait(self, secs, step=5.0, jitter=1.5):
        k = int(secs/step)
        for _ in range(k):
            self.t += datetime.timedelta(seconds=step); self.emit(self.pos, jitter)
    def spike(self, offset_m):
        self.t += datetime.timedelta(seconds=1)
        self.emit((self.pos[0]+offset_m[0], self.pos[1]+offset_m[1]))
    def save(self, name, desc):
        # Error-inducing scenarios go in edge_cases/, everyday ones in normal/.
        folder = 'edge_cases' if name[:2] in EDGE_CASES else 'normal'
        os.makedirs(os.path.join(HERE, folder), exist_ok=True)
        path = os.path.join(HERE, folder, name)
        with open(path,'w') as f:
            f.write('<?xml version="1.0" encoding="UTF-8"?>\n<gpx version="1.1" creator="test-route-generator" xmlns="http://www.topografix.com/GPX/1/1">\n')
            f.write(f'  <metadata><name>{name[:-4]}</name><desc>{desc}</desc></metadata>\n  <trk><name>{name[:-4]}</name><trkseg>\n')
            for (la,lo),t in self.pts:
                f.write(f'    <trkpt lat="{la:.6f}" lon="{lo:.6f}"><time>{t.strftime("%Y-%m-%dT%H:%M:%SZ")}</time></trkpt>\n')
            f.write('  </trkseg></trk>\n</gpx>\n')
        dur = (self.pts[-1][1]-self.pts[0][1]).total_seconds()/60
        print(f'{folder}/{name}: {len(self.pts)} pts, {dur:.1f} min')

# 01 stationary with GPS noise
T = Track(grid('Park', 38)); T.emit(T.pos, 10)
T.wait(30*60, step=30, jitter=20)
T.save('01_stationary_jitter.gpx', 'Sitting still for 30 min with 20 m GPS noise. Should send nothing (actuallyMoved = false).')

# 02 walk to a store, with crosswalk waits
T = Track(grid('5th', 42)); T.emit(T.pos)
for s in range(43, 58):
    T.move(grid('5th', s), 1.4, step=5)
    if s % 4 == 0: T.wait(30, step=5, jitter=3)
T.move(grid('Madison', 57), 1.4, step=5)
T.wait(10*60, step=30, jitter=8)
T.save('02_walk_to_store.gpx', 'Walk about 1.3 km up 5th Ave with crosswalk waits, then 10 min inside a store.')

# 03 indoor wander (mall), slow, noisy
T = Track(grid('Lex', 50)); T.emit(T.pos, 15)
base = T.pos
for _ in range(14):
    tgt = (base[0]+random.uniform(-60,60), base[1]+random.uniform(-60,60))
    T.move(tgt, 0.8, step=10, jitter=18)
    if random.random() < 0.3: T.wait(random.choice([30,60,90]), step=10, jitter=18)
T.save('03_walk_indoor_mall.gpx', 'Slow wandering in a 120 m area with 18 m indoor GPS noise. Tests jumpy indoor dots and the accuracy-based threshold.')

# 04 city drive with red lights
T = Track(grid('1st', 34)); T.emit(T.pos)
for s in range(35, 80):
    T.move(grid('1st', s), 25*MPH, step=2)
    if s % 6 == 0: T.wait(random.choice([30,45,60]), step=5, jitter=1)
T.move(grid('2nd', 79), 10*MPH, step=2)
T.wait(5*60, step=15, jitter=5)
T.save('04_city_drive_red_lights.gpx', '2.7 mi up 1st Ave at 25 mph with 30-60 s red lights, then parks for 5 min. Should be ONE trip (stops under 3 min).')

# 05 drive with gas stop
T = Track(grid('1st', 14)); T.emit(T.pos)
for s in range(15, 60): T.move(grid('1st', s), 28*MPH, step=2)
T.move(grid('2nd', 59), 8*MPH, step=2)
T.wait(4*60, step=10, jitter=4)
for s in range(60, 100): T.move(grid('2nd', s), 28*MPH, step=2)
T.wait(5*60, step=15, jitter=5)
T.save('05_drive_with_gas_stop.gpx', 'Drive, 4 min gas stop, drive again. Tests the trip-merge rule (gap under 5 min = one trip?).')

# 06 traffic crawl
T = Track(grid('2nd', 30)); T.emit(T.pos)
for s in range(31, 44):
    T.move(grid('2nd', s), 5*MPH, step=3)
    if s % 3 == 0: T.wait(45, step=5, jitter=1)
T.save('06_drive_traffic_crawl.gpx', 'Stop-and-go traffic around 5 mph for about 15 min. Tests slow-traffic sending and that it still counts as driving.')

# 07 drive with GPS spikes
T = Track(grid('1st', 20)); T.emit(T.pos)
for s in range(21, 70):
    T.move(grid('1st', s), 40*MPH, step=1)
    if s == 35: T.spike((450, 250))      # one impossible jump (~1100 mph)
    if s == 50:                          # two-point burst, too short to count
        T.move(grid('1st', 51), 95*MPH, step=1)
T.wait(3*60, step=15, jitter=5)
T.save('07_drive_gps_spikes.gpx', 'Steady 40 mph drive with one impossible 500 m jump and a 1-2 s burst at 95 mph. Top speed should read about 40, not 95+.')

# 08 driveway shuffle
T = Track(grid('3rd', 60)); T.emit(T.pos)
p0 = T.pos; p1 = (p0[0]+25*ST[0], p0[1]+25*ST[1])
T.move(p1, 3*MPH, step=2); T.wait(20, step=5, jitter=2); T.move(p0, 3*MPH, step=2)
T.wait(3*60, step=15, jitter=4)
T.save('08_driveway_shuffle.gpx', 'Moves the car 25 m and back. Should NOT count as a trip (under 0.3 mi minimum).')

# 09 fast steady speed (speed-stat test, not a real highway)
T = Track(grid('1st', 10)); T.emit(T.pos)
T.move(grid('1st', 30), 30*MPH, step=1)
T.move(grid('1st', 110), 65*MPH, step=1)
T.move(grid('1st', 120), 30*MPH, step=1)
T.wait(3*60, step=15, jitter=5)
T.save('09_sustained_65mph.gpx', 'About 4 mi with a long sustained 65 mph stretch (not a real highway, just a straight road). Top speed should read about 65.')

# 10 bus ride
T = Track(grid('Lex', 23)); T.emit(T.pos)
for s in range(24, 90):
    T.move(grid('Lex', s), 15*MPH, step=2)
    if s % 4 == 0: T.wait(random.choice([20,30,40]), step=5, jitter=1)
T.move(grid('Park', 89), 1.4, step=5)
T.wait(5*60, step=15, jitter=6)
T.save('10_bus_ride.gpx', 'City bus: 15 mph with stops every 4 blocks, then a short walk. Phones often report this as driving.')
