# Maintainer notes

Design decisions and reference facts for this image. Upstream facts were verified against the OpenClaw
repository and docs (last checked 2026-06-28); re-verify before relying on them, as OpenClaw moves fast.

## Upstream image facts (`ghcr.io/openclaw/openclaw:latest`)

| Aspect | Value |
|---|---|
| Final base | `node:24-bookworm-slim` (Debian 12, glibc, amd64) |
| `ENTRYPOINT` / `CMD` | `["tini","-s","--","node","/app/docker-entrypoint.mjs"]` / `["node","openclaw.mjs","gateway"]` (re-checked 2026-10-30) |
| `WORKDIR` | `/app` |
| Runs as | `node` user, uid 1000 |
| Config/state home | `$HOME/.openclaw` (state in `.openclaw/state`) |
| Config file | `~/.openclaw/openclaw.json` (overridable via `OPENCLAW_CONFIG_PATH`) |
| Default bind | `loopback` mode — a non-loopback `--bind` is required to be reachable over the network |
| `bind` values | modes, not addresses: `auto`, `loopback` (default), `lan`, `tailnet`, `custom`. Host aliases (`0.0.0.0`, `127.0.0.1`, `localhost`, `::`, `::1`) are documented as unsupported there. |
| Port | `18789` (gateway) |
| Health endpoints | `/healthz`, `/readyz` (aliases `/health`, `/ready`) |

## The permission problem this image solves

The official image runs as a fixed uid 1000, and a bind mount keeps the host's ownership (Docker does
not remap it). On Unraid, `appdata` is owned `99:100`, so uid 1000 cannot create
`/home/node/.openclaw/state` → `EACCES`, and the container exits. Upstream workarounds are to `chown`
the host directory to 1000, or to run as root with the mount moved to `/root/.openclaw`. The
LinuxServer model removes the problem: the internal user is remapped to `PUID`/`PGID` at boot and
`/config` is chowned automatically.

## Build strategy

The image copies OpenClaw's prebuilt `/app` from the official image onto the LinuxServer base, rather
than rebuilding from source:

- `FROM ${UPSTREAM_REF} AS upstream` → `COPY --from=upstream /app /app`, where `UPSTREAM_REF`
  defaults to the floating tag for local builds and is always a **digest** in CI
- Final base `ghcr.io/linuxserver/baseimage-ubuntu:resolute` (Ubuntu 26.04 LTS), **pinned by index
  digest** (Dependabot bumps it; see [Base image choice](#base-image-choice))
- Node 24 **copied from the upstream stage**, not installed from NodeSource

Upstream builds from source via pnpm; reproducing that (`pnpm install` + `build:docker` + `ui:build`)
is high-maintenance, so the copy approach is used instead. Consequences:

- **amd64 only, by choice rather than by constraint.** Both dependencies support arm64: upstream's
  `:latest` index carries a `linux/arm64` manifest alongside amd64, and so does the LSIO resolute
  base at the digest pinned here (both re-checked 2026-10-17).

  The Dockerfile itself likely needs no change. In a buildx multi-platform build `FROM
  ${UPSTREAM_REF}` resolves to the matching platform variant for each target and `COPY
  --from=upstream` follows it, so no `TARGETARCH` selection is required. That holds **only because
  both pins are index digests**: the gate resolves `{{.Manifest.Digest}}`, which on a multi-arch tag
  is the index, and the base pin is an index too. Pin either to a platform-specific manifest digest
  and per-platform resolution silently stops working - worth knowing before anyone tidies the
  pinning.

  The real blocker is the smoke test, not the build. `smoke.sh` boots containers and asserts against
  a live gateway, `--load` does not accept multi-platform output, and booting arm64 on an amd64
  runner needs QEMU - so build-locally-then-smoke-then-push would have to be restructured. The
  native addons and prebuilt executables would also need the glibc check below re-run for arm64
  rather than assumed to transfer. See the multi-arch tracking issue; out of scope while nobody has
  asked for it.
- **glibc base + Node major 24 are mandatory.** The copied `node_modules` contains glibc-linked
  native addons (`node-pty`, `fs-safe`, `matrix-sdk-crypto`, `onnxruntime`, `lancedb`, …) and
  prebuilt executables (the Claude agent SDK's `claude`, Copilot's `copilot-runtime`, `tlon`). The
  state DB is not among them: it uses Node's built-in `node:sqlite`. Ubuntu 26.04 (glibc 2.43 ≥
  Bookworm's 2.36) is forward-compatible. An Alpine/musl base or a different Node major would crash
  the addons on load.
- CI picks an upstream release ([Which upstream release](#which-upstream-release)), resolves it to a
  digest and rebuilds only when that changes. The build is pinned to that digest and records it as both an image label
  (`io.cookiesncache.openclaw.upstream.ref`) and an index annotation, so any published image can be
  traced to the exact artifact it came from. CI refuses to publish an unpinned reference.

### Why Node is copied instead of installed

The NodeSource route (`curl https://deb.nodesource.com/setup_24.x | bash -` then an unpinned
`apt-get install nodejs`) executed a third party's script as root at build time and pinned nothing.
Copying `/usr/local/bin/node` + `/usr/local/lib/node_modules` from the upstream stage removes that
and is *more* ABI-correct: it is the exact Node build the bundled native modules were compiled
against, rather than whatever NodeSource's 24.x head is that morning.

First verified on noble (Node 24.16.0, glibc 2.39). **Re-verified on resolute 2026-10-17**, against
both upstream 2026.9.8 (the published digest) and 2026.10.4 (`:latest` that day), Node 24.21.0,
on glibc 2.43 / libstdc++ 6.0.35:

- `ldd node` needs only `libdl libstdc++ libm libgcc_s libpthread libc` — all present on resolute.
  Its highest symbol versions are `GLIBC_2.28`, `GLIBCXX_3.4.21` and `CXXABI_1.3.11`.
- glibc: bookworm 2.36 → resolute 2.43, the forward-compatible direction.
- OpenSSL (3.5.8) is statically linked, so the base's `libssl` is irrelevant.
- `node:sqlite` (SQLite 3.53.4), `crypto`, full ICU and global `fetch` all work, so the state DB and
  the `HEALTHCHECK` are unaffected.
- Every x86-64 Linux ELF under `/app` (32 of the 86 ELFs in each build; the rest are other
  platforms' prebuilds) resolves every `NEEDED` library, and none needs more than `GLIBC_2.34`.
  Each native addon `require()`s cleanly under the copied Node (`matrix-sdk-crypto`, `node-pty`,
  `fs-safe`, Copilot's `runtime.node`, `onnxruntime`, `lancedb`, `koffi`, `davey`, `lightningcss`,
  …), and `sqlite-vec` loads as a `node:sqlite` extension.
- The prebuilt executables run: `claude --version` (agent SDK) prints `2.1.274 (Claude Code)`,
  `tlon --version` prints `0.5.0`, and `copilot-runtime` starts and rejects the flag with its own
  usage error (it has no `--version`), which still proves the loader and libc start-up succeed.
  `authenticate-pam` is not shipped by either upstream build.

Method: the upstream amd64 layers were pulled straight from GHCR, `/app` and `/usr/local`
extracted, and checked with `ldd` / `objdump -T` / `require()` on a stock Ubuntu 26.04 host
(glibc 2.43-2ubuntu2; LSIO's ls29 carries 2.43-2ubuntu2.4, a security revision of the same glibc
with the same symbol versions). Not a container build, so the image itself is covered by CI below.

The boot test is CI's: the gateway reaches `ready` and `/healthz` returns 200, and
`/config/.openclaw/state/openclaw.sqlite` plus its `-wal`/`-shm` appear — the proof `node:sqlite`
actually opened the state DB, which `openclaw.mjs --version` does not exercise.

CI re-runs that boot test on every publish, including the scheduled upstream-tracking build, because
this strategy couples us to upstream's internal `/usr/local` layout and Node major. If upstream ever
switches base image, the smoke test fails before anything is pushed.

**Deliberately not pinned: `@openclaw/brave-plugin`.** It installs at runtime into
`/config/.openclaw/npm`, which is a persistent volume, so container rebuilds never reinstall it — the
spec is only re-resolved when `openclaw plugins update brave` is run explicitly. A pin would protect
that single moment while requiring perpetual manual bumps, and a stale pin leaves OpenClaw's doctor
"version drift" warning permanently red, which trains you to ignore doctor output generally. The
replacement control is a publish-date check before running an update:

```bash
npm view @openclaw/brave-plugin@latest version time
```

### Base image choice

The final stage is LSIO's `baseimage-ubuntu:resolute` (Ubuntu 26.04 LTS), moved from `:noble`
(24.04) on 2026-10-17. A choice, not an LSIO mandate:

- **Support window.** 26.04 has standard support to about 2031, 24.04 to about 2029. Ubuntu
  publishes security fixes for both on the same days, so the move buys time, not patch speed.
- **LSIO's direction.** `resolute` is now the default branch of `docker-baseimage-ubuntu`, built
  weekly (ls1 on 2026-04-05 through ls29 on 2026-10-14). `docker-jellyfin` and `docker-plex` went
  live on it on 2026-07-14; tool images such as code-server, openvscode-server, kasm and duplicati
  were still on noble when this was written.
- **Same LSIO layer.** The noble and resolute bases carry an identical `root/`, s6-overlay 3.2.1.0,
  docker-mods v3, `lsiown` and `with-contenv`, so nothing under this repo's `root/` changed.
- **Nothing OpenClaw runs comes from the base** except glibc and libstdc++. Node and `/app` are
  copied from upstream, so the glibc check under
  [Why Node is copied](#why-node-is-copied-instead-of-installed) is the whole compatibility question.

What users do see is the Ubuntu userland: python3 3.12 → 3.14 (virtualenvs under `/config` must
be recreated; PEP 594 modules are gone), git 2.43 → 2.53, the `openssl` CLI 3.0 → 3.5, curl 8.5
→ 8.18, and most coreutils (`mkdir`, `chown`, `chmod`, `ln`, `date`, `ls`, `cat`, …) are the Rust
uutils rewrite. `cp`, `mv`, `rm`, `df` and `true` remain GNU, and every GNU tool is installed as
`gnu<name>`. This repo's own scripts use only `mkdir -p` (uutils), `cp` (still GNU) and LSIO's
`lsiown`, all exercised by every smoke boot.

One harmless resolute quirk: LSIO's Dockerfile copies its apt sources to `/etc/apt/sources.d/`,
which apt 3.2 does not read, so the stock `/etc/apt/sources.list.d/ubuntu.sources` is what applies.
That is the plain Ubuntu archive either way.

The image never runs `apt-get upgrade`, and the monthly `APT_EPOCH` refresh reinstalls only the
eight named packages. Base libraries such as libc6 and libpam are therefore refreshed **only**
through the Dependabot digest bump, which is why a stalled base PR is urgent rather than cosmetic:
see the comment in `.github/dependabot.yml` for how one red PR freezes the pin. If a Dependabot PR is
still open after its wait, `dependabot-stale.yml` opens an issue about it. The wait and the alert are
shared workflows from [docker-workflows](https://github.com/cookiesncache/docker-workflows), which also
sets how long they are; only the image name and the schedules are in this repo.

## The publish gate

CI publishes only when a build input moved. The previous state is stored as an **OCI annotation on
the published index** (`io.cookiesncache.inputs`) and read back with `imagetools inspect --raw` — one
registry read, no external state, and it cannot drift from reality because it *is* what shipped.

Alternatives rejected: the Actions cache (evicted after 7 days idle, and written even if the push
later fails), a committed file (needs `contents: write` in the job holding the GHCR credential, plus
a bot-commit loop), and a repo variable (external state, extra credentials, less accuracy).

The fingerprint hashes the upstream digest together with the **content** of the build inputs
(`git rev-parse HEAD:Dockerfile HEAD:root HEAD:.dockerignore`), not `$GITHUB_SHA`. Using the branch
head would make every documentation commit trigger a republish on the next scheduled run — an image
differing only in `BUILD_DATE`, which every Unraid install would see as a phantom update.

Its one real limitation: deleting the GHCR package version loses the marker and the next run
republishes. That is the correct failure mode — no published image means nothing to compare against.

The logic lives in `.github/scripts/gate.sh`, not inline in the workflow, and that placement is
load-bearing: `build.yml` **is** one of the hashed inputs, so while the gate lived inside it every
edit to the gate moved the fingerprint and published an image to every install just to test a
decision. `gate.sh` is not *in* the image, so it is correctly outside the input set.

### Two questions, two switches

*Which* upstream release to build on and *whether* to publish are independent, so a manual run has one
switch for each. Collapsing them into a single `FORCE` was the original bug.

| Switch | Read by | Means |
|---|---|---|
| `force` | `gate.sh` | "rebuild even though nothing changed" |
| `adopt` | `upstream-release` in docker-workflows | "take upstream's `:latest` as it is now, without a wait" |

Repo-only changes are never held up by upstream's clock: a fix under `root/` moves the fingerprint and
publishes immediately, built on the upstream release that is due anyway.

### Refreshing the apt packages, monthly and deterministically

Package refreshes and upstream releases are different artifacts and now use different mechanisms.
The LSIO base is pinned by digest, so *its* layers cannot move on their own — base updates arrive
only as Dependabot digest bumps. But the Dockerfile also installs ten packages from the Ubuntu
archive (`ca-certificates curl git hostname libgomp1 lsof openssh-client openssl procps python3` —
upstream's runtime list minus `tini`, since s6-overlay's `/init` is PID 1), and those go stale
between rebuilds. With the fingerprint gate doing its job, an image could otherwise sit unrebuilt
for months while CVEs accumulated against them.

`APT_EPOCH` (`date -u +%Y-%m`) is passed as a build-arg declared **above** that apt layer, so it
joins the layer's cache key — visible in `docker history` as the `RUN |n NAME=value` prefix — and a
new month forces the packages to be reinstalled. It is computed once in `gate.sh`, folded into the
publish fingerprint, and passed to **both** build sites. So the first fingerprint-checking run of
each month publishes with fresh packages, and every later run that month is a no-op again.

This replaced a `day -eq 1` `FORCE_PUBLISH`, which was wrong three ways:

- It forced a **push, not a rebuild.** With a warm gha layer cache the apt layer was reused, so the
  "refresh" published an image differing only in its labels — a phantom update, no security benefit.
- **Staleness was unbounded, not capped at a month.** Every publish re-accesses that cache entry and
  resets its 7-day eviction clock, so a month busy enough to keep the cache warm carried the same
  packages forward indefinitely. It appeared to work only because the gate skips most days, leaving
  the cache usually cold by the 1st — an accident of eviction, not a design.
- **A dropped run skipped a whole month.** Schedule delivery is best-effort and `day -eq 1` was
  evaluated at run time. With the epoch in the fingerprint, the next run of the month publishes
  instead.

Two consequences worth expecting. A genuine publish early in a new month also refreshes packages,
which is a feature — the publish was happening anyway — but the layer churn is not a cache
regression. And a month in which Ubuntu shipped nothing for these ten packages still produces a
new digest, because re-running apt is never byte-identical (dpkg mtimes, `ld.so.cache`). Twelve
such updates a year is already accepted by the tagging policy below.

### Which upstream release

Decided by [`upstream-release`](https://github.com/cookiesncache/docker-workflows/tree/main/upstream-release)
in docker-workflows, in a job that runs before the build. It takes the newest stable release that has
been public for the shared wait, is not newer than what upstream's `:latest` carries, and outranks what
we ship. The header of `pick.sh` there explains each rule and what turns a run red; its tests cover them.

It used to be decided in this repository's `gate.sh`, which asked only whether the release behind
`:latest` was old enough. OpenClaw releases more often than the wait is long, so the answer was nearly
always no, every run stayed green, and the image fell weeks behind.

Facts about upstream that the rules rest on, for when one of them stops being true:

- **Release tags carry a `v` that image tags and labels do not.** `v2026.7.1` and `2026.7.1`.
- **Every stable release has an image tagged with its version**, whose
  `org.opencontainers.image.version` label says the same. Compared for the releases of November and
  December 2026: the tag still had the digest that `:latest` had on the day. Upstream does not push over
  old tags, so a tag that was rebuilt is a warning sign. The one exception found is a git tag without an
  image, `v2026.12.6-1`.
- **The release page can appear hours after the image.** Until then the release cannot be chosen.
- **Builds of one release** (`2026.7.1-1`, `2026.7.1-2`) have releases of their own.
- **Older lines still get releases**, out of version order, and `:latest` does not move to them.
- **Not every release is promoted**: `:latest` never moved to `2026.7.1-2`. Taking such a release would
  need a change to the rules; `adopt` only takes what `:latest` points to.
- **Security advisories** are read from upstream's repository. Its feed mixes the application with the
  `@openclaw/*` plugins, and only advisories for `openclaw` itself count. A fix that upstream ships
  without an advisory waits like any other release. Watching the repository's advisories in GitHub's UI
  gets a person an email as well.
- **No signed build record.** With one, the age of the exact image could be proven, and the remaining gap
  that `pick.sh` describes could be closed.

**Fallback** if the copied native module ever fails to load: rebuild from source on the base image, or
`npm rebuild` the offending module against the installed Node.

### Scheduled-workflow expiry (accepted risk, no machinery)

GitHub disables scheduled workflows after **60 days without repository activity**. A stable repo
with no commits for two months would silently stop tracking upstream — the exact failure the daily
cadence exists to prevent.

Deliberately not defended with a keepalive commit or an external pinger. Two weekly Dependabot
schedules (`github-actions`, `docker`) plus auto-merge for the docker ecosystem mean this repo
realistically never idles 60 days, and Dependabot merges *are* repository activity. A keepalive
would need `contents: write`, add bot-commit noise, and require the fingerprint gate to ignore the
touched path or it would trigger phantom rebuilds; an external pinger adds a credential held
outside GitHub. Neither cost is worth paying for a risk this shape.

**The signal to watch:** the daily `build` run disappearing from the Actions tab. If Dependabot
activity ever stops too (upstream actions all archived, base image frozen), revisit this.

## Tagging

Published on every publish: `:latest`, the bare upstream version (`:2026.7.1`), and an immutable
build tag (`:2026.7.1-1-ls<run_number>`). The first two float; the third is never re-pushed and is
what the README tells people to pin.

Two independent things force a build tag, and neither is expressible as a floating version tag:

- Upstream ships several builds of one release - `2026.7.1`, `2026.7.1-1`, `2026.7.1-2` are three
  distinct digests. Only the OCI label carries that suffix; `openclaw --version` and `package.json`
  both report the bare version, so the label is probed **first**.
- The monthly forced rebuild produces a new image at an unchanged upstream version, forever.

`-ls<N>` is LinuxServer's answer to exactly this (compare `linuxserver/code-server:4.133.0-ls358`),
which suits an image that follows their conventions everywhere else. `github.run_number` supplies the
counter; it is monotonic per workflow, and gaps are expected because runs that publish nothing still
consume a number.

**Do not tag by repo commit.** The old `:<short-sha>` tag was removed because it was actively
misleading: the dominant publish trigger is upstream moving with `HEAD` unchanged, so the same commit
tag was re-pushed over different content on every scheduled publish. Live proof before removal - the
tag `:52dca30` (commit dated 2026-06-29) served an image built 2026-08-17 containing a later upstream
release. The commit is still recorded, as the `org.opencontainers.image.revision` annotation.

The only byte-exact reference is the index digest, which needs no tag scheme at all.

## Auth posture

`openclaw.json` is seeded on first run from `root/defaults/openclaw.json`. The config oneshot then
applies security-relevant settings on every boot:

- `controlUi.allowInsecureAuth` is **deleted** on every boot. Upstream retired the key (its only
  remaining reference in 2026.9.6 is the doctor migration that removes it, so it was already a
  no-op), and from 2026.9.8 the startup preflight rejects it as an unknown key instead of migrating
  it away — so the gateway refuses to start. Earlier images seeded it into every config, hence the
  unconditional delete rather than a defaults change alone. `OPENCLAW_ALLOW_INSECURE_AUTH` is now
  ignored, with a boot warning when set truthy; the oneshot does **not** map it to
  `dangerouslyDisableDeviceAuth`, which is a much larger switch than the setting it replaced.
- `controlUi.allowedOrigins` ← `OPENCLAW_CONTROL_UI_ALLOWED_ORIGINS` (comma-separated; unset by
  default). Set to the URL the UI is reached from, for CSRF/origin protection on a non-loopback bind.
- `auth.rateLimit` is seeded to a sane default (`maxAttempts 10 / windowMs 60000 / lockoutMs 300000`)
  when none is configured, for brute-force throttling. A user-set value is never overridden.

Env-driven fields stay authoritative across restarts; the rate-limit default is set-if-missing only.

## LinuxServer conventions

s6-overlay v3 layout under `root/etc/s6-overlay/s6-rc.d/`:

- `init-openclaw-config` (oneshot) — builds the `/config` tree, seeds `openclaw.json`, applies the auth
  variable, `lsiown`s to the runtime user. Linked into the base `init-config-end` bundle.
- `svc-openclaw` (longrun) — runs `node docker-entrypoint.mjs node openclaw.mjs gateway --bind "$(openclaw-resolve-bind)" --port 18789`
  as `abc` via `s6-setuidgid` (see [Startup Doctor](#startup-doctor)). Depends on the base `init-services` bundle (so it starts after all
  init stages).
- `/usr/local/bin/openclaw-resolve-bind` — single source of truth for the inbound bind, used by both
  the service and the config oneshot so they cannot disagree:

  | Condition | Bind |
  |---|---|
  | `OPENCLAW_GATEWAY_BIND` non-empty | that value, after alias normalization |
  | else `TAILSCALE_SERVE_PORT` non-empty | `loopback` |
  | else | `lan` |

  It emits **bind modes**, never addresses. Legacy host aliases supplied via
  `OPENCLAW_GATEWAY_BIND` are normalized (`127.0.0.1`/`localhost`/`::1` → `loopback`;
  `0.0.0.0`/`::` → `lan`, exact case-sensitive matches only) and anything else passes through
  verbatim so `auto`, `tailnet` and `custom` keep working. Earlier revisions of this image emitted
  the literal `127.0.0.1` on the Tailscale path, which is precisely the shape upstream documents as
  unsupported; the normalization exists so installs that copied that value out of the old README
  self-heal instead of carrying it forward.

  Two failure modes are guarded deliberately. The variables are tested for **non-empty**, not merely
  "set", because Unraid passes template variables through even when the field is blank — the same
  reason the oneshot already defends against an empty `OPENCLAW_CONTROL_UI_ALLOWED_ORIGINS`. And the
  callers fail **open to `lan`** if the helper is missing or errors: an empty `--bind` would either
  abort startup or silently fall through to upstream's `loopback` default, leaving a container that
  runs but cannot be reached through Docker port forwarding.

  The resolver prints **nothing** but the resolved value: its stdout *is* its return value, and both
  callers discard its stderr, so a warning raised there would either corrupt the bind value or
  vanish. The two human-facing notices — alias normalization, and the Tailscale/loopback warning —
  are emitted by `init-openclaw-config` instead, which already prints and runs before the gateway
  starts. Keep it that way; it is also what makes `docker exec <c> openclaw-resolve-bind` usable as
  a debugging probe.

  `bind` is inbound-only; OpenClaw reaching out to other containers is unaffected by it.

`HOME=/config` lands OpenClaw's `$HOME`-relative `~/.openclaw` on the persistent volume. `PUID`/`PGID`/
`UMASK`/`TZ` are delegated to the base image; there is no `CMD`/`ENTRYPOINT` (the base's `/init` is PID 1).

Note: `linuxserver/docker-project-template` is on the legacy s6-overlay v2 layout; the v3 conventions
here follow current mature LinuxServer images (e.g. `docker-code-server`, `docker-jellyfin`) and the
baseimage's own `s6-rc.d` tree.

**Custom-image branding (required for non-official images on the LSIO base).** Per LinuxServer's
[container-branding docs](https://docs.linuxserver.io/general/container-branding/), an image built on
their base must replace the startup banner so it doesn't misrepresent LinuxServer. This image ships
`root/etc/s6-overlay/s6-rc.d/init-adduser/branding` with its own banner (clearly marked unofficial /
not affiliated) and sets `ENV LSIO_FIRST_PARTY=false` so the base init does not overwrite it.

### Companion CLIs and the PATH split

This image repackages upstream's `/app` onto the LinuxServer base, so it inherits the runtime but
none of upstream's PATH conveniences.

**There is no `openclaw` wrapper.** The Dockerfile copies `/app`, `node` and `node_modules`, but no
bin shim, and `svc-openclaw` invokes the gateway as `node openclaw.mjs` from `/app`. Upstream
instructions of the form `openclaw <cmd>` therefore become:

```
docker exec -u abc -w /app <container> node openclaw.mjs <cmd>
```

`-w /app` is required (the module path is relative, which is why the service does `cd /app`), and
interactive subcommands additionally need `-it`.

**Neither bin directory is sufficient on its own:**

| Directory | On PATH | Survives rebuild |
|---|---|---|
| `/config/.local/bin` | no | yes (persistent volume) |
| `/usr/local/bin` | yes | no (image layer) |

`tools.exec.pathPrepend` lists `/config/.local/bin`, but that shapes the environment OpenClaw builds
for **tool execution only** — not the gateway's own process, so a binary there stays invisible to
provider detection. Installing to `/usr/local/bin` instead puts it on PATH but makes it image state,
and the next `:latest` pull deletes it silently, leaving the `/config` data directory behind as the
only clue.

Bridge the two with a `/custom-cont-init.d` script that symlinks `/config/.local/bin/*` into
`/usr/local/bin` at every start, skipping any destination that already exists as a real file (`node`,
`npm`, `npx`, `openclaw-resolve-bind`) or as a symlink pointing outside the source directory. Install
companion CLIs with `npm install -g --prefix /config/.local` so they land on the volume. A CLI's own
`$HOME`-relative state then persists for the same reason `~/.openclaw` does (see `HOME=/config`
above); run `docker exec` as `abc`, not root, or its state lands root-owned and the gateway cannot
read it.

LinuxServer scans only the fixed `/custom-cont-init.d` — nothing dropped in `/config` is ever
executed — and requires that directory and its contents to be **owned by root** and executable, or it
refuses to run them. Mount it from a path outside `/config`, read-only. Nesting the source inside the
`/config` mount to keep a single appdata folder does work, but defeats the `:ro`: the container still
reaches the same files read-write via `/config`, leaving a root-executed boot script in storage owned
by `abc` — the user OpenClaw runs tools as.

## Startup Doctor

> **Not in every upstream release.** Newer ones start the gateway directly, and it
> [migrates supported state by itself](https://docs.openclaw.ai/install/docker#upgrading-container-images).
> Their `/app/docker-entrypoint.mjs` only resolves the command and `execve()`s it. This image still
> launches through it, so it follows whichever way the bundled release works. The smoke test asks for
> Doctor's log line only if the adapter mentions Doctor, and starts the new image on a `/config` that the
> published image created, which is what an update does on every install. The rest of this section is
> about releases whose adapter runs Doctor.
>
> Not checked with those releases: whether `OPENCLAW_SQLITE_NOCOW=true` still converts *existing*
> databases at start. If not, it takes a manual `doctor --fix`, as shown under
> [SQLite NOCOW on btrfs](#sqlite-nocow-on-btrfs).

Upstream separates two jobs. **Doctor** (`openclaw doctor --fix`) owns state repair and schema
migrations. The **gateway** only *admits* state: if a database schema is older than the gateway
supports, it logs `uses schema version N; ... run openclaw doctor --fix` and exits. Upstream's
image connects the two with `/app/docker-entrypoint.mjs`. For a foreground `gateway` command it
runs `doctor --fix --non-interactive` under exclusive maintenance ownership, then `execve()`s the
original command. Its docs (`install/docker.md`, "Upgrading container images") say routine image
upgrades need no separate Doctor pass, and warn that "a custom entrypoint bypasses this activation
step".

This image has no ENTRYPOINT (s6's `/init` is PID 1), so `svc-openclaw` calls the adapter itself:
`s6-setuidgid abc node docker-entrypoint.mjs node openclaw.mjs gateway ...`. Things to preserve:

- **Same PID.** The adapter `execve()`s, so the gateway ends up as a direct child of
  `s6-supervise svc-openclaw` with no wrapper left behind. Signals during Doctor are forwarded to it.
- **Doctor runs as `abc`**, like the gateway. If it ran as root, it would leave root-owned files on
  `/config` that the gateway cannot write.
- **A failing Doctor exits non-zero**, so s6 restarts the service and retries. That matches upstream,
  where the container exits.
- **The argv shape matters.** The adapter runs Doctor only when `argv[0]` resolves to the node
  binary and `argv[1]` resolves to `/app/openclaw.mjs` (or `dist/entry.*`), and the command parses as
  a foreground `gateway`/`gateway run`. Any other command passes through with no Doctor, silently.
  The smoke test checks the boot log for `Doctor complete` to catch that.

Before this change the service ran the gateway directly. That worked until 2026.9.8, the first update
whose agent-schema migration (23 → 24) was left to Doctor (2026.9.x had migrated at gateway
startup). 2026.10.5 (24 → 25) broke the same way. A fresh volume never shows the problem, so the
health check alone passed throughout.

Cost: Doctor adds a few seconds to a normal boot. A boot that migrates is slower; in one real
2026.10.5 upgrade the gateway was healthy after ~100s. `HEALTHCHECK --start-period` is 2m to cover that.

## SQLite NOCOW on btrfs

On btrfs, upstream makes the SQLite stores NOCOW through two separate paths:

| Path | Where (upstream source) | Shells out to |
|---|---|---|
| **Existing stores**: Doctor `--fix` rewrites any store found without `C` | `src/flows/doctor-health.ts` → `repairSqliteNoCow` | `fuser`, `getfacl`/`setfacl`, `mv --exchange`, `chattr` |
| **New databases**: `chattr +C` on the directory before SQLite creates the file | `src/infra/sqlite-wal-filesystem.ts` `prepareSqliteDatabaseDirectory` | `chattr` |

Neither can be declined. `OPENCLAW_DOCTOR_SQLITE_NOCOW_REPAIR` is read only while a managed update
is in progress, and only as an opt-in. Outside one, the rewrite runs on every `doctor --fix`,
which means every container start.

**Why this image makes it opt-in.** NOCOW turns off btrfs data checksums (and compression) for
those files. On a RAID1 profile, Unraid's default for a multi-device btrfs pool, a NOCOW file is
still mirrored, but btrfs can no longer tell which copy is good, so scrub neither detects nor
repairs corruption in it. SQLite's `integrity_check` validates b-tree structure, not page
contents. These are the most valuable files in `/config`, and on a typical single-user install
they are about 10 MB each on NVMe, where CoW fragmentation costs little. Upstream's case for NOCOW
is large, busy stores (openclaw#192402: 62.5 MB on a NAS, COMMITs up to 27 s).

**Mechanism.** Program availability is the only lever upstream leaves. The Dockerfile installs
upstream's packages (`acl`, `psmisc`) but `dpkg-divert`s `chattr` and `fuser` into
`/usr/libexec/openclaw-nocow`, which is off PATH. `svc-openclaw/run` prepends that directory to PATH
when `OPENCLAW_SQLITE_NOCOW` is truthy (upstream's set: `true`/`1`/`yes`/`on`). Doctor and the
gateway inherit it. With the default PATH:

- Doctor's rewrite preflight runs `fuser` on a probe file, gets ENOENT, and refuses with
  `fuser cannot inspect processes. Original store remains in place.` That happens before anything
  is copied or swapped. Detection still runs (`lsattr` stays on PATH), so every start logs a
  "without NOCOW" plus a "repair refused" line per store. The run script prints a notice first
  when `/config` is btrfs, so the refusal does not read like a broken image.
- `prepareSqliteDatabaseDirectory` catches `spawnSync chattr ENOENT` and logs `Could not enable
  SQLite directory NOCOW; continuing with filesystem defaults` once per process.

`docker exec` sessions get the image PATH, not the service's, so a manual `doctor --fix` also
refuses unless the directory is prepended by hand:
`docker exec -u abc -w /app <container> sh -c 'PATH=/usr/libexec/openclaw-nocow:$PATH node openclaw.mjs doctor --fix'`.

**Only `chattr` is used for this.** The 2026.11.3 dist calls `chattr` solely for `+C`. `fuser` has
one other caller: port diagnostics (`ports-*.mjs`), which ran without it before this change too.

**Verified** on a scratch btrfs directory (Unraid RAID1 cache, 2026.11.3), with fresh volumes and
PUID/PGID 99/100:

- default, fresh install: store dirs are created without `C`; the `chattr ENOENT` warning appears.
- default, restart: both stores are flagged; Doctor refuses at the `fuser` preflight; the files
  stay CoW.
- `OPENCLAW_SQLITE_NOCOW=true` on those existing stores: Doctor rewrites the state store. `C` ends up
  on the dir and the file, and ownership and modes are kept. It refuses the agent store on every
  start with `store files are open (pids: N)`, where N is Doctor's own process. That is
  openclaw#191957, fixed on `main` by openclaw#192024 (`closeAgentDatabaseReaders`), which is absent
  from the 2026.11.3 dist. It is upstream behaviour and passes straight through the opt-in.
- `OPENCLAW_SQLITE_NOCOW=true`, fresh install: all store dirs and files are created with `C`.
- The README's revert recipe (`mv`, `mkdir`, `cp -a --reflink=never`) on that fresh install: `C`
  is gone, ownership and modes are kept, both databases pass `PRAGMA quick_check`, and the gateway
  is healthy.

**What would break it.** Each of these would silently switch NOCOW back on for every btrfs user:

- The base image starts shipping `psmisc`, or the divert stops applying. The Dockerfile asserts
  `! command -v chattr` / `! command -v fuser` at build time, and smoke.sh checks it again at runtime.
- Upstream stops shelling out (setting `FS_IOC_SETFLAGS` from a native addon, say) or probes
  absolute paths. No CI check can see this: CI's volume is not btrfs. After an upstream release
  that touches `doctor-sqlite-nocow` or `sqlite-wal-filesystem`, grep the dist for `"chattr"` and
  `"fuser"`, or re-run the scratch test above. smoke.sh boots an opted-in container, but only to
  check its PATH.

Retire the mechanism once upstream has a real opt-out (none has been requested yet). Then map
`OPENCLAW_SQLITE_NOCOW` onto it and drop the divert.

## Open upstream issues to track

- [openclaw#41881](https://github.com/openclaw/openclaw/issues/41881) — multi-arch (arm64/armv7) builds.
- [openclaw#61779](https://github.com/openclaw/openclaw/issues/61779) — gateway binds 127.0.0.1 inside
  the container, blocking Docker port forwarding unless `--bind lan` is set.
- [openclaw#191957](https://github.com/openclaw/openclaw/issues/191957) — Doctor refuses the NOCOW
  rewrite of agent stores it holds open itself. Fixed on `main` (#192024), not yet in a stable release.
