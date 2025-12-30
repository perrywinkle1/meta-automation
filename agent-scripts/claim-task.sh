#!/bin/bash

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/swarm-protocol.sh"

SESSION="$1"
TASK="$2"
AGENT_ID="$3"

if claim_task "$SESSION" "$TASK" "$AGENT_ID"; then
    echo "claimed"
    exit 0
fi

echo "already-claimed"
exit 1
