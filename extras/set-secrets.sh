#!/usr/bin/env bash
# set-secrets.sh: set or update the GitHub Actions secrets of an app's homelab-deploy job.
# Template from sachin-acharya-projects/homelab-deploy (extras/set-secrets.sh). Copy it to the
# app repo's scripts/ (it works from the repo root wherever it's kept), edit the SECRETS table,
# and keep it in step with the deploy step's `env:` input and the repo's production .env example.
#   bash scripts/set-secrets.sh --help     usage
#   bash scripts/set-secrets.sh --list     what's set / missing / obsolete; changes nothing
# Values: environment, then .env.production (git-ignored), then a prompt.

# NAME | group | kind | check | description
#   kind:  required | optional | generate (Enter = random) | default=VALUE (${OTHER} allowed:
#          put such entries in single quotes)
#          prefix "secret:" = input hidden while typing
#   check: - | host | url | min32 | json-list | bool | email
# Groups are printed in the order they first appear.
# shellcheck disable=SC2016  # ${OTHER} in a default is expanded by this script, not by bash
SECRETS=(
  # The deploy connection: every homelab-deploy app needs these (CI only, never on the server).
  "TS_CLIENT_ID|Deploy connection (CI only, never on the server)|required|-|Tailscale trust credential client ID (tag:ci)"
  "TS_AUDIENCE|Deploy connection (CI only, never on the server)|required|-|Tailscale trust credential audience"
  "SERVER_HOST|Deploy connection (CI only, never on the server)|required|host|Server's tailnet host name"
  "REGISTRY_HOST|Deploy connection (CI only, never on the server)|required|host|Registry host, e.g. registry.example.com"
  "REGISTRY_USERNAME|Deploy connection (CI only, never on the server)|required|-|Registry user CI pushes as (make registry-user)"
  "REGISTRY_PASSWORD|Deploy connection (CI only, never on the server)|secret:required|-|That registry user's password"
  # The app's own settings (written to the server's .env): replace these examples.
  "DOMAIN|App: required|required|host|Public domain of the app"
  "POSTGRES_PASSWORD|App: required|secret:generate|-|Database role password (the deploy syncs the server's role to it)"
  'PUBLIC_URL|App: optional|default=https://${DOMAIN}|url|Public URL (default derived from DOMAIN)'
  "SMTP_PASSWORD|App: optional|secret:optional|-|Mail password"
)
# ------------------------------------------------------------------------------------------------
# Everything below is the same in every repo that uses this script; only the table above differs.
# ------------------------------------------------------------------------------------------------
set -euo pipefail

usage() {
  cat <<'EOF'
Set or update this repo's GitHub Actions secrets (the ones the deploy workflow uses).

  bash scripts/set-secrets.sh                  set the secrets that are missing; keep the rest
  bash scripts/set-secrets.sh --update         also replace existing ones that have a value in the file/env
  bash scripts/set-secrets.sh --update A B     replace only A and B (asks for a value if none is given)
  bash scripts/set-secrets.sh --list           show what's set, missing or obsolete; change nothing
  bash scripts/set-secrets.sh --dry-run ...    show what would change; change nothing

Options:
  -f, --file FILE   read values from FILE (KEY=VALUE lines). Default: .env.production, if it exists
  -R, --repo O/R    target repo. Default: the git remote "origin"
  -y, --yes         never prompt: secrets without a value are reported and skipped

Where a value comes from, first match wins:
  1. an environment variable of the same name  (NAME=value bash scripts/set-secrets.sh)
  2. the values file (.env.production by default; git-ignored, never commit it)
  3. a prompt (hidden for secret values). Enter = the default, a generated value for
     "generate" secrets, or skip for optional ones.
Values go to `gh secret set` on stdin: never on a command line, never printed.
Requires the GitHub CLI (gh), logged in with admin access to the repo.
EOF
}

FILE=""; FILE_GIVEN=0; REPO=""; MODE=missing; LIST=0; DRY=0; YES=0; ONLY=()
while [ $# -gt 0 ]; do
  case $1 in
    -f|--file) FILE=${2:?--file needs a path}; FILE_GIVEN=1; shift 2 ;;
    -R|--repo) REPO=${2:?--repo needs owner/repo}; shift 2 ;;
    -u|--update) MODE=update; shift
                 while [ $# -gt 0 ] && [[ $1 != -* ]]; do ONLY+=("$1"); shift; done ;;
    -l|--list) LIST=1; shift ;;
    -n|--dry-run) DRY=1; shift ;;
    -y|--yes) YES=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
done

# A --file path counts from where you run this; then work from the repo root (where
# .env.production lives), wherever this script is kept.
case $FILE in ""|/*) ;; *) FILE=$PWD/$FILE ;; esac
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel 2>/dev/null || dirname "$0")"
command -v gh >/dev/null || { echo "The GitHub CLI (gh) is required: https://cli.github.com" >&2; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "Not logged in: run 'gh auth login' first." >&2; exit 1; }

if [ -z "$REPO" ]; then
  url=$(git remote get-url origin 2>/dev/null || true)
  REPO=$(sed -E 's#^(https?://[^/]+/|ssh://[^/]+/|[^@]+@[^:]+:)##; s#\.git$##' <<<"$url")
fi
[[ $REPO =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { echo "Can't tell the repository; pass -R owner/repo." >&2; exit 1; }

# --- the table --------------------------------------------------------------------------------
declare -A KIND DEFAULT CHECK DESC GROUP HIDDEN
NAMES=()
for entry in "${SECRETS[@]}"; do
  IFS='|' read -r name group kind check desc <<<"$entry"
  NAMES+=("$name"); GROUP[$name]=$group; CHECK[$name]=$check; DESC[$name]=$desc; HIDDEN[$name]=0
  case $kind in secret:*) HIDDEN[$name]=1; kind=${kind#secret:} ;; esac
  case $kind in default=*) KIND[$name]=default; DEFAULT[$name]=${kind#default=} ;; *) KIND[$name]=$kind ;; esac
done
for n in "${ONLY[@]}"; do [ -n "${KIND[$n]:-}" ] || { echo "$n is not a secret this repo uses (see --list)" >&2; exit 2; }; done

# --- values file: parsed, never sourced ---------------------------------------------------------
declare -A FILEVAL
if [ $FILE_GIVEN = 0 ] && [ -f .env.production ]; then FILE=.env.production; fi
if [ -n "$FILE" ]; then
  [ -f "$FILE" ] || { echo "No such file: $FILE" >&2; exit 1; }
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    [[ $line =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    k=${BASH_REMATCH[2]}; v=${BASH_REMATCH[3]}
    # Strip matching surrounding quotes; a quoted value is taken verbatim (no # comments).
    if [[ $v =~ ^\"(.*)\"[[:space:]]*$ || $v =~ ^\'(.*)\'[[:space:]]*$ ]]; then v=${BASH_REMATCH[1]}
    else v=${v%%[[:space:]]#*}; v=${v%"${v##*[![:space:]]}"}; fi
    FILEVAL[$k]=$v
  done <"$FILE"
fi

existing=$(gh secret list -R "$REPO" --app actions --json name -q '.[].name') \
  || { echo "Can't list the secrets of $REPO (admin access needed)." >&2; exit 1; }
has() { grep -qxF "$1" <<<"$existing"; }

# --- checks (return a message on failure) --------------------------------------------------------
check() { # name value
  local v=$2
  case ${CHECK[$1]} in
    ""|-) ;;
    min32) [ ${#v} -ge 32 ] || echo "must be at least 32 characters" ;;
    host)  [[ $v =~ ^[A-Za-z0-9.-]+$ ]] || echo "must be a bare host name (no https://, no path)" ;;
    url)   [[ $v =~ ^https?://[^[:space:]]+$ ]] || echo "must be an http(s):// URL"
           [[ $v =~ ^https?://(localhost|127\.0\.0\.1)([:/]|$) ]] && echo "is a localhost URL; production needs the public one" ;;
    json-list) [[ $v =~ ^\[.*\]$ ]] || echo 'must be a JSON list, e.g. ["https://music.example.com"]' ;;
    bool)  [[ $v =~ ^(true|false)$ ]] || echo "must be true or false" ;;
    email) [[ $v =~ ^[^@[:space:]]+@[^@[:space:]]+$ ]] || echo "must be an email address" ;;
  esac
  [[ $v == *$'\n'* ]] && echo "contains a line break"
  [[ $v =~ (^|[/.@\"])example\.(com|org|net)([/:\"]|$) ]] && echo "is still the example placeholder"
  return 0
}

generate() { LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 48 || true; }

# ${OTHER} in a default is replaced by OTHER's value from this run (env or file), if known.
expand_default() {
  local d=$1 ref
  while [[ $d =~ \$\{([A-Z_][A-Z0-9_]*)\} ]]; do
    ref=${BASH_REMATCH[1]}
    local rv=${GOT[$ref]:-${!ref:-${FILEVAL[$ref]:-}}}
    [ -n "$rv" ] || { echo ""; return; }
    d=${d//\$\{$ref\}/$rv}
  done
  echo "$d"
}

# --- --list ----------------------------------------------------------------------------------------
echo "Repository: $REPO${FILE:+   values file: $FILE}"
if [ $LIST = 1 ]; then
  last=""
  for n in "${NAMES[@]}"; do
    [ "${GROUP[$n]}" = "$last" ] || { echo; echo "${GROUP[$n]}"; last=${GROUP[$n]}; }
    if has "$n"; then s="set    "; else case ${KIND[$n]} in optional) s="unset  " ;; *) s="MISSING" ;; esac; fi
    src=""; [ -n "${!n:-}" ] && src=" (value in env)"; [ -z "$src" ] && [ -n "${FILEVAL[$n]:-}" ] && src=" (value in $FILE)"
    printf '  %s %-22s %s%s\n' "$s" "$n" "${DESC[$n]}" "$src"
  done
  extra=()
  while IFS= read -r s; do [ -z "$s" ] || [ -n "${KIND[$s]:-}" ] || extra+=("$s"); done <<<"$existing"
  if [ ${#extra[@]} -gt 0 ]; then
    echo; echo "On the repo but not used by the workflow (delete with: gh secret delete NAME -R $REPO):"
    printf '  %s\n' "${extra[@]}"
  fi
  for k in "${!FILEVAL[@]}"; do [ -n "${KIND[$k]:-}" ] || echo "  note: $k in $FILE is not a secret the workflow uses (ignored)"; done
  exit 0
fi

# --- set / update --------------------------------------------------------------------------------
declare -A GOT
changed=0; kept=0; skipped=(); failed=()
[ $DRY = 1 ] && echo "(dry run: nothing is changed)"
for n in "${NAMES[@]}"; do
  if [ ${#ONLY[@]} -gt 0 ]; then grep -qxF "$n" < <(printf "%s\n" "${ONLY[@]}") || continue; fi
  exists=0; has "$n" && exists=1
  v=${!n:-}; [ -n "$v" ] || v=${FILEVAL[$n]:-}
  [ -n "$v" ] && GOT[$n]=$v

  if [ $exists = 1 ]; then
    if [ $MODE = missing ]; then echo "  = $n (set, kept)"; kept=$((kept + 1)); continue; fi
    # --update without names: replace only what has a new value; named: may prompt.
    if [ -z "$v" ] && [ ${#ONLY[@]} -eq 0 ]; then echo "  = $n (set, no new value, kept)"; kept=$((kept + 1)); continue; fi
  fi

  if [ -z "$v" ]; then
    d=""; [ "${KIND[$n]}" = default ] && d=$(expand_default "${DEFAULT[$n]}")
    if [ $YES = 1 ] || [ ! -t 0 ] || [ $DRY = 1 ]; then
      if [ -n "$d" ]; then v=$d
      elif [ "${KIND[$n]}" = generate ]; then v=$(generate); echo "  (generated a value for $n)"
      elif [ "${KIND[$n]}" = optional ]; then echo "  - $n (optional, no value, skipped)"; continue
      else echo "  ! $n has no value (set it in ${FILE:-.env.production} or the environment)" >&2; skipped+=("$n"); continue; fi
    else
      hint=""
      case ${KIND[$n]} in
        generate) hint=" [Enter = generate]" ;; optional) hint=" [Enter = skip]" ;;
        default) [ -n "$d" ] && hint=" [Enter = $d]" ;;
      esac
      echo; echo "  $n: ${DESC[$n]}"
      while :; do
        if [ "${HIDDEN[$n]}" = 1 ]; then read -rsp "  value$hint: " v; echo
        else read -rp "  value$hint: " v; fi
        if [ -z "$v" ]; then
          case ${KIND[$n]} in
            generate) v=$(generate); echo "  (generated)" ;;
            default) v=$d ;;
            optional) break ;;
          esac
        fi
        [ -n "$v" ] && break
        echo "  a value is required"
      done
      [ -n "$v" ] || { echo "  - $n skipped"; continue; }
    fi
    GOT[$n]=$v
  fi

  msg=$(check "$n" "$v")
  if [ -n "$msg" ]; then echo "  ! $n $msg; not set" >&2; failed+=("$n"); continue; fi

  verb="set"; [ $exists = 1 ] && verb="updated"
  if [ $DRY = 1 ]; then echo "  + $n would be $verb"
  else printf '%s' "$v" | gh secret set "$n" -R "$REPO" --app actions >/dev/null; echo "  + $n $verb"; fi
  changed=$((changed + 1))
done
unset v GOT

echo
[ $DRY = 1 ] && w="would change" || w="changed"
echo "Done: $changed $w, $kept kept, ${#skipped[@]} without a value, ${#failed[@]} rejected."
[ ${#skipped[@]} -eq 0 ] || echo "  no value: ${skipped[*]}"
[ ${#failed[@]} -eq 0 ] || echo "  rejected: ${failed[*]}"
[ $(( ${#skipped[@]} + ${#failed[@]} )) -eq 0 ]
