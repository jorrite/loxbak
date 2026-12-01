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

## Prerequisites

- [mise](https://mise.jdx.dev/) (run `mise install` to get the pinned `go` and `bun`; `mise tasks` lists the available tasks)
- Docker (with buildx) for building the container image

## Development

```sh
cp .env.example .env   # set MASTER_KEY
mise run dev            # runs backend (go run) + frontend (next dev) concurrently
```

- Frontend dev server: http://localhost:3000
- Backend API/health: http://localhost:8080/api/health

## Building

```sh
mise run build          # frontend static export -> embedded into the Go binary at bin/loxbak
mise run docker-build  # multi-arch (amd64/arm64) Docker image
```

## Runtime configuration

| Env var      | Required | Default | Purpose                                             |
|--------------|----------|---------|------------------------------------------------------|
| `MASTER_KEY` | yes      | —       | Key used to encrypt stored credentials at rest       |
| `PORT`       | no       | `8080`  | HTTP port                                            |
| `DATA_DIR`   | no       | `/data` | Where the SQLite DB and local-destination backups live |

Mount `/data` (or your `DATA_DIR`) as a persistent volume — it holds the
SQLite database and any `local`-destination backup archives.

## Verifying a release

Each release attaches a signed [packslip](https://packslip.dev) manifest,
`packslip.sigstore.json`, covering the Linux `.tar.gz` tarballs. It is signed
keylessly from GitHub Actions (Sigstore), so there are no long-lived keys.
Download the manifest and a tarball from the release, then:

```sh
packslip verify packslip.sigstore.json --artifact <tarball>
```

To also pin the signing workflow file, add
`--identity-prefix https://github.com/jorrite/loxbak/.github/workflows/release.yml@`.

`packslip verify` does **not** check the provenance attestation.
`gh attestation verify` does, so run both:

```sh
gh attestation verify <tarball> --repo jorrite/loxbak
```

The attestation is created by the `packslip` job in `release.yml` over the
tarballs it downloads from the published release, not at build time in the job
that built them. It shows that `release.yml` in this repository attested those
exact files. It does not show that the same job built them.

The signer identity (for the tarballs and the image) is tied to
`.github/workflows/release.yml`. Renaming or moving that file breaks
verification for consumers that pin it, and tools that
remember the signer (such as `packslip install` and mise) will refuse later
releases until you approve the change.

### Container image

The `ghcr.io/jorrite/loxbak` image is signed with
[cosign](https://github.com/sigstore/cosign), also keylessly via GitHub Actions
OIDC. Images are signed with cosign v3 (v3.1.5), which stores the signature as
a Sigstore bundle attached to the image as an OCI referrer, so verify with
cosign v3 or newer. Older cosign releases may not find it. Verify with:

```sh
cosign verify ghcr.io/jorrite/loxbak:<tag> \
  --certificate-identity https://github.com/jorrite/loxbak/.github/workflows/release.yml@refs/heads/main \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

The signature is attached to the image digest, not to a tag. Verifying a tag
resolves it to a digest first, and tags can move, so pinning by digest
(`ghcr.io/jorrite/loxbak@sha256:...`) is stronger.

## License

[MIT](./LICENSE).

If you end up running loxbak at scale or as part of something commercial,
I'd genuinely like to hear about it — open an issue or drop a line. Not a
requirement, just a nice thing to know.
