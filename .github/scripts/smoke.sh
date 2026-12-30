#!/usr/bin/env bash
# Boot built images and assert they actually work.
#
# Used by build.yml (between build and push, so a broken image never reaches :latest) and by
# ci.yml (on pull requests). Invoked as `bash .github/scripts/smoke.sh <image-ref> [published-ref]` so
# it does not depend on the executable bit surviving a Windows checkout.
#
# Several containers are booted, in parallel, because they exercise different startup paths:
#   $NAME     - no Tailscale variables. The historical default: bind mode `lan`.
#   $NAME_TS  - TAILSCALE_SERVE_PORT set. The Unraid "Use Tailscale + Serve" path, which binds
#               loopback. This path previously had ZERO coverage, which is exactly how a bind
#               value OpenClaw does not accept shipped to users: the old assertion only checked
#               that the resolver returned something non-empty, and "127.0.0.1" satisfies that.
#   $NAME_NC  - OPENCLAW_SQLITE_NOCOW=true. CI's volume is not btrfs, so nothing gets rewritten;
#               this only proves the opt-in reaches the gateway's PATH.
#   $NAME_UP  - the upgrade every install goes through: <published-ref> creates a /config, then the new
#               image starts on it. A fresh volume never shows a missing schema migration. Skipped when
#               no published image is given (a first publish, a local run).
set -euo pipefail

IMAGE="${1:?usage: smoke.sh <image-ref> [published-ref]}"
PREVIOUS="${2:-}"
BASE="smoke-$$"
NAME="${BASE}-default"
NAME_TS="${BASE}-tailscale"
NAME_NC="${BASE}-nocow"
NAME_UP="${BASE}-upgrade"

cleanup() {
  docker rm -f "$NAME" "$NAME_TS" "$NAME_NC" "$NAME_UP" >/dev/null 2>&1 || true
  docker volume rm -f "$NAME_UP" >/dev/null 2>&1 || true
}
trap cleanup EXIT

fail=0
bad() { echo "::error::$*"; fail=1; }

# Match without a pipe.
#
# `producer | grep -q PATTERN` is a trap under `set -o pipefail`: grep -q exits the moment it
# matches, closing the pipe, so the producer dies of SIGPIPE (141). pipefail then reports 141
# for the whole pipeline and a SUCCESSFUL match reads as a failure.
#
# Worse, it is size dependent: output small enough to fit the 64KB pipe buffer is written
# before grep exits, no signal is delivered, and the check passes. So it fails intermittently
# as a container gets chattier. That is exactly how the Tailscale-notice assertion passed in
# pr-smoke and then failed in build minutes later on the same commit.
#
# A here-string feeds grep from a temporary fd rather than a pipe, so there is no producer to
# signal. Capture command output into a variable first, then match against it.
has() { # <pattern> <text>
  grep -q "$1" <<< "$2"
}

TOKEN="$(openssl rand -hex 24)"

# Start both up front so their ~20s boots overlap rather than serialise.
docker run -d --name "$NAME" \
  -e PUID=1000 -e PGID=1000 \
  -e OPENCLAW_GATEWAY_TOKEN="$TOKEN" \
  "$IMAGE" >/dev/null

docker run -d --name "$NAME_TS" \
  -e PUID=1000 -e PGID=1000 \
  -e OPENCLAW_GATEWAY_TOKEN="$TOKEN" \
  -e TAILSCALE_SERVE_PORT=18789 \
  "$IMAGE" >/dev/null

docker run -d --name "$NAME_NC" \
  -e PUID=1000 -e PGID=1000 \
  -e OPENCLAW_GATEWAY_TOKEN="$TOKEN" \
  -e OPENCLAW_SQLITE_NOCOW=true \
  "$IMAGE" >/dev/null

run_on_volume() { # <image>
  docker run -d --name "$NAME_UP" \
    -e PUID=1000 -e PGID=1000 \
    -e OPENCLAW_GATEWAY_TOKEN="$TOKEN" \
    -v "${NAME_UP}:/config" \
    "$1" >/dev/null
}
[ -z "$PREVIOUS" ] || run_on_volume "$PREVIOUS"

wait_healthy() {
  local c="$1" i
  for i in $(seq 1 90); do
    if docker exec "$c" node -e "fetch('http://127.0.0.1:18789/healthz').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))" 2>/dev/null; then
      echo "  [$c] gateway healthy after ${i}s"
      return 0
    fi
    sleep 1
  done
  echo "::error::[$c] gateway never became healthy"
  docker logs "$c"
  return 1
}

# ---------------------------------------------------------------------------
# Container 1: default path
# ---------------------------------------------------------------------------
echo "== default container =="
wait_healthy "$NAME"

# The state DB only opens on gateway start; `openclaw.mjs --version` loads the module graph but
# never exercises it. Upstream now uses Node's built-in `node:sqlite` rather than a native addon,
# so a SQLite file here proves the state layer works on the Node runtime copied from the upstream
# stage - which is the thing most likely to break when upstream changes its Node major or its
# storage backend.
#
# Polled separately from /healthz: the gateway answers healthz within a few seconds, but the
# state database is opened asynchronously and lands slightly later.
#
# Paths are wrapped in `sh -c` so that running this script from Git Bash on Windows does not
# rewrite /config into a Windows path before it reaches the container.
db=0
for i in $(seq 1 60); do
  if docker exec "$NAME" sh -c 'test -f /config/.openclaw/state/openclaw.sqlite'; then
    echo "  state DB open after ${i}s"
    db=1
    break
  fi
  sleep 1
done
if [ "$db" != 1 ]; then
  echo "::error::state DB never appeared - node:sqlite likely failed to open it (see the log below)"
  docker exec "$NAME" sh -c 'ls -la /config/.openclaw/state/' || true
  docker logs "$NAME"
  exit 1
fi

# Who migrates the databases after an image update. svc-openclaw launches through upstream's
# docker-entrypoint.mjs. In some releases that adapter runs `doctor --fix` before the gateway, and that
# pass is then the only thing that advances the schemas; in others it starts the gateway directly, which
# migrates by itself. If the adapter in this image runs Doctor, its pass has to be in the log. Losing it
# shows up weeks later as a user's gateway crash-looping on "uses schema version N; ... run openclaw
# doctor --fix". Either way the upgrade container below is the real test.
boot_log="$(docker logs "$NAME" 2>&1 || true)"
if has 'starting gateway WITHOUT startup Doctor' "$boot_log"; then
  bad "upstream's /app/docker-entrypoint.mjs is gone - the gateway started without its startup Doctor pass"
elif has 'Doctor complete' "$boot_log"; then
  echo "  startup Doctor ran before the gateway"
elif ! docker exec "$NAME" grep -q doctor /app/docker-entrypoint.mjs; then
  echo "  upstream's adapter starts the gateway directly, without a Doctor pass"
else
  bad "no 'Doctor complete' in the container log - svc-openclaw is not running upstream's startup Doctor"
  printf '%s\n' "$boot_log" | tail -40
fi

# Runtime packages that upstream's image ships and the LSIO base lacks. Nothing at boot touches
# either, so losing one would otherwise surface only when someone enables the SSH sandbox backend
# (`spawn ssh ENOENT`) or managed llama.cpp (llama-server cannot load libgomp.so.1).
# `ssh -V` rather than `command -v ssh`, so the binary has to execute as well as exist.
ssh_ver="$(docker exec "$NAME" sh -c 'ssh -V 2>&1' || true)"
if has '^OpenSSH' "$ssh_ver"; then
  echo "  ssh present: ${ssh_ver}"
else
  bad "ssh is missing or broken (openssh-client): '${ssh_ver}'"
fi
ld_cache="$(docker exec "$NAME" sh -c 'ldconfig -p' 2>&1 || true)"
if has 'libgomp\.so\.1' "$ld_cache"; then
  echo "  libgomp.so.1 is in the linker cache"
else
  bad "libgomp.so.1 is not in the linker cache (libgomp1)"
fi

# NOCOW opt-in, default side (NOTES.md "SQLite NOCOW on btrfs"). chattr and fuser must be installed
# but OFF the default PATH: either one reappearing there - a base image that ships psmisc, a
# divert that stops applying - would quietly turn NOCOW back on for every btrfs user. The ACL
# tools stay on PATH. Each one is run, not just looked up, so it has to execute as well as exist.
# chattr has no version-only mode (`-V` still wants files and exits 1), so match its usage line.
nocow_tools="$(docker exec "$NAME" sh -c '
  for t in chattr fuser; do command -v "$t" >/dev/null && echo "ON-PATH $t"; done
  /usr/libexec/openclaw-nocow/chattr 2>&1 | grep -q "^Usage: .*chattr" && echo "diverted chattr ok"
  /usr/libexec/openclaw-nocow/fuser -V >/dev/null 2>&1 && echo "diverted fuser ok"
  getfacl --version >/dev/null 2>&1 && setfacl --version >/dev/null 2>&1 && echo "acl ok"
' 2>&1 || true)"
if has '^ON-PATH' "$nocow_tools"; then
  bad "chattr/fuser are on the default PATH, so NOCOW is no longer opt-in: ${nocow_tools}"
fi
for want in 'diverted chattr ok' 'diverted fuser ok' 'acl ok'; do
  if has "^${want}$" "$nocow_tools"; then echo "  ${want}"; else bad "NOCOW tooling: '${want}' failed (${nocow_tools})"; fi
done

# The service's PATH, not docker exec's: svc-openclaw/run is what decides, and Doctor inherits it
# from the gateway's launch. The PID comes from s6, not pgrep: the gateway retitles itself to plain
# `openclaw`, so no command-line pattern finds it. Two execs because each half needs a different
# user: s6-svstat needs root to read the service dir, and /proc/<pid>/environ of an abc process is
# readable only as abc (root in the container lacks CAP_SYS_PTRACE).
gateway_path() { # container
  local pid
  pid="$(docker exec "$1" /command/s6-svstat -p /run/service/svc-openclaw 2>&1 || true)"
  docker exec -u abc "$1" sh -c "tr '\0' '\n' < /proc/${pid}/environ | grep '^PATH='" 2>&1 || true
}
default_path="$(gateway_path "$NAME")"
if has '^PATH=' "$default_path" && ! has 'openclaw-nocow' "$default_path"; then
  echo "  gateway PATH excludes the NOCOW tools by default"
else
  bad "default gateway PATH includes the NOCOW tools, or could not be read: '${default_path}'"
fi

# ---------------------------------------------------------------------------
# Container 2: the Tailscale path, which is the whole reason the resolver exists
# ---------------------------------------------------------------------------
echo "== tailscale container =="
wait_healthy "$NAME_TS"   # a bind mode OpenClaw refuses would abort startup - this catches it

ts_bind="$(docker exec "$NAME_TS" openclaw-resolve-bind)"
if [ "$ts_bind" = "loopback" ]; then
  echo "  resolver returned 'loopback'"
else
  bad "with TAILSCALE_SERVE_PORT set the resolver returned '${ts_bind}', expected 'loopback'"
fi

# The config file must agree with the flag the service was launched with.
read_cfg_bind='console.log(JSON.parse(require("fs").readFileSync("/config/.openclaw/openclaw.json","utf8")).gateway.bind)'
cfg_bind="$(docker exec "$NAME_TS" node -e "$read_cfg_bind")"
if [ "$cfg_bind" = "loopback" ]; then
  echo "  openclaw.json gateway.bind is 'loopback'"
else
  bad "openclaw.json gateway.bind is '${cfg_bind}', expected 'loopback'"
fi

# The actual listener. This is the assertion that proves the bind mode took effect rather than
# being silently ignored: a tolerated-but-unhonoured value would still answer /healthz on loopback
# while ALSO listening on a wildcard address.
#
# Read from /proc/net/tcp{,6} rather than lsof. lsof returned NOTHING here - no rows, and no error
# we kept, because its stderr was discarded - while the gateway was demonstrably serving /healthz.
# Its behaviour in this container is not something to build an assertion on. /proc is the kernel's
# own table: always present, needs no package, stable format. Addresses are little-endian hex, so
# 127.0.0.1 is "0100007F" and 0.0.0.0 is "00000000"; state 0A is LISTEN; port 18789 is 0x4965.
read_listeners='
const fs = require("fs");
const PORT = 18789;
const hexPort = PORT.toString(16).toUpperCase().padStart(4, "0");
const out = [];
for (const entry of [["/proc/net/tcp", 4], ["/proc/net/tcp6", 6]]) {
  const file = entry[0], fam = entry[1];
  let txt;
  try { txt = fs.readFileSync(file, "utf8"); } catch (e) { continue; }
  for (const line of txt.split("\n").slice(1)) {
    const f = line.trim().split(/[ \t]+/);
    if (f.length < 4) continue;
    const parts = (f[1] || "").split(":");
    if (parts[1] !== hexPort || f[3] !== "0A") continue;
    const addr = parts[0];
    // /proc stores addresses as little-endian 32-bit words, so the hex is NOT a plain
    // big-endian address: 127.0.0.1 is "0100007F", and ::1 is
    // "00000000000000000000000001000000" - the 01 leads the final word rather than
    // trailing the string. Byte-swap each word back before classifying, or ::1 reads as
    // an unknown address and a correctly loopback-bound gateway looks wrong.
    const be = (hex) => hex.length % 8 !== 0 ? hex : hex.match(/.{8}/g)
      .map(w => w.slice(6, 8) + w.slice(4, 6) + w.slice(2, 4) + w.slice(0, 2)).join("");
    const a = be(addr).toUpperCase();
    let cls = "other";
    if (fam === 4) {
      if (a === "7F000001") cls = "loopback";               // 127.0.0.1
      else if (a === "00000000") cls = "wildcard";          // 0.0.0.0
      else if (/^7F/.test(a)) cls = "loopback";             // rest of 127/8
    } else {
      if (/^0{31}1$/.test(a)) cls = "loopback";             // ::1
      else if (/^0{32}$/.test(a)) cls = "wildcard";         // ::
      else if (/^0{20}FFFF7F/.test(a)) cls = "loopback";    // ::ffff:127.x.x.x
    }
    out.push("LISTEN ipv" + fam + " " + addr + " " + cls);
  }
}
console.log(out.join("\n"));
'
listeners="$(docker exec "$NAME_TS" node -e "$read_listeners" 2>&1 || true)"
echo "  listeners on 18789:"
if [ -n "$listeners" ]; then
  printf '%s\n' "$listeners" | sed 's/^/    /'
else
  echo "    (none)"
fi

if ! has '^LISTEN ' "$listeners"; then
  bad "nothing is listening on 18789 - expected a loopback listener with bind=loopback"
  echo "  --- diagnostics (stderr kept this time) ---"
  docker exec "$NAME_TS" sh -c 'cat /proc/net/tcp; echo ---tcp6---; cat /proc/net/tcp6' 2>&1 | sed 's/^/    /' || true
  docker exec "$NAME_TS" lsof -i -P -n 2>&1 | sed 's/^/    lsof: /' || true
elif has ' wildcard$' "$listeners"; then
  bad "gateway is listening on a wildcard address despite bind=loopback"
elif ! has ' loopback$' "$listeners"; then
  bad "gateway is listening on 18789 but not on loopback - expected loopback with bind=loopback"
fi

# The operator-facing warning. Someone who keeps the shipped port mapping loses the dashboard
# when they enable Tailscale, and this log line is the only thing that tells them why.
ts_log="$(docker logs "$NAME_TS" 2>&1 || true)"
if has 'Tailscale detected' "$ts_log"; then
  echo "  Tailscale notice present in container log"
else
  bad "the Tailscale/loopback startup notice is missing from the container log"
  printf '%s\n' "$ts_log" | tail -40
fi

# ---------------------------------------------------------------------------
# Container 3: NOCOW opted in
# ---------------------------------------------------------------------------
echo "== nocow container =="
wait_healthy "$NAME_NC"

nc_path="$(gateway_path "$NAME_NC")"
if has '^PATH=/usr/libexec/openclaw-nocow:' "$nc_path"; then
  echo "  OPENCLAW_SQLITE_NOCOW=true put the NOCOW tools on the gateway's PATH"
else
  bad "with OPENCLAW_SQLITE_NOCOW=true the gateway PATH lacks /usr/libexec/openclaw-nocow: '${nc_path}'"
fi
nc_log="$(docker logs "$NAME_NC" 2>&1 || true)"
if has 'OPENCLAW_SQLITE_NOCOW is set' "$nc_log"; then
  echo "  NOCOW opt-in notice present in container log"
else
  bad "the OPENCLAW_SQLITE_NOCOW opt-in notice is missing from the container log"
fi

# ---------------------------------------------------------------------------
# Container 4: the published image's /config, taken over by the new image
# ---------------------------------------------------------------------------
list_dbs='
const { DatabaseSync } = require("node:sqlite");
const fs = require("fs");
for (const f of fs.readdirSync("/config/.openclaw", { recursive: true })) {
  if (!f.endsWith(".sqlite")) continue;
  const db = new DatabaseSync("/config/.openclaw/" + f, { readOnly: true });
  console.log(f + " schema " + db.prepare("PRAGMA user_version").get().user_version);
  db.close();
}'
dbs() { docker exec -u abc "$NAME_UP" node -e "$list_dbs" 2>&1 | sed 's/^/    /' || true; }

if [ -n "$PREVIOUS" ]; then
  echo "== upgrade container =="
  if wait_healthy "$NAME_UP"; then
    echo "  the published image created:"; dbs
    # A clean stop, as Docker does it on an update. Upstream wants the state to have one owner.
    docker stop -t 30 "$NAME_UP" >/dev/null
    docker rm "$NAME_UP" >/dev/null
    run_on_volume "$IMAGE"
    if wait_healthy "$NAME_UP"; then
      echo "  the new image runs on that /config:"; dbs
    else
      bad "the new image does not start on a /config that the published image created - an update would break every install"
    fi
  else
    bad "the published image ${PREVIOUS} did not start, so the upgrade could not be tested"
  fi
else
  echo "::warning::no published image given - the upgrade of an existing /config is not tested"
fi

# ---------------------------------------------------------------------------
# Resolver truth table
#
# Invoked as `bash <script>` rather than by its shebang. s6-overlay v3's with-contenv runs
# s6-envdir WITHOUT -i, so it overlays /run/s6/container_environment onto the existing
# environment: variables absent at boot pass through fine, but variables that were present at
# boot get stomped back to their boot values. Bypassing the shebang is therefore strictly
# required only to override a boot-set variable, and harmless otherwise - doing it uniformly
# keeps every row of this table behaving the same way.
#
# Which container a row runs in matters: `docker exec` inherits the container's boot
# environment, so TAILSCALE_SERVE_PORT exists only in $NAME_TS.
# ---------------------------------------------------------------------------
echo "== resolver truth table =="
resolves() { # container, label, expected, env assignments...
  local c="$1" label="$2" exp="$3"; shift 3
  local args=() e got
  for e in "$@"; do args+=(-e "$e"); done
  got="$(docker exec ${args[@]+"${args[@]}"} "$c" bash /usr/local/bin/openclaw-resolve-bind 2>/dev/null || true)"
  if [ "$got" = "$exp" ]; then
    printf '  PASS  %-44s -> %s\n' "$label" "$got"
  else
    bad "resolver: ${label} gave '${got}', expected '${exp}'"
  fi
}

# No Tailscale in scope.
resolves "$NAME"    "unset"                      lan
resolves "$NAME"    "BIND empty"                 lan         OPENCLAW_GATEWAY_BIND=
resolves "$NAME"    "BIND=lan"                   lan         OPENCLAW_GATEWAY_BIND=lan
resolves "$NAME"    "BIND=loopback"              loopback    OPENCLAW_GATEWAY_BIND=loopback
resolves "$NAME"    "BIND=tailnet (verbatim)"    tailnet     OPENCLAW_GATEWAY_BIND=tailnet
resolves "$NAME"    "BIND=auto (verbatim)"       auto        OPENCLAW_GATEWAY_BIND=auto
resolves "$NAME"    "BIND=127.0.0.1 (alias)"     loopback    OPENCLAW_GATEWAY_BIND=127.0.0.1
resolves "$NAME"    "BIND=localhost (alias)"     loopback    OPENCLAW_GATEWAY_BIND=localhost
resolves "$NAME"    "BIND=::1 (alias)"           loopback    OPENCLAW_GATEWAY_BIND=::1
resolves "$NAME"    "BIND=0.0.0.0 (alias)"       lan         OPENCLAW_GATEWAY_BIND=0.0.0.0
resolves "$NAME"    "BIND=:: (alias)"            lan         OPENCLAW_GATEWAY_BIND=::

# Tailscale in scope. The empty-string row is the important one: Unraid passes a blank advanced
# template field through as an empty string, and treating that as "set" would emit --bind "".
resolves "$NAME_TS" "TS + BIND unset"            loopback
resolves "$NAME_TS" "TS + BIND empty"            loopback    OPENCLAW_GATEWAY_BIND=
resolves "$NAME_TS" "TS + BIND=lan (override)"   lan         OPENCLAW_GATEWAY_BIND=lan

if [ "$fail" != 0 ]; then
  echo "::error::smoke test failed"
  exit 1
fi

echo "::notice::smoke test passed (all containers healthy, state DB open, ${PREVIOUS:+upgrade works, }bind=loopback honoured under Tailscale, NOCOW opt-in gated)"
