#!/bin/bash

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/swarm-data.sh"

SESSION="$1"
TASK="$2"
DATA_FILE="$3"

if [[ -z "$SESSION" || -z "$TASK" || -z "$DATA_FILE" ]]; then
    echo "Usage: store-data.sh <session> <task> <data-file>" >&2
    exit 1
fi

if [[ ! -f "$DATA_FILE" ]]; then
    echo "Data file not found: $DATA_FILE" >&2
    exit 1
fi

DATA_PAYLOAD=$(cat "$DATA_FILE")
set_task_data "$SESSION" "$TASK" "$DATA_PAYLOAD"
