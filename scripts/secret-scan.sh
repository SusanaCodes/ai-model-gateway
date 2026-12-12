#!/usr/bin/env bash
# Local secret scan with Gitleaks, mirroring .github/workflows/security-hygiene.yml.
#
# Two scans:
#   1. "tracked set": every file Git would commit (tracked plus untracked and
#      not ignored), copied to a temporary directory and scanned. This is what
#      CI will see. Any finding here is a real problem.
#   2. "full tree": the whole working directory including gitignored files
#      such as .env, .env.aws and .keys/. Findings here are expected for those
#      files and confirm both that the scanner detects the material and that
#      the ignore rules are what keep it out of the repository.
# Output is redacted; no matched value is printed. Exit 1 if the tracked set
# has findings, otherwise 0.
set -euo pipefail
cd "$(dirname "$0")/.."

command -v gitleaks >/dev/null || { echo "error: gitleaks not installed (brew install gitleaks)" >&2; exit 2; }
echo "gitleaks $(gitleaks version)"

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
git ls-files -z --cached --others --exclude-standard | while IFS= read -r -d '' f; do
  mkdir -p "$stage/$(dirname "$f")"; cp "$f" "$stage/$f"
done
echo "== scan 1: files Git would commit ($(find "$stage" -type f | wc -l | tr -d ' ') files) =="
if gitleaks dir "$stage" --redact --ignore-gitleaks-allow --no-banner --exit-code 1; then
  echo "PASS  no secrets in the tracked set"; tracked=0
else
  echo "FAIL  secrets detected in files Git would commit"; tracked=1
fi

echo "== scan 2: full working tree, including gitignored files =="
report="$(mktemp)"
set +e
gitleaks dir . --redact --ignore-gitleaks-allow --no-banner --exit-code 1 --report-format json --report-path "$report" >/dev/null 2>&1
rc=$?
set -e
if [[ $rc -eq 0 ]]; then
  echo "INFO  no findings anywhere in the working tree"
else
  echo "INFO  findings in gitignored files only (expected), by file:"
  jq -r '.[].File' "$report" | sort | uniq -c | sed 's/^/        /'
  while IFS= read -r f; do
    rel="${f#"$PWD/"}"
    if ! git check-ignore -q "$rel"; then echo "FAIL  finding in non-ignored file: $rel"; tracked=1; fi
  done < <(jq -r '.[].File' "$report" | sort -u)
fi
rm -f "$report"
exit $tracked
