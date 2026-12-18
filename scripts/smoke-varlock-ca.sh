#!/bin/sh
# End-to-end check that nano-coder trusts the CA bundle a TLS-intercepting
# proxy names in the environment (issue #498, follow-up to PR #486).
#
# It runs `varlock proxy run` with a schema whose dummy secret is routed to
# openrouter.ai, so the proxy terminates TLS for that host with its own CA.
# Under the proxy it checks that:
#   1. curl sees the proxy's CA as issuer (the proxy really intercepts);
#   2. `nano-coder --list-models openrouter/...` succeeds, i.e. libcurl inside
#      nano-coder verified the proxy's certificate through SSL_CERT_FILE /
#      CURL_CA_BUNDLE;
#   3. the same command fails TLS verification when those variables are
#      removed, so step 2 passed because of the CA bundle and not by luck.
#
# Needs network access, node/npx (varlock is fetched with npx) and curl.
# Not part of `scripts/ci.sh all` because it reaches the public internet;
# run it with `scripts/ci.sh varlock` or directly:
#   scripts/smoke-varlock-ca.sh [path/to/nano-coder]
set -eu

bin=${1:-./nano-coder}
case "$bin" in /*) ;; *) bin="$(pwd)/$bin" ;; esac
[ -x "$bin" ] || { echo "smoke-varlock-ca: no executable at $bin" >&2; exit 2; }

work=$(mktemp -d "${TMPDIR:-/tmp}/nano-varlock-ca.XXXXXX")
trap 'rm -rf "$work"' EXIT INT TERM

cat > "$work/.env.schema" <<'EOF'
# @defaultSensitive=false
# ---
# @sensitive @proxy(domain=openrouter.ai)
# @placeholder=not-a-real-secret
SMOKE_DUMMY_TOKEN=not-a-real-secret
EOF

cat > "$work/inner.sh" <<'EOF'
#!/bin/sh
set -u
bin=$1 work=$2 fail=0
# Startup migrates preview sessions and compresses old logs, so point every
# place nano-coder finds session storage at the scratch directory: the probes
# must never touch the caller's real history.
mkdir -p "$work/home" "$work/data" "$work/sessions"
model=openrouter/openai/gpt-4o-mini
issuer=$(curl -sv -o /dev/null https://openrouter.ai/api/v1/models 2>&1 | grep -i 'issuer:' || true)
case "$issuer" in
    *varlock*) echo "ok: proxy intercepts TLS ($issuer)" ;;
    *) echo "FAIL: proxy did not intercept openrouter.ai: ${issuer:-no issuer}"; fail=1 ;;
esac
if env -u NANO_CODER_CA_BUNDLE "HOME=$work/home" "XDG_DATA_HOME=$work/data" "NANO_CODER_SESSIONS=$work/sessions" \
    OPENROUTER_API_KEY=x "$bin" --list-models "$model" > "$work/with.out" 2>&1 \
    && grep -q '^openrouter/' "$work/with.out"; then
    echo "ok: nano-coder trusts the proxy CA ($(grep -c '^openrouter/' "$work/with.out") models listed)"
else
    echo "FAIL: nano-coder under the proxy:"; head -5 "$work/with.out"; fail=1
fi
if env -u SSL_CERT_FILE -u CURL_CA_BUNDLE -u NANO_CODER_CA_BUNDLE \
    "HOME=$work/home" "XDG_DATA_HOME=$work/data" "NANO_CODER_SESSIONS=$work/sessions" OPENROUTER_API_KEY=x \
    "$bin" --list-models "$model" > "$work/without.out" 2>&1; then
    echo "FAIL: nano-coder succeeded without a CA bundle; the check proves nothing"; fail=1
elif grep -qi 'certificate' "$work/without.out"; then
    echo "ok: without the CA variables TLS verification fails as expected"
else
    echo "FAIL: unexpected error without the CA variables:"; head -5 "$work/without.out"; fail=1
fi
exit $fail
EOF

# varlock keeps its session records under the config directory; point it at the
# scratch directory so the check needs no writable ~/.config. Unset
# NANO_CODER_CONFIG so nano-coder reads the scratch config too, not the user's.
env -u NANO_CODER_CONFIG XDG_CONFIG_HOME="$work/xdg" npx -y varlock proxy run --new --path "$work/.env.schema" \
    -- sh "$work/inner.sh" "$bin" "$work"
