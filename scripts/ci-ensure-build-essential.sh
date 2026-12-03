#!/usr/bin/env bash
# Install the compiler package on Debian-based Linux runners that lack it.
set -euo pipefail

# Query the local dpkg database before contacting apt so a ready runner
# never downloads package indexes.
if status="$(dpkg-query -W -f='${db:Status-Status}' build-essential 2>/dev/null)" &&
    [[ "$status" == installed ]]; then
    exit 0
fi

sudo apt-get update
sudo apt-get install -y build-essential
