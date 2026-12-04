#!/bin/zsh
# Runs a heavy command (a Swift build or test) without taking over the Mac: it waits while another command
# holding the same lock runs, and its processes get the utility QoS clamp so interactive apps stay responsive.
# Other projects share the queue by running their builds and tests through this script or the same lock file.
# Shares the lock with token-frog (voyage/scripts/swift-limited.sh). Usage: scripts/swift-limited.sh swift build --jobs 4
set -euo pipefail
zmodload zsh/system

lock="${SWIFT_HEAVY_LOCK:-/tmp/swift-heavy-$UID.lock}"
: >>| "$lock"
# -e keeps the lock open across exec, so it is held until the command itself exits, however it exits; exec also
# lets a timeout or Ctrl+C signal reach the command directly.
if ! zsystem flock -e -t 0 -f lock_fd "$lock" 2>/dev/null; then
  print -u2 "[swift-limited] Waiting for another build or test that holds $lock…"
  zsystem flock -e -f lock_fd "$lock"
fi

exec /usr/sbin/taskpolicy -c "${SWIFT_QOS_CLAMP:-utility}" "$@"
