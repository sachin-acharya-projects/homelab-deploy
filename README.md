# homelab-deploy

A GitHub Action that deploys an app to the home server in one step: it builds the app's images,
pushes them to the homelab registry, and hands the release to the server's `app-deploy` hook over
Tailscale SSH. It replaces the ~100-line deploy job each app used to copy.

Used by [inkbound](https://github.com/sachin-acharya-projects/inkbound) (two images) and
[melora](https://github.com/sachin-acharya-projects/melora-music-stream) (one image, its own image
variable); both are good references.

```yaml
- uses: sachin-acharya-projects/homelab-deploy@827d648b90aebb2df2f41a07f6886ba6d7ca872e # v1.0.1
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
    - uses: sachin-acharya-projects/homelab-deploy@827d648b90aebb2df2f41a07f6886ba6d7ca872e # v1.0.1
      with:
        app: myapp
        # ...as above
```

## Examples

**Several images; the compose file uses `${REGISTRY}` and `${TAG}`** (inkbound's pattern):
```yaml
images: |
  myapp-api=./backend
  myapp-web=./frontend
compose-files: docker-compose.prod.yml
# docker-compose.prod.yml:  image: ${REGISTRY}/myapp-api:${TAG}
```

**One image at the repo root; the compose file takes the full reference in its own variable**
(melora's pattern). Set `tag` yourself so an `env` line can use it:
```yaml
images: myapp=.
tag: ${{ github.sha }}
env: |
  IMAGE=${{ secrets.REGISTRY_HOST }}/myapp:${{ github.sha }}
# docker-compose.prod.yml:  image: ${IMAGE:?}
```

**Another Dockerfile, build arguments:**
```yaml
images: myapp=.:docker/prod.Dockerfile
build-args: |
  APP_VERSION=${{ github.sha }}
```

**Optional settings:** list them in `env`; an empty one is left out, so the compose file's default
(`${SMTP_HOST:-mailpit}`) applies. Only `required-env` keys must have a value.
```yaml
required-env: DOMAIN POSTGRES_PASSWORD
env: |
  DOMAIN=${{ secrets.DOMAIN }}
  POSTGRES_PASSWORD=${{ secrets.POSTGRES_PASSWORD }}
  SMTP_HOST=${{ secrets.SMTP_HOST }}
  DEBUG=${{ secrets.DEBUG || 'false' }}
```

**Try it in a pull request** (no secrets, nothing deployed; checks inputs, renders compose, builds):
```yaml
- uses: sachin-acharya-projects/homelab-deploy@<sha> # v1.0.1
  if: github.event_name == 'pull_request'
  with:
    app: myapp
    dry-run: true
    images: myapp=.
    compose-files: docker-compose.prod.yml
    env: DOMAIN=example.com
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
| `tag` | 12 chars of the SHA | Image tag, also `TAG` in `.env`. Set it (e.g. `${{ github.sha }}`) when an `env` line needs the tag |
| `tag-latest` | `false` | Also tag and push `:latest`. Prefer deploying the commit tag: `:latest` makes rollbacks and "what's running?" harder |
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
   `REGISTRY_PASSWORD`, plus the app's own (see [Managing the secrets](#managing-the-secrets)).
3. The deploy job above. Try it first with `dry-run: true` in a pull request.

## Managing the secrets

Each app keeps three lists in step: the deploy step's `env:` input, a production `.env` example
(`.env.example` or `.env.production.example`, grouped by category), and `scripts/set-secrets.sh`.
[`extras/set-secrets.sh`](extras/set-secrets.sh) is the template: copy it to the app repo's
`scripts/` and edit its `SECRETS` table. It works from the repo root wherever it's kept. Then:

```bash
cp .env.example .env.production   # git-ignored; fill in only what you want to set
bash scripts/set-secrets.sh --list        # set / missing / obsolete secrets; changes nothing
bash scripts/set-secrets.sh               # set the missing ones (existing kept)
bash scripts/set-secrets.sh --update      # also replace existing ones that have a value in the file
bash scripts/set-secrets.sh --update X    # just X (asks if it has no value)
bash scripts/set-secrets.sh --dry-run ... # show what would change
```

It reads values from the environment, then the file (parsed, never sourced), then a prompt. It can
generate random values and derive defaults (`https://${DOMAIN}`). It checks values (hosts, URLs,
no `localhost` in production URLs, key length, leftover `example.com` placeholders) and sends them
to `gh` on stdin, never printed. A secret that isn't in the deploy step's `env:` never reaches the
server, so `--list` flags secrets the workflow doesn't use.

## Writing the deploy yourself

The action is a convenience, not a requirement. The server accepts any upload that follows this
contract, however it's made:
- stdin of `tailscale ssh <deploy-user>@<server> "sudo -n /usr/local/sbin/app-deploy <app>"` is a
  tar holding only regular files: `.env`, the app's compose files (names as in `deploy.files`) and
  `.oidc-token`;
- `.oidc-token` is the run's GitHub identity token for audience `app-deploy`, fetched from
  `$ACTIONS_ID_TOKEN_REQUEST_URL&audience=app-deploy` (needs `id-token: write`);
- images are pushed before the upload; the server never builds.

## Rollback

Re-run the Deploy job of an older successful run. It checks out that commit, rebuilds its images
under that commit's tag (the earlier push is still in the registry too) and deploys them. The
`.env` is built from the **current** secrets: rolling back code doesn't roll back a secret change.
Before rolling back across a database migration, check that the older code works with the newer
schema.

## Versions and pinning

Pin to a **full commit SHA**, with the version as a comment:
```yaml
- uses: sachin-acharya-projects/homelab-deploy@827d648b90aebb2df2f41a07f6886ba6d7ca872e # v1.0.1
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
shellcheck (scripts, tests, `extras/`), actionlint, and the action itself in dry-run mode on
`tests/fixture/`.

Releasing: add the version to [CHANGELOG.md](CHANGELOG.md), tag `vX.Y.Z` on `main`, publish a GitHub
release for it, and move `v1` (`git tag -f v1 && git push origin -f refs/tags/v1`). Callers pinned by
SHA then get a Dependabot PR. Tags `vX.Y.Z` can't be moved or deleted afterwards.
