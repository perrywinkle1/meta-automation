#!/bin/bash

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../lib/swarm-data.sh"

SESSION="$1"
TASK="$2"

if [[ -z "$SESSION" || -z "$TASK" ]]; then
    echo "Usage: fetch-data.sh <session> <task>" >&2
    exit 1
fi

data=$(get_task_data "$SESSION" "$TASK")
if [[ -n "$data" && "$data" != "(nil)" ]]; then
    echo "$data"
fi
