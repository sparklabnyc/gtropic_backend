#!/usr/bin/env bash
# =============================================================================
# PRE-COMMIT HOOK: R style check
#
# Runs styler::style_dir() on the repo root.
# Blocks the commit if any files are reformatted (i.e. were not style-
# conformant). styler rewrites the files in place — re-stage and retry.
#
# =============================================================================
set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT"

echo "----------------------------------------------------------------------"
echo "r-styler hook: running styler::style_dir()..."
echo "----------------------------------------------------------------------"

STYLE_OUTPUT=$(Rscript --vanilla -e "
  if (!requireNamespace('styler', quietly = TRUE)) {
    cat('MISSING_STYLER\n')
    quit(status = 0)
  }
  result <- styler::style_dir()
  changed <- sum(result[['changed']], na.rm = TRUE)
  cat(changed, '\n')
" 2>/dev/null)

if echo "$STYLE_OUTPUT" | grep -q "MISSING_STYLER"; then
  echo ""
  echo "⚠️  WARNING: styler is not installed — skipping style check."
  echo "   Install it with: install.packages('styler')"
  echo ""
else
  CHANGED=$(echo "$STYLE_OUTPUT" | tail -1 | tr -d '[:space:]')
  if [ "$CHANGED" != "0" ]; then
    echo ""
    echo "❌ ERROR: styler reformatted $CHANGED file(s)."
    echo ""
    echo "   styler has already rewritten the files on disk. Review the changes,"
    echo "   re-stage them, and try committing again:"
    echo ""
    echo "       git diff          # review styler's changes"
    echo "       git add -u        # re-stage the reformatted files"
    echo "       git commit        # retry the commit"
    echo ""
    exit 1
  else
    echo "✅ styler: all files are style-conformant."
  fi
fi

exit 0
