#!/bin/bash
# Tests hooks/pre-command with stand-ins for curl and buildkite-agent and a
# throwaway RSA key. Run: tests/pre-command.test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HOOK="$ROOT/hooks/pre-command"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

openssl genrsa -out "$WORK/key.pem" 2048 2>/dev/null
openssl rsa -in "$WORK/key.pem" -pubout -out "$WORK/pub.pem" 2>/dev/null

# Stand-ins, on PATH ahead of the real ones. curl checks the JWT against the
# public key, logs each request, and answers from $WORK/responses.
mkdir -p "$WORK/bin"
cat >"$WORK/bin/curl" <<'EOF'
#!/bin/bash
method=GET auth="" url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -X) method="$2"; shift 2 ;;
    -H) [[ "$2" == Authorization:* ]] && auth="${2#Authorization: Bearer }"; shift 2 ;;
    -w|--retry) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
echo "$method $url" >>"$WORK/requests"
b64d() { local s="$1"; s="${s//-/+}"; s="${s//_//}"; while (( ${#s} % 4 )); do s="$s="; done; printf '%s' "$s" | "$OPENSSL" base64 -d -A; }
IFS=. read -r h p s <<<"$auth"
b64d "$s" >"$WORK/sig"
if ! printf '%s.%s' "$h" "$p" | "$OPENSSL" dgst -sha256 -verify "$WORK/pub.pem" -signature "$WORK/sig" >/dev/null 2>&1; then
  printf '{"message":"bad signature"}\n401'; exit 0
fi
b64d "$p" >"$WORK/claims"
case "$method $url" in
  "GET https://api.github.com/app/installations") cat "$WORK/responses/installations" ;;
  "POST https://api.github.com/app/installations/"*"/access_tokens") cat "$WORK/responses/token" ;;
  *) printf '{}\n404' ;;
esac
EOF
cat >"$WORK/bin/buildkite-agent" <<'EOF'
#!/bin/bash
case "$1 $2" in
  "env set") echo "$3" >>"$WORK/env-set" ;;
  "secret get") [[ -f "$WORK/secrets/$3" ]] && cat "$WORK/secrets/$3" || exit 1 ;;
esac
EOF
chmod +x "$WORK/bin/"*

# PATHs without some tools, each with the stand-ins and the basics:
# no jq (fallback parser), and no openssl or jq (signing with node, or ruby).
OPENSSL="$(command -v openssl)"
make_path() {
  local dir="$WORK/path-$1"; shift
  mkdir -p "$dir"
  for tool in bash tr date grep sed head cat printf mkdir rm base64 env uname "$@"; do
    real="$(command -v "$tool")" && ln -sf "$real" "$dir/$tool"
  done
  ln -sf "$WORK/bin/curl" "$dir/curl"
  ln -sf "$WORK/bin/buildkite-agent" "$dir/buildkite-agent"
}
make_path nojq openssl
make_path node node
make_path ruby ruby
# A version manager's shim may not run with a bare environment; prefer the system ruby.
if [[ -x /usr/bin/ruby ]]; then ln -sf /usr/bin/ruby "$WORK/path-ruby/ruby"; fi

failures=0
check() {
  if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: expected [$3], got [$2]"; failures=$((failures + 1)); fi
}

reset() {
  rm -rf "$WORK/requests" "$WORK/env-set" "$WORK/claims" "$WORK/secrets"
  mkdir -p "$WORK/responses" "$WORK/secrets"
  printf '[\n  {\n    "id": 4242,\n    "client_id": "Iv1.abc",\n    "account": {"login": "StackAdapt", "id": 99}\n  },\n  {"id": 5}\n]\n201' >"$WORK/responses/installations"
  printf '{\n  "token": "ghs_test123",\n  "expires_at": "2026-12-09T20:00:00Z",\n  "permissions": {"contents": "read"}\n}\n201' >"$WORK/responses/token"
}

run_hook() {
  env -i HOME="$HOME" WORK="$WORK" OPENSSL="$OPENSSL" PATH="${HOOK_PATH:-$WORK/bin:$PATH}" "$@" bash "$HOOK" >"$WORK/out" 2>&1
}

key="$(cat "$WORK/key.pem")"

for parser in jq nojq node ruby; do
  reset
  if [[ $parser == jq ]]; then
    unset HOOK_PATH
  elif [[ -x "$WORK/path-$parser/$parser" || $parser == nojq ]]; then
    export HOOK_PATH="$WORK/path-$parser"
  else
    echo "skip $parser: not installed here"
    continue
  fi
  run_hook BUILDKITE_GITHUB_ID_SECRET=12345 BUILDKITE_GITHUB_PRIVATE_KEY_SECRET="$key"
  check "$parser: exits 0" "$?" 0
  check "$parser: sets GITHUB_TOKEN from the first installation" "$(cat "$WORK/env-set")" "GITHUB_TOKEN=ghs_test123"
  check "$parser: lists installations, then creates a token for 4242" "$(cat "$WORK/requests")" \
    "GET https://api.github.com/app/installations
POST https://api.github.com/app/installations/4242/access_tokens"
  iss="$(sed -E 's/.*"iss":"([0-9]+)".*/\1/' "$WORK/claims")"
  check "$parser: JWT is signed by the app's key and issued by its ID" "$iss" 12345
  iat="$(sed -E 's/.*"iat":([0-9]+).*/\1/' "$WORK/claims")"
  exp="$(sed -E 's/.*"exp":([0-9]+).*/\1/' "$WORK/claims")"
  check "$parser: JWT lasts 11 minutes from a minute ago" "$((exp - iat))" 660
  check "$parser: never prints the token" "$(grep -c ghs_test123 "$WORK/out")" 0
done
unset HOOK_PATH

reset
run_hook BUILDKITE_PLUGIN_CREATE_GITHUB_APP_TOKEN_ENV_VAR_NAME=GH_APP_TOKEN BUILDKITE_GITHUB_ID_SECRET=12345 BUILDKITE_GITHUB_PRIVATE_KEY_SECRET="$key"
check "env-var-name names the variable" "$(cat "$WORK/env-set")" "GH_APP_TOKEN=ghs_test123"

reset
printf 777 >"$WORK/secrets/APP_ID"
cp "$WORK/key.pem" "$WORK/secrets/PRIVATE_KEY"
run_hook
check "falls back to Buildkite secrets" "$(sed -E 's/.*"iss":"([0-9]+)".*/\1/' "$WORK/claims")" 777

reset
run_hook BUILDKITE_PLUGIN_CREATE_GITHUB_APP_TOKEN_APP_ID=1 APP_ID=2 PRIVATE_KEY="$key"
check "the plugin setting wins over the plain variable" "$(sed -E 's/.*"iss":"([0-9]+)".*/\1/' "$WORK/claims")" 1

reset
run_hook BUILDKITE_GITHUB_ID_SECRET=12345 BUILDKITE_GITHUB_PRIVATE_KEY_SECRET="$(openssl genrsa 2048 2>/dev/null)"
check "fails when GitHub rejects the JWT" "$?" 1
check "  and says why" "$(grep -c 'HTTP 401' "$WORK/out")" 1
check "  and sets nothing" "$(test -f "$WORK/env-set" && echo set || echo none)" none

reset
printf '[]\n200' >"$WORK/responses/installations"
run_hook BUILDKITE_GITHUB_ID_SECRET=12345 BUILDKITE_GITHUB_PRIVATE_KEY_SECRET="$key"
check "fails when the app has no installations" "$(grep -c 'no installations' "$WORK/out")" 1

reset
run_hook BUILDKITE_GITHUB_ID_SECRET=12345
check "fails without a private key" "$(grep -c 'PRIVATE_KEY is not set' "$WORK/out")" 1

reset
run_hook BUILDKITE_GITHUB_ID_SECRET=12345 BUILDKITE_GITHUB_PRIVATE_KEY_SECRET="not a key"
check "fails on a key that isn't one" "$(grep -c 'could not sign' "$WORK/out")" 1

echo
if ((failures)); then echo "$failures failed"; exit 1; fi
echo "all passed"
