-- ============================================================================
-- Resilient Membership Provisioning Automation (Workflows 1–4)
-- Safe Rollback Script for Testing / Staging Environments
-- ============================================================================

BEGIN;

-- Safety guard: abort if connected to a database whose name contains "prod"
DO $$
BEGIN
  IF current_database() ~* 'prod' THEN
    RAISE EXCEPTION 'Rollback aborted: connected to production database "%".', current_database();
  END IF;
END $$;

-- 1. Drop partial indexes explicitly (idempotent)
DROP INDEX IF EXISTS idx_membership_jobs_pending_due;
DROP INDEX IF EXISTS idx_membership_jobs_processing_locked;
DROP INDEX IF EXISTS idx_membership_jobs_dlq_created;
DROP INDEX IF EXISTS idx_membership_jobs_completed_created;

-- 2. Drop tables (idempotent)
DROP TABLE IF EXISTS membership_jobs_archive;
DROP TABLE IF EXISTS alert_state;
DROP TABLE IF EXISTS membership_jobs;

COMMIT;
