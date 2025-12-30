#!/bin/bash

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/swarm-protocol.sh"

SESSION="$1"
AGENT_ID="$2"
PATTERN_TYPE="$3"
PATTERN="$4"
FILE="$5"

broadcast_pattern "$SESSION" "$AGENT_ID" "$PATTERN_TYPE" "$PATTERN" "$FILE"
