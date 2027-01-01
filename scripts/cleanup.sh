#!/usr/bin/env bash
# Last step, always runs: log out and delete the bundle (.env, token) and Docker config.
set -uo pipefail
state=${HD_STATE:-}
[[ -n $state && -d $state && $state == "${RUNNER_TEMP:?}"/homelab-deploy.* ]] || exit 0
if [[ -f $state/registry && -d $state/docker-config ]]; then
  DOCKER_CONFIG="$state/docker-config" docker logout "$(cat "$state/registry")" >/dev/null 2>&1 || true
fi
rm -rf "$state"
echo "homelab-deploy: cleaned up"
