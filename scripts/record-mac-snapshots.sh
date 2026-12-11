#!/usr/bin/env bash
# Re-records the Mac snapshot references on GitHub's macOS runner, the same
# machine that checks them on every PR, and unpacks the changed images into
# this checkout for you to review and commit.
#
#   scripts/record-mac-snapshots.sh [branch]
#
# Run it after GitHub updates its macOS image (every Mac snapshot then fails
# at once), or on a branch whose change is meant to look different. The
# branch (default: the current one) must already be pushed: the recording run
# builds what GitHub has, not your working tree.
#
# It starts the CI workflow with record_mac_snapshots, which runs only the
# two Mac jobs and takes about 15 minutes. Those jobs end red, because every
# re-recorded snapshot counts as a failure; the images are what matters.
set -euo pipefail
cd "$(dirname "$0")/.."

branch="${1:-$(git rev-parse --abbrev-ref HEAD)}"
# Every gh call goes to the repository behind `origin`, the one the branch
# is checked against below (gh's own default can be the upstream of a fork).
repo=$(gh repo view "$(git remote get-url origin)" --json nameWithOwner --jq .nameWithOwner)
git fetch --quiet origin "$branch"
if [ -z "${1:-}" ] && [ "$(git rev-parse HEAD)" != "$(git rev-parse "origin/$branch")" ]; then
  echo "HEAD is not what origin/$branch has: push first, so the runner records what you have." >&2
  exit 1
fi
sha=$(git rev-parse "origin/$branch")

started=$(date -u +%Y-%m-%dT%H:%M:%SZ)
gh workflow run ci.yml -R "$repo" --ref "$branch" -f record_mac_snapshots=true
echo "Started a recording run on $branch ($sha); waiting for GitHub to list it..."

run=""
for _ in $(seq 1 30); do
  sleep 5
  run=$(gh run list -R "$repo" --workflow ci.yml --event workflow_dispatch --branch "$branch" --limit 5 \
          --json databaseId,headSha,createdAt \
          --jq "[.[] | select(.headSha == \"$sha\" and .createdAt >= \"$started\")][0].databaseId // empty")
  [ -n "$run" ] && break
done
if [ -z "$run" ]; then
  echo "The recording run did not show up; look for it under Actions > CI." >&2
  exit 1
fi

gh run watch -R "$repo" "$run" --interval 30 > /dev/null || true

dir=$(mktemp -d "${TMPDIR:-/tmp}/mac-snapshots.XXXXXX")
if ! gh run download -R "$repo" "$run" -n mac-snapshots-shared -n mac-snapshots-app -D "$dir"; then
  echo "Run $run uploaded no snapshots; it probably failed before the tests ran:" >&2
  gh run view -R "$repo" "$run" >&2
  exit 1
fi
for tarball in "$dir"/*/mac-snapshots.tar; do
  tar -xf "$tarball"
done
rm -rf "$dir"

echo "Re-recorded snapshots from run $run:"
git status --short -- ':(glob)**/__Snapshots__/**'
echo "Look through them (git diff shows changed images in most Git apps), then commit them."
