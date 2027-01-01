#!/usr/bin/env bash
# Step 2: render the compose files with the release .env, as the server will. Catches a
# missing variable (${VAR:?}) or a YAML mistake before any image is built.
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"
state=${HD_STATE:?}
args=(--env-file "$state/stage/.env")
while IFS= read -r f; do args+=(-f "$state/stage/$f"); done <"$state/compose-files"
# --project-directory: relative paths resolve inside the bundle, like on the server.
docker compose --project-directory "$state/stage" -p "$(cat "$state/app")" "${args[@]}" config --quiet \
  || err "the compose files don't render with the release .env (see the message above)"
note "compose files render with the release .env"
