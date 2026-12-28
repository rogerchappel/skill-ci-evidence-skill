#!/usr/bin/env bash
set -euo pipefail

# Keep external package operations bounded so a stalled registry or consumer
# install cannot leave the CI job waiting indefinitely.
command_timeout="${PACKAGE_SMOKE_TIMEOUT:-120s}"
package_dir="$(mktemp -d)"
trap 'rm -rf "$package_dir"' EXIT

package_file="$(perl -e 'alarm shift; exec @ARGV' "${command_timeout%s}" npm pack --pack-destination "$package_dir" | tail -n 1)"
tar -tzf "$package_dir/$package_file" | sed 's#^package/##' | sort > "$package_dir/manifest.txt"
for runtime_file in dist/index.js dist/index.d.ts dist/cli.js dist/cli.d.ts; do
  grep -Fx "$runtime_file" "$package_dir/manifest.txt" >/dev/null
done
if grep -E '^dist/test/' "$package_dir/manifest.txt"; then
  echo "compiled tests must not be published" >&2
  exit 1
fi
unexpected_dist="$(grep '^dist/' "$package_dir/manifest.txt" | grep -Ev '^dist/(index|cli)\.(js|d\.ts)$' || true)"
if [[ -n "$unexpected_dist" ]]; then
  echo "unexpected compiled artifacts in package:" >&2
  echo "$unexpected_dist" >&2
  exit 1
fi
consumer_dir="$package_dir/consumer"
mkdir "$consumer_dir"
cd "$consumer_dir"
npm init --yes >/dev/null
perl -e 'alarm shift; exec @ARGV' "${command_timeout%s}" npm install --ignore-scripts "$package_dir/$package_file" >/dev/null
node --input-type=module <<'EOF'
import { checkEvidence, validateEvidenceReport } from 'skill-ci-evidence-skill';

const report = {
  repo: '/tmp/example',
  packageName: 'example-skill',
  version: '1.0.0',
  scripts: ['check', 'test', 'smoke'],
  files: ['SKILL.md', 'docs/PRD.md', 'docs/TASKS.md', 'fixtures'],
  checks: {
    'npm run check': 'passed',
    'npm test': 'passed',
    'npm run smoke': 'passed',
    'npm pack --dry-run': 'passed'
  },
  warnings: [],
  missing: [],
  invalid: []
};

if (validateEvidenceReport(report) !== report) {
  throw new Error('installed validateEvidenceReport did not return its validated report');
}
if (checkEvidence(report).length !== 0) {
  throw new Error('installed checkEvidence rejected valid evidence');
}
EOF
npx --no-install skill-ci-evidence collect \
  --repo node_modules/skill-ci-evidence-skill/fixtures/passing-skill \
  --log node_modules/skill-ci-evidence-skill/fixtures/release-check.log \
  --json evidence.json
npx --no-install skill-ci-evidence check evidence.json

mkdir declared-only
cat > declared-only/package.json <<'EOF'
{
  "name": "declared-only",
  "version": "0.1.0",
  "scripts": {
    "check": "echo check",
    "test": "echo test",
    "smoke": "echo smoke"
  },
  "files": ["SKILL.md", "docs/PRD.md", "docs/TASKS.md", "fixtures"]
}
EOF
npx --no-install skill-ci-evidence collect \
  --repo declared-only \
  --log node_modules/skill-ci-evidence-skill/fixtures/release-check.log \
  --json declared-only.json
if npx --no-install skill-ci-evidence check declared-only.json >declared-only.out 2>declared-only.err; then
  echo "installed CLI accepted declared but nonexistent required paths" >&2
  exit 1
fi
grep -F 'required path missing: SKILL.md' declared-only.err
grep -F 'required path missing: docs/PRD.md' declared-only.err
grep -F 'required path missing: docs/TASKS.md' declared-only.err
grep -F 'required path missing: fixtures' declared-only.err

for case_name in failed mention incomplete malformed valid-malformed malformed-only-duplicate duplicate; do
  case "$case_name" in
    failed) printf '%s\n' 'npm run check :: exit 2' > "$case_name.log" ;;
    mention) printf '%s\n' 'expected: npm run check :: exit 0' > "$case_name.log" ;;
    incomplete) printf '%s\n' 'npm run check PASS' > "$case_name.log" ;;
    malformed) printf '%s\n' 'npm run check :: exit nope' > "$case_name.log" ;;
    valid-malformed) printf '%s\n' 'npm run check :: exit 0' 'npm run check :: exit nope' > "$case_name.log" ;;
    malformed-only-duplicate) printf '%s\n' 'npm run check :: exit nope' 'npm run check :: exit invalid' > "$case_name.log" ;;
    duplicate) printf '%s\n' 'npm run check :: exit 0' 'npm run check :: exit 0' > "$case_name.log" ;;
  esac
  npx --no-install skill-ci-evidence collect \
    --repo node_modules/skill-ci-evidence-skill/fixtures/passing-skill \
    --log "$case_name.log" \
    --json "$case_name.json"
  if npx --no-install skill-ci-evidence check "$case_name.json" >"$case_name.out" 2>"$case_name.err"; then
    echo "installed CLI accepted $case_name evidence" >&2
    exit 1
  fi
  grep -F 'required release command did not pass: npm run check' "$case_name.err"
done
