#!/usr/bin/env bash
set -euo pipefail

: "${BEFORE_SHA:?}" "${GITHUB_SHA:?}" "${GITHUB_REPOSITORY:?}" "${RUNNER_TEMP:?}"
[[ "$BEFORE_SHA" =~ ^[0-9a-f]{40}$ ]]
if [[ "$BEFORE_SHA" == 0000000000000000000000000000000000000000 ]]; then
  exit 0
fi

source=Sources/RemindersCLI/Main.swift
cli_version() {
  sed -nE 's/^[[:space:]]+version: "([^"]+)",$/\1/p'
}

previous=$(git show "${BEFORE_SHA}:$source" | cli_version)
current=$(cli_version < "$source")
# v0.1.0 was the last release before the CLI reported its version.
previous=${previous:-0.1.0}
stable='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
if [[ ! "$previous" =~ $stable || ! "$current" =~ $stable ]]; then
  echo "Expected stable versions in $source." >&2
  exit 1
fi
if [[ "$previous" == "$current" || $(printf '%s\n' "$previous" "$current" | sort -V | head -n 1) == "$current" ]]; then
  exit 0
fi

notes=$(mktemp "$RUNNER_TEMP/reminders-release-notes.XXXXXX")
trap 'rm -f "$notes"' EXIT
awk -v heading="## $current" '
  /^## / { if (found) exit; found = ($0 == heading); next }
  found { print }
' CHANGELOG.md > "$notes"
if ! grep -q '[^[:space:]]' "$notes"; then
  echo "Missing changelog notes for $current." >&2
  exit 1
fi

release_tag="v$current"
tag_ref="refs/tags/$release_tag"
git_origin() {
  git -c credential.helper= -c 'credential.https://github.com.helper=!gh auth git-credential' "$@"
}
refs=$(git_origin ls-remote --tags origin "$tag_ref" "${tag_ref}^{}")
tag_commit=$(awk '$2 ~ /\^\{\}$/ { peeled = $1 } $2 !~ /\^\{\}$/ { tag = $1 } END { print peeled ? peeled : tag }' <<<"$refs")
if [[ -z "$tag_commit" ]]; then
  git_origin push origin "$GITHUB_SHA:$tag_ref"
elif [[ "$tag_commit" != "$GITHUB_SHA" ]]; then
  echo "Tag $release_tag points to $tag_commit, expected $GITHUB_SHA." >&2
  exit 1
fi

release_state() {
  gh release view "$release_tag" --repo "$GITHUB_REPOSITORY" --json isDraft,isImmutable,assets \
    --jq 'if (.assets | length) > 0 then "has-assets" elif .isDraft then "draft" elif .isImmutable then "immutable" else "mutable" end'
}

if ! state=$(release_state 2>/dev/null); then
  gh release create "$release_tag" --repo "$GITHUB_REPOSITORY" \
    --verify-tag --title "$release_tag" --notes-file "$notes"
elif [[ "$state" == draft ]]; then
  gh release edit "$release_tag" --repo "$GITHUB_REPOSITORY" \
    --title "$release_tag" --notes-file "$notes" --draft=false
fi

if [[ "$(release_state)" != immutable ]]; then
  echo "Expected an immutable source release with no attached assets. Check the repository's release settings." >&2
  exit 1
fi
