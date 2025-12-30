#!/bin/bash

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/swarm-protocol.sh"

SESSION="$1"
AGENT_ID="$2"
TASK="$3"
STATUS="$4"

report_heartbeat "$SESSION" "$AGENT_ID" "$TASK" "$STATUS"
