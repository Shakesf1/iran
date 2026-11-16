-- Read-only API role for Investment Republic's Shipping Monitor (market.investment-republic.com/shipping), which
-- reads chokepoint transits through PostgREST. It can SELECT the transit tables and nothing else — use its key there
-- instead of SERVICE_ROLE_KEY, which can read and write every table.
--
-- Run once (idempotent, safe to re-run), after 03_chokepoint_transits.sql:
--   docker compose exec -T db psql -U postgres -d postgres -f - < db/04_ir_reader_role.sql
-- Then mint its key:  PGRST_JWT_SECRET=... python3 gen_jwt.py ir_reader

DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'ir_reader') THEN
    CREATE ROLE ir_reader NOLOGIN;
  END IF;
END
$$;
GRANT ir_reader TO authenticator;          -- lets PostgREST switch to it for a JWT with role ir_reader
GRANT USAGE ON SCHEMA public TO ir_reader;

GRANT SELECT ON public.vessel_sanctions_view, public.bab_crossings, public.chokepoint_crossings TO ir_reader;

-- bab_crossings and chokepoint_crossings have row level security with no policies (only service_role, which
-- bypasses RLS, could read them): give this role read access to all their rows.
DROP POLICY IF EXISTS ir_reader_select ON public.bab_crossings;
CREATE POLICY ir_reader_select ON public.bab_crossings FOR SELECT TO ir_reader USING (true);
DROP POLICY IF EXISTS ir_reader_select ON public.chokepoint_crossings;
CREATE POLICY ir_reader_select ON public.chokepoint_crossings FOR SELECT TO ir_reader USING (true);

NOTIFY pgrst, 'reload schema';
