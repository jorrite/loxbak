# loxbak

A single Docker container that backs up a Loxone Miniserver on a schedule, to
one or more pluggable destinations, configured through a small, minimal web
GUI.

Inspired by (and a modernization of) three prior-art projects:
- https://github.com/jereminius/loxonebackup
- https://github.com/jokay/docker-loxone-backup
- https://github.com/christianTF/LoxBerry-Plugin-LoxberryBackup

## How a Loxone backup actually works

There is no single-file HTTP "give me a backup" endpoint. The Miniserver
exposes an **FTP server** (same admin credentials as the web UI / Loxone
Config) whose filesystem contains the project files. A backup is: sync via
FTP into a persistent local mirror, snapshot that mirror into a single
archive, hand the archive to a destination.

- **The local mirror is persistent, not per-run.** `internal/ftp.Mirror`
  syncs into `$DATA_DIR/mirror`, which survives across runs and container
  restarts (same volume as the SQLite DB and local-destination archives).
  Every run does an incremental, `rsync`-shaped sync against it: a file is
  only re-downloaded if its size or mtime (`LIST`'s timestamp, compared
  with a 2-minute tolerance since directory-listing timestamps are
  typically minute-, not second-, resolution) has changed since the last
  sync, and a file/directory no longer reported by the Miniserver is
  pruned from the mirror. On a Miniserver where most project files don't
  change between runs, this makes a scheduled backup's FTP work
  proportional to what actually changed, not the whole tree — the
  "snapshot" step (zipping the mirror into the run's archive) still
  produces a full archive every time, only the FTP fetch itself is
  incremental. Because every schedule shares this one mirror (v1 supports
  a single Miniserver, see Non-goals), `internal/scheduler.mirrorMu`
  serializes the sync-then-archive section so two runs (e.g. a cron run
  overlapping a manual "run now") can't race each other over the same
  directory.

Constraints that shape the implementation:
- **Firmware ≥ 16.1 disables FTP by default.** The user must enable FTP
  access in the Miniserver's settings before this tool can do anything.
  Surface this clearly in connection-test errors, not just in docs.
- The Miniserver may require **explicit TLS (FTPES)**, not plain FTP or
  implicit FTPS. The FTP client must support `AUTH TLS`.
- Treat the Miniserver credentials as sensitive — Loxone has shipped a
  security fix specifically for FTP access abuse in the past.
- **`/sys/` is excluded from the mirror entirely.** It holds
  firmware/NOR-flash images, not project/config data, and is the source of
  two distinct real-world errors: `RETR` returning `550 "Permission
  denied"` on individual files, and `LIST` itself returning `550 "Can't
  check for file existence"` on the directory. Loxone's own Exosphere cloud
  backup targets project/config state, not firmware, so skipping `/sys`
  matches that scope rather than narrowing it arbitrarily — everything else
  under the FTP root is still mirrored, since there's no confirmed
  authoritative scope narrower than "root minus /sys" (community docs on
  the full layout are fragmentary, and both prior-art projects mirror the
  whole tree with no exclusions).
- **A directory listing failure only skips that subtree, not the whole
  backup.** `internal/ftp.Mirror` does its own recursive `LIST` rather than
  using `jlaffaye/ftp`'s `Walker`, because `Walker.Next()` aborts the
  *entire* walk the moment `LIST` fails on any one directory (confirmed by
  reading its source) — too fragile against a Miniserver FTP account that
  can't fully list/read its own tree. A `LIST` failure is logged at WARN
  and that directory is skipped; siblings still get mirrored. Individual
  file download failures (`RETR` `550`) get the same per-file skip
  treatment — confirmed against a real Miniserver's error log, not
  hypothetical.

## Architecture

Single container, single process, single port.

- **Backend: Go.** Owns the HTTP API, the scheduler, the FTP/FTPS client,
  the WebDAV client, encryption, and serves the built frontend as static
  files. Chosen over Rust for mature FTPS libraries and trivial
  `GOARCH=arm64 go build` cross-compilation (no cross toolchain needed) —
  matters because this targets Raspberry Pi / NAS homelab boxes as much as
  amd64. Package layout: `cmd/loxbak` (entrypoint) and
  `internal/{api,scheduler,destinations,ftp,crypto,session,db,web}`.
- **Frontend: Next.js, App Router, TypeScript, static export
  (`output: 'export'`).** Built at Docker build time (the bun stage of the
  Dockerfile) and, for the release archives, by `mise run snapshot`/`release`
  before goreleaser compiles; the Go binary just
  serves the resulting static files (embedded via `go:embed all:static` —
  note the `all:` prefix is required, since plain `go:embed static` silently
  drops any file/directory starting with `_` or `.`, which is exactly what
  Next's `_next/` asset directory does). No Node process ever runs in the
  final image — this stays a single Go binary at runtime.
- **Storage: SQLite**, embedded via a pure-Go driver (`modernc.org/sqlite` —
  no CGO, so cross-compilation and scratch/distroless images stay simple).
  No separate DB process. The `.db` file lives on the same mounted volume as
  local-destination backup archives (`/data`), never inside the image layer
  — it must survive container recreation.
- **No ORM, no web framework, no heavy UI kit.** Standard library
  `net/http` (Go 1.22+ pattern routing) is enough for this API's size.
  Fewer dependencies is a deliberate choice here, not an oversight — it
  keeps the image small and the audit surface small, and it fits the
  Rams "as little design as possible" ethos this project is going for on
  the code side too, not just the UI.
- **Toolchain and task runner: `mise`.** `mise.toml` pins the toolchain
  (`go`, `bun`, `goreleaser`) and defines the tasks (`mise tasks` lists
  them; the longer ones, `dev`, `dev-stop` and `build:backend`, are bash
  files in `mise-tasks/`). `mise.lock` pins exact versions and checksums for
  `linux-x64` and `macos-arm64` (`lockfile_platforms`); after editing
  `mise.toml` run `mise lock` and commit both together. `[env]
  GOTOOLCHAIN = "local"`, so a `go.mod` bump without a `mise.toml` bump fails
  instead of downloading an unpinned toolchain. `go` is a floating minor
  (`1.27`, the lock holds the exact patch) and must match the `go` line of
  `go.mod` and the `golang` image tag in the Dockerfile (`mise run
  check:go-version` fails otherwise); the `bun` pin must match the `oven/bun`
  image tag by hand. They have to change together, and Dependabot only sees
  the Dockerfile side. First use in a fresh
  checkout needs `mise trust`, then `mise install`. `bun` is the Node
  package manager (not npm/yarn/pnpm) for the frontend.

### Local dev: two ports, one origin in production

`mise run dev` runs the Go backend (`:8080`) and `next dev` (`:3000`)
concurrently — cross-origin from the browser's perspective, unlike
production where the Go binary serves both the API and the static frontend
on one port. Two things make that work:
- The backend's CORS middleware (`internal/api/middleware.go`) reflects
  `Access-Control-Allow-Origin` back only for `localhost`/`127.0.0.1`
  origins — harmless in production, where requests are same-origin anyway
  and no `Origin`-matching logic even runs.
- `web/lib/api.ts` points at `http://localhost:8080` when
  `NODE_ENV === 'development'` (set automatically by `next dev` vs.
  `next build`) and at a relative path otherwise — no manual env var needed
  for the common case.

`mise run dev` requires a `.env` with `MASTER_KEY` (`cp .env.example .env`)
and preflight-checks that `:8080`/`:3000` are free before starting, since a
`mise run dev` stopped by closing the terminal (rather than Ctrl-C) can
orphan its child processes. `mise run dev-stop` clears that stale state.
Only `dev` and `dev-stop` read `.env`, and a variable already set in your
shell wins over the `.env` value (like `just`'s `dotenv-load` did); `.env` is
deliberately not loaded globally, so it stays out of the check/build tasks.
Ctrl-C and a closed terminal both stop the backend and frontend cleanly; a
plain `kill` of the mise process is *not* forwarded to the task by mise and
orphans them, which is what `dev-stop` is for.

## Auth model

No separate user/password system. The Loxone Miniserver credentials *are*
the login:

1. Login screen asks for Miniserver host, username, password.
2. Backend validates live against the Miniserver (an actual FTP login
   attempt) — no separately-stored "is this right" check.
3. On success: encrypt and upsert the credential, open a session (signed
   cookie backed by a `sessions` table with expiry), and that stored
   credential becomes what the scheduler uses for backups.
4. If the Miniserver password changes, the next login naturally refreshes
   the stored one.

This means anyone who can authenticate to the Miniserver is authorized to
manage its backups — no password reset flow, no user table to maintain.

Assumption: the container itself sits behind Tailscale/LAN/a reverse proxy.
This credential gate is a second layer, not a substitute for network-level
trust.

## Secrets at rest

All stored credentials (Loxone connection, WebDAV destination configs) are
encrypted with AES-GCM using a key derived from a required `MASTER_KEY`
env var. The session-signing secret is generated on first run and stored in
a `settings` table (not env-configured — one less thing to set up).

Losing `MASTER_KEY` means losing access to stored credentials, not to backup
archives themselves (those aren't encrypted by this app).

## Destinations (pluggable)

```go
type Destination interface {
    Name() string
    Store(ctx context.Context, meta BackupMeta, r io.Reader) error
}
```

v1 ships three:
- **local** — writes into `/data/backups/<destination>/...` on the machine
  running loxbak. Worth being explicit about in the UI: "local" means the
  loxbak host's own filesystem, not anything on the Miniserver — the
  Miniserver's own FTP server is always the backup *source*, never a
  destination.
- **webdav** — via `github.com/studio-b12/gowebdav`; developed against
  Fastmail's WebDAV endpoint but generic to any WebDAV server
- **ftp** — uploads to a remote FTP(S) server via `internal/ftp.Connect`
  (the same explicit-TLS-then-plain-fallback dial logic used to *fetch*
  from the Miniserver, reused here in the opposite direction/STOR instead
  of RETR)

A destination is a Go type implementing this interface plus a JSON config
struct, registered in a small registry at startup (`internal/destinations`,
`init()` + `Register`). Adding a new destination (e.g. S3, Backblaze B2)
means: implement the interface, register it, add a matching config form on
the frontend. `destinations.type` has **no DB-level CHECK constraint** —
validity is enforced by the Go registry (`Build` returns an error for an
unregistered type), specifically so adding a destination type never needs a
schema migration.

Two capabilities are optional per destination type, both entirely on top of
`List`/`Delete` rather than each destination reinventing them:

```go
type Lister interface {
    List(ctx context.Context) ([]BackupEntry, error)
    Delete(ctx context.Context, filename string) error
}
type Reader interface {
    Open(ctx context.Context, filename string) (io.ReadCloser, error)
}
```

**All three built-in destinations implement `Lister`** — `local` off its
own filesystem, `webdav` via `gowebdav.ReadDir`/`Remove`, `ftp` via a fresh
`LIST`/`DELE` connection per call (same dial/login helper `Store` uses).
Only `local` implements `Reader` (download); the other two can list and
delete their own backups but can't stream one back yet, since that's a
bigger lift for `ftp` specifically (keeping a connection alive across an
HTTP response). A destination that implements neither just means the
Backups page has nothing to show/download/delete for it, not an error.

Retention (e.g. "keep last 14") is a property of a schedule–destination
pairing, not of the destination itself — the same destination can be used
by two schedules with different retention policies. Enforcement
(`destinations.Prune`, one shared implementation, not one per destination
type) type-asserts for `Lister`, matches stored files by the schedule's
sanitized filename prefix (one destination's directory can hold backups
from multiple schedules), and deletes all but the newest `keep` — archive
filenames end in a lexically-sortable timestamp, so this needs no parsing.
`scheduler.storeToDestination` calls it after a successful `Store` when
`retention_count > 0`. Deleting a file this way also deletes its
`run_destination_results` row (`db.DeleteRunDestinationResultByFilename`)
so the Backups page doesn't keep offering a file that's already gone — the
`runs` row itself is left alone; pruning is retention, not a request to
forget the run happened.

A destination can't be deleted while any schedule still references it
(`db.DeleteDestination` returns `ErrDestinationInUse`, surfaced as `409`) —
`schedule_destinations.destination_id` has `ON DELETE CASCADE`, so without
this guard a delete would silently drop the destination out of any schedule
using it rather than refusing. `DELETE /api/destinations/{id}?purge=true`
additionally lists and deletes everything the destination's `Lister`
reports, best-effort — the destination row still has to build successfully
and pass the in-use check first; purge failures are logged, not fatal to
the deletion that already succeeded.

## Schema migrations

Purely additive changes stay exactly as originally designed: numbered
`.sql` files in `internal/db/migrations/`, `CREATE TABLE IF NOT EXISTS`,
safe to replay on every startup, no version tracking needed.

Non-additive changes (anything SQLite can't `ALTER` in place — widening a
`CHECK` constraint, changing a column type) need a real rebuild — a
`CREATE new table` / `INSERT ... SELECT` / `DROP old` / `RENAME` — which is
*not* safe to replay every startup. `internal/db/migrations.go` now tracks
a `schema_version` row in `settings` and only applies migrations whose
numeric filename prefix is greater than the recorded version, so each
non-idempotent migration runs exactly once. Existing (pre-tracking)
databases default to version 0 and transparently pick up every migration
in order, including the harmless-to-replay early ones. `0002_*.sql` is the
first real example: rebuilding `destinations` to drop its `type` CHECK
constraint (see Destinations, above) — worth reading as the template for
the next non-additive change.

## Scheduling model

Multiple named schedules, each independently configured:
- cron expression (`github.com/robfig/cron/v3`)
- one or more destinations, each with its own retention policy
- enabled/disabled toggle

This is what lets someone run an actual backup *strategy* — e.g. daily to
local storage keeping 14, weekly to WebDAV keeping 8 — rather than one
global backup job. `schedules`, `schedule_destinations`, and `runs` (history:
started_at, finished_at, status, size, filename, per-destination result,
error) are the core tables.

The Backups page (`GET /api/backups`) is **not** a view over the `runs`
table — it lists what's actually stored, live, on every destination that
implements `Lister` (see Destinations, above), one row per
(destination, filename). A schedule with two destinations produces two rows
per run, and — deliberately — this also surfaces backups that predate
loxbak tracking runs at all, or whose `run_destination_results` row was
since pruned: nothing about this view depends on local history existing.
`handleListBackups` enriches each entry when a match *does* exist
(`db.FindRunInfoByDestinationAndFilename`, joining on destination id +
filename) to show the real schedule/started/duration; when it doesn't, it
falls back to a best-effort schedule match by filename prefix
(`scheduler.SanitizeName`) and a "started" time parsed back out of the
archive's own embedded timestamp (`scheduler.ParseArchiveTimestamp`) rather
than the file's mtime, which download/reupload can disturb. Download
(`GET /api/backups/{destinationId}/{filename}/download`) and remove
(`DELETE /api/backups/{destinationId}/{filename}`) both go straight at the
destination via `Reader`/`Lister` — not through run history — which is what
makes removal actually work for every destination type, not just `local`.
`runResponse` (the `/api/runs` history endpoint) intentionally has no
download/delete of its own anymore; that's what `/api/backups` is for.

The enabled/disabled toggle is just a full `PUT /api/schedules/{id}` with
the other fields unchanged and `enabled` flipped — there's no separate
enable/disable endpoint. `s.reloadScheduler()` re-syncs cron entries from
the DB after every schedule CRUD change, so a disabled schedule's cron
entry is actually removed, not just hidden in the UI.

A schedule can also be run immediately, outside its cron expression, via
`POST /api/schedules/{id}/run` (the "run now" button in the UI). It creates
the `runs` row synchronously and returns right away (`202`, status
`running`); the actual backup executes in the background
(`scheduler.TriggerRun`, in `internal/scheduler/job.go`), so the request
doesn't block for however long the backup takes — the client polls
`GET /api/runs/{id}` for the outcome. `TriggerRun` and the cron-driven
`RunSchedule` share the same execution path (`executeAndFinish`); only how
the run gets started and how its result gets back to the caller differ.

## UI direction

Dark-first, minimal, Dieter Rams sensibility — nothing on screen that isn't
load-bearing. Closest reference is oxide.computer (specifically their own
console UI, not just the marketing site's visual mood), then vercel.com,
warp.dev, tailscale.com.

Loxone's actual palette, sampled from `loxone.com`'s own shipped stylesheet
(`aurora.loxone.com`'s design tokens) — not the brand-manual PDF, which
turned out not to match what the live site actually ships:

| Name (token)         | Hex       | Use                                    |
|----------------------|-----------|------------------------------------------|
| `loxone-green`       | `#8cff70` | Primary accent — the one green in the UI |
| `loxone-green-deep`  | `#34ce08` | Denser variant (Loxone's own light-theme accent; available for hover/pressed states) |
| `loxone-canvas`      | `#171717` | Dark background — a neutral near-black, not blue-tinted |
| `loxone-grey`        | `#737373` | Borders, secondary/muted text |

These are raw tokens (`app/globals.css`, tier 1); the app consumes them only
through semantic tokens (`surface-default`, `content-accent`,
`status-error`, etc., tier 2) so the palette can change in one place.

Fonts are Geist Sans and Geist Mono (the `geist` npm package) — free,
OFL-licensed stand-ins for Oxide's actual (commercial, unlicensable-here)
GT America Mono / Suisse Int'l pairing, chosen because Vercel is also a
named reference. Monospace is for technical values (timestamps, sizes, cron
expressions, hosts, badges) but used deliberately, not everywhere — Oxide's
own display headings are set in their *sans* face at a light-ish weight
with tight negative tracking, not mono. No component kit that fights this
— Radix primitives (unstyled) for accessible dialogs/menus/checkboxes/
tooltips are used (`@radix-ui/react-dropdown-menu`, `@radix-ui/react-checkbox`,
`@radix-ui/react-alert-dialog`, `@radix-ui/react-tooltip`), with the visual
layer hand-rolled on top with Tailwind, matching the colored-button formula
below (e.g. `components/ui/Checkbox.tsx`'s checked state).

`components/icons.tsx` is a thin re-export of `@radix-ui/react-icons`
(MIT) — `MoreIcon`/`AddRoundelIcon` used to be path data copied straight
out of `@oxide/design-system` (MPL-2.0, a real problem: file-level
copyleft, and those files were never carrying the required license
notice), which is what prompted moving the whole icon set to Radix rather
than patching just those two. `DestinationIcon` (aliased from `StackIcon`)
is the one approximation — Radix has no exact "destinations" glyph, so
"layered shapes" stands in for "multiple configured storage targets".

Patterns pulled directly from Oxide's actual console markup (not just their
homepage mood), in `components/ui/Badge.tsx` and the page headers/tables in
`app/*/page.tsx`:
- **Badges** are a soft tint + a `ring` (not a `border`) in the same color,
  tiny (`h-4`), uppercase mono text — a wash of color for definition, not a
  filled chip.
- **Sidebar nav** items carry a small inline icon each; the active item gets
  an absolutely-positioned tinted highlight bleeding slightly past the row's
  own padding, not just a background-color swap.
- **Page headers** pair a small icon with the title, both in the accent
  color.
- **Data tables** get a tinted header row with vertical cell dividers
  (`bg-surface-overlay`, `border-r`), compact `h-10` rows, and icon-only row
  actions (a small SVG button, not a text "Delete" button).
- Chrome is intentionally sparse: Oxide's own site has exactly one
  `box-shadow` in its whole stylesheet and radii mostly under 4px — avoid
  glow effects and `rounded-lg`-and-up pill shapes.

Original ascii/terminal-inspired components (not copied from Oxide's own
MPL-2.0 code, which is product-specific to their VM console) live in
`components/ascii/`: `Spinner` (braille-frame spinner with a `minTime` guard
so fast operations don't flash it) and `BootSequence` (typewriter-revealed
lines for the login flow, respects `prefers-reduced-motion`).

**Gotcha**: the semantic color tokens are defined as chained CSS custom
properties (`--status-success: var(--color-loxone-green)`). Tailwind's
`bg-x/10`-style opacity modifiers still resolve correctly through that
chain (verify with the full compiled CSS, not `grep | head -1` — Tailwind
emits a plain fallback rule *and* an `@supports (color: color-mix(...))`
enhanced rule for the same selector, and truncating the grep can make the
fallback look like the only rule and the whole mechanism look broken when
it isn't).

## Explicit non-goals for v1

- Multiple Miniservers per instance (schema allows it later; UI doesn't
  need to yet)
- Cloud destinations beyond WebDAV (S3, B2, etc. — architecture supports
  adding them, just not building them now)
- Multi-user auth / RBAC
- Notifications (email/MQTT/webhook on backup success or failure) — a
  reasonable future addition, deliberately out of v1 scope

## Repo layout

The Go module lives at the repo root (not nested under a `backend/`
directory) — idiomatic for a Go binary that just embeds a built frontend
as its one real output, and `cmd/`/`internal/` already provide the
top-level namespacing a wrapping directory would otherwise redundantly add.
`web/` is the one subdirectory that needs its own root, since it's a
separate `bun`/Next.js toolchain:

```
cmd/loxbak/  entrypoint
internal/    api, scheduler, destinations, ftp, crypto, session, db, web
web/         Next.js app (bun), static export
mise.toml    toolchain pins + tasks (ci, ci:go, ci:web, fmt, vet, test, build, snapshot, docker, release, ...)
mise.lock    exact tool versions/checksums (go, bun, goreleaser)
mise-tasks/  dev, dev-stop, build/backend (the longer tasks, as bash files)
scripts/     with-embedded-frontend (embeds the export around goreleaser)
Dockerfile   multi-stage: frontend build -> backend build -> distroless/static runtime
.goreleaser.yaml  release archives (the image is the Dockerfile)
.github/     workflows (ci, release, actions.lock), release-please config + manifest, dependabot
```

`internal/web/static/index.html` is a committed placeholder — `go:embed`
fails to compile against a missing/empty directory. `mise run build:backend`
(`mise run build` is an alias for it) swaps in the real Next.js export for
the build, then restores the placeholder afterward — on every exit,
including a failed `go build` — so the tracked tree never shows the
generated files as a diff. `mise run snapshot` and `mise run release` do the
same around goreleaser (see "CI/CD").

The image targets `linux/amd64`, `linux/arm64` and `linux/arm/v7` via buildx;
the release archives are `linux/amd64`, `linux/arm64`, `linux/arm/v7` and
`darwin/arm64`. Runtime env: `MASTER_KEY` (required), `PORT` (default 8080),
`LISTEN_HOST` (optional literal IP; unset listens on all interfaces, `:PORT`;
validated by `listenAddr` in `cmd/loxbak/main.go`, which exits non-zero naming
`LISTEN_HOST` on a bad value), `DATA_DIR` (default `/data`).

## CI/CD

Two workflows, deliberately kept on opposite sides of a hard line: nothing
that touches a secret ever runs against unreviewed PR content. The shape
follows the user-level skill `go-binary-docker-standard` (reference
implementation: the reference repo); loxbak's deliberate differences are
the two toolchains (Go and bun), the `bun` stage in the Dockerfile and the
`distroless/static-debian13` base *without* `:nonroot` (below).

Every CI and release command is a mise task; workflows only call `mise run`.
The exceptions: the `docker` job of `ci.yml` and the `image` job of
`release.yml` (`docker/build-push-action`, and in `image` the cosign signing:
they need buildx and registry credentials), the `jdx/packslip` step, the
publish guard (draft check and undraft) in `release.yml`, and the
`gh actions-lock --verify` step in `ci.yml` (the extension is not a mise tool).

- **`ci.yml`** (`push: main` and `pull_request`; no secrets, `contents: read`,
  `persist-credentials: false` on every checkout) — jobs:
  - `go` runs `mise run ci:go` (`check:go-version`, `check:lock`, `fmt`, `vet`,
    `test` with `-race`, and `compile`, a plain `go build` of every package
    that needs no bun) and `web` runs `mise run ci:web` (`check:frontend`: tsc
    + eslint; `test:frontend`: the Next.js build). `mise run ci` runs both
    locally, so "it passed locally" and "CI is green" mean the same thing.
    Both jobs use `jdx/mise-action` with `install_args` limited to what the
    job needs (`go` or `bun`) plus `MISE_TASK_RUN_AUTO_INSTALL=false`, since
    otherwise `mise run` installs every tool in `mise.toml` anyway. The mise
    version is pinned with the action's `version:` input (2026.11.16), which
    Dependabot cannot track; bump it by hand in every `mise-action` step.
  - `snapshot` (PRs only, `fetch-depth: 0`) runs `mise run snapshot`:
    `goreleaser check`, then a snapshot build of all four archives. It builds the
    frontend first and never publishes. It is not a required check yet.
  - `docker` (PRs only) builds the image for `linux/amd64`, `linux/arm64` and
    `linux/arm/v7` with `push: false`, `build-args: VERSION=dev`,
    `provenance: false`, `sbom: false`, no cache: the same inputs as the
    `image` job minus tags, push and signing.
  - `actions-lock` runs `gh actions-lock --verify` (below).

  Deliberately *not* `pull_request_target` — that event runs with the base
  repo's secrets and write-scoped token, and a workflow that then checks out
  and executes the PR's own code under that context is the standard Poisoned
  Pipeline Execution setup. Plain `pull_request` is what's actually safe here:
  GitHub withholds repo secrets from fork PRs on that event by default, and
  `ci.yml` has none to withhold in the first place.
  `main`'s branch protection (classic, `strict` up-to-date branches, admins
  enforced — so nobody bypasses it) requires the `go`, `web`, `docker` and
  `actions-lock` checks by name — if any job is ever renamed, the protection
  rule needs updating to match or merging locks up entirely (nothing can
  satisfy a check that no longer reports). `snapshot` is not in that list until
  the owner adds it. Consequence worth knowing: PRs opened with the default
  `GITHUB_TOKEN` (release-please's release PR) don't trigger `pull_request`
  workflows, so those checks never report on them and the PR can't merge until
  something triggers CI on it.
- **`release.yml`** (`push: main` and `workflow_dispatch`; `permissions: {}`
  with grants per job; `concurrency: release`, no cancel). The filename and the
  signer identity `.../.github/workflows/release.yml@refs/heads/main` (issuer
  `https://token.actions.githubusercontent.com`) are what consumers verify
  against; renaming or moving the file breaks verification for those that pin it.
  Auth is `GITHUB_TOKEN` only, no PAT, so tags and releases it creates do not
  trigger other workflows: the jobs are chained with `needs:` instead of
  `push: tags` / `release: created`. Flow:
  1. `release-please` (`googleapis/release-please-action`, `config-file`
     `.github/release-please-config.json`, `manifest-file`
     `.github/.release-please-manifest.json`, `release-type: go`) keeps a
     release PR up to date from conventional commits; merging it creates a
     **draft** release and its tag (`draft` and `force-tag-creation` in the
     config) and nothing else. Outputs: `release_created`, `tag_name`, `sha`.
     The repo also needs "Allow GitHub Actions to create and approve pull
     requests" under Settings → Actions → General (off by default); without it
     release-please fails at the PR-creation step.
  2. Then, in parallel and only if `release_created == 'true'`: `goreleaser`
     (checks out the tag, `mise-action` with `cache: false`, `mise run release`,
     `contents: write` only) builds the frontend, embeds it and attaches the
     archives (`linux/amd64`, `linux/arm64`, `linux/arm/v7`, `darwin/arm64`,
     named `loxbak_<version>_<os>_<arch>.tar.gz`, no leading `v`; the default
     name template keeps `armv7`) and `loxbak_<version>_checksums.txt` to the
     draft; and `image` (needs `release-please` only) builds the multi-arch
     image from the tag with `docker/build-push-action`, pushes
     `ghcr.io/jorrite/loxbak:v<version>` and `:latest` (GHCR only, no Docker
     Hub) and signs it with cosign. `image` is the only job with
     `packages: write`. The Dockerfile only runs the build on the build
     platform, so no QEMU is needed.
  3. `packslip` (needs `goreleaser`; `jdx/packslip` with explicit `tag`,
     `commit` = `needs.release-please.outputs.sha`, `download: loxbak_*.tar.gz`
     so only the archives are signed, never the checksums file) signs the
     archives keylessly and, because the repo is public, attests their
     provenance (`attest: true`, permissions `contents: write` — a draft is
     invisible to a `contents: read` token and the action uploads
     `packslip.sigstore.json` itself — `id-token: write`, `attestations:
     write`). The attestation covers the archives as downloaded by this job,
     not the build in the `goreleaser` job. **This shape is unverified**:
     attest on + draft release + the action's own upload in one job has not
     been run anywhere. The proven attested shape (v1.1.0) was a
     `contents: read` job with `upload: false`, an artifact handoff and a
     separate upload job; fall back to that if the first release fails here.
  4. `publish` (needs `release-please`, `packslip`, `image`) checks that the tag
     has exactly one release, still a draft, and that every expected asset
     pattern (the four archives, the checksums file, `packslip.sigstore.json`)
     matches exactly once, then runs `gh release edit --draft=false`. Keep
     that list in step with what goreleaser attaches. Immutable releases are
     NOT asserted: that repo setting is off today and is the owner's decision;
     the guard is written as if it were on, since undrafting would then be
     irreversible.

  cosign: `sigstore/cosign-installer` (`cosign-release: v3.1.6`, only in
  `release.yml`) is installed before the push so an installer failure happens
  before anything is pushed. The step "Sign the image digest" signs
  `ghcr.io/jorrite/loxbak@<digest>`, where the digest is the build step's
  `digest` output (the pushed image index, validated against
  `^sha256:[0-9a-f]{64}$`; never a tag). If signing fails the tags are already
  pushed and unsigned until the job is re-run. Failure handling: use
  **"Re-run failed jobs"**, never a fresh run (a fresh run sees no new release
  and builds nothing). Re-running only `image` pushes again and signs the new
  digest; signing an already-signed digest adds a second signature and Rekor
  entry. Because `image` does not wait for `goreleaser`, a failed
  `goreleaser` or `packslip` leaves the image tags pushed and signed while the
  release is still a draft; re-run the failed jobs to finish it. The README's
  "Verifying a release" section has the exact verify commands.
  `release.yml` is not exercised by PR CI; only a real release tests it (guard,
  undraft, signing, packslip), and the `docker` job pushes nothing, so the
  digest handoff and the signing step are untested until then.

**Embedding the frontend for goreleaser.** `go:embed all:static` needs the
export in `internal/web/static/` *before* the Go code is compiled, and the
tracked placeholder `internal/web/static/index.html` is overwritten by it,
which makes the tree dirty and a real `goreleaser release` refuses a dirty
tree. `mise run snapshot` and `mise run release` therefore depend on
`build:frontend` and run goreleaser through
`scripts/with-embedded-frontend`: it swaps the export in, marks that one file
`git update-index --skip-worktree` (so release validation, including the tag
and clean-tree checks, stays on) and restores the placeholder and clears the
flag on every exit. Do not run `goreleaser` directly, and do not use
`--skip=validate`. `mise-tasks/build/backend` does the same swap for a local
`go build` (no git step needed there).

**Docker image.** The root `Dockerfile` is self-contained and multi-stage:
`oven/bun` builds the Next.js export, `golang:1.27-trixie` embeds it and
cross-compiles on the build platform, and the runtime image is
`gcr.io/distroless/static-debian13` **without** `:nonroot` — a deliberate
difference from the reference repo. `/data` is root-owned in existing installs, so a
nonroot user could not write to it and upgrades would break. Do not switch to
`:nonroot` without a data migration. The `FROM` lines are literal (no `ARG` in
them) so Dependabot can refresh them, and they are pinned by the
digest of the image index, which Dependabot's `docker` ecosystem refreshes. The
`golang` tag is kept in step with `go.mod` and `mise.toml` by
`check:go-version` (it needs a two-part tag such as `1.27-trixie`), the
`oven/bun` tag with `bun` in `mise.toml` by hand. `ARG VERSION` becomes
`main.version`, logged once at startup.

`mise.toml`'s Go tasks use `./cmd/... ./internal/...`, never the bare `./...`
wildcard — found by actually running the tasks, not just reading them: `./...`
from the repo root also recurses into `web/node_modules` looking for Go
packages, and finds one (an npm package that happens to bundle a Go
implementation alongside its JS), so an unscoped `./...` can fail on code with
nothing to do with this module. `gofmt` has the same issue and is scoped the
same way (`gofmt -l cmd internal`, a plain filesystem walk with no
package-boundary awareness at all, unlike `go vet`/`go build`'s `./...`).

**`.github/dependabot.yml`** — weekly (Monday 06:00 Europe/Amsterdam) version
updates for `gomod` (`/`), `bun` (`/web`), `github-actions` and `docker`, one
grouped PR per ecosystem for minor/patch, majors as individual PRs. Commit
prefixes are `chore(deps)` / `chore(ci)` on purpose: release-please only cuts
a release for `feat`/`fix` (and breaking), so merging a dependency bump never
releases by itself — a release that picks up new deps is a deliberate
`fix:`/`feat:` decision. Never use a `deps:` prefix (release-please treats it
as releasable), and don't add `include: scope` on top of the prefix (renders
`chore(deps)(deps):`). No `labels:` key: an explicit list replaces
Dependabot's defaults and is ignored for labels that don't exist, so omitting
it lets Dependabot create and apply `dependencies` + the ecosystem label. The
`docker` entry refreshes the digests of the Dockerfile's `FROM` lines. `golang`
ignores minor/major bumps and `oven/bun` also patch bumps (nothing checks the
bun pin): they are pinned to the same
versions as `go` and `bun` in `mise.toml`, Dependabot has no `mise` ecosystem
(so it also can't track `mise.toml`/`mise.lock`, or the `jdx/mise-action`
`version:` input), and a Dockerfile-only bump would drift. Go and bun bumps are
deliberate and touch Dockerfile, `mise.toml`, `mise.lock` (and `go.mod` for Go)
together; a new Go release gets no Dependabot prompt at all. If a gomod bump
needs a newer Go than the pinned one, the `docker` job fails on that PR and the
Go pin needs a bump in its own PR on `main`, not a commit on the Dependabot
branch. If digest refreshes of `golang` turn out to be blocked by the ignore
rule, replace `update-types` with `versions: [">=1.28"]`. The
`bun` ecosystem entry also ignores `typescript` `7.0.x` and `7.1.x` (`versions`
ranges, confirmed to be honored): TypeScript 7 is the native rewrite with no JS API, so
`typescript-eslint` cannot run on it and `mise run check:frontend` fails (`tsc`
itself passes). 7.0 crashes `@typescript-eslint/typescript-estree`; 7.1.2 with
`typescript-eslint` 8.79 stops with "typescript-eslint does not support TS 7.0"
(its `typescript` peer is still `<6.1.0`; the optional `@typescript/native`
peer of `typescript-estree` is not enough on its own, and support is tracked
in typescript-eslint#10940). The rule was first `7.0.x` only and gained `7.1.x`
when Dependabot proposed 7.1.2 and it failed the same way; a new minor (7.2)
is proposed and has to be checked the same way; remove it
once a `typescript-eslint` release admits TypeScript 7 in its `typescript`
peer range, and bump both together then. No
auto-merge, and no `pull_request_target` — Dependabot PRs run the same
secret-free `ci.yml` as any other. Dependabot *security* updates are a
separate repo setting, not covered by this file.

Every third-party action is referenced by a full-semver tag (`@v7.0.1`,
never a floating `@v7`), and `.github/workflows/actions.lock` pins each one
— and every transitive dependency of composite actions — to an immutable
commit SHA. The lockfile is generated by `gh actions-lock`
(`mise run actions-lock`), never edited by hand; after changing any `uses:`
line yourself, regenerate it and commit the result, then
`mise run actions-lock:verify` to check. If you cannot run the regeneration,
stop and hand it to the owner; do not hand-edit the lock. Dependabot's
`github-actions` updates regenerate the matching lockfile entry in the same
PR (per GitHub's docs, no extra config; only for workflows already
onboarded to the lockfile, which `ci.yml` and `release.yml` are — a new
workflow file has to be onboarded by hand). This hasn't been seen on a real
Dependabot PR here yet; if one arrives without the lock change, regenerate it
on that PR. `ci.yml`'s `actions-lock` job runs `gh actions-lock --verify`
(extension pinned with `--pin v0.5.1` by hand, mirrored in the two mise
`actions-lock` task descriptions and the README, so Dependabot can't bump it)
on every PR and is a required check: a stale lock, from any PR, blocks the
merge. It checks PRs only, not what a release run resolves. Do not hand-pin
inline `@<sha> # vX` refs: `gh actions-lock` rewrites them to tags.
Conventional commit messages on `main` (`feat:`, `fix:`, etc.) are what
drive release-please's version bumps and changelog — required going
forward for releases to happen at all.

## Agent rules

Shared rules of the owner's `go-binary-docker-standard` user-level skill (read
it when aligning or auditing this repo's tooling).

- Do not read `.env*` files (including `.env.example`).
- Do not call real hosts or registries from an agent session: the Loxone
  Miniserver, Fastmail/WebDAV and FTP destinations, Docker Hub and GHCR.
- Never run smoke tests against real hosts (a real Miniserver or destination).
- Pull request titles are conventional commits (release-please reads them);
  squash-merge only.
- Never put `[skip ci]` in a title or commit.
- Never push to `main`.
- Never sign or publish from an agent session.
