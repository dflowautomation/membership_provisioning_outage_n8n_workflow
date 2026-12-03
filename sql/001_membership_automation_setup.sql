-- ============================================================================
-- Resilient Membership Provisioning Automation (Workflows 1–4)
-- Idempotent Postgres Migration Script
-- ============================================================================

BEGIN;

-- 1. Primary Event Log & Durable Job Queue (Workflows 1, 2, 3, 4)
CREATE TABLE IF NOT EXISTS membership_jobs (
  txn_id        TEXT PRIMARY KEY,
  email         TEXT NOT NULL,
  status        TEXT NOT NULL DEFAULT 'pending', -- 'pending' | 'processing' | 'completed' | 'dlq'
  retry_count   INT NOT NULL DEFAULT 0,
  next_retry_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  last_error    TEXT,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  locked_at     TIMESTAMPTZ
);

-- Ensure column exists if upgrading an earlier version of the table
ALTER TABLE membership_jobs
  ADD COLUMN IF NOT EXISTS locked_at TIMESTAMPTZ;

-- 2. Alert Deduplication, Outage Recovery & PagerDuty Escalation State (Workflow 2)
CREATE TABLE IF NOT EXISTS alert_state (
  alert_key         TEXT PRIMARY KEY,
  last_sent_at      TIMESTAMPTZ NOT NULL DEFAULT '1970-01-01',
  is_outage_active  BOOLEAN NOT NULL DEFAULT FALSE,
  outage_started_at TIMESTAMPTZ,
  pd_escalated      BOOLEAN NOT NULL DEFAULT FALSE
);

ALTER TABLE alert_state
  ADD COLUMN IF NOT EXISTS is_outage_active  BOOLEAN NOT NULL DEFAULT FALSE,
  ADD COLUMN IF NOT EXISTS outage_started_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS pd_escalated      BOOLEAN NOT NULL DEFAULT FALSE;

INSERT INTO alert_state (alert_key)
VALUES ('membership_outage')
ON CONFLICT (alert_key) DO NOTHING;

-- 3. Archive Table for Completed Jobs Older Than 90 Days (Workflow 4)
CREATE TABLE IF NOT EXISTS membership_jobs_archive (
  txn_id        TEXT PRIMARY KEY,
  email         TEXT NOT NULL,
  status        TEXT NOT NULL DEFAULT 'completed',
  retry_count   INT NOT NULL DEFAULT 0,
  next_retry_at TIMESTAMPTZ,
  last_error    TEXT,
  created_at    TIMESTAMPTZ NOT NULL,
  locked_at     TIMESTAMPTZ,
  archived_at   TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

ALTER TABLE membership_jobs_archive
  ADD COLUMN IF NOT EXISTS archived_at TIMESTAMPTZ NOT NULL DEFAULT NOW();

COMMIT;

-- ============================================================================
-- Partial Indexes (Executed outside transaction for zero-downtime creation)
-- ============================================================================

-- Accelerates Fetch Pending Jobs (pending branch) & Check Backlog Cleared
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_membership_jobs_pending_due
  ON membership_jobs (next_retry_at, created_at)
  WHERE status = 'pending';

-- Accelerates stale-lock recovery (processing branch) & Check Backlog Cleared
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_membership_jobs_processing_locked
  ON membership_jobs (locked_at)
  WHERE status = 'processing';

-- Accelerates /dlq list & DLQ count in Check Backlog Cleared
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_membership_jobs_dlq_created
  ON membership_jobs (created_at DESC)
  WHERE status = 'dlq';

-- Accelerates Weekly Archive & Prune (Workflow 4)
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_membership_jobs_completed_created
  ON membership_jobs (created_at)
  WHERE status = 'completed';
