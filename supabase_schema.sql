-- ============================================================================
-- Travel ERP - Supabase Cloud Database Schema (Permanent Online Sync)
-- Instructions:
-- 1. Open your Supabase Dashboard -> SQL Editor -> New Query
-- 2. Paste this entire script and click "RUN"
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.erp_store (
    key TEXT PRIMARY KEY,
    payload JSONB NOT NULL DEFAULT '{}'::jsonb,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_by TEXT DEFAULT 'system'
);

-- Enable Row Level Security & API Role Privileges
ALTER TABLE public.erp_store ENABLE ROW LEVEL SECURITY;
GRANT USAGE ON SCHEMA public TO anon, authenticated;
GRANT ALL ON TABLE public.erp_store TO anon, authenticated;

-- Allow the Travel ERP web app to read and write shared state
DROP POLICY IF EXISTS "Allow Travel ERP Read/Write" ON public.erp_store;
CREATE POLICY "Allow Travel ERP Read/Write"
ON public.erp_store
FOR ALL
TO anon, authenticated
USING (true)
WITH CHECK (true);

-- Enable Real-Time updates across all connected employees & devices
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_publication_tables
        WHERE pubname = 'supabase_realtime'
          AND schemaname = 'public'
          AND tablename = 'erp_store'
    ) THEN
        ALTER PUBLICATION supabase_realtime ADD TABLE public.erp_store;
    END IF;
END $$;
