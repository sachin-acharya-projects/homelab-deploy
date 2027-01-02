# Changelog

## Unreleased
- Docs: pin by commit SHA; security model; release tags and releases are now protected.
- Docs: examples (multi-image, single image with commit tags, build args, optional settings,
  dry run in PRs), managing secrets, the upload contract for hand-written deploys, rollback details.
- `extras/set-secrets.sh`: template to set/update an app's deploy secrets (as used by inkbound
  and melora).

## 1.0.1 (2027-01-01)
- Scripts no longer require `GITHUB_ENV` (unused), so they also run outside Actions for local checks.

## 1.0.0 (2027-01-01)
- First release: inputs check, compose render, Tailscale (OIDC), build and push, app-deploy with the
  run's GitHub identity token, job summary, cleanup. `dry-run` mode for pull requests and CI.
