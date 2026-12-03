#!/usr/bin/env bash
set -euo pipefail

# --- Required Environment Variables ---
: "${DATABASE_URL:?Set DATABASE_URL (e.g., postgres://user:pass@localhost:5432/staging_db)}"
: "${N8N_BASE_URL:?Set N8N_BASE_URL (e.g., https://your-n8n-domain.com)}"
: "${STRIPE_WEBHOOK_SECRET:?Set STRIPE_WEBHOOK_SECRET (whsec_...)}"
: "${SLACK_SIGNING_SECRET:?Set SLACK_SIGNING_SECRET}"

# Optional overrides for Slack RBAC tests
ADMIN_USER_ID="${ADMIN_USER_ID:-U0123ABCD}"
OPS_CHANNEL_ID="${OPS_CHANNEL_ID:-C0123OPS}"
TEST_TXN_ID="${TEST_TXN_ID:-pi_test_123456}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESET_SQL="${SCRIPT_DIR}/../sql/reset_membership_test_data.sql"

if [[ ! -f "$RESET_SQL" ]]; then
  RESET_SQL="${SCRIPT_DIR}/reset_membership_test_data.sql"
fi

echo "=========================================="
echo "1/3: Resetting Postgres test data..."
echo "=========================================="
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f "$RESET_SQL"

echo ""
echo "=========================================="
echo "2/3: Running Stripe webhook tests (Workflow 1)..."
echo "=========================================="
WEBHOOK_URL="${N8N_BASE_URL%/}/webhook/payment-succeeded" \
STRIPE_WEBHOOK_SECRET="$STRIPE_WEBHOOK_SECRET" \
bash "${SCRIPT_DIR}/test_stripe_webhook.sh"

echo ""
echo "=========================================="
echo "3/3: Running Slack /dlq tests (Workflow 3)..."
echo "=========================================="
WEBHOOK_URL="${N8N_BASE_URL%/}/webhook/dlq-command" \
SLACK_SIGNING_SECRET="$SLACK_SIGNING_SECRET" \
ADMIN_USER_ID="$ADMIN_USER_ID" \
OPS_CHANNEL_ID="$OPS_CHANNEL_ID" \
TEST_TXN_ID="$TEST_TXN_ID" \
bash "${SCRIPT_DIR}/test_slack_dlq.sh"

echo ""
echo "=========================================="
echo "All test suites completed successfully."
echo "=========================================="
