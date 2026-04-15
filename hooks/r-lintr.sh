#!/usr/bin/env bash
# =============================================================================
# PRE-COMMIT HOOK: R linting (lintr + renv)
# =============================================================================
set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT"

echo "----------------------------------------------------------------------"
echo "r-lintr hook: running lintr::lint_dir() (via renv)"
echo "----------------------------------------------------------------------"

run_lintr() {
  Rscript --vanilla -e "
    # Ensure we're in project root
    setwd('$REPO_ROOT')

    # Activate renv properly
    if (requireNamespace('renv', quietly = TRUE)) {
      renv::load(project = getwd())
    } else {
      cat('⚠️  renv not available, skipping lint.\n')
      quit(status = 0)
    }

    if (!requireNamespace('lintr', quietly = TRUE)) {
      cat('⚠️  lintr not installed in renv, skipping lint.\n')
      quit(status = 0)
    }

    lints <- lintr::lint_dir()

    if (length(lints) > 0) {
      print(lints)
      quit(status = 1)
    } else {
      cat('OK\n')
    }
  "
}

if run_lintr; then
  echo "✅ lintr: no issues found."
else
  echo ""
  echo "❌ ERROR: lintr found issues in your R code."
  echo ""
  echo "   Fix the problems above, re-stage your files, and try again."
  echo "   To skip this check (not recommended): git commit --no-verify"
  echo ""
  exit 1
fi

exit 0
