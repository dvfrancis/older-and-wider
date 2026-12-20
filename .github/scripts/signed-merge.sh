#!/usr/bin/env bash
# Puts the changed files on main through a pull request, with signed commits.
#
# Usage: signed-merge.sh <branch prefix> <commit title> <path>...
#
# The ruleset on main refuses a direct push and requires signed commits. A
# commit that git makes on the runner has no signature. Thus the script does
# not commit with git. It sends the changed files to the GraphQL mutation
# createCommitOnBranch, and GitHub signs that commit. Then the script opens a
# pull request and merges it with a squash merge. GitHub signs the squash
# commit too.
#
# The script writes the SHA of the squash commit to GITHUB_OUTPUT as "sha".
# Run it from the root of a checkout of main, after the update script has
# changed the files. It needs GH_TOKEN with contents: write and
# pull-requests: write.

set -euo pipefail

prefix="$1"
title="$2"
shift 2

repo="$GITHUB_REPOSITORY"
branch="${prefix}-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
base_sha="$(git rev-parse HEAD)"

# Find the changed files. A path that does not exist yet is ignored, for
# example the image folder in list mode.
existing=()
for path in "$@"; do
  if [ -e "$path" ] || [ -n "$(git ls-files -- "$path")" ]; then
    existing+=("$path")
  fi
done
if [ "${#existing[@]}" -eq 0 ]; then
  echo "::error::None of the paths exist: $*"
  exit 1
fi
git add -A -- "${existing[@]}"
changes="$(git diff --cached --name-status --no-renames)"
if [ -z "$changes" ]; then
  echo "::error::The update script reported a change, but no file changed."
  exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
: > "$work/additions.jsonl"
: > "$work/deletions.jsonl"
while IFS=$'\t' read -r status path; do
  if [ "$status" = "D" ]; then
    jq -cn --arg path "$path" '{path: $path}' >> "$work/deletions.jsonl"
  else
    base64 -w0 -- "$path" > "$work/contents.b64"
    jq -cn --arg path "$path" --rawfile contents "$work/contents.b64" \
      '{path: $path, contents: $contents}' >> "$work/additions.jsonl"
  fi
done <<< "$changes"

# Make the branch at the commit that the job checked out.
gh api "repos/$repo/git/refs" -f ref="refs/heads/$branch" -f sha="$base_sha" > /dev/null

# Make the signed commit on the branch.
jq -n \
  --arg query 'mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { oid } } }' \
  --arg repo "$repo" --arg branch "$branch" --arg head "$base_sha" --arg title "$title" \
  --slurpfile additions "$work/additions.jsonl" \
  --slurpfile deletions "$work/deletions.jsonl" \
  '{query: $query, variables: {input: {
      branch: {repositoryNameWithOwner: $repo, branchName: $branch},
      expectedHeadOid: $head,
      message: {headline: $title},
      fileChanges: {additions: $additions, deletions: $deletions}}}}' \
  > "$work/commit.json"
head_sha="$(gh api graphql --input "$work/commit.json" --jq '.data.createCommitOnBranch.commit.oid')"
if [ -z "$head_sha" ]; then
  echo "::error::GitHub did not make the commit on $branch."
  exit 1
fi
echo "Signed commit $head_sha on $branch"

number="$(gh api "repos/$repo/pulls" \
  -f title="$title" -f head="$branch" -f base=main \
  -f body="The $GITHUB_WORKFLOW workflow opened this pull request. Run: $GITHUB_SERVER_URL/$repo/actions/runs/$GITHUB_RUN_ID" \
  --jq .number)"
echo "Pull request #$number"

# GitHub needs a few seconds to calculate if the pull request can merge.
# Until then the value is null, which gh prints as an empty line.
mergeable=""
for attempt in $(seq 1 10); do
  mergeable="$(gh api "repos/$repo/pulls/$number" --jq '.mergeable // "unknown"')"
  [ "$mergeable" != "unknown" ] && break
  sleep 3
done
if [ "$mergeable" != "true" ]; then
  state="$(gh api "repos/$repo/pulls/$number" --jq '.mergeable_state')"
  echo "::error::Pull request #$number cannot merge (mergeable: $mergeable, state: $state). Merge it by hand."
  exit 1
fi

# The sha value stops the merge if the branch changed after the commit.
merge_sha="$(gh api -X PUT "repos/$repo/pulls/$number/merge" \
  -f merge_method=squash -f sha="$head_sha" \
  -f commit_title="$title (#$number)" -f commit_message="" \
  --jq .sha)"
echo "sha=$merge_sha" >> "$GITHUB_OUTPUT"
echo "Merged pull request #$number as $merge_sha" >> "$GITHUB_STEP_SUMMARY"
