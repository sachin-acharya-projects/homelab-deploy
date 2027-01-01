#!/usr/bin/env bash
# Step 6: a short job summary.
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"
state=${HD_STATE:?}
[[ -n ${GITHUB_STEP_SUMMARY:-} ]] || exit 0
tag=$(cat "$state/tag"); app=$(cat "$state/app")
{
  if is_true "${HD_DRY_RUN:-}"; then echo "### Dry run of \`$app\` @ \`$tag\` (nothing deployed)"
  else echo "### Deployed \`$app\` @ \`$tag\`"; fi
  echo "| Image | Tag |"
  echo "|---|---|"
  while IFS=$'\t' read -r name _ _; do echo "| \`$name\` | \`$tag\` |"; done <"$state/images.tsv"
  echo
  echo "Rollback: re-run the Deploy job of an older successful run (its images are still in the registry)."
} >>"$GITHUB_STEP_SUMMARY"
