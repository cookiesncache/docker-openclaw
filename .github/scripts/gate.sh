#!/usr/bin/env bash
# Decide WHETHER to publish. WHICH upstream release to build on is decided before this, by
# upstream-release in cookiesncache/docker-workflows, together with how long a release has to wait.
#
# Publishes when a fingerprint of the build inputs differs from the one annotated on the published
# index: one registry read, no external state, and no way to drift from what actually shipped. The
# inputs are the upstream digest, the content of the files that go into the image, and the month (see
# APT_EPOCH). Every push to :latest is an "update available" on every install, so a rebuild that changes
# only BUILD_DATE would be a phantom update.
#
# `force` on a manual run skips the comparison: "rebuild even though nothing changed". It does not
# change which upstream is used; that is the `adopt` input, which upstream-release reads.
#
# This file is deliberately NOT part of the fingerprint: it decides whether to build, it is not *in* the
# image. Keeping it out means a change to it does not publish an image to every installed user.
#
# Environment:
#   IMAGE            published image without a tag (required)
#   UPSTREAM_DIGEST  the upstream index digest to build on (required)
#   SHIPPED_DIGEST   the upstream digest of the published image, empty if nothing is published
#   EVENT_NAME, IN_FORCE
# Writes `publish`, `upstream`, `hash` and `apt_epoch` to $GITHUB_OUTPUT. `upstream` is the digest that
# is built on, so the annotation cannot claim a digest the build did not consume.
#
# Self-test, with no registry and no Docker: bash .github/scripts/gate.sh --self-test
set -euo pipefail

digest_ok() { [[ "${1:-}" =~ ^sha256:[0-9a-f]{64}$ ]]; }

# fingerprint <upstream digest> <repo inputs> <apt epoch>
fingerprint() { printf '%s\n%s\n%s\n' "$1" "$2" "$3" | sha256sum | cut -c1-16; }

# decide <fingerprint> <published fingerprint> <shipped upstream digest> <force> -> true, false, or a
# failure. An image that is published but has no readable fingerprint must not pass for "nothing
# published": that would push an update to every install.
decide() {
    if [ "$4" = true ]; then echo true
    elif [ -n "$2" ]; then if [ "$1" = "$2" ]; then echo false; else echo true; fi
    elif [ -z "$3" ]; then echo true
    else return 1
    fi
}

if [ "${1:-}" = "--self-test" ]; then
    st_fail=0
    eq() { # description, got, want
        if [ "$2" = "$3" ]; then printf '  PASS  %s\n' "$1"; else printf "  FAIL  %s: got '%s', want '%s'\n" "$1" "$2" "$3"; st_fail=1; fi
    }
    d="sha256:$(printf 'a%.0s' $(seq 64))"
    if digest_ok "$d"; then got=ok; else got=bad; fi;               eq "digest" "$got" ok
    for bad in "" latest "${d}0" "${d%a}" "sha256:$(printf 'Z%.0s' $(seq 64))" "$d;id"; do
        if digest_ok "$bad"; then got=ok; else got=bad; fi;         eq "not a digest: '${bad}'" "$got" bad
    done
    # The published fingerprints were made this way. A change here republishes every image once.
    eq "fingerprint: fixed value"         "$(fingerprint up repo 2026-01)" 5b9138fd2f8857fb
    f="$(fingerprint up repo 2026-01)"
    eq "publish: nothing changed"         "$(decide "$f" "$f" "$d" false)" false
    eq "publish: new upstream"            "$(decide "$(fingerprint up2 repo 2026-01)" "$f" "$d" false)" true
    eq "publish: new month"               "$(decide "$(fingerprint up repo 2026-02)" "$f" "$d" false)" true
    eq "publish: forced"                  "$(decide "$f" "$f" "$d" true)" true
    eq "publish: first time"              "$(decide "$f" "" "" false)" true
    eq "publish: fingerprint unreadable"  "$(decide "$f" "" "$d" false || echo refused)" refused
    if [ "$st_fail" != 0 ]; then echo "::error::gate.sh self-test failed"; exit 1; fi
    echo "gate.sh self-test passed"
    exit 0
fi

: "${IMAGE:?IMAGE must be set}"
GITHUB_OUTPUT="${GITHUB_OUTPUT:-/dev/stdout}"
digest_ok "${UPSTREAM_DIGEST:-}" || { echo "::error::no upstream digest to build on (got '${UPSTREAM_DIGEST:-}')"; exit 1; }

PUBLISHED="$(docker buildx imagetools inspect "$IMAGE:latest" --raw 2>/dev/null \
    | jq -r '.annotations["io.cookiesncache.inputs"] // ""' 2>/dev/null || true)"

REPO_INPUTS="$(git rev-parse HEAD:Dockerfile HEAD:root HEAD:.dockerignore HEAD:.github/workflows/build.yml | sha256sum | cut -c1-16)"

# Month stamp, computed ONCE here and consumed by both build sites. It is a genuine build input: it is
# passed as a build-arg above the apt layer, so a new month re-installs the packages there. In the
# fingerprint, it makes the first check of each month publish, and every later one a no-op again.
APT_EPOCH="$(date -u +%Y-%m)"

FORCE=false
if [ "${EVENT_NAME:-}" = workflow_dispatch ] && [ "${IN_FORCE:-false}" = true ]; then FORCE=true; fi

HASH="$(fingerprint "$UPSTREAM_DIGEST" "$REPO_INPUTS" "$APT_EPOCH")"
PUBLISH="$(decide "$HASH" "$PUBLISHED" "${SHIPPED_DIGEST:-}" "$FORCE")" || {
    echo "::error::${IMAGE}:latest is published, but its fingerprint could not be read. The next run tries again; a manual run with force publishes anyway"
    exit 1
}

{
    echo "publish=$PUBLISH"
    echo "upstream=$UPSTREAM_DIGEST"
    echo "hash=$HASH"
    echo "apt_epoch=$APT_EPOCH"
} >> "$GITHUB_OUTPUT"

if [ "$PUBLISH" = true ]; then
    echo "::notice::publishing: fingerprint ${HASH} (published was '${PUBLISHED:-none}', force=${FORCE}), building on ${UPSTREAM_DIGEST}"
else
    echo "::notice::no input changed (fingerprint ${HASH}) - nothing to publish."
fi
