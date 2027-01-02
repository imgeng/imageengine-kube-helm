# Chart tests: see scripts/test-charts.sh.
.PHONY: test golden

# Lint, render, validate and check every value set in tests/values/, and
# compare each render with its golden file.
test:
	scripts/test-charts.sh

# Rewrite the golden renders after an intended change; review the diff.
golden:
	scripts/test-charts.sh --update
