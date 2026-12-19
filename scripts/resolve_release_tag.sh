#!/usr/bin/env bash
# Called on the CD workflow's main checkout. A manual rehearsal may use an unused version.
set -euo pipefail
if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "Usage: $0 vMAJOR.MINOR.PATCH [PUSHED_SHA]" >&2
  exit 2
fi
tag="$1"
pushed="${2:-}"
[[ "$tag" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || {
  echo 'Invalid release tag' >&2
  exit 1
}
ref="refs/tags/$tag"
commit="$(git rev-parse HEAD)"
object="$(git ls-remote --refs origin "$ref" | cut -f1)"
if [[ -n "$object" ]]; then
  [[ "$(git rev-parse --verify "$ref")" == "$object" ]] || {
    echo 'Remote tag changed' >&2
    exit 1
  }
  tagged="$(git rev-parse --verify "$ref^{commit}")"
  git merge-base --is-ancestor "$tagged" "$commit" || {
    echo 'Release commit must belong to main' >&2
    exit 1
  }
  [[ -z "$pushed" || "$pushed" == "$object" || "$pushed" == "$tagged" ]] || {
    echo 'Pushed tag changed' >&2
    exit 1
  }
  commit="$tagged"
elif [[ -n "$pushed" ]] || git show-ref --verify --quiet "$ref"; then
  echo 'Release tag is missing from origin' >&2
  exit 1
fi
printf 'commit=%s\nobject=%s\n' "$commit" "$object"
