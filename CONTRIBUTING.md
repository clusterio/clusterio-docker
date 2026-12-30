# Contributing

Thanks for helping improve **clusterio-docker** — pre-built Docker images for
running [Clusterio](https://github.com/clusterio/clusterio) clusters.

## Local development

```bash
cp .env.example .env          # set INIT_CLUSTERIO_ADMIN
docker volume create factorio-client
docker compose up -d          # web UI at http://localhost:8080
```

See [CLAUDE.md](CLAUDE.md) (“Development Workflow”) for the hot-deploy script,
custom-fork builds, and more. VSCode tasks for the common operations live in
`.vscode/tasks.json`.

## Testing

CI (`.github/workflows/docker-build.yml`) builds both images and runs the
integration suite: database/mod/instance seeding, instance start, and an
idempotent-restart check. The unit tests and the container acceptance runner that CI
also runs are described in [tests/README.md](tests/README.md). The `Clusterio: …` VSCode
tasks run the Clusterio source's own lint and tests in a `./clusterio` checkout.

Please make sure CI is green before requesting a merge.

## Branches & CI targets

**The default branch is `main`**, built from the `release` (npm) target — see
README → "Branch model". Base PRs on `main`. A `factorio-<X.Y>` branch builds the `custom`
target, for a Factorio version the npm release does not support.

- **Pull requests into `main`** and **`main`** build the `release` target
  (npm-published `@clusterio/*` packages, pinned via `CLUSTERIO_VERSION`). Experimental
  tag pushes request approval to promote the images already published from `main`.
- **Pull requests into `factorio-*` branches** build the `custom` target from the fork branch
  matching the PR's **base** — faithful to what the merge will publish (used when the npm release
  lags a new Factorio version). PR builds never push images.
- **Non-main branch _pushes_** build the `custom` target from the matching branch
  of the `solarcloud7/clusterio` fork (falling back to the fork's default branch).
- **Slash-named branches (`feat/...`, `docs/...`) intentionally get no push CI** — the `'*'`
  filter doesn't cross `/`, which keeps feature branches from publishing image tags. Open a PR
  into the target branch to get pre-merge validation instead.

## Releasing

Merge a green PR into `main` and wait for the accepted images to publish to `:main`
and `:edge`. Push a new experimental tag such as `2.1.2.r8-exp.1` or dispatch
[Promote release](README.md#promote-a-release) manually from `main`. Approve the
experimental pair, test it, and approve those digests for production. The workflow
creates the production tag. Increment `.rN` for Docker changes on the same Clusterio version.

## Pull requests

- Keep changes focused and update docs (README / CLAUDE.md / `docs/`) when
  behavior changes.
- Any change to image-affecting files (`Dockerfile.*`, `scripts/`,
  `docker-compose*.yml`, workflows) must include a `CHANGELOG.md` entry — CI's
  **changelog gate** fails the push build without one, and the top entry is
  published to the build's run summary.
- Don't commit secrets — `.env` is gitignored; only `.env.example` is tracked.
