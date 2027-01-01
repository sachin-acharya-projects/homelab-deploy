#!/usr/bin/env bash
# Tests for the homelab-deploy scripts. No network, no server: docker, tailscale and curl are
# shellcheck disable=SC2015,SC2016,SC2001,SC2034  # pass/fail chains (pass never fails); HD_* are exported by set -a
# replaced by fakes that record what they were asked to do.   Run: bash tests/run.sh
set -uo pipefail
set -a   # every variable a test case sets reaches the scripts
ROOT=$(cd "$(dirname "$0")/.." && pwd)
S=$ROOT/scripts
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
RESULTS=$T/results; : >"$RESULTS"

# --- fakes ----------------------------------------------------------------------------------
mkdir -p "$T/bin"
cat >"$T/bin/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >>"$FAKE_LOG"
if [[ $1 == login ]]; then cat >"$FAKE_DIR/login-stdin"; echo "DOCKER_CONFIG=$DOCKER_CONFIG" >>"$FAKE_LOG"; fi
if [[ $1 == compose && -n ${FAKE_COMPOSE_FAIL:-} ]]; then exit 1; fi
exit 0
EOF
cat >"$T/bin/tailscale" <<'EOF'
#!/usr/bin/env bash
echo "tailscale $*" >>"$FAKE_LOG"
cat >"$FAKE_DIR/upload.tar"
EOF
cat >"$T/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >>"$FAKE_LOG"
echo '{"value":"FAKE.OIDC.TOKEN"}'
EOF
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"

# --- helpers --------------------------------------------------------------------------------
pass() { echo "ok   $1"; echo pass >>"$RESULTS"; }
fail() { echo "FAIL $1"; [[ -n ${2:-} ]] && sed 's/^/     /' <<<"$2"; echo fail >>"$RESULTS"; }

# A fresh fake runner + a copy of the fixture as the workspace; base inputs for a real deploy.
setup() {
  W=$T/case; rm -rf "$W"; mkdir -p "$W/ws" "$W/tmp" "$W/fake"
  cp -R "$ROOT/tests/fixture/." "$W/ws/"
  export RUNNER_TEMP=$W/tmp GITHUB_ENV=$W/env GITHUB_OUTPUT=$W/out GITHUB_STEP_SUMMARY=$W/summary
  export FAKE_LOG=$W/fake/log FAKE_DIR=$W/fake GITHUB_SHA=0123456789abcdef0123456789abcdef01234567
  : >"$GITHUB_ENV"; : >"$GITHUB_OUTPUT"; : >"$FAKE_LOG"
  unset "${!HD_@}" FAKE_COMPOSE_FAIL
  export HD_APP=fixture HD_IMAGES="homelab-deploy-fixture=./web" HD_COMPOSE_FILES=docker-compose.prod.yml
  export HD_ENV=$'DOMAIN=example.com\nSECRET=s3cr3t value' HD_REQUIRED_ENV=DOMAIN
  export HD_SERVER_HOST=homeserver HD_REGISTRY_HOST=registry.example.com
  export HD_REGISTRY_USERNAME=ci HD_REGISTRY_PASSWORD=pw HD_TS_CLIENT_ID=id HD_TS_AUDIENCE=aud
  export ACTIONS_ID_TOKEN_REQUEST_URL="https://token.example/?x=1" ACTIONS_ID_TOKEN_REQUEST_TOKEN=rt
}
prepare() { (cd "$W/ws" && bash "$S/prepare.sh") >"$W/stdout" 2>"$W/stderr"; }
state() { sed -n 's/^state=//p' "$GITHUB_OUTPUT"; }
# Run the remaining steps the way action.yml does.
step() { (cd "$W/ws" && HD_STATE=$(state) bash "$S/$1") >>"$W/stdout" 2>>"$W/stderr"; }
expect_fail() { # name, pattern expected in stderr
  if prepare; then fail "$1 (expected failure)"; elif grep -q -- "$2" "$W/stderr"; then pass "$1"
  else fail "$1 (wrong message)" "$(cat "$W/stderr")"; fi
}

# --- prepare: happy path ------------------------------------------------------------------
setup
if prepare; then pass "prepare succeeds with valid inputs"; else fail "prepare succeeds with valid inputs" "$(cat "$W/stderr")"; fi
st=$(state)
[[ $(cat "$st/stage/.env") == $'REGISTRY=registry.example.com\nTAG=0123456789ab\nDOMAIN=example.com\nSECRET=s3cr3t value' ]] \
  && pass ".env = REGISTRY, TAG, then the caller's lines" || fail ".env contents" "$(cat "$st/stage/.env")"
[[ $(stat -c %a "$st/stage/.env") == 600 && $(stat -c %a "$st") == 700 ]] && pass ".env is 0600 in a 0700 dir" || fail ".env permissions"
[[ -f $st/stage/docker-compose.prod.yml ]] && pass "compose file copied into the bundle" || fail "compose file copied"
grep -qx 'tag=0123456789ab' "$GITHUB_OUTPUT" && pass "default tag = 12 chars of the SHA" || fail "default tag"
grep -qx 'images=registry.example.com/homelab-deploy-fixture:0123456789ab' "$GITHUB_OUTPUT" && pass "images output" || fail "images output" "$(cat "$GITHUB_OUTPUT")"
! grep -q 's3cr3t' "$W/stdout" "$W/stderr" && pass "secret values never printed" || fail "secret printed"
[[ ! -s $GITHUB_ENV ]] && pass "nothing leaks into the caller's job environment" || fail "GITHUB_ENV written"

# --- prepare: input checks ------------------------------------------------------------------
setup; HD_APP="Bad App"; expect_fail "rejects a bad app name" "input 'app'"
setup; HD_SERVER_HOST=""; HD_TS_AUDIENCE=""; expect_fail "names every empty connection input" "empty inputs: server-host ts-audience"
setup; HD_REGISTRY_PASSWORD=""; expect_fail "registry password needed when building images" "registry-password"
setup; HD_IMAGES=""; HD_REGISTRY_PASSWORD=""; HD_REGISTRY_USERNAME=""
prepare && pass "no registry login needed without images" || fail "no images, no registry creds" "$(cat "$W/stderr")"
setup; HD_REGISTRY_HOST="https://registry.example.com"; expect_fail "rejects a registry URL" "registry-host"
setup; HD_ENV=$'DOMAIN=example.com\nKEY=line1\nline2'; expect_fail "a secret with a line break fails (line number only)" "env line 3 is not KEY=VALUE"
grep -q line2 "$W/stderr" && fail "line content must not be printed" || pass "the bad line isn't printed"
setup; HD_ENV=$'DOMAIN=a\nDOMAIN=b'; expect_fail "duplicate key" "DOMAIN is set twice"
setup; HD_ENV=$'DOMAIN=a\nTAG=x'; expect_fail "REGISTRY/TAG are reserved" "TAG is set twice"
setup; HD_ENV=$'DOMAIN='; expect_fail "required key with an empty value" "required .env values are empty or missing: DOMAIN"
setup; HD_ENV=$'OTHER=1'; HD_REQUIRED_ENV="DOMAIN POSTGRES_PASSWORD"; expect_fail "required keys that are absent" "missing: DOMAIN POSTGRES_PASSWORD"
setup; HD_ENV=$'DOMAIN=x\nOPTIONAL=\n# comment\n\n   INDENTED=ok'; prepare
[[ $(cut -d= -f1 "$(state)/stage/.env" | paste -sd' ') == "REGISTRY TAG DOMAIN INDENTED" ]] \
  && pass "empty optional values, comments and blank lines left out; indentation trimmed" || fail "optional/comments" "$(cat "$(state)/stage/.env")"
grep -q 'left out of .env (empty): OPTIONAL' "$W/stdout" && pass "says which empty keys were left out" || fail "left-out note"
setup; HD_ENV=$'DOMAIN=x\nJSON=["https://a.example","b"]\nURL=postgres://u:p@h:5432/d?x=1=2'; prepare
grep -qx 'JSON=\["https://a.example","b"\]' "$(state)/stage/.env" && grep -qx 'URL=postgres://u:p@h:5432/d?x=1=2' "$(state)/stage/.env" \
  && pass "values with quotes, = and : kept verbatim" || fail "verbatim values"
setup; HD_IMAGES="x=./nope"; expect_fail "missing build context" "is not a directory"
setup; HD_IMAGES="x=./web:./web/Other.Dockerfile"; expect_fail "missing Dockerfile" "Other.Dockerfile' not found"
setup; HD_IMAGES=$'x=./web\nx=./web'; expect_fail "duplicate image name" "listed twice"
setup; HD_IMAGES="Bad_Name=./web"; expect_fail "invalid image name" "not a valid image name"
setup; HD_COMPOSE_FILES="missing.yml"; expect_fail "missing compose file" "compose file 'missing.yml' not found"
setup; mkdir "$W/ws/sub"; cp "$W/ws/docker-compose.prod.yml" "$W/ws/sub/"; HD_COMPOSE_FILES="docker-compose.prod.yml sub/docker-compose.prod.yml"
expect_fail "two compose files with one base name" "both named"
setup; HD_TAG='bad tag'; expect_fail "invalid tag" "input 'tag'"
setup; HD_TAG=v1.2.3; prepare && grep -qx 'TAG=v1.2.3' "$(state)/stage/.env" && pass "explicit tag" || fail "explicit tag"
setup; HD_BUILD_ARGS='not valid'; expect_fail "bad build-args line" "build-args"
setup; HD_DRY_RUN=true; HD_SERVER_HOST=""; HD_REGISTRY_HOST=""; HD_REGISTRY_PASSWORD=""; HD_TS_CLIENT_ID=""; HD_TS_AUDIENCE=""
prepare && grep -qx 'REGISTRY=registry.invalid' "$(state)/stage/.env" && pass "dry run needs no connection inputs" || fail "dry run inputs" "$(cat "$W/stderr")"

# --- the full sequence ----------------------------------------------------------------------
setup; HD_TAG_LATEST=true; HD_BUILD_ARGS="GREETING=hi there"
prepare && step check-compose.sh && step build.sh && step send.sh && step summary.sh
rc=$?; st=$(state)
[[ $rc == 0 ]] && pass "full deploy sequence runs" || fail "full deploy sequence" "$(cat "$W/stderr")"
grep -q "docker compose --project-directory $st/stage -p fixture --env-file $st/stage/.env -f $st/stage/docker-compose.prod.yml config --quiet" "$FAKE_LOG" \
  && pass "compose rendered with the bundle's .env" || fail "compose command" "$(cat "$FAKE_LOG")"
grep -q "docker login registry.example.com -u ci --password-stdin" "$FAKE_LOG" && [[ $(cat "$W/fake/login-stdin") == pw ]] \
  && pass "registry login via stdin" || fail "registry login"
grep -qx "DOCKER_CONFIG=$st/docker-config" "$FAKE_LOG" && pass "login uses the job-local Docker config" || fail "DOCKER_CONFIG"
grep -q -- "docker build -t registry.example.com/homelab-deploy-fixture:0123456789ab -t registry.example.com/homelab-deploy-fixture:latest --build-arg GREETING=hi there -f ./web/Dockerfile ./web" "$FAKE_LOG" \
  && pass "build: SHA tag, latest, build args" || fail "build command" "$(grep build "$FAKE_LOG")"
grep -qx "docker push registry.example.com/homelab-deploy-fixture:0123456789ab" "$FAKE_LOG" && grep -qx "docker push registry.example.com/homelab-deploy-fixture:latest" "$FAKE_LOG" \
  && pass "both tags pushed" || fail "push"
grep -q 'audience=app-deploy' "$FAKE_LOG" && pass "identity token requested for audience app-deploy" || fail "oidc audience"
grep -qx "tailscale ssh github-deploy@homeserver sudo -n /usr/local/sbin/app-deploy fixture" "$FAKE_LOG" \
  && pass "ssh command: github-deploy@host app-deploy <app>" || fail "ssh command" "$(grep tailscale "$FAKE_LOG")"
[[ $(tar -tf "$W/fake/upload.tar" | paste -sd' ') == ".env docker-compose.prod.yml .oidc-token" ]] \
  && pass "upload tar holds exactly .env, compose file, token" || fail "tar entries" "$(tar -tf "$W/fake/upload.tar")"
[[ $(tar -xOf "$W/fake/upload.tar" .oidc-token) == FAKE.OIDC.TOKEN ]] && pass "token written without newline" || fail "token content"
grep -q 'Deployed `fixture` @ `0123456789ab`' "$GITHUB_STEP_SUMMARY" && pass "job summary" || fail "summary"
step cleanup.sh; [[ ! -e $st ]] && grep -q "docker logout registry.example.com" "$FAKE_LOG" && pass "cleanup logs out and removes the bundle" || fail "cleanup"

setup; HD_DRY_RUN=true
prepare && step check-compose.sh && step build.sh && step send.sh && step summary.sh
grep -q "docker build" "$FAKE_LOG" && ! grep -Eq "docker (login|push)|tailscale|curl" "$FAKE_LOG" \
  && pass "dry run builds but never logs in, pushes, or connects" || fail "dry run" "$(cat "$FAKE_LOG")"
grep -q 'Dry run of' "$GITHUB_STEP_SUMMARY" && pass "dry-run summary says nothing was deployed" || fail "dry-run summary"

setup; unset ACTIONS_ID_TOKEN_REQUEST_URL
prepare && step check-compose.sh && step build.sh
if step send.sh; then fail "send without id-token permission"; else grep -q "id-token: write" "$W/stderr" && pass "clear error without id-token: write" || fail "id-token message" "$(cat "$W/stderr")"; fi
! grep -q tailscale "$FAKE_LOG" && pass "nothing sent without a token" || fail "sent without token"

setup; export FAKE_COMPOSE_FAIL=1
prepare; if step check-compose.sh; then fail "compose failure stops the job"; else pass "compose failure stops the job"; fi

setup; HD_IMAGES=""; HD_REGISTRY_PASSWORD=""
prepare && step build.sh && ! grep -q "docker" "$FAKE_LOG" && pass "no images: no docker login or build" || fail "no images build step"

setup; HD_STATE=/etc bash "$S/cleanup.sh" && [[ -d /etc ]] && pass "cleanup only deletes its own state dir" || fail "cleanup guard"

# --- tally ------------------------------------------------------------------------------
p=$(grep -c pass "$RESULTS"); f=$(grep -c fail "$RESULTS")
echo; echo "$p passed, $f failed"
[[ $f == 0 ]]
