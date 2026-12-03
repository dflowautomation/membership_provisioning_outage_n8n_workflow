# Resilient Membership Provisioning Automation (n8n + PostgreSQL)

A production-ready, event-driven membership provisioning suite built on **n8n** and **PostgreSQL**. Engineered for zero data loss during downstream API outages, strict webhook idempotency, safe concurrent job claiming, deduplicated Slack/PagerDuty incident management, and RBAC-protected Dead-Letter Queue (DLQ) operations.

---

## Repository Structure

```text
.
├── README.md
├── .env.example
├── .gitignore
├── sql/
│   ├── 001_membership_automation_setup.sql
│   ├── 001_membership_automation_rollback.sql
│   └── reset_membership_test_data.sql
├── tests/
│   ├── run_all_tests.sh
│   ├── test_slack_dlq.sh
│   └── test_stripe_webhook.sh
└── workflows/
    ├── 01_payment_capture_member_ux.json
    ├── 02_self_healing_provisioning_worker.json
    ├── 03_dlq_inspector_replay.json
    └── 04_weekly_archive_prune.json
```

---

## Interactive Architecture Flowchart

> GitHub renders this Mermaid diagram natively with interactive pan and zoom controls.

```mermaid
flowchart TD
    classDef trigger fill:#1e293b,stroke:#38bdf8,stroke-width:2px,color:#f8fafc
    classDef db fill:#0f172a,stroke:#818cf8,stroke-width:2px,color:#e0e7ff
    classDef success fill:#064e3b,stroke:#34d399,stroke-width:2px,color:#ecfdf5
    classDef alert fill:#7f1d1d,stroke:#f87171,stroke-width:2px,color:#fef2f2
    classDef sec fill:#451a03,stroke:#fbbf24,stroke-width:2px,color:#fffbeb

    subgraph WF1["Workflow 1: Payment Capture & Member UX"]
        S_WH["Stripe Webhook<br/>POST /webhook/payment-succeeded"]:::trigger
        S_VER{"HMAC-SHA256 &<br/>300s Replay Check"}:::sec
        S_401["Return 401 Unauthorized"]:::alert
        S_INS[("Postgres: INSERT INTO membership_jobs<br/>ON CONFLICT (txn_id) DO NOTHING")]:::db
        S_200["Return 200 OK to Stripe"]:::success
        S_NEW{"New Row<br/>Inserted?"}
        S_MAIL["Send Payment Receipt Email<br/>(Deduplicated)"]:::success

        S_WH --> S_VER
        S_VER -- Invalid / Expired --> S_401
        S_VER -- Valid --> S_INS
        S_INS --> S_200
        S_INS --> S_NEW
        S_NEW -- Yes --> S_MAIL
    end

    subgraph WF2["Workflow 2: Self-Healing Provisioning Worker"]
        W_CRON["Cron Trigger<br/>Every 1 Minute"]:::trigger
        W_CLAIM[("Claim up to 20 Jobs<br/>FOR UPDATE SKIP LOCKED<br/>+ 5m Stale-Lock Reclaim")]:::db
        W_API{"POST Membership API<br/>(Idempotency-Key: txn_id)"}

        W_DONE[("Mark status = 'completed'")]:::db
        W_WELC["Send Welcome Email"]:::success
        W_CLR[("Check Backlog Cleared &<br/>Reset alert_state")]:::db
        W_REC_SLK["Slack: System Recovered"]:::success
        W_PD_CHK{"Was PagerDuty<br/>Escalated?"}
        W_PD_RES["PagerDuty: Auto-Resolve<br/>(Events API v2)"]:::success

        W_BACK["Calculate Exponential Backoff<br/>2^n min (Max 5 Retries -> dlq)"]
        W_RETRY[("Update retry_count,<br/>next_retry_at / status")]:::db
        W_SLK_CD[("Check 15m Alert Cooldown<br/>& Stamp outage_started_at")]:::db
        W_SLK_AL["Slack: Deduplicated<br/>Outage Alert (#ops-alerts)"]:::alert
        W_PD_ESC[("Check Outage >= 15m &<br/>pd_escalated = FALSE")]:::db
        W_PD_TRG["PagerDuty: Trigger Critical<br/>Incident (Events API v2)"]:::alert

        W_CRON --> W_CLAIM --> W_API
        W_API -- 2xx Success --> W_DONE
        W_DONE --> W_WELC
        W_DONE --> W_CLR
        W_CLR --> W_REC_SLK
        W_CLR --> W_PD_CHK
        W_PD_CHK -- Yes --> W_PD_RES

        W_API -- Error / Timeout --> W_BACK --> W_RETRY
        W_RETRY --> W_SLK_CD --> W_SLK_AL
        W_RETRY --> W_PD_ESC --> W_PD_TRG
    end

    subgraph WF3["Workflow 3: DLQ Inspector & Replay (RBAC)"]
        SL_WH["Slack Slash Command<br/>POST /webhook/dlq-command"]:::trigger
        SL_VER{"HMAC-SHA256 &<br/>300s Replay Check"}:::sec
        SL_401["Return 401 Unauthorized"]:::alert
        SL_CMD{"Command Type"}
        SL_LIST[("SELECT up to 20<br/>status = 'dlq'")]:::db
        SL_RBAC{"RBAC Check:<br/>Admin User OR<br/>Ops Channel?"}:::sec
        SL_DENY["Return 200 OK<br/>(Ephemeral Denial)"]:::alert
        SL_REP[("UPDATE status = 'pending',<br/>retry_count = 0")]:::db

        SL_WH --> SL_VER
        SL_VER -- Invalid / Expired --> SL_401
        SL_VER -- Valid --> SL_CMD
        SL_CMD -- "/dlq list" --> SL_LIST
        SL_CMD -- "/dlq replay <txn_id|all>" --> SL_RBAC
        SL_RBAC -- Unauthorized --> SL_DENY
        SL_RBAC -- Authorized --> SL_REP
    end

    subgraph WF4["Workflow 4: Weekly Archive & Prune"]
        A_CRON["Cron Trigger<br/>Sundays 3:00 AM"]:::trigger
        A_MOVE[("Move completed > 90 Days<br/>to membership_jobs_archive<br/>(1,000-row batches + 2s pause)")]:::db
        A_CRON --> A_MOVE
    end
```

---

## Core Architecture & Resilience Design

* **Durable Event Queue:** Stripe payment webhooks are persisted atomically to PostgreSQL (`membership_jobs`) keyed by `txn_id` (`ON CONFLICT DO NOTHING`) before any downstream API call occurs.
* **Strict Idempotency:** Duplicate Stripe webhook deliveries return `200 OK` without inserting duplicate rows or sending a second payment receipt email. Outbound membership API calls include `Idempotency-Key: <txn_id>`.
* **Safe Concurrent Processing:** Workflow 2 claims up to 20 due jobs per minute using `FOR UPDATE SKIP LOCKED`, transitioning them to `processing` with a `locked_at` timestamp. Stale locks older than 5 minutes are automatically reclaimed.
* **Self-Healing Backoff & DLQ:** Failed provisioning attempts back off exponentially (`2^n` minutes: 2m, 4m, 8m, 16m, 32m). After 5 failed attempts, jobs move to `dlq` for manual inspection and replay.
* **Deduplicated Alerting & 15-Minute PagerDuty Escalation:** Outage alerts to `#ops-alerts` are muted for 15 minutes via `alert_state`. If an outage remains active for 15+ minutes, Workflow 2 triggers a single PagerDuty incident (`dedup_key: "membership-provisioning-outage"`). Once the backlog clears, Workflow 2 posts a single recovery alert to Slack and auto-resolves the PagerDuty incident.
* **Zero-Trust Webhooks & RBAC:** Both Stripe and Slack endpoints enforce HMAC-SHA256 signature verification and reject timestamps older than 300 seconds (`401 Unauthorized`). Read-only `/dlq list` is open to any user, while mutating `/dlq replay` commands require an allowlisted admin Slack user ID or execution inside the designated ops channel.

---

## Environment Variables & n8n Credentials

### Required n8n Environment Variables

Configure these in your n8n environment (see `.env.example`) and restart n8n:

| Variable | Required | Description |
| :--- | :---: | :--- |
| `STRIPE_WEBHOOK_SECRET` | Yes | Stripe webhook signing secret (`whsec_...`) |
| `SLACK_SIGNING_SECRET` | Yes | Slack App signing secret for `/dlq` verification |
| `SLACK_ADMIN_USER_IDS` | Yes | Comma-separated Slack user IDs authorized to run `/dlq replay` |
| `SLACK_OPS_CHANNEL_ID` | Yes | Slack channel ID authorized to run `/dlq replay` |
| `PAGERDUTY_ROUTING_KEY` | Yes | PagerDuty Events API v2 integration key |
| `NODE_FUNCTION_ALLOW_BUILTIN` | Self-hosted | Set to `crypto` so Code nodes can import Node's built-in `crypto` module |

### Required n8n Credentials

* **Postgres:** Read/write access to the database hosting `membership_jobs`, `alert_state`, and `membership_jobs_archive`.
* **Gmail (or SMTP):** Sender account for payment receipts (Workflow 1) and welcome emails (Workflow 2).
* **Slack Bot Token:** Bot token with `chat:write` scope invited to `#ops-alerts`.

---

## Database Schema & SQL Migrations

| File | Purpose | Safety Guard |
| :--- | :--- | :--- |
| `sql/001_membership_automation_setup.sql` | Idempotent creation of `membership_jobs`, `alert_state` (with PagerDuty columns), `membership_jobs_archive`, and 4 partial indexes (`CONCURRENTLY`). | Safe to re-run (`IF NOT EXISTS` / `ON CONFLICT DO NOTHING`) |
| `sql/reset_membership_test_data.sql` | Truncates `membership_jobs` & `membership_jobs_archive` and resets `alert_state` (`outage_started_at = NULL`, `pd_escalated = FALSE`). | Aborts if database name contains `prod` |
| `sql/001_membership_automation_rollback.sql` | Drops all 4 partial indexes and all 3 tables for clean staging teardowns. | Aborts if database name contains `prod` |

---

## n8n Workflows

| File | Trigger | Key Responsibilities |
| :--- | :--- | :--- |
| `workflows/01_payment_capture_member_ux.json` | `POST /webhook/payment-succeeded` | Verifies Stripe HMAC-SHA256 signature & 300s window, logs `txn_id` idempotently, returns `200 OK`, and sends a single receipt email. |
| `workflows/02_self_healing_provisioning_worker.json` | Cron (Every 1 min) | Claims up to 20 jobs (`FOR UPDATE SKIP LOCKED`), calls membership API, marks `completed` + sends Welcome Email, manages backoff/DLQ, deduplicates Slack alerts, escalates to PagerDuty after 15m, and auto-resolves on recovery. |
| `workflows/03_dlq_inspector_replay.json` | `POST /webhook/dlq-command` | Verifies Slack HMAC-SHA256 signature & 300s window, serves `/dlq list`, and enforces RBAC on `/dlq replay <txn_id|all>` (ephemeral denial for unauthorized callers). |
| `workflows/04_weekly_archive_prune.json` | Cron (Sundays 3:00 AM) | Moves `completed` jobs older than 90 days into `membership_jobs_archive` in 1,000-row locked batches with a 2-second pause between batches. |

---

## Step-by-Step Deployment & Setup Guide

### 1. Set n8n Environment Variables
Add all required environment variables from `.env.example` to your n8n instance and **restart n8n** so `NODE_FUNCTION_ALLOW_BUILTIN=crypto` and secrets take effect.

### 2. Configure n8n Credentials
In n8n, navigate to **Credentials → Add Credential** and configure:
* **Postgres** (read/write access to your target database)
* **Gmail / SMTP** (for receipts and welcome emails)
* **Slack Bot Token** (invited to `#ops-alerts`)

### 3. Run the Postgres Migration & Verify Seed Data
```bash
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f sql/001_membership_automation_setup.sql
psql "$DATABASE_URL" -c "SELECT * FROM alert_state;"
```
Confirm `alert_key = 'membership_outage'` exists with `is_outage_active = false` and `pd_escalated = false`.

### 4. Import All 4 n8n Workflows
Import each JSON file from `workflows/` into n8n (**Workflows → Add Workflow → Import from File**).

### 5. Attach Credentials & Update Production Endpoints
Bind your Postgres, Gmail/SMTP, and Slack credentials to every matching node across all four workflows. In **Workflow 2**:
* Replace `https://api.your-membership-system.com/v1/members` in **Create Member Record** with your live membership API endpoint and attach any required auth headers.
* Confirm `#ops-alerts` on all Slack nodes.
* Toggle all four workflows to **Active**.

### 6. Configure Stripe and Slack Webhooks
* **Stripe Dashboard → Developers → Webhooks → Add endpoint:**
  * **Endpoint URL:** `https://your-n8n-domain.com/webhook/payment-succeeded`
  * **Events:** `checkout.session.completed` (or `payment_intent.succeeded`)
* **Slack App Dashboard → Slash Commands → Create New Command:**
  * **Command:** `/dlq`
  * **Request URL:** `https://your-n8n-domain.com/webhook/dlq-command`

### 7. Run Automated Tests (Workflows 1 & 3 + DB Reset)
```bash
chmod +x tests/test_stripe_webhook.sh tests/test_slack_dlq.sh tests/run_all_tests.sh

DATABASE_URL="postgres://user:pass@localhost:5432/staging_db" \
N8N_BASE_URL="https://your-n8n-domain.com" \
STRIPE_WEBHOOK_SECRET="whsec_your_real_secret" \
SLACK_SIGNING_SECRET="your_real_signing_secret" \
ADMIN_USER_ID="U0123ABCD" \
OPS_CHANNEL_ID="C0123OPS" \
./tests/run_all_tests.sh
```

### 8. Simulate a Membership API Outage & PagerDuty Escalation (Workflow 2)
1. Temporarily point **Create Member Record** in Workflow 2 to an invalid URL or an endpoint returning `500`.
2. Wait 1 minute and confirm `retry_count` increments, `next_retry_at` advances with exponential backoff, and one outage alert posts to `#ops-alerts`.
3. Once the outage exceeds 15 minutes, confirm a single PagerDuty incident triggers (`pd_escalated = TRUE`).
4. Restore the valid membership API URL and confirm `status` becomes `completed`, the Welcome Email sends, `#ops-alerts` posts a recovery message, and PagerDuty auto-resolves.

### 9. Dry-Run Workflow 4 (Archive & Prune)
Open **Workflow 4** in n8n and click **Test workflow** once manually to verify zero SQL errors and a clean exit.
