# =============================================================================
# lintr configuration file
# =============================================================================
# Exclusions that will silence lintr throwing [object_usage_linter] tantrums
# over known global bindings I know will be in scope at runtime due to e.g.
# sourced helpers
linters <- lintr::linters_with_defaults(
  object_usage_linter = NULL
)
