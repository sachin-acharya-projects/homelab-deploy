#!/usr/bin/env bash
# Step 4: log in to the registry with a throwaway Docker config, build every image, push it.
# In dry-run mode: build only, no login, no push.
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"
state=${HD_STATE:?}
[[ -s $state/images.tsv ]] || { note "no images to build"; exit 0; }
dry=false; is_true "${HD_DRY_RUN:-}" && dry=true
registry=$(cat "$state/registry"); tag=$(cat "$state/tag")

# Credentials live only in this job-local config, removed by the cleanup step.
export DOCKER_CONFIG="$state/docker-config"
if ! $dry; then
  printf '%s' "${HD_REGISTRY_PASSWORD:?}" | docker login "$registry" -u "${HD_REGISTRY_USERNAME:?}" --password-stdin
fi

bargs=()
while IFS= read -r a; do bargs+=(--build-arg "$a"); done <"$state/build-args"

while IFS=$'\t' read -r name ctx df; do
  ref="$registry/$name"
  tags=(-t "$ref:$tag")
  if is_true "${HD_TAG_LATEST:-}"; then tags+=(-t "$ref:latest"); fi
  echo "::group::build $ref:$tag"
  docker build "${tags[@]}" "${bargs[@]}" -f "$df" "$ctx"
  echo "::endgroup::"
  if ! $dry; then
    docker push "$ref:$tag"
    if is_true "${HD_TAG_LATEST:-}"; then docker push "$ref:latest"; fi
  fi
done <"$state/images.tsv"
if $dry; then note "dry run: images built, not pushed"; else note "images pushed"; fi
