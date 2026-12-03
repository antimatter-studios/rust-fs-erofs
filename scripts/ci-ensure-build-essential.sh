#!/usr/bin/env bash
# Install the compiler package only on self-hosted Linux runners that lack it.
set -euo pipefail

if [[ "$RUNNER_OS" != Linux || "$RUNNER_ENVIRONMENT" != self-hosted ]]; then
    exit 0
fi

# The homelab image already ships this package. Query the local dpkg database
# before contacting apt so a ready runner never downloads package indexes.
if status="$(dpkg-query -W -f='${db:Status-Status}' build-essential 2>/dev/null)" &&
    [[ "$status" == installed ]]; then
    exit 0
fi

sudo apt-get update
sudo apt-get install -y build-essential
