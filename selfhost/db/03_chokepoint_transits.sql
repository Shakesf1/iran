-- Transits through the Suez Canal, the Strait of Malacca, the Cape of Good Hope, the Panama Canal, the Bosporus and
-- the Danish Straits — the same idea as get_vessel_crossings (Hormuz) and bab_crossings (Bab el-Mandeb), one generic
-- function for all of them.
--
-- Run once on the server (idempotent, safe to re-run; re-running also applies edits to the fences below):
--   docker compose exec -T db psql -U postgres -d postgres -f - < db/03_chokepoint_transits.sql
--
-- Each fence has two zones, one at each end, along one axis (latitude or longitude) inside a bounding box:
--   zone L: axis value <= low_limit        zone H: axis value >= high_limit
-- A chokepoint (gate) can have several fences for parallel routes (the Danish Straits: Great Belt and Øresund);
-- its transits are those of all its fences.
-- Positions between the zones (in the canal / strait itself) are ignored, so a transit does not depend on
-- catching a ship mid-passage. A transit is a ship seen in one zone and next seen in the other within max_gap;
-- its time is the first position in the new zone. Calling at a port at one end without crossing is not a
-- transit. No filter on vessel_history.location: the 10 m land shapefile marks parts of the canal ports as land.
--
-- shipping.py scrapes a MarineTraffic view over each pair of zones (CHOKEPOINTS / GATE_VIEWS). vessel_class
-- follows shipping.py's SHIP_TYPE_MAP: MarineTraffic ship_type 8 = tanker -> 'VLCC', 7 = cargo -> 'Cargo'.

CREATE TABLE IF NOT EXISTS public.chokepoint_fences (
    gate         text NOT NULL,
    fence        text NOT NULL,          -- route within the gate; = gate when it has only one
    axis         text NOT NULL CHECK (axis IN ('lat', 'lon')),
    low_limit    double precision NOT NULL,
    high_limit   double precision NOT NULL,
    min_lon      double precision NOT NULL,
    max_lon      double precision NOT NULL,
    min_lat      double precision NOT NULL,
    max_lat      double precision NOT NULL,
    dir_to_low   text NOT NULL,          -- direction of a transit that ends in zone L
    dir_to_high  text NOT NULL,          -- ... and in zone H
    max_gap      interval NOT NULL DEFAULT interval '4 days',
    PRIMARY KEY (gate, fence)
);
ALTER TABLE public.chokepoint_fences ENABLE ROW LEVEL SECURITY;
GRANT SELECT ON public.chokepoint_fences TO service_role;

INSERT INTO public.chokepoint_fences
    (gate, fence, axis, low_limit, high_limit, min_lon, max_lon, min_lat, max_lat, dir_to_low, dir_to_high) VALUES
    -- Suez: Suez Bay / Port Tewfik (south) and Port Said (north); Ismailia and the Bitter Lakes are in between
    ('suez',    'suez',    'lat',  30.10,  31.00,  32.0,  32.8,  29.4,  31.6, 'SOUTHBOUND', 'NORTHBOUND'),
    -- Malacca: northern strait off Penang / One Fathom Bank (west) and the southern strait from Muar towards
    -- Singapore (east); Port Klang is in between. Ships to/from Singapore through the strait count.
    ('malacca', 'malacca', 'lon', 100.60, 102.60,  97.5, 104.6,   0.8,   7.0, 'WESTBOUND', 'EASTBOUND'),
    -- Cape of Good Hope: off Cape Point / Cape Town (west) and east of Cape Agulhas (east), down to 39 S for
    -- the large tankers routed well offshore
    ('cape',    'cape',    'lon',  18.20,  20.50,  12.0,  26.5, -39.0, -32.5, 'WESTBOUND', 'EASTBOUND'),
    -- Panama: Balboa / Pacific anchorage (south) and Cristobal / Limon Bay (north); the locks and Gatun Lake are
    -- in between. Panama calls Pacific -> Atlantic "northbound".
    ('panama',  'panama',  'lat',   8.93,   9.30, -80.2, -79.2,   8.4,   9.7, 'SOUTHBOUND', 'NORTHBOUND'),
    -- Bosporus: the Marmara end with the Ahirkapi anchorage (south) and the Black Sea entrance off Rumeli Feneri /
    -- Kilyos (north); Istanbul's quays along the strait are in between
    ('bosporus', 'bosporus', 'lat', 40.99,  41.24,  28.8,  29.4,  40.8,  41.45, 'SOUTHBOUND', 'NORTHBOUND'),
    -- Danish Straits, two routes between the Kattegat (north) and the Baltic (south):
    --   Great Belt: Kiel Bay / Fehmarn Belt (south) and the Kattegat north of Sjaellands Odde (north). Deep-draught
    --   tankers from the Russian Baltic ports use this one.
    ('danish',  'great_belt', 'lat', 54.90,  56.20,  10.0,  12.3,  54.2,  57.0, 'SOUTHBOUND', 'NORTHBOUND'),
    --   Oresund: south of Falsterbo (south) and the Kattegat off Kullen, north of Helsingor (north); Copenhagen,
    --   Malmo and the Drogden channel are in between. Starts at 55.0 N so the Great Belt route via the Kadet
    --   channel does not enter its box.
    ('danish',  'oresund',    'lat', 55.33,  56.05,  12.35, 13.6,  55.0,  56.6, 'SOUTHBOUND', 'NORTHBOUND')
ON CONFLICT (gate, fence) DO UPDATE SET
    axis = EXCLUDED.axis, low_limit = EXCLUDED.low_limit, high_limit = EXCLUDED.high_limit,
    min_lon = EXCLUDED.min_lon, max_lon = EXCLUDED.max_lon, min_lat = EXCLUDED.min_lat, max_lat = EXCLUDED.max_lat,
    dir_to_low = EXCLUDED.dir_to_low, dir_to_high = EXCLUDED.dir_to_high, max_gap = EXCLUDED.max_gap;

CREATE TABLE IF NOT EXISTS public.chokepoint_crossings (
    gate              text NOT NULL,
    vessel_name       text,
    dwt               text,
    ship_id           text NOT NULL,
    vessel_class      text,
    transit_time      text NOT NULL,      -- 'YYYY-MM-DD HH24:MI' UTC
    transit_direction text,
    PRIMARY KEY (gate, transit_time, ship_id)
);
ALTER TABLE public.chokepoint_crossings ENABLE ROW LEVEL SECURITY;   -- like bab_crossings: service_role only
GRANT SELECT, INSERT, UPDATE ON public.chokepoint_crossings TO service_role;

CREATE OR REPLACE FUNCTION public.get_chokepoint_transits(
    p_gate     text,
    since_date timestamptz DEFAULT now() - interval '8 days'
)
RETURNS TABLE (vessel_name text, dwt bigint, ship_id text, vessel_class text, transit_time text, transit_direction text)
LANGUAGE sql STABLE
AS $$
    WITH f AS (
        SELECT * FROM public.chokepoint_fences WHERE gate = p_gate
    ), pos AS (
        SELECT f.fence, v.shipid, v.name, v.dwt, v.ship_type, v.created_at,
               CASE WHEN (CASE f.axis WHEN 'lat' THEN v.latitude ELSE v.longitude END) <= f.low_limit  THEN 'L'
                    WHEN (CASE f.axis WHEN 'lat' THEN v.latitude ELSE v.longitude END) >= f.high_limit THEN 'H' END AS zone,
               f.dir_to_low, f.dir_to_high, f.max_gap
        FROM public.vessel_history v, f
        WHERE v.created_at >= since_date - f.max_gap
          AND v.longitude BETWEEN f.min_lon AND f.max_lon
          AND v.latitude  BETWEEN f.min_lat AND f.max_lat
          AND v.ship_type IN (7, 8)
    ), z AS (
        SELECT pos.*,
               lag(zone)       OVER w AS prev_zone,
               lag(created_at) OVER w AS prev_at
        FROM pos
        WHERE zone IS NOT NULL
        WINDOW w AS (PARTITION BY fence, shipid ORDER BY created_at)
    )
    SELECT z.name, z.dwt, z.shipid,
           CASE z.ship_type WHEN 8 THEN 'VLCC' ELSE 'Cargo' END,
           to_char(z.created_at AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI'),
           CASE z.zone WHEN 'L' THEN z.dir_to_low ELSE z.dir_to_high END
    FROM z
    WHERE z.prev_zone IS NOT NULL
      AND z.zone <> z.prev_zone
      AND z.created_at - z.prev_at <= z.max_gap
      AND z.created_at >= since_date
    ORDER BY z.created_at;
$$;
GRANT EXECUTE ON FUNCTION public.get_chokepoint_transits(text, timestamptz) TO service_role;

-- Backfill from all history so far (only Suez has any: the other views are new); shipping.py keeps every
-- chokepoint up to date from here (last 8 days each run).
INSERT INTO public.chokepoint_crossings (gate, vessel_name, dwt, ship_id, vessel_class, transit_time, transit_direction)
SELECT f.gate, t.vessel_name, t.dwt::text, t.ship_id, t.vessel_class, t.transit_time, t.transit_direction
FROM (SELECT DISTINCT gate FROM public.chokepoint_fences) f, LATERAL public.get_chokepoint_transits(f.gate, '2000-01-01') t
ON CONFLICT (gate, transit_time, ship_id) DO NOTHING;

NOTIFY pgrst, 'reload schema';
