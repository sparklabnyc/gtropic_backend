#!/usr/bin/env bash
# =============================================================================
# PRE-COMMIT HOOK: renv lockfile sync check
#
# This script checks whether renv.lock is in sync with the project's actual
# package usage. If it is out of sync, the commit is blocked w/a clear message.
#
# =============================================================================

set -euo pipefail

# Move to the repo root regardless of where git is called from
REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT"

echo "----------------------------------------------------------------------"
echo "renv pre-commit hook: checking renv.lock is in sync..."
echo "----------------------------------------------------------------------"

# Run renv::status() and capture whether it reports out-of-sync state.
# renv::status() exits 0 even when out of sync, so we parse its output.
STATUS_OUTPUT=$(Rscript -e "
  status <- renv::status()
  if (!status[['synchronized']]) {
    cat('OUT_OF_SYNC\n')
  } else {
    cat('OK\n')
  }
" 2>/dev/null)

if echo "$STATUS_OUTPUT" | grep -q "OUT_OF_SYNC"; then
    echo ""
    echo "❌ ERROR: renv.lock is out of sync with your project."
    echo ""
    echo "   You have installed or removed packages without updating the lockfile."
    echo "   Run the following in R, then re-stage renv.lock before committing:"
    echo ""
    echo "       renv::snapshot()"
    echo "       # then in your terminal:"
    echo "       git add renv.lock"
    echo ""
    exit 1
fi

echo "✅ renv.lock is in sync."
exit 0
