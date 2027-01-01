#!/usr/bin/env bash
# Step 5: get this run's GitHub identity token (audience app-deploy) and hand the bundle to
# the server's deploy hook: tar on stdin over Tailscale SSH. The token proves to the server
# which repo and branch this run is; app-deploy refuses any repo but the app's deploy.repo.
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"
state=${HD_STATE:?}
app=$(cat "$state/app"); user=$(cat "$state/user")
mapfile -t files <"$state/compose-files"

if is_true "${HD_DRY_RUN:-}"; then
  note "dry run: would send .env ${files[*]} .oidc-token to $user@<server-host> for 'app-deploy $app'"
  exit 0
fi
[[ -n ${ACTIONS_ID_TOKEN_REQUEST_URL:-} && -n ${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-} ]] \
  || err "no GitHub identity token available: the job needs 'permissions: id-token: write'"

umask 077
# Fetched last: it's short-lived and single-use.
curl -sSf --retry 3 -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
  "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=app-deploy" | jq -jr .value >"$state/stage/.oidc-token"
[[ -s $state/stage/.oidc-token ]] || err "could not get the GitHub identity token"

note "deploying '$app' to ${HD_SERVER_HOST:?} as $user"
tar -C "$state/stage" -cf - .env "${files[@]}" .oidc-token \
  | tailscale ssh "$user@$HD_SERVER_HOST" "sudo -n /usr/local/sbin/app-deploy $app"
