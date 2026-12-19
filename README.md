<p align="center">
  <img src="web/app/icon.svg" width="72" height="72" alt="loxbak logo" />
</p>

<h1 align="center">loxbak</h1>

<p align="center">
  Scheduled, pluggable backups for a Loxone Miniserver — one Docker
  container, one small web GUI, no cloud dependency.
</p>

> **Unofficial.** Not affiliated with, endorsed by, or supported by Loxone.
> "Loxone" and "Miniserver" are trademarks of their respective owner; this
> project just talks to the device over the FTP interface it already
> exposes.

## What this is

A Loxone Miniserver has no single-file "give me a backup" endpoint — it
exposes project/config data over FTP (the same admin credentials as the
web UI or Loxone Config), and firmware ≥ 16.1 disables that FTP access by
default, so you'll need to turn it on in the Miniserver's own settings
first. loxbak connects to that FTP server, mirrors the relevant files
incrementally (only re-downloading what changed since the last run),
zips the result, and hands the archive to one or more destinations you
configure — on a cron schedule, or on demand.

Everything runs as a single Go binary with an embedded web UI: no
separate database server, no message queue, nothing else to deploy.

## Features

- **Multiple schedules**, each with its own cron expression and
  destinations — e.g. daily to local storage, weekly to WebDAV, with
  independent retention per destination.
- **Three destination types**: local disk, WebDAV, and remote FTP(S),
  each pluggable — adding a new one is a small, self-contained change.
- **Retention/pruning**: keep the newest N backups per schedule per
  destination and let loxbak delete the rest automatically.
- **A backups view that reflects reality**: it lists what's actually
  stored on each destination, not just what loxbak's own history
  remembers, so it also surfaces (and can remove) backups that predate
  loxbak tracking them at all.
- **No separate account system.** The Miniserver credentials you log in
  with are validated live against the device itself and are what the
  scheduler later uses to run backups — nothing extra to manage.
- Credentials and destination secrets are encrypted at rest.

## Install

### Binary archives

Each release attaches one archive per platform, `loxbak_<version>_<os>_<arch>.tar.gz` (`<version>` has no leading `v`):

| Archive | Platform |
|---|---|
| `loxbak_<version>_linux_amd64.tar.gz` | 64-bit x86 Linux |
| `loxbak_<version>_linux_arm64.tar.gz` | 64-bit ARM Linux |
| `loxbak_<version>_linux_armv7.tar.gz` | 32-bit ARMv7 Linux |
| `loxbak_<version>_darwin_arm64.tar.gz` | Apple Silicon macOS |

Each archive holds the `loxbak` binary (web UI embedded), `README.md` and `LICENSE`. To check an archive before running
it, see [Verifying a release](#verifying-a-release). Set `DATA_DIR` when running outside a container, since the default
`/data` is usually not writable for a non-root user:

```sh
MASTER_KEY=<secret> DATA_DIR=./data PORT=8080 ./loxbak
```

### Container image

`ghcr.io/jorrite/loxbak:<version>` (the tag has the leading `v`, e.g. `v1.2.0`) or `:latest`, built for
`linux/amd64`, `linux/arm64` and `linux/arm/v7`. It is a distroless static image that runs as root, so an existing
root-owned `/data` volume keeps working.

```sh
docker run -d --name loxbak -p 8080:8080 -v loxbak-data:/data -e MASTER_KEY=<secret> ghcr.io/jorrite/loxbak:latest
```

See [Runtime configuration](#runtime-configuration) for the environment variables.

## Prerequisites (building from source)

- [mise](https://mise.jdx.dev/) (run `mise install` to get the pinned `go`, `bun` and `goreleaser`; `mise tasks` lists the available tasks)
- Docker (with buildx) for building the container image

## Development

Tool versions and task commands live in [`mise.toml`](mise.toml); [`mise.lock`](mise.lock) pins the exact versions,
download URLs and checksums for `linux-x64` and `macos-arm64`. CI and the release run the same tasks, so what passes
locally is what CI runs.

1. Install [mise](https://mise.jdx.dev/getting-started.html) (2026.11.10 or newer).
2. In the repository: `mise trust` (once), then `mise install`. This installs the pinned Go, bun and goreleaser.
3. `cp .env.example .env` (set `MASTER_KEY`), then `mise run dev`; `mise tasks` lists everything else.

```sh
mise run dev            # runs backend (go run) + frontend (next dev) concurrently
mise run dev-stop       # clears stale dev processes after an unclean exit
```

- Frontend dev server: http://localhost:3000
- Backend API/health: http://localhost:8080/api/health

| Task | What it does |
|---|---|
| `ci` | What the `go` and `web` jobs of CI run (`ci:go` and `ci:web`). The goreleaser snapshot and the Docker build are separate CI jobs |
| `ci:go` | `check:go-version`, `check:lock`, `fmt`, `vet`, `test`, `compile`. Needs only Go |
| `ci:web` | `check:frontend`, `test:frontend`. Needs only bun |
| `build` | Frontend static export embedded into the Go binary: `bin/loxbak` (alias of `build:backend`) |
| `compile` | `go build ./cmd/... ./internal/...`, without the frontend |
| `test` | `go test -race ./cmd/... ./internal/...` |
| `vet` | `go vet ./cmd/... ./internal/...` |
| `fmt` | Fails and lists the files `gofmt -l cmd internal` reports |
| `fmt:fix` | `gofmt -w cmd internal`, then `bun run lint --fix` in `web/` |
| `check:frontend` / `test:frontend` | `tsc` + eslint / the Next.js build (type-checks and compiles) |
| `check:go-version` | Fails when the `go` line in `go.mod`, the Go pinned in `mise.toml` and the `golang:X.Y` image in the `Dockerfile` differ in major.minor |
| `check:lock` | `mise lock --check`: fails when `mise.lock` does not cover `mise.toml` on both platforms |
| `snapshot` | `goreleaser check`, then a snapshot build of the four release archives with the frontend embedded. Never publishes, needs no Docker |
| `docker` | `docker build` of the image as `loxbak:dev` for the host platform (`--platform linux/arm/v7` for another one). Never pushes. Needs Docker and pulls the base images from Docker Hub and gcr.io |
| `release` | Builds the frontend, then `goreleaser release --clean`. Run by `release.yml`, not for local use |

Go is pinned as `go = "1.27"` in `mise.toml` (the lock holds the exact 1.27.x) and `go.mod` says `go 1.27`, so tests run
on the minimum supported version. `mise.toml` also sets `GOTOOLCHAIN=local`, so a `go.mod` bump without a matching
`mise.toml` bump fails instead of downloading an unpinned toolchain. The `Dockerfile` builds with a `golang:1.27` image
(also with `GOTOOLCHAIN=local`) and `check:go-version` fails when its tag differs from `go.mod`; its `oven/bun` tag
follows the `bun` pin in `mise.toml` by hand. Dependabot refreshes the base images of the `Dockerfile` (weekly, grouped,
`chore(deps)` titles) but never moves the `golang` tag (nor the `oven/bun` tag: its major, minor and patch bumps are all ignored, only the digest of the pinned tag is refreshed); a Go or bun bump is a manual change to
`mise.toml`, `mise.lock` and the `Dockerfile` (and `go.mod` for Go).

Tools in `mise.toml` are bumped by hand. Dependabot cannot track them, and it cannot track the `version:` input of
`jdx/mise-action` in the workflows either:

```sh
mise use goreleaser@X.Y.Z     # updates mise.toml and mise.lock
mise lock --bump go           # new patch of the floating Go pin
mise lock --check             # must pass
```

If you edit `mise.toml` by hand instead of using `mise use`, run `mise lock` afterwards (the platforms come from
`lockfile_platforms`); editing alone leaves `mise.lock` stale and `mise install` fails. Commit `mise.toml` and
`mise.lock` together.

### Workflow lockfile

The actions in `ci.yml` and `release.yml` are referenced by tag (`uses: owner/action@vX.Y.Z`), and
`.github/workflows/actions.lock` pins the commit of each one, including the actions they call themselves. Dependabot
proposes the action version bumps (weekly, grouped, `chore(ci)` titles so they never cut a release). The `actions-lock`
job in `ci.yml` fails if the lock is ever stale or a locked pin no longer verifies upstream.

Regenerate the lock after adding a workflow or changing any `uses:`:

```sh
mise run actions-lock         # gh actions-lock; needs network and an authenticated gh
mise run actions-lock:verify  # gh actions-lock --verify
```

The `gh` extension must be at the version CI pins (`gh extension install github/gh-actions-lock --pin v0.5.1`, or
`gh extension upgrade actions-lock`). `actions.lock` is machine-generated: never edit it by hand. These two tasks are
not part of `mise run ci`, because they need the network and `gh` auth. The extension release pinned in `ci.yml` is
bumped by hand.

## Building

```sh
mise run build          # frontend static export -> embedded into the Go binary at bin/loxbak
mise run snapshot       # the release archives (linux amd64/arm64/armv7, darwin arm64) into dist/, no publishing
mise run docker         # the image as loxbak:dev for the host platform (needs Docker)
```

## Runtime configuration

| Env var      | Required | Default | Purpose                                             |
|--------------|----------|---------|------------------------------------------------------|
| `MASTER_KEY` | yes      | —       | Key used to encrypt stored credentials at rest       |
| `PORT`       | no       | `8080`  | HTTP port                                            |
| `LISTEN_HOST` | no      | all interfaces | IP address to listen on, e.g. `127.0.0.1` or `::1` (a literal IP only: no host name, brackets or port) |
| `DATA_DIR`   | no       | `/data` | Where the SQLite DB and local-destination backups live |

By default loxbak listens on all interfaces. To keep it off the network, set `LISTEN_HOST=127.0.0.1` (or `::1`) and put
a reverse proxy in front of it; loxbak then only accepts connections from the same host. An invalid value stops loxbak
at startup with an error naming `LISTEN_HOST`. Inside a container the bound address is the container's own, so keep
`LISTEN_HOST` unset there and publish the port to the host loopback instead (`-p 127.0.0.1:8080:8080`).

Mount `/data` (or your `DATA_DIR`) as a persistent volume — it holds the
SQLite database and any `local`-destination backup archives.

## Releases

Releases are automated by [release-please](https://github.com/googleapis/release-please) and
[goreleaser](https://goreleaser.com), in `.github/workflows/release.yml`. Nobody tags by hand. The goreleaser job
installs the pinned tools with mise, builds the frontend and runs `mise run release` for the archives; the image is
built by a separate `image` job from the `Dockerfile` with `docker/build-push-action` and signed with cosign
(`sigstore/cosign-installer`). Pull requests run `mise run ci:go` and `mise run ci:web`, `mise run snapshot` (archives)
and a Docker build of all three platforms that pushes nothing. release-please reads its config and manifest from
`.github/release-please-config.json` and `.github/.release-please-manifest.json`.

- Merge pull requests into `main` with a conventional-commit title (squash merge): `feat:` bumps the minor version,
  `fix:` the patch.
- release-please keeps a "release PR" open with the changelog and version. Merging it creates a draft release and its
  tag; the same workflow then runs two jobs in parallel: goreleaser builds archives for `linux/amd64`, `linux/arm64`,
  `linux/arm/v7` and `darwin/arm64`, and the `image` job pushes `ghcr.io/jorrite/loxbak:vX.Y.Z` and `:latest` for
  `linux/amd64`, `linux/arm64` and `linux/arm/v7` and signs the image. The archives are signed once goreleaser is
  done, and the draft is published when the archives and the image are both finished. Releases are not marked as
  pre-releases.
- One-time repository setting: Settings > Actions > General > "Allow GitHub Actions to create and approve pull
  requests". Without it release-please cannot open the release PR.
- The workflow uses only `GITHUB_TOKEN`, no personal access token. Because of that, CI does not run automatically on
  the release PR (GitHub does not trigger workflows from `GITHUB_TOKEN` events); do not require checks on it.
- If a job fails after the release was created, use **Re-run failed jobs**. A fresh run would see no new release and
  would not rebuild. Re-running only the `image` job pushes the image again and signs the new digest. The `image` job
  runs in parallel with `goreleaser`, so if goreleaser or packslip fails, the image tags `vX.Y.Z` and `latest` are
  already pushed and signed while the release is still a draft; re-run the failed jobs to finish it.
- CI and the release archives build with the Go pinned in `mise.toml` (1.27.x) on purpose, so tests run on the
  minimum supported version; `mise run check:go-version` keeps it in step with `go.mod` and the `Dockerfile`. See
  [Development](#development).

### Verifying a release

The release attaches the archives `loxbak_<version>_<os>_<arch>.tar.gz` (`linux_amd64`, `linux_arm64`, `linux_armv7`,
`darwin_arm64`; `<version>` has no leading `v`), `loxbak_<version>_checksums.txt` and a signed
[packslip](https://packslip.dev) manifest, `packslip.sigstore.json`, covering the `.tar.gz` archives (not the checksums
file; there are no per-archive `.sha256` files any more). The manifest is signed keylessly from GitHub Actions (Sigstore), so there are no long-lived keys. Download the
manifest and an archive from the release, then:

```sh
packslip verify packslip.sigstore.json --artifact loxbak_1.2.0_linux_amd64.tar.gz
```

To also pin the signing workflow file, add
`--identity-prefix https://github.com/jorrite/loxbak/.github/workflows/release.yml@`.

`packslip verify` does **not** check the provenance attestation.
`gh attestation verify` does, so run both:

```sh
gh attestation verify <archive> --repo jorrite/loxbak
```

The attestation is created by the `packslip` job in `release.yml` over the archives it downloads from the draft
release, not at build time in the job that built them. It shows that `release.yml` in this repository attested those
exact files. It does not show that the same job built them.

The signer identity (for the archives and the image) is tied to `.github/workflows/release.yml`. Renaming or moving
that file breaks verification for consumers that pin it, and tools that remember the signer (such as `packslip
install` and mise) will refuse later releases until you approve the change.

#### Container image

The `ghcr.io/jorrite/loxbak` image is signed with [cosign](https://github.com/sigstore/cosign), also keylessly via
GitHub Actions OIDC, by the `image` job of `release.yml`. Images are signed with cosign v3 (v3.1.6), which stores the
signature as a Sigstore bundle attached to the image as an OCI referrer, so verify with cosign v3 or newer. Older
cosign releases may not find it. Verify with:

```sh
cosign verify ghcr.io/jorrite/loxbak:<tag> \
  --certificate-identity https://github.com/jorrite/loxbak/.github/workflows/release.yml@refs/heads/main \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

The identity ends in `refs/heads/main` because the release workflow (the `image` job is part of it) runs on a push to
`main`, not on the tag. The signature is on the digest of the multi-arch image index, not on a tag. Verifying a tag
resolves it to a digest first, and tags can move, so pinning by digest (`ghcr.io/jorrite/loxbak@sha256:...`) is
stronger.

## License

[MIT](./LICENSE).

If you end up running loxbak at scale or as part of something commercial,
I'd genuinely like to hear about it — open an issue or drop a line. Not a
requirement, just a nice thing to know.
