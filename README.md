# RunPod images (d-laub)

One RunPod docker image (which also runs unchanged on CoreWeave — see
[`coreweave/`](coreweave)), built in GPU and CPU variants and pushed to
`ghcr.io/d-laub/runpod-image:*`.

## Layout

### [`generic/`](generic) — project-agnostic dev pod

Default image. `:latest` (default-branch alias) / `:gpu` / `:cpu`.

dlaub-togo shell + pixi globals + Claude tooling + RunPod secret wiring
(rclone / aws / wandb / git identity). Ephemeral `HOME=/root` — code lives in
GitHub, not on a volume. Does **not** clone any repo or fetch any data — bring
your own. See [`generic/README.md`](generic/README.md) for template secrets.

### [`coreweave/`](coreweave) — running on CoreWeave

No image of its own: Kubernetes manifests that run `:gpu` on a
CoreWeave node, with a Secret in place of RunPod template secrets and a
`shared-vast` PVC as `/workspace`. See [`coreweave/README.md`](coreweave/README.md).

## Tag matrix

| Image           | Variant | Moving tags                      | Immutable tag                     |
|-----------------|---------|----------------------------------|-----------------------------------|
| generic         | GPU     | `latest` (default branch), `gpu` | `gpu-<build_id>`                  |
| generic         | CPU     | `cpu`                            | `cpu-<build_id>`                  |

`build_id` is `<inputs10>-t<dlaub-togo-sha7>`. `inputs10` hashes the build
context (`generic/`), the workflow file (base images, build args) and Ubuntu's
current OpenSSH version, so the id
names everything that determines image content, not a commit. That keeps the
tag immutable (upstream `dlaub-togo` can trigger a rebuild of an unchanged repo
commit, see [CI](#ci)) and lets a PR's image be reused after merge.

Only pushes to `main`/`master` publish the moving tags. To publish a branch image, run `gh workflow run docker-image.yml --ref <branch>` (`workflow_dispatch`), which publishes `<branch>-gpu` / `<branch>-cpu`.

## Build locally

`generic/` is the docker build context:

```bash
# generic GPU
docker build generic/ -t ghcr.io/d-laub/runpod-image:gpu

# generic GPU, pinned to a specific upstream shell-env commit
docker build \
  --build-arg DLAUB_TOGO_REF=<dlaub-togo-sha> \
  -t ghcr.io/d-laub/runpod-image:gpu \
  generic/

# generic CPU
docker build \
  --build-arg BASE_IMAGE=runpod/base:1.0.3-ubuntu2404 \
  -t ghcr.io/d-laub/runpod-image:cpu \
  generic/
```

`DLAUB_TOGO_REF` defaults to `main` locally; CI always pins a resolved SHA.

SSH accepts keys only (`generic/sshd-key-only.conf`); the build fails if password
login is on or OpenSSH is older than the `OPENSSH_VERSION` CI passes.

## CI

[`.github/workflows/docker-image.yml`](.github/workflows/docker-image.yml) runs
in four jobs:

1. **`test`**: runs `bats generic/test/ coreweave/test/`. It runs alongside the
   image build but **gates** `promote`: `cpu-layout.sh` ships to
   `/etc/profile.d/`, so a regression in it breaks every login shell of every
   pod started from these images.
2. **`resolve`**: resolves `d-laub/dlaub-togo@main` to a commit SHA, looks up
   Ubuntu's current OpenSSH version (so the daily run rebuilds when there is a
   security update), derives `build_id`, then probes GHCR for `:{gpu,cpu}-<build_id>`.
3. **`generic`** (only if either image is missing): builds the GPU/CPU images
   and pushes only the immutable `:{gpu,cpu}-<build_id>` tag. The resolved
   upstream SHA is passed as the `DLAUB_TOGO_REF` build-arg. The build cache
   lives in GHCR as `:buildcache-{gpu,cpu}`.
4. **`promote`** (after `test` passes, never on PRs): points `:latest` / `:gpu`
   / `:cpu` (default branch) and `<branch>-{gpu,cpu}` at that image with
   `docker buildx imagetools create`. No build; takes seconds. It is the only
   job that moves tags.

PRs from this repo push only `:{gpu,cpu}-<build_id>`. Merging one to `main`
then promotes those images instead of rebuilding, as long as `main` and
`dlaub-togo` haven't moved since the PR's last build (the PR is built on its
merge with `main`). Fork PRs build without pushing.

### Rebuilding when the shell environment changes

The generic image installs [`d-laub/dlaub-togo`](https://github.com/d-laub/dlaub-togo)
at build time, so upstream commits must reach the published images. Two triggers
cover this:

- **Daily `schedule`** — always active, no credentials needed. Cheap: when
  upstream is unchanged the images already exist, so `promote` re-points the
  tags and nothing is built.
- **`repository_dispatch` (`dlaub-togo-updated`)** — the instant path, fired by
  `.github/workflows/notify-runpod-image.yml` in `dlaub-togo`. That workflow
  no-ops until the `RUNPOD_IMAGE_DISPATCH_TOKEN` secret (a PAT with `repo`
  scope on this repo) is set in `dlaub-togo`; `GITHUB_TOKEN` cannot dispatch
  across repos.

Triggering alone is not enough — the install is a single `RUN` layer, so without
`DLAUB_TOGO_REF` in the cache key a "rebuild" would restore the stale layer and
republish the old shell environment. Pinning the SHA is what makes the rebuild
real.

## Project-specific images

Layer them on top of this one instead of duplicating it: start the
`Dockerfile` with `FROM ghcr.io/d-laub/runpod-image:gpu-<build_id>` (the
immutable tag) and add only the project's layers.
