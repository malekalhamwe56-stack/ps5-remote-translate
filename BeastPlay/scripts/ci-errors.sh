#!/bin/sh
# SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
# Usage: ci-errors.sh LOG. Puts the failing lines in one GitHub annotation, readable without the log.
found=$(grep -E 'error:|error |Undefined symbol|ld:|CMake Error|FAILED:|fatal:' "$1" | head -30)
[ -n "$found" ] || found=$(tail -30 "$1")
body=$(printf '%s\n' "$found" | cut -c1-300 | sed 's/%/%25/g' | awk '{printf "%s%%0A", $0}')
printf '::error::%s\n' "$body"
