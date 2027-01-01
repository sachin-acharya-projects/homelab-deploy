#!/usr/bin/env bash
# Step 1: check every input, then write the release bundle (.env + compose files) and the
# build list into a private state directory. Runs before anything slow or remote, so a
# missing secret or a typo fails in seconds. Inputs arrive as HD_* environment variables.
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"

dry=false; is_true "${HD_DRY_RUN:-}" && dry=true

# --- connection inputs -----------------------------------------------------------------
[[ ${HD_APP:-} =~ ^[a-z0-9][a-z0-9_-]*$ ]] || err "input 'app' must be the app's name on the server (lowercase letters, digits, - and _)"
user=${HD_DEPLOY_USER:-github-deploy}
[[ $user =~ ^[a-z_][a-z0-9_-]*$ ]] || err "input 'deploy-user' is not a valid user name"

missing=()
if ! $dry; then
  for v in SERVER_HOST REGISTRY_HOST TS_CLIENT_ID TS_AUDIENCE; do
    var="HD_$v"; [[ -n ${!var:-} ]] || missing+=("$(tr 'A-Z_' 'a-z-' <<<"$v")")
  done
fi
registry=${HD_REGISTRY_HOST:-registry.invalid}
[[ -z ${HD_SERVER_HOST:-} || ${HD_SERVER_HOST} =~ ^[A-Za-z0-9.-]+$ ]] || err "input 'server-host' is not a host name"
[[ $registry =~ ^[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || err "input 'registry-host' must be a host name (e.g. registry.example.com), without https:// or a path"

# --- images: name=context[:dockerfile] ----------------------------------------------------
state=$(mktemp -d "$RUNNER_TEMP/homelab-deploy.XXXXXX")
chmod 700 "$state"
mkdir -m 700 "$state/stage" "$state/docker-config"
: >"$state/images.tsv"
refs=()
declare -A names=()
n=0
while IFS= read -r line; do
  n=$((n + 1))
  [[ $line == *=* ]] || err "images line $n must be name=context[:dockerfile], e.g. myapp-api=./backend"
  name=${line%%=*}; rest=${line#*=}
  name=${name%"${name##*[![:space:]]}"}; rest=${rest#"${rest%%[![:space:]]*}"}
  ctx=${rest%%:*}; df=""; [[ $rest == *:* ]] && df=${rest#*:}
  [[ $name =~ ^[a-z0-9]+([._/-][a-z0-9]+)*$ ]] || err "images line $n: '$name' is not a valid image name (lowercase, digits, . _ - /)"
  [[ -d $ctx ]] || err "images line $n: build context '$ctx' is not a directory"
  df=${df:-$ctx/Dockerfile}
  [[ -f $df ]] || err "images line $n: Dockerfile '$df' not found"
  [[ -z ${names[$name]:-} ]] || err "images line $n: image '$name' is listed twice"
  names[$name]=1
  printf '%s\t%s\t%s\n' "$name" "$ctx" "$df" >>"$state/images.tsv"
  refs+=("$registry/$name")
done < <(lines "${HD_IMAGES:-}")
if ((${#refs[@]})) && ! $dry; then
  for v in REGISTRY_USERNAME REGISTRY_PASSWORD; do
    var="HD_$v"; [[ -n ${!var:-} ]] || missing+=("$(tr 'A-Z_' 'a-z-' <<<"$v")")
  done
fi
((${#missing[@]} == 0)) || err "empty inputs: ${missing[*]}. Is each one's secret set in this repo? (Settings → Secrets and variables → Actions)"

# --- build args: KEY=VALUE, one per line --------------------------------------------------
: >"$state/build-args"
while IFS= read -r line; do
  [[ $line =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || err "build-args: each line must be KEY=VALUE"
  printf '%s\n' "$line" >>"$state/build-args"
done < <(lines "${HD_BUILD_ARGS:-}")

# --- tag -----------------------------------------------------------------------------------
tag=${HD_TAG:-}
if [[ -z $tag ]]; then
  [[ -n ${GITHUB_SHA:-} ]] || err "GITHUB_SHA is not set; pass input 'tag'"
  tag=${GITHUB_SHA::12}
fi
[[ $tag =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || err "input 'tag' is not a valid image tag"

# --- .env --------------------------------------------------------------------------------
umask 077
declare -A seen=([REGISTRY]=1 [TAG]=1)
declare -A required=()
while IFS= read -r k; do
  [[ $k =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || err "required-env: '$k' is not a variable name"
  required[$k]=1
done < <(words "${HD_REQUIRED_ENV:-}")

envfile="$state/stage/.env"
{ echo "REGISTRY=$registry"; echo "TAG=$tag"; } >"$envfile"
n=0; dropped=()
while IFS= read -r line; do
  n=$((n + 1))
  # Never echo the line itself: it holds a secret.
  [[ $line =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] \
    || err "env line $n is not KEY=VALUE (if it follows a secret, that secret contains a line break)"
  k=${BASH_REMATCH[1]}; val=${BASH_REMATCH[2]}
  [[ -z ${seen[$k]:-} ]] || err "env: $k is set twice (REGISTRY and TAG are set by the action)"
  seen[$k]=1
  if [[ -z $val ]]; then
    [[ -z ${required[$k]:-} ]] || continue   # reported below as missing
    dropped+=("$k"); continue
  fi
  printf '%s\n' "$line" >>"$envfile"
done < <(lines "${HD_ENV:-}")

empty=()
for k in "${!required[@]}"; do
  grep -q "^$k=." "$envfile" || empty+=("$k")
done
((${#empty[@]} == 0)) || err "required .env values are empty or missing: $(printf '%s\n' "${empty[@]}" | sort | paste -sd' '). Set their secrets in this repo."
((${#dropped[@]} == 0)) || note "left out of .env (empty): ${dropped[*]}"

# --- compose files -------------------------------------------------------------------------
files=()
while IFS= read -r f; do
  [[ -f $f ]] || err "compose file '$f' not found"
  b=$(basename "$f")
  [[ -e $state/stage/$b ]] && err "two compose files are both named '$b'"
  cp "$f" "$state/stage/$b"
  files+=("$b")
done < <(words "${HD_COMPOSE_FILES:-docker-compose.yml}")

printf '%s\n' "${files[@]}" >"$state/compose-files"
printf '%s\n' "$HD_APP" >"$state/app"
printf '%s\n' "$user" >"$state/user"
printf '%s\n' "$registry" >"$state/registry"
printf '%s\n' "$tag" >"$state/tag"

{
  echo "state=$state"
  echo "tag=$tag"
  echo "images=$(for r in "${refs[@]}"; do printf '%s:%s ' "$r" "$tag"; done | sed 's/ $//')"
} >>"$GITHUB_OUTPUT"

note "app '$HD_APP', tag $tag, ${#refs[@]} image(s), compose: ${files[*]}, .env keys: $(cut -d= -f1 "$envfile" | paste -sd' ')"
