#!/usr/bin/env bash
# End-to-end auth check through the gateway:
#   1. login        (identity) -> access token
#   2. me           (identity) -> Identity accepts its own token
#   3. customers    (customer) -> Customer validates the token via Identity's JWKS
#
# Usage:
#   SMOKE_EMAIL=you@example.com SMOKE_PASSWORD='...' make smoke-auth
# Optional: SMOKE_TENANT (default demo), GATEWAY_URL (default http://localhost:4000/graphql),
#           IDENTITY_URL (default http://localhost:5007), for the JWKS pre-check.
set -euo pipefail

GATEWAY_URL="${GATEWAY_URL:-http://localhost:4000/graphql}"
IDENTITY_URL="${IDENTITY_URL:-http://localhost:5007}"
TENANT="${SMOKE_TENANT:-demo}"
: "${SMOKE_EMAIL:?set SMOKE_EMAIL (a verified user of tenant $TENANT)}"
: "${SMOKE_PASSWORD:?set SMOKE_PASSWORD}"

command -v jq >/dev/null || { echo "jq is required (brew install jq)"; exit 1; }

pass() { printf '  \033[32m✔\033[0m %s\n' "$1"; }
fail() { printf '  \033[31m✘\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '    %s\n' "$2"; exit 1; }

gql() { # gql <query> <variables-json> [token]
  local auth=()
  [ -n "${3:-}" ] && auth=(-H "authorization: Bearer $3")
  curl -sS "$GATEWAY_URL" -H 'content-type: application/json' \
    -H "x-correlation-id: smoke-$(date +%s)" "${auth[@]}" \
    -d "$(jq -nc --arg q "$1" --argjson v "$2" '{query:$q, variables:$v}')"
}

echo "Auth smoke test via $GATEWAY_URL"

# 0. Identity publishes its signing key (what every service downloads)
code=$(curl -s -o /dev/null -w '%{http_code}' "$IDENTITY_URL/.well-known/jwks.json" || true)
[ "$code" = 200 ] && pass "Identity JWKS reachable ($IDENTITY_URL/.well-known/jwks.json)" \
  || fail "Identity JWKS returned $code" "Rebuild/restart Identity so /.well-known/* is served."

# 1. login
res=$(gql 'mutation($i: LoginInput!){ login(input:$i){ accessToken accessTokenExpiresAt } }' \
  "$(jq -nc --arg t "$TENANT" --arg e "$SMOKE_EMAIL" --arg p "$SMOKE_PASSWORD" '{i:{tenantCode:$t,email:$e,password:$p}}')")
token=$(jq -r '.data.login.accessToken // empty' <<<"$res")
[ -n "$token" ] && pass "login (identity) -> token, expires $(jq -r '.data.login.accessTokenExpiresAt' <<<"$res")" \
  || fail "login failed" "$(jq -c '.errors' <<<"$res")"

# Show the claims services authorize on (payload only; signature not checked here)
payload=$(cut -d. -f2 <<<"$token" | tr '_-' '/+'); while [ $(( ${#payload} % 4 )) -ne 0 ]; do payload+='='; done
echo "    claims: $(base64 -d <<<"$payload" 2>/dev/null | jq -c '{iss, aud, sub, tenant_id, permission}')"

# 2. me (identity)
res=$(gql '{ me { id email } }' '{}' "$token")
jq -e '.data.me.id' >/dev/null <<<"$res" && pass "me (identity) accepted the token" \
  || fail "me rejected the token" "$(jq -c '.errors' <<<"$res")"

# 3. customers (customer): validated by Customer via Identity's JWKS
res=$(gql '{ customers(page: 1, pageSize: 1) { __typename } }' '{}' "$token")
if jq -e '.errors == null' >/dev/null <<<"$res"; then
  pass "customers (customer) accepted the token"
else
  codes=$(jq -r '[.errors[].extensions.code] | unique | join(",")' <<<"$res")
  case "$codes" in
    *AUTH_NOT_AUTHENTICATED*) fail "Customer did not authenticate the token ($codes)" \
      "Check Customer's Jwt:Authority (must be Identity, e.g. http://localhost:5007), issuer and audience; see its [JWT] logs." ;;
    *AUTH_NOT_AUTHORIZED*)    fail "Token valid, but the user lacks permission customer:read ($codes)" \
      "Authentication works; grant the permission in Identity." ;;
    *)                        fail "customers returned errors ($codes)" "$(jq -c '.errors' <<<"$res")" ;;
  esac
fi

echo "All auth checks passed."
