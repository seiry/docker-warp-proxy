#!/usr/bin/env bash
# Prints baseline=<image> and candidate=<image> for $GITHUB_OUTPUT. The baseline is the image of
# the newest release published before TAG (or the newest release when TAG is empty).
# Env: REPO (owner/name), IMAGE (registry/owner/name), TAG, CANDIDATE, BASELINE, all optional but REPO.
set -euo pipefail

REPO=${REPO:?set REPO to owner/name}
IMAGE=${IMAGE:-ghcr.io/${REPO%%/*}/cloudflare-warp-proxy}
TAG=${TAG:-}
CANDIDATE=${CANDIDATE:-}
BASELINE=${BASELINE:-}

image_for() { echo "$IMAGE:${1#v}"; }

if [[ -z $CANDIDATE ]]; then
	[[ -n $TAG ]] || {
		echo "set TAG or CANDIDATE" >&2
		exit 1
	}
	CANDIDATE=$(image_for "$TAG")
fi

if [[ -z $BASELINE ]]; then
	releases=$(gh release list -R "$REPO" -L 100 --exclude-drafts --json tagName,publishedAt \
		--jq 'sort_by(.publishedAt) | reverse | .[].tagName')
	if [[ -n $TAG ]] && grep -qx "$TAG" <<<"$releases"; then
		releases=$(sed -n "/^$TAG\$/,\$p" <<<"$releases" | tail -n +2)
	fi
	while read -r tag; do
		[[ -n $tag && $tag != "$TAG" ]] || continue
		if docker manifest inspect "$(image_for "$tag")" >/dev/null 2>&1; then
			BASELINE=$(image_for "$tag")
			break
		fi
		echo "release $tag has no image $(image_for "$tag"), trying an older one" >&2
	done <<<"$releases"
	[[ -n $BASELINE ]] || {
		echo "no earlier release with a published image" >&2
		exit 1
	}
fi

echo "baseline=$BASELINE"
echo "candidate=$CANDIDATE"
