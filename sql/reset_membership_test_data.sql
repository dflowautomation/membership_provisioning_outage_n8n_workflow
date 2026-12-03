-- ============================================================================
-- Resilient Membership Provisioning Automation
-- Test Data Reset Script (Preserves Schema & Partial Indexes)
-- ============================================================================

BEGIN;

-- Safety guard: abort if connected to a database whose name contains "prod"
DO $$
BEGIN
  IF current_database() ~* 'prod' THEN
    RAISE EXCEPTION 'Reset aborted: connected to production database "%".', current_database();
  END IF;
END $$;

-- 1. Wipe all test rows from active and archive tables
TRUNCATE TABLE membership_jobs, membership_jobs_archive;

-- 2. Reset outage state, alert cooldown, and PagerDuty escalation flags
INSERT INTO alert_state (alert_key, last_sent_at, is_outage_active, outage_started_at, pd_escalated)
VALUES ('membership_outage', '1970-01-01', FALSE, NULL, FALSE)
ON CONFLICT (alert_key) DO UPDATE
SET last_sent_at      = EXCLUDED.last_sent_at,
    is_outage_active  = EXCLUDED.is_outage_active,
    outage_started_at = EXCLUDED.outage_started_at,
    pd_escalated      = EXCLUDED.pd_escalated;

COMMIT;
