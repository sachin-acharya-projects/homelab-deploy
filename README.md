# homelab-deploy

A GitHub Action that deploys an app to the home server in one step: it builds the app's images,
pushes them to the homelab registry, and hands the release to the server's `app-deploy` hook over
Tailscale SSH. It replaces the ~100-line deploy job each app used to copy.

```yaml
- uses: sachin-acharya-projects/homelab-deploy@827d648f6aa7d02b88a4c09b17b9ec0e70dac5a4 # v1.0.1
  with:
    app: myapp
    images: |
      myapp-api=./backend
      myapp-web=./frontend
    compose-files: docker-compose.prod.yml
    required-env: DOMAIN POSTGRES_PASSWORD
    env: |
      DOMAIN=${{ secrets.DOMAIN }}
      POSTGRES_PASSWORD=${{ secrets.POSTGRES_PASSWORD }}
    server-host: ${{ secrets.SERVER_HOST }}
    registry-host: ${{ secrets.REGISTRY_HOST }}
    registry-username: ${{ secrets.REGISTRY_USERNAME }}
    registry-password: ${{ secrets.REGISTRY_PASSWORD }}
    ts-client-id: ${{ secrets.TS_CLIENT_ID }}
    ts-audience: ${{ secrets.TS_AUDIENCE }}
```

## What it does

1. **Checks the inputs** and writes the release bundle: `.env` (`REGISTRY`, `TAG`, then your `env`
   lines) plus the compose files. An empty secret, a typo'd path or a secret containing a line break
   fails here, in seconds. Errors name the key, never the value.
2. **Renders the compose files** with that `.env` (`docker compose config`), as the server will.
3. **Joins the tailnet** (`tailscale/github-action`, pinned; tag `tag:ci`, no stored secret).
4. **Builds and pushes** each image as `<registry-host>/<name>:<tag>`. The tag is the first 12
   characters of the commit SHA unless you set `tag`. Registry credentials stay in a job-local
   Docker config.
5. **Deploys:** fetches the run's GitHub identity token (audience `app-deploy`), then runs
   `tar -cf - .env <compose files> .oidc-token | tailscale ssh github-deploy@<server> "sudo -n /usr/local/sbin/app-deploy <app>"`.
   The server verifies the token and refuses any repo but the app's `deploy.repo`, checks the compose
   files against its policy, pulls, restarts and health-checks.
6. Writes a job summary, then **cleans up** (even on failure): registry logout, bundle removed.

It's a composite action: it runs inside your job, so the identity token names *your* repo and
branch. The server's repo check and the Tailscale credential work exactly as before.

## A complete deploy job

```yaml
deploy:
  needs: [test]                                          # your checks
  if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'
  runs-on: ubuntu-latest                                 # GitHub-hosted: needs Tailscale
  timeout-minutes: 30
  concurrency: { group: deploy-production, cancel-in-progress: false }
  permissions:
    contents: read
    id-token: write                                      # required: Tailscale login + app-deploy identity
  steps:
    - uses: actions/checkout@v7
      with: { persist-credentials: false }
    - uses: sachin-acharya-projects/homelab-deploy@827d648f6aa7d02b88a4c09b17b9ec0e70dac5a4 # v1.0.1
      with:
        app: myapp
        # ...as above
```

## Inputs

| Input | Default | |
|---|---|---|
| `app` | *(required)* | The app's name on the server (its `[section]` in `external-services.conf`) |
| `images` | empty | One per line: `name=context[:dockerfile]`, e.g. `myapp-api=./backend` or `myapp=.:docker/prod.Dockerfile`. Empty = nothing to build |
| `compose-files` | `docker-compose.yml` | Space-separated, in `-f` order. Sent under their base names, which must match the server's `deploy.files` |
| `env` | empty | `.env` lines, `KEY=VALUE`, usually `${{ secrets.X }}`. Blank lines and `#` comments are ignored. **A line with an empty value is left out** unless its key is in `required-env` (handy for optional secrets). Values are written verbatim |
| `required-env` | empty | Keys that must have a non-empty value |
| `server-host` | | Secret `SERVER_HOST`: the server's tailnet name |
| `registry-host` | | Secret `REGISTRY_HOST`, e.g. `registry.example.com` (no `https://`) |
| `registry-username` / `registry-password` | | A registry user allowed to push. Needed only when `images` is set |
| `ts-client-id` / `ts-audience` | | The repo's Tailscale trust credential |
| `deploy-user` | `github-deploy` | The server's deploy account |
| `tag` | 12 chars of the SHA | Image tag, also `TAG` in `.env` |
| `tag-latest` | `false` | Also tag and push `:latest` (for compose files that use `:latest`) |
| `build-args` | empty | `KEY=VALUE` per line, passed to every build |
| `dry-run` | `false` | Check, render and build only; no Tailscale, no push, no deploy. Needs no secrets |

Outputs: `tag`, `images` (the built references, space-separated).

`REGISTRY` and `TAG` are always in `.env`, so compose files can use
`image: ${REGISTRY}/myapp-api:${TAG}`. Setting either in `env` is an error.

## Setting up a new app (once)

On the server (homelab repo, see its `docs/app-deploy.md`):
1. Add the app to `external-services.conf` with its `deploy.*` settings, including
   `deploy.repo = <owner>/<repo>`, then `make app-sync`.
2. A registry user for CI, if the repo doesn't have one yet: `make registry-user`.

In the app's repo:
1. A Tailscale trust credential for the repo (subject for its `main` branch, tag `tag:ci`). The exact
   subject format is in the homelab's `docs/app-deploy.md` → *Tailscale trust credential for CI*.
2. Secrets: `TS_CLIENT_ID`, `TS_AUDIENCE`, `SERVER_HOST`, `REGISTRY_HOST`, `REGISTRY_USERNAME`,
   `REGISTRY_PASSWORD`, plus the app's own.
3. The deploy job above. Try it first with `dry-run: true` in a pull request.

## Rollback

Re-run the Deploy job of an older successful run. Its images, tagged with that commit, are still in
the registry, and its `.env` is rebuilt from the current secrets.

## Versions and pinning

Pin to a **full commit SHA**, with the version as a comment:
```yaml
- uses: sachin-acharya-projects/homelab-deploy@827d648f6aa7d02b88a4c09b17b9ec0e70dac5a4 # v1.0.1
```
A SHA can't be moved, so your deploy job runs exactly the code you reviewed. Dependabot's
`github-actions` ecosystem understands this format and opens a PR for each new release. (`@v1`
also works and follows the latest 1.x, but it's a moving tag.)

This repo protects its releases: releases are immutable, a ruleset blocks moving or deleting any
`vX.Y.Z` tag, and `main` can't be force-pushed or deleted. See [CHANGELOG.md](CHANGELOG.md).

## Security model

The security lives **on the server**, in `app-deploy`, not in this action. For every upload it checks:
- the GitHub identity token: GitHub's signature, issuer, audience `app-deploy`, expiry, single use;
- that the token's `repository` and `ref` match the app's `deploy.repo` / `deploy.ref`. **`app:` only
  says what to ask for.** A workflow in repo A that sets `app: <B's app>` is refused, because its token
  names repo A;
- the compose files against its policy (no privileged containers, bind mounts, published ports,
  foreign hostnames, networks or images).

This action is only a client that builds the upload. You can also write the steps yourself (checkout,
build/push, `.env`, token, `tar | tailscale ssh … app-deploy <app>`): the server treats that upload
exactly the same way. `required-env` is a fast, client-side check. The server enforces its own
`deploy.required_env` as well.

What the action does protect: secrets are passed via environment variables (never interpolated
into scripts), no values are printed, and the registry login and the bundle are removed at the end.

## Troubleshooting

| Error | Cause |
|---|---|
| `empty inputs: server-host …` | That secret isn't set in this repo (or the job runs for a fork/PR, where secrets are empty) |
| `required .env values are empty or missing: X` | Secret `X` isn't set, or isn't in `env` |
| `env line N is not KEY=VALUE` | Line N isn't `KEY=VALUE`. If it follows a secret, that secret contains a line break |
| `no GitHub identity token available` | The job lacks `permissions: id-token: write` |
| Tailscale login fails | The trust credential's subject doesn't match this repo/branch (see the homelab docs) |
| `deploy refused: '<app>' may only be deployed by …` | The server's `deploy.repo`/`deploy.ref` for the app names another repo or branch |
| `the compose files don't render` | A `${VAR:?}` in the compose files has no value in `env` |

## Development

`bash tests/run.sh` runs the tests (fake `docker`, `tailscale` and `curl`; no network). CI also runs
shellcheck, actionlint, and the action itself in dry-run mode on `tests/fixture/`.
